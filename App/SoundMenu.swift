import AppKit

/// The Sound submenu of the menu bar icon: the sound choices of Settings,
/// with the same rules for when each of them is available.
@MainActor
final class SoundMenu: NSObject {
    /// A switch was changed here; the volume reports through `takeVolumeChange`.
    var onSwitch: (() -> Void)?
    private var volumeChanged = false
    private var lastPostAt: TimeInterval = 0
    private var pendingPost: DispatchWorkItem?

    func makeItem() -> NSMenuItem {
        let systemWallpaper = SnoopyPreferences.usesSystemWallpaper
        let desktopPlays = systemWallpaper || SnoopyPreferences.wallpaperEnabled
        // Several displays play sound only while they show the same scene.
        let allowed = SnoopyPreferences.soundAllowed(displayCount: NSScreen.screens.count)
        let saverSound = SnoopyPreferences.soundEnabled
        let desktopSound = SnoopyPreferences.wallpaperSoundEnabled

        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ action: Selector?, on: Bool = false, enabled: Bool) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.state = on ? .on : .off
            item.isEnabled = enabled
            menu.addItem(item)
        }
        add(L("屏保声音"), #selector(toggleSaverSound(_:)), on: saverSound, enabled: allowed)
        add(systemWallpaper ? L("桌面声音") : L("动态桌面声音"), #selector(toggleDesktopSound(_:)),
            on: desktopSound, enabled: allowed && desktopPlays)
        if !allowed { add(L("（统一显示器关闭时不可用）"), nil, enabled: false) }
        menu.addItem(.separator())
        let volume = NSMenuItem(title: L("音量"), action: nil, keyEquivalent: "")
        volume.view = volumeView(enabled: allowed && (saverSound || desktopPlays && desktopSound))
        menu.addItem(volume)

        let item = NSMenuItem(title: L("声音"), action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    /// Whether the volume was moved since the last call.
    func takeVolumeChange() -> Bool {
        defer { volumeChanged = false }
        return volumeChanged
    }

    private func volumeView(enabled: Bool) -> NSView {
        func speaker(_ name: String) -> NSImageView {
            let icon = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
            icon.contentTintColor = enabled ? .secondaryLabelColor : .tertiaryLabelColor
            icon.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
            icon.setContentHuggingPriority(.required, for: .horizontal)
            return icon
        }
        let slider = NSSlider(value: SnoopyPreferences.soundVolume, minValue: 0, maxValue: 1,
                              target: self, action: #selector(changeVolume(_:)))
        slider.isContinuous = true
        slider.controlSize = .small
        slider.isEnabled = enabled
        slider.setAccessibilityLabel(L("音量"))
        let stack = NSStackView(views: [speaker("speaker.fill"), slider, speaker("speaker.wave.3.fill")])
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 14, bottom: 4, right: 14)
        // The menu gives the row its own width and keeps this height.
        stack.frame = NSRect(x: 0, y: 0, width: 200, height: 28)
        stack.autoresizingMask = .width
        return stack
    }

    @objc private func toggleSaverSound(_ sender: Any?) {
        SnoopyPreferences.soundEnabled.toggle()
        post()
        onSwitch?()
    }

    @objc private func toggleDesktopSound(_ sender: Any?) {
        SnoopyPreferences.wallpaperSoundEnabled.toggle()
        post()
        onSwitch?()
    }

    /// Playing views follow the slider, at most about 20 times a second and
    /// always with its last value.
    @objc private func changeVolume(_ sender: NSSlider) {
        SnoopyPreferences.soundVolume = sender.doubleValue
        volumeChanged = true
        let wait = 0.05 - (ProcessInfo.processInfo.systemUptime - lastPostAt)
        if wait <= 0 || NSApp.currentEvent?.type == .leftMouseUp { post(); return }
        guard pendingPost == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.post() }
        }
        pendingPost = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    /// Saved before each post, so the views that read the settings get these.
    private func post() {
        pendingPost?.cancel()
        pendingPost = nil
        lastPostAt = ProcessInfo.processInfo.systemUptime
        SnoopyPreferences.defaults.synchronize()
        SnoopyCompanionBridge.postSoundSettingsChanged()
    }
}
