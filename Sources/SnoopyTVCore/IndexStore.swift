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
    private let generations: [String: Int]
    private let customDates: [(asset: AssetRecord, range: MonthDayRange)]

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
        self.generations = Self.generations(in: filteredIndex)
        self.index = filteredIndex
        let playable = filteredIndex.assets.filter(Self.isPlayable)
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
        let root = resolvedAssetsRoot
        self.customDates = filteredIndex.assets.compactMap { asset in
            guard asset.kind == "relevancyCustomNotableDate", asset.integrity?.valid != false,
                  let range = Self.customSeason(for: asset, root: root) else { return nil }
            return (asset, range)
        }
    }

    private static func generations(in index: AssetIndex) -> [String: Int] {
        Dictionary((index.bundles ?? []).map { ($0.name, $0.compatibilityVersion?.major ?? 1) },
                   uniquingKeysWith: { first, _ in first })
    }

    /// Only a year-round replacement can permanently shadow an older copy.
    /// Keep seasonal fallbacks in the inventory so pack validation covers
    /// them too. The playback date decides the winning generation below.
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
        let majors = generations(in: index)
        let seasonal = Set((index.bundles ?? []).filter { $0.activeDateRange != nil }.map(\.name))
        let generation: (AssetRecord) -> Int = { $0.bundle.flatMap { majors[$0] } ?? 1 }
        let newest = installed.reduce(into: [String: Int]()) { result, asset in
            guard !seasonal.contains(asset.bundle ?? "") else { return }
            result[asset.id] = max(result[asset.id] ?? .min, generation(asset))
        }
        let assets = installed.filter { generation($0) >= (newest[$0.id] ?? .min) }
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

    public static func isPlayable(_ asset: AssetRecord) -> Bool {
        guard asset.integrity?.valid != false, !asset.isAudioOnly else { return false }
        if let media = asset.media, !media.isEmpty { return true }
        return asset.sprites.contains { sprite in
            if let media = sprite.media, !media.isEmpty { return true }
            return !(sprite.mediaFiles ?? []).isEmpty
        }
    }

    public func activeScenes() -> [AssetRecord] {
        cachedActiveScenes
    }

    private func monthDay(_ date: Date, calendar: Calendar) -> Int {
        var calendar = calendar
        if calendar.identifier != .gregorian {
            let timeZone = calendar.timeZone
            calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
        }
        let now = calendar.dateComponents([.month, .day], from: date)
        return (now.month ?? 1) * 100 + (now.day ?? 1)
    }

    public func inactiveBundles(on date: Date, calendar: Calendar = .current) -> Set<String> {
        let today = monthDay(date, calendar: calendar)
        return Set(bundleDateRanges.compactMap { $0.value.contains(today) ? nil : $0.key })
    }

    public func eligible(_ assets: [AssetRecord], on date: Date, calendar: Calendar = .current) -> [AssetRecord] {
        eligible(assets, excluding: inactiveBundles(on: date, calendar: calendar))
    }

    /// Resolve once per ID, in index order for equal generations. This also
    /// keeps the graph, audio lookup and the two selection engines in sync.
    public func eligible(_ assets: [AssetRecord], excluding inactive: Set<String>) -> [AssetRecord] {
        var winners: [String: Int] = [:]
        var result: [AssetRecord] = []
        result.reserveCapacity(assets.count)
        for asset in assets {
            let bundle = asset.bundle ?? ""
            guard !inactive.contains(bundle) else { continue }
            if let i = winners[asset.id] {
                if generations[bundle, default: 1] > generations[result[i].bundle ?? "", default: 1] {
                    result[i] = asset
                }
            } else {
                winners[asset.id] = result.count
                result.append(asset)
            }
        }
        return result
    }

    public func customEvents(on date: Date, calendar: Calendar = .current) -> Set<String> {
        guard !customDates.isEmpty else { return [] }
        let today = monthDay(date, calendar: calendar)
        return Set(customDates.compactMap { asset, range in
            guard range.contains(today),
                  bundleDateRanges[asset.bundle ?? ""]?.contains(today) != false else { return nil }
            return asset.id
        })
    }

    /// Existing packs keep the absolute dates in metadata.icmetadata only.
    /// Read unrestricted seasonal definitions once when opening the pack.
    private static func customSeason(for asset: AssetRecord, root: URL) -> MonthDayRange? {
        guard let url = try? containedURL(asset.assetPath + "/metadata.icmetadata", inResolvedRoot: root),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 65536,
              let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let wrapper = plist["relevancyCustomNotableDate"] as? [String: Any],
              let rule = wrapper["_0"] as? [String: Any], rule["eventCategory"] as? String == "season",
              let regions = rule["validRegions"] as? [String], regions.isEmpty else { return nil }
        func endpoint(_ key: String) -> Int? {
            guard let bound = rule[key] as? [String: Any],
                  let absolute = bound["absolute"] as? [String: Any],
                  let parts = absolute["components"] as? [String: Int],
                  let month = parts["month"], let day = parts["day"],
                  (1...12).contains(month), (1...31).contains(day) else { return nil }
            return month * 100 + day
        }
        guard let start = endpoint("startDate"), let end = endpoint("endDate") else { return nil }
        return MonthDayRange(lower: start, upper: end, wholeYear: false)
    }

    /// Parses `"yyyy-MM-dd"` or `"MM-dd"` directly into `month * 100 + day` without
    /// constructing a `DateFormatter` or local-midnight `Date` (which can fail
    /// on DST spring-forward days in timezones that shift at 00:00).
    private static func parseMonthDay(_ text: String) -> Int? {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        if parts.count == 3 {
            guard parts[0].count == 4, let year = Int(parts[0]), year > 0 else { return nil }
        } else if parts.count != 2 { return nil }
        let pair = parts.suffix(2)
        guard let mm = pair.first, let dd = pair.last, mm.count == 2, dd.count == 2,
              let month = Int(mm), (1...12).contains(month),
              let day = Int(dd), (1...31).contains(day) else { return nil }
        return month * 100 + day
    }
}
