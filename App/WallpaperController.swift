import AppKit
import CoreGraphics
import IOKit.ps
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
    private var distributedObservers: [NSObjectProtocol] = []
    private var reconcileWork: DispatchWorkItem?
    private var systemSleeping = false
    private var displaysSleeping = false
    private var sleeping: Bool { systemSleeping || displaysSleeping }
    private var sessionActive = true
    private var screenSaverActive = false
    private var lastReportedState: (playing: Int, error: String?, covered: Bool, powerSaving: Bool)?
    /// Why the desktop keeps playing while the saver or lock screen covers it.
    /// Restarting only once the desktop was uncovered showed a black frame,
    /// a frozen frame, then motion: a saver exit can uncover it in 0.3 s.
    private enum CoveredPlayback { case saverRunning, uncovering }
    private var coveredPlayback: CoveredPlayback?
    private var saverHasCoveredDesktop = false
    private var coveredTimeout: DispatchWorkItem?
    /// On a Mac with a battery: on battery or in Low Power Mode, with the
    /// setting on, every display shows still scenes instead of animation.
    private var hasBattery = true
    private var onBattery = false
    private var lowPowerMode = false
    private var powerSourceLoop: CFRunLoopSource?
    private var powerSaving: Bool {
        SnoopyPreferences.wallpaperPowerSavingOnBattery && hasBattery && (onBattery || lowPowerMode)
    }
    private var timeline: [String] = []
    private(set) var enabled = false
    private(set) var errorTitle: String?
    var onChange: (() -> Void)?

    init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcileDisplays() }
        })
        observers.append(center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] notification in
            MainActor.assumeIsolated {
                guard let self, let window = notification.object as? NSWindow,
                      self.surfaces.values.contains(where: { $0.window === window }) else { return }
                self.scheduleVisibilityUpdate()
            }
        })
        observers.append(center.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.powerSourceChanged() }
        })
        let workspace = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemSleeping = true; self?.updatePlayback() }
        })
        workspaceObservers.append(workspace.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.displaysSleeping = true; self?.updatePlayback() }
        })
        workspaceObservers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.systemSleeping = false
                // A charger unplugged during sleep sends no power notification.
                self.refreshPowerState()
                // During Power Nap / Dark Wake displays remain asleep; do not
                // start playback until displays actually wake.
                if !self.displaysSleeping {
                    self.beginUncovering("wake")
                    self.reconcileDisplays()
                }
            }
        })
        workspaceObservers.append(workspace.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.displaysSleeping = false
                self.refreshPowerState()
                self.beginUncovering("screens wake")
                self.reconcileDisplays()
            }
        })
        workspaceObservers.append(workspace.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sessionActive = false; self?.updatePlayback() }
        })
        workspaceObservers.append(workspace.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sessionActive = true; self?.updatePlayback() }
        })
        workspaceObservers.append(workspace.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleVisibilityUpdate() }
        })
        let distributed = DistributedNotificationCenter.default()
        distributedObservers.append(distributed.addObserver(
            forName: Notification.Name("com.apple.screensaver.willstop"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.beginUncovering("saver willstop"); self?.updatePlayback() }
        })
        distributedObservers.append(distributed.addObserver(
            forName: Notification.Name("com.apple.screensaver.didstop"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.coveredPlayback == .saverRunning else { return }
                self.beginUncovering("saver didstop")
                self.updatePlayback()
            }
        })
        distributedObservers.append(distributed.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.coveredPlayback != nil else { return }
                self.note("screen unlocked")
                self.endCoveredPlayback()
                self.updatePlayback()
            }
        })
        distributedObservers.append(distributed.addObserver(
            forName: Notification.Name("com.apple.screensaver.didstart"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.note("saver didstart")
                self.coveredTimeout?.cancel()
                self.coveredTimeout = nil
                self.coveredPlayback = .saverRunning
                self.saverHasCoveredDesktop = false
                self.updatePlayback()
            }
        })
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let controller = Unmanaged<WallpaperController>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { controller.powerSourceChanged() }
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            powerSourceLoop = source
        }
        refreshPowerState()
    }

    deinit {
        reconcileWork?.cancel()
        coveredTimeout?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
        workspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        distributedObservers.forEach(DistributedNotificationCenter.default().removeObserver)
        if let powerSourceLoop {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSourceLoop, .commonModes)
            CFRunLoopSourceInvalidate(powerSourceLoop)
        }
    }

    private func refreshPowerState() {
        let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue()
        let source = info.flatMap { IOPSGetProvidingPowerSourceType($0)?.takeUnretainedValue() as String? }
        hasBattery = SnoopyPreferences.hasInternalBattery
        onBattery = source == kIOPSBatteryPowerValue
        lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    private func powerSourceChanged() {
        let before = powerSaving
        refreshPowerState()
        guard powerSaving != before else { return }
        note(powerSaving ? "power saving on" : "power saving off")
        updatePlayback()
    }

    /// The settings window changed something the displays may depend on.
    func preferencesChanged() {
        guard enabled else { return }
        updatePlayback()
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
        note(value ? "saver usage active" : "saver usage ended")
        updatePlayback()
    }

    /// From willstop (or a wake) until a desktop window is uncovered.
    private func beginUncovering(_ reason: String) {
        note(reason)
        coveredPlayback = .uncovering
        coveredTimeout?.cancel()
        // A lock screen left up has no reason to keep the hidden desktop
        // playing; after this the ordinary visibility rules apply again.
        let timeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.note("covered playback timeout")
            self.endCoveredPlayback()
            self.updatePlayback()
        }
        coveredTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 120, execute: timeout)
    }

    private func endCoveredPlayback() {
        coveredPlayback = nil
        saverHasCoveredDesktop = false
        coveredTimeout?.cancel()
        coveredTimeout = nil
    }

    private func note(_ event: String) {
        timeline.append(String(format: "%.3f %@", ProcessInfo.processInfo.systemUptime, event))
        if timeline.count > 40 { timeline.removeFirst(timeline.count - 40) }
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
            "coveredPlayback": coveredPlayback.map { "\($0)" } ?? "",
            "hasBattery": hasBattery,
            "onBattery": onBattery,
            "lowPowerMode": lowPowerMode,
            "powerSaving": powerSaving,
            "timeline": timeline,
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
        lastReportedState = nil
        endCoveredPlayback()
        removeAllSurfaces()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        workspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        workspaceObservers.removeAll()
        distributedObservers.forEach(DistributedNotificationCenter.default().removeObserver)
        distributedObservers.removeAll()
        if let powerSourceLoop {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSourceLoop, .commonModes)
            CFRunLoopSourceInvalidate(powerSourceLoop)
        }
        powerSourceLoop = nil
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
        reconcileWork?.cancel()
        reconcileWork = nil
        guard enabled else { return }
        // Once a desktop window is uncovered after the saver, it is over. A
        // running saver counts only after it has covered the desktop, so a
        // missed willstop cannot leave the desktop muted and always playing.
        let anyVisible = surfaces.values.contains(where: { $0.window.occlusionState.contains(.visible) })
        if coveredPlayback == .saverRunning, !anyVisible { saverHasCoveredDesktop = true }
        if anyVisible, coveredPlayback == .uncovering
            || (coveredPlayback == .saverRunning && saverHasCoveredDesktop) {
            note("desktop uncovered")
            endCoveredPlayback()
        }
        let covered = coveredPlayback != nil
        let allowed = !sleeping && sessionActive && (!screenSaverActive || covered)
        for (id, surface) in surfaces {
            // A display on another desktop (Space) or under a full-screen app
            // keeps playing. Stopping it showed black on every switch back,
            // and a returning Unified Displays member restarts every display.
            let shouldPlay = allowed
            // Only the saver is heard while it, or the lock screen, is up.
            setSoundSuppressed(covered, on: surface.saver)
            setPowerSaving(powerSaving, on: surface.saver)
            if shouldPlay && !surface.playing {
                note("start display \(id)\(covered ? " (covered)" : "")")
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
                    setSoundSuppressed(covered, on: surface.saver)
                    setPowerSaving(powerSaving, on: surface.saver)
                    surface.window.orderFrontRegardless()
                    surface.saver?.startAnimation()
                    surface.playing = true
                    errorTitle = nil
                } catch {
                    surface.window.orderOut(nil)
                    errorTitle = L("壁纸加载失败")
                }
            } else if !shouldPlay && surface.playing {
                note("stop display \(id)")
                surface.saver?.stopAnimation()
                surface.playing = false
            }
        }
        let state = (surfaces.values.filter(\.playing).count, errorTitle, covered, powerSaving)
        if lastReportedState == nil || lastReportedState! != state {
            lastReportedState = state
            onChange?()
        }
    }

    /// An older installed saver may not have the property; KVC would throw.
    private func setSoundSuppressed(_ value: Bool, on saver: ScreenSaverView?) {
        guard let saver, saver.responds(to: NSSelectorFromString("setHostSuppressesSound:")) else { return }
        saver.setValue(value, forKey: "hostSuppressesSound")
    }

    private func setPowerSaving(_ value: Bool, on saver: ScreenSaverView?) {
        guard let saver, saver.responds(to: NSSelectorFromString("setHostPowerSaving:")) else { return }
        if (saver.value(forKey: "hostPowerSaving") as? Bool) != value { saver.setValue(value, forKey: "hostPowerSaving") }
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
