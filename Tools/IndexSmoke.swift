import Foundation

/// Validates an installed asset pack of either generation (the silent
/// `idlechara_bundle*` bundles, the tvOS 27.3 `BDL_*` bundles, or both)
/// without assuming one particular inventory.
@main
struct IndexSmoke {
    static func main() {
        do {
            let failures = try validate()
            guard failures.isEmpty else {
                fflush(stdout)
                for failure in failures { FileHandle.standardError.write(Data("index smoke FAILED: \(failure)\n".utf8)) }
                exit(1)
            }
        } catch {
            FileHandle.standardError.write(Data("index smoke FAILED: \(error.localizedDescription)\n".utf8))
            exit(2)
        }
    }

    /// Prints the inventory and returns every violated invariant.
    private static func validate() throws -> [String] {
        guard CommandLine.arguments.count == 2 else {
            throw NSError(domain: "IndexSmoke", code: 2, userInfo: [NSLocalizedDescriptionKey: "usage: IndexSmoke <asset-index.json>"])
        }
        let indexURL = URL(fileURLWithPath: CommandLine.arguments[1])
        let bundledRoot = indexURL.deletingLastPathComponent().appendingPathComponent("SnoopyAssets")
        let listed = try JSONDecoder().decode(AssetIndex.self, from: Data(contentsOf: indexURL))
        let store = try AssetStore(indexURL: indexURL, assetsRootOverride: bundledRoot)
        let assets = store.index.assets
        let playable = store.playableAssets()
        let activeScenes = store.activeScenes()
        let uniqueIDs = Set(assets.map(\.id))
        let spriteAudio = assets.filter { $0.audio != nil }
        let ambientBeds = assets.filter { $0.ambientBed != nil }
        let installed = Dictionary(grouping: assets, by: { $0.bundle ?? "(no bundle)" }).mapValues(\.count)
        let listedBundles = Set((listed.bundles ?? []).map(\.name)).union(listed.assets.compactMap(\.bundle))
        let absent = listedBundles.subtracting(installed.keys).sorted()
        let hasNewGeneration = assets.contains { $0.bundle?.hasPrefix("BDL_") == true }
        var failures: [String] = []
        func examples(_ values: [String]) -> String {
            values.prefix(5).joined(separator: ", ") + (values.count > 5 ? ", … (\(values.count))" : "")
        }

        // A pack the saver could not play at all.
        let playableKinds = Set(playable.map(\.kind))
        if assets.isEmpty { failures.append("no record belongs to an installed bundle") }
        if playable.isEmpty { failures.append("no playable asset") }
        for kind in ["activeScene", "idleScene", "characterBasePose"] where !playableKinds.contains(kind) {
            failures.append("no playable \(kind)")
        }

        // Every record that survived generation filtering is on disk.
        let missingDirectories = assets.filter { asset in
            var isDirectory: ObjCBool = false
            guard let url = try? store.url(for: asset) else { return true }
            return !FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) || !isDirectory.boolValue
        }.map(\.assetPath)
        if !missingDirectories.isEmpty { failures.append("missing asset directories: \(examples(missingDirectories))") }

        // An ID never mixes the silent and the tvOS 27.3 generation.
        let majors = Dictionary((listed.bundles ?? []).map { ($0.name, $0.compatibilityVersion?.major ?? 1) },
                                uniquingKeysWith: { first, _ in first })
        let mixed = Dictionary(grouping: assets, by: \.id).filter { _, copies in
            Set(copies.map { $0.bundle.flatMap { majors[$0] } ?? 1 }).count > 1
                || Set(copies.map { $0.bundle?.hasPrefix("BDL_") == true }).count > 1
        }.keys.sorted()
        if !mixed.isEmpty { failures.append("IDs present in two generations: \(examples(mixed))") }

        // Sound records never join a visual pool.
        let audiblePlayable = playable.filter { $0.isAudioOnly || $0.audio != nil || $0.ambientBed != nil }.map(\.id)
        if !audiblePlayable.isEmpty { failures.append("audio-only records are playable: \(examples(audiblePlayable))") }

        // Every sound file named by the index exists.
        var audioFiles = 0
        var missingAudio: [String] = []
        for asset in spriteAudio + ambientBeds {
            let variants = (asset.audio?.clips.flatMap(\.variants) ?? []) + (asset.ambientBed?.variants ?? [])
            if variants.isEmpty { missingAudio.append(asset.id + " (no variants)") }
            for name in variants {
                audioFiles += 1
                guard let directory = try? store.url(for: asset),
                      let url = try? AssetStore.containedURL(name, in: directory),
                      (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else {
                    missingAudio.append(asset.assetPath + "/" + name)
                    continue
                }
            }
        }
        if !missingAudio.isEmpty { failures.append("missing audio variants: \(examples(missingAudio))") }
        let orphans = spriteAudio.filter { !uniqueIDs.contains($0.audio?.parentItemID ?? "") }.map(\.id)
        if hasNewGeneration {
            if spriteAudio.isEmpty { failures.append("BDL_ bundles are installed but no record carries audio") }
            if SpriteAudioCatalog(store: store).isEmpty { failures.append("BDL_ bundles are installed but the sprite audio catalog is empty") }
        }

        print("""
        index: \(indexURL.path)
          records: \(assets.count) after generation filtering (\(listed.assets.count) listed), \(uniqueIDs.count) unique IDs
          playable: \(playable.count), active scenes: \(activeScenes.count)
          audio records: \(spriteAudio.count), ambient beds: \(ambientBeds.count), audio files: \(audioFiles)\
        \(orphans.isEmpty ? "" : ", audio without installed parent: \(orphans.count)")
          installed bundles (\(installed.count)): \(installed.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
          listed but not installed: \(absent.isEmpty ? "none" : absent.joined(separator: ", "))
        """)
        if failures.isEmpty {
            print("index smoke OK: \(assets.count) indexed, \(uniqueIDs.count) unique IDs, \(playable.count) media assets, "
                  + "\(activeScenes.count) active scenes, \(spriteAudio.count) audio records, \(ambientBeds.count) ambient beds")
        }
        return failures
    }
}
