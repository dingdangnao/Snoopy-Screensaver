import AppKit
import CoreGraphics
import ScreenSaver

private final class DesktopWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class WallpaperController {
    private final class Surface {
        let window: NSWindow
        var saver: ScreenSaverView?
        var playing = false
        init(window: NSWindow) { self.window = window }
    }

    private var surfaces: [CGDirectDisplayID: Surface] = [:]
    private var saverBundle: Bundle?
    private var saverType: ScreenSaverView.Type?
    private var observers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var reconcileWork: DispatchWorkItem?
    private var sleeping = false
    private var sessionActive = true
    private var screenSaverActive = false
    private(set) var enabled = false
    private(set) var errorTitle: String?
    var onChange: (() -> Void)?

    init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcileDisplays() }
        })
        observers.append(center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleVisibilityUpdate() }
        })
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            workspaceObservers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sleeping = true; self?.updatePlayback() }
            })
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            workspaceObservers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sleeping = false; self?.reconcileDisplays() }
            })
        }
        workspaceObservers.append(workspace.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sessionActive = false; self?.updatePlayback() }
        })
        workspaceObservers.append(workspace.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sessionActive = true; self?.updatePlayback() }
        })
        workspaceObservers.append(workspace.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleVisibilityUpdate() }
        })
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        errorTitle = nil
        if value { reconcileDisplays() }
        else { removeAllSurfaces() }
        onChange?()
    }

    func setScreenSaverActive(_ value: Bool) {
        guard screenSaverActive != value else { return }
        screenSaverActive = value
        updatePlayback()
    }

    var hasRunningPlayback: Bool { surfaces.values.contains(where: \.playing) }

    /// Every display is asked; with Unified Displays only the leading view
    /// acts and the others follow its shared decisions.
    func advanceToNextScene() {
        let selector = NSSelectorFromString("advanceToNextScene")
        for surface in surfaces.values where surface.playing {
            if let saver = surface.saver, saver.responds(to: selector) { saver.perform(selector) }
        }
    }

    func makeConfigurationView() throws -> ScreenSaverView {
        let type = try loadSaverType()
        guard let view = type.init(frame: NSRect(x: 0, y: 0, width: 640, height: 360), isPreview: true) else {
            throw CocoaError(.coderReadCorrupt)
        }
        return view
    }

    func diagnostics() -> [String: Any] {
        [
            "enabled": enabled,
            "windowCount": surfaces.count,
            "playingCount": surfaces.values.filter(\.playing).count,
            "sleeping": sleeping,
            "sessionActive": sessionActive,
            "screenSaverActive": screenSaverActive,
            "windows": surfaces.map { id, surface -> [String: Any] in
                var row: [String: Any] = [
                    "displayID": id, "windowNumber": surface.window.windowNumber,
                    "level": surface.window.level.rawValue, "ignoresMouseEvents": surface.window.ignoresMouseEvents,
                    "joinsAllSpaces": surface.window.collectionBehavior.contains(.canJoinAllSpaces),
                    "playing": surface.playing, "visible": surface.window.occlusionState.contains(.visible),
                    "width": surface.window.frame.width, "height": surface.window.frame.height,
                ]
                let selector = NSSelectorFromString("playbackDiagnostics")
                if let saver = surface.saver, saver.responds(to: selector),
                   let details = saver.perform(selector)?.takeUnretainedValue() as? NSDictionary {
                    row["playback"] = details
                }
                return row
            },
        ]
    }

    func stop() {
        enabled = false
        reconcileWork?.cancel()
        reconcileWork = nil
        removeAllSurfaces()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        workspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        workspaceObservers.removeAll()
    }

    private func loadSaverType() throws -> ScreenSaverView.Type {
        if let saverType { return saverType }
        var enclosingSaver = Bundle.main.bundleURL
        for _ in 0..<3 { enclosingSaver.deleteLastPathComponent() }
        var candidates = [enclosingSaver,
                          FileManager.default.homeDirectoryForCurrentUser
                            .appendingPathComponent("Library/Screen Savers/Snoopy.saver"),
                          URL(fileURLWithPath: "/Library/Screen Savers/Snoopy.saver")]
        if let override = ProcessInfo.processInfo.environment["SNOOPY_SAVER_BUNDLE"] {
            candidates = [URL(fileURLWithPath: override)]
        }
        guard let url = candidates.first(where: {
            $0.pathExtension == "saver" && FileManager.default.fileExists(atPath: $0.appendingPathComponent("Contents/Info.plist").path)
        }), let bundle = Bundle(url: url) else {
            throw CocoaError(.fileNoSuchFile)
        }
        try bundle.loadAndReturnError()
        guard let type = bundle.principalClass as? ScreenSaverView.Type else {
            throw CocoaError(.executableNotLoadable)
        }
        saverBundle = bundle
        saverType = type
        return type
    }

    private func reconcileDisplays() {
        guard enabled else { return }
        let screens: [(CGDirectDisplayID, NSScreen)] = NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let id = number.uint32Value
            guard CGDisplayMirrorsDisplay(id) == kCGNullDirectDisplay else { return nil }
            return (id, screen)
        }
        let wanted = Set(screens.map { $0.0 })
        for id in Array(surfaces.keys) where !wanted.contains(id) {
            if let surface = surfaces.removeValue(forKey: id) { destroy(surface) }
        }
        for (id, screen) in screens {
            if let existing = surfaces[id] {
                if existing.window.frame != screen.frame {
                    existing.window.setFrame(screen.frame, display: true)
                    existing.saver?.frame = NSRect(origin: .zero, size: screen.frame.size)
                }
                continue
            }
            let window = DesktopWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) + 1)
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone, .fullScreenDisallowsTiling]
            window.ignoresMouseEvents = true
            window.isReleasedWhenClosed = false
            window.hasShadow = false
            window.isOpaque = true
            window.backgroundColor = .black
            window.animationBehavior = .none
            window.hidesOnDeactivate = false
            let surface = Surface(window: window)
            surfaces[id] = surface
            window.orderFrontRegardless()
        }
        scheduleVisibilityUpdate()
    }

    private func scheduleVisibilityUpdate() {
        reconcileWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.updatePlayback() }
        reconcileWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func updatePlayback() {
        reconcileWork = nil
        guard enabled else { return }
        let allowed = !sleeping && sessionActive && !screenSaverActive
        for surface in surfaces.values {
            let visible = allowed && surface.window.occlusionState.contains(.visible)
            if visible && !surface.playing {
                do {
                    if surface.saver == nil {
                        let type = try loadSaverType()
                        guard let saver = type.init(frame: NSRect(origin: .zero, size: surface.window.frame.size), isPreview: false) else {
                            throw CocoaError(.coderReadCorrupt)
                        }
                        saver.autoresizingMask = [.width, .height]
                        surface.window.contentView = saver
                        surface.saver = saver
                    }
                    surface.saver?.startAnimation()
                    surface.playing = true
                    errorTitle = nil
                } catch { errorTitle = L("壁纸加载失败") }
            } else if !visible && surface.playing {
                surface.saver?.stopAnimation()
                surface.playing = false
            }
        }
        onChange?()
    }

    private func destroy(_ surface: Surface) {
        surface.saver?.stopAnimation()
        surface.playing = false
        surface.window.contentView = nil
        surface.saver = nil
        surface.window.orderOut(nil)
        surface.window.close()
    }

    private func removeAllSurfaces() {
        surfaces.values.forEach(destroy)
        surfaces.removeAll()
    }
}
