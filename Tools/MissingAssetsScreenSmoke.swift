import AppKit
import Foundation
import ScreenSaver

/// Loads the actual saver in an isolated process and checks its empty state,
/// stop lifecycle, and automatic recovery when a valid pack appears.
@main
enum MissingAssetsScreenSmoke {
    @MainActor
    static func main() throws {
        let env = ProcessInfo.processInfo.environment
        guard CommandLine.arguments.count == 4,
              let bundle = Bundle(path: CommandLine.arguments[1]),
              env["SNOOPY_DISABLE_COMPANION"] == "1",
              env["SNOOPY_DISABLE_SOURCE_ASSETS"] == "1",
              env["SNOOPY_ALLOW_SOURCE_ASSETS"] != "1",
              env["SNOOPY_PREFERENCES_SUITE"]?.hasPrefix("com.dingdangnao.snoopy.test.") == true,
              env["SNOOPY_RUNTIME_ROOT"] != nil,
              env["SNOOPY_WEATHER_CACHE_ROOT"] != nil,
              let root = env["SNOOPY_ASSET_PACK_ROOT"],
              !FileManager.default.fileExists(atPath: root) else {
            throw failure("Requires saver, output directory, valid source pack, and isolated missing-assets environment")
        }
        let output = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        let target = URL(fileURLWithPath: root, isDirectory: true)
        guard target.deletingLastPathComponent().standardizedFileURL == output.standardizedFileURL else {
            throw failure("The test pack must be directly inside the output directory")
        }
        let sourcePack = URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true)
        guard FileManager.default.fileExists(atPath: sourcePack.appendingPathComponent("asset-index.json").path) else {
            throw failure("Recovery source pack is missing")
        }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        try bundle.loadAndReturnError()
        guard let type = bundle.principalClass as? ScreenSaverView.Type else {
            throw failure("Saver entry point missing")
        }
        var report: [[String: Any]] = []
        for (name, size) in [("fullscreen", NSSize(width: 1920, height: 1080)),
                             ("preview", NSSize(width: 320, height: 180)),
                             ("small-preview", NSSize(width: 180, height: 100))] {
            let rect = NSRect(origin: .zero, size: size)
            guard let saver = type.init(frame: rect, isPreview: name != "fullscreen") else {
                throw failure("Saver initialization failed")
            }
            let host = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            host.contentView = saver
            saver.startAnimation()
            for _ in 0..<5 { saver.animateOneFrame() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            saver.layoutSubtreeIfNeeded()
            let state = try diagnostics(saver)
            guard state["assetsAvailable"] as? Bool == false,
                  state["missingAssetsVisible"] as? Bool == true,
                  state["missingAssetsMonitoring"] as? Bool == true,
                  state["advanceScheduled"] as? Bool == false,
                  state["activePlayers"] as? Int == 0,
                  state["displaySyncRole"] as? String == "independent",
                  state["displayLinkActive"] as? Bool == false,
                  saver.subviews.count == 1,
                  // It names the folder AssetPack goes into, never AssetPack itself.
                  let message = labels(in: saver).first(where: {
                      $0.stringValue.contains(target.deletingLastPathComponent().path)
                          && !$0.stringValue.contains(target.path)
                  }),
                  let parent = message.superview,
                  parent.bounds.contains(message.frame),
                  (message.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: message.bounds.width,
                                                          height: CGFloat.greatestFiniteMagnitude)).height ?? 0) <= message.bounds.height,
                  !message.isHidden else {
                throw failure("Empty state schedules playback, obscures the message, or clips its frame")
            }
            if let bitmap = saver.bitmapImageRepForCachingDisplay(in: saver.bounds) {
                saver.cacheDisplay(in: saver.bounds, to: bitmap)
                guard let png = bitmap.representation(using: .png, properties: [:]) else {
                    throw failure("Screenshot encoding failed")
                }
                try png.write(to: output.appendingPathComponent(name + ".png"))
            } else { throw failure("Screenshot capture failed") }
            saver.stopAnimation()
            let stopped = try diagnostics(saver)
            guard stopped["missingAssetsMonitoring"] as? Bool == false,
                  stopped["advanceScheduled"] as? Bool == false else {
                throw failure("Missing-assets polling survived stopAnimation")
            }
            report.append(["size": name, "state": state, "stopped": stopped,
                           "messageFrame": NSStringFromRect(message.frame), "message": message.stringValue])
            host.orderOut(nil)
        }

        let stagedPack = output.appendingPathComponent("Recovery-" + UUID().uuidString, isDirectory: true)
        try stageRecoveryPack(source: sourcePack, destination: stagedPack)
        defer { try? FileManager.default.removeItem(at: stagedPack) }
        guard let recovering = type.init(frame: NSRect(x: 0, y: 0, width: 640, height: 360), isPreview: true) else {
            throw failure("Recovery initialization failed")
        }
        let host = NSWindow(contentRect: recovering.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        host.contentView = recovering
        recovering.startAnimation()
        defer { recovering.stopAnimation(); host.orderOut(nil) }
        try FileManager.default.moveItem(at: stagedPack, to: target)
        defer { try? FileManager.default.removeItem(at: target) }
        let deadline = Date().addingTimeInterval(8)
        var recovered: [String: Any] = [:]
        repeat {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            recovered = try diagnostics(recovering)
            if recovered["assetsAvailable"] as? Bool == true,
               (recovered["activePlayers"] as? Int ?? 0) > 0
                || recovered["displayLinkActive"] as? Bool == true { break }
        } while Date() < deadline
        guard recovered["assetsAvailable"] as? Bool == true,
              recovered["missingAssetsVisible"] as? Bool == false,
              recovered["missingAssetsMonitoring"] as? Bool == false,
              (recovered["activePlayers"] as? Int ?? 0) > 0
                || recovered["displayLinkActive"] as? Bool == true else {
            throw failure("Saver did not recover after a valid asset pack appeared")
        }
        report.append(["recovery": recovered])
        recovering.stopAnimation()
        try FileManager.default.moveItem(at: target, to: stagedPack)
        recovering.startAnimation()
        let removedWhileStopped = try diagnostics(recovering)
        guard removedWhileStopped["assetsAvailable"] as? Bool == false,
              removedWhileStopped["missingAssetsVisible"] as? Bool == true,
              removedWhileStopped["advanceScheduled"] as? Bool == false else {
            throw failure("A pack removed while stopped was hidden by the cached store")
        }
        report.append(["removedWhileStopped": removedWhileStopped])
        recovering.stopAnimation()
        try FileManager.default.moveItem(at: stagedPack, to: target)
        guard let initializedWithPack = type.init(frame: recovering.bounds, isPreview: true),
              try diagnostics(initializedWithPack)["assetsAvailable"] as? Bool == true else {
            throw failure("Initialization did not load the staged asset pack")
        }
        try FileManager.default.moveItem(at: target, to: stagedPack)
        host.contentView = initializedWithPack
        initializedWithPack.startAnimation()
        let removedBeforeStart = try diagnostics(initializedWithPack)
        initializedWithPack.stopAnimation()
        guard removedBeforeStart["assetsAvailable"] as? Bool == false,
              removedBeforeStart["missingAssetsVisible"] as? Bool == true,
              removedBeforeStart["advanceScheduled"] as? Bool == false else {
            throw failure("A pack removed between initialization and start was hidden by the cached store")
        }
        report.append(["removedBeforeStart": removedBeforeStart])
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("report.json"))
        print("Missing assets: full screen and previews render; no playback loop; polling stops; pack recovery succeeds")
    }

    private static func stageRecoveryPack(source: URL, destination: URL) throws {
        let data = try Data(contentsOf: source.appendingPathComponent("asset-index.json"))
        guard var index = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let assets = index["assets"] as? [[String: Any]],
              let asset = assets.filter({ $0["metadataType"] as? String == "activeScene" }).min(by: {
                  func bytes(_ value: [String: Any]) -> Int {
                      (value["media"] as? [[String: Any]] ?? []).reduce(0) { $0 + ($1["bytes"] as? Int ?? 0) }
                  }
                  return bytes($0) < bytes($1)
              }),
              let relativePath = asset["relativePath"] as? String,
              !relativePath.hasPrefix("/"), !relativePath.split(separator: "/").contains("..") else {
            throw failure("Source pack has no standalone active-scene fixture")
        }
        let assetDirectory = destination.appendingPathComponent("SnoopyAssets").appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: assetDirectory.deletingLastPathComponent(), withIntermediateDirectories: true)
        do {
            try FileManager.default.copyItem(at: source.appendingPathComponent("SnoopyAssets").appendingPathComponent(relativePath),
                                             to: assetDirectory)
            index["assets"] = [asset]
            index["assetRoot"] = "SnoopyAssets"
            index.removeValue(forKey: "assetsRoot")
            try JSONSerialization.data(withJSONObject: index).write(to: destination.appendingPathComponent("asset-index.json"))
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    private static func diagnostics(_ saver: ScreenSaverView) throws -> [String: Any] {
        guard let value = saver.value(forKey: "playbackDiagnostics") as? [String: Any] else {
            throw failure("Playback diagnostics missing")
        }
        return value
    }

    private static func labels(in view: NSView) -> [NSTextField] {
        (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(labels)
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "MissingAssetsScreenSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
