import AppKit
import Foundation

/// Compile with the core sources, CompanionBridge and configuration controller.
/// This exercise uses dummy input only and never invokes a persistence action.
@main
@MainActor
enum ConfigurationDraftSmoke {
    static func main() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["SNOOPY_DISABLE_COMPANION"] == "1",
              let suite = environment["SNOOPY_PREFERENCES_SUITE"],
              suite.hasPrefix("com.dingdangnao.snoopy.test."),
              environment["SNOOPY_WEATHER_CACHE_ROOT"]?.hasPrefix("/private/tmp/") == true else {
            throw failure("isolated preferences, weather cache and disabled companion are required")
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if let appearance = environment["SNOOPY_SMOKE_APPEARANCE"] {
            app.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        }
        let controller = SnoopyConfigurationController()
        let window = controller.window
        guard let content = window.contentView else { throw failure("missing settings content") }
        let views = descendants(of: content)
        guard let provider = views.compactMap({ $0 as? NSPopUpButton }).first(where: {
            $0.itemTitles == SnoopyWeatherProvider.allCases.map(\.title)
        }), let key = views.compactMap({ $0 as? NSSecureTextField }).first,
        let enabled = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == "天气联动" }),
        let cancel = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == "取消" }),
        let saverSound = views.first(where: { $0.identifier?.rawValue == "settings.sound.screenSaver" }) as? NSButton,
        let volume = views.first(where: { $0.identifier?.rawValue == "settings.sound.volume" }) as? NSSlider else {
            throw failure("expected settings controls not found")
        }
        var passed: [String] = []
        var layouts: [[String: Any]] = []
        try require(key.stringValue.isEmpty, "initial credential field must be empty")
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        run(0.2)
        try awaitReady(content)
        enabled.state = .on
        try perform(enabled)

        func select(_ value: SnoopyWeatherProvider) throws {
            guard let index = SnoopyWeatherProvider.allCases.firstIndex(of: value) else {
                throw failure("provider unavailable")
            }
            provider.selectItem(at: index)
            try perform(provider)
        }
        try select(.openMeteo)
        layouts.append(try validateLayout(content, name: "open-meteo", environment: environment))
        try select(.caiyun)
        try require(key.stringValue.isEmpty, "new Caiyun draft must be empty")
        key.stringValue = "dummy-A"
        try select(.qweather)
        try require(key.stringValue.isEmpty, "new QWeather draft must be empty")
        key.stringValue = "dummy-B"
        let storedSound = SnoopyPreferences.soundEnabled, storedVolume = SnoopyPreferences.soundVolume
        try require((saverSound.state == .on) == storedSound && abs(volume.doubleValue - storedVolume) < 0.001,
                    "sound controls did not load the stored settings")
        saverSound.state = storedSound ? .off : .on; try perform(saverSound)
        let draftVolume = storedVolume > 0.5 ? 0.3 : 0.7
        volume.doubleValue = draftVolume
        layouts.append(try validateLayout(content, name: "qweather", environment: environment))
        passed.append("display_checkboxes_are_vertical_left_aligned_and_controls_fit")
        for _ in 0..<3 {
            try select(.caiyun)
            try require(key.stringValue == "dummy-A", "Caiyun draft was lost or replaced")
            try select(.qweather)
            try require(key.stringValue == "dummy-B", "QWeather draft was lost or replaced")
        }
        passed.append("two_provider_drafts_survive_repeated_switches")

        try select(.openMeteo)
        try select(.caiyun)
        try require(key.stringValue == "dummy-A", "keyless provider switch lost Caiyun draft")
        try select(.qweather)
        try require(key.stringValue == "dummy-B", "keyless provider switch lost QWeather draft")
        passed.append("keyless_provider_does_not_discard_other_drafts")

        try require(!(window is NSPanel) && window.canBecomeMain,
                    "settings must be a standard main-capable window")
        try require(window.styleMask.contains(.miniaturizable), "settings cannot minimize")
        let identity = window.windowNumber
        window.miniaturize(nil)
        run(0.4)
        try require(window.isMiniaturized, "window did not minimize")
        // The companion's showSettings branch reuses this existing window;
        // it must not request controller.window and reload the draft here.
        if window.isVisible || window.isMiniaturized {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
        run(0.4)
        try require(window.isVisible && !window.isMiniaturized, "window did not restore")
        try require(window.windowNumber == identity, "restoring replaced the settings window")
        try require(key.stringValue == "dummy-B", "restoring cleared the active draft")
        try require((saverSound.state == .on) != storedSound && abs(volume.doubleValue - draftVolume) < 0.001,
                    "restoring cleared the sound drafts")
        layouts.append(try validateLayout(content, name: "restored-qweather", environment: environment))
        try select(.caiyun)
        try require(key.stringValue == "dummy-A", "restoring cleared the inactive draft")
        passed.append("same_window_minimize_restore_preserves_both_drafts")

        try perform(cancel)
        try require(!window.isVisible && key.stringValue.isEmpty, "cancel did not clear or close settings")
        let reopened = controller.window
        try require(reopened === window, "reopening replaced the settings window")
        reopened.makeKeyAndOrderFront(nil)
        run(0.2)
        try awaitReady(content)
        try select(.caiyun)
        try require(key.stringValue.isEmpty, "cancel left a Caiyun draft")
        try select(.qweather)
        try require(key.stringValue.isEmpty, "cancel left a QWeather draft")
        passed.append("cancel_and_reopen_clears_both_drafts")
        try require((saverSound.state == .on) == storedSound && abs(volume.doubleValue - storedVolume) < 0.001
                    && SnoopyPreferences.soundEnabled == storedSound && SnoopyPreferences.soundVolume == storedVolume,
                    "cancel kept or persisted the sound drafts")
        passed.append("cancel_and_reopen_discards_sound_drafts_without_persisting")
        try perform(cancel)

        let output: [String: Any] = [
            "passed": passed,
            "count": passed.count,
            "windowType": String(describing: type(of: window)),
            "persistenceActionsInvoked": 0,
            "credentialValuesPrinted": false,
            "layouts": layouts,
        ]
        let data = try JSONSerialization.data(withJSONObject: output, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
        withExtendedLifetime(controller) {}
    }

    static func validateLayout(_ content: NSView, name: String, environment: [String: String]) throws -> [String: Any] {
        content.layoutSubtreeIfNeeded()
        run(0.15)
        content.displayIfNeeded()
        let controls = descendants(of: content).compactMap { $0 as? NSControl }
        guard let menu = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == "显示菜单栏图标" }),
              let wallpaper = controls.compactMap({ $0 as? NSButton }).first(where: { $0.title == "动态桌面" }) else {
            throw failure("display controls are missing")
        }
        let menuFrame = menu.convert(menu.bounds, to: content)
        let wallpaperFrame = wallpaper.convert(wallpaper.bounds, to: content)
        try require(abs(menuFrame.minX - wallpaperFrame.minX) < 0.5, "display checkboxes are not left aligned")
        try require(wallpaperFrame.maxY < menuFrame.minY, "wallpaper checkbox is not on the following row")
        guard let sound = controls.first(where: { $0.identifier?.rawValue == "settings.sound.screenSaver" }),
              let wallpaperSound = controls.first(where: { $0.identifier?.rawValue == "settings.sound.wallpaper" }),
              let volume = controls.first(where: { $0.identifier?.rawValue == "settings.sound.volume" }) else {
            throw failure("sound controls are missing")
        }
        let soundFrame = sound.convert(sound.bounds, to: content)
        let wallpaperSoundFrame = wallpaperSound.convert(wallpaperSound.bounds, to: content)
        let volumeFrame = volume.convert(volume.bounds, to: content)
        try require(abs(soundFrame.minX - menuFrame.minX) < 0.5 && soundFrame.maxY < wallpaperFrame.minY
                    && soundFrame.maxX < wallpaperSoundFrame.minX && wallpaperSoundFrame.maxX < volumeFrame.minX
                    && abs(soundFrame.midY - wallpaperSoundFrame.midY) < 1 && abs(soundFrame.midY - volumeFrame.midY) < 3
                    && volumeFrame.width >= 200, "sound row is misaligned")
        let visible = controls.filter { !$0.isHiddenOrHasHiddenAncestor }
        for control in visible {
            try require(content.bounds.insetBy(dx: -0.5, dy: -0.5).contains(control.convert(control.bounds, to: content)),
                        "visible control is clipped by settings content")
        }
        if let directory = environment["SNOOPY_SMOKE_SCREENSHOT_DIR"] {
            let root = URL(fileURLWithPath: directory, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else {
                throw failure("settings bitmap allocation failed")
            }
            content.cacheDisplay(in: content.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else {
                throw failure("settings screenshot encoding failed")
            }
            try png.write(to: root.appendingPathComponent(name + ".png"), options: .atomic)
        }
        return ["provider": name, "contentHeight": content.bounds.height,
                "menuX": menuFrame.minX, "wallpaperX": wallpaperFrame.minX,
                "rowGap": menuFrame.minY - wallpaperFrame.maxY, "visibleControlCount": visible.count]
    }

    static func descendants(of view: NSView) -> [NSView] {
        var seen = Set<ObjectIdentifier>()
        func visit(_ node: NSView) -> [NSView] {
            guard seen.insert(ObjectIdentifier(node)).inserted else { return [] }
            let children = node.subviews + ((node as? NSStackView)?.arrangedSubviews ?? [])
            return [node] + children.flatMap(visit)
        }
        return visit(view)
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
    static func perform(_ control: NSControl) throws {
        guard let action = control.action,
              NSApp.sendAction(action, to: control.target, from: control) else {
            throw failure("control action could not be dispatched")
        }
    }
    static func run(_ duration: TimeInterval) {
        autoreleasepool { RunLoop.main.run(until: Date().addingTimeInterval(duration)) }
    }
    static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw failure(message) }
    }
    static func failure(_ message: String) -> NSError {
        NSError(domain: "ConfigurationDraftSmoke", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
}
