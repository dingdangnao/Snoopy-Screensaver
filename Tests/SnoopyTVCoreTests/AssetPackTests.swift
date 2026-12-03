import Foundation
import XCTest
@testable import SnoopyTVCore

final class AssetPackTests: XCTestCase {
    private func fixture(in parent: URL, name: String, media: String = "test") throws -> URL {
        let root = parent.appendingPathComponent(name, isDirectory: true)
        let asset = root.appendingPathComponent("SnoopyAssets/example.icasset", isDirectory: true)
        try FileManager.default.createDirectory(at: asset, withIntermediateDirectories: true)
        try Data(media.utf8).write(to: asset.appendingPathComponent("clip.mov"))
        let record = AssetRecord(id: name, relativePath: "example.icasset",
                                 media: [MediaRecord(name: "clip.mov", relativePath: "example.icasset/clip.mov",
                                                     bytes: media.utf8.count)])
        let index = AssetIndex(schemaVersion: 1, assetRoot: "/obsolete/computer/assets", assetsRoot: nil, assets: [record])
        try JSONEncoder().encode(index).write(to: root.appendingPathComponent("asset-index.json"))
        return root
    }

    private func temporary(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func legacySaver(in directory: URL, name: String = "SNOOPY.saver", logicalBytes: UInt64) throws -> URL {
        let saver = directory.appendingPathComponent(name, isDirectory: true)
        _ = try fixture(in: saver.appendingPathComponent("Contents"), name: "Resources")
        let current = try AssetPackSupport.logicalFileSize(of: saver)
        XCTAssertGreaterThanOrEqual(logicalBytes, current)
        // Sparse padding is outside Resources: migration copies only the tiny
        // real fixture while the bundle genuinely has the requested logical size.
        let padding = saver.appendingPathComponent("Contents/.legacy-size-padding")
        XCTAssertTrue(FileManager.default.createFile(atPath: padding.path, contents: nil))
        let handle = try FileHandle(forWritingTo: padding)
        defer { try? handle.close() }
        try handle.truncate(atOffset: logicalBytes - current)
        return saver
    }

    func testEarlierSupportFolderAdoptsCurrentSpellingAndKeepsItsContents() throws {
        let volume = ProcessInfo.processInfo.environment["SNOOPY_TEST_VOLUME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory
        let parent = volume.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: parent) }
        let manager = FileManager.default
        let earlier = parent.appendingPathComponent("SNOOPY")
        try manager.createDirectory(at: earlier.appendingPathComponent("AssetPack"), withIntermediateDirectories: true)
        try Data("pack".utf8).write(to: earlier.appendingPathComponent("AssetPack/asset-index.json"))
        try Data().write(to: earlier.appendingPathComponent("program-install.lock"))
        // The installer creates the folder and its lock before migrating;
        // only a case-sensitive volume makes that a second folder.
        let current = parent.appendingPathComponent("Snoopy")
        try manager.createDirectory(at: current, withIntermediateDirectories: true)
        try Data().write(to: current.appendingPathComponent("program-install.lock"))

        AssetPackSupport.adoptSupportDirectoryName(in: parent)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: parent.path), ["Snoopy"])
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: current.path).sorted(), ["AssetPack", "program-install.lock"])
        XCTAssertEqual(try Data(contentsOf: current.appendingPathComponent("AssetPack/asset-index.json")), Data("pack".utf8))

        AssetPackSupport.adoptSupportDirectoryName(in: parent)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: parent.path), ["Snoopy"])
        AssetPackSupport.adoptSupportDirectoryName(in: parent.appendingPathComponent("absent"))
    }

    func testLegacyMigrationThresholdUsesStrictDecimalLogicalBytes() throws {
        try temporary { root in
            let threshold = AssetPackSupport.legacyAssetMigrationThreshold
            for size in [threshold - 1, threshold, threshold + 1] {
                let directory = root.appendingPathComponent(String(size))
                let saver = try legacySaver(in: directory, logicalBytes: size)
                XCTAssertEqual(try AssetPackSupport.logicalFileSize(of: saver), size)
                let result = try AssetPackSupport.legacyPackForMigration(in: [directory])
                XCTAssertEqual(result != nil, size > threshold)
                let padding = saver.appendingPathComponent("Contents/.legacy-size-padding")
                let allocated = try padding.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize ?? 0
                XCTAssertLessThan(allocated, 1024 * 1024, "fixture must stay sparse")
            }
        }
    }

    func testLegacyMigrationRequiresExactBundleNames() throws {
        try temporary { root in
            for name in ["SNOOPY.saver", "Snoopy.saver", "snoopy.saver", "SNOOPY-copy.saver", "Snoopy TV.saver"] {
                let directory = root.appendingPathComponent(UUID().uuidString)
                _ = try legacySaver(in: directory, name: name, logicalBytes: 7_000_000_001)
                let found = try AssetPackSupport.legacyPackForMigration(in: [directory])
                XCTAssertEqual(found != nil, ["Snoopy.saver", "SNOOPY.saver"].contains(name), name)
            }
        }
    }

    func testBundledSourceCannotBypassAutomaticMigrationThreshold() throws {
        try temporary { root in
            let bundled = try fixture(in: root, name: "Resources")
            XCTAssertThrowsError(try AssetPackSupport.prepareForInstallation(bundleResourcesURL: bundled,
                externalRoot: root.appendingPathComponent("support/AssetPack"), legacyDirectories: [])) { error in
                guard case AssetPackError.unavailable = error else { return XCTFail("expected missing eligible legacy pack") }
            }
        }
    }

    func testSystemLegacyPackMigratesBeforeProgramReplacementAndKeepsSource() throws {
        try temporary { root in
            let userDirectory = root.appendingPathComponent("user/Library/Screen Savers")
            let systemDirectory = root.appendingPathComponent("Library/Screen Savers")
            _ = try legacySaver(in: userDirectory, logicalBytes: 7_000_000_000)
            let original = try legacySaver(in: systemDirectory, name: "Snoopy.saver", logicalBytes: 7_000_000_001)
            let resources = original.appendingPathComponent("Contents/Resources")
            let oldIndex = try Data(contentsOf: resources.appendingPathComponent("asset-index.json"))
            let external = root.appendingPathComponent("support/AssetPack")
            let migrated = try AssetPackSupport.prepareForInstallation(bundleResourcesURL: nil,
                externalRoot: external, legacyDirectories: [userDirectory, systemDirectory])
            XCTAssertEqual(migrated.assetStore.index.assetRoot, "SnoopyAssets")
            XCTAssertEqual(try Data(contentsOf: resources.appendingPathComponent("asset-index.json")), oldIndex)
            XCTAssertEqual(try AssetPackSupport.logicalFileSize(of: original), 7_000_000_001)
            XCTAssertLessThan(try AssetPackSupport.logicalFileSize(of: external), 4096)
            XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
        }
    }

    func testValidExternalPackSkipsLegacyScanAndRemainsUnchanged() throws {
        try temporary { root in
            let external = try fixture(in: root, name: "external")
            let index = external.appendingPathComponent("asset-index.json")
            let bytes = try Data(contentsOf: index)
            let modified = try index.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            let badDirectory = root.appendingPathComponent("not-a-directory")
            try Data().write(to: badDirectory)
            let pack = try AssetPackSupport.prepareForInstallation(bundleResourcesURL: nil,
                externalRoot: external, legacyDirectories: [badDirectory])
            XCTAssertEqual(pack.origin, .applicationSupport)
            XCTAssertEqual(try Data(contentsOf: index), bytes)
            XCTAssertEqual(try index.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, modified)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".asset-install.lock").path))
        }
    }

    func testBrokenQualifyingLegacyPackFailsInsteadOfAllowingMissingAssets() throws {
        try temporary { root in
            let directory = root.appendingPathComponent("Library/Screen Savers")
            let saver = try legacySaver(in: directory, logicalBytes: 7_000_000_100)
            let media = saver.appendingPathComponent("Contents/Resources/SnoopyAssets/example.icasset/clip.mov")
            try Data("incorrect-size".utf8).write(to: media)
            let external = root.appendingPathComponent("support/AssetPack")
            XCTAssertThrowsError(try AssetPackSupport.prepareForInstallation(bundleResourcesURL: nil,
                externalRoot: external, legacyDirectories: [directory])) { error in
                if case AssetPackError.unavailable = error { XCTFail("damaged legacy migration must not be silently skipped") }
            }
            XCTAssertEqual(try Data(contentsOf: media), Data("incorrect-size".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: external.path))
            let remaining = try FileManager.default.contentsOfDirectory(atPath: external.deletingLastPathComponent().path)
            XCTAssertFalse(remaining.contains { $0.hasPrefix(".AssetPack-") })
        }
    }

    func testLegacySizeAndMigrationNeverFollowEscapingSymlinks() throws {
        try temporary { root in
            let directory = root.appendingPathComponent("Library/Screen Savers")
            let saver = try legacySaver(in: directory, logicalBytes: 7_000_000_001)
            let aliasDirectory = root.appendingPathComponent("alias/Screen Savers")
            try FileManager.default.createDirectory(at: aliasDirectory, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: aliasDirectory.appendingPathComponent("SNOOPY.saver"), withDestinationURL: saver)
            XCTAssertNil(try AssetPackSupport.legacyPackForMigration(in: [aliasDirectory]))
            let tiny = root.appendingPathComponent("tiny")
            try FileManager.default.createDirectory(at: tiny, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: tiny.appendingPathComponent("escape"), withDestinationURL: saver)
            XCTAssertEqual(try AssetPackSupport.logicalFileSize(of: tiny), 0)
            let resources = saver.appendingPathComponent("Contents/Resources")
            try FileManager.default.createSymbolicLink(at: resources.appendingPathComponent("unindexed-escape"), withDestinationURL: tiny)
            XCTAssertThrowsError(try AssetPackSupport.legacyPackForMigration(in: [directory]))
            XCTAssertTrue(FileManager.default.fileExists(atPath: saver.path))
        }
    }

    func testExternalPackPrecedesBundledAssetsAndInvalidPackFallsBack() throws {
        try temporary { root in
            let external = try fixture(in: root, name: "external")
            let bundled = try fixture(in: root, name: "bundle")
            let first = AssetPackSupport.resolve(bundleResourcesURL: bundled, externalRoot: external)
            XCTAssertEqual(first?.origin, .applicationSupport)
            XCTAssertEqual(first?.assetStore.index.assets.first?.id, "external")
            try FileManager.default.removeItem(at: external.appendingPathComponent("SnoopyAssets/example.icasset/clip.mov"))
            XCTAssertEqual(AssetPackSupport.resolve(bundleResourcesURL: bundled, externalRoot: external)?.origin, .bundled)
        }
    }

    func testConfiguredLegacyIndexAndSourceFallback() throws {
        try temporary { root in
            let legacy = try fixture(in: root, name: "legacy")
            let absent = root.appendingPathComponent("absent")
            let configured = AssetPackSupport.resolve(bundleResourcesURL: nil,
                configuredIndexURL: legacy.appendingPathComponent("asset-index.json"), externalRoot: absent)
            XCTAssertEqual(configured?.origin, .configured)
            let source = AssetPackSupport.resolve(bundleResourcesURL: nil, sourceResourcesURL: legacy, externalRoot: absent)
            XCTAssertEqual(source?.origin, .source)
        }
    }

    func testFirstMigrationCreatesPortablePackAndAppUpdateLeavesItUntouched() throws {
        try temporary { root in
            let source = try fixture(in: root, name: "source")
            let external = root.appendingPathComponent("support/AssetPack")
            let pack = try AssetPackSupport.prepareForInstallation(bundleResourcesURL: nil,
                sourceResourcesURL: source, externalRoot: external)
            XCTAssertEqual(pack.assetStore.index.assetRoot, "SnoopyAssets")
            let before = try Data(contentsOf: pack.indexURL)
            let metadata = try pack.indexURL.resourceValues(forKeys: [.contentModificationDateKey])
            // An ordinary app update does not even require the old source.
            try FileManager.default.removeItem(at: source)
            let same = try AssetPackSupport.prepareForInstallation(bundleResourcesURL: nil,
                sourceResourcesURL: source, externalRoot: external)
            XCTAssertEqual(try Data(contentsOf: same.indexURL), before)
            XCTAssertEqual(try same.indexURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                           metadata.contentModificationDate)
        }
    }

    func testExplicitUpdateAtomicallyReplacesPackAndRetainsBackup() throws {
        try temporary { root in
            let first = try fixture(in: root, name: "first")
            let second = try fixture(in: root, name: "second", media: "second")
            let external = root.appendingPathComponent("support/AssetPack")
            try AssetPackSupport.prepareForInstallation(bundleResourcesURL: nil,
                sourceResourcesURL: first, externalRoot: external)
            let updated = try AssetPackSupport.prepareForInstallation(bundleResourcesURL: nil,
                sourceResourcesURL: second, updateAssets: true, externalRoot: external)
            XCTAssertEqual(updated.assetStore.index.assets.first?.id, "second")
            let backups = try FileManager.default.contentsOfDirectory(
                at: external.deletingLastPathComponent().appendingPathComponent("Backups"), includingPropertiesForKeys: nil)
            XCTAssertEqual(backups.count, 1)
            XCTAssertEqual(try AssetStore(indexURL: backups[0].appendingPathComponent("asset-index.json")).index.assets.first?.id, "first")
        }
    }

    func testBrokenUpdatePreservesCurrentPack() throws {
        try temporary { root in
            let source = try fixture(in: root, name: "source")
            let broken = try fixture(in: root, name: "broken")
            let external = root.appendingPathComponent("support/AssetPack")
            let initial = try AssetPackSupport.prepareForInstallation(bundleResourcesURL: nil,
                sourceResourcesURL: source, externalRoot: external)
            let before = try Data(contentsOf: initial.indexURL)
            try Data("bad-size".utf8).write(to: broken.appendingPathComponent("SnoopyAssets/example.icasset/clip.mov"))
            XCTAssertThrowsError(try AssetPackSupport.prepareForInstallation(bundleResourcesURL: nil,
                sourceResourcesURL: broken, updateAssets: true, externalRoot: external))
            XCTAssertEqual(try Data(contentsOf: initial.indexURL), before)
            XCTAssertEqual(AssetPackSupport.resolve(bundleResourcesURL: nil, externalRoot: external)?.origin, .applicationSupport)
        }
    }

    func testTraversalAndEscapingSymlinksAreRejected() throws {
        try temporary { root in
            XCTAssertThrowsError(try AssetStore.containedURL("../escape", in: root))
            XCTAssertThrowsError(try AssetStore.containedURL("/escape", in: root))
            let pack = try fixture(in: root, name: "pack")
            let outside = root.appendingPathComponent("outside.mov")
            try Data("test".utf8).write(to: outside)
            let media = pack.appendingPathComponent("SnoopyAssets/example.icasset/clip.mov")
            try FileManager.default.removeItem(at: media)
            try FileManager.default.createSymbolicLink(at: media, withDestinationURL: outside)
            XCTAssertNil(AssetPackSupport.resolve(bundleResourcesURL: nil, externalRoot: pack))
        }
    }

    func testIncompleteProxyPackIsRejected() throws {
        try temporary { root in
            let pack = try fixture(in: root, name: "pack")
            let derived = pack.appendingPathComponent("DerivedMedia")
            try FileManager.default.createDirectory(at: derived, withIntermediateDirectories: true)
            let index = DerivedMediaIndex(encoderVersion: "test", proxies: [
                DerivedMediaProxy(assetID: "pack", baseName: "clip", relativePath: "missing.mov", sourceDigest: "test",
                                  frameCount: 3, framesPerSecond: 24, width: 8, height: 8, containsAlpha: true, codec: "hevc")
            ])
            try JSONEncoder().encode(index).write(to: derived.appendingPathComponent("derived-media-index.json"))
            XCTAssertNil(AssetPackSupport.resolve(bundleResourcesURL: nil, externalRoot: pack))
        }
    }
}
