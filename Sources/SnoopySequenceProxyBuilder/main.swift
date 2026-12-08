import AVFoundation
import CoreVideo
import CryptoKit
import Foundation
import ImageIO
import SnoopyTVCore
import VideoToolbox

private let encoderVersion = "snoopy-hevc-alpha-v4-native"
private let fps = 24

private struct Arguments {
    let indexURL: URL
    let outputURL: URL
    let onlyAssetID: String?
    let jobs: Int

    init() throws {
        let usage = "usage: SnoopySequenceProxyBuilder --index asset-index.json --output DIR [--asset ID] [--jobs N]"
        let values = Array(CommandLine.arguments.dropFirst())
        var indexPath: String?
        var outputPath: String?
        var onlyAssetID: String?
        var jobs = 2
        var i = 0
        while i < values.count {
            let flag = values[i]
            guard i + 1 < values.count else {
                throw NSError(domain: "SnoopyProxyBuilder", code: 2, userInfo: [NSLocalizedDescriptionKey: usage])
            }
            let value = values[i + 1]
            switch flag {
            case "--index": indexPath = value
            case "--output": outputPath = value
            case "--asset": onlyAssetID = value
            case "--jobs":
                guard let parsed = Int(value), parsed >= 1 else {
                    throw NSError(domain: "SnoopyProxyBuilder", code: 2, userInfo: [NSLocalizedDescriptionKey: usage])
                }
                jobs = min(parsed, 8)
            default:
                throw NSError(domain: "SnoopyProxyBuilder", code: 2, userInfo: [NSLocalizedDescriptionKey: usage])
            }
            i += 2
        }
        guard let indexPath, let outputPath else {
            throw NSError(domain: "SnoopyProxyBuilder", code: 2, userInfo: [NSLocalizedDescriptionKey: usage])
        }
        self.indexURL = URL(fileURLWithPath: indexPath).standardizedFileURL
        self.outputURL = URL(fileURLWithPath: outputPath).standardizedFileURL
        self.onlyAssetID = onlyAssetID
        self.jobs = jobs
    }
}

/// Matches strictly `<baseName>_<ASCII digits>.heic` so sibling sequences sharing
/// a prefix (e.g. `Mask_0001.heic` vs `Mask_Alt_0001.heic`) never interleave.
private func frameNumber(for fileName: String, baseName: String) -> Int? {
    let url = URL(fileURLWithPath: fileName)
    guard url.pathExtension.lowercased() == "heic" else { return nil }
    let stem = url.deletingPathExtension().lastPathComponent
    let prefix = baseName + "_"
    guard stem.hasPrefix(prefix) else { return nil }
    let digits = stem.dropFirst(prefix.count)
    guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
    return Int(digits)
}

private func digest(urls: [URL]) throws -> String {
    var hasher = SHA256()
    hasher.update(data: Data(encoderVersion.utf8))
    for url in urls {
        hasher.update(data: Data(url.lastPathComponent.utf8))
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        while true {
            let done = try autoreleasepool { () -> Bool in
                guard let data = try handle.read(upToCount: 1_048_576), !data.isEmpty else { return true }
                hasher.update(data: data)
                return false
            }
            if done { break }
        }
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

/// Decodes at the HEIC's own pixel size: the proxy must carry every pixel the
/// source has, never a downscaled copy.
private func image(at url: URL) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
    return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
}

private func hasAlpha(_ image: CGImage) -> Bool {
    switch image.alphaInfo {
    case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly: return true
    default: return false
    }
}

/// Whether any frame of the sequence is transparent anywhere. A Hide mask
/// opens on an opaque frame and only later turns transparent: deciding from
/// the first frame alone encoded the whole matte opaque, and the wipe then
/// never uncovered the IdleScene.
private func sequenceHasAlpha(_ urls: [URL], first: CGImage) -> Bool {
    if hasAlpha(first) { return true }
    return urls.dropFirst().contains { url in
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            if let flag = properties?[kCGImagePropertyHasAlpha] as? Bool { return flag }
            return image(at: url).map(hasAlpha) ?? false
        }
    }
}

private func targetColorSpace(for image: CGImage) -> CGColorSpace {
    if let space = image.colorSpace, space.model == .rgb { return space }
    return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
}

private func pixelBuffer(from image: CGImage, colorSpace: CGColorSpace, pool: CVPixelBufferPool) throws -> CVPixelBuffer {
    var optional: CVPixelBuffer?
    let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &optional)
    guard status == kCVReturnSuccess, let buffer = optional else {
        throw NSError(domain: "SnoopyProxyBuilder", code: Int(status),
                      userInfo: [NSLocalizedDescriptionKey: "unable to allocate pixel buffer"])
    }
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let address = CVPixelBufferGetBaseAddress(buffer),
          let context = CGContext(
            data: address, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: colorSpace,
            bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
          ) else {
        throw NSError(domain: "SnoopyProxyBuilder", code: 3,
                      userInfo: [NSLocalizedDescriptionKey: "unable to create BGRA context"])
    }
    // `.copy` overwrites every RGBA pixel directly without a redundant 33 MB
    // zero-fill pass per 4K frame.
    context.setBlendMode(.copy)
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    CVBufferSetAttachment(buffer, kCVImageBufferAlphaChannelModeKey,
                          kCVImageBufferAlphaChannelMode_PremultipliedAlpha, .shouldPropagate)
    return buffer
}

private func encode(urls: [URL], output: URL) throws -> (width: Int, height: Int, alpha: Bool) {
    guard let first = image(at: urls[0]) else {
        throw NSError(domain: "SnoopyProxyBuilder", code: 4,
                      userInfo: [NSLocalizedDescriptionKey: "unable to decode \(urls[0].path)"])
    }
    let alpha = sequenceHasAlpha(urls, first: first)
    let colorSpace = targetColorSpace(for: first)
    let isDisplayP3 = colorSpace.name == CGColorSpace.displayP3
    let parent = output.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    // Encode into a temporary sibling file and atomically replace `output`
    // only after `AVAssetWriter` finishes cleanly.
    let tempOutput = parent.appendingPathComponent(".\(output.deletingPathExtension().lastPathComponent).tmp-\(UUID().uuidString).mov")
    var committed = false
    defer { if !committed { try? FileManager.default.removeItem(at: tempOutput) } }

    let writer = try AVAssetWriter(outputURL: tempOutput, fileType: .mov)
    // Line art shows every compression artefact on a large display, so encode
    // near-transparently rather than at the encoder's default bit rate.
    var compression: [String: Any] = [AVVideoExpectedSourceFrameRateKey: fps, AVVideoQualityKey: 0.9]
    if alpha { compression[kVTCompressionPropertyKey_TargetQualityForAlpha as String] = 0.9 }
    let colorProperties: [String: Any] = [
        AVVideoColorPrimariesKey: isDisplayP3 ? AVVideoColorPrimaries_P3_D65 : AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
    ]
    let settings: [String: Any] = [
        AVVideoCodecKey: alpha ? AVVideoCodecType.hevcWithAlpha : AVVideoCodecType.hevc,
        AVVideoWidthKey: first.width,
        AVVideoHeightKey: first.height,
        AVVideoColorPropertiesKey: colorProperties,
        AVVideoCompressionPropertiesKey: compression,
    ]
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: input,
        sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: first.width,
            kCVPixelBufferHeightKey as String: first.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
    )
    guard writer.canAdd(input) else { throw writer.error ?? NSError(domain: "SnoopyProxyBuilder", code: 5) }
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? NSError(domain: "SnoopyProxyBuilder", code: 6) }
    writer.startSession(atSourceTime: .zero)
    do {
        guard let pool = adaptor.pixelBufferPool else {
            throw NSError(domain: "SnoopyProxyBuilder", code: 7,
                          userInfo: [NSLocalizedDescriptionKey: "pixel buffer pool unavailable"])
        }
        for (index, url) in urls.enumerated() {
            while !input.isReadyForMoreMediaData {
                if writer.status != .writing {
                    throw writer.error ?? NSError(domain: "SnoopyProxyBuilder", code: 8)
                }
                Thread.sleep(forTimeInterval: 0.002)
            }
            let buffer = try autoreleasepool { () -> CVPixelBuffer in
                guard let frame = index == 0 ? first : image(at: url),
                      frame.width == first.width, frame.height == first.height else {
                    throw NSError(domain: "SnoopyProxyBuilder", code: 9,
                                  userInfo: [NSLocalizedDescriptionKey: "invalid frame geometry: \(url.lastPathComponent)"])
                }
                return try pixelBuffer(from: frame, colorSpace: colorSpace, pool: pool)
            }
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: CMTimeScale(fps))) else {
                throw writer.error ?? NSError(domain: "SnoopyProxyBuilder", code: 10)
            }
        }
    } catch {
        writer.cancelWriting()
        throw error
    }
    // End the session explicitly so even a one-frame sequence has an exact
    // 1/24-second duration instead of inheriting a container default rate.
    writer.endSession(atSourceTime: CMTime(value: CMTimeValue(urls.count), timescale: CMTimeScale(fps)))
    input.markAsFinished()
    let semaphore = DispatchSemaphore(value: 0)
    writer.finishWriting { semaphore.signal() }
    semaphore.wait()
    guard writer.status == .completed else { throw writer.error ?? NSError(domain: "SnoopyProxyBuilder", code: 11) }
    if FileManager.default.fileExists(atPath: output.path) {
        _ = try FileManager.default.replaceItemAt(output, withItemAt: tempOutput)
    } else {
        try FileManager.default.moveItem(at: tempOutput, to: output)
    }
    committed = true
    return (first.width, first.height, alpha)
}

private struct SpriteWorkItem {
    let assetID: String
    let baseName: String
    let relativePath: String
    let urls: [URL]
    let output: URL
}

@main
private enum Main {
    static func main() throws {
        let arguments = try Arguments()
        let store = try AssetStore(indexURL: arguments.indexURL)
        try FileManager.default.createDirectory(at: arguments.outputURL, withIntermediateDirectories: true)
        let oldIndexURL = arguments.outputURL.appendingPathComponent("derived-media-index.json")
        let oldIndex = (try? Data(contentsOf: oldIndexURL)).flatMap { try? JSONDecoder().decode(DerivedMediaIndex.self, from: $0) }
        if arguments.onlyAssetID != nil, let oldIndex, oldIndex.encoderVersion != encoderVersion {
            throw NSError(
                domain: "SnoopyProxyBuilder", code: 12,
                userInfo: [NSLocalizedDescriptionKey: "existing derived-media-index.json uses encoder \(oldIndex.encoderVersion) (current: \(encoderVersion)); rebuild without --asset"]
            )
        }
        let existingByKey: [String: DerivedMediaProxy]
        if oldIndex?.encoderVersion == encoderVersion, let oldProxies = oldIndex?.proxies {
            existingByKey = Dictionary(oldProxies.map { ("\($0.assetID)/\($0.baseName)", $0) },
                                       uniquingKeysWith: { first, _ in first })
        } else {
            existingByKey = [:]
        }

        let assets = store.index.assets.filter { arguments.onlyAssetID == nil || $0.id == arguments.onlyAssetID }
        // AssetStore keeps only the bundles this pack holds. Name the others:
        // a DerivedMedia folder built from a partial pack has none of their
        // proxies and must not replace a complete one.
        let indexed = try JSONDecoder().decode(AssetIndex.self, from: Data(contentsOf: arguments.indexURL))
        let missingBundles = Set(indexed.assets.compactMap(\.bundle)).subtracting(store.index.assets.compactMap(\.bundle))
        if !missingBundles.isEmpty {
            FileHandle.standardError.write(Data(
                "warning: bundles not in this pack, no proxies built: \(missingBundles.sorted().joined(separator: ", "))\n".utf8
            ))
        }

        var workItems: [SpriteWorkItem] = []
        var seenSprites = Set<String>()
        for asset in assets {
            guard let directory = try? store.url(for: asset) else { continue }
            for sprite in asset.sprites where sprite.spriteType == "frameSequence" {
                guard let baseName = sprite.assetBaseName else { continue }
                let key = "\(asset.id)/\(baseName)"
                guard seenSprites.insert(key).inserted else { continue }
                let matched: [(number: Int, name: String)] = (asset.media ?? []).compactMap { media in
                    guard let name = media.name, let number = frameNumber(for: name, baseName: baseName) else { return nil }
                    return (number, name)
                }.sorted { $0.number == $1.number ? $0.name < $1.name : $0.number < $1.number }
                let urls = matched.map { directory.appendingPathComponent($0.name) }
                guard !urls.isEmpty else { continue }
                let bundle = asset.bundle ?? "unbundled"
                let relativePath = "\(bundle)/\(asset.id)/\(baseName).mov"
                let output = arguments.outputURL.appendingPathComponent(relativePath)
                workItems.append(SpriteWorkItem(assetID: asset.id, baseName: baseName,
                                                relativePath: relativePath, urls: urls, output: output))
            }
        }

        let lock = NSLock()
        var records: [DerivedMediaProxy] = []
        var firstError: Error?
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = arguments.jobs
        for item in workItems {
            queue.addOperation {
                lock.lock()
                let aborted = firstError != nil
                lock.unlock()
                if aborted { return }
                do {
                    let sourceDigest = try digest(urls: item.urls)
                    let key = "\(item.assetID)/\(item.baseName)"
                    if let existing = existingByKey[key],
                       existing.sourceDigest == sourceDigest,
                       FileManager.default.fileExists(
                           atPath: arguments.outputURL.appendingPathComponent(existing.relativePath).path
                       ) {
                        lock.lock()
                        records.append(existing)
                        print("cached \(key)")
                        lock.unlock()
                        return
                    }
                    lock.lock()
                    print("encoding \(key) (\(item.urls.count) frames)")
                    lock.unlock()
                    let result = try encode(urls: item.urls, output: item.output)
                    let proxy = DerivedMediaProxy(
                        assetID: item.assetID, baseName: item.baseName, relativePath: item.relativePath,
                        sourceDigest: sourceDigest, frameCount: item.urls.count, framesPerSecond: fps,
                        width: result.width, height: result.height, containsAlpha: result.alpha,
                        codec: result.alpha ? "hevcWithAlpha" : "hevc"
                    )
                    lock.lock()
                    records.append(proxy)
                    lock.unlock()
                } catch {
                    lock.lock()
                    if firstError == nil { firstError = error }
                    lock.unlock()
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        if let firstError { throw firstError }

        if arguments.onlyAssetID != nil, let oldIndex {
            let generatedKeys = Set(records.map { "\($0.assetID)/\($0.baseName)" })
            records.append(contentsOf: oldIndex.proxies.filter { !generatedKeys.contains("\($0.assetID)/\($0.baseName)") })
        }
        records.sort { ($0.assetID, $0.baseName) < ($1.assetID, $1.baseName) }
        let result = DerivedMediaIndex(encoderVersion: encoderVersion, proxies: records)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(result).write(to: oldIndexURL, options: .atomic)
        print("proxies=\(records.count) index=\(oldIndexURL.path)")
    }
}
