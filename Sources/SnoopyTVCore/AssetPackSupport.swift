import Foundation
#if canImport(Darwin)
import Darwin
#endif

public struct AssetPackLocation: Sendable {
    public enum Origin: String, Sendable { case applicationSupport, bundled, configured, source }
    public let indexURL: URL
    public let assetsRoot: URL
    public let derivedMediaRoot: URL?
    public let origin: Origin
    public let assetStore: AssetStore
    public let derivedMediaStore: DerivedMediaStore?

    public init(indexURL: URL, assetsRoot: URL, derivedMediaRoot: URL?,
                origin: Origin, assetStore: AssetStore, derivedMediaStore: DerivedMediaStore? = nil) {
        self.indexURL = indexURL
        self.assetsRoot = assetsRoot
        self.derivedMediaRoot = derivedMediaRoot
        self.origin = origin
        self.assetStore = assetStore
        self.derivedMediaStore = derivedMediaStore
    }
}

public enum AssetPackError: Error, LocalizedError {
    case unavailable
    case invalidFile(String)
    case installationInProgress
    case atomicReplacementFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .unavailable: return L("未找到完整素材包")
        case .invalidFile(let name): return String(format: L("素材文件缺失或无效：%@"), name)
        case .installationInProgress: return L("素材包正在安装")
        case .atomicReplacementFailed(let code): return String(format: L("素材包替换失败（%ld）"), Int(code))
        }
    }
}

/// Shared by the saver and its companion. Installation is explicit and runs
/// outside playback; merely resolving a pack never copies or modifies files.
public enum AssetPackSupport {
    public static let userHomeURL: URL = {
        #if canImport(Darwin)
        // ScreenSaver hosts may substitute a container HOME. The companion and
        // plug-in must still agree on the actual user's Application Support.
        if let home = getpwuid(getuid())?.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: home), isDirectory: true)
        }
        #endif
        return FileManager.default.homeDirectoryForCurrentUser
    }()

    /// Earlier versions named this folder "SNOOPY". Only a case-sensitive
    /// volume tells the two apart; there an earlier installation's folder
    /// stays in use until the installer has renamed it.
    public static let supportDirectory: URL = {
        let parent = userHomeURL.appendingPathComponent("Library/Application Support", isDirectory: true)
        let current = parent.appendingPathComponent("Snoopy", isDirectory: true)
        let earlier = parent.appendingPathComponent("SNOOPY", isDirectory: true)
        let manager = FileManager.default
        return !manager.fileExists(atPath: current.path) && manager.fileExists(atPath: earlier.path) ? earlier : current
    }()

    public static let defaultRoot = supportDirectory.appendingPathComponent("AssetPack", isDirectory: true)

    /// Gives an earlier installation's "SNOOPY" folder the current spelling.
    /// Run by the installer before programs are replaced.
    public static func adoptSupportDirectoryName(in applicationSupport: URL? = nil) {
        let parent = applicationSupport
            ?? userHomeURL.appendingPathComponent("Library/Application Support", isDirectory: true)
        let manager = FileManager.default
        guard let names = try? manager.contentsOfDirectory(atPath: parent.path), names.contains("SNOOPY") else { return }
        let earlier = parent.appendingPathComponent("SNOOPY", isDirectory: true)
        let current = parent.appendingPathComponent("Snoopy", isDirectory: true)
        guard names.contains("Snoopy") else {
            // One atomic rename, also where only the case changes; programs
            // that are still running keep resolving either spelling.
            _ = rename(earlier.path, current.path)
            return
        }
        // A case-sensitive volume holds both folders. The installer has just
        // created the new one, so an empty lock file can exist twice.
        for name in (try? manager.contentsOfDirectory(atPath: earlier.path)) ?? [] {
            let source = earlier.appendingPathComponent(name)
            if !manager.fileExists(atPath: current.appendingPathComponent(name).path) {
                try? manager.moveItem(at: source, to: current.appendingPathComponent(name))
            } else if let values = try? source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      values.isRegularFile == true, values.fileSize == 0 {
                try? manager.removeItem(at: source)
            }
        }
        _ = rmdir(earlier.path)
    }

    public static var runtimeRoot: URL {
        ProcessInfo.processInfo.environment["SNOOPY_ASSET_PACK_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? defaultRoot
    }

    /// Where the downloaded pack goes: it unzips to a folder named AssetPack,
    /// which belongs in the folder above `runtimeRoot`. Pointing people at
    /// `runtimeRoot` itself put AssetPack inside AssetPack.
    public static var placementDirectory: URL {
        runtimeRoot.deletingLastPathComponent()
    }

    static let legacyAssetMigrationThreshold: UInt64 = 7_000_000_000
    static var legacyScreenSaverDirectories: [URL] {
        [userHomeURL.appendingPathComponent("Library/Screen Savers", isDirectory: true),
         URL(fileURLWithPath: "/Library/Screen Savers", isDirectory: true)]
    }

    /// Finder uses decimal GB. Count logical regular-file lengths, including
    /// hidden files and package contents, without following symbolic links.
    static func logicalFileSize(of directory: URL, rejectSymlinks: Bool = false) throws -> UInt64 {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let root = try directory.resourceValues(forKeys: keys)
        guard root.isDirectory == true, root.isSymbolicLink != true else {
            throw AssetPackError.invalidFile(directory.lastPathComponent)
        }
        var size: UInt64 = 0
        var pending = [directory]
        while let parent = pending.popLast() {
            let entries = try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: Array(keys))
            for file in entries {
                let values = try file.resourceValues(forKeys: keys)
                if values.isSymbolicLink == true {
                    if rejectSymlinks { throw AssetPackError.invalidFile(file.lastPathComponent) }
                    continue
                }
                if values.isDirectory == true {
                    pending.append(file)
                } else if values.isRegularFile == true, let bytes = values.fileSize, bytes >= 0 {
                    let (next, overflow) = size.addingReportingOverflow(UInt64(bytes))
                    guard !overflow else { throw AssetPackError.invalidFile(directory.lastPathComponent) }
                    size = next
                } else if rejectSymlinks {
                    throw AssetPackError.invalidFile(file.lastPathComponent)
                }
            }
        }
        return size
    }

    /// Only the two original bundle names above 7 GB qualify for automatic
    /// migration. A qualifying but damaged pack must fail the update, rather
    /// than being reported as a first installation without assets.
    static func legacyPackForMigration(in directories: [URL]) throws -> AssetPackLocation? {
        let manager = FileManager.default
        for directory in directories {
            guard manager.fileExists(atPath: directory.path) else { continue }
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else {
                throw AssetPackError.invalidFile(directory.path)
            }
            let candidates = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey])
                .filter { ["Snoopy.saver", "SNOOPY.saver"].contains($0.lastPathComponent) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for saver in candidates {
                guard try saver.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { continue }
                guard try logicalFileSize(of: saver) > legacyAssetMigrationThreshold else { continue }
                let resources = try AssetStore.containedURL("Contents/Resources", in: saver)
                _ = try logicalFileSize(of: resources, rejectSymlinks: true)
                return try inspect(root: resources, origin: .source)
            }
        }
        return nil
    }

    /// Settings and playback must agree on whether usable media is available.
    /// Inspecting a pack never installs, migrates, or modifies it.
    public static func resolveForPlayback(bundleResourcesURL: URL?, sourceRootURL: URL? = nil) -> AssetPackLocation? {
        let environment = ProcessInfo.processInfo.environment
        let allowSource: Bool
        #if DEBUG
        allowSource = environment["SNOOPY_DISABLE_SOURCE_ASSETS"] != "1"
        #else
        allowSource = environment["SNOOPY_ALLOW_SOURCE_ASSETS"] == "1"
            && environment["SNOOPY_DISABLE_SOURCE_ASSETS"] != "1"
        #endif
        let configured = SnoopyPreferences.defaults.string(forKey: SnoopyPreferences.assetIndexPathKey)
            .map { URL(fileURLWithPath: $0) }
        return resolve(
            bundleResourcesURL: bundleResourcesURL, configuredIndexURL: configured,
            sourceResourcesURL: allowSource ? sourceRootURL?.appendingPathComponent("Resources") : nil,
            sourceDerivedMediaURL: allowSource ? sourceRootURL?.appendingPathComponent(".derived-media") : nil,
            externalRoot: runtimeRoot
        )
    }

    public static func resolve(
        bundleResourcesURL: URL?, configuredIndexURL: URL? = nil,
        sourceResourcesURL: URL? = nil, sourceDerivedMediaURL: URL? = nil,
        externalRoot: URL = defaultRoot
    ) -> AssetPackLocation? {
        if let external = try? inspect(root: externalRoot, origin: .applicationSupport) { return external }
        if let bundleResourcesURL,
           let bundled = try? inspect(root: bundleResourcesURL, origin: .bundled) { return bundled }
        if let configuredIndexURL,
           let configured = try? inspect(indexURL: configuredIndexURL, origin: .configured) { return configured }
        if let sourceResourcesURL,
           let source = try? inspect(root: sourceResourcesURL, origin: .source,
                                     derivedOverride: sourceDerivedMediaURL) { return source }
        return nil
    }

    /// Keeps a valid installed pack byte-for-byte unchanged on program updates.
    /// A fresh/explicit pack update is staged and validated before the atomic
    /// switch; the previous pack is retained in Snoopy/Backups.
    @discardableResult
    public static func prepareForInstallation(
        bundleResourcesURL: URL?, sourceResourcesURL: URL? = nil,
        sourceDerivedMediaURL: URL? = nil, updateAssets: Bool = false,
        externalRoot: URL = defaultRoot,
        legacyDirectories: [URL]? = nil
    ) throws -> AssetPackLocation {
        if !updateAssets, let current = try? inspect(root: externalRoot, origin: .applicationSupport) {
            return current
        }
        let manager = FileManager.default
        let parent = externalRoot.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let lockURL = parent.appendingPathComponent(".asset-install.lock")
        #if canImport(Darwin)
        let descriptor = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw AssetPackError.installationInProgress }
        defer { flock(descriptor, LOCK_UN) }
        #endif
        // Another installer may have completed between validation and locking.
        if !updateAssets, let current = try? inspect(root: externalRoot, origin: .applicationSupport) {
            return current
        }
        let source: AssetPackLocation
        if let sourceResourcesURL {
            _ = try logicalFileSize(of: sourceResourcesURL, rejectSymlinks: true)
            source = try inspect(root: sourceResourcesURL, origin: .source, derivedOverride: sourceDerivedMediaURL)
        } else {
            guard let found = try legacyPackForMigration(in: legacyDirectories ?? legacyScreenSaverDirectories)
                else { throw AssetPackError.unavailable }
            source = found
        }

        let staging = parent.appendingPathComponent(".AssetPack-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        var removeStaging = true
        defer { if removeStaging { try? manager.removeItem(at: staging) } }
        try manager.copyItem(at: source.assetsRoot, to: staging.appendingPathComponent("SnoopyAssets"))
        // Replace legacy machine-specific roots with a portable relative root.
        // Preserve metadata not understood by this program version.
        guard var portable = try JSONSerialization.jsonObject(with: Data(contentsOf: source.indexURL)) as? [String: Any] else {
            throw AssetPackError.invalidFile("asset-index.json")
        }
        portable["assetRoot"] = "SnoopyAssets"
        portable.removeValue(forKey: "assetsRoot")
        try JSONSerialization.data(withJSONObject: portable, options: [.sortedKeys])
            .write(to: staging.appendingPathComponent("asset-index.json"), options: .atomic)
        if let derived = source.derivedMediaRoot {
            _ = try logicalFileSize(of: derived, rejectSymlinks: true)
            try manager.copyItem(at: derived, to: staging.appendingPathComponent("DerivedMedia"))
        }
        _ = try logicalFileSize(of: staging, rejectSymlinks: true)
        _ = try inspect(root: staging, origin: .applicationSupport)
        if manager.fileExists(atPath: externalRoot.path) {
            // Keep backups outside Screen Savers so the host never discovers
            // an old executable or an incomplete replacement during an update.
            let backups = parent.appendingPathComponent("Backups", isDirectory: true)
            try manager.createDirectory(at: backups, withIntermediateDirectories: true)
            let backup = backups.appendingPathComponent("AssetPack-\(UUID().uuidString)", isDirectory: true)
            #if canImport(Darwin)
            guard renamex_np(staging.path, externalRoot.path, UInt32(RENAME_SWAP)) == 0 else {
                throw AssetPackError.atomicReplacementFailed(errno)
            }
            // After RENAME_SWAP the staging name points to the old pack. If a
            // backup move fails, swap back so the deferred cleanup is safe.
            do { try manager.moveItem(at: staging, to: backup) }
            catch {
                if renamex_np(staging.path, externalRoot.path, UInt32(RENAME_SWAP)) != 0 {
                    // Preserve both directories if rollback itself fails.
                    removeStaging = false
                    throw AssetPackError.atomicReplacementFailed(errno)
                }
                throw error
            }
            #else
            try manager.moveItem(at: externalRoot, to: backup)
            do { try manager.moveItem(at: staging, to: externalRoot) }
            catch { try? manager.moveItem(at: backup, to: externalRoot); throw error }
            #endif
        } else {
            try manager.moveItem(at: staging, to: externalRoot)
        }
        return try inspect(root: externalRoot, origin: .applicationSupport)
    }

    private static func inspect(root: URL, origin: AssetPackLocation.Origin,
                                derivedOverride: URL? = nil) throws -> AssetPackLocation {
        guard (try? root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])).map({
            $0.isDirectory == true && $0.isSymbolicLink != true
        }) == true else { throw AssetPackError.invalidFile(root.lastPathComponent) }
        let assets = root.appendingPathComponent("SnoopyAssets", isDirectory: true)
        guard (try? assets.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])).map({
            $0.isDirectory == true && $0.isSymbolicLink != true
        }) == true else { throw AssetPackError.invalidFile("SnoopyAssets") }
        return try inspect(indexURL: AssetStore.containedURL("asset-index.json", in: root),
                           assetsOverride: assets, origin: origin, derivedOverride: derivedOverride)
    }

    private static func inspect(indexURL: URL, assetsOverride: URL? = nil,
                                origin: AssetPackLocation.Origin,
                                derivedOverride: URL? = nil) throws -> AssetPackLocation {
        let store = try AssetStore(indexURL: indexURL, assetsRootOverride: assetsOverride)
        let playable = store.playableAssets()
        guard !playable.isEmpty else { throw IndexStoreError.noPlayableAssets }
        let manager = FileManager.default
        let entryKeys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let entryKeySet = Set(entryKeys)
        let resolvedAssetsRoot = store.resolvedAssetsRoot
        for asset in store.index.assets {
            let directory = try store.url(for: asset)
            let entries: [URL]
            do {
                entries = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: entryKeys)
            } catch {
                throw AssetPackError.invalidFile(asset.assetPath)
            }
            var directEntries: [String: URLResourceValues] = [:]
            directEntries.reserveCapacity(entries.count)
            for entry in entries {
                if let values = try? entry.resourceValues(forKeys: entryKeySet) {
                    directEntries[entry.lastPathComponent] = values
                }
            }
            var files: [String: Int?] = [:]
            for media in asset.media ?? [] {
                if let name = media.name { files[name] = .some(media.bytes) }
                if let relative = media.relativePath {
                    _ = try AssetStore.containedURL(relative, inResolvedRoot: resolvedAssetsRoot)
                }
            }
            for sprite in asset.sprites {
                // Record sprite.media (with expected byte lengths) before
                // sprite.mediaFiles so byte-size checks are never shadowed.
                for media in sprite.media ?? [] {
                    if let name = media.name, (files[name] ?? nil) == nil { files[name] = .some(media.bytes) }
                    if let relative = media.relativePath {
                        _ = try AssetStore.containedURL(relative, inResolvedRoot: resolvedAssetsRoot)
                    }
                }
                for name in sprite.mediaFiles ?? [] where files[name] == nil { files[name] = .some(nil) }
            }
            for (name, expectedBytes) in files {
                if !name.isEmpty, !name.contains("/"), !name.contains("\0"),
                   name != ".", name != "..",
                   let values = directEntries[name], values.isSymbolicLink != true {
                    guard values.isRegularFile == true,
                          expectedBytes == nil || values.fileSize == expectedBytes else {
                        throw AssetPackError.invalidFile(name)
                    }
                } else {
                    let url = try AssetStore.containedURL(name, inResolvedRoot: directory)
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    guard values.isRegularFile == true,
                          expectedBytes == nil || values.fileSize == expectedBytes else {
                        throw AssetPackError.invalidFile(name)
                    }
                }
            }
        }
        let derived = derivedOverride ?? indexURL.deletingLastPathComponent().appendingPathComponent("DerivedMedia")
        let derivedRoot: URL?
        let verifiedDerivedStore: DerivedMediaStore?
        if let proxyStore = DerivedMediaStore(root: derived), !proxyStore.index.proxies.isEmpty {
            guard (try? derived.resourceValues(forKeys: [.isSymbolicLinkKey])).map({ $0.isSymbolicLink != true }) == true else {
                throw AssetPackError.invalidFile("DerivedMedia")
            }
            let resolvedDerived = derived.standardizedFileURL.resolvingSymlinksInPath()
            for proxy in proxyStore.index.proxies {
                let file = try AssetStore.containedURL(proxy.relativePath, inResolvedRoot: resolvedDerived)
                guard (try? file.resourceValues(forKeys: [.isRegularFileKey])).map({ $0.isRegularFile == true }) == true else {
                    throw AssetPackError.invalidFile(proxy.relativePath)
                }
            }
            derivedRoot = derived
            verifiedDerivedStore = proxyStore
        } else {
            derivedRoot = nil
            verifiedDerivedStore = nil
        }
        return AssetPackLocation(indexURL: indexURL, assetsRoot: store.assetsRoot,
                                 derivedMediaRoot: derivedRoot, origin: origin,
                                 assetStore: store, derivedMediaStore: verifiedDerivedStore)
    }
}
