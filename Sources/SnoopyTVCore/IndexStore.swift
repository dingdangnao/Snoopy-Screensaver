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
    public let indexURL: URL
    public let assetsRoot: URL
    public let index: AssetIndex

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
        self.index = Self.installedGeneration(of: decoded, assetsRoot: self.assetsRoot)
    }

    /// One index describes every known bundle of both asset generations. A
    /// pack may hold any subset of them, so records of bundles that are not
    /// installed are dropped, and where the silent `idlechara_bundle*` and
    /// the tvOS 27.3 `BDL_*` generation both ship an ID the newer copy wins.
    /// Copies within one generation (seasonal bundles) are kept as authored.
    static func installedGeneration(of index: AssetIndex, assetsRoot: URL) -> AssetIndex {
        var installedBundles: [String: Bool] = [:]
        let installed = index.assets.filter { asset in
            guard let bundle = asset.bundle, !bundle.isEmpty, !bundle.contains("/") else { return true }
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
        try Self.containedURL(asset.assetPath, in: assetsRoot)
    }

    /// Resolve both lexical traversal and symlinks before allowing an indexed
    /// path. Asset packs can be unpacked by the user, outside the signed bundle.
    public static func containedURL(_ relative: String, in root: URL) throws -> URL {
        let components = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.contains("\0"),
              !components.contains(".."), !components.contains("."), !components.contains("") else {
            throw IndexStoreError.invalidAssetPath(relative)
        }
        let resolvedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = root.appendingPathComponent(relative).standardizedFileURL.resolvingSymlinksInPath()
        guard candidate.path.hasPrefix(resolvedRoot.path + "/") else {
            throw IndexStoreError.invalidAssetPath(relative)
        }
        return candidate
    }

    public func playableAssets() -> [AssetRecord] {
        index.assets.filter { asset in
            guard asset.integrity?.valid != false, !asset.isAudioOnly else { return false }
            if let media = asset.media, !media.isEmpty { return true }
            return asset.sprites.contains { sprite in
                if let media = sprite.media, !media.isEmpty { return true }
                return !(sprite.mediaFiles ?? []).isEmpty
            }
        }
    }

    public func activeScenes() -> [AssetRecord] {
        playableAssets().filter { $0.kind == "activeScene" }
    }

    public func eligible(_ assets: [AssetRecord], on date: Date, calendar: Calendar = .current) -> [AssetRecord] {
        let byName = Dictionary((index.bundles ?? []).map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        return assets.filter { asset in
            guard let name = asset.bundle, let bundle = byName[name], let range = bundle.activeDateRange else { return true }
            return Self.contains(date, range: range, calendar: calendar)
        }
    }

    private static func contains(_ date: Date, range: DateRange, calendar: Calendar) -> Bool {
        var calendar = calendar
        if calendar.identifier != .gregorian {
            let timeZone = calendar.timeZone
            calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
        }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        guard let startText = range.startDate, let endText = range.endDate,
              let start = formatter.date(from: startText), let end = formatter.date(from: endText) else { return true }

        // Apple refreshes dated bundles each year. For an offline historical
        // index, repeat the same month/day window so seasonal scenes remain
        // useful instead of expiring permanently.
        let now = calendar.dateComponents([.month, .day], from: date)
        let startMD = calendar.dateComponents([.month, .day], from: start)
        let endMD = calendar.dateComponents([.month, .day], from: end)
        let value = (now.month ?? 1) * 100 + (now.day ?? 1)
        let lower = (startMD.month ?? 1) * 100 + (startMD.day ?? 1)
        let upper = (endMD.month ?? 1) * 100 + (endMD.day ?? 1)
        return lower < upper ? (value >= lower && value < upper) : (value >= lower || value < upper)
    }
}
