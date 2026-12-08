import Foundation

public enum IndexStoreError: Error, LocalizedError {
    case invalidSchema(Int)
    case missingIndex(URL)
    case invalidAssetPath(String)
    case noPlayableAssets

    public var errorDescription: String? {
        switch self {
        case .invalidSchema(let version): return String(format: L("不支持的素材索引版本：%ld"), version)
        case .missingIndex(let url): return String(format: L("未找到素材索引：%@"), url.path)
        case .invalidAssetPath(let path): return String(format: L("素材索引中的路径无效：%@"), path)
        case .noPlayableAssets: return L("未找到可播放的素材")
        }
    }
}

public struct AssetStore: Sendable {
    private struct MonthDayRange: Sendable {
        let lower: Int
        let upper: Int
        /// Same month and day a year or more apart: active all year.
        let wholeYear: Bool

        func contains(_ monthDay: Int) -> Bool {
            // The same month and day at both ends: a whole year, or nothing
            // when the dates themselves are the same.
            if lower == upper { return wholeYear }
            return lower < upper ? (monthDay >= lower && monthDay < upper) : (monthDay >= lower || monthDay < upper)
        }
    }

    public let indexURL: URL
    public let assetsRoot: URL
    public let index: AssetIndex
    internal let resolvedAssetsRoot: URL
    private let cachedPlayableAssets: [AssetRecord]
    private let cachedActiveScenes: [AssetRecord]
    private let bundleDateRanges: [String: MonthDayRange]

    public init(indexURL: URL, assetsRootOverride: URL? = nil) throws {
        guard FileManager.default.fileExists(atPath: indexURL.path) else { throw IndexStoreError.missingIndex(indexURL) }
        let data = try Data(contentsOf: indexURL)
        let decoded = try JSONDecoder().decode(AssetIndex.self, from: data)
        guard decoded.schemaVersion == 1 else { throw IndexStoreError.invalidSchema(decoded.schemaVersion) }
        self.indexURL = indexURL
        let bundledAssets = indexURL.deletingLastPathComponent().appendingPathComponent("SnoopyAssets", isDirectory: true)
        if let override = assetsRootOverride {
            self.assetsRoot = override.standardizedFileURL
        } else if FileManager.default.fileExists(atPath: bundledAssets.path) {
            // A self-contained .saver keeps the index and all tvOS assets in
            // Contents/Resources. Prefer that portable copy over an absolute
            // source path recorded when the index was generated.
            self.assetsRoot = bundledAssets.standardizedFileURL
        } else if let relative = decoded.assetRoot, relative != "." {
            if relative.hasPrefix("/") {
                self.assetsRoot = URL(fileURLWithPath: relative).standardizedFileURL
            } else {
                self.assetsRoot = URL(fileURLWithPath: relative, relativeTo: indexURL.deletingLastPathComponent()).standardizedFileURL
            }
        } else if let absolute = decoded.assetsRoot, absolute.hasPrefix("/") {
            self.assetsRoot = URL(fileURLWithPath: absolute)
        } else {
            self.assetsRoot = indexURL.deletingLastPathComponent().appendingPathComponent("assets", isDirectory: true)
        }
        self.resolvedAssetsRoot = self.assetsRoot.standardizedFileURL.resolvingSymlinksInPath()
        let filteredIndex = Self.installedGeneration(of: decoded, assetsRoot: self.assetsRoot)
        self.index = filteredIndex
        let playable = filteredIndex.assets.filter { asset in
            guard asset.integrity?.valid != false, !asset.isAudioOnly else { return false }
            if let media = asset.media, !media.isEmpty { return true }
            return asset.sprites.contains { sprite in
                if let media = sprite.media, !media.isEmpty { return true }
                return !(sprite.mediaFiles ?? []).isEmpty
            }
        }
        self.cachedPlayableAssets = playable
        self.cachedActiveScenes = playable.filter { $0.kind == "activeScene" }
        var ranges: [String: MonthDayRange] = [:]
        for bundle in filteredIndex.bundles ?? [] {
            guard ranges[bundle.name] == nil,
                  let range = bundle.activeDateRange,
                  let start = range.startDate.flatMap(Self.parseMonthDay),
                  let end = range.endDate.flatMap(Self.parseMonthDay) else { continue }
            ranges[bundle.name] = MonthDayRange(lower: start, upper: end,
                                                wholeYear: range.startDate != range.endDate)
        }
        self.bundleDateRanges = ranges
    }

    /// One index describes every known bundle of both asset generations. A
    /// pack may hold any subset of them, so records of bundles that are not
    /// installed are dropped, and where the silent `idlechara_bundle*` and
    /// the tvOS 27.3 `BDL_*` generation both ship an ID the newer copy wins.
    /// Copies within one generation (seasonal bundles) are kept as authored.
    static func installedGeneration(of index: AssetIndex, assetsRoot: URL) -> AssetIndex {
        var installedBundles: [String: Bool] = [:]
        let installed = index.assets.filter { asset in
            guard let bundle = asset.bundle, !bundle.isEmpty else { return true }
            if bundle.contains("/") || bundle == "." || bundle == ".." || bundle.contains("\0") { return false }
            if let known = installedBundles[bundle] { return known }
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(
                atPath: assetsRoot.appendingPathComponent(bundle).path, isDirectory: &isDirectory
            ) && isDirectory.boolValue
            installedBundles[bundle] = exists
            return exists
        }
        let majors = Dictionary((index.bundles ?? []).map { ($0.name, $0.compatibilityVersion?.major ?? 1) },
                                uniquingKeysWith: { first, _ in first })
        let generation: (AssetRecord) -> Int = { $0.bundle.flatMap { majors[$0] } ?? 1 }
        let newest = installed.reduce(into: [String: Int]()) { result, asset in
            result[asset.id] = max(result[asset.id] ?? .min, generation(asset))
        }
        let assets = installed.filter { generation($0) == newest[$0.id] }
        guard assets.count != index.assets.count else { return index }
        return AssetIndex(schemaVersion: index.schemaVersion, assetRoot: index.assetRoot,
                          assetsRoot: index.assetsRoot, assets: assets, bundles: index.bundles)
    }

    public func url(for asset: AssetRecord) throws -> URL {
        try Self.containedURL(asset.assetPath, inResolvedRoot: resolvedAssetsRoot)
    }

    /// Resolve both lexical traversal and symlinks before allowing an indexed
    /// path. Asset packs can be unpacked by the user, outside the signed bundle.
    public static func containedURL(_ relative: String, in root: URL) throws -> URL {
        let resolvedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        return try containedURL(relative, inResolvedRoot: resolvedRoot)
    }

    internal static func containedURL(_ relative: String, inResolvedRoot resolvedRoot: URL) throws -> URL {
        let components = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.contains("\0"),
              !components.contains(".."), !components.contains("."), !components.contains("") else {
            throw IndexStoreError.invalidAssetPath(relative)
        }
        let candidate = resolvedRoot.appendingPathComponent(relative).standardizedFileURL.resolvingSymlinksInPath()
        let prefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
        guard candidate.path.hasPrefix(prefix) else {
            throw IndexStoreError.invalidAssetPath(relative)
        }
        return candidate
    }

    public func playableAssets() -> [AssetRecord] {
        cachedPlayableAssets
    }

    public func activeScenes() -> [AssetRecord] {
        cachedActiveScenes
    }

    public func eligible(_ assets: [AssetRecord], on date: Date, calendar: Calendar = .current) -> [AssetRecord] {
        guard !bundleDateRanges.isEmpty else { return assets }
        var calendar = calendar
        if calendar.identifier != .gregorian {
            let timeZone = calendar.timeZone
            calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
        }
        let now = calendar.dateComponents([.month, .day], from: date)
        let monthDay = (now.month ?? 1) * 100 + (now.day ?? 1)
        return assets.filter { asset in
            guard let name = asset.bundle, let range = bundleDateRanges[name] else { return true }
            return range.contains(monthDay)
        }
    }

    /// Parses `"yyyy-MM-dd"` directly into `month * 100 + day` without
    /// constructing a `DateFormatter` or local-midnight `Date` (which can fail
    /// on DST spring-forward days in timezones that shift at 00:00).
    private static func parseMonthDay(_ text: String) -> Int? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), year > 0,
              let month = Int(parts[1]), (1...12).contains(month),
              let day = Int(parts[2]), (1...31).contains(day) else { return nil }
        return month * 100 + day
    }
}
