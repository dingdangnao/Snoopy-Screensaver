import AppKit
import Foundation
import ScreenSaver
import Darwin
import ImageIO
import OpenDirectory

@MainActor
final class CompanionDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private var trackingMenu: NSMenu?
    private var menuRefreshPending = false
    private let weather = WeatherRuntime()
    private let wallpaper = WallpaperController()
    private let updater = UpdateController()
    private let soundMenu = SoundMenu()
    private var maintenanceTimer: Timer?
    private var commandObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?
    private var settingsCloseObserver: NSObjectProtocol?
    private var configurationView: ScreenSaverView?
    private var configurationWindow: NSWindow?
    private var hasOpenSettingsWindow: Bool {
        configurationWindow.map { $0.isVisible || $0.isMiniaturized } ?? false
    }
    private let diagnosticsQueue = DispatchQueue(label: "com.dingdangnao.snoopy.diagnostics", qos: .utility)
    private var smokeMode: Bool
    private var smokeOutput: URL?
    private var idleExitScheduled = false
    private var refreshWhenUsageActivates = true
    private var automaticLaunch = false
    /// Opened for a snoopy-screensaver:// URL, which brings up its own UI if
    /// any: the wallpaper extension starts the app for the weather this way.
    private var launchedForURL = false
    private let backgroundLaunch = CommandLine.arguments.contains("--background")
        || CommandLine.arguments.contains("--command")

    init(smokeOutput: URL? = nil) {
        smokeMode = smokeOutput != nil
        self.smokeOutput = smokeOutput
        super.init()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        automaticLaunch = LoginItemManager.isAutomaticLaunch(NSAppleEventManager.shared().currentAppleEvent)
        launchedForURL = Self.isURLEvent(NSAppleEventManager.shared().currentAppleEvent)
    }

    private static func isURLEvent(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event else { return false }
        return event.eventClass == AEEventClass(kInternetEventClass) && event.eventID == AEEventID(kAEGetURL)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !smokeMode { SnoopyPreferences.chooseInitialWallpaperMode() }
        NSApp.setActivationPolicy(.accessory)
        installApplicationMenu()
        automaticLaunch = automaticLaunch
            || LoginItemManager.isAutomaticLaunch(NSAppleEventManager.shared().currentAppleEvent)
        launchedForURL = launchedForURL || Self.isURLEvent(NSAppleEventManager.shared().currentAppleEvent)
        weather.onUpdate = { [weak self] in
            self?.updateMenu()
            self?.exitIfUnused()
            DistributedNotificationCenter.default().postNotificationName(SnoopyCompanionBridge.stateNotification, object: nil, userInfo: nil, deliverImmediately: true)
        }
        wallpaper.onChange = { [weak self] in self?.updateUsage(); self?.updateMenu() }
        soundMenu.onSwitch = { [weak self] in
            self?.updateMenu()
            Self.postState()
        }
        commandObserver = DistributedNotificationCenter.default().addObserver(
            forName: SnoopyCompanionBridge.notification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.processCommands() }
        }
        if smokeMode { runSmoke(); return }
        updater.canPresentAutomatically = { !SnoopyCompanionBridge.activeUsage().contains { $0.kind == "screensaver" } }
        updater.onIdle = { [weak self] in self?.exitIfUnused() }
        updater.start()
        weather.start()
        followSystemWallpaper()
        watchSystemWallpaper()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.followSystemWallpaper() }
        }
        applyPreferences(refreshUsage: false)
        processCommands()
        weather.refresh(force: false, interactiveLocation: false)
        // The URL a launch was for may arrive just after this; decide then.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.backgroundLaunch, !self.automaticLaunch, !self.launchedForURL,
                      !self.hasOpenSettingsWindow else { return }
                _ = self.presentSettings()
            }
        }
        exitIfUnused()
    }

    func applicationWillTerminate(_ notification: Notification) {
        maintenanceTimer?.invalidate()
        storeWatcher?.cancel(); storeWatcher = nil
        storeChange?.cancel(); storeChange = nil
        updater.stop()
        if let commandObserver { DistributedNotificationCenter.default().removeObserver(commandObserver) }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let settingsCloseObserver { NotificationCenter.default.removeObserver(settingsCloseObserver) }
        weather.stop()
        wallpaper.stop()
        configurationView?.stopAnimation()
        configurationWindow?.orderOut(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        processCommands()
        // A background LaunchServices retry must not steal focus. A user
        // reopening the installed app activates it before this check runs.
        DispatchQueue.main.async { [weak self] in
            guard sender.isActive else { return }
            _ = self?.presentSettings()
        }
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        updateMenu()
        DistributedNotificationCenter.default().postNotificationName(
            SnoopyCompanionBridge.stateNotification, object: nil, userInfo: nil, deliverImmediately: true
        )
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if urls.contains(where: { $0.scheme?.lowercased() == "snoopy-screensaver" }) { launchedForURL = true }
        for url in urls {
            guard url.scheme?.lowercased() == "snoopy-screensaver", url.host == "settings",
                  url.path.isEmpty || url.path == "/", url.user == nil, url.password == nil,
                  url.port == nil, url.fragment == nil,
                  let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let items = components.queryItems, items.count == 1,
                  items[0].name == "request", let request = items[0].value,
                  UUID(uuidString: request) != nil else { continue }
            // System Settings' sandbox cannot write our command directory.
            // A targeted LaunchServices URL delivers this request in both a
            // running companion and a newly launched companion.
            if presentSettings() {
                DistributedNotificationCenter.default().postNotificationName(
                    SnoopyCompanionBridge.settingsPresentedNotification, object: request,
                    userInfo: nil, deliverImmediately: true
                )
            }
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard trackingMenu == nil else { return }
        populateMenu(menu)
    }

    func menuWillOpen(_ menu: NSMenu) { trackingMenu = menu }

    func menuDidClose(_ menu: NSMenu) {
        guard trackingMenu === menu else { return }
        trackingMenu = nil
        // An open settings window shows the volume chosen in the menu.
        if soundMenu.takeVolumeChange() { Self.postState() }
        guard menuRefreshPending else { return }
        // Leave the tracking loop and its selected action before replacing any
        // rows. AppKit can otherwise retain the old menu height after a shrink.
        DispatchQueue.main.async { [weak self] in self?.updateMenu() }
    }

    private static func postState() {
        DistributedNotificationCenter.default().postNotificationName(
            SnoopyCompanionBridge.stateNotification, object: nil, userInfo: nil, deliverImmediately: true)
    }

    private func processCommands() {
        var quitForUpdate = false
        let commands = SnoopyCompanionBridge.takeCommands()
        if commands.contains("uninstall") || commands.contains("uninstallWithAssetPack") {
            uninstall(removingAssetPack: commands.contains("uninstallWithAssetPack"))
            return
        }
        for command in commands {
            switch command {
            case "quit", "quitForUpdate": quitForUpdate = true
            case "openLoginItemSettings": LoginItemManager.openSettings()
            case "enableLoginItem": setLoginItemEnabled(true)
            case "disableLoginItem": setLoginItemEnabled(false)
            case "displayPreferencesChanged": applyPreferences()
            case "preferencesChanged":
                applyPreferences()
                weather.refresh(force: false, interactiveLocation: false)
            case "refresh":
                applyPreferences(refreshUsage: false)
                weather.refreshFromUserRequest()
            case "locate":
                applyPreferences(refreshUsage: false)
                weather.refresh(force: true, interactiveLocation: true)
            case "showSettings": showSettings(nil)
            case "checkForUpdates": updater.checkForUpdates()
            case "startWallpaper":
                SnoopyPreferences.wallpaperEnabled = true
                applyPreferences()
            case "stopWallpaper":
                SnoopyPreferences.wallpaperEnabled = false
                applyPreferences()
            case "nextScene": advanceScene()
            case "usageChanged": updateUsage()
            case "diagnostics": break
            default: break
            }
        }
        updateUsage()
        updateMenu()
        writeDiagnostics()
        if quitForUpdate { NSApp.terminate(nil); return }
        exitIfUnused()
    }

    /// Settings confirmed the uninstall. Nothing of Snoopy keeps running or
    /// writing; the app exits without the usual bookkeeping.
    private func uninstall(removingAssetPack: Bool) {
        let systemWallpaper = SnoopyPreferences.systemWallpaperAvailable ? SnoopySystemWallpaper.selection : nil
        maintenanceTimer?.invalidate(); maintenanceTimer = nil
        storeWatcher?.cancel(); storeWatcher = nil
        storeChange?.cancel(); storeChange = nil
        updater.stop()
        if let commandObserver { DistributedNotificationCenter.default().removeObserver(commandObserver); self.commandObserver = nil }
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver); self.screenObserver = nil }
        if let settingsCloseObserver { NotificationCenter.default.removeObserver(settingsCloseObserver); self.settingsCloseObserver = nil }
        weather.onUpdate = nil
        wallpaper.onChange = nil
        weather.stop()
        wallpaper.stop()
        configurationView?.stopAnimation()
        configurationWindow?.orderOut(nil)
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem); self.statusItem = nil }

        LoginItemManager.unregisterForUninstall()
        WeatherCredentialStore.deleteAll()
        let uninstaller = SnoopyUninstaller.current(removingAssetPack: removingAssetPack)
        let outcome = uninstaller.perform()

        let alert = NSAlert()
        alert.messageText = outcome.failed.isEmpty ? L("Snoopy 已卸载") : L("Snoopy 未能完全卸载")
        var lines = [removingAssetPack ? L("Snoopy 和素材包已移到废纸篓。") : L("Snoopy 已移到废纸篓。")]
        if !removingAssetPack, FileManager.default.fileExists(atPath: uninstaller.assetPack.path) {
            lines.append(String(format: L("素材包保留在 %@。"), uninstaller.assetPack.path))
        }
        if systemWallpaper?.any == true {
            lines.append(L("若桌面或屏保仍是 Snoopy，请在系统设置中另选。"))
        }
        if !outcome.failed.isEmpty {
            lines.append(L("以下项目请手动删除：") + "\n" + outcome.failed.map(\.path).joined(separator: "\n"))
        }
        alert.informativeText = lines.joined(separator: "\n\n")
        alert.addButton(withTitle: L("好"))
        NSApp.setActivationPolicy(.accessory)
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
        uninstaller.removeLeftovers()
        exit(0)
    }

    private func applyPreferences(refreshUsage: Bool = true) {
        let previous = refreshWhenUsageActivates
        refreshWhenUsageActivates = previous && refreshUsage
        defer { refreshWhenUsageActivates = previous }
        SnoopyPreferences.defaults.synchronize()
        if SnoopyPreferences.menuBarIconVisible {
            if statusItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
                item.button?.image = NSImage(systemSymbolName: "pawprint.fill", accessibilityDescription: "Snoopy")
                item.button?.image?.isTemplate = true
                item.button?.toolTip = "Snoopy"
                statusItem = item
            }
        } else if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
        // With the system wallpaper the app's own desktop windows stay off,
        // also while the classic way is chosen and System Settings still
        // shows the extension on the desktop.
        let desktopWindows = SnoopyPreferences.desktopWindowsEnabled
            && !(SnoopyPreferences.systemWallpaperAvailable && SnoopySystemWallpaper.selection.desktop)
        if wallpaper.enabled != desktopWindows {
            wallpaper.setEnabled(desktopWindows)
        } else {
            wallpaper.preferencesChanged()
        }
        updateUsage()
        updateMenu()
    }

    private func updateUsage() {
        guard !smokeMode else { return }
        let usages = SnoopyCompanionBridge.activeUsage()
        wallpaper.setScreenSaverActive(usages.contains { $0.kind == "screensaver" })
        // The menu presents weather even when no animation is playing. A
        // hidden desktop also remains an enabled weather consumer, and so
        // does the system wallpaper while it shows Snoopy.
        let systemWallpaper = SnoopySystemWallpaper.isSelected
        let inUse = SnoopyPreferences.menuBarIconVisible || wallpaper.enabled || systemWallpaper
            || !usages.isEmpty || hasOpenSettingsWindow
        weather.setUsageActive(inUse, refreshIfActivated: refreshWhenUsageActivates)
        // Checked every minute, so choosing another wallpaper lets the app exit.
        let needsLivenessCheck = !usages.isEmpty || hasOpenSettingsWindow || systemWallpaper
        if needsLivenessCheck && maintenanceTimer == nil {
            let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateUsage(); self?.exitIfUnused() }
            }
            timer.tolerance = 15
            maintenanceTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        } else if !needsLivenessCheck {
            maintenanceTimer?.invalidate()
            maintenanceTimer = nil
        }
    }

    private func updateMenu() {
        guard let statusItem else { return }
        // Weather and wallpaper callbacks also run while a menu is tracking.
        // Keep that visible snapshot intact and coalesce updates until close.
        guard trackingMenu == nil else {
            menuRefreshPending = true
            writeDiagnostics()
            return
        }
        menuRefreshPending = false
        let menu: NSMenu
        if let existing = statusItem.menu {
            menu = existing
        } else {
            menu = NSMenu()
            menu.delegate = self
            statusItem.menu = menu
        }
        populateMenu(menu)
        writeDiagnostics()
    }

    private func writeDiagnostics() {
        guard !smokeMode else { return }
        var value = wallpaper.diagnostics()
        value["menuIconVisible"] = statusItem != nil
        value["menuItems"] = statusItem?.menu?.items.count ?? 0
        value["menuAction"] = wallpaper.enabled ? L("停止 Snoopy 壁纸") : L("开始 Snoopy 壁纸")
        value["weatherRefreshing"] = weather.isRefreshing
        value["weatherUsageActive"] = weather.isUsageActive
        if let nextRefresh = weather.nextRefreshAt { value["weatherNextRefreshAt"] = nextRefresh.timeIntervalSince1970 }
        value["processID"] = getpid()
        value["updatedAt"] = Date().timeIntervalSince1970
        value["bundlePath"] = Bundle.main.bundlePath
        value["settingsVisible"] = hasOpenSettingsWindow
        value["settingsWindowNumber"] = configurationWindow?.windowNumber ?? 0
        value["loginItemStatus"] = LoginItemManager.status
        value["automaticLaunch"] = automaticLaunch
        value["backgroundLaunch"] = backgroundLaunch
        value["launchedForURL"] = launchedForURL
        value["updateActive"] = updater.isActive
        guard let directory = try? SnoopyCompanionBridge.privateDirectory(""),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) else { return }
        let url = directory.appendingPathComponent("status.json")
        diagnosticsQueue.async {
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    private func populateMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        let location = SnoopyPreferences.weatherLocation()
        let snapshot = SnoopyPreferences.weatherSnapshot().flatMap {
            $0.matches(provider: SnoopyPreferences.weatherProvider, location: location,
                       configurationIdentifier: SnoopyPreferences.weatherConfigurationIdentifier) ? $0 : nil
        }
        // One line with place, weather and update time, only while weather is
        // on, a place is known (located with permission, or a city entered)
        // and the API Key needs nothing; otherwise the menu starts with its
        // commands.
        let weatherStatus = SnoopyPreferences.weatherStatusMessage
        if SnoopyPreferences.weatherEnabled, let location, !SnoopyWeatherStatus.needsCredentials(weatherStatus) {
            let conditions = Array(Set(snapshot?.schedulingConditions(at: .now).map(Self.conditionTitle) ?? [])).sorted().joined(separator: L("、"))
            let weatherText = conditions.isEmpty ? L("暂无天气") : conditions
            let updated = snapshot.map { $0.fetchedAt ?? $0.observedAt }
            let title = [location.shortName, weatherText, updated.map(Self.shortTime)].compactMap { $0 }.joined(separator: " · ")
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            item.toolTip = updated.map {
                String(format: L("最后更新：%@"), DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .short))
            }
            menu.addItem(item)
        }
        if SnoopyPreferences.weatherEnabled, SnoopyWeatherStatus.reportsProblem(weatherStatus) {
            let item = NSMenuItem(title: weatherStatus.localized, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        // The system wallpaper is switched on and off in System Settings.
        if !SnoopyPreferences.usesSystemWallpaper {
            let toggle = NSMenuItem(title: wallpaper.enabled ? L("停止 Snoopy 壁纸") : L("开始 Snoopy 壁纸"), action: #selector(toggleWallpaper(_:)), keyEquivalent: "")
            toggle.target = self
            menu.addItem(toggle)
        }
        let nextScene = NSMenuItem(title: L("下一个场景"), action: #selector(advanceWallpaperScene(_:)), keyEquivalent: "")
        nextScene.target = self
        nextScene.isEnabled = wallpaper.hasRunningPlayback || SnoopySystemWallpaper.isSelected
        menu.addItem(nextScene)
        if let error = wallpaper.errorTitle {
            let item = NSMenuItem(title: error, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        menu.addItem(soundMenu.makeItem())
        let settings = NSMenuItem(title: L("设置…"), action: #selector(showSettings(_:)), keyEquivalent: ",")
        settings.target = self
        menu.addItem(settings)
        let loginStatus = LoginItemManager.status
        let loginItem = NSMenuItem(title: L("开机启动"), action: #selector(toggleLoginItem(_:)), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = loginStatus == "enabled" ? .on
            : (loginStatus == "requiresApproval" ? .mixed : .off)
        loginItem.isEnabled = LoginItemManager.isInstalledApplication
        menu.addItem(loginItem)
        if loginStatus == "requiresApproval" {
            let loginSettings = NSMenuItem(title: L("登录项设置…"), action: #selector(showLoginItemSettings(_:)), keyEquivalent: "")
            loginSettings.target = self
            menu.addItem(loginSettings)
        }
        let update = NSMenuItem(title: L("检查更新…"), action: #selector(checkForUpdates(_:)), keyEquivalent: "")
        update.target = self
        menu.addItem(update)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: L("退出 Snoopy"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
    }

    private func installApplicationMenu() {
        let main = NSMenu()
        let applicationItem = NSMenuItem()
        let applicationMenu = NSMenu(title: "Snoopy")
        let settings = NSMenuItem(title: L("设置…"), action: #selector(showSettings(_:)), keyEquivalent: ",")
        settings.target = self
        applicationMenu.addItem(settings)
        let update = NSMenuItem(title: L("检查更新…"), action: #selector(checkForUpdates(_:)), keyEquivalent: "")
        update.target = self
        applicationMenu.addItem(update)
        applicationMenu.addItem(.separator())
        let quit = NSMenuItem(title: L("退出 Snoopy"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        applicationMenu.addItem(quit)
        applicationItem.submenu = applicationMenu
        main.addItem(applicationItem)
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: L("编辑"))
        for (title, action, key) in [(L("撤销"), Selector(("undo:")), "z"),
                                     (L("剪切"), #selector(NSText.cut(_:)), "x"),
                                     (L("复制"), #selector(NSText.copy(_:)), "c"),
                                     (L("粘贴"), #selector(NSText.paste(_:)), "v"),
                                     (L("全选"), #selector(NSText.selectAll(_:)), "a")] {
            editMenu.addItem(NSMenuItem(title: title, action: action, keyEquivalent: key))
        }
        editItem.submenu = editMenu
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    @objc private func toggleLoginItem(_ sender: Any?) {
        setLoginItemEnabled(!["enabled", "requiresApproval"].contains(LoginItemManager.status))
    }

    private func setLoginItemEnabled(_ enabled: Bool) {
        do {
            try LoginItemManager.setEnabled(enabled)
            if enabled && LoginItemManager.status == "requiresApproval" { LoginItemManager.openSettings() }
        } catch {
            let alert = NSAlert()
            alert.messageText = L("无法更改开机启动")
            alert.addButton(withTitle: L("确定"))
            alert.runModal()
        }
        updateMenu()
        writeDiagnostics()
        DistributedNotificationCenter.default().postNotificationName(
            SnoopyCompanionBridge.stateNotification, object: nil, userInfo: nil, deliverImmediately: true
        )
    }

    @objc private func showLoginItemSettings(_ sender: Any?) { LoginItemManager.openSettings() }

    @objc private func toggleWallpaper(_ sender: Any?) {
        SnoopyPreferences.wallpaperEnabled.toggle()
        SnoopyPreferences.defaults.synchronize()
        applyPreferences()
        exitIfUnused()
    }

    @objc private func advanceWallpaperScene(_ sender: Any?) { advanceScene() }

    // MARK: The system wallpaper

    private var storeWatcher: DispatchSourceFileSystemObject?
    private var storeChange: DispatchWorkItem?

    /// System Settings replaces the store file when the user picks a
    /// wallpaper or screen saver; its folder changes then.
    private func watchSystemWallpaper() {
        guard SnoopyPreferences.systemWallpaperAvailable, storeWatcher == nil else { return }
        let descriptor = open(SnoopySystemWallpaper.storeURL.deletingLastPathComponent().path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self, weak source] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let flags = source?.data ?? []
                if flags.contains(.rename) || flags.contains(.delete) {
                    self.storeWatcher?.cancel()
                    self.storeWatcher = nil
                }
                self.storeChange?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if self.storeWatcher == nil { self.watchSystemWallpaper() }
                        self.followSystemWallpaper()
                    }
                }
                self.storeChange = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
            }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        storeWatcher = source
    }

    /// Choosing Snoopy in System Settings, or another wallpaper and screen
    /// saver there, switches the playback setting to match. Only a change
    /// counts: a new installation keeps its setting until Snoopy is chosen.
    private var lastSystemWallpaperSelection: SnoopySystemWallpaper.Selection?
    /// The mode follows what System Settings shows on the desktop: choosing
    /// Snoopy there switches to the system wallpaper, choosing another
    /// wallpaper back to the classic way. A screen-saver-only choice changes
    /// nothing.
    private func followSystemWallpaper() {
        guard SnoopyPreferences.systemWallpaperAvailable else { return }
        let selection = SnoopySystemWallpaper.selection
        guard selection != lastSystemWallpaperSelection else { return }
        lastSystemWallpaperSelection = selection
        let shown = selection.desktop
        let seenKey = "SnoopySystemWallpaperOnDesktop"
        let seen = SnoopyPreferences.defaults.object(forKey: seenKey) as? Bool
        if seen != shown {
            SnoopyPreferences.defaults.set(shown, forKey: seenKey)
            // Unknown before, only a Snoopy desktop is news.
            if (seen != nil || shown), SnoopyPreferences.usesSystemWallpaper != shown {
                SnoopyPreferences.usesSystemWallpaper = shown
                // Another wallpaper was just chosen; the app's own desktop
                // must not cover it.
                if !shown { SnoopyPreferences.wallpaperEnabled = false }
            }
            SnoopyPreferences.defaults.synchronize()
        }
        applyPreferences(refreshUsage: false)
        // An open settings window shows what the system shows.
        DistributedNotificationCenter.default().postNotificationName(
            SnoopyCompanionBridge.stateNotification, object: nil, userInfo: nil, deliverImmediately: true)
    }

    /// Snoopy's own desktop windows, and the system wallpaper when it shows
    /// Snoopy's wallpaper extension.
    private func advanceScene() {
        wallpaper.advanceToNextScene()
        if SnoopySystemWallpaper.isSelected { SnoopyCompanionBridge.postNextScene() }
    }

    /// Once, over the settings window: the login window after a restart may
    /// still show the black still an older Snoopy left there. macOS exports a
    /// new still only when the chosen wallpaper changes, so choosing another
    /// wallpaper for a moment and then Snoopy again replaces it.
    private func offerLoginPictureTip(over window: NSWindow) {
        let key = "SnoopyLoginPictureTipShown"
        let defaults = SnoopyPreferences.defaults
        guard SnoopyPreferences.systemWallpaperAvailable, !defaults.bool(forKey: key) else { return }
        guard SnoopySystemWallpaper.selection.desktop, LoginWindowPicture.mayBeBlank else {
            defaults.set(true, forKey: key)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, window.isVisible, window.attachedSheet == nil, !self.updater.isActive,
                      !defaults.bool(forKey: key) else { return }
                defaults.set(true, forKey: key)
                let alert = NSAlert()
                alert.messageText = L("重启后登录界面是黑的？")
                alert.informativeText = L("旧版 Snoopy 可能给开机后的登录界面留下了一张黑色画面。在「墙纸」设置里先换成别的墙纸，等半分钟，再换回 Snoopy，下次重启就会显示 Snoopy。")
                alert.addButton(withTitle: L("知道了"))
                alert.addButton(withTitle: L("打开墙纸设置…"))
                alert.beginSheetModal(for: window) { response in
                    if response == .alertSecondButtonReturn { SnoopySystemWallpaper.openSettings() }
                }
            }
        }
    }

    @objc private func checkForUpdates(_ sender: Any?) { updater.checkForUpdates() }

    @objc private func showSettings(_ sender: Any?) {
        _ = presentSettings()
    }

    private func presentSettings() -> Bool {
        do {
            // Settings can become key in an accessory app without adding a
            // second Snoopy icon to the Dock.
            NSApp.setActivationPolicy(.accessory)
            // Reopening from either entry point must preserve unsaved edits.
            if let panel = configurationWindow, panel.isVisible || panel.isMiniaturized {
                if panel.isMiniaturized { panel.deminiaturize(nil) }
                panel.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
                updateUsage()
                writeDiagnostics()
                return true
            }
            if configurationView == nil { configurationView = try wallpaper.makeConfigurationView() }
            guard let panel = configurationView?.configureSheet else { return false }
            configurationWindow = panel
            if let settingsCloseObserver { NotificationCenter.default.removeObserver(settingsCloseObserver) }
            settingsCloseObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: panel, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    DispatchQueue.main.async {
                        self?.updateUsage()
                        self?.exitIfUnused()
                    }
                }
            }
            if panel.isMiniaturized { panel.deminiaturize(nil) }
            panel.center()
            panel.makeKeyAndOrderFront(nil)
            // Opening gives the first control keyboard focus, and its focus
            // ring looks like a lasting hover; Tab still reaches every control.
            panel.makeFirstResponder(nil)
            NSApp.activate(ignoringOtherApps: true)
            updateUsage()
            writeDiagnostics()
            offerLoginPictureTip(over: panel)
            return true
        } catch {
            let alert = NSAlert()
            alert.messageText = L("设置不可用")
            alert.addButton(withTitle: L("确定"))
            alert.runModal()
            return false
        }
    }

    private func exitIfUnused() {
        guard !smokeMode, !weather.isRefreshing, !updater.isActive, !SnoopyPreferences.menuBarIconVisible, !wallpaper.enabled,
              !hasOpenSettingsWindow, SnoopyCompanionBridge.activeUsage().isEmpty,
              // The system wallpaper's scenes follow the weather this app fetches.
              !SnoopySystemWallpaper.isSelected else {
            idleExitScheduled = false
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(exitAfterGrace), object: nil)
            return
        }
        // Allow queued cross-process notifications to arrive before exiting.
        guard !idleExitScheduled else { return }
        idleExitScheduled = true
        perform(#selector(exitAfterGrace), with: nil, afterDelay: 3)
    }

    @objc private func exitAfterGrace() {
        idleExitScheduled = false
        guard !weather.isRefreshing, !updater.isActive, !SnoopyPreferences.menuBarIconVisible, !wallpaper.enabled,
              !hasOpenSettingsWindow, SnoopyCompanionBridge.activeUsage().isEmpty,
              !SnoopySystemWallpaper.isSelected else { return }
        NSApp.terminate(nil)
    }

    /// The time for today, the day for anything older.
    private static func shortTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        if Calendar.current.isDateInToday(date) {
            formatter.dateStyle = .none
            formatter.timeStyle = .short
        } else {
            formatter.setLocalizedDateFormatFromTemplate("Md")
        }
        return formatter.string(from: date)
    }

    private static func conditionTitle(_ condition: String) -> String {
        ["clear": L("晴"), "sunny": L("晴"), "cloudy": L("多云"), "rainy": L("雨"), "snowy": L("雪"),
         "icy": L("冻雨"), "stormy": L("雷暴"), "foggy": L("雾"), "windy": L("大风")][condition] ?? condition
    }

    private func runSmoke() {
        // Exercise actual desktop windows and the saver bundle without touching
        // normal preferences, network, credentials, or the system wallpaper.
        var captures: [[String: Any]] = []
        wallpaper.setEnabled(true)
        for (delay, action) in [(3.0, "initial"), (6.0, "paused"), (8.0, "resumed"), (12.0, "stopped")] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                if action == "paused" { self.wallpaper.setScreenSaverActive(true) }
                if action == "resumed" { self.wallpaper.setScreenSaverActive(false) }
                if action == "stopped" { self.wallpaper.setEnabled(false) }
                var capture = self.wallpaper.diagnostics()
                capture["stage"] = action
                captures.append(capture)
                if action == "stopped" {
                    if let output = self.smokeOutput,
                       let data = try? JSONSerialization.data(withJSONObject: captures, options: [.prettyPrinted, .sortedKeys]) {
                        try? data.write(to: output, options: .atomic)
                    }
                    NSApp.terminate(nil)
                }
            }
        }
    }
}

/// After a restart the login window shows a still that macOS exports from the
/// desktop wallpaper into /var/db/Wallpapers/<GeneratedUID>/ and copies to the
/// Preboot volume. Older versions of Snoopy's extension handed it a black
/// frame. WallpaperAgent exports again only when the chosen wallpaper differs
/// from the one recorded there, never because the picture changed.
enum LoginWindowPicture {
    /// The exported still may be Snoopy's black one: it is, or the folder is
    /// not readable (wallpaperexportd makes it root-only when it exports).
    static var mayBeBlank: Bool {
        guard let folder = userFolder else { return false }
        let metadataURL = folder.appendingPathComponent("Metadata.plist")
        guard let data = try? Data(contentsOf: metadataURL) else {
            let files = FileManager.default
            let parent = folder.deletingLastPathComponent().path
            return !files.isReadableFile(atPath: parent)
                || (files.fileExists(atPath: folder.path) && !files.isReadableFile(atPath: metadataURL.path))
        }
        guard let metadata = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let choices = (metadata["Content"] as? [String: Any])?["Choices"] as? [[String: Any]],
              choices.contains(where: { ($0["Provider"] as? String)?.hasPrefix(SnoopySystemWallpaper.providerPrefix) == true })
        else { return false }
        return isBlack(folder.appendingPathComponent("Wallpaper.png"))
    }

    private static var userFolder: URL? {
        guard let node = try? ODNode(session: .default(), type: ODNodeType(kODNodeTypeLocalNodes)),
              let record = try? node.record(withRecordType: kODRecordTypeUsers, name: NSUserName(),
                                            attributes: [kODAttributeTypeGUID]),
              let guid = (try? record.values(forAttribute: kODAttributeTypeGUID))?.first as? String,
              UUID(uuidString: guid) != nil
        else { return nil }
        return URL(fileURLWithPath: "/var/db/Wallpapers", isDirectory: true).appendingPathComponent(guid, isDirectory: true)
    }

    /// Every pixel of a small thumbnail is close to black.
    private static func isBlack(_ url: URL) -> Bool {
        let side = 32
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: side,
              ] as CFDictionary),
              let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let pixels = context.data
        else { return false }
        context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        let bytes = pixels.bindMemory(to: UInt8.self, capacity: side * side * 4)
        for index in 0..<(side * side) where max(bytes[index * 4], bytes[index * 4 + 1], bytes[index * 4 + 2]) > 16 {
            return false
        }
        return true
    }
}

// Keep one UI process even when separate saver hosts ask for it simultaneously.
let arguments = CommandLine.arguments
func argument(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else { return nil }
    return arguments[index + 1]
}

if arguments.contains("--login-item-status") || arguments.contains("--set-login-item") {
    var result: [String: String] = [:]
    var exitCode: Int32 = 0
    if arguments.contains("--set-login-item") {
        if let value = argument("--set-login-item"), ["enabled", "disabled"].contains(value) {
            do {
                try LoginItemManager.setEnabled(value == "enabled")
            } catch {
                result["errorTitle"] = LoginItemManager.isInstalledApplication ? L("无法更改开机启动") : L("请先安装 Snoopy")
                let error = error as NSError
                result["errorDetail"] = "\(error.domain) \(error.code)"
                exitCode = 3
            }
            DistributedNotificationCenter.default().postNotificationName(
                SnoopyCompanionBridge.stateNotification, object: nil, userInfo: nil, deliverImmediately: true
            )
            DistributedNotificationCenter.default().postNotificationName(
                SnoopyCompanionBridge.notification, object: nil, userInfo: nil, deliverImmediately: true
            )
        } else {
            result["errorTitle"] = L("开机启动选项无效")
            exitCode = 2
        }
    }
    result["status"] = LoginItemManager.status
    if let data = try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]) {
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0A]))
    }
    exit(exitCode)
}

if arguments.contains("--open-login-item-settings") {
    LoginItemManager.openSettings()
    exit(0)
}

if let rawProvider = argument("--check-credential"), let provider = SnoopyWeatherProvider(rawValue: rawProvider) {
    do {
        _ = try WeatherCredentialStore.read(provider: provider)
        print("{\"readable\":true}")
        exit(0)
    } catch {
        var status: Int32 = -1
        if case SnoopyWeatherError.credentialAccess(let value) = error { status = value }
        if case SnoopyWeatherError.credentialSave(let value) = error { status = value }
        print("{\"readable\":false,\"status\":\(status)}")
        exit(3)
    }
}

if arguments.contains("--store-credential") {
    do {
        let data = try FileHandle.standardInput.read(upToCount: 64 * 1024 + 1) ?? Data()
        guard data.count <= 64 * 1024,
              let value = try JSONSerialization.jsonObject(with: data) as? [String: String],
              let provider = value["provider"], let key = value["key"] else { exit(2) }
        try WeatherCredentialStore.save(provider: provider, key: key)
        exit(0)
    } catch {
        // Only our fixed, user-facing errors may leave the credential process.
        // Foundation parsing errors can include input fragments in userInfo.
        let title = (error as? SnoopyWeatherError)?.localizedDescription ?? L("API Key 保存失败")
        if let data = try? JSONSerialization.data(withJSONObject: ["errorTitle": title], options: [.sortedKeys]) {
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data([0x0A]))
        }
        exit(3)
    }
}

#if SNOOPY_WEATHER_FLOW_SMOKE
if let output = argument("--weather-flow-smoke") {
    let smokeApplication = NSApplication.shared
    smokeApplication.setActivationPolicy(.accessory)
    MainActor.assumeIsolated {
        Task {
            do { try await CompanionWeatherFlowSmoke.run(output: URL(fileURLWithPath: output)) }
            catch {
                fputs("Weather flow smoke failed: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
            smokeApplication.terminate(nil)
        }
        smokeApplication.run()
    }
    exit(0)
}
#endif

if arguments.contains("--prepare-assets") {
    AssetPackSupport.adoptSupportDirectoryName()
    do {
        var owner = Bundle.main.bundleURL
        for _ in 0..<3 { owner.deleteLastPathComponent() }
        let location = try AssetPackSupport.prepareForInstallation(
            bundleResourcesURL: owner.appendingPathComponent("Contents/Resources"),
            sourceResourcesURL: argument("--assets-source").map { URL(fileURLWithPath: $0) },
            sourceDerivedMediaURL: argument("--derived-source").map { URL(fileURLWithPath: $0) },
            updateAssets: arguments.contains("--update-assets"),
            externalRoot: AssetPackSupport.runtimeRoot
        )
        print(String(format: L("素材包已就绪：%@"), location.assetsRoot.path))
        exit(0)
    } catch AssetPackError.unavailable where arguments.contains("--allow-missing-assets")
        && argument("--assets-source") == nil && !arguments.contains("--update-assets") {
        // A program-only installation opens the missing-assets setup screen.
        // Explicit imports and failed migrations still fail without replacing the app.
        print(String(format: L("尚未安装素材包：%@"), AssetPackSupport.runtimeRoot.path))
        exit(0)
    } catch {
        fputs(String(format: L("素材迁移失败：%@"), error.localizedDescription) + "\n", stderr)
        exit(4)
    }
}

let application = NSApplication.shared
let smokeOutput = argument("--smoke").map { URL(fileURLWithPath: $0) }
var lockDescriptor: Int32 = -1
if smokeOutput == nil {
    let submittedCommand = argument("--command").flatMap { SnoopyCompanionBridge.send(command: $0) }
    if let directory = try? SnoopyCompanionBridge.privateDirectory("") {
        lockDescriptor = open(directory.appendingPathComponent("companion.lock").path, O_CREAT | O_RDWR, 0o600)
        if lockDescriptor >= 0, flock(lockDescriptor, LOCK_EX | LOCK_NB) != 0 {
            if submittedCommand == nil {
                // Another instance owns the lock: tell it once, then take over
                // only if it was quitting and lets go within 3 seconds.
                DistributedNotificationCenter.default().postNotificationName(
                    SnoopyCompanionBridge.notification, object: nil, userInfo: nil, deliverImmediately: true
                )
                var acquired = false
                for _ in 0..<30 {
                    usleep(100_000)
                    if flock(lockDescriptor, LOCK_EX | LOCK_NB) == 0 { acquired = true; break }
                }
                if !acquired { exit(0) }
            }
            var acquired = submittedCommand == nil
            for _ in 0..<30 where !acquired {
                DistributedNotificationCenter.default().postNotificationName(SnoopyCompanionBridge.notification, object: nil, userInfo: nil, deliverImmediately: true)
                if let submittedCommand, !FileManager.default.fileExists(atPath: submittedCommand.path) { exit(0) }
                if flock(lockDescriptor, LOCK_EX | LOCK_NB) == 0 { acquired = true; break }
                usleep(100_000)
            }
            if !acquired { exit(5) }
        }
    }
}
MainActor.assumeIsolated {
    let delegate = CompanionDelegate(smokeOutput: smokeOutput)
    application.delegate = delegate
    application.run()
    withExtendedLifetime(delegate) {}
}
if lockDescriptor >= 0 { close(lockDescriptor) }
