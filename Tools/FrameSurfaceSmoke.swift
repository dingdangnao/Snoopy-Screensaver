import AppKit
import Darwin
import Foundation
import QuartzCore
import ScreenSaver

/// Loads the built saver and exercises the native HEIC surface through actual
/// AppKit redraws. Runs in a background window without changing user settings.
@main
enum FrameSurfaceSmoke {
    static func main() throws {
        guard CommandLine.arguments.count == 2,
              let bundle = Bundle(path: CommandLine.arguments[1]) else {
            throw failure("usage: FrameSurfaceSmoke /path/to/Snoopy.saver")
        }
        let token = UUID().uuidString
        let suite = "com.dingdangnao.snoopy.frame-surface-smoke.\(token)"
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("snoopy-frame-surface-\(token)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        let overrides = [
            "SNOOPY_PREFERENCES_SUITE": suite,
            "SNOOPY_DISABLE_COMPANION": "1",
            "SNOOPY_RUNTIME_ROOT": temporaryRoot.appendingPathComponent("runtime").path,
            "SNOOPY_WEATHER_CACHE_ROOT": temporaryRoot.appendingPathComponent("weather").path,
            "SNOOPY_DISABLE_DERIVED_MEDIA": "1",
            "SNOOPY_TEST_START_WITH_COMPOSITE": "1",
            "SNOOPY_TEST_NATIVE_SEQUENCE": "0",
            "SNOOPY_FORCE_PLAYBACK_KIND": "composite",
            "SNOOPY_FORCE_BASE_POSE_ONLY": "1",
            "SNOOPY_FORCE_POSE_ID": "101_BP003",
            "SNOOPY_FORCE_IDLE_ID": "101_IS001",
        ]
        for (key, value) in overrides { setenv(key, value, 1) }
        defer {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: temporaryRoot)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        try bundle.loadAndReturnError()
        let frame = NSRect(x: 0, y: 0, width: 400, height: 225)
        guard let saverType = bundle.principalClass as? ScreenSaverView.Type,
              let saver = saverType.init(frame: frame, isPreview: true) else {
            throw failure("unable to instantiate ScreenSaverView")
        }
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = saver
        window.setFrameOrigin(NSPoint(x: -2000, y: 100))
        window.orderBack(nil)
        defer {
            saver.stopAnimation()
            window.close()
        }
        saver.startAnimation()

        var retainedSurfaces: [NSView] = []
        var checkedSurfaces = Set<ObjectIdentifier>()
        var samples = 0
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, retainedSurfaces.count < 3 {
            let surfaces = frameSurfaces(in: saver)
            for surface in surfaces {
                let identifier = ObjectIdentifier(surface)
                let child = try imageLayer(in: surface)
                guard child.contents != nil else { throw failure("native frame surface has empty contents") }
                if checkedSurfaces.insert(identifier).inserted {
                    // Hold the view to prevent pointer reuse from disguising a
                    // new loop surface as an already-tested earlier surface.
                    retainedSurfaces.append(surface)
                    surface.needsDisplay = true
                    surface.displayIfNeeded()
                    CATransaction.flush()
                    guard child.contents != nil else { throw failure("AppKit redraw cleared the frame") }

                    let originalSize = surface.frame.size
                    surface.setFrameSize(NSSize(width: originalSize.width - 3, height: originalSize.height - 2))
                    surface.needsLayout = true
                    surface.layoutSubtreeIfNeeded()
                    surface.needsDisplay = true
                    surface.displayIfNeeded()
                    CATransaction.flush()
                    guard child.contents != nil, child.frame == surface.bounds else {
                        throw failure("resize lost the frame or failed to resize its independent layer")
                    }
                    surface.setFrameSize(originalSize)
                    surface.needsLayout = true
                    surface.layoutSubtreeIfNeeded()
                }
                samples += 1
            }
            pump(app, until: min(deadline, Date().addingTimeInterval(0.01)))
        }
        guard retainedSurfaces.count >= 3 else {
            throw failure("expected three native loop surfaces, observed \(retainedSurfaces.count)")
        }
        saver.stopAnimation()
        guard frameSurfaces(in: saver).isEmpty else { throw failure("stop retained a mounted frame surface") }
        print("FrameSurfaceSmoke passed: \(retainedSurfaces.count) loop surfaces, \(samples) content samples; redraw, resize and stop verified")
    }

    private static func frameSurfaces(in view: NSView) -> [NSView] {
        let own = String(describing: type(of: view)).contains("SnoopyFrameSequenceView") ? [view] : []
        return own + view.subviews.flatMap { frameSurfaces(in: $0) }
    }

    private static func imageLayer(in view: NSView) throws -> CALayer {
        guard let layer = view.layer?.sublayers?.first(where: { $0.contents != nil }) else {
            throw failure("native frame must live on an independent image layer")
        }
        return layer
    }

    private static func pump(_ app: NSApplication, until deadline: Date) {
        while Date() < deadline {
            if let event = app.nextEvent(matching: .any, until: deadline, inMode: .default, dequeue: true) {
                app.sendEvent(event)
            }
            app.updateWindows()
        }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "FrameSurfaceSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
