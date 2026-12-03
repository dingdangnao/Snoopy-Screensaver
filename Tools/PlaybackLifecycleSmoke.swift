import AppKit
import Darwin
import Foundation
import ScreenSaver

/// Loads the exact built plug-in and proves that repeated stops release its
/// playback resources while the host process remains alive.
@main
enum PlaybackLifecycleSmoke {
    static func main() throws {
        guard CommandLine.arguments.count == 2,
              let bundle = Bundle(path: CommandLine.arguments[1]) else {
            throw failure("usage: PlaybackLifecycleSmoke /path/to/SNOOPY.saver")
        }
        _ = NSApplication.shared
        try bundle.loadAndReturnError()
        let environment = ProcessInfo.processInfo.environment
        let preview = environment["SNOOPY_SMOKE_PREVIEW"] == "1"
        let cycles = environment["SNOOPY_SMOKE_CYCLES"].flatMap(Int.init) ?? 20
        let duration = environment["SNOOPY_SMOKE_CYCLE_SECONDS"].flatMap(Double.init) ?? 3
        let sampleInterval = environment["SNOOPY_SMOKE_SAMPLE_SECONDS"].flatMap(Double.init) ?? 5
        let size = preview ? NSSize(width: 480, height: 270) : NSSize(width: 1280, height: 720)
        guard let saverType = bundle.principalClass as? ScreenSaverView.Type,
              let saver = saverType.init(frame: NSRect(origin: .zero, size: size), isPreview: preview) else {
            throw failure("unable to instantiate ScreenSaverView")
        }
        let hasDiagnostics = saver.responds(to: NSSelectorFromString("playbackDiagnostics"))
        guard hasDiagnostics || environment["SNOOPY_SMOKE_LEGACY_BASELINE"] == "1" else {
            throw failure("bundle must expose playbackDiagnostics")
        }
        let window = NSWindow(contentRect: saver.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = saver
        window.setFrameOrigin(NSPoint(x: -2000, y: 100))
        window.orderFront(nil)
        var measurements: [[String: Any]] = []
        let limit = (preview ? 8 : 32) * 1024 * 1024
        for cycle in 1...max(1, cycles) {
            autoreleasepool { saver.startAnimation() }
            let end = Date().addingTimeInterval(duration)
            var nextSample = Date().addingTimeInterval(sampleInterval)
            var observedPlayback = !hasDiagnostics
            while Date() < end {
                autoreleasepool { RunLoop.main.run(until: min(end, Date().addingTimeInterval(0.25))) }
                let active = diagnostics(saver)
                observedPlayback = observedPlayback || (active["activePlayers"] as? Int ?? 0) > 0
                    || (active["cachedFrames"] as? Int ?? 0) > 0
                guard (active["cachedFrameBytes"] as? Int ?? 0) <= limit,
                      (active["pendingFrameTicks"] as? Int ?? 0) <= 1,
                      (active["pendingDecodes"] as? Int ?? 0) <= (preview ? 2 : 4) else {
                    throw failure("playback budget exceeded: \(active)")
                }
                if Date() >= nextSample {
                    measurements.append(sample(saver, cycle: cycle, state: "playing-sample"))
                    nextSample = Date().addingTimeInterval(sampleInterval)
                }
            }
            guard observedPlayback else { throw failure("cycle \(cycle) never prepared playable media") }
            measurements.append(sample(saver, cycle: cycle, state: "playing"))
            autoreleasepool { saver.stopAnimation() }
            let deadline = Date().addingTimeInterval(3)
            repeat {
                autoreleasepool { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            } while (diagnostics(saver)["decodeOperations"] as? Int ?? 0) > 0 && Date() < deadline
            let stopped = diagnostics(saver)
            for key in hasDiagnostics ? ["activePlayers", "cachedFrameBytes", "cachedFrames", "pendingDecodes",
                        "decodeOperations", "pendingFrameTicks"] : [] {
                guard (stopped[key] as? Int) == 0 else { throw failure("stop retained \(key): \(stopped)") }
            }
            for key in hasDiagnostics ? ["displayLinkActive", "advanceScheduled", "watchdogScheduled", "preparationScheduled"] : [] {
                guard (stopped[key] as? Bool) == false else { throw failure("stop retained \(key)") }
            }
            measurements.append(sample(saver, cycle: cycle, state: "stopped"))
        }
        let data = try JSONSerialization.data(withJSONObject: measurements, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    }

    private static func diagnostics(_ saver: ScreenSaverView) -> [String: Any] {
        guard saver.responds(to: NSSelectorFromString("playbackDiagnostics")) else { return [:] }
        return saver.value(forKey: "playbackDiagnostics") as? [String: Any] ?? [:]
    }

    private static func sample(_ saver: ScreenSaverView, cycle: Int, state: String) -> [String: Any] {
        var value = diagnostics(saver)
        value["cycle"] = cycle
        value["state"] = state
        value["systemUptime"] = ProcessInfo.processInfo.systemUptime
        var cpuTime = timespec()
        if clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &cpuTime) == 0 {
            value["cpuTimeSeconds"] = Double(cpuTime.tv_sec) + Double(cpuTime.tv_nsec) / 1_000_000_000
        }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        if status == KERN_SUCCESS { value["physicalFootprintBytes"] = info.phys_footprint }
        return value
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "PlaybackLifecycleSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
