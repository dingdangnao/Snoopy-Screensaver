import AppKit

/// Login-item registration belongs to the installed application identity,
/// even when this settings view was loaded by a screen-saver host.
@MainActor
private enum SnoopyLoginItemClient {
    static func request(_ arguments: [String]) async throws -> String {
        guard ProcessInfo.processInfo.environment["SNOOPY_DISABLE_COMPANION"] != "1",
              let executable = SnoopyCompanionBridge.applicationURL?.appendingPathComponent("Contents/MacOS/SnoopyCompanion") else {
            return "unavailable"
        }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let output = Pipe()
                process.executableURL = executable
                process.arguments = arguments
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    let timeout = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                    timeout.schedule(deadline: .now() + 15)
                    timeout.setEventHandler {
                        guard process.isRunning else { return }
                        process.terminate()
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
                            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                        }
                    }
                    timeout.resume()
                    defer { timeout.cancel() }
                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    guard process.terminationStatus == 0, let status = result?["status"] as? String else {
                        throw NSError(domain: "SNOOPY", code: Int(process.terminationStatus),
                                      userInfo: [NSLocalizedDescriptionKey: result?["errorTitle"] as? String ?? L("开机启动设置失败")])
                    }
                    continuation.resume(returning: status)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}

private final class SnoopyConfigurationWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        // Menu-bar and saver hosts may not supply an Edit menu. Let the
        // native field editor paste, including secure entry and undo handling.
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "v",
              let editor = firstResponder as? NSTextView,
              editor.isFieldEditor, editor.isEditable else { return false }
        editor.paste(self)
        return true
    }
}

private final class SnoopyConfigurationBackgroundView: NSView {
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) { NSColor.windowBackgroundColor.setFill(); dirtyRect.fill() }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

private final class SnoopySettingsCardView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        NSColor.controlBackgroundColor.setFill()
        outline.fill()
        NSColor.separatorColor.withAlphaComponent(0.45).setStroke()
        outline.lineWidth = 1
        outline.stroke()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

/// ScreenSaver hosts require a non-nil sheet even when the full settings UI
/// belongs to the companion. Keep this sheet alive until the handoff completes.
@MainActor
final class SnoopySettingsHandoffController: NSObject, NSWindowDelegate {
    private let panel: NSWindow
    private let spinner = NSProgressIndicator()
    private let openButton = NSButton(title: L("打开设置"), target: nil, action: nil)
    private let closeButton = NSButton(title: L("关闭"), target: nil, action: nil)
    private var presentationObservers: [NSObjectProtocol] = []
    private var timeout: DispatchWorkItem?
    private var isArmed = false
    private var hasAutomaticallyOpened = false
    private var isOpening = false
    private var generation = 0
    private var attempt = 0

    override init() {
        panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 112),
                         styleMask: [.titled, .closable], backing: .buffered, defer: false)
        super.init()
        panel.title = L("SNOOPY 设置")
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        panel.contentView = SnoopyConfigurationBackgroundView(frame: panel.contentView?.bounds ?? .zero)
        let title = NSTextField(labelWithString: L("SNOOPY 设置"))
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        openButton.target = self; openButton.action = #selector(openSettings(_:))
        closeButton.target = self; closeButton.action = #selector(close(_:)); closeButton.keyEquivalent = "\u{1b}"
        let heading = NSStackView(views: [title, NSView(), spinner])
        heading.orientation = .horizontal
        let actions = NSStackView(views: [NSView(), closeButton, openButton])
        actions.orientation = .horizontal; actions.spacing = 10
        let stack = NSStackView(views: [heading, actions])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 20
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView!.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: panel.contentView!.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: panel.contentView!.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: panel.contentView!.topAnchor, constant: 20),
            heading.widthAnchor.constraint(equalTo: stack.widthAnchor),
            actions.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    deinit {
        timeout?.cancel()
        presentationObservers.forEach(NotificationCenter.default.removeObserver)
    }

    var window: NSWindow {
        if !isArmed {
            generation += 1
            isArmed = true
            hasAutomaticallyOpened = false
            let currentGeneration = generation
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.willBeginSheetNotification] {
                let observer = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.openIfPresented(generation: currentGeneration) }
                }
                presentationObservers.append(observer)
            }
            // configureSheet is queried before the host attaches/runs the sheet.
            // Give the host its window first, then allow a handoff to begin.
            DispatchQueue.main.async { [weak self] in self?.openIfPresented(generation: currentGeneration) }
        }
        return panel
    }

    private func openIfPresented(generation currentGeneration: Int) {
        guard isArmed, generation == currentGeneration, !hasAutomaticallyOpened,
              panel.isVisible || panel.sheetParent != nil || NSApp.modalWindow === panel else { return }
        hasAutomaticallyOpened = true
        openSettings(nil)
    }

    @objc private func openSettings(_ sender: Any?) {
        guard isArmed, !isOpening else { return }
        isOpening = true
        attempt += 1
        let currentGeneration = generation, currentAttempt = attempt
        openButton.isEnabled = false
        spinner.startAnimation(nil)
        let deadline = DispatchWorkItem { [weak self] in
            self?.completeOpening(false, generation: currentGeneration, attempt: currentAttempt)
        }
        timeout = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: deadline)
        SnoopyCompanionBridge.openSettings { [weak self] opened in
            DispatchQueue.main.async {
                self?.completeOpening(opened, generation: currentGeneration, attempt: currentAttempt)
            }
        }
    }

    private func completeOpening(_ opened: Bool, generation currentGeneration: Int, attempt currentAttempt: Int) {
        guard isArmed, isOpening, generation == currentGeneration, attempt == currentAttempt else { return }
        timeout?.cancel(); timeout = nil
        isOpening = false
        spinner.stopAnimation(nil)
        openButton.isEnabled = true
        if opened { finish(returnCode: .OK) }
    }

    @objc private func close(_ sender: Any?) { finish(returnCode: .cancel) }
    func windowShouldClose(_ sender: NSWindow) -> Bool { finish(returnCode: .cancel); return false }

    private func finish(returnCode: NSApplication.ModalResponse) {
        guard isArmed else { return }
        isArmed = false
        generation += 1
        timeout?.cancel(); timeout = nil
        isOpening = false
        spinner.stopAnimation(nil)
        openButton.isEnabled = true
        presentationObservers.forEach(NotificationCenter.default.removeObserver)
        presentationObservers.removeAll()
        if let parent = panel.sheetParent {
            parent.endSheet(panel, returnCode: returnCode)
        } else if NSApp.modalWindow === panel {
            NSApp.stopModal(withCode: returnCode)
        }
        panel.orderOut(nil)
    }
}

@MainActor
final class SnoopyConfigurationController: NSObject, NSWindowDelegate {
    private let panel: NSWindow
    private let usageID = UUID().uuidString
    private var stateObserver: NSObjectProtocol?
    private var usageHeartbeat: Timer?
    private let enabledButton = NSButton(checkboxWithTitle: L("天气联动"), target: nil, action: nil)
    private let providerPopup = NSPopUpButton()
    private let keyField = NSSecureTextField(string: "")
    private let hostField = NSTextField(string: "")
    private let autoLocationButton = NSButton(checkboxWithTitle: L("跟随系统位置"), target: nil, action: nil)
    private let cityField = NSTextField(string: "")
    private let frequencyPopup = NSPopUpButton()
    private let menuButton = NSButton(checkboxWithTitle: L("显示菜单栏图标"), target: nil, action: nil)
    private let wallpaperButton = NSButton(checkboxWithTitle: L("动态桌面"), target: nil, action: nil)
    private let unifiedDisplaysButton = NSButton(checkboxWithTitle: L("统一显示器"), target: nil, action: nil)
    private let soundButton = NSButton(checkboxWithTitle: L("屏保声音"), target: nil, action: nil)
    private let wallpaperSoundButton = NSButton(checkboxWithTitle: L("动态桌面声音"), target: nil, action: nil)
    private let volumeSlider = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let loginItemButton = NSButton(checkboxWithTitle: L("开机启动"), target: nil, action: nil)
    private let loginSettingsButton = NSButton(title: L("登录项设置…"), target: nil, action: nil)
    private let quitButton = NSButton(title: L("退出 SNOOPY"), target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "")
    private let locationLabel = NSTextField(labelWithString: "")
    private let saveButton = NSButton(title: L("保存"), target: nil, action: nil)
    private let cancelButton = NSButton(title: L("取消"), target: nil, action: nil)
    private let refreshButton = NSButton(title: L("更新天气"), target: nil, action: nil)
    private let locateButton = NSButton(title: L("获取位置"), target: nil, action: nil)
    private var keyRow: NSView!
    private var hostRow: NSView!
    private var cityRow: NSView!
    private var busy = false
    private var displayedProvider: SnoopyWeatherProvider = .openMeteo
    private var keyDrafts: [SnoopyWeatherProvider: String] = [:]
    private var loadedQWeatherHost = ""
    private var contentStack: NSStackView?
    private var headerHeight: NSLayoutConstraint?
    private var credentialQueryGeneration = 0
    private var credentialCheckTask: Task<Void, Never>?
    private var displaySection: NSView!
    private var weatherSection: NSView!
    private var missingAssetsSection: NSView!
    private var loadingSection: NSView!
    private let assetSpinner = NSProgressIndicator()
    private var assetAvailability: Bool?
    private var assetCheckTask: Task<Void, Never>?
    private var assetRetryTimer: Timer?
    private var loginItemStatus: String?
    private var loginItemEdited = false
    private var loginQueryGeneration = 0

    override init() {
        // Settings is a normal, persistent window. Utility panels disappear
        // on app deactivation and cannot become main windows in previews.
        panel = SnoopyConfigurationWindow(contentRect: NSRect(x: 0, y: 0, width: 568, height: 380),
                         styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        super.init(); buildInterface(); panel.delegate = self
    }
    deinit {
        usageHeartbeat?.invalidate()
        assetRetryTimer?.invalidate()
        assetCheckTask?.cancel()
        credentialCheckTask?.cancel()
        if let stateObserver { DistributedNotificationCenter.default().removeObserver(stateObserver) }
        let id = usageID
        Task { @MainActor in SnoopyCompanionBridge.setUsage(id: id, active: false, kind: "settings") }
    }
    var window: NSWindow {
        reload(); beginUsage(); return panel
    }
    private func title(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .labelColor
        return label
    }
    private func horizontal(_ views: [NSView], spacing: CGFloat = 12) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        return stack
    }
    /// One column for every row title, as wide as the longest title in the current language.
    private lazy var rowLabelWidth: CGFloat = [L("天气平台"), L("更新频率"), L("城市"), L("API Key"), L("API Host"), L("Token")]
        .reduce(78) { max($0, ceil(NSTextField(labelWithString: $1).intrinsicContentSize.width)) }
    private func row(_ text: String, _ control: NSView) -> NSView {
        let label = NSTextField(labelWithString: text)
        label.textColor = .secondaryLabelColor
        let stack = horizontal([label, control])
        label.widthAnchor.constraint(equalToConstant: rowLabelWidth).isActive = true
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return stack
    }
    private func section(_ heading: String, identifier: String, rows: [NSView]) -> NSView {
        let card = SnoopySettingsCardView()
        let contents = NSStackView(views: rows)
        contents.orientation = .vertical
        contents.alignment = .leading
        contents.spacing = 10
        contents.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(contents)
        NSLayoutConstraint.activate([
            contents.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            contents.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            contents.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
            contents.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
        ])
        for view in rows { view.widthAnchor.constraint(equalTo: contents.widthAnchor).isActive = true }
        let stack = NSStackView(views: [title(heading), card])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.identifier = NSUserInterfaceItemIdentifier(identifier)
        card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }
    private func buildMissingAssetsSection() -> NSView {
        let card = SnoopySettingsCardView()
        card.identifier = NSUserInterfaceItemIdentifier("settings.assets")
        let icon = NSImageView(image: NSImage(systemSymbolName: "folder", accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 36, weight: .light)
        let message = NSTextField(labelWithString: L("请将素材包放入到目录中"))
        message.font = .systemFont(ofSize: 17, weight: .semibold)
        message.alignment = .center
        let path = NSTextField(wrappingLabelWithString: AssetPackSupport.runtimeRoot.path)
        path.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        path.textColor = .secondaryLabelColor
        path.alignment = .center
        path.isSelectable = true
        path.setContentCompressionResistancePriority(.required, for: .vertical)
        let openAssets = NSButton(title: L("打开目录"), target: self, action: #selector(openAssets(_:)))
        openAssets.bezelStyle = .rounded
        let stack = NSStackView(views: [icon, message, path, openAssets])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 16
        stack.setCustomSpacing(10, after: message)
        stack.setCustomSpacing(22, after: path)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 28),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -28),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 34),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -34),
            path.widthAnchor.constraint(equalTo: stack.widthAnchor),
            icon.heightAnchor.constraint(equalToConstant: 42),
        ])
        return card
    }
    private func buildInterface() {
        panel.title = L("SNOOPY 设置"); panel.isOpaque = true; panel.backgroundColor = .windowBackgroundColor
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .normal
        panel.collectionBehavior = [.managed, .participatesInCycle]
        panel.isExcludedFromWindowsMenu = false
        panel.sharingType = .readOnly
        panel.contentView = SnoopyConfigurationBackgroundView(frame: panel.contentView?.bounds ?? .zero)
        for button in [enabledButton, autoLocationButton, menuButton, wallpaperButton, unifiedDisplaysButton, loginItemButton,
                       soundButton, wallpaperSoundButton] {
            button.alignment = .left
        }
        for button in [wallpaperButton, soundButton, wallpaperSoundButton] {
            button.target = self; button.action = #selector(changeControls(_:))
        }
        soundButton.identifier = NSUserInterfaceItemIdentifier("settings.sound.screenSaver")
        wallpaperSoundButton.identifier = NSUserInterfaceItemIdentifier("settings.sound.wallpaper")
        volumeSlider.identifier = NSUserInterfaceItemIdentifier("settings.sound.volume")
        volumeSlider.isContinuous = true
        volumeSlider.setAccessibilityLabel(L("音量"))
        volumeSlider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let volumeIcon = NSImageView(image: NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: L("音量")) ?? NSImage())
        volumeIcon.contentTintColor = .secondaryLabelColor
        volumeIcon.setContentHuggingPriority(.required, for: .horizontal)
        let soundActions = horizontal([soundButton, wallpaperSoundButton, volumeIcon, volumeSlider])
        soundActions.setCustomSpacing(6, after: volumeIcon)
        enabledButton.target = self; enabledButton.action = #selector(changeControls(_:))
        autoLocationButton.target = self; autoLocationButton.action = #selector(changeControls(_:))
        providerPopup.addItems(withTitles: SnoopyWeatherProvider.allCases.map(\.title))
        providerPopup.target = self; providerPopup.action = #selector(changeProvider(_:))
        frequencyPopup.addItems(withTitles: SnoopyPreferences.refreshHourChoices.map {
            $0 == 1 ? L("1 小时") : String(format: L("%ld 小时"), $0)
        })
        cityField.placeholderString = L("城市")
        hostField.placeholderString = "xxxxxxxx.qweatherapi.com"
        keyField.placeholderString = L("API Key")
        for field in [keyField, hostField, cityField] {
            field.bezelStyle = .roundedBezel
            field.font = .systemFont(ofSize: 13)
        }
        keyRow = row(L("API Key"), keyField); hostRow = row(L("API Host"), hostField); cityRow = row(L("城市"), cityField)
        locateButton.target = self; locateButton.action = #selector(locate(_:))
        refreshButton.target = self; refreshButton.action = #selector(refresh(_:))
        loginItemButton.target = self; loginItemButton.action = #selector(changeLoginItem(_:))
        loginSettingsButton.target = self; loginSettingsButton.action = #selector(openLoginSettings(_:))
        quitButton.target = self; quitButton.action = #selector(quit(_:))
        quitButton.contentTintColor = .systemRed
        quitButton.bezelStyle = .rounded
        let loginActions = horizontal([loginItemButton, NSView(), loginSettingsButton])
        loginSettingsButton.isHidden = true
        let locationActions = horizontal([autoLocationButton, NSView(), locateButton])
        locationLabel.font = .systemFont(ofSize: 12)
        locationLabel.textColor = .secondaryLabelColor; locationLabel.lineBreakMode = .byTruncatingMiddle
        // Translated status lines can be longer than the row; hovering shows them in full.
        locationLabel.allowsExpansionToolTips = true; statusLabel.allowsExpansionToolTips = true
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor; statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let weatherActions = horizontal([statusLabel, NSView(), refreshButton])
        refreshButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        cancelButton.target = self; cancelButton.action = #selector(cancel(_:)); cancelButton.keyEquivalent = "\u{1b}"
        saveButton.target = self; saveButton.action = #selector(save(_:)); saveButton.keyEquivalent = "\r"
        for button in [saveButton, cancelButton, refreshButton, locateButton, loginSettingsButton] { button.bezelStyle = .rounded }
        displaySection = section(L("显示与声音"), identifier: "settings.display", rows: [
            menuButton, wallpaperButton, unifiedDisplaysButton, loginActions, soundActions,
        ])
        weatherSection = section(L("天气"), identifier: "settings.weather", rows: [
            enabledButton, row(L("天气平台"), providerPopup), keyRow, hostRow,
            row(L("更新频率"), frequencyPopup), locationActions, cityRow, locationLabel, weatherActions,
        ])
        missingAssetsSection = buildMissingAssetsSection()
        assetSpinner.style = .spinning
        assetSpinner.controlSize = .small
        assetSpinner.isDisplayedWhenStopped = false
        let loading = NSView()
        loadingSection = loading
        loading.identifier = NSUserInterfaceItemIdentifier("settings.loading")
        assetSpinner.translatesAutoresizingMaskIntoConstraints = false
        loading.addSubview(assetSpinner)
        NSLayoutConstraint.activate([
            loading.heightAnchor.constraint(equalToConstant: 240),
            assetSpinner.centerXAnchor.constraint(equalTo: loading.centerXAnchor),
            assetSpinner.centerYAnchor.constraint(equalTo: loading.centerYAnchor),
        ])
        let header = NSView()
        header.identifier = NSUserInterfaceItemIdentifier("settings.header")
        let bundledImage = Bundle(for: Self.self).url(forResource: "SettingsHeader", withExtension: "png")
        let sourceImage = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/SettingsHeader.png")
        let image = NSImage(contentsOf: bundledImage ?? sourceImage)
        let artwork = NSImageView(image: image ?? NSImage())
        artwork.imageScaling = .scaleProportionallyUpOrDown
        artwork.setAccessibilityLabel("SNOOPY")
        artwork.wantsLayer = true
        artwork.layer?.cornerRadius = 12
        artwork.layer?.masksToBounds = true
        artwork.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(artwork)
        let title = NSTextField(labelWithString: "SNOOPY ScreenSaver")
        title.identifier = NSUserInterfaceItemIdentifier("settings.productName")
        title.font = .systemFont(ofSize: 18, weight: .semibold)
        let sourceInfo = sourceImage.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App/Info.plist")
        let sourceVersion = (try? Data(contentsOf: sourceInfo)).flatMap {
            (try? PropertyListSerialization.propertyList(from: $0, format: nil)) as? [String: Any]
        }?["CFBundleShortVersionString"] as? String
        let versionString = Bundle(for: Self.self).object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? sourceVersion ?? "—"
        let version = NSTextField(labelWithString: "v\(versionString)")
        version.identifier = NSUserInterfaceItemIdentifier("settings.version")
        version.font = .systemFont(ofSize: 11)
        version.textColor = .secondaryLabelColor
        let bundledMark = Bundle(for: Self.self).url(forResource: "GitHub", withExtension: "svg")
        let sourceMark = sourceImage.deletingLastPathComponent().appendingPathComponent("Icons/GitHub.svg")
        let mark = NSImage(contentsOf: bundledMark ?? sourceMark) ?? NSImage()
        mark.size = NSSize(width: 20, height: 20)
        mark.isTemplate = true
        let project = NSButton(image: mark, target: self, action: #selector(openProject(_:)))
        project.identifier = NSUserInterfaceItemIdentifier("settings.github")
        project.isBordered = false
        project.imagePosition = .imageOnly
        project.contentTintColor = .secondaryLabelColor
        project.toolTip = "GitHub"
        project.setAccessibilityLabel("GitHub")
        for view in [title, version, project] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            header.addSubview(view)
            view.centerXAnchor.constraint(equalTo: header.centerXAnchor).isActive = true
        }
        headerHeight = artwork.heightAnchor.constraint(equalToConstant: 160)
        let aspect = image.map { $0.size.width / max(1, $0.size.height) } ?? 1.778
        NSLayoutConstraint.activate([
            headerHeight!, artwork.centerXAnchor.constraint(equalTo: header.centerXAnchor),
            artwork.topAnchor.constraint(equalTo: header.topAnchor),
            artwork.widthAnchor.constraint(equalTo: artwork.heightAnchor, multiplier: aspect),
            title.topAnchor.constraint(equalTo: artwork.bottomAnchor, constant: 12),
            version.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 4),
            project.topAnchor.constraint(equalTo: version.bottomAnchor, constant: 4),
            project.widthAnchor.constraint(equalToConstant: 28),
            project.heightAnchor.constraint(equalToConstant: 28),
            project.bottomAnchor.constraint(equalTo: header.bottomAnchor),
        ])
        let stack = NSStackView(views: [header, displaySection, weatherSection, missingAssetsSection, loading])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 20
        contentStack = stack
        stack.translatesAutoresizingMaskIntoConstraints = false
        let actions = horizontal([quitButton, NSView(), cancelButton, saveButton], spacing: 10)
        actions.identifier = NSUserInterfaceItemIdentifier("settings.footer")
        actions.translatesAutoresizingMaskIntoConstraints = false
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        let content = panel.contentView!
        content.addSubview(stack)
        content.addSubview(separator)
        content.addSubview(actions)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: separator.topAnchor, constant: -20),
            separator.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: actions.topAnchor, constant: -16),
            actions.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            actions.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            actions.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
        ])
        for view in stack.arrangedSubviews { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        updateAssetPresentation()
    }
    private func updateAssetPresentation() {
        let available = assetAvailability == true
        displaySection.isHidden = !available
        weatherSection.isHidden = !available
        missingAssetsSection.isHidden = assetAvailability != false
        loadingSection.isHidden = assetAvailability != nil
        if assetAvailability == nil { assetSpinner.startAnimation(nil) }
        else { assetSpinner.stopAnimation(nil) }
        updateEnabledState()
    }
    private func refreshAssetAvailability() {
        guard assetCheckTask == nil else { return }
        let resources = Bundle(for: Self.self).resourceURL
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        assetCheckTask = Task { [weak self] in
            let available = await Task.detached(priority: .utility) {
                AssetPackSupport.resolveForPlayback(bundleResourcesURL: resources, sourceRootURL: source) != nil
            }.value
            guard !Task.isCancelled, let self else { return }
            self.assetCheckTask = nil
            if self.assetAvailability != available {
                self.assetAvailability = available
                self.updateAssetPresentation()
            }
            self.updateAssetRetryTimer()
        }
    }
    private func updateAssetRetryTimer() {
        assetRetryTimer?.invalidate(); assetRetryTimer = nil
        guard assetAvailability == false, panel.isVisible else { return }
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.panel.isVisible else { return }
                self.refreshAssetAvailability()
            }
        }
        timer.tolerance = 1
        RunLoop.main.add(timer, forMode: .common)
        assetRetryTimer = timer
    }
    func windowDidBecomeKey(_ notification: Notification) {
        refreshAssetAvailability()
        updateKeyPlaceholder()
    }
    private var selectedProvider: SnoopyWeatherProvider {
        let index = providerPopup.indexOfSelectedItem
        return SnoopyWeatherProvider.allCases.indices.contains(index) ? SnoopyWeatherProvider.allCases[index] : .openMeteo
    }
    private func reload() {
        guard !busy else { return }
        SnoopyPreferences.defaults.synchronize()
        enabledButton.state = SnoopyPreferences.weatherEnabled ? .on : .off
        providerPopup.selectItem(at: SnoopyWeatherProvider.allCases.firstIndex(of: SnoopyPreferences.weatherProvider) ?? 0)
        displayedProvider = selectedProvider
        keyDrafts.removeAll()
        frequencyPopup.selectItem(at: SnoopyPreferences.refreshHourChoices.firstIndex(of: SnoopyPreferences.weatherRefreshHours) ?? 0)
        hostField.stringValue = SnoopyPreferences.qweatherHost
        loadedQWeatherHost = hostField.stringValue
        autoLocationButton.state = SnoopyPreferences.weatherAutoLocation ? .on : .off
        cityField.stringValue = SnoopyPreferences.defaults.string(forKey: SnoopyPreferences.cityNameKey) ?? ""
        menuButton.state = SnoopyPreferences.menuBarIconVisible ? .on : .off
        wallpaperButton.state = SnoopyPreferences.wallpaperEnabled ? .on : .off
        unifiedDisplaysButton.state = SnoopyPreferences.unifiedDisplaysEnabled ? .on : .off
        soundButton.state = SnoopyPreferences.soundEnabled ? .on : .off
        wallpaperSoundButton.state = SnoopyPreferences.wallpaperSoundEnabled ? .on : .off
        volumeSlider.doubleValue = SnoopyPreferences.soundVolume
        loginItemEdited = false
        refreshLoginItem()
        keyField.stringValue = ""; updateKeyPlaceholder(); updateStatus(); updateEnabledState()
        refreshAssetAvailability()
    }
    private func updateKeyPlaceholder() {
        let title = selectedProvider == .caiyun ? L("Token") : L("API Key")
        ((keyRow as? NSStackView)?.arrangedSubviews.first as? NSTextField)?.stringValue = title
        credentialQueryGeneration += 1
        credentialCheckTask?.cancel()
        keyField.placeholderString = title
        let provider = selectedProvider
        guard provider.requiresKey else { return }
        let generation = credentialQueryGeneration
        credentialCheckTask = Task { [weak self] in
            let readable = (try? await SnoopyCompanionBridge.credentialIsReadable(provider: provider.rawValue)) == true
            guard !Task.isCancelled, let self, self.credentialQueryGeneration == generation,
                  self.selectedProvider == provider else { return }
            self.keyField.placeholderString = readable ? L("已保存") : title
            self.credentialCheckTask = nil
        }
    }
    private func updateStatus() {
        SnoopyPreferences.defaults.synchronize()
        // Refresh an untouched host field when another settings entry updates it,
        // without replacing a host the user is currently editing.
        if hostField.stringValue == loadedQWeatherHost {
            loadedQWeatherHost = SnoopyPreferences.qweatherHost
            hostField.stringValue = loadedQWeatherHost
        }
        statusLabel.stringValue = SnoopyPreferences.weatherStatus
        locationLabel.stringValue = SnoopyPreferences.weatherLocation().map { String(format: L("所在地 · %@"), $0.name) }
            ?? L("所在地 · 未设置")
    }
    @objc private func changeProvider(_ sender: Any?) {
        keyDrafts[displayedProvider] = keyField.stringValue
        displayedProvider = selectedProvider
        keyField.stringValue = keyDrafts[displayedProvider] ?? ""
        updateKeyPlaceholder(); updateEnabledState()
    }
    @objc private func changeControls(_ sender: Any?) { updateEnabledState() }
    @objc private func changeLoginItem(_ sender: Any?) { loginItemEdited = true }
    @objc private func openLoginSettings(_ sender: Any?) {
        SnoopyCompanionBridge.send(command: "openLoginItemSettings")
    }
    @objc private func quit(_ sender: Any?) {
        guard !busy else { return }
        finish(returnCode: .cancel)
        SnoopyCompanionBridge.send(command: "quit")
    }
    private func refreshLoginItem() {
        guard !loginItemEdited else { return }
        loginQueryGeneration += 1
        let generation = loginQueryGeneration
        Task {
            let state = try? await SnoopyLoginItemClient.request(["--login-item-status"])
            guard generation == loginQueryGeneration, !loginItemEdited, !busy else { return }
            applyLoginItemStatus(state ?? "unavailable")
        }
    }
    private func applyLoginItemStatus(_ state: String) {
        loginItemStatus = state
        loginItemButton.state = state == "enabled" ? .on : (state == "requiresApproval" ? .mixed : .off)
        loginSettingsButton.isHidden = state != "requiresApproval"
        updateEnabledState()
    }
    private func updateEnabledState() {
        let available = assetAvailability == true
        let enabled = available && enabledButton.state == .on && !busy
        providerPopup.isEnabled = enabled; keyField.isEnabled = enabled; hostField.isEnabled = enabled
        autoLocationButton.isEnabled = enabled; frequencyPopup.isEnabled = enabled
        cityField.isEnabled = enabled && autoLocationButton.state != .on
        locateButton.isEnabled = enabled; refreshButton.isEnabled = enabled; saveButton.isEnabled = available && !busy
        cancelButton.isEnabled = !busy
        panel.standardWindowButton(.closeButton)?.isEnabled = !busy
        enabledButton.isEnabled = !busy; menuButton.isEnabled = !busy; wallpaperButton.isEnabled = !busy
        unifiedDisplaysButton.isEnabled = !busy
        // The wallpaper's sound follows the wallpaper draft; its own choice is kept.
        let wallpaperSound = wallpaperButton.state == .on && wallpaperSoundButton.state == .on
        soundButton.isEnabled = !busy; wallpaperSoundButton.isEnabled = !busy && wallpaperButton.state == .on
        volumeSlider.isEnabled = !busy && (soundButton.state == .on || wallpaperSound)
        loginItemButton.isEnabled = !busy && ["enabled", "notRegistered", "notFound", "requiresApproval"].contains(loginItemStatus ?? "")
        loginSettingsButton.isEnabled = !busy
        quitButton.isEnabled = !busy
        quitButton.attributedTitle = NSAttributedString(string: L("退出 SNOOPY"), attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: busy ? NSColor.disabledControlTextColor : NSColor.systemRed,
        ])
        keyRow.isHidden = !selectedProvider.requiresKey
        hostRow.isHidden = selectedProvider != .qweather
        cityRow.isHidden = autoLocationButton.state == .on
        if let stack = contentStack {
            panel.contentView?.layoutSubtreeIfNeeded()
            if let headerHeight, let screen = panel.screen ?? NSScreen.main {
                // Keep every control on screen when the selected weather service
                // adds rows. The artwork always keeps its original aspect ratio.
                let bodyHeight = stack.fittingSize.height - headerHeight.constant + 105
                // Mid-layout the content view can already be taller than the frame.
                let chrome = panel.frame.height - panel.contentRect(forFrameRect: panel.frame).height
                let room = screen.visibleFrame.height - chrome - 24 - bodyHeight
                headerHeight.constant = max(40, min(160, room))
                panel.contentView?.layoutSubtreeIfNeeded()
            }
            let height = max(340, stack.fittingSize.height + 105)
            let top = panel.frame.maxY
            panel.setContentSize(NSSize(width: 568, height: height))
            if panel.isVisible {
                var bottom = top - panel.frame.height
                if let visible = panel.screen?.visibleFrame {
                    bottom = max(visible.minY, min(bottom, visible.maxY - panel.frame.height))
                }
                panel.setFrameOrigin(NSPoint(x: panel.frame.minX, y: bottom))
            }
        }
        panel.contentView?.layoutSubtreeIfNeeded()
    }
    private func beginUsage() {
        SnoopyCompanionBridge.setUsage(id: usageID, active: true, kind: "settings")
        if usageHeartbeat == nil {
            let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    guard self.panel.isVisible else {
                        self.usageHeartbeat?.invalidate(); self.usageHeartbeat = nil
                        SnoopyCompanionBridge.setUsage(id: self.usageID, active: false, kind: "settings")
                        return
                    }
                    SnoopyCompanionBridge.setUsage(id: self.usageID, active: true, kind: "settings")
                }
            }
            timer.tolerance = 10; RunLoop.main.add(timer, forMode: .common); usageHeartbeat = timer
        }
        if stateObserver == nil {
            stateObserver = DistributedNotificationCenter.default().addObserver(
                forName: SnoopyCompanionBridge.stateNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    guard let self, !self.busy else { return }
                    self.updateStatus(); self.updateKeyPlaceholder(); self.refreshLoginItem()
                }
            }
        }
    }
    private func persist(command: String?, close: Bool) {
        guard !busy, assetAvailability == true else { return }
        // A button can leave the secure field's editor active. Commit its text
        // before reading the controls so Update saves the key just entered.
        guard panel.makeFirstResponder(nil) else { return }
        let enabled = enabledButton.state == .on
        if enabled && selectedProvider == .qweather && command != "locate" {
            do { _ = try SnoopyWeatherClient.normalizedQWeatherHost(hostField.stringValue) }
            catch { statusLabel.stringValue = error.localizedDescription; return }
        }
        if enabled && autoLocationButton.state != .on && cityField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).count < 2 {
            statusLabel.stringValue = SnoopyWeatherError.invalidCity.localizedDescription; return
        }
        busy = true; updateEnabledState()
        let provider = selectedProvider
        keyDrafts[provider] = keyField.stringValue
        let credentials = keyDrafts.filter { $0.key.requiresKey && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let refreshHours = SnoopyPreferences.refreshHourChoices[max(0, frequencyPopup.indexOfSelectedItem)]
        let autoLocation = autoLocationButton.state == .on
        let host = hostField.stringValue
        let city = cityField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let showMenu = menuButton.state == .on, wallpaper = wallpaperButton.state == .on
        let unifiedDisplays = unifiedDisplaysButton.state == .on
        let sound = soundButton.state == .on, wallpaperSound = wallpaperSoundButton.state == .on
        let volume = volumeSlider.doubleValue
        let loginItemChange = loginItemEdited ? (loginItemButton.state == .on) : nil
        Task {
            do {
                for (credentialProvider, newKey) in credentials {
                    try await SnoopyCompanionBridge.storeCredential(provider: credentialProvider.rawValue, key: newKey)
                }
                if let loginItemChange {
                    let state = try await SnoopyLoginItemClient.request(["--set-login-item", loginItemChange ? "enabled" : "disabled"])
                    loginItemEdited = false
                    applyLoginItemStatus(state)
                }
                SnoopyPreferences.weatherEnabled = enabled
                SnoopyPreferences.weatherProvider = provider
                SnoopyPreferences.weatherRefreshHours = refreshHours
                SnoopyPreferences.weatherAutoLocation = autoLocation
                SnoopyPreferences.qweatherHost = host
                SnoopyPreferences.defaults.set(city, forKey: SnoopyPreferences.cityNameKey)
                SnoopyPreferences.menuBarIconVisible = showMenu
                SnoopyPreferences.wallpaperEnabled = wallpaper
                SnoopyPreferences.unifiedDisplaysEnabled = unifiedDisplays
                SnoopyPreferences.soundEnabled = sound
                SnoopyPreferences.wallpaperSoundEnabled = wallpaperSound
                SnoopyPreferences.soundVolume = volume
                SnoopyPreferences.defaults.synchronize()
                SnoopyCompanionBridge.send(command: command ?? "preferencesChanged")
                if let command { statusLabel.stringValue = command == "locate" ? L("正在定位…") : L("正在更新…") }
                keyDrafts.removeAll(); keyField.stringValue = ""; updateKeyPlaceholder(); busy = false; updateEnabledState()
                if close && loginItemStatus != "requiresApproval" { finish(returnCode: .OK) }
            } catch {
                busy = false; loginItemEdited = false; refreshLoginItem()
                updateEnabledState(); statusLabel.stringValue = error.localizedDescription
            }
        }
    }
    @objc private func save(_ sender: Any?) { persist(command: nil, close: true) }
    @objc private func refresh(_ sender: Any?) { persist(command: "refresh", close: false) }
    @objc private func openProject(_ sender: Any?) {
        NSWorkspace.shared.open(URL(string: "https://github.com/dingdangnao/Snoopy-Screensaver")!)
    }
    @objc private func locate(_ sender: Any?) {
        autoLocationButton.state = .on; updateEnabledState()
        persist(command: "locate", close: false)
    }
    @objc private func openAssets(_ sender: Any?) { SnoopyCompanionBridge.openAssetDirectory() }
    @objc private func cancel(_ sender: Any?) { finish(returnCode: .cancel) }
    func windowShouldClose(_ sender: NSWindow) -> Bool { if !busy { finish(returnCode: .cancel) }; return false }
    private func finish(returnCode: NSApplication.ModalResponse) {
        guard !busy else { return }
        loginQueryGeneration += 1
        keyDrafts.removeAll(); keyField.stringValue = ""
        usageHeartbeat?.invalidate(); usageHeartbeat = nil
        assetRetryTimer?.invalidate(); assetRetryTimer = nil
        assetCheckTask?.cancel(); assetCheckTask = nil
        credentialQueryGeneration += 1
        credentialCheckTask?.cancel(); credentialCheckTask = nil
        if let stateObserver { DistributedNotificationCenter.default().removeObserver(stateObserver); self.stateObserver = nil }
        SnoopyCompanionBridge.setUsage(id: usageID, active: false, kind: "settings")
        if let parent = panel.sheetParent { parent.endSheet(panel, returnCode: returnCode) }
        else { panel.orderOut(nil) }
        SnoopyCompanionBridge.send(command: "usageChanged")
    }
}
