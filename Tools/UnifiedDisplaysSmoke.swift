import AppKit
import Foundation
import ScreenSaver

/// Exercises the actual saver bundle in two visible, differently sized hosts.
/// The caller must supply isolated preferences/runtime roots and disable the
/// companion. Optional SNOOPY_TEST_* timing overrides are passed to the bundle.
@main
enum UnifiedDisplaysSmoke {
    static func main() throws {
        let environment = ProcessInfo.processInfo.environment
        guard CommandLine.arguments.count == 3,
              let suite = environment["SNOOPY_PREFERENCES_SUITE"], !suite.isEmpty,
              suite != "com.dingdangnao.snoopy.shared",
              let runtimeRoot = environment["SNOOPY_RUNTIME_ROOT"], !runtimeRoot.isEmpty,
              environment["SNOOPY_DISABLE_COMPANION"] == "1",
              let defaults = UserDefaults(suiteName: suite),
              let bundle = Bundle(path: CommandLine.arguments[1]) else {
            throw failure("usage: SNOOPY_PREFERENCES_SUITE=<isolated-suite> "
                + "SNOOPY_RUNTIME_ROOT=<isolated-directory> SNOOPY_DISABLE_COMPANION=1 "
                + "UnifiedDisplaysSmoke /path/to/Snoopy.saver /path/to/output-directory")
        }
        let application = NSApplication.shared
        application.setActivationPolicy(.regular)
        try bundle.loadAndReturnError()
        guard let saverType = bundle.principalClass as? ScreenSaverView.Type else {
            throw failure("bundle does not contain a ScreenSaverView principal class")
        }
        let output = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let originalSetting = defaults.object(forKey: "SnoopyUnifiedDisplaysEnabled")
        let harness = Harness(saverType: saverType, defaults: defaults, output: output)
        defer {
            harness.close()
            if let originalSetting {
                defaults.set(originalSetting, forKey: "SnoopyUnifiedDisplaysEnabled")
            } else {
                defaults.removeObject(forKey: "SnoopyUnifiedDisplaysEnabled")
            }
            defaults.synchronize()
        }
        do {
            try harness.run()
            try harness.writeReport(status: "passed")
            print("unified displays smoke OK: \(output.path)")
        } catch {
            try? harness.writeReport(status: "failed", error: error.localizedDescription)
            throw error
        }
    }

    private final class Harness {
        let saverType: ScreenSaverView.Type
        let defaults: UserDefaults
        let output: URL
        var views: [ScreenSaverView] = []
        var windows: [NSWindow] = []
        var observations: [[String: Any]] = []
        var captures: [String] = []
        let beganAt = ProcessInfo.processInfo.systemUptime
        let timeout = ProcessInfo.processInfo.environment["SNOOPY_SMOKE_SYNC_TIMEOUT"]
            .flatMap(Double.init) ?? 90

        init(saverType: ScreenSaverView.Type, defaults: UserDefaults, output: URL) {
            self.saverType = saverType
            self.defaults = defaults
            self.output = output
        }

        func run() throws {
            setUnified(true)
            try addView(size: NSSize(width: 640, height: 360), title: "Snoopy · Display 1")
            views[0].startAnimation()
            try wait("initial-active") { values in
                self.isPlaying(values[0]) && self.string(values[0], "idleSceneID").isEmpty
                    && self.string(values[0], "displaySyncRole") == "leader"
                    && !self.string(values[0], "displaySyncRevision").isEmpty
            }

            // A display connected to a running session joins at the next
            // scene; the first display keeps playing what it shows.
            try wait("session-established", stableFor: 5.5) { values in
                self.isPlaying(values[0]) && self.string(values[0], "displaySyncRole") == "leader"
            }
            let session = string(values()[0], "displaySessionID")
            let activeAsset = string(values()[0], "currentAssetID")
            try addView(size: NSSize(width: 480, height: 360), title: "Snoopy · Display 2")
            views[1].startAnimation()
            // Connected during an ActiveScene movie, it starts that movie
            // where the first display is.
            try wait("late-join-running-movie", stableFor: 1) { values in
                self.matching(values) && self.string(values[0], "currentAssetID") == activeAsset
                    && self.movieOffset(values) < 0.1
            }
            print(String(format: "movie offset %.3f s", movieOffset(values())))
            try capture("01-joined-movie")
            try requireSession(session, on: 0)
            try wait("shared-idle") { values in
                let idleID = self.string(values[0], "idleSceneID")
                return self.matching(values) && !idleID.isEmpty
                    && self.string(values[0], "currentAssetID").hasPrefix(idleID + "+")
            }
            try capture("02-idle")
            try observeSynchronization(for: 5)

            guard let leader = values().firstIndex(where: { string($0, "displaySyncRole") == "leader" }) else {
                throw failure("no leader after shared idle")
            }
            let follower = 1 - leader
            views[follower].stopAnimation()
            try wait("follower-stopped", stableFor: 0.25) { values in
                (values[follower]["stopped"] as? Bool) == true && self.isPlaying(values[leader])
            }
            // Reconnected during a composited character, it starts that
            // character where the leader has it.
            let rejoinAsset = string(values()[leader], "currentAssetID")
            let rejoinBegan = Date()
            views[follower].startAnimation()
            try wait("follower-restarted") { self.matching($0) }
            print(String(format: "rejoined after %.2f s, same character %@, movie offset %.3f s",
                         Date().timeIntervalSince(rejoinBegan),
                         string(values()[leader], "currentAssetID") == rejoinAsset ? "yes" : "no",
                         movieOffset(values())))
            try wait("rejoined-layers-settle", stableFor: 1) { self.matching($0) }
            let layers = values()
            print("background", layers.map { $0["backgroundTime"] ?? "" },
                  "visitor", layers.map { "\(self.string($0, "visitorID")) \($0["visitorTime"] ?? "")" })
            try capture("03-follower-restarted")
            try requireSession(session, on: leader)

            views[leader].stopAnimation()
            try wait("leader-failover") { values in
                (values[leader]["stopped"] as? Bool) == true
                    && self.string(values[follower], "displaySyncRole") == "leader"
                    && self.isPlaying(values[follower])
            }
            let revisionAfterFailover = string(values()[follower], "displaySyncRevision")
            try wait("survivor-advances") { values in
                self.string(values[follower], "displaySyncRole") == "leader"
                    && self.isPlaying(values[follower])
                    && self.string(values[follower], "displaySyncRevision") != revisionAfterFailover
            }
            try requireSession(session, on: follower)
            views[leader].startAnimation()
            try wait("former-leader-rejoined") { self.matching($0) }
            try capture("04-failover-rejoined")
            try requireSession(session, on: follower)

            setUnified(false)
            try wait("unification-disabled") { values in
                values.allSatisfy {
                    ($0["unifiedDisplaysEnabled"] as? Bool) == false
                        && self.string($0, "displaySyncRole") == "independent"
                        && self.isPlaying($0)
                }
            }
            try capture("05-independent")
        }

        func movieOffset(_ values: [[String: Any]]) -> Double {
            let times = values.map { $0["movieTime"] as? Double ?? -1 }
            guard times.count == 2, times.allSatisfy({ $0 >= 0 }) else { return .infinity }
            return abs(times[0] - times[1])
        }

        /// Joining, leaving and failover must not restart the running session.
        func requireSession(_ session: String, on index: Int) throws {
            let current = string(values()[index], "displaySessionID")
            guard !session.isEmpty, current == session else {
                throw failure("display \(index + 1) restarted the session: \(session) -> \(current)")
            }
        }

        func setUnified(_ enabled: Bool) {
            defaults.set(enabled, forKey: "SnoopyUnifiedDisplaysEnabled")
            defaults.synchronize()
        }

        func addView(size: NSSize, title: String) throws {
            guard let view = saverType.init(frame: NSRect(origin: .zero, size: size), isPreview: false),
                  view.responds(to: NSSelectorFromString("playbackDiagnostics")) else {
                throw failure("unable to instantiate saver with playbackDiagnostics")
            }
            let diagnostic = view.value(forKey: "playbackDiagnostics") as? [String: Any] ?? [:]
            let requiredKeys = ["unifiedDisplaysEnabled", "displaySyncRole", "displaySyncRevision",
                                "currentAssetID", "idleSceneID", "paletteID"]
            guard requiredKeys.allSatisfy({ diagnostic[$0] != nil }) else {
                throw failure("bundle is missing unified display diagnostics: \(requiredKeys.filter { diagnostic[$0] == nil })")
            }
            let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.title = title
            window.contentView = view
            window.isReleasedWhenClosed = false
            let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
            window.setFrameTopLeftPoint(NSPoint(x: screen.minX + 24 + CGFloat(windows.count) * 660,
                                                y: screen.maxY - 40))
            window.orderFrontRegardless()
            views.append(view)
            windows.append(window)
            NSApplication.shared.activate(ignoringOtherApps: true)
        }

        func values() -> [[String: Any]] {
            views.map { $0.value(forKey: "playbackDiagnostics") as? [String: Any] ?? [:] }
        }

        func string(_ value: [String: Any], _ key: String) -> String { value[key] as? String ?? "" }

        func isPlaying(_ value: [String: Any]) -> Bool {
            (value["stopped"] as? Bool) == false && !string(value, "currentAssetID").isEmpty
                && ((value["activePlayers"] as? Int ?? 0) > 0 || (value["cachedFrames"] as? Int ?? 0) > 0)
        }

        func matching(_ values: [[String: Any]]) -> Bool {
            guard values.count == 2, values.allSatisfy(isPlaying),
                  values.allSatisfy({ ($0["unifiedDisplaysEnabled"] as? Bool) == true }),
                  Set(values.map { string($0, "displaySyncRole") }) == Set(["leader", "follower"]),
                  !string(values[0], "displaySyncRevision").isEmpty else { return false }
            return ["displaySyncRevision", "displaySessionID", "currentAssetID", "idleSceneID", "paletteID"].allSatisfy {
                string(values[0], $0) == string(values[1], $0)
            }
        }

        /// Require a sustained match so asynchronous transition preparation has
        /// settled; keep all polls as evidence if a lifecycle step times out.
        func wait(_ phase: String, stableFor: TimeInterval = 0.45,
                  condition: ([[String: Any]]) -> Bool) throws {
            let deadline = Date().addingTimeInterval(timeout)
            var matchedSince: Date?
            while Date() < deadline {
                autoreleasepool { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
                let current = values()
                observations.append(["phase": phase, "elapsedSeconds": ProcessInfo.processInfo.systemUptime - beganAt,
                                     "views": current])
                if condition(current) {
                    if matchedSince == nil { matchedSince = Date() }
                    if Date().timeIntervalSince(matchedSince!) >= stableFor {
                        print("verified \(phase)")
                        fflush(stdout)
                        return
                    }
                } else {
                    matchedSince = nil
                }
            }
            throw failure("timed out verifying \(phase): \(values())")
        }

        func observeSynchronization(for duration: TimeInterval) throws {
            let deadline = Date().addingTimeInterval(duration)
            var mismatchBeganAt: Date?
            while Date() < deadline {
                autoreleasepool { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
                let current = values()
                observations.append(["phase": "continuous-synchronization",
                                     "elapsedSeconds": ProcessInfo.processInfo.systemUptime - beganAt,
                                     "views": current])
                if matching(current) {
                    mismatchBeganAt = nil
                } else {
                    if mismatchBeganAt == nil { mismatchBeganAt = Date() }
                    if Date().timeIntervalSince(mismatchBeganAt!) > 0.85 {
                        throw failure("displays diverged for more than transition tolerance: \(current)")
                    }
                }
            }
            print("verified continuous-synchronization")
            fflush(stdout)
        }

        func capture(_ name: String) throws {
            // Window captures include AVPlayer-backed surfaces, unlike AppKit's
            // cacheDisplay snapshots, which can omit video layer contents.
            var pendingCaptures: [(Process, URL)] = []
            for (index, window) in windows.enumerated() {
                let file = output.appendingPathComponent("\(name)-display-\(index + 1).png")
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                process.arguments = ["-x", "-o", "-l", String(window.windowNumber), file.path]
                try process.run()
                pendingCaptures.append((process, file))
            }
            // Capture both windows together and keep preparation callbacks
            // moving; blocking the main run loop can freeze only one display
            // at a transition boundary and create misleading visual evidence.
            while pendingCaptures.contains(where: { $0.0.isRunning }) {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            var images: [NSImage] = []
            for (process, file) in pendingCaptures {
                guard process.terminationStatus == 0, let image = NSImage(contentsOf: file) else {
                    throw failure("unable to capture \(file.lastPathComponent)")
                }
                images.append(image)
            }
            let spacing: CGFloat = 16
            let size = NSSize(width: images.reduce(spacing) { $0 + $1.size.width + spacing },
                              height: (images.map(\.size.height).max() ?? 0) + 2 * spacing)
            let combined = NSImage(size: size)
            combined.lockFocus()
            NSColor.darkGray.setFill()
            NSRect(origin: .zero, size: size).fill()
            var x = spacing
            for image in images {
                image.draw(in: NSRect(x: x, y: size.height - spacing - image.size.height,
                                     width: image.size.width, height: image.size.height))
                x += image.size.width + spacing
            }
            combined.unlockFocus()
            guard let tiff = combined.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff),
                  let png = bitmap.representation(using: .png, properties: [:]) else {
                throw failure("unable to encode combined display capture")
            }
            let name = "\(name).png"
            try png.write(to: output.appendingPathComponent(name))
            captures.append(name)
        }

        func writeReport(status: String, error: String? = nil) throws {
            var report: [String: Any] = ["status": status, "bundle": CommandLine.arguments[1],
                                          "captures": captures, "observations": observations]
            if let error { report["error"] = error }
            let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: output.appendingPathComponent("diagnostics.json"))
        }

        func close() {
            views.forEach { $0.stopAnimation() }
            windows.forEach { $0.orderOut(nil) }
        }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "UnifiedDisplaysSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
