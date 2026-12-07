import AppKit
import Foundation

/// Drives the wallpaper's power saving switch on a real view: animation,
/// then still scenes (rotating every SNOOPY_TEST_STILL_SECONDS, default 8 s
/// here), a "Next scene", and animation again. Prints the view's
/// diagnostics at each step and writes the still scenes as PNGs to
/// SNOOPY_SMOKE_OUTPUT (default /tmp). Exits non-zero on a failed check.
@main
enum PowerSavingSmoke {
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        print(condition ? "ok   \(message)" : "FAIL \(message)")
        if !condition { failures += 1 }
    }

    static func diagnostics(_ saver: NSView) -> NSDictionary {
        saver.value(forKey: "playbackDiagnostics") as? NSDictionary ?? [:]
    }

    static func stillView(in saver: NSView) -> NSView? {
        saver.subviews.last { NSStringFromClass(type(of: $0)).contains("StillScene") }
    }

    static func writeStill(_ saver: NSView, name: String, to directory: URL) {
        guard let view = stillView(in: saver), let layer = view.layer else { return }
        let scale: CGFloat = 1
        let width = Int(view.bounds.width * scale), height = Int(view.bounds.height * scale)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        layer.render(in: context)
        guard let image = context.makeImage() else { return }
        let rep = NSBitmapImageRep(cgImage: image)
        try? rep.representation(using: .png, properties: [:])?
            .write(to: directory.appendingPathComponent("snoopy-power-saving-\(name).png"))
    }

    static func wait(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    static func main() {
        _ = NSApplication.shared
        setenv("SNOOPY_TEST_STILL_SECONDS", ProcessInfo.processInfo.environment["SNOOPY_TEST_STILL_SECONDS"] ?? "8", 1)
        let environment = ProcessInfo.processInfo.environment
        let output = URL(fileURLWithPath: environment["SNOOPY_SMOKE_OUTPUT"] ?? "/tmp", isDirectory: true)
        let frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
        guard let saver = SnoopySaverView(frame: frame, isPreview: false) else { fatalError("no saver view") }
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = saver
        window.setFrameOrigin(NSPoint(x: -3000, y: 100))
        window.orderFront(nil)

        saver.startAnimation()
        wait(5)
        var info = diagnostics(saver)
        print("animating:", info)
        check(info["powerSaving"] as? Bool == false, "starts animating")

        let entered = Date()
        saver.setValue(true, forKey: "hostPowerSaving")
        wait(2.5)
        info = diagnostics(saver)
        print("power saving:", info)
        let first = info["stillSceneID"] as? String ?? ""
        check(info["powerSaving"] as? Bool == true, "power saving on")
        check(!first.isEmpty, "shows a still scene (\(first))")
        check(info["activePlayers"] as? Int == 0, "no players left")
        check(info["displayLinkActive"] as? Bool == false, "no display link")
        check(info["soundAudible"] as? Bool == false, "silent")
        check(info["displaySyncRole"] as? String == "independent", "display sync stopped")
        check(stillView(in: saver)?.alphaValue == 1, "still scene fully shown")
        check(saver.subviews.count == 1, "only the still scene is mounted (\(saver.subviews.count) views)")
        writeStill(saver, name: "1", to: output)

        // Just past the 1.5 s fade at the first boundary at least half an
        // interval after power saving began.
        let interval = Double(ProcessInfo.processInfo.environment["SNOOPY_TEST_STILL_SECONDS"] ?? "8") ?? 8
        let change = StillScenePlanner.nextChange(after: entered, interval: interval, minimumDelay: interval / 2)
        wait(change.timeIntervalSinceNow + 2.5)
        info = diagnostics(saver)
        let rotated = info["stillSceneID"] as? String ?? ""
        print("rotated:", rotated)
        check(!rotated.isEmpty && rotated != first, "changes scene at the boundary")
        check(saver.subviews.count == 1, "previous still scene released (\(saver.subviews.count) views)")
        writeStill(saver, name: "2", to: output)

        saver.perform(NSSelectorFromString("advanceToNextScene"))
        wait(2)
        info = diagnostics(saver)
        let nudged = info["stillSceneID"] as? String ?? ""
        check(!nudged.isEmpty && nudged != rotated, "next scene moves on (\(nudged))")
        writeStill(saver, name: "3", to: output)

        guard let later = SnoopySaverView(frame: frame, isPreview: false) else { fatalError("no saver view") }
        let laterWindow = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        laterWindow.contentView = later
        laterWindow.setFrameOrigin(NSPoint(x: -3000, y: 1000))
        laterWindow.orderFront(nil)
        later.setValue(true, forKey: "hostPowerSaving")
        later.startAnimation()
        wait(1)
        let shown = diagnostics(saver)["stillSceneID"] as? String ?? ""
        let joined = diagnostics(later)["stillSceneID"] as? String ?? ""
        check(!joined.isEmpty && joined.split(separator: "+").last == shown.split(separator: "+").last,
              "a display appearing after a next scene shows the same pose (\(joined) beside \(shown))")
        later.stopAnimation()
        laterWindow.orderOut(nil)

        let room = nudged.split(separator: "+").first.map(String.init) ?? ""
        saver.setValue(false, forKey: "hostPowerSaving")
        wait(4)
        info = diagnostics(saver)
        print("animating again:", info)
        check(info["powerSaving"] as? Bool == false, "power saving off")
        check(info["stillSceneID"] as? String == "", "still scene removed")
        check((info["currentAssetID"] as? String ?? "").hasPrefix(room), "animation resumes in \(room)")
        check(info["idleSceneID"] as? String == room, "same idle scene")

        // Off again before the fade-in finished: the animation must survive.
        saver.setValue(true, forKey: "hostPowerSaving")
        wait(0.3)
        saver.setValue(false, forKey: "hostPowerSaving")
        wait(2)
        info = diagnostics(saver)
        check(info["powerSaving"] as? Bool == false && info["stillSceneID"] as? String == "", "quick toggle leaves animation")
        check((info["activePlayers"] as? Int ?? 0) > 0 || info["displayLinkActive"] as? Bool == true, "still animating")

        saver.setValue(true, forKey: "hostPowerSaving")
        wait(2)
        saver.stopAnimation()
        check(saver.subviews.isEmpty, "stop removes everything (\(saver.subviews.count) views)")
        saver.startAnimation()
        wait(1)
        info = diagnostics(saver)
        check(info["powerSaving"] as? Bool == true && !(info["stillSceneID"] as? String ?? "").isEmpty,
              "starts directly in power saving")
        saver.stopAnimation()
        print(failures == 0 ? "PASS" : "\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
