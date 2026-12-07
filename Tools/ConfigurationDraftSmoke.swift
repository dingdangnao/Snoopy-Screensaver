import AppKit
import Foundation

/// Compile with the core sources, CompanionBridge and configuration controller.
/// Settings apply as they change; what is left to keep is the text being
/// typed and the window itself. Dummy input only, in an isolated preferences
/// suite; with the companion disabled no command or credential leaves this
/// process.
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
        SnoopyPreferences.defaults.removePersistentDomain(forName: suite)
        defer { SnoopyPreferences.defaults.removePersistentDomain(forName: suite) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if let appearance = environment["SNOOPY_SMOKE_APPEARANCE"] {
            app.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        }
        let controller = SnoopyConfigurationController()
        let window = controller.window
        guard let content = window.contentView else { throw failure("missing settings content") }
        let views = descendants(of: content)
        func toggle(_ title: String) -> NSSwitch? {
            views.compactMap { $0 as? NSSwitch }.first { $0.accessibilityLabel() == title }
        }
        guard let provider = views.compactMap({ $0 as? NSPopUpButton }).first(where: {
            $0.itemTitles == SnoopyWeatherProvider.allCases.map(\.title)
        }), let key = views.compactMap({ $0 as? NSSecureTextField }).first,
        let host = views.compactMap({ $0 as? NSTextField }).first(where: { $0.placeholderString == "xxxxxxxx.qweatherapi.com" }),
        let enabled = toggle("天气联动"), let menu = toggle("显示菜单栏图标"),
        let done = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == "完成" }),
        let saverSound = views.first(where: { $0.identifier?.rawValue == "settings.sound.screenSaver" }) as? NSSwitch,
        let volume = views.first(where: { $0.identifier?.rawValue == "settings.sound.volume" }) as? NSSlider else {
            throw failure("expected settings controls not found")
        }
        var passed: [String] = []
        var layouts: [[String: Any]] = []
        try require(key.stringValue.isEmpty, "initial credential field must be empty")
        window.center()
        // Shown without activating: typing in another app stays there.
        window.makeKeyAndOrderFront(nil)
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
        func editNatively(_ field: NSTextField, text: String) throws {
            try require(field.isEnabled && window.makeFirstResponder(field), "native edit input could not receive focus")
            guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor, editor.isEditable else {
                throw failure("native editable field editor is unavailable")
            }
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
            try require(editor.string == text, "native editor did not take the input")
        }
        try select(.openMeteo)
        layouts.append(try validateLayout(content, name: "open-meteo", environment: environment))
        try select(.qweather)
        layouts.append(try validateLayout(content, name: "qweather", environment: environment))
        passed.append("titles_are_left_aligned_switches_right_aligned_and_controls_fit")

        saverSound.state = .on; try perform(saverSound)
        volume.doubleValue = 0.3; try perform(volume)
        menu.state = .off; try perform(menu)
        try require(SnoopyPreferences.soundEnabled && abs(SnoopyPreferences.soundVolume - 0.3) < 0.001
                    && !SnoopyPreferences.menuBarIconVisible && SnoopyPreferences.weatherProvider == .qweather,
                    "choices were not saved as they were made")
        passed.append("choices_are_saved_as_they_are_made")

        try require(!(window is NSPanel) && window.canBecomeMain,
                    "settings must be a standard main-capable window")
        try require(window.styleMask.contains(.miniaturizable), "settings cannot minimize")
        try editNatively(host, text: "typing.qweatherapi.com")
        let identity = window.windowNumber
        window.miniaturize(nil)
        run(0.6)
        try require(window.isMiniaturized, "window did not minimize")
        // The companion's showSettings branch reuses this existing window;
        // it must not request controller.window and reload over the input.
        if window.isVisible || window.isMiniaturized {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
        run(0.6)
        try require(window.isVisible && !window.isMiniaturized, "window did not restore")
        try require(window.windowNumber == identity, "restoring replaced the settings window")
        try require(host.stringValue == "typing.qweatherapi.com" && saverSound.state == .on
                    && abs(volume.doubleValue - 0.3) < 0.001 && provider.indexOfSelectedItem == SnoopyWeatherProvider.allCases.firstIndex(of: .qweather),
                    "restoring changed what the settings showed")
        layouts.append(try validateLayout(content, name: "restored-qweather", environment: environment))
        passed.append("same_window_minimize_restore_keeps_input_and_choices")

        // Esc closes like Done and the close button: what was typed is saved,
        // and a key never stays in its field.
        key.stringValue = "dummy-A"
        try editNatively(host, text: "escape.qweatherapi.com")
        window.cancelOperation(nil)
        try require(!window.isVisible, "Esc did not close settings")
        try require(SnoopyPreferences.qweatherHost == "escape.qweatherapi.com", "closing discarded the host being typed")
        try require(key.stringValue.isEmpty, "closing left a key in its field")
        passed.append("escape_closes_saving_the_typed_host_and_clearing_the_key_field")

        SnoopyPreferences.menuBarIconVisible = true
        let reopened = controller.window
        try require(reopened === window, "reopening replaced the settings window")
        reopened.makeKeyAndOrderFront(nil)
        run(0.2)
        try awaitReady(content)
        try require(key.stringValue.isEmpty && host.stringValue == "escape.qweatherapi.com"
                    && menu.state == .on && saverSound.state == .on && abs(volume.doubleValue - 0.3) < 0.001,
                    "reopening did not show the stored settings")
        passed.append("reopening_shows_the_stored_settings_in_the_same_window")
        try perform(done)
        try require(!window.isVisible, "Done did not close settings")

        let output: [String: Any] = [
            "passed": passed,
            "count": passed.count,
            "windowType": String(describing: type(of: window)),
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
        let all = descendants(of: content)
        guard let document = (all.first { $0.identifier?.rawValue == "settings.scroll" } as? NSScrollView)?.documentView else {
            throw failure("the scrolling settings are missing")
        }
        let controls = all.compactMap { $0 as? NSControl }
        let visible = controls.filter { !$0.isHiddenOrHasHiddenAncestor }
        // The settings scroll above a fixed footer: controls are placed in the
        // document, which may be taller than the window, or in the footer.
        for control in visible {
            let container = ancestors(of: control).contains { $0 === document } ? document : content
            try require(container.bounds.insetBy(dx: -0.5, dy: -0.5).contains(control.convert(control.bounds, to: container)),
                        "visible control is clipped by the settings")
        }
        let switches = visible.compactMap { $0 as? NSSwitch }
        guard let menu = switches.first(where: { $0.accessibilityLabel() == "显示菜单栏图标" }),
              let wallpaper = switches.first(where: { $0.accessibilityLabel() == "动态桌面" }),
              let sound = switches.first(where: { $0.identifier?.rawValue == "settings.sound.screenSaver" }) else {
            throw failure("display switches are missing")
        }
        func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: document) }
        func title(of control: NSSwitch) throws -> NSRect {
            guard let label = visible.compactMap({ $0 as? NSTextField }).first(where: {
                $0.stringValue == control.accessibilityLabel() && abs(frame($0).midY - frame(control).midY) < 2
            }) else { throw failure("a switch has no title on its row") }
            return frame(label)
        }
        let trailing = Set(switches.map { (frame($0).maxX * 2).rounded() / 2 })
        try require(trailing.count == 1, "switches are not right aligned")
        let leading = Set(try switches.map { (try title(of: $0).minX * 2).rounded() / 2 })
        try require(leading.count == 1, "row titles are not left aligned")
        // The document is flipped: a larger y is further down.
        try require(frame(menu).maxY < frame(wallpaper).minY && frame(wallpaper).maxY < frame(sound).minY,
                    "general, wallpaper and sound rows are out of order")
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
        return ["provider": name, "contentHeight": content.bounds.height, "documentHeight": document.bounds.height,
                "switchCount": switches.count, "visibleControlCount": visible.count]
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
    static func ancestors(of view: NSView) -> [NSView] {
        var result: [NSView] = [], current = view.superview
        while let node = current { result.append(node); current = node.superview }
        return result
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
