import AppKit
import Foundation
import ObjectiveC

/// Compiles with the core sources, CompanionBridge and the configuration controller.
/// Only provider/toggle drafts and Cancel are invoked; no credential, weather,
/// login-item, directory-opening, or persistence action is dispatched.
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
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)

        func section(_ identifier: String) throws -> NSView {
            guard let value = descendants(of: content).first(where: { $0.identifier?.rawValue == identifier }) else {
                throw failure("missing section: \(identifier)")
            }
            return value
        }
        func button(_ title: String) throws -> NSButton {
            guard let value = descendants(of: content).compactMap({ $0 as? NSButton }).first(where: { $0.title == title }) else {
                throw failure("missing control: \(title)")
            }
            return value
        }
        let assets = try section("settings.assets")
        let display = try section("settings.display")
        let weather = try section("settings.weather")
        let footer = try section("settings.footer")
        let header = try section("settings.header")
        let loading = try section("settings.loading")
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
        checks.append("original_snoopy_header_is_visible_above_both_settings_states")
        guard let projectButton = descendants(of: header).compactMap({ $0 as? NSButton }).first(where: {
            $0.identifier?.rawValue == "settings.github"
        }) else { throw failure("project link is missing from the header") }
        try verifyProjectLink(projectButton)
        checks.append("github_button_dispatches_the_exact_project_url_without_persisting")
        let openDirectory = try button(L("打开目录"))
        try require(loading.isHiddenOrHasHiddenAncestor, "asset availability did not finish loading")
        try require(assets.isHiddenOrHasHiddenAncestor == (expected == "ready"), "asset section does not match the actual pack state")
        try require(display.isHiddenOrHasHiddenAncestor == (expected == "missing"), "display section does not match pack state")
        try require(weather.isHiddenOrHasHiddenAncestor == (expected == "missing"), "weather section does not match pack state")
        try require(openDirectory.isHiddenOrHasHiddenAncestor == (expected == "ready"), "directory button is shown with a valid pack or missing without a pack")
        try require(ancestors(of: openDirectory).contains(where: { $0 === assets }), "directory button is outside the missing-assets section")
        checks.append("asset_availability_selects_exactly_the_requested_settings_state")

        let quit = try button(L("退出 Snoopy")), cancel = try button(L("取消")), save = try button(L("保存"))
        for control in [quit, cancel, save] {
            try require(ancestors(of: control).contains(where: { $0 === footer }), "footer action escaped the footer")
        }
        let quitColor = quit.contentTintColor ?? quit.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        let rgb = quitColor?.usingColorSpace(.deviceRGB)
        try require(rgb.map { $0.redComponent > $0.greenComponent + 0.2 && $0.redComponent > $0.blueComponent + 0.15 } == true,
                    "Quit must use a red visual treatment")
        checks.append("quit_cancel_save_remain_in_the_footer_with_red_quit")

        let refresh = try button(L("更新天气"))
        try require(ancestors(of: refresh).contains(where: { $0 === weather }), "Update Weather must belong to the weather section")
        checks.append("weather_refresh_is_in_the_weather_section")

        let displayViews = descendants(of: display)
        guard let saverSound = displayViews.first(where: { $0.identifier?.rawValue == "settings.sound.screenSaver" }) as? NSButton,
              let wallpaperSound = displayViews.first(where: { $0.identifier?.rawValue == "settings.sound.wallpaper" }) as? NSButton,
              let volume = displayViews.first(where: { $0.identifier?.rawValue == "settings.sound.volume" }) as? NSSlider,
              let volumeIcon = displayViews.compactMap({ $0 as? NSImageView }).first(where: { $0.image?.accessibilityDescription == L("音量") }) else {
            throw failure("sound controls are missing from the display section")
        }
        try require(displayViews.contains { ($0 as? NSTextField)?.stringValue == L("显示与声音") }
                    && !descendants(of: content).contains { $0.identifier?.rawValue == "settings.sound" },
                    "sound must share the retitled display section instead of adding a section")
        try require(saverSound.title == L("屏保声音") && wallpaperSound.title == L("动态桌面声音")
                    && volumeIcon.image?.isValid == true && volume.accessibilityLabel() == L("音量")
                    && volume.minValue == 0 && volume.maxValue == 1 && volume.isContinuous,
                    "sound toggles or the volume slider are mislabelled or misconfigured")
        try require(saverSound.state == .on && wallpaperSound.state == .off && volume.doubleValue == 1,
                    "untouched sound settings did not load their defaults")
        checks.append("sound_toggles_and_volume_slider_share_the_display_section")

        if expected == "missing" {
            let labels = descendants(of: assets).compactMap { $0 as? NSTextField }
            try require(labels.contains { $0.stringValue == L("请将素材包放入到目录中") }, "missing-assets instruction is absent")
            try require(labels.contains { $0.stringValue == pack }, "missing-assets path does not point at the active destination")
            try require(!save.isEnabled, "Save must not offer unavailable scene settings")
            layouts.append(try validateLayout(content, footer: footer, name: "missing-\(appearance)", outputDirectory: outputDirectory))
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
                           weather.isHiddenOrHasHiddenAncestor != ready,
                           save.isEnabled == ready { return }
                    } while Date() < deadline
                    throw failure("settings did not detect changed pack availability")
                }
                try createFixture()
                try awaitState(true)
                try require(openDirectory.isHiddenOrHasHiddenAncestor, "directory button remained after the pack appeared")
                let views = descendants(of: content)
                guard let provider = views.compactMap({ $0 as? NSPopUpButton }).first(where: {
                    $0.itemTitles == SnoopyWeatherProvider.allCases.map(\.title)
                }), let key = views.compactMap({ $0 as? NSSecureTextField }).first,
                let host = views.compactMap({ $0 as? NSTextField }).first(where: { $0.placeholderString == "xxxxxxxx.qweatherapi.com" }),
                let city = views.compactMap({ $0 as? NSTextField }).first(where: { $0.placeholderString == L("城市") }) else {
                    throw failure("recovered settings inputs are missing")
                }
                let enabled = try button(L("天气联动")), automatic = try button(L("跟随系统位置")), menu = try button(L("显示菜单栏图标"))
                enabled.state = .on; try perform(enabled)
                provider.selectItem(at: SnoopyWeatherProvider.allCases.firstIndex(of: .qweather)!)
                try perform(provider)
                key.stringValue = "dummy-layout-credential"
                host.stringValue = "layout-test.qweatherapi.com"
                city.stringValue = "测试城市"
                menu.state = .off
                saverSound.state = .off; try perform(saverSound)
                volume.doubleValue = 0.4
                automatic.state = .off; try perform(automatic)
                try removeFixture()
                controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
                try awaitState(false)
                try require(!save.isEnabled && !openDirectory.isHiddenOrHasHiddenAncestor,
                            "removing the pack did not return to the missing-assets actions")
                try createFixture()
                try awaitState(true)
                try require(key.stringValue == "dummy-layout-credential" && host.stringValue == "layout-test.qweatherapi.com" && city.stringValue == "测试城市"
                            && menu.state == .off && automatic.state == .off
                            && saverSound.state == .off && abs(volume.doubleValue - 0.4) < 0.001
                            && provider.indexOfSelectedItem == SnoopyWeatherProvider.allCases.firstIndex(of: .qweather),
                            "asset detection replaced settings drafts")
                layouts.append(try validateLayout(content, footer: footer, name: "recovered-\(appearance)-preserved-drafts", outputDirectory: outputDirectory))
                checks.append("pack_appearance_and_removal_update_ui_without_reopening_or_losing_drafts")
            }
        } else {
            try require(save.isEnabled, "Save is unavailable with a valid pack")
            let controls = descendants(of: content)
            guard let provider = controls.compactMap({ $0 as? NSPopUpButton }).first(where: {
                $0.itemTitles == SnoopyWeatherProvider.allCases.map(\.title)
            }) else { throw failure("weather provider control is missing") }
            let enabled = try button(L("天气联动"))
            enabled.state = .on
            try perform(enabled)
            let autoLocation = try button(L("跟随系统位置"))
            for value in SnoopyWeatherProvider.allCases {
                provider.selectItem(at: SnoopyWeatherProvider.allCases.firstIndex(of: value)!)
                try perform(provider)
                for automatic in [true, false] {
                    autoLocation.state = automatic ? .on : .off
                    try perform(autoLocation)
                    layouts.append(try validateLayout(content, footer: footer,
                        name: "ready-\(appearance)-\(value.rawValue)-\(automatic ? "automatic" : "manual")",
                        outputDirectory: outputDirectory))
                }
            }
            checks.append("all_weather_providers_and_location_modes_fit_without_overlaps")
            func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: content) }
            let menuFrame = frame(try button(L("显示菜单栏图标"))), loginFrame = frame(try button(L("开机启动")))
            let saverFrame = frame(saverSound), wallpaperSoundFrame = frame(wallpaperSound)
            let iconFrame = frame(volumeIcon), volumeFrame = frame(volume)
            guard let card = saverSound.superview?.superview?.superview else { throw failure("sound row is outside the display card") }
            try require(abs(saverFrame.minX - menuFrame.minX) < 0.5 && saverFrame.maxY < loginFrame.minY
                        && frame(display).minY < saverFrame.minY,
                        "sound row is not the last, left-aligned row of the display section")
            try require(saverFrame.maxX < wallpaperSoundFrame.minX && wallpaperSoundFrame.maxX < iconFrame.minX
                        && iconFrame.maxX <= volumeFrame.minX + 0.5
                        && [wallpaperSoundFrame, iconFrame, volumeFrame].allSatisfy { abs($0.midY - saverFrame.midY) < 3 },
                        "sound toggles, speaker icon and slider do not share one ordered row")
            try require(volumeFrame.width >= 200 && abs(volumeFrame.maxX - (frame(card).maxX - 16)) < 0.5
                        && saverFrame.width >= saverSound.intrinsicContentSize.width - 0.5
                        && wallpaperSoundFrame.width >= wallpaperSound.intrinsicContentSize.width - 0.5,
                        "sound row is truncated or the slider does not fill the remaining width")
            let wallpaper = try button(L("动态桌面"))
            try require(!wallpaperSound.isEnabled && volume.isEnabled, "wallpaper sound is offered while the wallpaper is off")
            wallpaper.state = .on; try perform(wallpaper)
            try require(wallpaperSound.isEnabled, "wallpaper sound stays disabled with the wallpaper on")
            saverSound.state = .off; try perform(saverSound)
            try require(!volume.isEnabled, "volume remains active with both sounds off")
            wallpaperSound.state = .on; try perform(wallpaperSound)
            try require(volume.isEnabled, "volume stays disabled with wallpaper sound on")
            wallpaper.state = .off; try perform(wallpaper)
            try require(!wallpaperSound.isEnabled && wallpaperSound.state == .on && !volume.isEnabled,
                        "wallpaper sound does not follow the wallpaper draft")
            volume.doubleValue = 0.4
            checks.append("sound_row_ends_the_display_section_fits_and_follows_drafts")
            if environment["SNOOPY_SMOKE_PASTE"] == "1" {
                provider.selectItem(at: SnoopyWeatherProvider.allCases.firstIndex(of: .qweather)!)
                try perform(provider)
                autoLocation.state = .off; try perform(autoLocation)
                let textFields = controls.compactMap { $0 as? NSTextField }
                guard let key = textFields.first(where: { $0 is NSSecureTextField }),
                      let host = textFields.first(where: { $0.placeholderString == "xxxxxxxx.qweatherapi.com" }),
                      let city = textFields.first(where: { $0.placeholderString == L("城市") }) else {
                    throw failure("paste test inputs are missing")
                }
                try verifyPaste(in: [key, host, city], window: window)
                checks.append("command_v_pastes_into_secure_key_host_and_city_fields")
            }
            enabled.state = .off
            try perform(enabled)
            try require(!refresh.isEnabled, "weather refresh remains active when weather is disabled")
            try require(save.isEnabled, "disabling weather incorrectly disables Save")
            layouts.append(try validateLayout(content, footer: footer, name: "ready-\(appearance)-weather-disabled", outputDirectory: outputDirectory))
        }

        try perform(cancel)
        try require(!window.isVisible, "Cancel did not close the settings window")
        try require(SnoopyPreferences.defaults.persistentDomain(forName: suite)?.isEmpty != false, "draft-only layout audit persisted settings")
        checks.append("cancel_closes_without_persisting_drafts")
        checks.append("title_version_and_github_logo_are_correct_and_centered_below_artwork")
        let result: [String: Any] = ["assetState": expected, "appearance": appearance,
                                   "passed": checks, "layouts": layouts,
                                   "workspaceURLDispatchIntercepted": true,
                                   "weatherActionsInvoked": 0, "credentialActionsInvoked": 0,
                                   "loginItemActionsInvoked": 0, "persistenceActionsInvoked": 0]
        print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
        withExtendedLifetime(controller) {}
    }

    static func validateLayout(_ content: NSView, footer: NSView, name: String, outputDirectory: String) throws -> [String: Any] {
        content.layoutSubtreeIfNeeded()
        run(0.15)
        content.displayIfNeeded()
        let visible = descendants(of: content).compactMap { $0 as? NSControl }.filter { !$0.isHiddenOrHasHiddenAncestor }
        let frames = visible.map { $0.convert($0.bounds, to: content) }
        let padded = content.bounds.insetBy(dx: -0.5, dy: -0.5)
        for (index, control) in visible.enumerated() {
            try require(padded.contains(frames[index]), "\(name): visible \(controlDescription(control)) is clipped")
            try require(frames[index].height > 0 && frames[index].width > 0, "\(name): visible control has zero size")
            for otherIndex in visible.indices where otherIndex > index {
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
        let quit = try frame(L("退出 Snoopy")), cancel = try frame(L("取消")), save = try frame(L("保存"))
        let footerFrame = footer.convert(footer.bounds, to: content)
        try require(quit.maxX < cancel.minX && cancel.maxX < save.minX, "\(name): footer action order is incorrect")
        try require(abs(quit.midY - cancel.midY) < 2 && abs(save.midY - cancel.midY) < 2, "\(name): footer actions are vertically misaligned")
        try require(quit.minX < content.bounds.width / 3 && save.maxX > content.bounds.width * 0.8, "\(name): footer actions do not occupy the requested left/right edges")
        try require(footerFrame.minY >= 12 && footerFrame.minY <= 32, "\(name): footer is not anchored near the bottom")
        if let window = content.window, let screen = window.screen {
            try require(screen.visibleFrame.insetBy(dx: -0.5, dy: -0.5).contains(window.frame),
                        "\(name): settings window extends outside the visible screen")
        }
        guard let header = descendants(of: content).first(where: { $0.identifier?.rawValue == "settings.header" }),
              let artwork = descendants(of: header).compactMap({ $0 as? NSImageView }).first,
              let image = artwork.image, image.isValid else {
            throw failure("\(name): header artwork is missing or undecodable")
        }
        let expectedURL = ProcessInfo.processInfo.environment["SNOOPY_SMOKE_HEADER_SOURCE"].map { URL(fileURLWithPath: $0) }
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/SettingsHeader.png")
        guard let expectedImage = NSImage(contentsOf: expectedURL), expectedImage.isValid else {
            throw failure("reference header image is unavailable")
        }
        let sourceRatio = expectedImage.size.width / expectedImage.size.height
        let renderedRatio = artwork.bounds.width / artwork.bounds.height
        let headerFrame = header.convert(header.bounds, to: content)
        let artworkFrame = artwork.convert(artwork.bounds, to: content)
        try require(artwork.imageScaling == .scaleProportionallyUpOrDown
                    && abs(sourceRatio - renderedRatio) < 0.01
                    && image.size == expectedImage.size,
                    "\(name): artwork was stretched or given a cropped aspect ratio")
        try require(headerFrame.insetBy(dx: -0.5, dy: -0.5).contains(artworkFrame)
                    && padded.contains(headerFrame)
                    && abs(artworkFrame.midX - content.bounds.midX) < 0.5,
                    "\(name): artwork is clipped or not centered")
        try require(artwork.bounds.height >= 40 && artwork.bounds.height <= 160.5,
                    "\(name): header height is outside the usable responsive range")
        let headerViews = descendants(of: header)
        guard let title = headerViews.first(where: { $0.identifier?.rawValue == "settings.productName" }) as? NSTextField,
              let version = headerViews.first(where: { $0.identifier?.rawValue == "settings.version" }) as? NSTextField,
              let project = headerViews.first(where: { $0.identifier?.rawValue == "settings.github" }) as? NSButton else {
            throw failure("\(name): header title, version or project link is absent")
        }
        let expectedVersion = ProcessInfo.processInfo.environment["SNOOPY_SMOKE_EXPECTED_VERSION"] ?? "2.1.001"
        try require(title.stringValue == "Snoopy ScreenSaver", "\(name): product title spelling differs from the requested title")
        try require(version.stringValue == "v" + expectedVersion, "\(name): displayed version is incorrect")
        // AppKit may retain its default internal cell title for an image-only
        // button; imagePosition determines whether any title is rendered.
        try require(!project.title.contains("github.com") && project.imagePosition == .imageOnly
                    && project.accessibilityLabel() == "GitHub" && project.toolTip == "GitHub",
                    "\(name): GitHub must be an accessible image-only button (title=\(project.title), position=\(project.imagePosition.rawValue), label=\(project.accessibilityLabel() ?? "nil"), tooltip=\(project.toolTip ?? "nil"))")
        try require(project.image?.isValid == true && project.image?.isTemplate == true
                    && project.image?.size == NSSize(width: 20, height: 20)
                    && project.bounds.size == NSSize(width: 28, height: 28),
                    "\(name): GitHub template logo or button size is incorrect")
        let visibleText = visible.compactMap { control -> String? in
            if let field = control as? NSTextField { return field.stringValue }
            if let button = control as? NSButton { return button.title }
            return nil
        }
        try require(!visibleText.contains { $0.contains("github.com") }, "\(name): a full GitHub URL is still visible")
        guard let projectBitmap = project.bitmapImageRepForCachingDisplay(in: project.bounds) else {
            throw failure("could not inspect GitHub logo rendering")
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
                    "\(name): GitHub logo is blank or lacks contrast in this appearance")
        let textFrames = [title, version, project].map { $0.convert($0.bounds, to: content) }
        for frame in textFrames {
            try require(headerFrame.insetBy(dx: -0.5, dy: -0.5).contains(frame)
                        && abs(frame.midX - artworkFrame.midX) < 0.5,
                        "\(name): a header text item is clipped or not centered")
        }
        try require(artworkFrame.minY > textFrames[0].maxY
                    && textFrames[0].minY > textFrames[1].maxY
                    && textFrames[1].minY > textFrames[2].maxY,
                    "\(name): title, version and link do not appear in order below the image")
        let bodySections = descendants(of: content).filter {
            ["settings.display", "settings.weather", "settings.assets"].contains($0.identifier?.rawValue ?? "") && !$0.isHiddenOrHasHiddenAncestor
        }
        for section in bodySections {
            try require(section.convert(section.bounds, to: content).maxY + 10 <= headerFrame.minY,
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
                "windowHeight": content.window?.frame.height ?? 0,
                "visibleScreenHeight": content.window?.screen?.visibleFrame.height ?? 0,
                "visibleControlCount": visible.count, "footerBottomInset": footerFrame.minY,
                "quitRedPixelCount": redPixels,
                "headerHeight": artwork.bounds.height, "headerAspectRatio": renderedRatio,
                "headerTotalHeight": headerFrame.height, "productTitle": title.stringValue,
                "version": version.stringValue, "projectLink": "https://github.com/dingdangnao/Snoopy-Screensaver",
                "githubImageOnly": project.imagePosition == .imageOnly, "githubForegroundPixels": githubForegroundPixels,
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
        try require(opened == ["https://github.com/dingdangnao/Snoopy-Screensaver"],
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
            window.makeFirstResponder(nil)
            try require(field.stringValue == "dummy-paste-value", "Command-V did not update a native input field")
            field.stringValue = ""
        }
    }
    static func perform(_ control: NSControl) throws {
        guard let action = control.action, NSApp.sendAction(action, to: control.target, from: control) else { throw failure("control action could not be dispatched") }
    }
    static func run(_ duration: TimeInterval) { autoreleasepool { RunLoop.main.run(until: Date().addingTimeInterval(duration)) } }
    static func require(_ condition: Bool, _ message: String) throws { if !condition { throw failure(message) } }
    static func failure(_ message: String) -> NSError { NSError(domain: "SettingsLayoutSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
}
