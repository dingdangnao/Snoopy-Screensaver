import AppKit
import ScreenSaver

// Keep replaced views alive without sending stopAnimation, like legacyScreenSaver.
@main
enum ReplacementSmoke {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        ProcessInfo.processInfo.processName = "legacyScreenSaver"
        let bundle = Bundle(path: CommandLine.arguments[1])!
        try bundle.loadAndReturnError()
        let type = bundle.principalClass as! ScreenSaverView.Type
        let screens = NSScreen.screens
        var views = [ScreenSaverView]()
        for _ in 0..<3 {
            for screen in screens {
                let v = type.init(frame: NSRect(origin: .zero, size: screen.frame.size), isPreview: false)!
                views.append(v)
                v.startAnimation()
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.7))
        }
        let states = views.map { $0.value(forKey: "playbackDiagnostics") as! NSDictionary }
        let players = states.map { $0["activePlayers"] as! Int }
        print("players per view", players)
        let valid = players.dropLast(screens.count).allSatisfy { $0 == 0 }
            && players.suffix(screens.count).allSatisfy { $0 > 0 }
        views.forEach { $0.stopAnimation() }
        exit(valid ? 0 : 1)
    }
}
