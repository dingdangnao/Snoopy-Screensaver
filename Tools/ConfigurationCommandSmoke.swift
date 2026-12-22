import AppKit
import Foundation

/// Compile with core sources and SnoopyConfigurationController only.
/// Do not compile CompanionBridge: this in-memory substitute prevents all
/// runtime commands, credential persistence, network and companion launches.
/// Settings apply as they change; every command is recorded together with
/// the preferences as they were when it was sent.
@MainActor
enum SnoopyCompanionBridge {
    static var applicationURL: URL? { nil }
    static let stateNotification = Notification.Name("com.dingdangnao.snoopy.test.command-smoke")
    static let notification = Notification.Name("com.dingdangnao.snoopy.test.command-smoke.command")
    /// Commands ("command:refresh"), credential saves ("store:caiyun") and
    /// sound announcements ("sound"), in the order they happened.
    static var events: [String] = []
    static var preferenceSnapshots: [[String: Any]] = []
    static var receivedOnlyDummyCredentials = true
    static var credentialReadResults: [String: Bool] = [:]
    static var credentialReadDelays: [String: TimeInterval] = [:]
    static var credentialReadQueries: [String] = []
    static var completedCredentialReadQueries: [String] = []
    static var failCredentialStore = false
    static var credentialStoreAttempts = 0
    static var lastStoredKeyByProvider: [String: String] = [:]

    static var commands: [String] {
        events.filter { $0.hasPrefix("command:") }.map { String($0.dropFirst("command:".count)) }
    }

    static func setUsage(id: String, active: Bool, kind: String) {}
    static func openAssetDirectory() {}
    static func openSettings(completion: @escaping (Bool) -> Void) { completion(false) }
    static func postSoundSettingsChanged() { events.append("sound") }
    static func credentialIsReadable(provider: String) async throws -> Bool {
        credentialReadQueries.append(provider)
        let readable = credentialReadResults[provider] ?? false
        let delay = credentialReadDelays[provider] ?? 0
        // Deliberately return late even if the caller cancels: the controller
        // must reject a stale provider result rather than relying on the client.
        if delay > 0 {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { continuation.resume() }
            }
        }
        completedCredentialReadQueries.append(provider)
        return readable
    }
    static func storeCredential(provider: String, key: String) async throws {
        credentialStoreAttempts += 1
        receivedOnlyDummyCredentials = receivedOnlyDummyCredentials && (
            (provider == SnoopyWeatherProvider.caiyun.rawValue && key == "dummy-A") ||
            (provider == SnoopyWeatherProvider.qweather.rawValue && key == "dummy-B"))
        // A real save takes a moment; a command sent meanwhile must wait for it.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { continuation.resume() }
        }
        if failCredentialStore {
            throw NSError(domain: "ConfigurationCommandSmoke", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "测试保存失败"])
        }
        events.append("store:\(provider)")
        lastStoredKeyByProvider[provider] = key
        credentialReadResults[provider] = true
    }
    static func send(command: String) {
        events.append("command:\(command)")
        // Capture at dispatch, so the test detects commands preceding settings.
        preferenceSnapshots.append([
            "enabled": SnoopyPreferences.weatherEnabled,
            "provider": SnoopyPreferences.weatherProvider.rawValue,
            "hours": SnoopyPreferences.weatherRefreshHours,
            "autoLocation": SnoopyPreferences.weatherAutoLocation,
            "host": SnoopyPreferences.qweatherHost,
            "city": SnoopyPreferences.defaults.string(forKey: SnoopyPreferences.cityNameKey) ?? "",
            "menu": SnoopyPreferences.menuBarIconVisible,
            "wallpaper": SnoopyPreferences.wallpaperEnabled,
            "unified": SnoopyPreferences.unifiedDisplaysEnabled,
            "sound": SnoopyPreferences.soundEnabled,
            "wallpaperSound": SnoopyPreferences.wallpaperSoundEnabled,
            "volume": SnoopyPreferences.soundVolume,
        ])
    }
}

/// What System Settings shows; nothing here opens it.
@MainActor
enum SnoopySystemWallpaper {
    struct Selection {
        var desktop = false
        var screenSaver = false
    }
    static var selection = Selection()
    static func openSettings() {}
    static func openScreenSaverSettings() {}
}

@main
@MainActor
enum ConfigurationCommandSmoke {
    static func main() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let suite = environment["SNOOPY_PREFERENCES_SUITE"],
              suite.hasPrefix("com.dingdangnao.snoopy.test."),
              environment["SNOOPY_WEATHER_CACHE_ROOT"]?.hasPrefix("/private/tmp/") == true else {
            throw failure("isolated preferences and weather cache are required")
        }
        SnoopyPreferences.defaults.removePersistentDomain(forName: suite)
        defer { SnoopyPreferences.defaults.removePersistentDomain(forName: suite) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        // Closing the window announces itself without a command file.
        let closing = DistributedNotificationCenter.default().addObserver(
            forName: SnoopyCompanionBridge.notification, object: "usageChanged", queue: .main
        ) { _ in MainActor.assumeIsolated { SnoopyCompanionBridge.events.append("command:usageChanged") } }
        defer { DistributedNotificationCenter.default().removeObserver(closing) }
        let controller = SnoopyConfigurationController()
        let window = controller.window
        guard let content = window.contentView else { throw failure("missing settings content") }
        let controls = descendants(of: content).compactMap { $0 as? NSControl }
        func button(_ title: String) throws -> NSButton {
            guard let value = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else {
                throw failure("missing expected button: \(title)")
            }
            return value
        }
        func toggle(_ title: String) throws -> NSSwitch {
            guard let value = controls.compactMap({ $0 as? NSSwitch }).first(where: { $0.accessibilityLabel() == title }) else {
                throw failure("missing expected switch: \(title)")
            }
            return value
        }
        let enabled = try toggle("天气联动"), autoLocation = try toggle("跟随系统位置")
        let menu = try toggle("显示菜单栏图标"), wallpaper = try toggle("动态桌面"), unified = try toggle("统一显示器")
        let refresh = try button("更新天气"), locate = try button("获取位置"), done = try button("完成")
        guard let provider = controls.compactMap({ $0 as? NSPopUpButton }).first(where: {
            $0.itemTitles == SnoopyWeatherProvider.allCases.map(\.title)
        }), let frequency = controls.compactMap({ $0 as? NSPopUpButton }).first(where: {
            $0.itemTitles == SnoopyPreferences.refreshHourChoices.map { "\($0) 小时" }
        }), let key = controls.compactMap({ $0 as? NSSecureTextField }).first,
        let host = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.placeholderString == "xxxxxxxx.qweatherapi.com" }),
        let city = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.placeholderString == "城市" }),
        let saverSound = controls.first(where: { $0.identifier?.rawValue == "settings.sound.screenSaver" }) as? NSSwitch,
        let wallpaperSound = controls.first(where: { $0.identifier?.rawValue == "settings.sound.wallpaper" }) as? NSSwitch,
        let volume = controls.first(where: { $0.identifier?.rawValue == "settings.sound.volume" }) as? NSSlider else {
            throw failure("missing expected input controls")
        }
        // Shown without activating: typing in another app stays there.
        window.makeKeyAndOrderFront(nil)
        run(0.2)
        try awaitReady(content)
        try require(saverSound.state == .off && wallpaperSound.state == .off && volume.doubleValue == 1
                    && menu.state == .on && wallpaper.state == .off && unified.state == .on,
                    "untouched settings did not load their defaults")
        try require(SnoopyCompanionBridge.commands.isEmpty, "opening the settings sent a command")

        var passed: [String] = []
        var last: [String: Any] { SnoopyCompanionBridge.preferenceSnapshots.last ?? [:] }
        func events(since count: Int) -> [String] { Array(SnoopyCompanionBridge.events.dropFirst(count)) }
        /// Runs `change` and waits until exactly `expected` has happened since.
        func expect(_ expected: [String], inAnyOrder: Bool = false, _ message: String, after change: () throws -> Void) throws {
            let before = SnoopyCompanionBridge.events.count
            try change()
            try awaitCondition("\(message): \(events(since: before)) instead of \(expected)") { events(since: before).count >= expected.count }
            run(0.25)
            let happened = events(since: before)
            try require(inAnyOrder ? happened.sorted() == expected.sorted() : happened == expected,
                        "\(message): \(happened) instead of \(expected)")
        }

        // Display and sound switches.
        let display = ["command:displayPreferencesChanged", "sound"]
        try expect(display, "hiding the menu bar icon") { menu.state = .off; try perform(menu) }
        try require(last["menu"] as? Bool == false, "the menu bar choice was sent before it was saved")
        try expect(display, "turning the wallpaper on") { wallpaper.state = .on; try perform(wallpaper) }
        try require(last["wallpaper"] as? Bool == true && wallpaperSound.isEnabled, "the wallpaper choice was sent before it was saved")
        try expect(display, "turning Unified Displays off") { unified.state = .off; try perform(unified) }
        try require(last["unified"] as? Bool == false, "the Unified Displays choice was sent before it was saved")
        try expect(display, "turning Unified Displays on") { unified.state = .on; try perform(unified) }
        try expect(display, "turning the screen saver sound on") { saverSound.state = .on; try perform(saverSound) }
        try expect(display, "turning the wallpaper sound on") { wallpaperSound.state = .on; try perform(wallpaperSound) }
        try require(last["sound"] as? Bool == true && last["wallpaperSound"] as? Bool == true && last["unified"] as? Bool == true
                    && volume.isEnabled, "the sound choices were sent before they were saved")
        try expect(["sound"], "moving the volume slider") { volume.doubleValue = 0.35; try perform(volume) }
        try require(abs(SnoopyPreferences.soundVolume - 0.35) < 0.001, "the volume was not saved as it moved")
        // The menu bar menu changes the sound too; an open window follows.
        SnoopyPreferences.soundEnabled = false; SnoopyPreferences.wallpaperSoundEnabled = false
        SnoopyPreferences.soundVolume = 0.8
        try expect([], "sound changed in the menu") {
            DistributedNotificationCenter.default().postNotificationName(
                SnoopyCompanionBridge.stateNotification, object: nil, userInfo: nil, deliverImmediately: true)
        }
        try require(saverSound.state == .off && wallpaperSound.state == .off && !volume.isEnabled
                    && abs(volume.doubleValue - 0.8) < 0.001, "the window kept the sound choices from before")
        SnoopyPreferences.soundEnabled = true; SnoopyPreferences.wallpaperSoundEnabled = true
        SnoopyPreferences.soundVolume = 0.35
        passed.append("display_and_sound_choices_are_saved_then_announced_once_each")

        // Weather choices.
        let changed = ["command:preferencesChanged"]
        try expect(changed, "turning weather on") { enabled.state = .on; try perform(enabled) }
        try require(last["enabled"] as? Bool == true && refresh.isEnabled && provider.isEnabled, "weather was announced before it was saved")
        try expect(changed, "choosing the update frequency") { frequency.selectItem(withTitle: "8 小时"); try perform(frequency) }
        try require(last["hours"] as? Int == 8, "the frequency was announced before it was saved")
        func select(_ value: SnoopyWeatherProvider) throws {
            provider.selectItem(at: SnoopyWeatherProvider.allCases.firstIndex(of: value)!)
            try perform(provider)
        }
        try expect(changed, "choosing a weather service") { try select(.caiyun) }
        try require(last["provider"] as? String == SnoopyWeatherProvider.caiyun.rawValue && !key.isHiddenOrHasHiddenAncestor,
                    "the weather service was announced before it was saved")
        passed.append("weather_choices_are_saved_then_announced_once_each")

        // A key belongs to the service it was typed for, and is stored before any command.
        let caiyun = SnoopyWeatherProvider.caiyun.rawValue
        let qweather = SnoopyWeatherProvider.qweather.rawValue
        key.stringValue = "dummy-A"
        try expect(["store:\(caiyun)", "command:preferencesChanged", "command:preferencesChanged"],
                   "switching service with a key typed") { try select(.qweather) }
        try require(SnoopyCompanionBridge.lastStoredKeyByProvider == [caiyun: "dummy-A"] && key.stringValue.isEmpty,
                    "the typed key was not saved for the service it was typed for")
        try require(last["provider"] as? String == qweather, "the new service was not saved")
        passed.append("typed_key_is_saved_for_its_own_service_before_the_switch_is_announced")

        func editNatively(_ field: NSTextField, text: String) throws {
            try require(field.isEnabled && window.makeFirstResponder(field), "native edit input could not receive focus")
            guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor, editor.isEditable else {
                throw failure("native editable field editor is unavailable")
            }
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
            try require(window.firstResponder === editor && editor.string == text, "native editor did not keep the new input focused")
        }
        try editNatively(key, text: "dummy-B")
        try expect(["store:\(qweather)", "command:preferencesChanged", "command:refresh"],
                   "Update Weather with a key being typed") { refresh.performClick(nil) }
        try require(SnoopyCompanionBridge.lastStoredKeyByProvider[qweather] == "dummy-B" && key.stringValue.isEmpty,
                    "Update did not save the key still being edited")
        try awaitCondition("the saved key was not confirmed readable") { key.placeholderString == "已保存" }
        passed.append("update_saves_the_key_being_edited_before_refreshing")

        try editNatively(host, text: "active-editor.qweatherapi.com")
        try expect(["command:preferencesChanged", "command:refresh"], "Update Weather with a host being typed") { refresh.performClick(nil) }
        try require(last["host"] as? String == "active-editor.qweatherapi.com", "Update refreshed with the stale host")
        passed.append("update_saves_the_host_being_edited_before_refreshing")

        // A manual location asks for its city before anything is refreshed.
        try expect([], "choosing a manual location without a city") { autoLocation.state = .off; try perform(autoLocation) }
        try require(!SnoopyPreferences.weatherAutoLocation && !city.isHiddenOrHasHiddenAncestor
                    && (window.firstResponder as? NSTextView)?.delegate === city,
                    "a manual location did not ask for its city")
        try editNatively(city, text: "编辑中的城市")
        try expect(["command:preferencesChanged", "command:refresh"], "Update Weather with a city being typed") { refresh.performClick(nil) }
        try require(last["city"] as? String == "编辑中的城市" && last["autoLocation"] as? Bool == false,
                    "Update refreshed with the stale city")
        passed.append("update_saves_the_city_being_edited_before_refreshing")

        try expect(["command:locate"], "Get Location") { try perform(locate) }
        try require(autoLocation.state == .on && last["autoLocation"] as? Bool == true && city.isHiddenOrHasHiddenAncestor,
                    "locating did not switch to the system location")
        passed.append("locate_switches_to_the_system_location_then_sends_one_command")

        // A key that cannot be saved is reported, and the rest goes on.
        SnoopyCompanionBridge.failCredentialStore = true
        let attempts = SnoopyCompanionBridge.credentialStoreAttempts
        key.stringValue = "dummy-B"
        try expect(["command:preferencesChanged"], "switching service while the key cannot be saved") { try select(.caiyun) }
        try require(SnoopyCompanionBridge.credentialStoreAttempts == attempts + 1
                    && controls.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "测试保存失败" },
                    "a failed key save did not show its error")
        try require(refresh.isEnabled && locate.isEnabled && key.isEnabled && provider.isEnabled, "a failed key save left the settings unusable")
        SnoopyCompanionBridge.failCredentialStore = false
        passed.append("failed_key_save_shows_its_error_and_keeps_settings_usable")
        try require(SnoopyCompanionBridge.receivedOnlyDummyCredentials, "credential tests received non-dummy data")

        // What the key field says about a saved key.
        SnoopyPreferences.setCredentialPresent(true, for: .caiyun)
        SnoopyCompanionBridge.credentialReadResults[caiyun] = false
        var completed = SnoopyCompanionBridge.completedCredentialReadQueries.count
        try select(.caiyun)
        try awaitCondition("unreadable credential check did not complete") {
            SnoopyCompanionBridge.completedCredentialReadQueries.count > completed
        }
        try require(key.placeholderString == "Token", "metadata alone incorrectly displays a saved credential")
        passed.append("metadata_present_but_unreadable_does_not_display_saved")

        SnoopyPreferences.setCredentialPresent(false, for: .caiyun)
        SnoopyCompanionBridge.credentialReadResults[caiyun] = true
        completed = SnoopyCompanionBridge.completedCredentialReadQueries.count
        try select(.caiyun)
        try awaitCondition("readable credential did not update the placeholder") { key.placeholderString == "已保存" }
        try require(SnoopyCompanionBridge.completedCredentialReadQueries.count > completed,
                    "saved placeholder did not wait for the credential read")
        passed.append("readable_credential_displays_saved_even_without_metadata")

        SnoopyCompanionBridge.credentialReadDelays[caiyun] = 0.35
        SnoopyCompanionBridge.credentialReadResults[qweather] = false
        let queries = SnoopyCompanionBridge.credentialReadQueries.count
        try select(.caiyun)
        try awaitCondition("slow provider check did not start") { SnoopyCompanionBridge.credentialReadQueries.count > queries }
        completed = SnoopyCompanionBridge.completedCredentialReadQueries.count
        try select(.qweather)
        try awaitCondition("both provider checks did not complete") {
            SnoopyCompanionBridge.completedCredentialReadQueries.count >= completed + 2
        }
        try require(key.placeholderString == "API Key", "a stale Caiyun result changed the current QWeather placeholder")
        passed.append("late_provider_query_does_not_replace_current_placeholder")
        SnoopyCompanionBridge.credentialReadDelays.removeAll()
        run(0.3)

        // Done only closes: what is being typed is saved first.
        try editNatively(host, text: "closing.qweatherapi.com")
        try expect(["command:preferencesChanged", "command:usageChanged"], inAnyOrder: true, "Done with a host being typed") { try perform(done) }
        try require(!window.isVisible && SnoopyPreferences.qweatherHost == "closing.qweatherapi.com",
                    "Done did not save the field being edited and close")
        passed.append("done_saves_the_field_being_edited_then_closes")

        SnoopyPreferences.soundEnabled = false; SnoopyPreferences.wallpaperSoundEnabled = false
        SnoopyPreferences.soundVolume = 0.6
        try require(controller.window === window && saverSound.state == .off && wallpaperSound.state == .off
                    && abs(volume.doubleValue - 0.6) < 0.001 && host.stringValue == "closing.qweatherapi.com",
                    "reopening did not load the stored settings")
        passed.append("reopening_loads_stored_settings")
        try perform(done)
        let output: [String: Any] = ["passed": passed, "count": passed.count,
                                    "commands": SnoopyCompanionBridge.commands,
                                    "credentialStoreIsInMemoryStub": true,
                                    "credentialValuesPrinted": false]
        let data = try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
        withExtendedLifetime(controller) {}
    }

    static func awaitCondition(_ message: String, _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(3)
        while !condition() && Date() < deadline { run(0.01) }
        run(0.03)
        try require(condition(), message)
    }
    static func awaitReady(_ content: NSView) throws {
        let deadline = Date().addingTimeInterval(6)
        repeat {
            let views = descendants(of: content)
            let weather = views.first { $0.identifier?.rawValue == "settings.weather" }
            let loading = views.first { $0.identifier?.rawValue == "settings.loading" }
            if weather?.isHiddenOrHasHiddenAncestor == false, loading?.isHiddenOrHasHiddenAncestor == true { return }
            run(0.05)
        } while Date() < deadline
        throw failure("valid asset pack did not make settings available")
    }
    static func descendants(of view: NSView) -> [NSView] {
        var seen = Set<ObjectIdentifier>()
        func visit(_ node: NSView) -> [NSView] {
            guard seen.insert(ObjectIdentifier(node)).inserted else { return [] }
            return [node] + (node.subviews + ((node as? NSStackView)?.arrangedSubviews ?? [])).flatMap(visit)
        }
        return visit(view)
    }
    static func perform(_ control: NSControl) throws {
        guard let action = control.action, NSApp.sendAction(action, to: control.target, from: control) else {
            throw failure("control action could not be dispatched")
        }
    }
    static func run(_ duration: TimeInterval) { autoreleasepool { RunLoop.main.run(until: Date().addingTimeInterval(duration)) } }
    static func require(_ condition: Bool, _ message: String) throws { if !condition { throw failure(message) } }
    static func failure(_ message: String) -> NSError {
        NSError(domain: "ConfigurationCommandSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
