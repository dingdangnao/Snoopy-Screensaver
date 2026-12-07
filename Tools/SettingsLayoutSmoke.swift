import AppKit
import Foundation
import ObjectiveC

/// Compiles with the core sources, CompanionBridge and the configuration controller.
/// Settings apply as they change, so what this changes lands in the isolated
/// preferences suite. With the companion disabled no command, credential,
/// weather, login-item or directory-opening action leaves this process.
/// SNOOPY_SMOKE_VISIBLE_HEIGHT audits the layout for a shorter display.
private var simulatedVisibleHeight: CGFloat?
extension NSScreen {
    /// Exchanged with `visibleFrame` in this process only.
    @objc dynamic var settingsSmokeVisibleFrame: NSRect {
        var frame = settingsSmokeVisibleFrame
        if let limit = simulatedVisibleHeight, frame.height > limit { frame.size.height = limit }
        return frame
    }
}

@main
@MainActor
enum SettingsLayoutSmoke {
    static let projectURL = "https://github.com/dingdangnao/Snoopy-Screensaver"

    static func main() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["SNOOPY_DISABLE_COMPANION"] == "1",
              environment["SNOOPY_DISABLE_SOURCE_ASSETS"] == "1",
              let suite = environment["SNOOPY_PREFERENCES_SUITE"],
              suite.hasPrefix("com.dingdangnao.snoopy.test."),
              environment["SNOOPY_WEATHER_CACHE_ROOT"]?.hasPrefix("/private/tmp/") == true,
              let pack = environment["SNOOPY_ASSET_PACK_ROOT"], !pack.isEmpty,
              let expected = environment["SNOOPY_SMOKE_ASSET_STATE"], ["ready", "missing"].contains(expected),
              let outputDirectory = environment["SNOOPY_SMOKE_SCREENSHOT_DIR"] else {
            throw failure("explicit pack state, output directory and isolated preferences/cache/companion are required")
        }
        SnoopyPreferences.defaults.removePersistentDomain(forName: suite)
        defer { SnoopyPreferences.defaults.removePersistentDomain(forName: suite) }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if let limit = environment["SNOOPY_SMOKE_VISIBLE_HEIGHT"].flatMap(Double.init) {
            guard let original = class_getInstanceMethod(NSScreen.self, #selector(getter: NSScreen.visibleFrame)),
                  let replacement = class_getInstanceMethod(NSScreen.self, #selector(getter: NSScreen.settingsSmokeVisibleFrame)),
                  NSScreen.screens.allSatisfy({ $0.visibleFrame.height >= limit }) else {
                throw failure("the requested visible screen height cannot be simulated on this display")
            }
            simulatedVisibleHeight = limit
            method_exchangeImplementations(original, replacement)
        }
        let appearance = environment["SNOOPY_SMOKE_APPEARANCE"] == "dark" ? "dark" : "light"
        app.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        let controller = SnoopyConfigurationController()
        let window = controller.window
        guard let content = window.contentView else { throw failure("missing settings content") }
        window.center()
        // Shown without activating: typing in another app stays there.
        window.makeKeyAndOrderFront(nil)

        let views = descendants(of: content)
        func view(_ identifier: String) throws -> NSView {
            guard let value = views.first(where: { $0.identifier?.rawValue == identifier }) else {
                throw failure("missing view: \(identifier)")
            }
            return value
        }
        func button(_ title: String) throws -> NSButton {
            guard let value = views.compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else {
                throw failure("missing control: \(title)")
            }
            return value
        }
        func toggle(_ title: String) throws -> NSSwitch {
            guard let value = views.compactMap({ $0 as? NSSwitch }).first(where: { $0.accessibilityLabel() == title }) else {
                throw failure("missing switch: \(title)")
            }
            return value
        }
        let assets = try view("settings.assets"), general = try view("settings.general")
        let display = try view("settings.display"), weather = try view("settings.weather")
        let footer = try view("settings.footer"), header = try view("settings.header")
        let loading = try view("settings.loading")
        let deadline = Date().addingTimeInterval(6)
        repeat {
            run(0.1)
            if loading.isHiddenOrHasHiddenAncestor,
               assets.isHiddenOrHasHiddenAncestor == (expected == "ready") { break }
        } while Date() < deadline
        // Also settle the asynchronous login-item status and any constraint updates.
        run(0.4)

        var checks: [String] = []
        var layouts: [[String: Any]] = []
        try require(!header.isHiddenOrHasHiddenAncestor, "Snoopy artwork header is hidden")
        checks.append("snoopy_header_is_visible_above_both_settings_states")
        guard let projectButton = try view("settings.github") as? NSButton else { throw failure("project link is missing from the header") }
        try verifyProjectLink(projectButton)
        checks.append("github_link_dispatches_the_exact_project_url")
        let openDirectory = try button(L("打开目录"))
        try require(loading.isHiddenOrHasHiddenAncestor, "asset availability did not finish loading")
        try require(assets.isHiddenOrHasHiddenAncestor == (expected == "ready"), "asset section does not match the actual pack state")
        for section in [general, display, weather] {
            try require(section.isHiddenOrHasHiddenAncestor == (expected == "missing"), "a settings section does not match pack state")
        }
        try require(openDirectory.isHiddenOrHasHiddenAncestor == (expected == "ready"), "directory button is shown with a valid pack or missing without a pack")
        try require(ancestors(of: openDirectory).contains(where: { $0 === assets }), "directory button is outside the missing-assets section")
        checks.append("asset_availability_selects_exactly_the_requested_settings_state")

        let quit = try button(L("退出 Snoopy")), done = try button(L("完成"))
        for control in [quit, done] {
            try require(ancestors(of: control).contains(where: { $0 === footer }), "footer action escaped the footer")
        }
        try require(!views.compactMap { $0 as? NSButton }.contains { [L("取消"), L("保存")].contains($0.title) },
                    "settings apply as they change; there is nothing to save or cancel")
        let quitColor = quit.contentTintColor ?? quit.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        let rgb = quitColor?.usingColorSpace(.deviceRGB)
        try require(rgb.map { $0.redComponent > $0.greenComponent + 0.2 && $0.redComponent > $0.blueComponent + 0.15 } == true,
                    "Quit must use a red visual treatment")
        checks.append("quit_and_done_remain_in_the_footer_with_red_quit")

        let refresh = try button(L("更新天气")), locate = try button(L("获取位置"))
        for control in [refresh, locate] {
            try require(ancestors(of: control).contains(where: { $0 === weather }), "weather actions must belong to the weather section")
        }
        checks.append("weather_actions_are_in_the_weather_section")

        guard let saverSound = try view("settings.sound.screenSaver") as? NSSwitch,
              let wallpaperSound = try view("settings.sound.wallpaper") as? NSSwitch,
              let volume = try view("settings.sound.volume") as? NSSlider,
              let powerSaving = try view("settings.wallpaper.powerSaving") as? NSSwitch else {
            throw failure("display controls have unexpected types")
        }
        for control in [saverSound, wallpaperSound, volume, powerSaving] as [NSView] {
            try require(ancestors(of: control).contains(where: { $0 === display }), "a display control is outside the display section")
        }
        try require(descendants(of: display).contains { ($0 as? NSTextField)?.stringValue == L("显示与声音") },
                    "sound must share the display section")
        try require(saverSound.accessibilityLabel() == L("屏保声音") && wallpaperSound.accessibilityLabel() == L("动态桌面声音")
                    && volume.accessibilityLabel() == L("音量") && volume.minValue == 0 && volume.maxValue == 1 && volume.isContinuous,
                    "sound switches or the volume slider are mislabelled or misconfigured")
        try require(saverSound.state == .off && wallpaperSound.state == .off && volume.doubleValue == 1,
                    "untouched sound settings did not load their defaults")
        checks.append("sound_switches_and_volume_slider_share_the_display_section")

        if expected == "missing" {
            let labels = descendants(of: assets).compactMap { $0 as? NSTextField }
            try require(labels.contains { $0.stringValue == L("请将解压出的 AssetPack 文件夹放入此目录") }, "missing-assets instruction is absent")
            // The pack unzips to AssetPack, which goes into the folder above it.
            let placement = URL(fileURLWithPath: pack, isDirectory: true).deletingLastPathComponent().path
            try require(labels.contains { $0.stringValue == placement }, "missing-assets path does not point at the folder AssetPack goes into")
            try require(!labels.contains { $0.stringValue == pack }, "missing-assets path points inside AssetPack")
            layouts.append(try validateLayout(content, name: "missing-\(appearance)", outputDirectory: outputDirectory))
            checks.append("missing_assets_show_instruction_and_actual_directory")
            if environment["SNOOPY_SMOKE_PACK_TRANSITIONS"] == "1" {
                let packURL = URL(fileURLWithPath: pack, isDirectory: true).standardizedFileURL
                let outputURL = URL(fileURLWithPath: outputDirectory, isDirectory: true).standardizedFileURL
                try require(packURL.path.hasPrefix(outputURL.path + "/"), "pack transition fixture must be inside the test output directory")
                try require(try FileManager.default.contentsOfDirectory(atPath: packURL.path).isEmpty, "pack transition fixture must start in an empty directory")
                let indexURL = packURL.appendingPathComponent("asset-index.json")
                let mediaRoot = packURL.appendingPathComponent("SnoopyAssets", isDirectory: true)
                func removeFixture() throws {
                    for url in [indexURL, mediaRoot] where FileManager.default.fileExists(atPath: url.path) {
                        try FileManager.default.removeItem(at: url)
                    }
                }
                defer { try? removeFixture() }
                func createFixture() throws {
                    let assetURL = mediaRoot.appendingPathComponent("settings-fixture.icasset", isDirectory: true)
                    try FileManager.default.createDirectory(at: assetURL, withIntermediateDirectories: true)
                    let data = Data("layout-fixture".utf8)
                    try data.write(to: assetURL.appendingPathComponent("clip.mov"))
                    let record = AssetRecord(id: "settings-fixture", relativePath: "settings-fixture.icasset",
                        media: [MediaRecord(name: "clip.mov", relativePath: "settings-fixture.icasset/clip.mov", bytes: data.count)])
                    let index = AssetIndex(schemaVersion: 1, assetRoot: "SnoopyAssets", assetsRoot: nil, assets: [record])
                    try JSONEncoder().encode(index).write(to: indexURL)
                }
                func awaitState(_ ready: Bool) throws {
                    let deadline = Date().addingTimeInterval(9)
                    repeat {
                        run(0.1)
                        if assets.isHiddenOrHasHiddenAncestor == ready,
                           weather.isHiddenOrHasHiddenAncestor != ready { return }
                    } while Date() < deadline
                    throw failure("settings did not detect changed pack availability")
                }
                try createFixture()
                try awaitState(true)
                try require(openDirectory.isHiddenOrHasHiddenAncestor, "directory button remained after the pack appeared")
                guard let provider = views.compactMap({ $0 as? NSPopUpButton }).first(where: {
                    $0.itemTitles == SnoopyWeatherProvider.allCases.map(\.title)
                }), let host = views.compactMap({ $0 as? NSTextField }).first(where: { $0.placeholderString == "xxxxxxxx.qweatherapi.com" }),
                let city = views.compactMap({ $0 as? NSTextField }).first(where: { $0.placeholderString == L("城市") }) else {
                    throw failure("recovered settings inputs are missing")
                }
                let enabled = try toggle(L("天气联动")), automatic = try toggle(L("跟随系统位置"))
                enabled.state = .on; try perform(enabled)
                provider.selectItem(at: SnoopyWeatherProvider.allCases.firstIndex(of: .qweather)!)
                try perform(provider)
                automatic.state = .off; try perform(automatic)
                saverSound.state = .on; try perform(saverSound)
                // Typed, not yet committed: detecting the pack must not load the stored values over them.
                host.stringValue = "layout-test.qweatherapi.com"
                city.stringValue = "测试城市"
                try removeFixture()
                controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
                try awaitState(false)
                try require(!openDirectory.isHiddenOrHasHiddenAncestor, "removing the pack did not return to the missing-assets actions")
                try createFixture()
                try awaitState(true)
                try require(host.stringValue == "layout-test.qweatherapi.com" && city.stringValue == "测试城市"
                            && automatic.state == .off && saverSound.state == .on
                            && provider.indexOfSelectedItem == SnoopyWeatherProvider.allCases.firstIndex(of: .qweather),
                            "asset detection replaced what the settings showed")
                layouts.append(try validateLayout(content, name: "recovered-\(appearance)", outputDirectory: outputDirectory))
                checks.append("pack_appearance_and_removal_update_ui_without_reopening_or_losing_input")
                host.stringValue = ""; city.stringValue = ""
            }
        } else {
            guard let provider = views.compactMap({ $0 as? NSPopUpButton }).first(where: {
                $0.itemTitles == SnoopyWeatherProvider.allCases.map(\.title)
            }), let key = views.compactMap({ $0 as? NSSecureTextField }).first,
            let host = views.compactMap({ $0 as? NSTextField }).first(where: { $0.placeholderString == "xxxxxxxx.qweatherapi.com" }),
            let city = views.compactMap({ $0 as? NSTextField }).first(where: { $0.placeholderString == L("城市") }) else {
                throw failure("weather inputs are missing")
            }
            let enabled = try toggle(L("天气联动")), autoLocation = try toggle(L("跟随系统位置"))
            enabled.state = .on
            try perform(enabled)
            for value in SnoopyWeatherProvider.allCases {
                provider.selectItem(at: SnoopyWeatherProvider.allCases.firstIndex(of: value)!)
                try perform(provider)
                for automatic in [true, false] {
                    autoLocation.state = automatic ? .on : .off
                    try perform(autoLocation)
                    try require(key.isHiddenOrHasHiddenAncestor == !value.requiresKey
                                && host.isHiddenOrHasHiddenAncestor == (value != .qweather)
                                && city.isHiddenOrHasHiddenAncestor == automatic,
                                "\(value.rawValue): rows shown do not match the service and location mode")
                    layouts.append(try validateLayout(content,
                        name: "ready-\(appearance)-\(value.rawValue)-\(automatic ? "automatic" : "manual")",
                        outputDirectory: outputDirectory))
                }
            }
            checks.append("all_weather_providers_and_location_modes_fit_without_overlaps")

            try require(powerSaving.isHiddenOrHasHiddenAncestor == !SnoopyPreferences.hasInternalBattery,
                        "power saving on battery must be offered exactly on a Mac with a battery")
            checks.append("power_saving_is_offered_only_with_an_internal_battery")

            let displayCount = NSScreen.screens.count
            let unified = try toggle(L("统一显示器"))
            try require(unified.isHiddenOrHasHiddenAncestor == (displayCount <= 1), "Unified Displays must be offered exactly with several displays")
            let allowed = SnoopyPreferences.soundAllowed(unifiedDisplays: unified.state == .on, displayCount: displayCount)
            let wallpaper = try toggle(L("动态桌面"))
            try require(!wallpaperSound.isEnabled && !volume.isEnabled, "sound is offered while nothing would play it")
            saverSound.state = .on; try perform(saverSound)
            try require(volume.isEnabled == allowed, "volume does not follow the screen saver sound")
            wallpaper.state = .on; try perform(wallpaper)
            try require(wallpaperSound.isEnabled == allowed, "wallpaper sound does not follow the wallpaper")
            try require(powerSaving.isEnabled, "power saving stays disabled with the wallpaper on")
            saverSound.state = .off; try perform(saverSound)
            try require(!volume.isEnabled, "volume remains active with both sounds off")
            wallpaperSound.state = .on; try perform(wallpaperSound)
            try require(volume.isEnabled == allowed, "volume stays disabled with wallpaper sound on")
            wallpaper.state = .off; try perform(wallpaper)
            try require(!wallpaperSound.isEnabled && wallpaperSound.state == .on && !volume.isEnabled && !powerSaving.isEnabled,
                        "wallpaper sound and power saving do not follow the wallpaper")
            if displayCount > 1 {
                saverSound.state = .on; try perform(saverSound)
                unified.state = .off; try perform(unified)
                try require(!saverSound.isEnabled && !volume.isEnabled, "sound stays offered while displays play different scenes")
                layouts.append(try validateLayout(content, name: "ready-\(appearance)-separate-displays", outputDirectory: outputDirectory))
                unified.state = .on; try perform(unified)
                try require(saverSound.isEnabled && volume.isEnabled, "sound did not return with Unified Displays")
            }
            try require(SnoopyPreferences.wallpaperSoundEnabled && !SnoopyPreferences.wallpaperEnabled,
                        "display settings were not saved as they changed")
            checks.append("sound_and_power_saving_follow_the_wallpaper_and_unified_displays")

            if environment["SNOOPY_SMOKE_PASTE"] == "1" {
                provider.selectItem(at: SnoopyWeatherProvider.allCases.firstIndex(of: .qweather)!)
                try perform(provider)
                autoLocation.state = .off; try perform(autoLocation)
                try verifyPaste(in: [key, host, city], window: window)
                checks.append("command_v_pastes_into_secure_key_host_and_city_fields")
            }
            enabled.state = .off
            try perform(enabled)
            try require(!refresh.isEnabled && !locate.isEnabled && !provider.isEnabled, "weather controls remain active when weather is disabled")
            layouts.append(try validateLayout(content, name: "ready-\(appearance)-weather-disabled", outputDirectory: outputDirectory))
            checks.append("disabling_weather_disables_its_controls")
        }

        try perform(done)
        try require(!window.isVisible, "Done did not close the settings window")
        checks.append("done_closes_the_window")
        let result: [String: Any] = ["assetState": expected, "appearance": appearance,
                                   "passed": checks, "layouts": layouts,
                                   "workspaceURLDispatchIntercepted": true]
        print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
        withExtendedLifetime(controller) {}
    }

    static func validateLayout(_ content: NSView, name: String, outputDirectory: String) throws -> [String: Any] {
        content.layoutSubtreeIfNeeded()
        run(0.15)
        content.displayIfNeeded()
        let all = descendants(of: content)
        guard let scroll = all.first(where: { $0.identifier?.rawValue == "settings.scroll" }) as? NSScrollView,
              let document = scroll.documentView,
              let footer = all.first(where: { $0.identifier?.rawValue == "settings.footer" }) else {
            throw failure("\(name): the scrolling settings or the footer are missing")
        }
        // The settings scroll above a fixed footer: controls are placed in the
        // document, which may be taller than the window, or in the footer.
        let visible = all.compactMap { $0 as? NSControl }.filter { !$0.isHiddenOrHasHiddenAncestor }
        let scrolling = visible.map { control in ancestors(of: control).contains { $0 === document } }
        let frames = visible.indices.map { visible[$0].convert(visible[$0].bounds, to: scrolling[$0] ? document : content) }
        for (index, control) in visible.enumerated() {
            let container = scrolling[index] ? document : content
            try require(container.bounds.insetBy(dx: -0.5, dy: -0.5).contains(frames[index]), "\(name): visible \(controlDescription(control)) is clipped")
            try require(frames[index].height > 0 && frames[index].width > 0, "\(name): visible \(controlDescription(control)) has zero size")
            for otherIndex in visible.indices where otherIndex > index && scrolling[otherIndex] == scrolling[index] {
                guard !ancestors(of: visible[otherIndex]).contains(where: { $0 === control }),
                      !ancestors(of: control).contains(where: { $0 === visible[otherIndex] }) else { continue }
                let overlap = frames[index].intersection(frames[otherIndex])
                try require(overlap.isNull || overlap.width < 1 || overlap.height < 1,
                            "\(name): \(controlDescription(control)) overlaps \(controlDescription(visible[otherIndex]))")
            }
        }
        func frame(_ title: String) throws -> NSRect {
            guard let control = visible.compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else { throw failure("missing footer button") }
            return control.convert(control.bounds, to: content)
        }
        let quit = try frame(L("退出 Snoopy")), done = try frame(L("完成"))
        let footerFrame = footer.convert(footer.bounds, to: content)
        let scrollFrame = scroll.convert(scroll.bounds, to: content)
        try require(quit.maxX < done.minX && abs(quit.midY - done.midY) < 2, "\(name): footer actions are out of order or misaligned")
        try require(quit.minX < content.bounds.width / 3 && done.maxX > content.bounds.width * 0.8, "\(name): footer actions do not occupy the left and right edges")
        try require(footerFrame.minY >= 12 && footerFrame.minY <= 32 && scrollFrame.minY >= footerFrame.maxY,
                    "\(name): footer is not anchored at the bottom below the settings")
        if let window = content.window, let screen = window.screen {
            try require(screen.visibleFrame.insetBy(dx: -0.5, dy: -0.5).contains(window.frame),
                        "\(name): settings window extends outside the visible screen")
        }
        guard let header = all.first(where: { $0.identifier?.rawValue == "settings.header" }),
              let artwork = descendants(of: header).compactMap({ $0 as? NSImageView }).first,
              let image = artwork.image, image.isValid else {
            throw failure("\(name): header artwork is missing or undecodable")
        }
        let sourceRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let expectedURL = ProcessInfo.processInfo.environment["SNOOPY_SMOKE_HEADER_SOURCE"].map { URL(fileURLWithPath: $0) }
            ?? sourceRoot.appendingPathComponent("Resources/SettingsHeader.png")
        guard let expectedImage = NSImage(contentsOf: expectedURL), expectedImage.isValid else {
            throw failure("reference header image is unavailable")
        }
        let sourceRatio = expectedImage.size.width / expectedImage.size.height
        let renderedRatio = artwork.bounds.width / artwork.bounds.height
        let headerFrame = header.convert(header.bounds, to: document)
        let artworkFrame = artwork.convert(artwork.bounds, to: document)
        try require(artwork.imageScaling == .scaleProportionallyUpOrDown
                    && abs(sourceRatio - renderedRatio) < 0.01
                    && image.size == expectedImage.size,
                    "\(name): artwork was stretched or given a cropped aspect ratio")
        try require(headerFrame.insetBy(dx: -0.5, dy: -0.5).contains(artworkFrame)
                    && document.bounds.insetBy(dx: -0.5, dy: -0.5).contains(headerFrame),
                    "\(name): artwork is clipped")
        try require(artwork.bounds.height >= 39.5 && artwork.bounds.height <= 84.5,
                    "\(name): header height is outside the usable responsive range")
        let headerViews = descendants(of: header)
        guard let title = headerViews.first(where: { $0.identifier?.rawValue == "settings.productName" }) as? NSTextField,
              let version = headerViews.first(where: { $0.identifier?.rawValue == "settings.version" }) as? NSTextField,
              let project = headerViews.first(where: { $0.identifier?.rawValue == "settings.github" }) as? NSButton else {
            throw failure("\(name): header title, version or project link is absent")
        }
        let expectedVersion = ProcessInfo.processInfo.environment["SNOOPY_SMOKE_EXPECTED_VERSION"]
            ?? NSDictionary(contentsOf: sourceRoot.appendingPathComponent("App/Info.plist"))?["CFBundleShortVersionString"] as? String ?? ""
        try require(title.stringValue == "Snoopy Screen Saver", "\(name): product title differs")
        try require(!expectedVersion.isEmpty && version.stringValue == "v" + expectedVersion, "\(name): displayed version is incorrect")
        let repository = String(projectURL.dropFirst("https://github.com/".count))
        try require(project.title.trimmingCharacters(in: .whitespaces) == repository
                    && project.accessibilityLabel() == "GitHub \(repository)" && project.toolTip == projectURL,
                    "\(name): the project link must name the repository and show its address on hover")
        try require(project.image?.isValid == true && project.image?.isTemplate == true
                    && project.image?.size == NSSize(width: 14, height: 14),
                    "\(name): GitHub template mark is incorrect")
        guard let projectBitmap = project.bitmapImageRepForCachingDisplay(in: project.bounds) else {
            throw failure("could not inspect project link rendering")
        }
        project.cacheDisplay(in: project.bounds, to: projectBitmap)
        let isDark = content.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        var githubForegroundPixels = 0
        for y in 0..<projectBitmap.pixelsHigh {
            for x in 0..<projectBitmap.pixelsWide {
                guard let color = projectBitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), color.alphaComponent > 0.4 else { continue }
                let lightness = (color.redComponent + color.greenComponent + color.blueComponent) / 3
                if isDark ? lightness > 0.35 : lightness < 0.75 { githubForegroundPixels += 1 }
            }
        }
        let projectPixelCount = projectBitmap.pixelsHigh * projectBitmap.pixelsWide
        try require(githubForegroundPixels >= 30 && githubForegroundPixels < projectPixelCount * 3 / 4,
                    "\(name): project link is blank or lacks contrast in this appearance")
        // The document is flipped: a smaller y is higher up.
        let textFrames = [title, version, project].map { $0.convert($0.bounds, to: document) }
        for frame in textFrames {
            try require(headerFrame.insetBy(dx: -0.5, dy: -0.5).contains(frame) && frame.minX >= artworkFrame.maxX,
                        "\(name): a header text item is clipped or not beside the artwork")
        }
        try require(textFrames[0].maxY <= textFrames[1].minY + 0.5 && textFrames[1].maxY <= textFrames[2].minY + 0.5,
                    "\(name): title, version and link do not appear in order")
        let bodySections = all.filter {
            ["settings.general", "settings.display", "settings.weather", "settings.assets"].contains($0.identifier?.rawValue ?? "")
                && !$0.isHiddenOrHasHiddenAncestor
        }
        try require(!bodySections.isEmpty, "\(name): no settings are shown below the header")
        for section in bodySections {
            try require(section.convert(section.bounds, to: document).minY >= headerFrame.maxY + 10,
                        "\(name): artwork overlaps the settings content")
        }
        guard let artworkBitmap = artwork.bitmapImageRepForCachingDisplay(in: artwork.bounds) else {
            throw failure("could not inspect header rendering")
        }
        artwork.cacheDisplay(in: artwork.bounds, to: artworkBitmap)
        var goldPixels = 0, whitePixels = 0, blackPixels = 0
        for y in stride(from: 0, to: artworkBitmap.pixelsHigh, by: 4) {
            for x in stride(from: 0, to: artworkBitmap.pixelsWide, by: 4) {
                guard let color = artworkBitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB), color.alphaComponent > 0.8 else { continue }
                let r = color.redComponent, g = color.greenComponent, b = color.blueComponent
                if r > 0.75 && g > 0.5 && b < 0.7 { goldPixels += 1 }
                if r > 0.8 && g > 0.8 && b > 0.8 { whitePixels += 1 }
                if r < 0.25 && g < 0.25 && b < 0.25 { blackPixels += 1 }
            }
        }
        try require(goldPixels > 10 && whitePixels > 3 && blackPixels > 3,
                    "\(name): header image properties exist but the original artwork did not render")

        guard let quitControl = visible.compactMap({ $0 as? NSButton }).first(where: { $0.title == L("退出 Snoopy") }),
              let quitBitmap = quitControl.bitmapImageRepForCachingDisplay(in: quitControl.bounds) else {
            throw failure("could not inspect Quit rendering")
        }
        quitControl.cacheDisplay(in: quitControl.bounds, to: quitBitmap)
        var redPixels = 0
        for y in 0..<quitBitmap.pixelsHigh {
            for x in 0..<quitBitmap.pixelsWide {
                guard let color = quitBitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if color.redComponent > 0.5 && color.redComponent > color.greenComponent + 0.2 && color.redComponent > color.blueComponent + 0.15 {
                    redPixels += 1
                }
            }
        }
        try require(redPixels >= 3, "\(name): Quit has a red property but its rendered button is not red")

        let root = URL(fileURLWithPath: outputDirectory, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard let bitmap = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { throw failure("could not allocate settings screenshot") }
        content.cacheDisplay(in: content.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw failure("could not encode settings screenshot") }
        let screenshot = root.appendingPathComponent(name + ".png")
        try png.write(to: screenshot, options: .atomic)
        return ["name": name, "width": content.bounds.width, "height": content.bounds.height,
                "documentHeight": document.bounds.height,
                "windowHeight": content.window?.frame.height ?? 0,
                "visibleScreenHeight": content.window?.screen?.visibleFrame.height ?? 0,
                "visibleControlCount": visible.count, "footerBottomInset": footerFrame.minY,
                "quitRedPixelCount": redPixels,
                "headerHeight": artwork.bounds.height, "headerAspectRatio": renderedRatio,
                "productTitle": title.stringValue, "version": version.stringValue, "projectLink": projectURL,
                "githubForegroundPixels": githubForegroundPixels,
                "headerGoldSamples": goldPixels, "headerWhiteSamples": whitePixels, "headerBlackSamples": blackPixels,
                "screenshot": screenshot.path]
    }
    static func descendants(of view: NSView) -> [NSView] {
        var seen = Set<ObjectIdentifier>()
        func visit(_ node: NSView) -> [NSView] {
            guard seen.insert(ObjectIdentifier(node)).inserted else { return [] }
            return [node] + (node.subviews + ((node as? NSStackView)?.arrangedSubviews ?? [])).flatMap(visit)
        }
        return visit(view)
    }
    static func ancestors(of view: NSView) -> [NSView] {
        var result: [NSView] = [], current = view.superview
        while let node = current { result.append(node); current = node.superview }
        return result
    }
    static func controlDescription(_ control: NSControl) -> String {
        if let button = control as? NSButton { return "button \(button.title)" }
        if control is NSSecureTextField { return "secure field" }
        return String(describing: type(of: control))
    }
    static func verifyProjectLink(_ button: NSButton) throws {
        // Intercept this process's workspace URL dispatch so the real button
        // action is exercised without opening a browser or making a request.
        guard let method = class_getInstanceMethod(NSWorkspace.self, NSSelectorFromString("openURL:")) else {
            throw failure("workspace URL action is unavailable")
        }
        var opened: [String] = []
        let intercept: @convention(block) (AnyObject, NSURL) -> Bool = { _, url in
            opened.append(url.absoluteString ?? "")
            return true
        }
        let replacement = imp_implementationWithBlock(intercept as Any)
        let original = method_setImplementation(method, replacement)
        defer {
            method_setImplementation(method, original)
            imp_removeBlock(replacement)
        }
        try perform(button)
        try require(opened == [projectURL],
                    "GitHub button dispatched an incorrect destination")
    }
    static func verifyPaste(in fields: [NSTextField], window: NSWindow) throws {
        // Preserve all available clipboard representations in memory only, and
        // restore only if the user has not changed the clipboard in the meantime.
        let clipboard = NSPasteboard.general
        let originals = (clipboard.pasteboardItems ?? []).map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
        clipboard.clearContents()
        try require(clipboard.setString("dummy-paste-value", forType: .string), "could not prepare dummy paste payload")
        let ownedChange = clipboard.changeCount
        defer {
            if clipboard.changeCount == ownedChange {
                clipboard.clearContents()
                if !originals.isEmpty { clipboard.writeObjects(originals) }
            }
        }
        for field in fields {
            try require(field.isEnabled && window.makeFirstResponder(field), "input could not receive keyboard focus")
            guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor, editor.isEditable,
                  let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                              timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil,
                                              characters: "v", charactersIgnoringModifiers: "v",
                                              isARepeat: false, keyCode: 9) else {
                throw failure("native field editor could not be prepared")
            }
            editor.selectAll(nil)
            try require(window.performKeyEquivalent(with: event), "Command-V was not handled by the settings window")
            try require(editor.string == "dummy-paste-value", "Command-V did not update a native input field")
            // Leaving the field saves what it holds; leave it empty.
            editor.selectAll(nil)
            editor.insertText("", replacementRange: editor.selectedRange())
            window.makeFirstResponder(nil)
            try require(field.stringValue.isEmpty, "the pasted value was not removed before leaving the field")
        }
    }
    static func perform(_ control: NSControl) throws {
        guard let action = control.action, NSApp.sendAction(action, to: control.target, from: control) else { throw failure("control action could not be dispatched") }
    }
    static func run(_ duration: TimeInterval) { autoreleasepool { RunLoop.main.run(until: Date().addingTimeInterval(duration)) } }
    static func require(_ condition: Bool, _ message: String) throws { if !condition { throw failure(message) } }
    static func failure(_ message: String) -> NSError { NSError(domain: "SettingsLayoutSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}
