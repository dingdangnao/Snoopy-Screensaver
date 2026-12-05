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
                        throw NSError(domain: "Snoopy", code: Int(process.terminationStatus),
                                      userInfo: [NSLocalizedDescriptionKey: result?["errorTitle"] as? String ?? L("开机启动设置失败")])
                    }
                    continuation.resume(returning: status)
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}

private final class SnoopyConfigurationWindow: NSWindow {
    /// Esc closes like the close button and Done.
    override func cancelOperation(_ sender: Any?) { performClose(sender) }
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

/// Lays the settings out from the top inside their scroll view.
private final class SnoopySettingsDocumentView: NSView {
    override var isFlipped: Bool { true }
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
        panel.title = L("Snoopy 设置")
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.delegate = self
        panel.contentView = SnoopyConfigurationBackgroundView(frame: panel.contentView?.bounds ?? .zero)
        let title = NSTextField(labelWithString: L("Snoopy 设置"))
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

/// A borderless button that shows the pointing hand, as links do.
private final class SnoopyLinkButton: NSButton {
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

/// One settings row: a title on the left, its controls on the right, and a
/// hairline above every row but the first one shown in its card.
private final class SnoopySettingsRowView: NSView {
    let titleView: NSTextField?
    private let controls: [NSControl]
    var showsSeparator = false { didSet { if showsSeparator != oldValue { needsDisplay = true } } }

    init(title: NSTextField?, leading: [NSView], trailing: [NSView], controls: [NSControl]) {
        titleView = title
        self.controls = controls
        super.init(frame: .zero)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        spacer.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let stack = NSStackView(views: leading + [spacer] + trailing)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.distribution = .fill
        stack.spacing = 8
        if leading.count > 1 { stack.setCustomSpacing(6, after: leading[0]) }
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let compact = heightAnchor.constraint(equalToConstant: 36)
        compact.priority = .defaultLow
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 6),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
            compact,
        ])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// A row whose controls are all unavailable dims its title to match.
    func syncEnabled() {
        guard let titleView, !controls.isEmpty else { return }
        titleView.textColor = controls.contains(where: \.isEnabled) ? .labelColor : .tertiaryLabelColor
    }
    override func draw(_ dirtyRect: NSRect) {
        guard showsSeparator else { return }
        let scale = window?.backingScaleFactor ?? 2
        NSColor.separatorColor.setFill()
        NSRect(x: 0, y: bounds.maxY - 1 / scale, width: bounds.width, height: 1 / scale).fill()
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
}

@MainActor
final class SnoopyConfigurationController: NSObject, NSWindowDelegate, NSTextFieldDelegate {
    private let panel: NSWindow
    private let usageID = UUID().uuidString
    private static let repository = "dingdangnao/Snoopy-Screensaver"
    private static let repositoryURL = URL(string: "https://github.com/\(repository)")!
    private var stateObserver: NSObjectProtocol?
    /// Displays connected or removed while the window is open.
    private var screenObserver: NSObjectProtocol?
    private var usageHeartbeat: Timer?
    private let weatherSwitch = NSSwitch()
    private let providerPopup = NSPopUpButton()
    private let keyField = NSSecureTextField(string: "")
    private let hostField = NSTextField(string: "")
    private let autoLocationSwitch = NSSwitch()
    private let cityField = NSTextField(string: "")
    private let frequencyPopup = NSPopUpButton()
    private let menuSwitch = NSSwitch()
    private let wallpaperSwitch = NSSwitch()
    private let powerSavingSwitch = NSSwitch()
    private let liveContinuitySwitch = NSSwitch()
    private let quietDesktopSwitch = NSSwitch()
    private let nightAppearancePopup = NSPopUpButton()
    private let nightModeValues = ["automatic", "dark", "system", "off"]
    private let unifiedDisplaysSwitch = NSSwitch()
    /// Shown after the sound titles while several displays play different scenes.
    private let saverSoundNote = NSTextField(labelWithString: L("（统一显示器关闭时不可用）"))
    private let wallpaperSoundNote = NSTextField(labelWithString: L("（统一显示器关闭时不可用）"))
    private let soundSwitch = NSSwitch()
    private let wallpaperSoundSwitch = NSSwitch()
    private let volumeSlider = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let loginItemSwitch = NSSwitch()
    private let loginSettingsButton = NSButton(title: L("登录项设置…"), target: nil, action: nil)
    private let quitButton = NSButton(title: L("退出 Snoopy"), target: nil, action: nil)
    private let updateButton = NSButton(title: L("检查更新…"), target: nil, action: nil)
    private let statusLabel = NSTextField(labelWithString: "")
    private let locationLabel = NSTextField(labelWithString: "")
    /// Every setting applies as it changes; Done only closes the window.
    private let doneButton = NSButton(title: L("完成"), target: nil, action: nil)
    private let refreshButton = NSButton(title: L("更新天气"), target: nil, action: nil)
    private let locateButton = NSButton(title: L("获取位置"), target: nil, action: nil)
    private var keyRow: SnoopySettingsRowView!
    /// Hidden while only one display is connected; the stored choice is kept.
    private var unifiedDisplaysRow: SnoopySettingsRowView!
    private var hostRow: NSView!
    private var cityRow: NSView!
    private var rows: [SnoopySettingsRowView] = []
    private var cards: [[SnoopySettingsRowView]] = []
    private var displayedProvider: SnoopyWeatherProvider = .openMeteo
    private var loadedQWeatherHost = ""
    /// Weather writes reach the companion in order: a key typed before
    /// Update Weather is stored before the refresh is requested.
    private var weatherWrites: Task<Void, Never>?
    private var contentStack: NSStackView?
    private var headerHeight: NSLayoutConstraint?
    private var credentialQueryGeneration = 0
    private var credentialCheckTask: Task<Void, Never>?
    private var generalSection: NSView!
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
    private var loginItemUpdating = false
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
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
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
    /// A titled row. `controls` decide when the title dims; by default every
    /// control on the right counts.
    private func row(_ text: String, detail: NSView? = nil, _ trailing: [NSView],
                     controls: [NSControl]? = nil) -> SnoopySettingsRowView {
        let label = NSTextField(labelWithString: text)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let owned = controls ?? trailing.compactMap { $0 as? NSControl }
        for control in owned where control.accessibilityLabel()?.isEmpty != false { control.setAccessibilityLabel(text) }
        let view = SnoopySettingsRowView(title: label, leading: [label] + (detail.map { [$0] } ?? []),
                                         trailing: trailing, controls: owned)
        rows.append(view)
        return view
    }
    /// A status line with its action button.
    private func statusRow(_ label: NSTextField, _ button: NSButton) -> SnoopySettingsRowView {
        let view = SnoopySettingsRowView(title: nil, leading: [label], trailing: [button], controls: [])
        rows.append(view)
        return view
    }
    private func section(_ heading: String, identifier: String, rows: [SnoopySettingsRowView]) -> NSView {
        let card = SnoopySettingsCardView()
        let contents = NSStackView(views: rows)
        contents.orientation = .vertical
        contents.alignment = .leading
        contents.spacing = 0
        contents.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(contents)
        NSLayoutConstraint.activate([
            contents.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            contents.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            contents.topAnchor.constraint(equalTo: card.topAnchor, constant: 2),
            contents.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -2),
        ])
        for view in rows { view.widthAnchor.constraint(equalTo: contents.widthAnchor).isActive = true }
        cards.append(rows)
        let stack = NSStackView(views: [title(heading), card])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.identifier = NSUserInterfaceItemIdentifier(identifier)
        card.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }
    private func updateSeparators() {
        for card in cards {
            var first = true
            for row in card where !row.isHidden { row.showsSeparator = !first; first = false }
        }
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
    private func buildHeader() -> NSView {
        let bundledImage = Bundle(for: Self.self).url(forResource: "SettingsHeader", withExtension: "png")
        let sourceImage = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/SettingsHeader.png")
        let image = NSImage(contentsOf: bundledImage ?? sourceImage)
        let artwork = NSImageView(image: image ?? NSImage())
        artwork.imageScaling = .scaleProportionallyUpOrDown
        artwork.setAccessibilityLabel("Snoopy")
        artwork.wantsLayer = true
        artwork.layer?.cornerRadius = 10
        artwork.layer?.masksToBounds = true
        let title = NSTextField(labelWithString: "Snoopy Screen Saver")
        title.identifier = NSUserInterfaceItemIdentifier("settings.productName")
        title.font = .systemFont(ofSize: 18, weight: .semibold)
        let sourceInfo = sourceImage.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App/Info.plist")
        let versionString = Bundle(for: Self.self).object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? (try? Data(contentsOf: sourceInfo)).flatMap {
                (try? PropertyListSerialization.propertyList(from: $0, format: nil)) as? [String: Any]
            }?["CFBundleShortVersionString"] as? String ?? "—"
        let version = NSTextField(labelWithString: "v\(versionString)")
        version.identifier = NSUserInterfaceItemIdentifier("settings.version")
        version.font = .systemFont(ofSize: 12)
        version.textColor = .secondaryLabelColor
        let bundledMark = Bundle(for: Self.self).url(forResource: "GitHub", withExtension: "svg")
        let sourceMark = sourceImage.deletingLastPathComponent().appendingPathComponent("Icons/GitHub.svg")
        let mark = NSImage(contentsOf: bundledMark ?? sourceMark) ?? NSImage()
        mark.size = NSSize(width: 14, height: 14)
        mark.isTemplate = true
        // The mark and the repository name are one link.
        let project = SnoopyLinkButton(title: "", image: mark, target: self, action: #selector(openProject(_:)))
        project.identifier = NSUserInterfaceItemIdentifier("settings.github")
        project.isBordered = false
        project.imagePosition = .imageLeading
        project.imageHugsTitle = true
        project.contentTintColor = .secondaryLabelColor
        project.attributedTitle = NSAttributedString(string: " " + Self.repository, attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor,
        ])
        project.toolTip = Self.repositoryURL.absoluteString
        project.setAccessibilityLabel("GitHub \(Self.repository)")
        let info = NSStackView(views: [title, version, project])
        info.orientation = .vertical; info.alignment = .leading; info.spacing = 4
        info.setCustomSpacing(6, after: version)
        let header = horizontal([artwork, info, NSView()], spacing: 16)
        header.identifier = NSUserInterfaceItemIdentifier("settings.header")
        headerHeight = artwork.heightAnchor.constraint(equalToConstant: 84)
        let aspect = image.map { $0.size.width / max(1, $0.size.height) } ?? 1.778
        NSLayoutConstraint.activate([
            headerHeight!,
            artwork.widthAnchor.constraint(equalTo: artwork.heightAnchor, multiplier: aspect),
        ])
        return header
    }
    private func buildInterface() {
        panel.title = L("Snoopy 设置"); panel.isOpaque = true; panel.backgroundColor = .windowBackgroundColor
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .normal
        // The window is kept between openings; without this, reopening it
        // switches back to the desktop (Space) where it was first shown.
        panel.collectionBehavior = [.moveToActiveSpace, .managed, .participatesInCycle]
        panel.isExcludedFromWindowsMenu = false
        panel.sharingType = .readOnly
        panel.contentView = SnoopyConfigurationBackgroundView(frame: panel.contentView?.bounds ?? .zero)
        for toggle in [weatherSwitch, autoLocationSwitch, menuSwitch, wallpaperSwitch, powerSavingSwitch, liveContinuitySwitch, quietDesktopSwitch,
                       unifiedDisplaysSwitch, loginItemSwitch, soundSwitch, wallpaperSoundSwitch] {
            toggle.controlSize = .small
            toggle.target = self
        }
        // Every choice applies as it is made.
        for toggle in [menuSwitch, wallpaperSwitch, powerSavingSwitch, liveContinuitySwitch, quietDesktopSwitch, unifiedDisplaysSwitch,
                       soundSwitch, wallpaperSoundSwitch] {
            toggle.action = #selector(applyDisplaySettings(_:))
        }
        loginItemSwitch.action = #selector(changeLoginItem(_:))
        weatherSwitch.action = #selector(changeWeatherEnabled(_:))
        autoLocationSwitch.action = #selector(changeAutoLocation(_:))
        volumeSlider.target = self; volumeSlider.action = #selector(changeVolume(_:))
        soundSwitch.identifier = NSUserInterfaceItemIdentifier("settings.sound.screenSaver")
        wallpaperSoundSwitch.identifier = NSUserInterfaceItemIdentifier("settings.sound.wallpaper")
        powerSavingSwitch.identifier = NSUserInterfaceItemIdentifier("settings.wallpaper.powerSaving")
        quietDesktopSwitch.identifier = NSUserInterfaceItemIdentifier("settings.wallpaper.quiet")
        nightAppearancePopup.addItems(withTitles: [L("自动（18:00–06:00）"), L("始终暗色"), L("跟随系统外观"), L("关闭")])
        nightAppearancePopup.target = self
        nightAppearancePopup.action = #selector(applyDisplaySettings(_:))
        nightAppearancePopup.identifier = NSUserInterfaceItemIdentifier("settings.wallpaper.night")
        volumeSlider.identifier = NSUserInterfaceItemIdentifier("settings.sound.volume")
        volumeSlider.isContinuous = true
        volumeSlider.controlSize = .small
        volumeSlider.setAccessibilityLabel(L("音量"))
        volumeSlider.widthAnchor.constraint(equalToConstant: 180).isActive = true
        func speaker(_ name: String) -> NSImageView {
            let icon = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
            icon.contentTintColor = .secondaryLabelColor
            icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
            icon.setContentHuggingPriority(.required, for: .horizontal)
            return icon
        }
        providerPopup.addItems(withTitles: SnoopyWeatherProvider.allCases.map(\.title))
        providerPopup.target = self; providerPopup.action = #selector(changeProvider(_:))
        frequencyPopup.addItems(withTitles: SnoopyPreferences.refreshHourChoices.map {
            $0 == 1 ? L("1 小时") : String(format: L("%ld 小时"), $0)
        })
        frequencyPopup.target = self; frequencyPopup.action = #selector(changeFrequency(_:))
        for popup in [providerPopup, frequencyPopup] {
            popup.widthAnchor.constraint(equalToConstant: 150).isActive = true
        }
        cityField.placeholderString = L("城市")
        hostField.placeholderString = "xxxxxxxx.qweatherapi.com"
        keyField.placeholderString = L("API Key")
        // Typed values are saved when the field loses focus or Return is pressed.
        for field in [keyField, hostField, cityField] {
            field.bezelStyle = .roundedBezel
            field.font = .systemFont(ofSize: 13)
            field.delegate = self
            field.widthAnchor.constraint(equalToConstant: 250).isActive = true
        }
        locateButton.target = self; locateButton.action = #selector(locate(_:))
        refreshButton.target = self; refreshButton.action = #selector(refresh(_:))
        loginSettingsButton.target = self; loginSettingsButton.action = #selector(openLoginSettings(_:))
        loginSettingsButton.isHidden = true
        quitButton.target = self; quitButton.action = #selector(quit(_:))
        updateButton.target = self; updateButton.action = #selector(checkForUpdates(_:))
        updateButton.identifier = NSUserInterfaceItemIdentifier("settings.checkForUpdates")
        quitButton.attributedTitle = NSAttributedString(string: L("退出 Snoopy"), attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize), .foregroundColor: NSColor.systemRed,
        ])
        doneButton.target = self; doneButton.action = #selector(done(_:)); doneButton.keyEquivalent = "\r"
        for button in [doneButton, quitButton, refreshButton, locateButton, loginSettingsButton, updateButton] { button.bezelStyle = .rounded }
        for button in [refreshButton, locateButton, loginSettingsButton, updateButton] { button.controlSize = .small }
        for note in [saverSoundNote, wallpaperSoundNote] {
            note.font = .systemFont(ofSize: 11)
            note.textColor = .secondaryLabelColor
            note.lineBreakMode = .byTruncatingTail
            note.allowsExpansionToolTips = true
            note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        for label in [locationLabel, statusLabel] {
            label.font = .systemFont(ofSize: 12)
            label.textColor = .secondaryLabelColor
            // Translated status lines can be longer than the row; hovering shows them in full.
            label.allowsExpansionToolTips = true
            label.setContentHuggingPriority(.defaultLow, for: .horizontal)
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        locationLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.lineBreakMode = .byTruncatingTail

        generalSection = section(L("通用"), identifier: "settings.general", rows: [
            row(L("显示菜单栏图标"), [menuSwitch]),
            row(L("开机启动"), [loginSettingsButton, loginItemSwitch], controls: [loginItemSwitch]),
            row(L("软件更新"), [updateButton]),
        ])
        unifiedDisplaysRow = row(L("统一显示器"), [unifiedDisplaysSwitch])
        displaySection = section(L("显示与声音"), identifier: "settings.display", rows: [
            row(L("动态桌面"), [wallpaperSwitch]),
            row(L("桌面与屏保连续播放（实验）"), [liveContinuitySwitch]),
            row(L("工作时暂停，回桌面播放一段"), [quietDesktopSwitch]),
            row(L("夜间外观"), [nightAppearancePopup]),
            row(L("使用电池时开启省电模式"), [powerSavingSwitch]),
            unifiedDisplaysRow,
            row(L("屏保声音"), detail: saverSoundNote, [soundSwitch]),
            row(L("动态桌面声音"), detail: wallpaperSoundNote, [wallpaperSoundSwitch]),
            row(L("音量"), [speaker("speaker.fill"), volumeSlider, speaker("speaker.wave.3.fill")], controls: [volumeSlider]),
        ])
        let keyView = row(L("API Key"), [keyField]); keyRow = keyView
        let hostView = row(L("API Host"), [hostField]); hostRow = hostView
        let cityView = row(L("城市"), [cityField]); cityRow = cityView
        weatherSection = section(L("天气"), identifier: "settings.weather", rows: [
            row(L("天气联动"), [weatherSwitch]),
            row(L("天气平台"), [providerPopup]), keyView, hostView,
            row(L("更新频率"), [frequencyPopup]),
            row(L("跟随系统位置"), [autoLocationSwitch]), cityView,
            statusRow(locationLabel, locateButton),
            statusRow(statusLabel, refreshButton),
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
        let header = buildHeader()
        let stack = NSStackView(views: [header, generalSection, displaySection, weatherSection, missingAssetsSection, loading])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 18
        stack.setCustomSpacing(22, after: header)
        contentStack = stack
        stack.translatesAutoresizingMaskIntoConstraints = false
        let actions = horizontal([quitButton, NSView(), doneButton], spacing: 10)
        actions.identifier = NSUserInterfaceItemIdentifier("settings.footer")
        actions.translatesAutoresizingMaskIntoConstraints = false
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        // On a display shorter than the settings, they scroll above a fixed footer.
        let document = SnoopySettingsDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        let scroll = NSScrollView()
        scroll.identifier = NSUserInterfaceItemIdentifier("settings.scroll")
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.documentView = document
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let content = panel.contentView!
        content.addSubview(scroll)
        content.addSubview(separator)
        content.addSubview(actions)
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -20),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: separator.topAnchor),
            separator.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: actions.topAnchor, constant: -14),
            actions.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            actions.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            actions.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        for view in stack.arrangedSubviews { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        updateAssetPresentation()
    }
    private func updateAssetPresentation() {
        let available = assetAvailability == true
        generalSection.isHidden = !available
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
    private var storedCity: String { SnoopyPreferences.defaults.string(forKey: SnoopyPreferences.cityNameKey) ?? "" }
    private func reload() {
        SnoopyPreferences.defaults.synchronize()
        weatherSwitch.state = SnoopyPreferences.weatherEnabled ? .on : .off
        providerPopup.selectItem(at: SnoopyWeatherProvider.allCases.firstIndex(of: SnoopyPreferences.weatherProvider) ?? 0)
        displayedProvider = selectedProvider
        frequencyPopup.selectItem(at: SnoopyPreferences.refreshHourChoices.firstIndex(of: SnoopyPreferences.weatherRefreshHours) ?? 0)
        hostField.stringValue = SnoopyPreferences.qweatherHost
        loadedQWeatherHost = hostField.stringValue
        autoLocationSwitch.state = SnoopyPreferences.weatherAutoLocation ? .on : .off
        cityField.stringValue = storedCity
        menuSwitch.state = SnoopyPreferences.menuBarIconVisible ? .on : .off
        wallpaperSwitch.state = SnoopyPreferences.wallpaperEnabled ? .on : .off
        powerSavingSwitch.state = SnoopyPreferences.wallpaperPowerSavingOnBattery ? .on : .off
        liveContinuitySwitch.state = SnoopyPreferences.liveContinuityEnabled ? .on : .off
        quietDesktopSwitch.state = SnoopyPreferences.quietDesktopEnabled ? .on : .off
        nightAppearancePopup.selectItem(at: nightModeValues.firstIndex(of: SnoopyPreferences.nightAppearance) ?? 3)
        unifiedDisplaysSwitch.state = SnoopyPreferences.unifiedDisplaysEnabled ? .on : .off
        soundSwitch.state = SnoopyPreferences.soundEnabled ? .on : .off
        wallpaperSoundSwitch.state = SnoopyPreferences.wallpaperSoundEnabled ? .on : .off
        volumeSlider.doubleValue = SnoopyPreferences.soundVolume
        loginItemEdited = false
        refreshLoginItem()
        keyField.stringValue = ""; updateKeyPlaceholder(); updateStatus(); updateEnabledState()
        refreshAssetAvailability()
    }
    private func updateKeyPlaceholder() {
        let title = selectedProvider == .caiyun ? L("Token") : L("API Key")
        keyRow?.titleView?.stringValue = title
        keyField.setAccessibilityLabel(title)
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

    // MARK: Weather, saved as it changes

    /// Tells the companion after the writes queued before it have finished.
    private func weatherChanged(_ command: String = "preferencesChanged") {
        SnoopyPreferences.defaults.synchronize()
        let previous = weatherWrites
        weatherWrites = Task { @MainActor in
            await previous?.value
            SnoopyCompanionBridge.send(command: command)
        }
    }
    private func commitKey(for provider: SnoopyWeatherProvider) {
        let key = keyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        keyField.stringValue = ""
        guard provider.requiresKey, !key.isEmpty else { return }
        keyField.placeholderString = L("正在保存…")
        let previous = weatherWrites
        weatherWrites = Task { @MainActor [weak self] in
            await previous?.value
            do {
                try await SnoopyCompanionBridge.storeCredential(provider: provider.rawValue, key: key)
                SnoopyCompanionBridge.send(command: "preferencesChanged")
            } catch {
                self?.statusLabel.stringValue = error.localizedDescription
            }
            self?.updateKeyPlaceholder()
        }
    }
    private func commitHost() {
        let host = hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard host != SnoopyPreferences.qweatherHost else { return }
        if !host.isEmpty {
            do { _ = try SnoopyWeatherClient.normalizedQWeatherHost(host) }
            catch { statusLabel.stringValue = error.localizedDescription; return }
        }
        SnoopyPreferences.qweatherHost = host
        hostField.stringValue = host; loadedQWeatherHost = host
        weatherChanged()
    }
    private func commitCity() {
        let city = cityField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard city != storedCity else { return }
        guard city.count >= 2 else {
            statusLabel.stringValue = SnoopyWeatherError.invalidCity.localizedDescription; return
        }
        SnoopyPreferences.defaults.set(city, forKey: SnoopyPreferences.cityNameKey)
        cityField.stringValue = city
        weatherChanged()
    }
    /// Ends any field edit, which saves what was typed.
    private func commitEdits() { panel.makeFirstResponder(nil) }
    func controlTextDidEndEditing(_ notification: Notification) {
        switch notification.object as? NSTextField {
        case keyField: commitKey(for: displayedProvider)
        case hostField: commitHost()
        case cityField: commitCity()
        default: break
        }
    }
    @objc private func changeWeatherEnabled(_ sender: Any?) {
        SnoopyPreferences.weatherEnabled = weatherSwitch.state == .on
        updateEnabledState(); weatherChanged()
    }
    @objc private func changeProvider(_ sender: Any?) {
        // A key being typed belongs to the service it was typed for.
        commitKey(for: displayedProvider)
        displayedProvider = selectedProvider
        SnoopyPreferences.weatherProvider = displayedProvider
        updateKeyPlaceholder(); updateEnabledState(); weatherChanged()
    }
    @objc private func changeFrequency(_ sender: Any?) {
        SnoopyPreferences.weatherRefreshHours = SnoopyPreferences.refreshHourChoices[max(0, frequencyPopup.indexOfSelectedItem)]
        weatherChanged()
    }
    @objc private func changeAutoLocation(_ sender: Any?) {
        let automatic = autoLocationSwitch.state == .on
        SnoopyPreferences.weatherAutoLocation = automatic
        updateEnabledState()
        // A manual location needs a city first; ask for it before refreshing.
        if !automatic && storedCity.count < 2 {
            SnoopyPreferences.defaults.synchronize()
            panel.makeFirstResponder(cityField)
            return
        }
        weatherChanged()
    }
    @objc private func refresh(_ sender: Any?) {
        commitEdits()
        statusLabel.stringValue = L("正在更新…")
        weatherChanged("refresh")
    }
    @objc private func locate(_ sender: Any?) {
        commitEdits()
        autoLocationSwitch.state = .on
        SnoopyPreferences.weatherAutoLocation = true
        updateEnabledState()
        statusLabel.stringValue = L("正在定位…")
        weatherChanged("locate")
    }

    // MARK: Display, sound and login item

    @objc private func applyDisplaySettings(_ sender: Any?) {
        updateEnabledState()
        SnoopyPreferences.menuBarIconVisible = menuSwitch.state == .on
        SnoopyPreferences.wallpaperEnabled = wallpaperSwitch.state == .on
        SnoopyPreferences.wallpaperPowerSavingOnBattery = powerSavingSwitch.state == .on
        SnoopyPreferences.liveContinuityEnabled = liveContinuitySwitch.state == .on
        SnoopyPreferences.quietDesktopEnabled = quietDesktopSwitch.state == .on
        SnoopyPreferences.nightAppearance = nightModeValues[max(0, nightAppearancePopup.indexOfSelectedItem)]
        SnoopyPreferences.unifiedDisplaysEnabled = unifiedDisplaysSwitch.state == .on
        SnoopyPreferences.soundEnabled = soundSwitch.state == .on
        SnoopyPreferences.wallpaperSoundEnabled = wallpaperSoundSwitch.state == .on
        SnoopyPreferences.defaults.synchronize()
        SnoopyCompanionBridge.send(command: "displayPreferencesChanged")
        SnoopyCompanionBridge.postSoundSettingsChanged()
    }
    /// Continuous: playing views follow the slider without a command per step.
    @objc private func changeVolume(_ sender: Any?) {
        SnoopyPreferences.soundVolume = volumeSlider.doubleValue
        SnoopyPreferences.defaults.synchronize()
        SnoopyCompanionBridge.postSoundSettingsChanged()
    }
    @objc private func changeLoginItem(_ sender: Any?) {
        let enable = loginItemSwitch.state == .on
        loginItemEdited = true; loginItemUpdating = true; updateEnabledState()
        Task {
            do {
                let state = try await SnoopyLoginItemClient.request(["--set-login-item", enable ? "enabled" : "disabled"])
                loginItemEdited = false; loginItemUpdating = false
                applyLoginItemStatus(state)
            } catch {
                loginItemEdited = false; loginItemUpdating = false
                statusLabel.stringValue = error.localizedDescription
                refreshLoginItem()
            }
        }
    }
    @objc private func openLoginSettings(_ sender: Any?) {
        SnoopyCompanionBridge.send(command: "openLoginItemSettings")
    }
    /// The companion checks, so the result appears in front of this window
    /// whichever process shows it.
    @objc private func checkForUpdates(_ sender: Any?) {
        SnoopyCompanionBridge.send(command: "checkForUpdates")
    }
    @objc private func quit(_ sender: Any?) {
        finish(returnCode: .cancel)
        SnoopyCompanionBridge.send(command: "quit")
    }
    private func refreshLoginItem() {
        guard !loginItemEdited else { return }
        loginQueryGeneration += 1
        let generation = loginQueryGeneration
        Task {
            let state = try? await SnoopyLoginItemClient.request(["--login-item-status"])
            guard generation == loginQueryGeneration, !loginItemEdited else { return }
            applyLoginItemStatus(state ?? "unavailable")
        }
    }
    private func applyLoginItemStatus(_ state: String) {
        loginItemStatus = state
        // Registered but awaiting approval in System Settings counts as on.
        loginItemSwitch.state = state == "enabled" || state == "requiresApproval" ? .on : .off
        loginSettingsButton.isHidden = state != "requiresApproval"
        updateEnabledState()
    }
    private func updateEnabledState() {
        let available = assetAvailability == true
        let weather = available && weatherSwitch.state == .on
        providerPopup.isEnabled = weather; keyField.isEnabled = weather; hostField.isEnabled = weather
        autoLocationSwitch.isEnabled = weather; frequencyPopup.isEnabled = weather
        cityField.isEnabled = weather && autoLocationSwitch.state != .on
        locateButton.isEnabled = weather; refreshButton.isEnabled = weather
        // The wallpaper's sound follows the wallpaper; its own choice is kept.
        let wallpaperSound = wallpaperSwitch.state == .on && wallpaperSoundSwitch.state == .on
        // Several displays play sound only while they show the same scene.
        let displayCount = NSScreen.screens.count
        let soundAllowed = SnoopyPreferences.soundAllowed(
            unifiedDisplays: unifiedDisplaysSwitch.state == .on, displayCount: displayCount)
        unifiedDisplaysRow.isHidden = displayCount <= 1
        soundSwitch.isEnabled = soundAllowed
        wallpaperSoundSwitch.isEnabled = soundAllowed && wallpaperSwitch.state == .on
        liveContinuitySwitch.isEnabled = wallpaperSwitch.state == .on
        quietDesktopSwitch.isEnabled = wallpaperSwitch.state == .on
        powerSavingSwitch.isEnabled = wallpaperSwitch.state == .on && liveContinuitySwitch.state == .off
        volumeSlider.isEnabled = soundAllowed && (soundSwitch.state == .on || wallpaperSound)
        saverSoundNote.isHidden = soundAllowed; wallpaperSoundNote.isHidden = soundAllowed
        loginItemSwitch.isEnabled = !loginItemUpdating
            && ["enabled", "notRegistered", "notFound", "requiresApproval"].contains(loginItemStatus ?? "")
        keyRow.isHidden = !selectedProvider.requiresKey
        hostRow.isHidden = selectedProvider != .qweather
        cityRow.isHidden = autoLocationSwitch.state == .on
        rows.forEach { $0.syncEnabled() }
        updateSeparators()
        if let stack = contentStack {
            panel.contentView?.layoutSubtreeIfNeeded()
            if let headerHeight, let screen = panel.screen ?? NSScreen.main {
                // Keep every control on screen when the selected weather service
                // adds rows. The artwork always keeps its original aspect ratio.
                let bodyHeight = stack.fittingSize.height - headerHeight.constant + 100
                // Mid-layout the content view can already be taller than the frame.
                let chrome = panel.frame.height - panel.contentRect(forFrameRect: panel.frame).height
                let room = screen.visibleFrame.height - chrome - 24 - bodyHeight
                headerHeight.constant = max(40, min(84, room))
                panel.contentView?.layoutSubtreeIfNeeded()
            }
            // Never taller than the screen: the footer stays visible and the settings scroll.
            var height = max(340, stack.fittingSize.height + 100)
            if let screen = panel.screen ?? NSScreen.main {
                let chrome = panel.frame.height - panel.contentRect(forFrameRect: panel.frame).height
                height = min(height, screen.visibleFrame.height - chrome - 24)
            }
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
                    guard let self else { return }
                    self.updateStatus(); self.updateKeyPlaceholder(); self.refreshLoginItem()
                }
            }
        }
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.updateEnabledState() }
            }
        }
    }
    @objc private func done(_ sender: Any?) { finish(returnCode: .OK) }
    @objc private func openProject(_ sender: Any?) {
        NSWorkspace.shared.open(Self.repositoryURL)
    }
    @objc private func openAssets(_ sender: Any?) { SnoopyCompanionBridge.openAssetDirectory() }
    func windowShouldClose(_ sender: NSWindow) -> Bool { finish(returnCode: .cancel); return false }
    /// Done, Esc and the close button all keep what was typed: ending the
    /// field edit saves it before the window goes away.
    private func finish(returnCode: NSApplication.ModalResponse) {
        commitEdits()
        loginQueryGeneration += 1
        keyField.stringValue = ""
        usageHeartbeat?.invalidate(); usageHeartbeat = nil
        assetRetryTimer?.invalidate(); assetRetryTimer = nil
        assetCheckTask?.cancel(); assetCheckTask = nil
        credentialQueryGeneration += 1
        credentialCheckTask?.cancel(); credentialCheckTask = nil
        if let stateObserver { DistributedNotificationCenter.default().removeObserver(stateObserver); self.stateObserver = nil }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver); self.screenObserver = nil }
        SnoopyCompanionBridge.setUsage(id: usageID, active: false, kind: "settings")
        if let parent = panel.sheetParent { parent.endSheet(panel, returnCode: returnCode) }
        else { panel.orderOut(nil) }
        SnoopyCompanionBridge.send(command: "usageChanged")
    }
}
