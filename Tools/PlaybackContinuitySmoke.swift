import AppKit
import Foundation
import ScreenSaver

/// Records only its own saver window, including AVPlayer-backed layers, while
/// recording the logical playback state at 60 Hz. Use an isolated preference
/// suite, runtime root, and weather cache so no personal settings are changed.
@main
enum PlaybackContinuitySmoke {
    static func main() throws {
        let env = ProcessInfo.processInfo.environment
        guard CommandLine.arguments.count == 3,
              let suite = env["SNOOPY_PREFERENCES_SUITE"], suite.hasPrefix("com.dingdangnao.snoopy.test."),
              env["SNOOPY_DISABLE_COMPANION"] == "1",
              env["SNOOPY_RUNTIME_ROOT"] != nil, env["SNOOPY_WEATHER_CACHE_ROOT"] != nil,
              let defaults = UserDefaults(suiteName: suite),
              let bundle = Bundle(path: CommandLine.arguments[1]) else {
            throw failure("usage: isolated SNOOPY_* environment PlaybackContinuitySmoke /path/to/SNOOPY.saver /path/to/output")
        }
        let output = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        defaults.set(false, forKey: "SnoopyUnifiedDisplaysEnabled")
        defaults.set(false, forKey: "SnoopyWeatherEnabled")
        defaults.synchronize()
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        try bundle.loadAndReturnError()
        guard let saverType = bundle.principalClass as? ScreenSaverView.Type,
              let view = saverType.init(frame: NSRect(x: 0, y: 0, width: 800, height: 450), isPreview: false),
              view.responds(to: NSSelectorFromString("playbackDiagnostics")) else {
            throw failure("bundle missing saver view or diagnostics")
        }
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "SNOOPY Playback Continuity"
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        let duration = env["SNOOPY_CAPTURE_SECONDS"].flatMap(Double.init) ?? 30
        let recorder = Process()
        recorder.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        recorder.arguments = ["-x", "-o", "-v", "-V", String(duration), "-l", String(window.windowNumber),
                              output.appendingPathComponent("playback.mov").path]
        let errorPipe = Pipe()
        recorder.standardError = errorPipe
        try recorder.run()
        let beganAt = ProcessInfo.processInfo.systemUptime
        var observations: [[String: Any]] = []
        var started = false
        var previousAsset = ""
        defer {
            view.stopAnimation()
            window.orderOut(nil)
            if recorder.isRunning { recorder.terminate() }
        }
        while recorder.isRunning, ProcessInfo.processInfo.systemUptime - beganAt < duration + 15 {
            autoreleasepool {
                pumpEvents(until: Date().addingTimeInterval(1.0 / 60))
                let elapsed = ProcessInfo.processInfo.systemUptime - beganAt
                if !started && elapsed >= 0.5 {
                    started = true
                    view.startAnimation()
                }
                let diagnostics = view.value(forKey: "playbackDiagnostics") as? [String: Any] ?? [:]
                observations.append(["elapsedSeconds": elapsed, "state": diagnostics])
                if let asset = diagnostics["currentAssetID"] as? String, asset != previousAsset {
                    print(String(format: "%.3f %@", elapsed, asset))
                    fflush(stdout)
                    previousAsset = asset
                }
            }
        }
        if recorder.isRunning { recorder.terminate(); recorder.waitUntilExit() }
        let report: [String: Any] = ["bundle": bundle.bundlePath, "windowID": window.windowNumber,
                                    "captureExitCode": recorder.terminationStatus,
                                    "observations": observations]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("diagnostics.json"))
        let errors = errorPipe.fileHandleForReading.readDataToEndOfFile()
        if !errors.isEmpty { try errors.write(to: output.appendingPathComponent("capture.log")) }
        guard recorder.terminationStatus == 0,
              FileManager.default.fileExists(atPath: output.appendingPathComponent("playback.mov").path) else {
            throw failure("window recording failed; see capture.log")
        }
        print("playback recording saved: \(output.path)")
    }

    private static func pumpEvents(until deadline: Date) {
        while Date() < deadline {
            if let event = NSApp.nextEvent(matching: .any, until: deadline, inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            NSApp.updateWindows()
        }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "PlaybackContinuitySmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
