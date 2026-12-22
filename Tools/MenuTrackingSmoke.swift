import AppKit

// This file is concatenated with CompanionDelegate by MenuTrackingSmoke.py.
// Stand-ins isolate menu presentation from credentials, network, wallpaper,
// login-item registration and the user's installed companion.
@MainActor
final class UpdateController {
    var canPresentAutomatically: (() -> Bool)?
    var onIdle: (() -> Void)?
    var isActive = false
    func start() {}
    func stop() {}
    func checkForUpdates() {}
}

@MainActor
final class WeatherRuntime {
    var onUpdate: (() -> Void)?
    var isRefreshing = false
    private(set) var isUsageActive = false
    var nextRefreshAt: Date?
    func start() {}
    func stop() {}
    func refresh(force: Bool, interactiveLocation: Bool) {}
    func refreshFromUserRequest() {}
    func setUsageActive(_ value: Bool, refreshIfActivated: Bool) { isUsageActive = value }
}

@MainActor
final class WallpaperController {
    var enabled = false
    var errorTitle: String?
    var onChange: (() -> Void)?
    var hasRunningPlayback = false
    var nextSceneRequests = 0
    func advanceToNextScene() { nextSceneRequests += 1 }
    func preferencesChanged() {}
    func setEnabled(_ value: Bool) { enabled = value; onChange?() }
    func setScreenSaverActive(_ value: Bool) {}
    func makeConfigurationView() throws -> ScreenSaverView {
        guard let view = MenuSmokeConfigurationView(frame: NSRect(x: 0, y: 0, width: 320, height: 180), isPreview: true) else {
            throw CocoaError(.coderReadCorrupt)
        }
        return view
    }
    func diagnostics() -> [String: Any] { [:] }
    func stop() {}
}

@MainActor
final class MenuSmokeConfigurationView: ScreenSaverView {
    let field = NSTextField(frame: NSRect(x: 24, y: 42, width: 272, height: 28))
    private lazy var panel: NSWindow = {
        let panel = NSWindow(contentRect: NSRect(x: 160, y: 160, width: 320, height: 110),
                             styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.title = "Snoopy 菜单回归测试"
        panel.contentView?.addSubview(field)
        return panel
    }()
    override var hasConfigureSheet: Bool { true }
    override var configureSheet: NSWindow? { panel }
}

@MainActor
enum LoginItemManager {
    static var status = "notRegistered"
    static let isInstalledApplication = true
    static func setEnabled(_ value: Bool) throws { status = value ? "enabled" : "notRegistered" }
    static func openSettings() {}
    static func isAutomaticLaunch(_ event: NSAppleEventDescriptor?) -> Bool { false }
    static func unregisterForUninstall() {}
}

@MainActor
enum SnoopyCompanionBridge {
    static let stateNotification = Notification.Name("Snoopy.MenuSmoke.State")
    static let notification = Notification.Name("Snoopy.MenuSmoke.Command")
    static let settingsPresentedNotification = Notification.Name("Snoopy.MenuSmoke.Settings")
    struct Usage { var kind: String }
    static func activeUsage() -> [Usage] { [] }
    static func takeCommands() -> [String] { [] }
    static func privateDirectory(_ value: String) throws -> URL { throw CocoaError(.featureUnsupported) }
    static func postNextScene() {}
    static var soundPosts = 0
    static func postSoundSettingsChanged() { soundPosts += 1 }
}

@MainActor
enum SnoopySystemWallpaper {
    struct Selection: Equatable {
        var desktop = false
        var screenSaver = false
        var any: Bool { desktop || screenSaver }
    }
    static var selection = Selection()
    static var isSelected: Bool { selection.any }
    static let storeURL = URL(fileURLWithPath: "/dev/null")
    static let providerPrefix = "com.dingdangnao.snoopy."
    static func openSettings() {}
}

struct SnoopyUninstaller {
    struct Outcome { var failed: [URL] = [] }
    let assetPack = URL(fileURLWithPath: "/dev/null")
    static func current(removingAssetPack: Bool) -> SnoopyUninstaller { SnoopyUninstaller() }
    func perform() -> Outcome { Outcome() }
    func removeLeftovers() {}
}

enum WeatherCredentialStore {
    static func deleteAll() {}
}

private struct MenuSmokeFailure: Error, CustomStringConvertible {
    let description: String
}

extension CompanionDelegate {
    fileprivate func verifyWeatherUsage() throws -> [String: Any] {
        func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            if !condition() { throw MenuSmokeFailure(description: message) }
        }
        let originalSmokeMode = smokeMode
        let originalMenuVisibility = SnoopyPreferences.menuBarIconVisible
        let originalWallpaperEnabled = wallpaper.enabled
        smokeMode = false
        defer {
            NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(exitAfterGrace), object: nil)
            idleExitScheduled = false
            maintenanceTimer?.invalidate(); maintenanceTimer = nil
            weather.setUsageActive(false, refreshIfActivated: false)
            SnoopyPreferences.menuBarIconVisible = originalMenuVisibility
            wallpaper.enabled = originalWallpaperEnabled
            smokeMode = originalSmokeMode
        }

        wallpaper.enabled = false
        wallpaper.hasRunningPlayback = false
        SnoopyPreferences.menuBarIconVisible = true
        updateUsage()
        try require(weather.isUsageActive, "menu-only weather was suspended")
        exitIfUnused()
        try require(!idleExitScheduled, "menu-only companion would exit")

        SnoopyPreferences.menuBarIconVisible = false
        wallpaper.enabled = true
        updateUsage()
        try require(weather.isUsageActive, "paused wallpaper suspended weather")
        exitIfUnused()
        try require(!idleExitScheduled, "paused wallpaper companion would exit")

        wallpaper.enabled = false
        updateUsage()
        try require(!weather.isUsageActive, "unused companion retained weather activity")
        exitIfUnused()
        try require(idleExitScheduled, "unused companion no longer exits")
        SnoopyPreferences.menuBarIconVisible = true
        exitIfUnused()
        try require(!idleExitScheduled, "returning menu did not cancel idle exit")

        SnoopyPreferences.weatherEnabled = true
        SnoopyPreferences.weatherAutoLocation = false
        SnoopyPreferences.weatherProvider = .openMeteo
        let location = SnoopyWeatherLocation(name: "Fixture", latitude: 0, longitude: 0, source: "manual")
        SnoopyPreferences.save(weatherLocation: location)
        let old = Date().addingTimeInterval(-4 * 86400)
        SnoopyPreferences.save(weatherSnapshot: SnoopyWeatherSnapshot(
            conditions: ["clear"], observedAt: old, expiresAt: old.addingTimeInterval(3600), fetchedAt: old,
            provider: .openMeteo, locationIdentifier: location.identifier,
            configurationIdentifier: SnoopyPreferences.weatherConfigurationIdentifier
        ))
        let menu = NSMenu()
        SnoopyPreferences.weatherStatus = "Open-Meteo · 天气服务暂不可用"
        populateMenu(menu)
        try require(menu.items.contains { $0.title == "Open-Meteo · 天气服务暂不可用" },
                    "old cache hid the current weather failure")
        func weatherParts() -> [String] { menu.items.first?.title.components(separatedBy: " · ") ?? [] }
        try require(weatherParts().count == 3 && weatherParts().first == "Fixture",
                    "place, weather and the last successful update are not one line")
        try require(menu.items.first?.toolTip?.hasPrefix("最后更新：") == true, "the full update time is not in the tooltip")
        try require(menu.items.filter { $0.title.hasPrefix("Fixture") || $0.title.hasPrefix("最后更新：") }.count == 1,
                    "weather takes more than one line")
        let oldTime = weatherParts().last
        SnoopyPreferences.save(weatherSnapshot: SnoopyWeatherSnapshot(
            conditions: ["clear"], fetchedAt: .now, provider: .openMeteo, locationIdentifier: location.identifier,
            configurationIdentifier: SnoopyPreferences.weatherConfigurationIdentifier
        ))
        populateMenu(menu)
        try require(weatherParts().count == 3 && weatherParts()[1] == "晴" && weatherParts().last != oldTime,
                    "current weather is not shown with its time")
        SnoopyPreferences.save(weatherSnapshot: SnoopyWeatherSnapshot(conditions: ["clear"], provider: .caiyun))
        populateMenu(menu)
        try require(menu.items.first?.title == "Fixture · 暂无天气" && menu.items.first?.toolTip == nil,
                    "a time is shown without weather")
        SnoopyPreferences.weatherStatus = "已更新 · 10:00"
        populateMenu(menu)
        try require(!menu.items.contains { $0.title.hasPrefix("已更新") }, "success added a redundant menu status")
        SnoopyPreferences.weatherStatus = "Open-Meteo · 更新中"
        populateMenu(menu)
        try require(!menu.items.contains { $0.title.hasSuffix("更新中") }, "in-flight status appeared as a failure")
        SnoopyPreferences.weatherEnabled = false
        SnoopyPreferences.weatherStatus = "Open-Meteo · 天气服务暂不可用"
        populateMenu(menu)
        try require(!menu.items.contains { $0.title.hasSuffix("天气服务暂不可用") }, "disabled weather showed a stale failure")
        try require(!menu.items.contains { $0.title.hasPrefix("最后更新：") || $0.title.hasPrefix("Fixture · ") },
                    "disabled weather still showed place, weather or update time")
        try require(menu.items.first?.isSeparatorItem == false, "menu without weather starts with a separator")
        return ["menuOnlyKeepsWeatherActive": true, "pausedWallpaperKeepsWeatherActive": true,
                "unusedCompanionStillExits": true, "weatherFailureVisibleWithOldCache": true,
                "weatherSuccessAndDisabledStatesStayConcise": true]
    }

    fileprivate func verifyNextScene() throws -> [String: Any] {
        func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            if !condition() { throw MenuSmokeFailure(description: message) }
        }
        defer { wallpaper.hasRunningPlayback = false }
        let menu = NSMenu()
        let action = #selector(advanceWallpaperScene(_:))
        wallpaper.hasRunningPlayback = false
        populateMenu(menu)
        guard let index = menu.items.firstIndex(where: { $0.action == action }), index > 0 else {
            throw MenuSmokeFailure(description: "next scene item missing")
        }
        try require(menu.items[index - 1].action == #selector(toggleWallpaper(_:)),
                    "next scene is not next to the wallpaper switch")
        try require(!menu.items[index].isEnabled, "next scene enabled without a running wallpaper")
        wallpaper.hasRunningPlayback = true
        populateMenu(menu)
        try require(menu.items[index].action == action && menu.items[index].isEnabled && menu.items[index].target === self,
                    "next scene disabled while the wallpaper is running")
        try require(NSApp.sendAction(action, to: menu.items[index].target, from: menu.items[index]),
                    "next scene action was not delivered")
        try require(wallpaper.nextSceneRequests == 1, "next scene did not reach the wallpaper")
        return ["nextSceneFollowsRunningWallpaper": true]
    }

    fileprivate func verifySoundMenu() throws -> [String: Any] {
        func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            if !condition() { throw MenuSmokeFailure(description: message) }
        }
        let menu = NSMenu()
        func sound() throws -> (saver: NSMenuItem, desktop: NSMenuItem, slider: NSSlider) {
            populateMenu(menu)
            guard let items = menu.items.first(where: { $0.title == "声音" })?.submenu?.items, items.count >= 4,
                  let slider = items.last?.view?.subviews.compactMap({ $0 as? NSSlider }).first else {
                throw MenuSmokeFailure(description: "sound submenu missing")
            }
            return (items[0], items[1], slider)
        }
        SnoopyPreferences.unifiedDisplaysEnabled = true
        SnoopyPreferences.wallpaperEnabled = false
        var rows = try sound()
        try require(rows.saver.state == .off && rows.saver.isEnabled, "saver sound is not off by default")
        try require(!rows.desktop.isEnabled && !rows.slider.isEnabled, "sound without a wallpaper can be changed")

        var posts = SnoopyCompanionBridge.soundPosts
        try require(NSApp.sendAction(rows.saver.action!, to: rows.saver.target, from: rows.saver), "saver sound not delivered")
        try require(SnoopyPreferences.soundEnabled && SnoopyCompanionBridge.soundPosts == posts + 1, "saver sound was not applied")
        SnoopyPreferences.wallpaperEnabled = true
        rows = try sound()
        try require(rows.saver.state == .on && rows.desktop.isEnabled && rows.slider.isEnabled, "sound rows did not follow")
        try require(NSApp.sendAction(rows.desktop.action!, to: rows.desktop.target, from: rows.desktop), "desktop sound not delivered")
        try require(SnoopyPreferences.wallpaperSoundEnabled, "desktop sound was not applied")

        // A fast drag is saved at every step, posted seldom, and ends with a post.
        posts = SnoopyCompanionBridge.soundPosts
        for step in 1...50 {
            rows.slider.doubleValue = Double(step) / 100
            _ = NSApp.sendAction(rows.slider.action!, to: rows.slider.target, from: rows.slider)
        }
        try require(abs(SnoopyPreferences.soundVolume - 0.5) < 0.001, "the volume was not saved as it moved")
        let end = Date().addingTimeInterval(0.2)
        while Date() < end { _ = RunLoop.main.run(mode: .eventTracking, before: end) }
        let dragPosts = SnoopyCompanionBridge.soundPosts - posts
        try require((1...5).contains(dragPosts), "a drag posted \(dragPosts) times")
        rows = try sound()
        try require(abs(rows.slider.doubleValue - 0.5) < 0.001, "the menu shows another volume")

        SnoopyPreferences.unifiedDisplaysEnabled = false
        rows = try sound()
        let allowed = NSScreen.screens.count <= 1
        try require(rows.saver.isEnabled == allowed && rows.slider.isEnabled == allowed,
                    "sound does not follow Unified Displays")
        SnoopyPreferences.unifiedDisplaysEnabled = true
        return ["soundMenuFollowsSettings": true, "volumeDragPosts": dragPosts]
    }

    fileprivate func verifyLoginItem() throws -> [String: Any] {
        func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            if !condition() { throw MenuSmokeFailure(description: message) }
        }
        let original = LoginItemManager.status
        defer { LoginItemManager.status = original }
        let menu = NSMenu()
        let action = #selector(toggleLoginItem(_:))
        let cases: [(status: String, shown: NSControl.StateValue, afterClick: String)] = [
            ("notRegistered", .off, "enabled"), ("enabled", .on, "notRegistered"),
            ("requiresApproval", .mixed, "notRegistered"),
        ]
        for (status, shown, afterClick) in cases {
            LoginItemManager.status = status
            populateMenu(menu)
            guard let item = menu.items.first(where: { $0.action == action }) else {
                throw MenuSmokeFailure(description: "login item missing from the menu")
            }
            try require(item.state == shown, "login item shows the wrong state for \(status)")
            try require(menu.items.contains { $0.action == #selector(showLoginItemSettings(_:)) } == (status == "requiresApproval"),
                        "the way to Login Items settings is not offered exactly while approval is pending")
            try require(NSApp.sendAction(action, to: item.target, from: item), "login item action was not delivered")
            try require(LoginItemManager.status == afterClick,
                        "choosing the login item at \(status) left it at \(LoginItemManager.status)")
        }
        return ["loginItemTogglesFromEveryState": true]
    }

    fileprivate func verifyMenuTracking(showPopups: Bool) throws -> [String: Any] {
        func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            if !condition() { throw MenuSmokeFailure(description: message) }
        }
        func run(_ mode: RunLoop.Mode, for duration: TimeInterval) {
            let deadline = Date().addingTimeInterval(duration)
            while Date() < deadline { _ = RunLoop.main.run(mode: mode, before: deadline) }
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.isVisible = false
        statusItem = item
        defer { NSStatusBar.system.removeStatusItem(item); statusItem = nil }
        updateMenu()
        guard let menu = statusItem?.menu else { throw MenuSmokeFailure(description: "menu not installed") }
        let minimumRows = menu.items.count
        try require(menu.items.last?.title == "退出 Snoopy", "initial trailing blank row")
        var cycles = 0, updates = 0, failures: [String] = []
        var largestHeight: CGFloat = 0, smallestHeight = CGFloat.greatestFiniteMagnitude

        func changeState(_ iteration: Int) {
            self.wallpaper.errorTitle = iteration.isMultiple(of: 2) ? "测试壁纸状态" : nil
            LoginItemManager.status = iteration.isMultiple(of: 3) ? "requiresApproval" : "notRegistered"
            self.wallpaper.enabled = iteration.isMultiple(of: 2)
            self.updateMenu()
            updates += 1
        }

        for cycle in 0..<100 {
            menuNeedsUpdate(menu)
            let snapshot = menu.items
            let titles = snapshot.map(\.title)
            let size = menu.size
            menuWillOpen(menu)
            let timer = Timer(timeInterval: 0.001, repeats: false) { _ in
                MainActor.assumeIsolated {
                    for offset in 0..<10 { changeState(cycle * 11 + offset) }
                }
            }
            RunLoop.main.add(timer, forMode: .eventTracking)
            run(.eventTracking, for: 0.005)
            try require(menu.items.count == snapshot.count, "open menu row count changed")
            try require(zip(menu.items, snapshot).allSatisfy { $0 === $1 }, "open menu items were replaced")
            try require(menu.items.map(\.title) == titles, "open menu titles changed")
            try require(menu.size == size, "open menu geometry changed")
            // AppKit may request another update while tracking. It must not
            // bypass the same visible-snapshot guarantee.
            menuNeedsUpdate(menu)
            try require(zip(menu.items, snapshot).allSatisfy { $0 === $1 }, "delegate update replaced open rows")
            menuDidClose(menu)
            run(.default, for: 0.005)
            try require(!menuRefreshPending, "queued update was not consumed")
            try require(menu.items.last?.title == "退出 Snoopy", "trailing blank row after close")
            let expectedRows = minimumRows + (wallpaper.errorTitle == nil ? 0 : 1)
                + (LoginItemManager.status == "requiresApproval" ? 1 : 0)
            try require(menu.items.count == expectedRows, "closed menu row count stale")
            largestHeight = max(largestHeight, menu.size.height)
            smallestHeight = min(smallestHeight, menu.size.height)
            cycles += 1
        }

        var popupCycles = 0
        if showPopups {
            let host = NSWindow(contentRect: NSRect(x: 160, y: 160, width: 32, height: 32),
                                styleMask: .borderless, backing: .buffered, defer: false)
            host.isReleasedWhenClosed = false
            defer { host.close() }
            for cycle in 0..<12 {
                var updateFired = false, closeFired = false
                let timer = Timer(timeInterval: 0.03, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        guard let visibleMenu = self.statusItem?.menu, self.trackingMenu === visibleMenu else {
                            failures.append("real popup did not begin tracking")
                            self.statusItem?.menu?.cancelTrackingWithoutAnimation()
                            return
                        }
                        let items = visibleMenu.items, size = visibleMenu.size
                        for offset in 0..<10 { changeState(cycle * 11 + offset) }
                        if !zip(visibleMenu.items, items).allSatisfy({ $0 === $1 }) || visibleMenu.items.count != items.count {
                            failures.append("real popup replaced visible rows")
                        }
                        if visibleMenu.size != size { failures.append("real popup height changed") }
                        updateFired = true
                        visibleMenu.cancelTrackingWithoutAnimation()
                        closeFired = true
                    }
                }
                RunLoop.main.add(timer, forMode: .eventTracking)
                _ = menu.popUp(positioning: nil, at: NSPoint(x: 10, y: 10), in: host.contentView)
                timer.invalidate()
                run(.default, for: 0.02)
                try require(updateFired && closeFired, "popup callback did not complete")
                try require(trackingMenu == nil && !menuRefreshPending, "real popup did not flush updates")
                try require(menu.items.last?.title == "退出 Snoopy", "real popup trailing blank row")
                popupCycles += 1
            }
        }
        try require(failures.isEmpty, failures.joined(separator: "; "))
        try require(largestHeight > smallestHeight, "test never exercised a shrinking menu")
        return ["passed": true, "isolatedCycles": cycles, "realPopupCycles": popupCycles,
                "asyncUpdates": updates, "minimumRows": minimumRows,
                "smallestHeight": smallestHeight, "largestHeight": largestHeight,
                "openMenuGeometryStable": true, "noTrailingBlankRows": true]
    }

    fileprivate func verifyAccessorySettings() throws -> [String: Any] {
        func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            if !condition() { throw MenuSmokeFailure(description: message) }
        }
        func settle(_ duration: TimeInterval = 0.2) {
            let end = Date().addingTimeInterval(duration)
            while Date() < end { _ = RunLoop.main.run(mode: .default, before: end) }
        }
        try require(presentSettings(), "settings did not open")
        guard let window = configurationWindow, let view = configurationView as? MenuSmokeConfigurationView else {
            throw MenuSmokeFailure(description: "missing test configuration window")
        }
        defer { window.close() }
        settle()
        try require(NSApp.activationPolicy() == .accessory, "settings added a Dock app")
        try require(window.isVisible && window.canBecomeKey, "accessory settings are not interactive")
        try require(window.makeFirstResponder(view.field), "text field cannot become first responder")
        guard let editor = window.firstResponder as? NSTextView else {
            throw MenuSmokeFailure(description: "native field editor missing")
        }
        editor.insertText("menu-smoke-draft", replacementRange: NSRange(location: NSNotFound, length: 0))
        window.makeFirstResponder(nil)
        try require(view.field.stringValue == "menu-smoke-draft", "native text editing failed")
        window.miniaturize(nil)
        settle()
        try require(window.isMiniaturized, "settings cannot minimize")
        try require(presentSettings(), "settings did not reopen")
        settle()
        try require(configurationWindow === window && !window.isMiniaturized && window.isVisible,
                    "reopening failed to restore the same settings window")
        try require(view.field.stringValue == "menu-smoke-draft", "reopening lost unsaved text")
        try require(NSApp.activationPolicy() == .accessory, "reopening added a Dock app")
        return ["settingsRemainAccessory": true, "nativeFieldEditorWorks": true,
                "minimizeReopenPreservesDraft": true]
    }
}

MainActor.assumeIsolated {
    do {
        guard let suite = ProcessInfo.processInfo.environment["SNOOPY_PREFERENCES_SUITE"],
              suite.hasPrefix("com.dingdangnao.snoopy.test.menu.") else {
            throw MenuSmokeFailure(description: "isolated preferences required")
        }
        SnoopyPreferences.defaults.removePersistentDomain(forName: suite)
        defer { SnoopyPreferences.defaults.removePersistentDomain(forName: suite) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let delegate = CompanionDelegate(smokeOutput: URL(fileURLWithPath: "/dev/null"))
        var report = try delegate.verifyMenuTracking(showPopups: CommandLine.arguments.contains("--popups"))
        if CommandLine.arguments.contains("--window") {
            report.merge(try delegate.verifyAccessorySettings()) { _, value in value }
        }
        report.merge(try delegate.verifyWeatherUsage()) { _, value in value }
        report.merge(try delegate.verifyNextScene()) { _, value in value }
        report.merge(try delegate.verifySoundMenu()) { _, value in value }
        report.merge(try delegate.verifyLoginItem()) { _, value in value }
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0A]))
    } catch {
        fputs("Menu tracking failed: \(error)\n", stderr)
        exit(1)
    }
}
