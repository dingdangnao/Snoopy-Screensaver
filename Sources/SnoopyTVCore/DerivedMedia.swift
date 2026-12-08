import Foundation

public struct DerivedMediaIndex: Codable, Sendable {
    public let schemaVersion: Int
    public let encoderVersion: String
    public var proxies: [DerivedMediaProxy]

    public init(schemaVersion: Int = 1, encoderVersion: String, proxies: [DerivedMediaProxy]) {
        self.schemaVersion = schemaVersion
        self.encoderVersion = encoderVersion
        self.proxies = proxies
    }

    public func proxy(assetID: String, baseName: String) -> DerivedMediaProxy? {
        proxies.first { $0.assetID == assetID && $0.baseName == baseName }
    }
}

public struct DerivedMediaProxy: Codable, Sendable, Equatable {
    public let assetID: String
    public let baseName: String
    public let relativePath: String
    public let sourceDigest: String
    public let frameCount: Int
    public let framesPerSecond: Int
    public let width: Int
    public let height: Int
    public let containsAlpha: Bool
    public let codec: String

    public init(assetID: String, baseName: String, relativePath: String, sourceDigest: String,
                frameCount: Int, framesPerSecond: Int, width: Int, height: Int,
                containsAlpha: Bool, codec: String) {
        self.assetID = assetID
        self.baseName = baseName
        self.relativePath = relativePath
        self.sourceDigest = sourceDigest
        self.frameCount = frameCount
        self.framesPerSecond = framesPerSecond
        self.width = width
        self.height = height
        self.containsAlpha = containsAlpha
        self.codec = codec
    }

}

public struct DerivedMediaStore: Sendable {
    private struct ProxyKey: Hashable, Sendable {
        let assetID: String
        let baseName: String
    }

    public let root: URL
    public let index: DerivedMediaIndex
    private let resolvedRootPath: String
    private let resolvedRootPrefix: String
    private let proxiesByKey: [ProxyKey: DerivedMediaProxy]
    private let proxiesByRelativePath: [String: DerivedMediaProxy]

    public init?(root: URL) {
        let indexURL = root.appendingPathComponent("derived-media-index.json")
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode(DerivedMediaIndex.self, from: data),
              decoded.schemaVersion == 1 else { return nil }
        self.root = root
        self.index = decoded
        let resolved = root.standardizedFileURL.resolvingSymlinksInPath().path
        self.resolvedRootPath = resolved
        self.resolvedRootPrefix = resolved.hasSuffix("/") ? resolved : resolved + "/"
        var byKey: [ProxyKey: DerivedMediaProxy] = [:]
        var byPath: [String: DerivedMediaProxy] = [:]
        byKey.reserveCapacity(decoded.proxies.count)
        byPath.reserveCapacity(decoded.proxies.count)
        for proxy in decoded.proxies {
            let key = ProxyKey(assetID: proxy.assetID, baseName: proxy.baseName)
            if byKey[key] == nil { byKey[key] = proxy }
            if byPath[proxy.relativePath] == nil { byPath[proxy.relativePath] = proxy }
        }
        self.proxiesByKey = byKey
        self.proxiesByRelativePath = byPath
    }

    public func url(assetID: String, baseName: String) -> URL? {
        guard let proxy = proxiesByKey[ProxyKey(assetID: assetID, baseName: baseName)],
              !proxy.relativePath.isEmpty, !proxy.relativePath.hasPrefix("/") else { return nil }
        let components = proxy.relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains("..") else { return nil }
        let url = root.appendingPathComponent(proxy.relativePath)
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath().path
        guard resolved.hasPrefix(resolvedRootPrefix) else { return nil }
        return FileManager.default.fileExists(atPath: resolved) ? url : nil
    }

    public func proxy(for url: URL) -> DerivedMediaProxy? {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        guard path.hasPrefix(resolvedRootPrefix) else { return nil }
        let relativePath = String(path.dropFirst(resolvedRootPrefix.count))
        return proxiesByRelativePath[relativePath]
    }
}
