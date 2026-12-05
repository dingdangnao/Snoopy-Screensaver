import AppKit
import ScreenSaver
import CryptoKit

/// A local renderer and a read-only saver mirror sharing real media, with
/// isolated preferences/runtime. Does not change system wallpaper or lock state.
@main
enum LiveMirrorSmoke {
    static func require(_ value: @autoclosure () -> Bool, _ message: String) {
        guard value() else { fatalError(message) }
        print("PASS: \(message)"); fflush(stdout)
    }
    static func pump(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    static func main() throws {
        let env = ProcessInfo.processInfo.environment
        guard CommandLine.arguments.count == 2,
              let suite = env["SNOOPY_PREFERENCES_SUITE"], suite.hasPrefix("com.dingdangnao.snoopy.test."),
              let root = env["SNOOPY_RUNTIME_ROOT"], root.hasPrefix("/tmp/"),
              env["SNOOPY_DISABLE_COMPANION"] == "1", let defaults = UserDefaults(suiteName: suite),
              let bundle = Bundle(path: CommandLine.arguments[1]) else { fatalError("isolated environment required") }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        defaults.set(false, forKey: "SnoopyUnifiedDisplaysEnabled")
        defaults.set(false, forKey: "SnoopyWeatherEnabled")
        defaults.set(false, forKey: "SnoopyLiveContinuityEnabled")
        defaults.set(true, forKey: "SnoopyWallpaperEnabled")
        defaults.synchronize()
        defer { defaults.removePersistentDomain(forName: suite) }
        try bundle.loadAndReturnError()
        guard let type = bundle.principalClass as? ScreenSaverView.Type,
              let desktop = type.init(frame: NSRect(x: 0, y: 0, width: 640, height: 360), isPreview: false)
        else { fatalError("no renderer") }
        let desktopWindow = NSWindow(contentRect: desktop.frame, styleMask: [.titled], backing: .buffered, defer: false)
        desktopWindow.contentView = desktop
        desktopWindow.title = "Snoopy live timeline test"
        desktopWindow.orderFront(nil)
        desktop.startAnimation()
        desktop.setValue(true, forKey: "hostPaused")
        require(desktop.value(forKey: "hostPaused") as? Bool == false,
                "startup pause waits until drawable content exists")
        defer { desktop.stopAnimation(); desktopWindow.orderOut(nil) }
        var hashes = Set<String>(), assets = Set<String>(), frames = 0
        let directory = URL(fileURLWithPath: root).appendingPathComponent("LiveMirror")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var displayID: UInt32?
        let observer = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.dingdangnao.snoopy.liveMirror.request"), object: nil, queue: .main
        ) { note in displayID = (note.object as? String).flatMap(UInt32.init) }
        defer { DistributedNotificationCenter.default().removeObserver(observer) }
        let timer = Timer(timeInterval: 1.0 / 24, repeats: true) { _ in
            guard let data = desktop.value(forKey: "liveMirrorFrame") as? Data else { return }
            frames += 1
            if let state = desktop.value(forKey: "playbackDiagnostics") as? [String: Any],
               let asset = state["currentAssetID"] as? String, !asset.isEmpty { assets.insert(asset) }
            hashes.insert(SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
            if frames == 12 { try? data.write(to: URL(fileURLWithPath: root).appendingPathComponent("sample.jpg")) }
            if frames % 24 == 0 { try? data.write(to: URL(fileURLWithPath: root).appendingPathComponent("latest.jpg")) }
            if let displayID { try? data.write(to: directory.appendingPathComponent("\(displayID).jpg"), options: .atomic) }
        }
        RunLoop.main.add(timer, forMode: .common)
        defer { timer.invalidate(); desktop.perform(NSSelectorFromString("endLiveMirrorCapture")) }
        pump(8)
        print("initial frames:", frames, "different:", hashes.count,
              "state:", desktop.value(forKey: "playbackDiagnostics") ?? ""); fflush(stdout)
        require(frames > 10, "real video layers produce decoded frames")
        require(hashes.count > 5, "captured frames continue animating")
        desktop.setValue(true, forKey: "hostPaused")
        pump(0.2)
        let pausedState = desktop.value(forKey: "playbackDiagnostics") as? [String: Any] ?? [:]
        let pausedTime = pausedState["playerTime"] as? Double ?? 0
        pump(2)
        let heldState = desktop.value(forKey: "playbackDiagnostics") as? [String: Any] ?? [:]
        require(heldState["paused"] as? Bool == true, "host pause remains active")
        require(abs((heldState["playerTime"] as? Double ?? 0) - pausedTime) < 0.1, "video timeline freezes while working")
        desktop.setValue(false, forKey: "hostPaused")
        pump(2)
        let resumedState = desktop.value(forKey: "playbackDiagnostics") as? [String: Any] ?? [:]
        require(resumedState["paused"] as? Bool == false, "desktop timeline resumes")
        defaults.set("dark", forKey: "SnoopyNightAppearance")
        defaults.synchronize()
        desktop.perform(NSSelectorFromString("refreshWallpaperAppearance"))
        pump(0.2)
        let before = desktop.value(forKey: "playbackDiagnostics") as? [String: Any] ?? [:]
        defaults.set(true, forKey: "SnoopyLiveContinuityEnabled")
        defaults.synchronize()
        guard let mirror = type.init(frame: desktop.frame, isPreview: false) else { fatalError("no mirror") }
        let mirrorWindow = NSWindow(contentRect: mirror.frame, styleMask: [.titled], backing: .buffered, defer: false)
        mirrorWindow.contentView = mirror
        mirrorWindow.title = "Snoopy continuous screen saver test"
        mirrorWindow.orderFront(nil)
        mirror.startAnimation()
        defer { mirror.stopAnimation(); mirrorWindow.orderOut(nil) }
        pump(15)
        desktop.perform(NSSelectorFromString("advanceToNextScene"))
        pump(30)
        var info = mirror.value(forKey: "playbackDiagnostics") as? [String: Any] ?? [:]
        require(info["liveMirror"] as? Bool == true, "screen saver uses the existing live timeline")
        require((info["liveMirrorFrames"] as? Int ?? 0) > 100, "screen saver displays the continuous stream across scene boundaries")
        require(assets.count > 1, "live stream includes an authored scene transition")
        require(displayID != nil, "screen saver sends distributed frame requests")
        require(info["activePlayers"] as? Int == 0, "mirror starts no second video timeline")
        let after = desktop.value(forKey: "playbackDiagnostics") as? [String: Any] ?? [:]
        require(after["stopped"] as? Bool == false, "desktop renderer continues under the screen saver")
        print("timeline before:", before["currentAssetID"] ?? "", "after:", after["currentAssetID"] ?? "")
        mirror.stopAnimation()
        let exitCount = frames
        pump(1)
        // A resting base pose can legitimately have identical consecutive
        // images; require continuing decoded frames, not changing image hashes.
        require(frames > exitCount, "desktop keeps producing live frames after saver dismissal")
        // Broken transport must return to normal playback rather than freezing.
        timer.invalidate()
        desktop.perform(NSSelectorFromString("endLiveMirrorCapture"))
        mirror.startAnimation()
        pump(5)
        info = mirror.value(forKey: "playbackDiagnostics") as? [String: Any] ?? [:]
        require(info["liveMirror"] as? Bool == false, "stale frames fall back to the normal saver")
        print("frames:", frames, "different frames:", hashes.count)
    }
}
