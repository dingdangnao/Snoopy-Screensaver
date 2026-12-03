import AppKit
import Foundation
import ScreenSaver

/// Executed from a signed sandboxed test app, once per simulated saver host.
/// The runner creates a unique external preference domain; this process writes
/// a deliberately different container preference to reproduce Apple's host.
@main
enum SandboxUnifiedDisplaysSmoke {
    @MainActor
    static func main() throws {
        let args = CommandLine.arguments
        guard args.count >= 6, args[1].hasPrefix("com.dingdangnao.snoopy.test.sandbox.") else { exit(2) }
        let suite = args[1], preferred = URL(fileURLWithPath: args[2]), group = args[3]
        let duration = Double(args[4])!, index = Int(args[5])!
        setenv("SNOOPY_PREFERENCES_SUITE", suite, 1)
        setenv("SNOOPY_DISABLE_COMPANION", "1", 1)
        setenv("SNOOPY_RUNTIME_ROOT", preferred.path, 1)
        setenv("SNOOPY_DISABLE_SOURCE_ASSETS", "1", 1)
        setenv("SNOOPY_WEATHER_CACHE_ROOT", FileManager.default.temporaryDirectory.appendingPathComponent(group).path, 1)
        let defaults = SnoopyPreferences.defaults
        defaults.set(false, forKey: SnoopyPreferences.unifiedDisplaysEnabledKey)
        defaults.set(false, forKey: SnoopyPreferences.weatherEnabledKey)
        defaults.synchronize()
        defer { defaults.removePersistentDomain(forName: suite); defaults.synchronize() }
        var forbiddenWritable = true
        do { try Data().write(to: preferred.appendingPathComponent("must-not-write-\(index)")) }
        catch { forbiddenWritable = false }
        emit(["kind": "environment", "pid": getpid(), "container": ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] ?? "",
              "externalWritable": forbiddenWritable, "containerSetting": defaults.bool(forKey: SnoopyPreferences.unifiedDisplaysEnabledKey),
              "effectiveSetting": SnoopyPreferences.unifiedDisplaysEnabled])
        if args.count == 7 {
            try render(bundleURL: URL(fileURLWithPath: args[6]), duration: duration, index: index)
        } else {
            try coordinate(preferred: preferred, group: group, duration: duration)
        }
    }

    static func emit(_ value: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data([0x0A]))
        }
    }

    static func coordinate(preferred: URL, group: String, duration: TimeInterval) throws {
        let directory = SharedDisplayCoordinator.playbackDirectory(preferred: preferred)
        let coordinator = try SharedDisplayCoordinator(directory: directory, group: group)
        defer { coordinator.stop() }
        let start = Date(), deadline = start.addingTimeInterval(duration)
        var sequence = 0, publishedAt = Date.distantPast, lastSetting: Bool?
        while Date() < deadline {
            let enabled = SnoopyPreferences.unifiedDisplaysEnabled
            if enabled != lastSetting {
                emit(["kind": "setting", "enabled": enabled, "pid": getpid()])
                lastSetting = enabled
            }
            if let update = try coordinator.poll() {
                if let data = update.payload {
                    emit(["kind": "snapshot", "role": "follower", "revision": update.revision,
                          "payload": String(decoding: data, as: UTF8.self), "pid": getpid()])
                }
                if update.restartRequested { publishedAt = .distantPast }
            }
            if coordinator.isLeader && Date().timeIntervalSince(publishedAt) > 0.2 {
                let payload = "\(getpid()):\(sequence)"
                let revision = try coordinator.publish(Data(payload.utf8))
                emit(["kind": "snapshot", "role": "leader", "revision": revision,
                      "payload": payload, "pid": getpid(), "directory": directory.path])
                sequence += 1
                publishedAt = Date()
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    @MainActor
    static func render(bundleURL: URL, duration: TimeInterval, index: Int) throws {
        setenv("SNOOPY_TEST_ACTIVE_END_SECONDS", "3", 1)
        setenv("SNOOPY_TEST_SEGMENT_SECONDS", "2", 1)
        setenv("SNOOPY_TEST_COMPOSITE_LOOPS", "2", 1)
        setenv("SNOOPY_TEST_IDLE_ROTATION_COUNT", "5", 1)
        setenv("SNOOPY_TEST_IDLE_ROTATION_SECONDS", "12", 1)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        guard let bundle = Bundle(url: bundleURL) else { throw CocoaError(.fileNoSuchFile) }
        try bundle.loadAndReturnError()
        guard let type = bundle.principalClass as? ScreenSaverView.Type,
              let view = type.init(frame: NSRect(x: 0, y: 0, width: 560, height: 315), isPreview: false),
              let preview = type.init(frame: NSRect(x: 0, y: 0, width: 160, height: 90), isPreview: true) else {
            throw CocoaError(.coderReadCorrupt)
        }
        let previewState = preview.value(forKey: "playbackDiagnostics") as? [String: Any] ?? [:]
        emit(["kind": "preview", "unified": previewState["unifiedDisplaysEnabled"] ?? true,
              "role": previewState["displaySyncRole"] ?? "missing"])
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "SNOOPY 沙盒屏保 \(index + 1)"
        window.contentView = view
        let screen = NSScreen.screens[min(index, NSScreen.screens.count - 1)].visibleFrame
        window.setFrameTopLeftPoint(NSPoint(x: screen.minX + 30 + (NSScreen.screens.count == 1 ? CGFloat(index) * 580 : 0), y: screen.maxY - 50))
        window.orderFrontRegardless()
        view.startAnimation()
        defer { view.stopAnimation(); window.close() }
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            autoreleasepool { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
            let state = view.value(forKey: "playbackDiagnostics") as? [String: Any] ?? [:]
            emit(["kind": "render", "time": Date().timeIntervalSince1970, "pid": getpid(),
                  "windowNumber": window.windowNumber, "state": state])
        }
    }
}
