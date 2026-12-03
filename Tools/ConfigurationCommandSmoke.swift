import AppKit
import Foundation

/// Compile with core sources and SnoopyConfigurationController only.
/// Do not compile CompanionBridge: this in-memory substitute prevents all
/// runtime commands, credential persistence, network and companion launches.
@MainActor
enum SnoopyCompanionBridge {
    static var applicationURL: URL? { nil }
    static let stateNotification = Notification.Name("com.dingdangnao.snoopy.test.command-smoke")
    static var commands: [String] = []
    static var credentialProviders: [String] = []
    static var receivedOnlyDummyCredentials = true
    static var preferenceSnapshots: [[String: Any]] = []
    static var credentialReadResults: [String: Bool] = [:]
    static var credentialReadDelays: [String: TimeInterval] = [:]
    static var credentialReadQueries: [String] = []
    static var completedCredentialReadQueries: [String] = []
    static var failCredentialStore = false
    static var credentialStoreAttempts = 0
    static var lastStoredKeyByProvider: [String: String] = [:]

    static func setUsage(id: String, active: Bool, kind: String) {}
    static func openAssetDirectory() {}
    static func openSettings(completion: @escaping (Bool) -> Void) { completion(false) }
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
        if failCredentialStore {
            throw NSError(domain: "ConfigurationCommandSmoke", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "测试保存失败"])
        }
        credentialProviders.append(provider)
        lastStoredKeyByProvider[provider] = key
        credentialReadResults[provider] = true
    }
    static func send(command: String) {
        commands.append(command)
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
        let controller = SnoopyConfigurationController()
        let window = controller.window
        guard let content = window.contentView else { throw failure("missing settings content") }
        let controls = descendants(of: content).compactMap { $0 as? NSControl }
        func button(_ title: String) throws -> NSButton {
            guard let value = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else {
                throw failure("missing expected button")
            }
            return value
        }
        let enabled = try button("天气联动"), autoLocation = try button("跟随系统位置")
        let menu = try button("显示菜单栏图标"), wallpaper = try button("动态桌面")
        let unified = try button("统一显示器"), refresh = try button("更新天气"), locate = try button("获取位置")
        guard let provider = controls.compactMap({ $0 as? NSPopUpButton }).first(where: {
            $0.itemTitles == SnoopyWeatherProvider.allCases.map(\.title)
        }), let frequency = controls.compactMap({ $0 as? NSPopUpButton }).first(where: {
            $0.itemTitles == SnoopyPreferences.refreshHourChoices.map { "\($0) 小时" }
        }), let key = controls.compactMap({ $0 as? NSSecureTextField }).first,
        let host = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.placeholderString == "xxxxxxxx.qweatherapi.com" }),
        let city = controls.compactMap({ $0 as? NSTextField }).first(where: { $0.placeholderString == "城市" }),
        let saverSound = controls.first(where: { $0.identifier?.rawValue == "settings.sound.screenSaver" }) as? NSButton,
        let wallpaperSound = controls.first(where: { $0.identifier?.rawValue == "settings.sound.wallpaper" }) as? NSButton,
        let volume = controls.first(where: { $0.identifier?.rawValue == "settings.sound.volume" }) as? NSSlider else {
            throw failure("missing expected input controls")
        }
        window.makeKeyAndOrderFront(nil)
        run(0.2)
        try awaitReady(content)
        try require(saverSound.state == .on && wallpaperSound.state == .off && volume.doubleValue == 1
                    && saverSound.isEnabled && !wallpaperSound.isEnabled && volume.isEnabled,
                    "untouched sound settings did not load their defaults")
        enabled.state = .on
        try perform(enabled)
        autoLocation.state = .off
        try perform(autoLocation)
        func select(_ value: SnoopyWeatherProvider) throws {
            provider.selectItem(at: SnoopyWeatherProvider.allCases.firstIndex(of: value)!)
            try perform(provider)
        }
        try select(.caiyun)
        key.stringValue = "dummy-A"
        try select(.qweather)
        key.stringValue = "dummy-B"
        host.stringValue = "test-one.qweatherapi.com"
        city.stringValue = "测试城市一"
        frequency.selectItem(withTitle: "5 小时")
        menu.state = .off; wallpaper.state = .on; unified.state = .on
        try perform(wallpaper)
        try require(wallpaperSound.isEnabled, "wallpaper sound stays disabled with the wallpaper on")
        saverSound.state = .off; try perform(saverSound)
        try require(!volume.isEnabled, "volume remains active with both sounds off")
        wallpaperSound.state = .on; try perform(wallpaperSound)
        try require(volume.isEnabled, "volume stays disabled with wallpaper sound on")
        volume.doubleValue = 0.35
        try require(SnoopyPreferences.soundEnabled && !SnoopyPreferences.wallpaperSoundEnabled && SnoopyPreferences.soundVolume == 1,
                    "sound drafts were persisted before a save action")

        try perform(refresh)
        try awaitDispatch(expectedCount: 1)
        try require(SnoopyCompanionBridge.commands == ["refresh"], "update must dispatch exactly one refresh")
        let first = SnoopyCompanionBridge.preferenceSnapshots[0]
        try require(matches(first, hours: 5, autoLocation: false, host: "test-one.qweatherapi.com", city: "测试城市一", menu: false, wallpaper: true, unified: true,
                            sound: false, wallpaperSound: true, volume: 0.35),
                    "update dispatched before every control value was persisted")
        try require(Set(SnoopyCompanionBridge.credentialProviders) == Set([SnoopyWeatherProvider.caiyun.rawValue, SnoopyWeatherProvider.qweather.rawValue]) && SnoopyCompanionBridge.credentialProviders.count == 2,
                    "update did not persist both provider drafts once")
        try require(SnoopyCompanionBridge.receivedOnlyDummyCredentials, "unexpected credential input")
        try require(key.stringValue.isEmpty, "successful update did not clear the key field")

        host.stringValue = "test-two.qweatherapi.com"
        city.stringValue = "测试城市二"
        frequency.selectItem(withTitle: "8 小时")
        menu.state = .on; wallpaper.state = .off; unified.state = .off
        try perform(wallpaper)
        try require(!wallpaperSound.isEnabled && wallpaperSound.state == .on && !volume.isEnabled,
                    "wallpaper sound does not follow the wallpaper draft")
        saverSound.state = .on; try perform(saverSound)
        try require(volume.isEnabled, "volume stays disabled with screen saver sound on")
        volume.doubleValue = 0.8
        try perform(locate)
        try awaitDispatch(expectedCount: 2)
        try require(SnoopyCompanionBridge.commands == ["refresh", "locate"], "locate must dispatch exactly one locate")
        let second = SnoopyCompanionBridge.preferenceSnapshots[1]
        try require(matches(second, hours: 8, autoLocation: true, host: "test-two.qweatherapi.com", city: "测试城市二", menu: true, wallpaper: false, unified: false,
                            sound: true, wallpaperSound: true, volume: 0.8),
                    "locate dispatched before every control value was persisted")
        try require(autoLocation.state == .on, "locate did not enable system location")
        try require(SnoopyCompanionBridge.credentialProviders.count == 2, "locate unexpectedly resaved cleared drafts")
        try require(refresh.isEnabled && locate.isEnabled && saverSound.isEnabled && volume.isEnabled,
                    "settings remained busy after command completion")

        var passed = ["update_dispatches_one_command_after_saving_all_controls",
                      "update_saves_both_fake_provider_drafts_once",
                      "locate_dispatches_one_command_after_saving_all_controls",
                      "successful_commands_clear_drafts_and_restore_controls",
                      "sound_controls_load_defaults_follow_drafts_and_persist_with_each_command"]

        let caiyun = SnoopyWeatherProvider.caiyun.rawValue
        let qweather = SnoopyWeatherProvider.qweather.rawValue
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

        try select(.caiyun); key.stringValue = "dummy-A"
        try select(.qweather); key.stringValue = "dummy-B"
        host.stringValue = "failed-save.qweatherapi.com"
        city.stringValue = "失败后的草稿"
        frequency.selectItem(withTitle: "5 小时")
        menu.state = .off; wallpaper.state = .on; unified.state = .on
        saverSound.state = .off; volume.doubleValue = 0.1
        SnoopyCompanionBridge.failCredentialStore = true
        let attempts = SnoopyCompanionBridge.credentialStoreAttempts
        try perform(refresh)
        try awaitCondition("failed credential save did not restore controls") {
            SnoopyCompanionBridge.credentialStoreAttempts > attempts && refresh.isEnabled
        }
        try require(key.stringValue == "dummy-B" && host.stringValue == "failed-save.qweatherapi.com"
                    && city.stringValue == "失败后的草稿" && saverSound.state == .off && abs(volume.doubleValue - 0.1) < 0.001,
                    "failed save discarded the active input draft")
        try select(.caiyun)
        try require(key.stringValue == "dummy-A", "failed save discarded another provider draft")
        try select(.qweather)
        try require(key.stringValue == "dummy-B" && key.isEnabled && host.isEnabled && locate.isEnabled,
                    "failed save left inputs unusable")
        try require(SnoopyCompanionBridge.commands == ["refresh", "locate"], "failed save dispatched a runtime command")
        try require(SnoopyPreferences.qweatherHost == "test-two.qweatherapi.com"
                    && SnoopyPreferences.weatherRefreshHours == 8 && SnoopyPreferences.menuBarIconVisible
                    && SnoopyPreferences.soundEnabled && abs(SnoopyPreferences.soundVolume - 0.8) < 0.001,
                    "failed save persisted incomplete control changes")
        try require(controls.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "测试保存失败" },
                    "failed save did not show its error")
        passed.append("failed_credential_save_preserves_all_drafts_and_restores_controls")
        passed.append("failed_credential_save_does_not_persist_or_dispatch")

        SnoopyCompanionBridge.failCredentialStore = false
        try perform(refresh)
        try awaitDispatch(expectedCount: 3)
        try require(key.stringValue.isEmpty && SnoopyCompanionBridge.credentialProviders.count == 4,
                    "retry did not save both preserved drafts and then clear the field")
        try awaitCondition("retry did not confirm credential readability") { key.placeholderString == "已保存" }
        try require(!SnoopyPreferences.soundEnabled && abs(SnoopyPreferences.soundVolume - 0.1) < 0.001,
                    "retry did not save the preserved sound drafts")
        try require(SnoopyCompanionBridge.receivedOnlyDummyCredentials, "credential tests received non-dummy data")
        passed.append("successful_retry_saves_preserved_drafts_and_confirms_readability")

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
        let storedBeforeNativeEdit = SnoopyCompanionBridge.credentialProviders.count
        refresh.performClick(nil)
        try awaitDispatch(expectedCount: 4)
        try require(SnoopyCompanionBridge.credentialProviders.count == storedBeforeNativeEdit + 1
                    && SnoopyCompanionBridge.lastStoredKeyByProvider[qweather] == "dummy-B",
                    "Update did not save the value still being edited in the secure field editor")
        passed.append("update_commits_active_secure_field_editor_value")

        host.stringValue = ""
        try editNatively(host, text: "active-editor.qweatherapi.com")
        refresh.performClick(nil)
        try awaitDispatch(expectedCount: 5)
        try require(SnoopyCompanionBridge.preferenceSnapshots.last?["host"] as? String == "active-editor.qweatherapi.com",
                    "Update validated or saved the stale host instead of the active field editor value")
        passed.append("update_validates_and_saves_active_host_editor_value")

        autoLocation.state = .off; try perform(autoLocation)
        city.stringValue = ""
        try editNatively(city, text: "编辑中的城市")
        refresh.performClick(nil)
        try awaitDispatch(expectedCount: 6)
        try require(SnoopyCompanionBridge.preferenceSnapshots.last?["city"] as? String == "编辑中的城市",
                    "Update validated or saved the stale city instead of the active field editor value")
        passed.append("update_validates_and_saves_active_city_editor_value")
        window.orderOut(nil)
        SnoopyPreferences.soundEnabled = true; SnoopyPreferences.wallpaperSoundEnabled = false
        SnoopyPreferences.soundVolume = 0.6
        try require(controller.window === window && saverSound.state == .on && wallpaperSound.state == .off
                    && abs(volume.doubleValue - 0.6) < 0.001, "reopening did not load the stored sound settings")
        passed.append("reopening_loads_stored_sound_settings")
        let output: [String: Any] = ["passed": passed, "count": passed.count,
                                    "commands": SnoopyCompanionBridge.commands,
                                    "credentialStoreIsInMemoryStub": true,
                                    "credentialValuesPrinted": false]
        let data = try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
        withExtendedLifetime(controller) {}
    }

    static func matches(_ snapshot: [String: Any], hours: Int, autoLocation: Bool, host: String, city: String, menu: Bool, wallpaper: Bool, unified: Bool,
                        sound: Bool, wallpaperSound: Bool, volume: Double) -> Bool {
        snapshot["sound"] as? Bool == sound && snapshot["wallpaperSound"] as? Bool == wallpaperSound &&
        (snapshot["volume"] as? Double).map { abs($0 - volume) < 0.001 } == true &&
        snapshot["enabled"] as? Bool == true && snapshot["provider"] as? String == SnoopyWeatherProvider.qweather.rawValue &&
        snapshot["hours"] as? Int == hours && snapshot["autoLocation"] as? Bool == autoLocation &&
        snapshot["host"] as? String == host && snapshot["city"] as? String == city &&
        snapshot["menu"] as? Bool == menu && snapshot["wallpaper"] as? Bool == wallpaper && snapshot["unified"] as? Bool == unified
    }
    static func awaitDispatch(expectedCount: Int) throws {
        let deadline = Date().addingTimeInterval(3)
        while SnoopyCompanionBridge.commands.count < expectedCount && Date() < deadline { run(0.02) }
        run(0.1)
        try require(SnoopyCompanionBridge.commands.count == expectedCount, "command completion timed out or duplicated")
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
            let save = views.compactMap { $0 as? NSButton }.first { $0.title == "保存" }
            if weather?.isHiddenOrHasHiddenAncestor == false, save?.isEnabled == true { return }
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
