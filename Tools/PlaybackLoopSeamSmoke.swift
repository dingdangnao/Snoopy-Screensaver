import AppKit
import AVFoundation
import CryptoKit
import Foundation
import ScreenSaver

/// Inspects the actual saver's repeated proxy composition, then decodes every
/// presentation frame. All preferences and runtime files belong to this test.
@main
struct PlaybackLoopSeamSmoke {
    struct Frame: Codable {
        let time: Double
        let hash: String
        let alphaPixels: Int
    }

    @MainActor static func main() {
        do { try run() }
        catch { fputs("PlaybackLoopSeamSmoke: \(error.localizedDescription)\n", stderr); exit(1) }
    }

    @MainActor static func run() throws {
        guard CommandLine.arguments.count >= 3,
              let bundle = Bundle(path: CommandLine.arguments[1]) else {
            throw failure("usage: PlaybackLoopSeamSmoke SAVER OUTPUT [--realtime]")
        }
        let output = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let token = UUID().uuidString
        let suite = "com.dingdangnao.snoopy.test.loop-seam.\(token)"
        let runtime = FileManager.default.temporaryDirectory.appendingPathComponent("snoopy-loop-seam-\(token)")
        func argument(_ name: String) -> String? {
            guard let position = CommandLine.arguments.firstIndex(of: name), position + 1 < CommandLine.arguments.count else { return nil }
            return CommandLine.arguments[position + 1]
        }
        let poseID = argument("--pose") ?? "101_BP003"
        let environment = [
            "SNOOPY_PREFERENCES_SUITE": suite, "SNOOPY_DISABLE_COMPANION": "1",
            "SNOOPY_RUNTIME_ROOT": runtime.appendingPathComponent("runtime").path,
            "SNOOPY_WEATHER_CACHE_ROOT": runtime.appendingPathComponent("weather").path,
            "SNOOPY_DISABLE_SOURCE_ASSETS": "1", "SNOOPY_TEST_START_WITH_COMPOSITE": "1",
            "SNOOPY_TEST_NATIVE_SEQUENCE": "0", "SNOOPY_FORCE_PLAYBACK_KIND": "composite",
            "SNOOPY_FORCE_BASE_POSE_ONLY": "1", "SNOOPY_FORCE_POSE_ID": poseID,
            "SNOOPY_FORCE_IDLE_ID": "101_IS001", "SNOOPY_TEST_COMPOSITE_LOOPS": "6",
        ]
        for (key, value) in environment { setenv(key, value, 1) }
        unsetenv("SNOOPY_DISABLE_DERIVED_MEDIA")
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(false, forKey: "SnoopyUnifiedDisplaysEnabled")
        defaults.set(false, forKey: "SnoopyWeatherEnabled")
        defaults.synchronize()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: runtime)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        try bundle.loadAndReturnError()
        let frame = NSRect(x: 0, y: 0, width: 400, height: 225)
        guard let type = bundle.principalClass as? ScreenSaverView.Type,
              let saver = type.init(frame: frame, isPreview: true) else { throw failure("cannot create saver") }
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = saver
        window.setFrameOrigin(NSPoint(x: -2000, y: 100))
        window.orderBack(nil)
        defer { saver.stopAnimation(); window.orderOut(nil); window.close() }
        saver.startAnimation()
        var composition: AVComposition?
        let deadline = Date().addingTimeInterval(12)
        while composition == nil, Date() < deadline {
            composition = playerLayers(in: saver).compactMap { $0.player?.currentItem?.asset as? AVComposition }
                .first { candidate in
                    guard let segments = candidate.tracks(withMediaType: .video).first?.segments else { return false }
                    return segments.count >= 6 && segments.contains { $0.sourceURL?.lastPathComponent.contains(poseID) == true }
                }
            pump(until: Date().addingTimeInterval(0.01))
        }
        guard let composition, let track = composition.tracks(withMediaType: .video).first,
              let sourceURL = track.segments.first?.sourceURL else { throw failure("actual saver did not build the forced six-loop composition") }
        saver.stopAnimation()
        let source = AVURLAsset(url: sourceURL)
        var decodedSources: [URL: [Frame]] = [:]
        var expectedFrames: [Frame] = []
        for segment in track.segments {
            guard let url = segment.sourceURL else { throw failure("empty composition segment") }
            if decodedSources[url] == nil { decodedSources[url] = try decode(AVURLAsset(url: url)) }
            expectedFrames.append(contentsOf: decodedSources[url]!)
        }
        let sourceFrames = decodedSources[sourceURL]!
        let actualFrames = try decode(composition)
        let expectedCount = expectedFrames.count
        let fps = Double(source.tracks(withMediaType: .video).first!.nominalFrameRate)
        let mismatches = actualFrames.enumerated().compactMap { index, actual -> Int? in
            guard index < expectedCount else { return index }
            let expected = expectedFrames[index]
            return actual.hash == expected.hash && abs(actual.time - Double(index) / fps) < 0.000_001 ? nil : index
        }
        let segments: [[String: Any]] = track.segments.enumerated().map { index, segment in
            ["segment": index, "sourceName": segment.sourceURL!.lastPathComponent, "sourceFrameCount": decodedSources[segment.sourceURL!]!.count, "sourceStart": segment.timeMapping.source.start.seconds,
             "sourceDuration": segment.timeMapping.source.duration.seconds,
             "targetStart": segment.timeMapping.target.start.seconds,
             "targetDuration": segment.timeMapping.target.duration.seconds]
        }
        var report: [String: Any] = [
            "bundle": bundle.bundlePath, "source": sourceURL.path, "sourceFrameCount": sourceFrames.count,
            "sourceDuration": source.duration.seconds, "compositionDuration": composition.duration.seconds,
            "segments": segments, "expectedFrameCount": expectedCount, "actualFrameCount": actualFrames.count,
            "frameHashOrTimestampMismatches": mismatches,
            "blankDecodedFrames": actualFrames.enumerated().filter { $0.element.alphaPixels == 0 }.map(\.offset),
        ]
        try JSONEncoder().encode(actualFrames).write(to: output.appendingPathComponent("decoded-frames.json"))
        if CommandLine.arguments.contains("--realtime") {
            report["realtime"] = try realtime(composition, expected: expectedFrames, fps: fps, parent: window)
        }
        let complete = actualFrames.count == expectedCount && mismatches.isEmpty
            && segments.allSatisfy { $0["sourceStart"] as? Double == 0 }
        report["completeAuthoredLoops"] = complete
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: output.appendingPathComponent("verification.json"))
        guard complete else { throw failure("loop dropped authored frames; see verification.json") }
        if let realtime = report["realtime"] as? [String: Any], realtime["complete"] as? Bool != true {
            throw failure("realtime presentation did not preserve every frame; see verification.json")
        }
        print("PlaybackLoopSeamSmoke passed: \(track.segments.count) complete segments, \(actualFrames.count)/\(expectedCount) authored frames, \(composition.duration.seconds)s")
    }

    static func readFrame(_ buffer: CVPixelBuffer, at time: CMTime) -> Frame {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let bytes = CVPixelBufferGetBaseAddress(buffer)!
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let strideBytes = CVPixelBufferGetBytesPerRow(buffer)
        var hash = SHA256()
        var alphaPixels = 0
        for y in 0..<height {
            let row = bytes.advanced(by: y * strideBytes)
            hash.update(data: Data(bytes: row, count: width * 4))
            if y % 8 == 0 {
                let samples = row.assumingMemoryBound(to: UInt8.self)
                for x in stride(from: 0, to: width, by: 8) where samples[x * 4 + 3] > 8 { alphaPixels += 1 }
            }
        }
        return Frame(time: time.seconds, hash: hash.finalize().map { String(format: "%02x", $0) }.joined(), alphaPixels: alphaPixels)
    }

    static func decode(_ asset: AVAsset) throws -> [Frame] {
        let reader = try AVAssetReader(asset: asset)
        guard let track = asset.tracks(withMediaType: .video).first else { throw failure("no video track") }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? failure("reader failed") }
        var frames: [Frame] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { throw failure("missing decoded frame") }
            frames.append(readFrame(buffer, at: CMSampleBufferGetPresentationTimeStamp(sample)))
        }
        guard reader.status == .completed else { throw reader.error ?? failure("incomplete decoding") }
        return frames
    }

    @MainActor static func realtime(_ composition: AVComposition, expected: [Frame], fps: Double, parent: NSWindow) throws -> [String: Any] {
        let item = AVPlayerItem(asset: composition)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        item.add(output)
        let player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause
        let host = NSView(frame: parent.contentView!.bounds)
        host.wantsLayer = true
        let layer = AVPlayerLayer(player: player)
        layer.frame = host.bounds
        host.layer!.addSublayer(layer)
        parent.contentView = host
        defer { player.pause(); player.replaceCurrentItem(with: nil); layer.player = nil }
        let readyDeadline = Date().addingTimeInterval(8)
        while player.status == .unknown, Date() < readyDeadline { pump(until: Date().addingTimeInterval(0.01)) }
        var ready = false
        player.preroll(atRate: 1) { ready = $0 }
        while (!ready || !layer.isReadyForDisplay), Date() < readyDeadline { pump(until: Date().addingTimeInterval(0.01)) }
        guard ready, layer.isReadyForDisplay else { throw failure("realtime preroll failed") }
        var samples: [Frame] = []
        var previousTime = -Double.infinity
        func consume(_ time: CMTime) {
            var displayTime = CMTime.zero
            guard let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &displayTime),
                  displayTime.seconds > previousTime + 0.000_001 else { return }
            samples.append(readFrame(buffer, at: displayTime))
            previousTime = displayTime.seconds
        }
        consume(.zero)
        player.play()
        let deadline = Date().addingTimeInterval(composition.duration.seconds + 0.5)
        while Date() < deadline {
            let time = output.itemTime(forHostTime: CACurrentMediaTime())
            if output.hasNewPixelBuffer(forItemTime: time) { consume(time) }
            pump(until: Date().addingTimeInterval(1.0 / 240))
        }
        let count = Int((composition.duration.seconds * fps).rounded())
        let indices = samples.map { Int(($0.time * fps).rounded()) }
        let missing = Array(Set(0..<count).subtracting(indices)).sorted()
        let badHashes = samples.enumerated().compactMap { index, frame -> Int? in
            frame.hash == expected[indices[index] % expected.count].hash ? nil : indices[index]
        }
        let blank = samples.enumerated().filter { $0.element.alphaPixels == 0 }.map { indices[$0.offset] }
        return ["sampleCount": samples.count, "expectedCount": count, "missingFrames": missing,
                "mismatchedFrames": badHashes, "blankFrames": blank,
                "presentationTimes": samples.map(\.time),
                "complete": missing.isEmpty && badHashes.isEmpty && blank.isEmpty]
    }

    @MainActor static func playerLayers(in view: NSView) -> [AVPlayerLayer] {
        func descendants(_ layer: CALayer) -> [AVPlayerLayer] {
            (layer as? AVPlayerLayer).map { [$0] } ?? (layer.sublayers ?? []).flatMap(descendants)
        }
        return (view.layer.map(descendants) ?? []) + view.subviews.flatMap(playerLayers)
    }

    @MainActor static func pump(until deadline: Date) {
        while Date() < deadline {
            if let event = NSApp.nextEvent(matching: .any, until: deadline, inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
            NSApp.updateWindows()
        }
    }

    static func failure(_ text: String) -> NSError {
        NSError(domain: "PlaybackLoopSeamSmoke", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }
}
