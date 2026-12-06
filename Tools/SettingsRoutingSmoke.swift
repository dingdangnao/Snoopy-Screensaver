import AppKit
import Foundation
import ScreenSaver

/// Calls the public ScreenSaver entry point from a separate host process.
@main
enum SettingsRoutingSmoke {
    static func main() throws {
        guard CommandLine.arguments.count == 4,
              let bundle = Bundle(path: CommandLine.arguments[1]) else {
            throw failure("usage: SettingsRoutingSmoke saver-path runtime-status-path output.json")
        }
        _ = NSApplication.shared
        try bundle.loadAndReturnError()
        guard let type = bundle.principalClass as? ScreenSaverView.Type,
              let saver = type.init(frame: NSRect(x: 0, y: 0, width: 320, height: 180), isPreview: true),
              saver.hasConfigureSheet else { throw failure("settings entry unavailable") }
        let statusURL = URL(fileURLWithPath: CommandLine.arguments[2])
        let installedApp = [URL(fileURLWithPath: "/Applications/Snoopy.app"),
                            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Snoopy.app")]
            .first { Bundle(url: $0)?.bundleIdentifier == "com.dingdangnao.snoopy.companion" }
        let expectedApp = (installedApp ?? bundle.bundleURL.appendingPathComponent("Contents/Helpers/SnoopyCompanion.app")).path
        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 220),
                            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        host.title = "Snoopy Settings Routing Test"
        host.makeKeyAndOrderFront(nil)
        var captures: [[String: Any]] = []
        for _ in 0..<2 {
            let requestTime = Date().timeIntervalSince1970
            guard let handoff = saver.configureSheet else { throw failure("host requires a non-nil settings sheet") }
            host.beginSheet(handoff)
            let deadline = Date().addingTimeInterval(10)
            var result: [String: Any]?
            repeat {
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                if let data = try? Data(contentsOf: statusURL),
                   let status = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   status["settingsVisible"] as? Bool == true,
                   (status["updatedAt"] as? Double ?? 0) >= requestTime,
                   status["bundlePath"] as? String == expectedApp,
                   let pid = status["processID"] as? Int,
                   let windowNumber = status["settingsWindowNumber"] as? Int,
                   host.attachedSheet == nil, !handoff.isVisible {
                    result = ["processID": pid, "settingsWindowNumber": windowNumber,
                              "settingsVisible": true, "expectedBundle": true,
                              "hostSheetDismissed": true]
                    break
                }
            } while Date() < deadline
            guard let result else { throw failure("companion did not present settings") }
            captures.append(result)
        }
        host.orderOut(nil)
        guard captures[0]["processID"] as? Int == captures[1]["processID"] as? Int,
              let window = captures[0]["settingsWindowNumber"] as? Int, window > 0,
              window == captures[1]["settingsWindowNumber"] as? Int else {
            throw failure("reopening created another settings window")
        }
        let data = try JSONSerialization.data(withJSONObject: captures, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: CommandLine.arguments[3]), options: .atomic)
        print("settings routing OK: non-nil host sheet dismisses; same companion process and window")
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "SettingsRoutingSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
