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
        let process = Process()
        let stateLock = NSLock()
        var cancelled = false
        var started = false
        let terminateProcess: () -> Void = {
            stateLock.lock()
            let shouldTerminate = started && process.isRunning
            let pid = process.processIdentifier
            stateLock.unlock()
            guard shouldTerminate else { return }
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
                stateLock.lock()
                let stillRunning = process.isRunning
                stateLock.unlock()
                if stillRunning, pid > 0 { kill(pid, SIGKILL) }
            }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    stateLock.lock()
                    if cancelled {
                        stateLock.unlock()
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    stateLock.unlock()
                    let output = Pipe()
                    process.executableURL = executable
                    process.arguments = arguments
                    process.standardOutput = output
                    process.standardError = FileHandle.nullDevice
                    do {
                        try process.run()
                        stateLock.lock()
                        started = true
                        let alreadyCancelled = cancelled
                        stateLock.unlock()
                        if alreadyCancelled { terminateProcess() }
                        let killEscalation = DispatchWorkItem {
                            stateLock.lock()
                            let stillRunning = process.isRunning
                            let pid = process.processIdentifier
                            stateLock.unlock()
                            if stillRunning, pid > 0 { kill(pid, SIGKILL) }
                        }
                        let timeout = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                        timeout.schedule(deadline: .now() + 15)
                        timeout.setEventHandler {
                            stateLock.lock()
                            let stillRunning = process.isRunning
                            stateLock.unlock()
                            guard stillRunning else { return }
                            process.terminate()
                            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3, execute: killEscalation)
                        }
                        timeout.resume()
                        defer {
                            timeout.cancel()
                            killEscalation.cancel()
                        }
                        let data = try output.fileHandleForReading.readToEnd() ?? Data()
                        process.waitUntilExit()
                        let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                        guard process.terminationStatus == 0, let status = result?["status"] as? String else {
                            throw NSError(domain: "Snoopy", code: Int(process.terminationStatus),
                                          userInfo: [NSLocalizedDescriptionKey: result?["errorTitle"] as? String ?? L("开机启动设置失败")])
                        }
                        continuation.resume(returning: status)
                    } catch {
                        if started && process.isRunning {
                            process.terminate()
                            process.waitUntilExit()
                        }
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            stateLock.lock()
            cancelled = true
            stateLock.unlock()
            terminateProcess()
        }
    }
}

private final class SnoopyConfigurationWindow: NSWindow {
    /// Esc closes like the close button and Done.
    override func cancelOperation(_ sender: Any?) { performClose(sender) }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        // Menu-bar and saver hosts may not supply an Edit menu. Support
        // standard editing shortcuts in text fields and selectable labels.
        guard event.type == .keyDown,
              let key = event.charactersIgnoringModifiers?.lowercased(),
              let editor = firstResponder as? NSTextView,
              editor.isFieldEditor else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if flags == .command {
            switch key {
            case "v" where editor.isEditable: editor.paste(self); return true
            case "c": editor.copy(self); return true
            case "x" where editor.isEditable: editor.cut(self); return true
            case "a": editor.selectAll(self); return true
            case "z" where editor.isEditable: editor.undoManager?.undo(); return true
            default: return false
            }
        } else if flags == [.command, .shift], key == "z", editor.isEditable {
            editor.undoManager?.redo()
            return true
        }
        return false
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
            stack.bottomAnchor.constraint(lessThanOrEqualTo: panel.contentView!.bottomAnchor, constant: -20),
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
            let keyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification, object: panel, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.openIfPresented(generation: currentGeneration) }
            }
            let sheetObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willBeginSheetNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.openIfPresented(generation: currentGeneration) }
            }
            presentationObservers.append(contentsOf: [keyObserver, sheetObserver])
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

/// Walks through what System Settings needs for the system wallpaper:
/// Snoopy as the wallpaper, then the screen saver on Automatic. Each step
/// can be skipped, and one already done is passed over. A step done in
/// System Settings advances the guide when `refresh()` sees it.
@MainActor
private final class SnoopyWallpaperSetupGuide: NSObject {
    private enum Step { case wallpaper, screenSaver, finished }

    let sheet: NSWindow
    private var step: Step = .wallpaper
    private var skipped = false
    private let icon = NSImageView()
    private let progress = NSTextField(labelWithString: "")
    private let heading = NSTextField(labelWithString: "")
    private let body = NSTextField(wrappingLabelWithString: "")
    private let skipButton = NSButton(title: L("跳过"), target: nil, action: nil)
    private let primaryButton = NSButton(title: "", target: nil, action: nil)
    private let onClose: () -> Void

    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
        sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 200),
                         styleMask: [.titled], backing: .buffered, defer: true)
        super.init()
        icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 30, weight: .regular)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        progress.font = .systemFont(ofSize: 11)
        progress.textColor = .secondaryLabelColor
        heading.font = .boldSystemFont(ofSize: 14)
        body.font = .systemFont(ofSize: 12)
        body.isSelectable = false
        body.preferredMaxLayoutWidth = 340
        for button in [skipButton, primaryButton] { button.bezelStyle = .rounded; button.target = self }
        skipButton.action = #selector(skip(_:))
        primaryButton.action = #selector(primary(_:))
        primaryButton.keyEquivalent = "\r"
        skipButton.keyEquivalent = "\u{1b}"
        skipButton.identifier = NSUserInterfaceItemIdentifier("settings.wallpaper.guide.skip")
        primaryButton.identifier = NSUserInterfaceItemIdentifier("settings.wallpaper.guide.primary")

        let text = NSStackView(views: [progress, heading, body])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 6
        let top = NSStackView(views: [icon, text])
        top.orientation = .horizontal
        top.alignment = .top
        top.spacing = 14
        let buttons = NSStackView(views: [NSView(), skipButton, primaryButton])
        buttons.orientation = .horizontal
        buttons.spacing = 10
        let content = NSStackView(views: [top, buttons])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 18
        content.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 18, right: 20)
        content.translatesAutoresizingMaskIntoConstraints = false
        body.widthAnchor.constraint(equalToConstant: 340).isActive = true
        buttons.widthAnchor.constraint(equalTo: top.widthAnchor).isActive = true
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 440, height: 200))
        root.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            content.topAnchor.constraint(equalTo: root.topAnchor),
            content.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        sheet.contentView = root
        sheet.identifier = NSUserInterfaceItemIdentifier("settings.wallpaper.guide")
    }

    /// Starts at the first step not yet done; false when nothing is left.
    func begin() -> Bool {
        step = .wallpaper
        skipped = false
        advancePastDone()
        guard step != .finished else { return false }
        present()
        return true
    }

    func dismiss() {
        sheet.sheetParent?.endSheet(sheet)
        onClose()
    }

    /// Called when what System Settings shows may have changed.
    func refresh() {
        guard step != .finished else { return }
        let before = step
        advancePastDone()
        if step != before { present() }
    }

    private func advancePastDone() {
        let selection = SnoopySystemWallpaper.selection
        if step == .wallpaper, selection.desktop { step = .screenSaver }
        if step == .screenSaver, selection.screenSaver { step = .finished }
    }

    private func present() {
        let symbol: String
        switch step {
        case .wallpaper:
            symbol = "photo.on.rectangle"
            progress.stringValue = String(format: L("第 %d 步，共 %d 步"), 1, 2)
            heading.stringValue = L("把 Snoopy 设为墙纸")
            body.stringValue = L("在系统设置的“墙纸”中选择 Snoopy，桌面就会开始播放。")
            primaryButton.title = L("打开墙纸设置…")
        case .screenSaver:
            symbol = "moon.zzz"
            progress.stringValue = String(format: L("第 %d 步，共 %d 步"), 2, 2)
            heading.stringValue = L("把屏幕保护程序设为“自动”")
            body.stringValue = L("在系统设置的“屏幕保护程序”中选择“自动”，锁屏和屏保会接着桌面上的画面继续播放。")
            primaryButton.title = L("打开屏幕保护程序设置…")
        case .finished:
            symbol = skipped ? "info.circle" : "checkmark.circle"
            progress.stringValue = ""
            heading.stringValue = skipped ? L("稍后也可以设置") : L("设置完成")
            body.stringValue = skipped
                ? L("没设置好时，“播放方式”旁会出现提示图标，点它就能继续设置。")
                : L("桌面、锁屏和屏保现在是同一段连续的播放。")
            primaryButton.title = L("完成")
        }
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.contentTintColor = step == .finished && !skipped ? .systemGreen : .controlAccentColor
        progress.isHidden = step == .finished
        skipButton.isHidden = step == .finished
        skipButton.keyEquivalent = step == .finished ? "" : "\u{1b}"
        primaryButton.keyEquivalent = step == .finished ? "\r" : "\r"
        sheet.contentView?.layoutSubtreeIfNeeded()
        if let size = sheet.contentView?.fittingSize { sheet.setContentSize(size) }
    }

    @objc private func skip(_ sender: Any?) {
        skipped = true
        step = step == .wallpaper ? .screenSaver : .finished
        advancePastDone()
        present()
    }

    @objc private func primary(_ sender: Any?) {
        switch step {
        case .wallpaper: SnoopySystemWallpaper.openSettings()
        case .screenSaver: SnoopySystemWallpaper.openScreenSaverSettings()
        case .finished:
            sheet.sheetParent?.endSheet(sheet)
            onClose()
        }
    }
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
    private let uninstallButton = NSButton(title: L("卸载 Snoopy…"), target: nil, action: nil)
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
    /// macOS 26 and later: the screen saver with the app's own desktop
    /// windows, or the system wallpaper.
    private let wallpaperModePopup = NSPopUpButton()
    /// Shown in the system wallpaper way until Snoopy is the wallpaper
    /// (red) and the screen saver is Automatic (yellow).
    private let wallpaperSetupIndicator = NSButton()
    private let wallpaperModeInfoButton = NSButton()
    private var wallpaperModeRow: SnoopySettingsRowView!
    /// What System Settings shows, with the way there.
    private var dynamicDesktopRow: SnoopySettingsRowView!
    private var wallpaperSoundRow: SnoopySettingsRowView!
    private var hostRow: NSView!
    private var cityRow: NSView!
    private var rows: [SnoopySettingsRowView] = []
    private var cards: [[SnoopySettingsRowView]] = []
    private var displayedProvider: SnoopyWeatherProvider = .openMeteo
    private var loadedQWeatherHost = ""
    private var savingCredentialProvider: SnoopyWeatherProvider?
    private var lastPlaceholderProvider: SnoopyWeatherProvider?
    private var lastVolumeNotificationAt: TimeInterval = 0
    private var pendingVolumePost: DispatchWorkItem?
    /// Weather writes reach the companion in order: a key typed before
    /// Update Weather is stored before the refresh is requested.
    private var weatherWrites: Task<Void, Never>?
    private var contentStack: NSStackView?
    private var headerHeight: NSLayoutConstraint?
    private var headerArtwork: NSImageView?
    private var headerArtworkName: String?
    /// Set when the window closes; the next opening picks a new header.
    private var headerNeedsShuffle = false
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
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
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
        let message = NSTextField(labelWithString: L("请将解压出的 AssetPack 文件夹放入此目录"))
        message.font = .systemFont(ofSize: 17, weight: .semibold)
        message.alignment = .center
        let path = NSTextField(wrappingLabelWithString: AssetPackSupport.placementDirectory.path)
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
    /// Looping header GIFs (switcher-scene loops on palette colours with halftone).
    /// December adds the four Christmas ones to the two regular ones.
    static func headerArtworkName(on date: Date = Date(), avoiding previous: String? = nil) -> String {
        let regular = ["SS001-Yellow", "SS002-Yellow"]
        let christmas = ["SS003-Green", "SS003-Tan", "SS003-Red", "SS003-Purple"]
        let names = Calendar.current.component(.month, from: date) == 12 ? regular + christmas : regular
        let fresh = names.filter { $0 != previous }
        return (fresh.isEmpty ? names : fresh).randomElement()!
    }
    private static let sourceResources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Resources")
    private static func headerArtwork(named name: String) -> NSImage? {
        let bundled = Bundle(for: Self.self).url(forResource: name, withExtension: "gif", subdirectory: "SettingsHeaders")
        return NSImage(contentsOf: bundled ?? sourceResources.appendingPathComponent("SettingsHeaders/\(name).gif"))
    }
    /// A different header each time the window is opened again.
    private func shuffleHeaderArtwork() {
        guard let headerArtwork else { return }
        let name = Self.headerArtworkName(avoiding: headerArtworkName)
        guard let image = Self.headerArtwork(named: name) else { return }
        headerArtworkName = name
        headerArtwork.image = image
        headerArtwork.animates = true
    }
    private func buildHeader() -> NSView {
        let headerName = Self.headerArtworkName()
        headerArtworkName = headerName
        let sourceResources = Self.sourceResources
        let image = Self.headerArtwork(named: headerName)
        let artwork = NSImageView(image: image ?? NSImage())
        artwork.imageScaling = .scaleProportionallyUpOrDown
        artwork.animates = true
        headerArtwork = artwork
        artwork.setAccessibilityLabel("Snoopy")
        artwork.wantsLayer = true
        artwork.layer?.cornerRadius = 10
        artwork.layer?.masksToBounds = true
        let title = NSTextField(labelWithString: "Snoopy Screen Saver")
        title.identifier = NSUserInterfaceItemIdentifier("settings.productName")
        title.font = .systemFont(ofSize: 18, weight: .semibold)
        let sourceInfo = sourceResources.deletingLastPathComponent()
            .appendingPathComponent("App/Info.plist")
        // The source plist is only for unbundled builds; an installed saver has its own version.
        let versionString = Bundle(for: Self.self).object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? (try? Data(contentsOf: sourceInfo)).flatMap {
                (try? PropertyListSerialization.propertyList(from: $0, format: nil)) as? [String: Any]
            }?["CFBundleShortVersionString"] as? String ?? "—"
        let version = NSTextField(labelWithString: "v\(versionString)")
        version.identifier = NSUserInterfaceItemIdentifier("settings.version")
        version.font = .systemFont(ofSize: 12)
        version.textColor = .secondaryLabelColor
        let bundledMark = Bundle(for: Self.self).url(forResource: "GitHub", withExtension: "svg")
        let sourceMark = sourceResources.appendingPathComponent("Icons/GitHub.svg")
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
        // The window would otherwise give the link keyboard focus first, and
        // its focus ring looks like a permanent hover.
        project.refusesFirstResponder = true
        project.focusRingType = .none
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
        for toggle in [weatherSwitch, autoLocationSwitch, menuSwitch, wallpaperSwitch, powerSavingSwitch,
                       unifiedDisplaysSwitch, loginItemSwitch, soundSwitch, wallpaperSoundSwitch] {
            toggle.controlSize = .small
            toggle.target = self
        }
        // Every choice applies as it is made.
        for toggle in [menuSwitch, wallpaperSwitch, powerSavingSwitch, unifiedDisplaysSwitch,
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
        wallpaperModePopup.addItems(withTitles: [L("传统方式"), L("系统壁纸")])
        wallpaperModePopup.target = self; wallpaperModePopup.action = #selector(changeWallpaperMode(_:))
        wallpaperModePopup.identifier = NSUserInterfaceItemIdentifier("settings.wallpaper.mode")
        wallpaperModePopup.widthAnchor.constraint(equalToConstant: 150).isActive = true
        wallpaperSetupIndicator.isBordered = false
        wallpaperSetupIndicator.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        wallpaperSetupIndicator.image = NSImage(systemSymbolName: "exclamationmark.circle.fill", accessibilityDescription: nil)
        wallpaperSetupIndicator.identifier = NSUserInterfaceItemIdentifier("settings.wallpaper.setup")
        wallpaperSetupIndicator.setContentHuggingPriority(.required, for: .horizontal)
        wallpaperSetupIndicator.target = self; wallpaperSetupIndicator.action = #selector(showWallpaperSetup(_:))
        wallpaperSetupIndicator.isHidden = true
        wallpaperModeInfoButton.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: L("两种播放方式的区别"))
        wallpaperModeInfoButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        wallpaperModeInfoButton.isBordered = false
        wallpaperModeInfoButton.contentTintColor = .secondaryLabelColor
        wallpaperModeInfoButton.toolTip = L("两种播放方式的区别")
        wallpaperModeInfoButton.identifier = NSUserInterfaceItemIdentifier("settings.wallpaper.modeInfo")
        wallpaperModeInfoButton.setContentHuggingPriority(.required, for: .horizontal)
        wallpaperModeInfoButton.target = self; wallpaperModeInfoButton.action = #selector(showWallpaperModeInfo(_:))
        loginSettingsButton.target = self; loginSettingsButton.action = #selector(openLoginSettings(_:))
        loginSettingsButton.isHidden = true
        quitButton.target = self; quitButton.action = #selector(quit(_:))
        updateButton.target = self; updateButton.action = #selector(checkForUpdates(_:))
        updateButton.identifier = NSUserInterfaceItemIdentifier("settings.checkForUpdates")
        quitButton.attributedTitle = NSAttributedString(string: L("退出 Snoopy"), attributes: [
            .font: NSFont.systemFont(ofSize: NSFont.systemFontSize), .foregroundColor: NSColor.systemRed,
        ])
        doneButton.target = self; doneButton.action = #selector(done(_:)); doneButton.keyEquivalent = "\r"
        for button in [doneButton, quitButton, refreshButton, locateButton, loginSettingsButton, updateButton] {
            button.bezelStyle = .rounded
        }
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
        wallpaperModeRow = row(L("播放方式"), [wallpaperSetupIndicator, wallpaperModePopup, wallpaperModeInfoButton],
                               controls: [wallpaperModePopup])
        wallpaperModeRow.isHidden = !SnoopyPreferences.systemWallpaperAvailable
        dynamicDesktopRow = row(L("动态桌面"), [wallpaperSwitch])
        wallpaperSoundRow = row(L("动态桌面声音"), detail: wallpaperSoundNote, [wallpaperSoundSwitch])
        let powerSavingRow = row(L("使用电池时开启省电模式"), [powerSavingSwitch])
        powerSavingRow.isHidden = !SnoopyPreferences.hasInternalBattery
        displaySection = section(L("显示与声音"), identifier: "settings.display", rows: [
            wallpaperModeRow,
            dynamicDesktopRow,
            powerSavingRow,
            unifiedDisplaysRow,
            row(L("屏保声音"), detail: saverSoundNote, [soundSwitch]),
            wallpaperSoundRow,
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
        uninstallButton.target = self; uninstallButton.action = #selector(confirmUninstall(_:))
        uninstallButton.bezelStyle = .rounded
        uninstallButton.identifier = NSUserInterfaceItemIdentifier("settings.uninstall")
        let uninstallRow = horizontal([uninstallButton, NSView()])
        let stack = NSStackView(views: [header, generalSection, displaySection, weatherSection, missingAssetsSection, loading, uninstallRow])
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
        if available { DispatchQueue.main.async { [weak self] in self?.showWallpaperGuideIfNeeded() } }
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
        if headerNeedsShuffle, notification.object as? NSWindow === panel {
            headerNeedsShuffle = false
            shuffleHeaderArtwork()
        }
        refreshAssetAvailability()
        updateKeyPlaceholder()
        // A new installation starts with the system wallpaper.
        if notification.object as? NSWindow === panel, assetAvailability == true {
            DispatchQueue.main.async { [weak self] in self?.showWallpaperGuideIfNeeded() }
        }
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
        wallpaperModePopup.selectItem(at: SnoopyPreferences.usesSystemWallpaper ? 1 : 0)
        powerSavingSwitch.state = SnoopyPreferences.wallpaperPowerSavingOnBattery ? .on : .off
        unifiedDisplaysSwitch.state = SnoopyPreferences.unifiedDisplaysEnabled ? .on : .off
        soundSwitch.state = SnoopyPreferences.soundEnabled ? .on : .off
        wallpaperSoundSwitch.state = SnoopyPreferences.wallpaperSoundEnabled ? .on : .off
        volumeSlider.doubleValue = SnoopyPreferences.soundVolume
        if !loginItemUpdating {
            loginItemEdited = false
            refreshLoginItem()
        }
        keyField.stringValue = ""; updateKeyPlaceholder(); updateStatus(); updateEnabledState()
        refreshAssetAvailability()
    }
    private func updateKeyPlaceholder() {
        let provider = selectedProvider
        let title = provider == .caiyun ? L("Token") : L("API Key")
        keyRow?.titleView?.stringValue = title
        keyField.setAccessibilityLabel(title)
        guard savingCredentialProvider != provider else {
            keyField.placeholderString = L("正在保存…")
            lastPlaceholderProvider = provider
            return
        }
        if lastPlaceholderProvider != provider {
            keyField.placeholderString = title
            lastPlaceholderProvider = provider
        }
        credentialQueryGeneration += 1
        credentialCheckTask?.cancel()
        guard provider.requiresKey else {
            keyField.placeholderString = title
            return
        }
        let generation = credentialQueryGeneration
        credentialCheckTask = Task { [weak self] in
            let readable = (try? await SnoopyCompanionBridge.credentialIsReadable(provider: provider.rawValue)) == true
            guard !Task.isCancelled, let self, self.credentialQueryGeneration == generation,
                  self.selectedProvider == provider,
                  self.savingCredentialProvider != provider else { return }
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
        savingCredentialProvider = provider
        lastPlaceholderProvider = provider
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
            if self?.savingCredentialProvider == provider { self?.savingCredentialProvider = nil }
            self?.updateKeyPlaceholder()
        }
    }
    @discardableResult
    private func commitHost() -> Bool {
        let host = hostField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard host != SnoopyPreferences.qweatherHost else { return true }
        if !host.isEmpty {
            do { _ = try SnoopyWeatherClient.normalizedQWeatherHost(host) }
            catch { statusLabel.stringValue = error.localizedDescription; return false }
        }
        SnoopyPreferences.qweatherHost = host
        hostField.stringValue = host; loadedQWeatherHost = host
        weatherChanged()
        return true
    }
    @discardableResult
    private func commitCity() -> Bool {
        let city = cityField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard city != storedCity else { return true }
        guard city.count >= 2 else {
            statusLabel.stringValue = SnoopyWeatherError.invalidCity.localizedDescription; return false
        }
        SnoopyPreferences.defaults.set(city, forKey: SnoopyPreferences.cityNameKey)
        cityField.stringValue = city
        weatherChanged()
        return true
    }
    /// Ends any field edit, which saves what was typed. Returns false if an
    /// active host or city edit failed validation.
    @discardableResult
    private func commitEdits() -> Bool {
        panel.makeFirstResponder(nil)
        var valid = true
        if selectedProvider == .qweather { valid = commitHost() && valid }
        if autoLocationSwitch.state != .on { valid = commitCity() && valid }
        return valid
    }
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
        let index = frequencyPopup.indexOfSelectedItem
        let hours = SnoopyPreferences.refreshHourChoices.indices.contains(index)
            ? SnoopyPreferences.refreshHourChoices[index] : 1
        SnoopyPreferences.weatherRefreshHours = hours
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
        guard commitEdits() else { return }
        statusLabel.stringValue = L("正在更新…")
        weatherChanged("refresh")
    }
    @objc private func locate(_ sender: Any?) {
        panel.makeFirstResponder(nil)
        if selectedProvider == .qweather, !commitHost() { return }
        autoLocationSwitch.state = .on
        SnoopyPreferences.weatherAutoLocation = true
        updateEnabledState()
        statusLabel.stringValue = L("正在定位…")
        weatherChanged("locate")
    }

    // MARK: Display, sound and login item

    /// The system wallpaper is chosen in System Settings; Snoopy does not
    /// change it. Leaving it, another wallpaper is chosen there too.
    @objc private func changeWallpaperMode(_ sender: Any?) {
        let system = wallpaperModePopup.indexOfSelectedItem == 1
        guard system != SnoopyPreferences.usesSystemWallpaper else { return }
        SnoopyPreferences.usesSystemWallpaper = system
        applyDisplaySettings(sender)
        if system { showWallpaperGuideIfNeeded() }
    }
    @objc private func openWallpaperSettings(_ sender: Any?) {
        wallpaperSetupPopover?.close()
        if SnoopySystemWallpaper.selection.desktop {
            SnoopySystemWallpaper.openScreenSaverSettings()
        } else {
            SnoopySystemWallpaper.openSettings()
        }
    }

    // MARK: Setup guide

    private static let wallpaperGuideShownKey = "SnoopyWallpaperGuideShown"
    private var wallpaperGuide: SnoopyWallpaperSetupGuide?
    /// Once: on the first switch to the system wallpaper, or when a new
    /// installation opens the settings in it and System Settings is not set
    /// up yet.
    private func showWallpaperGuideIfNeeded() {
        guard SnoopyPreferences.usesSystemWallpaper, panel.isVisible, panel.attachedSheet == nil,
              wallpaperGuide == nil,
              !SnoopyPreferences.defaults.bool(forKey: Self.wallpaperGuideShownKey) else { return }
        let guide = SnoopyWallpaperSetupGuide { [weak self] in self?.wallpaperGuide = nil }
        guard guide.begin() else { return }
        SnoopyPreferences.defaults.set(true, forKey: Self.wallpaperGuideShownKey)
        wallpaperGuide = guide
        panel.beginSheet(guide.sheet)
        // Return opens System Settings; no focus ring on Skip.
        guide.sheet.makeFirstResponder(nil)
    }

    /// What is still missing in System Settings, or nil when Snoopy is both
    /// the wallpaper and the screen saver.
    private var wallpaperSetupHint: (text: String, color: NSColor)? {
        let selection = SnoopySystemWallpaper.selection
        if !selection.desktop {
            return (L("请在系统设置中选择 Snoopy 作为墙纸，屏幕保护程序设为“自动”。"), .systemRed)
        }
        if !selection.screenSaver { return (L("请在系统设置中把屏幕保护程序设为“自动”。"), .systemYellow) }
        return nil
    }
    private func updateWallpaperSetupIndicator(systemWallpaper: Bool) {
        let hint = systemWallpaper ? wallpaperSetupHint : nil
        wallpaperSetupIndicator.isHidden = hint == nil
        wallpaperSetupIndicator.contentTintColor = hint?.color
        wallpaperSetupIndicator.toolTip = hint?.text
        wallpaperSetupIndicator.setAccessibilityLabel(hint?.text)
        if hint == nil { wallpaperSetupPopover?.close() }
        if !systemWallpaper {
            wallpaperGuide?.dismiss()
        } else {
            wallpaperGuide?.refresh()
        }
    }
    private weak var wallpaperSetupPopover: NSPopover?
    /// The missing step, with a way to System Settings.
    @objc private func showWallpaperSetup(_ sender: NSButton) {
        wallpaperSetupPopover?.close()
        let selection = SnoopySystemWallpaper.selection
        guard let hint = wallpaperSetupHint else { return }
        let label = NSTextField(wrappingLabelWithString: hint.text)
        label.font = .systemFont(ofSize: 12)
        label.isSelectable = false
        label.preferredMaxLayoutWidth = 340
        let title = selection.desktop ? L("打开屏幕保护程序设置…") : L("打开墙纸设置…")
        let button = NSButton(title: title, target: self, action: #selector(openWallpaperSettings(_:)))
        button.bezelStyle = .rounded
        button.controlSize = .small
        let stack = NSStackView(views: [label, button])
        stack.orientation = .vertical
        stack.alignment = .trailing
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 14, bottom: 12, right: 14)
        label.widthAnchor.constraint(equalToConstant: 340).isActive = true
        let controller = NSViewController()
        controller.view = stack
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
        wallpaperSetupPopover = popover
    }

    /// What each way gives and costs, beside the choice.
    @objc private func showWallpaperModeInfo(_ sender: NSButton) {
        let controller = NSViewController()
        controller.view = Self.wallpaperModeInfoView()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = controller
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }

    private static func wallpaperModeInfoView() -> NSView {
        let width: CGFloat = 330
        func heading(_ text: String) -> NSTextField {
            let label = NSTextField(labelWithString: text)
            label.font = .boldSystemFont(ofSize: 13)
            return label
        }
        /// A plus (green check) or a drawback (orange mark).
        func point(_ text: String, good: Bool) -> NSView {
            let icon = NSImageView(image: NSImage(
                systemSymbolName: good ? "checkmark.circle.fill" : "exclamationmark.circle.fill",
                accessibilityDescription: nil) ?? NSImage())
            icon.contentTintColor = good ? .systemGreen : .systemOrange
            icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
            icon.setContentHuggingPriority(.required, for: .horizontal)
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = .systemFont(ofSize: 12)
            label.isSelectable = false
            label.preferredMaxLayoutWidth = width - 20
            let line = NSStackView(views: [icon, label])
            line.orientation = .horizontal
            line.alignment = .firstBaseline
            line.spacing = 6
            return line
        }
        let classic = [
            heading(L("传统方式")),
            point(L("支持 macOS 14 及以上的所有版本。"), good: true),
            point(L("更适合想要自定义墙纸的用户。"), good: true),
            point(L("屏保、锁屏和动态桌面分开播放，切换时画面会重新开始。"), good: false),
            point(L("锁屏有时会显示系统默认墙纸。"), good: false),
        ]
        let system = [
            heading(L("系统壁纸（macOS 26 及以上）")),
            point(L("桌面、锁屏和屏保是同一段连续的播放，切换时画面不中断。"), good: true),
            point(L("在系统设置的“墙纸”中选择 Snoopy 来开启或关闭。"), good: true),
            point(L("需要在系统设置中把屏幕保护程序设为“自动”。"), good: false),
            point(L("借助 macOS 尚未公开的墙纸功能实现，今后的系统更新中可能会有变化。"), good: false),
        ]
        let stack = NSStackView(views: classic + system)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.setCustomSpacing(14, after: classic[classic.count - 1])
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        stack.widthAnchor.constraint(equalToConstant: width + 32).isActive = true
        return stack
    }

    @objc private func applyDisplaySettings(_ sender: Any?) {
        updateEnabledState()
        SnoopyPreferences.menuBarIconVisible = menuSwitch.state == .on
        SnoopyPreferences.wallpaperEnabled = wallpaperSwitch.state == .on
        SnoopyPreferences.wallpaperPowerSavingOnBattery = powerSavingSwitch.state == .on
        SnoopyPreferences.unifiedDisplaysEnabled = unifiedDisplaysSwitch.state == .on
        SnoopyPreferences.soundEnabled = soundSwitch.state == .on
        SnoopyPreferences.wallpaperSoundEnabled = wallpaperSoundSwitch.state == .on
        // The wallpaper extension reads these as soon as it is told.
        SnoopyPreferences.defaults.synchronize()
        SnoopyCompanionBridge.send(command: "displayPreferencesChanged")
        SnoopyCompanionBridge.postSoundSettingsChanged()
    }
    /// Continuous: playing views follow the slider, throttled to ~20 Hz during
    /// drags with an immediate post on drag end so cfprefsd/distnoted stay calm.
    @objc private func changeVolume(_ sender: Any?) {
        SnoopyPreferences.soundVolume = volumeSlider.doubleValue
        let isFinal = NSApp.currentEvent?.type == .leftMouseUp
        let now = ProcessInfo.processInfo.systemUptime
        pendingVolumePost?.cancel()
        pendingVolumePost = nil
        // Saved before each post, so the views that read it get this value.
        if isFinal || now - lastVolumeNotificationAt >= 0.05 {
            lastVolumeNotificationAt = now
            SnoopyPreferences.defaults.synchronize()
            SnoopyCompanionBridge.postSoundSettingsChanged()
        } else {
            let delay = max(0.01, 0.05 - (now - lastVolumeNotificationAt))
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingVolumePost = nil
                self.lastVolumeNotificationAt = ProcessInfo.processInfo.systemUptime
                SnoopyPreferences.defaults.synchronize()
                SnoopyCompanionBridge.postSoundSettingsChanged()
            }
            pendingVolumePost = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }
    @objc private func changeLoginItem(_ sender: Any?) {
        let enable = loginItemSwitch.state == .on
        loginItemEdited = true; loginItemUpdating = true; updateEnabledState()
        Task { [weak self] in
            guard let self else { return }
            do {
                let state = try await SnoopyLoginItemClient.request(["--set-login-item", enable ? "enabled" : "disabled"])
                self.loginItemEdited = false; self.loginItemUpdating = false
                self.applyLoginItemStatus(state)
            } catch {
                self.loginItemEdited = false; self.loginItemUpdating = false
                self.statusLabel.stringValue = error.localizedDescription
                self.refreshLoginItem()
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
    @objc private func confirmUninstall(_ sender: Any?) {
        guard panel.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("卸载 Snoopy？")
        let uninstall = alert.addButton(withTitle: L("卸载"))
        uninstall.hasDestructiveAction = true
        alert.addButton(withTitle: L("取消"))

        let removeAssets = NSButton(checkboxWithTitle: L("同时删除素材包"), target: nil, action: nil)
        removeAssets.state = .off
        let note = NSTextField(wrappingLabelWithString: L("素材包以后也可以手动删除："))
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        let path = NSTextField(wrappingLabelWithString: AssetPackSupport.runtimeRoot.path)
        path.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        path.textColor = .secondaryLabelColor
        path.isSelectable = true
        let accessory = NSStackView(views: [removeAssets, note, path])
        accessory.orientation = .vertical
        accessory.alignment = .leading
        accessory.spacing = 6
        accessory.setCustomSpacing(10, after: removeAssets)
        for label in [note, path] { label.preferredMaxLayoutWidth = 260 }
        accessory.frame.size = accessory.fittingSize
        accessory.frame.size.width = max(accessory.frame.width, 260)
        alert.accessoryView = accessory

        alert.beginSheetModal(for: panel) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            let command = removeAssets.state == .on ? "uninstallWithAssetPack" : "uninstall"
            self.finish(returnCode: .cancel)
            SnoopyCompanionBridge.send(command: command)
        }
    }

    @objc private func quit(_ sender: Any?) {
        finish(returnCode: .cancel)
        SnoopyCompanionBridge.send(command: "quit")
    }
    private func refreshLoginItem() {
        guard !loginItemEdited else { return }
        loginQueryGeneration += 1
        let generation = loginQueryGeneration
        Task { [weak self] in
            let state = try? await SnoopyLoginItemClient.request(["--login-item-status"])
            guard let self, generation == self.loginQueryGeneration, !self.loginItemEdited else { return }
            self.applyLoginItemStatus(state ?? "unavailable")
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
        // The system wallpaper is always the desktop; the app's own desktop
        // follows its switch.
        let systemWallpaper = SnoopyPreferences.systemWallpaperAvailable && wallpaperModePopup.indexOfSelectedItem == 1
        let desktopPlays = systemWallpaper || wallpaperSwitch.state == .on
        dynamicDesktopRow.isHidden = systemWallpaper
        updateWallpaperSetupIndicator(systemWallpaper: systemWallpaper)
        let soundTitle = systemWallpaper ? L("桌面声音") : L("动态桌面声音")
        wallpaperSoundRow.titleView?.stringValue = soundTitle
        wallpaperSoundSwitch.setAccessibilityLabel(soundTitle)
        // The wallpaper's sound follows the wallpaper; its own choice is kept.
        let wallpaperSound = desktopPlays && wallpaperSoundSwitch.state == .on
        // Several displays play sound only while they show the same scene.
        let displayCount = NSScreen.screens.count
        let soundAllowed = SnoopyPreferences.soundAllowed(
            unifiedDisplays: unifiedDisplaysSwitch.state == .on, displayCount: displayCount)
        unifiedDisplaysRow.isHidden = displayCount <= 1
        soundSwitch.isEnabled = soundAllowed
        wallpaperSoundSwitch.isEnabled = soundAllowed && desktopPlays
        powerSavingSwitch.isEnabled = desktopPlays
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
            // The height can be dragged, from a short window up to all the
            // settings but never past the screen: the footer stays visible
            // and the settings scroll.
            var tallest = stack.fittingSize.height + 100
            if let screen = panel.screen ?? NSScreen.main {
                let chrome = panel.frame.height - panel.contentRect(forFrameRect: panel.frame).height
                tallest = min(tallest, screen.visibleFrame.height - chrome - 24)
            }
            let shortest = min(Self.shortestHeight, tallest)
            tallest = max(tallest, shortest)
            panel.contentMinSize = NSSize(width: 568, height: shortest)
            panel.contentMaxSize = NSSize(width: 568, height: tallest)
            let height = max(shortest, min(tallest, chosenHeight ?? Self.defaultHeight))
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
    /// Content heights of the settings window. Taller settings scroll.
    private static let defaultHeight: CGFloat = 720
    private static let shortestHeight: CGFloat = 340
    /// The height the user dragged the window to, while Snoopy runs.
    private var chosenHeight: CGFloat?
    func windowDidEndLiveResize(_ notification: Notification) {
        chosenHeight = panel.contentRect(forFrameRect: panel.frame).height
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
                    // Snoopy may have been chosen, or left, in System Settings.
                    // The app may have turned the desktop off with it; a
                    // later change here must not write the old state back.
                    SnoopyPreferences.defaults.synchronize()
                    self.wallpaperModePopup.selectItem(at: SnoopyPreferences.usesSystemWallpaper ? 1 : 0)
                    self.wallpaperSwitch.state = SnoopyPreferences.wallpaperEnabled ? .on : .off
                    // Sound can also be changed in the menu bar menu.
                    self.soundSwitch.state = SnoopyPreferences.soundEnabled ? .on : .off
                    self.wallpaperSoundSwitch.state = SnoopyPreferences.wallpaperSoundEnabled ? .on : .off
                    self.volumeSlider.doubleValue = SnoopyPreferences.soundVolume
                    self.updateEnabledState()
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
        pendingVolumePost?.cancel(); pendingVolumePost = nil
        // No GIF decoding while the window is hidden.
        headerArtwork?.animates = false
        headerNeedsShuffle = true
        if let stateObserver { DistributedNotificationCenter.default().removeObserver(stateObserver); self.stateObserver = nil }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver); self.screenObserver = nil }
        SnoopyCompanionBridge.setUsage(id: usageID, active: false, kind: "settings")
        if let parent = panel.sheetParent { parent.endSheet(panel, returnCode: returnCode) }
        else { panel.orderOut(nil) }
        // Notify an already-running companion without writing a command file
        // or relaunching a companion that is quitting/uninstalling.
        DistributedNotificationCenter.default().postNotificationName(
            SnoopyCompanionBridge.notification, object: "usageChanged", userInfo: nil, deliverImmediately: true
        )
    }
}
