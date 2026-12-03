import AppKit
import Foundation

/// Uses the same desktop windows as the companion. The caller supplies an
/// isolated settings/runtime environment and an exact saver bundle to test.
@main
enum DesktopPlaybackSmoke {
    @MainActor
    static func main() throws {
        let env = ProcessInfo.processInfo.environment
        guard CommandLine.arguments.count == 2,
              env["SNOOPY_SAVER_BUNDLE"] != nil,
              env["SNOOPY_PREFERENCES_SUITE"]?.hasPrefix("com.dingdangnao.snoopy.test.") == true,
              env["SNOOPY_RUNTIME_ROOT"] != nil, env["SNOOPY_WEATHER_CACHE_ROOT"] != nil,
              env["SNOOPY_DISABLE_COMPANION"] == "1" else {
            throw NSError(domain: "DesktopPlaybackSmoke", code: 1)
        }
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = WallpaperController()
        controller.setEnabled(true)
        defer { controller.stop() }
        let duration = env["SNOOPY_CAPTURE_SECONDS"].flatMap(Double.init) ?? 25
        let beganAt = ProcessInfo.processInfo.systemUptime
        var records: [[String: Any]] = []
        var recorder: Process?
        while ProcessInfo.processInfo.systemUptime - beganAt < duration + 1 {
            autoreleasepool {
                let until = Date().addingTimeInterval(1.0 / 60)
                while Date() < until {
                    if let event = app.nextEvent(matching: .any, until: until, inMode: .default, dequeue: true) {
                        app.sendEvent(event)
                    }
                    app.updateWindows()
                }
                let snapshot = controller.diagnostics()
                records.append(["elapsed": ProcessInfo.processInfo.systemUptime - beganAt, "state": snapshot])
                if recorder == nil,
                   let windows = snapshot["windows"] as? [[String: Any]],
                   let window = windows.first(where: { $0["playing"] as? Bool == true }),
                   let id = window["windowNumber"] as? Int {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    process.arguments = ["-x", "-o", "-v", "-V", String(duration), "-l", String(id),
                                         output.appendingPathComponent("playback.mov").path]
                    process.standardError = FileHandle.nullDevice
                    do { try process.run(); recorder = process }
                    catch { print("capture failed: \(error)") }
                }
            }
        }
        while recorder?.isRunning == true { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        controller.stop()
        let final = controller.diagnostics()
        let report: [String: Any] = ["observations": records, "stopped": final,
                                   "recordingExit": recorder?.terminationStatus ?? -1]
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("diagnostics.json"))
        guard recorder?.terminationStatus == 0,
              FileManager.default.fileExists(atPath: output.appendingPathComponent("playback.mov").path),
              final["windowCount"] as? Int == 0 else {
            throw NSError(domain: "DesktopPlaybackSmoke", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "desktop capture or teardown failed"])
        }
        var started = Set<UInt32>()
        for record in records {
            guard let state = record["state"] as? [String: Any],
                  let windows = state["windows"] as? [[String: Any]] else { continue }
            for window in windows {
                guard let id = window["displayID"] as? UInt32 else { continue }
                if window["playing"] as? Bool == true { started.insert(id) }
                else if started.contains(id) {
                    throw NSError(domain: "DesktopPlaybackSmoke", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: "desktop playback unexpectedly stopped during capture"])
                }
            }
        }
        print("desktop recording: \(output.path)")
    }
}
