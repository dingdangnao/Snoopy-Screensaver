import Foundation
import XCTest
@testable import SnoopyTVCore

final class AudioTests: XCTestCase {
    private static let oldBundle = "idlechara_bundle0_4K_v9"
    private static let newBundle = "BDL_000_CORE_4K_v22"
    private static let seasonalA = "idlechara_bundle2_4K_v4"
    private static let seasonalB = "idlechara_bundle8_4K_v1"
    private static let oldBundles: Set<String> = [oldBundle, seasonalA, seasonalB]
    private static let bundles: [BundleRecord] =
        [BundleRecord(name: newBundle, preferredOrder: 1, compatibilityVersion: CompatibilityVersionRecord(major: 4, minor: 0))]
        + [oldBundle, seasonalA, seasonalB].map {
            BundleRecord(name: $0, compatibilityVersion: CompatibilityVersionRecord(major: 1, minor: 0))
        }
    private static let sceneLocations = ["backyard", "publicPark", "woodlands"]

    private var oldBundle: String { Self.oldBundle }
    private var newBundle: String { Self.newBundle }

    // MARK: Fixtures

    private func temporary(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func relevancy(info: [JSONValue] = [], dependencies: [JSONValue] = [], exclusions: [JSONValue] = []) -> JSONValue {
        .object(["dependencies": .array(dependencies), "exclusions": .array(exclusions), "info": .array(info)])
    }

    private func clauses(_ key: String, _ field: String, _ values: [String]) -> [JSONValue] {
        values.map { .object([key: .object([field: .string($0)])]) }
    }
    private func events(_ values: String...) -> [JSONValue] { clauses("calendar", "event", values) }
    private func dayParts(_ values: String...) -> [JSONValue] { clauses("timeOfDay", "timeOfDay", values) }
    private func located(_ values: String...) -> [JSONValue] { clauses("sceneLocation", "sceneLocation", values) }
    private func idleSceneRule(_ locations: [String]) -> [JSONValue] {
        locations.isEmpty ? [] : [.object(["category": .string("idleScene"),
                                           "info": .array(clauses("sceneLocation", "sceneLocation", locations))])]
    }

    private func file(_ name: String, in path: String) -> MediaRecord {
        MediaRecord(name: name, relativePath: path + "/" + name,
                    suffix: "." + (name.split(separator: ".").last.map(String.init) ?? ""), bytes: name.utf8.count)
    }

    private func video(_ id: String, in bundle: String?, kind: String = "characterAdditionalPose",
                       info: [JSONValue] = []) -> AssetRecord {
        let path = (bundle.map { $0 + "/" } ?? "") + id + ".icasset"
        let name = id + "_Loop"
        return AssetRecord(
            id: id, bundle: bundle, relativePath: path, metadataType: kind, relevancyData: relevancy(info: info),
            sprites: [SpriteRecord(spriteType: "video", assetBaseName: name, assetSize: [1920, 1080], frameIndexDigitCount: 2,
                                   mediaFiles: [name + ".mov"], endBehavior: "loop", plane: "foregroundCharacter", phase: "loop")],
            media: [file(name + ".mov", in: path)], integrity: IntegrityRecord(valid: true))
    }

    private func scene(_ id: String, at location: String?, info: [JSONValue] = []) -> AssetRecord {
        video(id, in: location == nil ? oldBundle : newBundle, kind: "idleScene",
              info: info + (location.map { located($0) } ?? []))
    }

    private func spriteAudio(for parent: String, in bundle: String, clips: [(sprite: String, variants: [String])],
                             valid: Bool = true) -> AssetRecord {
        let id = parent + "_MX", path = bundle + "/" + id + ".icasset"
        return AssetRecord(
            id: id, bundle: bundle, relativePath: path, metadataType: "spriteContainerAudio", relevancyData: relevancy(),
            media: clips.flatMap(\.variants).filter { !$0.isEmpty && !$0.contains("/") }.map { file($0, in: path) },
            integrity: IntegrityRecord(valid: valid),
            audio: SpriteAudioRecord(parentItemID: parent,
                                     clips: clips.map { .init(spriteBaseName: $0.sprite, variants: $0.variants) }))
    }

    private enum Layer { case base, background, foreground }

    /// Modelled on the tvOS 27.3 beds: a location dependency on the mounted
    /// IdleScene plus exclusions for the other locations; `at: nil` is a bed
    /// shared by every location that is not excluded.
    private func bed(_ id: String, _ layer: Layer, at location: String?, excluding: [String]? = nil,
                     info: [JSONValue] = [], variants: [String]? = nil) -> AssetRecord {
        let path = newBundle + "/" + id + ".icasset"
        let variants = variants ?? [id + ".m4a"]
        return AssetRecord(
            id: id, bundle: newBundle, relativePath: path, metadataType: "ambientBedClipSequence",
            relevancyData: relevancy(info: info, dependencies: idleSceneRule(location.map { [$0] } ?? []),
                                     exclusions: idleSceneRule(excluding ?? Self.sceneLocations.filter { $0 != location })),
            media: variants.map { file($0, in: path) }, integrity: IntegrityRecord(valid: true),
            ambientBed: AmbientBedRecord(
                layer: layer == .base ? "baseContinuous" : "discrete",
                discreteLayer: layer == .base ? nil : (layer == .background ? "background" : "foreground"),
                loopable: layer == .base, requiresFadeIn: layer == .base, requiresFadeOut: layer == .base,
                variants: variants))
    }

    /// Writes an index listing every record, but only the media of the
    /// installed bundles (all of them when `installing` is nil).
    @discardableResult
    private func pack(_ records: [AssetRecord], bundles: [BundleRecord]? = AudioTests.bundles,
                      installing installed: Set<String>? = nil, in root: URL) throws -> URL {
        let assets = root.appendingPathComponent("SnoopyAssets", isDirectory: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        for record in records where record.bundle.map({ installed?.contains($0) ?? true }) ?? true {
            let directory = assets.appendingPathComponent(record.assetPath, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for name in (record.media ?? []).compactMap(\.name) {
                try Data(name.utf8).write(to: directory.appendingPathComponent(name))
            }
        }
        let index = AssetIndex(schemaVersion: 1, assetRoot: "SnoopyAssets", assetsRoot: nil, assets: records, bundles: bundles)
        let indexURL = root.appendingPathComponent("asset-index.json")
        try JSONEncoder().encode(index).write(to: indexURL)
        return indexURL
    }

    private func ids(_ store: AssetStore) -> [String] { store.index.assets.map { "\($0.id)@\($0.bundle ?? "-")" } }

    /// Both generations of one pack: a shared ID in either index order, IDs
    /// that exist in one generation only, seasonal copies, and sound.
    private var mixedRecords: [AssetRecord] {
        [video("101_AP010", in: newBundle),
         spriteAudio(for: "101_AP010", in: newBundle, clips: [("101_AP010_Loop", ["101_AP010_Loop_MX.m4a"])]),
         bed("AMB_BC_ForestDay_01_MX", .base, at: "woodlands", info: dayParts("morning", "afternoon")),
         video("106_AP060", in: newBundle),
         video("101_AP010", in: oldBundle), video("101_AP001", in: oldBundle),
         video("103_AS032", in: Self.seasonalA, kind: "activeScene"), video("103_AS032", in: Self.seasonalB, kind: "activeScene"),
         video("104_AS057", in: Self.seasonalA, kind: "activeScene"), video("104_AS057", in: Self.seasonalB, kind: "activeScene"),
         video("104_AS057", in: newBundle, kind: "activeScene")]
    }

    private var beds: [AssetRecord] {
        let day = dayParts("morning", "afternoon"), night = dayParts("evening", "lateNight")
        return [
            bed("AMB_BC_SpringSummerDay_01_MX", .base, at: "backyard", info: events("spring", "summer") + day),
            bed("AMB_BC_SpringSummerDay_02_MX", .base, at: "backyard", info: events("spring", "summer") + day),
            bed("AMB_BC_WinterNight_01_MX", .base, at: "backyard", info: events("winter") + night),
            bed("AMB_BC_ForestDay_01_MX", .base, at: "woodlands", info: day),
            bed("AMB_BC_ForestNight_01_MX", .base, at: "woodlands", info: night),
            bed("AMB_DB_Chickadee_MX", .background, at: "backyard", info: day + events("spring", "summer"),
                variants: ["AMB_DB_chickadee_01_MX.m4a", "AMB_DB_chickadee_02_MX.m4a"]),
            bed("AMB_DB_Silence5Sec_01_MX", .background, at: "backyard"),
            bed("AMB_DB_ForestSilence10Sec_01_MX", .background, at: "woodlands"),
            bed("AMB_DB_LightWindGust_MX", .background, at: nil, excluding: ["publicPark"]),
            bed("AMB_DF_Crows_01_MX", .foreground, at: "backyard", info: day),
            bed("AMB_DF_ForestSilence3Sec_01_MX", .foreground, at: "woodlands"),
            bed("AMB_DF_Owl_01_MX", .foreground, at: nil, excluding: ["publicPark"], info: night),
            bed("AMB_DF_SeashoreSilence10Sec_01_MX", .foreground, at: "publicPark"),
        ]
    }

    private func ambience(_ timeOfDay: String, _ season: String) -> SelectionContext {
        SelectionContext(date: Date(timeIntervalSinceReferenceDate: 800_000_000), timeOfDay: timeOfDay,
                         calendarEvents: ["anyDay", season])
    }

    private func withResolver(_ body: (AmbientBedResolver) throws -> Void) throws {
        try temporary { root in
            try body(AmbientBedResolver(store: AssetStore(indexURL: pack(beds, in: root))))
        }
    }

    // MARK: Index decoding

    func testGeneratorIndexDecodesAudioAmbientBedsAndCompatibilityVersions() throws {
        let index = try JSONDecoder().decode(AssetIndex.self, from: Data(Self.generatorIndex.utf8))
        XCTAssertEqual(index.schemaVersion, 1)
        XCTAssertEqual(index.assetRoot, "SnoopyAssets")

        let bundles = Dictionary(uniqueKeysWithValues: (index.bundles ?? []).map { ($0.name, $0) })
        XCTAssertEqual(bundles.count, 5)
        XCTAssertEqual(bundles[newBundle]?.compatibilityVersion, CompatibilityVersionRecord(major: 4, minor: 0))
        XCTAssertEqual(bundles[newBundle]?.preferredOrder, 1)
        XCTAssertEqual(bundles[oldBundle]?.compatibilityVersion, CompatibilityVersionRecord(major: 1, minor: 0))
        XCTAssertEqual(bundles["idlechara_bundle1-5_4K_v2"]?.compatibilityVersion, CompatibilityVersionRecord())
        XCTAssertNil(bundles["idlechara_bundle2_4K_v4"]?.compatibilityVersion)
        XCTAssertEqual(bundles["idlechara_bundle2_4K_v4"]?.activeDateRange?.startDate, "2024-11-01")
        XCTAssertNotNil(bundles["idlechara_bundle3_4K_v1"])
        XCTAssertNil(bundles["idlechara_bundle3_4K_v1"]?.compatibilityVersion)

        let assets = Dictionary(uniqueKeysWithValues: index.assets.map { ($0.id, $0) })
        XCTAssertEqual(assets.count, 6)
        let pose = try XCTUnwrap(assets["101_AP010"])
        XCTAssertNil(pose.audio)
        XCTAssertNil(pose.ambientBed)
        XCTAssertFalse(pose.isAudioOnly)
        XCTAssertNil(pose.status)
        XCTAssertEqual(pose.sprites.first?.assetSize, [1920, 1080])
        XCTAssertEqual(pose.sprites.first?.contentPath,
                       "assetContainer.content.phasedSprites.phasedSprites.loopSprites.sprites.0")
        XCTAssertEqual(pose.sprites.first?.mediaFiles, ["101_AP010_Loop.mov"])

        let audio = try XCTUnwrap(assets["101_AP010_MX"])
        XCTAssertEqual(audio.kind, "spriteContainerAudio")
        XCTAssertEqual(audio.audio, SpriteAudioRecord(parentItemID: "101_AP010", clips: [
            .init(spriteBaseName: "101_AP010_Loop",
                  variants: ["101_AP010_Loop_MX.m4a", "101_AP010_Loop_MX_A10.m4a", "101_AP010_Loop_MX_A3.m4a"]),
            .init(spriteBaseName: "101_AP010_Intro_From_BP001", variants: ["101_AP010_Intro_From_BP001_MX.m4a"]),
        ]))
        XCTAssertTrue(audio.isAudioOnly)
        XCTAssertTrue(audio.sprites.isEmpty)
        XCTAssertEqual(audio.media?.count, 4)

        let base = try XCTUnwrap(assets["AMB_BC_ForestDay_01_MX"])
        XCTAssertEqual(base.kind, "ambientBedClipSequence")
        XCTAssertEqual(base.ambientBed, AmbientBedRecord(layer: "baseContinuous", discreteLayer: nil, loopable: true,
                                                         requiresFadeIn: true, requiresFadeOut: true,
                                                         variants: ["AMB_BC_ForestDay_01_MX.m4a"]))
        XCTAssertTrue(base.isAudioOnly)
        XCTAssertNil(base.sceneLocation)
        XCTAssertEqual(assets["AMB_DB_Chickadee_MX"]?.ambientBed,
                       AmbientBedRecord(layer: "discrete", discreteLayer: "background", loopable: false,
                                        requiresFadeIn: false, requiresFadeOut: false,
                                        variants: ["AMB_DB_chickadee_01_MX.m4a"]))

        let idle = try XCTUnwrap(assets["103_IS022"])
        XCTAssertEqual(idle.sceneLocation, "backyard")
        XCTAssertEqual(idle.sprites.first?.assetSize, [960, 720])
        XCTAssertNotNil(idle.idleScene)
        XCTAssertFalse(idle.isAudioOnly)

        let active = try XCTUnwrap(assets["101_AS003"])
        XCTAssertEqual(active.status, .number(2))
        XCTAssertEqual(active.media?.first?.durationSeconds, 40)
        XCTAssertEqual(active.media?.first?.effectiveEndSeconds, 33.62)
        XCTAssertEqual(active.transitionCategoryIDs?.count, 2)

        let again = try JSONDecoder().decode(AssetIndex.self, from: JSONEncoder().encode(index))
        XCTAssertEqual(again.assets.map(\.audio), index.assets.map(\.audio))
        XCTAssertEqual(again.assets.map(\.ambientBed), index.assets.map(\.ambientBed))
        XCTAssertEqual(again.bundles?.map(\.compatibilityVersion), index.bundles?.map(\.compatibilityVersion))
    }

    func testGeneratorIndexDrivesStoreCatalogAndAmbientPlan() throws {
        try temporary { root in
            let indexURL = root.appendingPathComponent("asset-index.json")
            try Data(Self.generatorIndex.utf8).write(to: indexURL)
            for bundle in [newBundle, "idlechara_bundle1-5_4K_v2"] {
                try FileManager.default.createDirectory(at: root.appendingPathComponent("SnoopyAssets/" + bundle),
                                                        withIntermediateDirectories: true)
            }
            let store = try AssetStore(indexURL: indexURL)
            XCTAssertEqual(store.index.assets.count, 6)
            XCTAssertEqual(store.playableAssets().map(\.id), ["101_AP010", "103_IS022", "101_AS003"])
            XCTAssertEqual(store.activeScenes().map(\.id), ["101_AS003"])
            let catalog = SpriteAudioCatalog(store: store)
            XCTAssertEqual(catalog.variants(assetID: "101_AP010", spriteBaseName: "101_AP010_Loop").map(\.lastPathComponent),
                           ["101_AP010_Loop_MX.m4a", "101_AP010_Loop_MX_A10.m4a", "101_AP010_Loop_MX_A3.m4a"])
            let idle = try XCTUnwrap(store.index.assets.first { $0.id == "103_IS022" })
            let plan = AmbientBedResolver(store: store).plan(for: idle, context: ambience("morning", "summer"), seed: 7)
            XCTAssertEqual(plan.sceneLocation, "backyard")
            XCTAssertNil(plan.base)
            XCTAssertEqual(plan.background.map(\.id), ["AMB_DB_Chickadee_MX"])
            XCTAssertEqual(plan.background.first?.url.lastPathComponent, "AMB_DB_chickadee_01_MX.m4a")
            XCTAssertTrue(plan.foreground.isEmpty)
        }
    }

    func testOldFormatIndexWithoutSoundKeysStillDecodes() throws {
        let index = try JSONDecoder().decode(AssetIndex.self, from: Data(Self.oldFormatIndex.utf8))
        XCTAssertEqual(index.bundles?.map(\.name), [oldBundle, "idlechara_bundle1-5_4K_v2"])
        XCTAssertEqual(index.bundles?.allSatisfy { $0.compatibilityVersion == nil && $0.preferredOrder == nil }, true)
        XCTAssertEqual(index.assets.map(\.id), ["101_AP001", "101_AS003"])
        for asset in index.assets {
            XCTAssertNil(asset.audio, asset.id)
            XCTAssertNil(asset.ambientBed, asset.id)
            XCTAssertNil(asset.sceneLocation, asset.id)
            XCTAssertFalse(asset.isAudioOnly, asset.id)
        }
        XCTAssertEqual(index.assets[0].sprites.first?.assetSize, [1920, 1080])
        XCTAssertNil(index.assets[0].sprites.first?.contentPath)
        XCTAssertEqual(index.assets[1].status, .string("2"))

        try temporary { root in
            let indexURL = root.appendingPathComponent("asset-index.json")
            try Data(Self.oldFormatIndex.utf8).write(to: indexURL)
            for bundle in [oldBundle, "idlechara_bundle1-5_4K_v2"] {
                try FileManager.default.createDirectory(at: root.appendingPathComponent("SnoopyAssets/" + bundle),
                                                        withIntermediateDirectories: true)
            }
            let store = try AssetStore(indexURL: indexURL)
            XCTAssertEqual(store.playableAssets().map(\.id), ["101_AP001", "101_AS003"])
            XCTAssertTrue(SpriteAudioCatalog(store: store).isEmpty)
            XCTAssertTrue(AmbientBedResolver(store: store).isEmpty)
        }
    }

    // MARK: Installed generation

    func testSeasonalReplacementAndSoundFollowTheSameWindow() throws {
        let winter = BundleRecord(name: newBundle,
                                  activeDateRange: DateRange(startDate: "12-20", endDate: "01-02"),
                                  compatibilityVersion: CompatibilityVersionRecord(major: 4))
        let records = [video("fireworks", in: oldBundle, kind: "activeScene"),
                       video("fireworks", in: newBundle, kind: "activeScene"),
                       spriteAudio(for: "fireworks", in: newBundle, clips: [("fireworks_Loop", ["new.m4a"])])]
        try temporary { root in
            let store = try AssetStore(indexURL: pack(records, bundles: [winter, BundleRecord(name: oldBundle)], in: root))
            for (day, inSeason) in [(date(12, 19), false), (date(12, 20), true), (date(1, 1, year: 2027), true),
                                    (date(1, 2, year: 2027), false), (date(7, 4, year: 2027), false)] {
                let assets = store.eligible(store.index.assets, on: day, calendar: utc)
                let selected = store.eligible(store.activeScenes(), on: day, calendar: utc)
                XCTAssertEqual(selected.compactMap(\.bundle), [inSeason ? newBundle : oldBundle])
                XCTAssertEqual(PlaybackGraph(assets: assets).assetsByID["fireworks"]?.bundle, selected.first?.bundle)
                let sound = SpriteAudioCatalog(store: store, assets: assets)
                XCTAssertEqual(sound.variants(assetID: "fireworks", spriteBaseName: "fireworks_Loop").map(\.lastPathComponent),
                               inSeason ? ["new.m4a"] : [])
            }
        }
    }

    func testCustomSeasonUsesPackMetadataAndLocalDate() throws {
        try temporary { root in
            let record = AssetRecord(id: "holiday", bundle: newBundle, relativePath: newBundle + "/holiday.icasset",
                                     metadataType: "relevancyCustomNotableDate")
            let url = try pack([record], in: root)
            let rule: [String: Any] = [
                "eventCategory": "season", "validRegions": [String](),
                "startDate": ["absolute": ["components": ["month": 12, "day": 23]]],
                "endDate": ["absolute": ["components": ["month": 1, "day": 2]]]
            ]
            let plist = ["relevancyCustomNotableDate": ["_0": rule]]
            let file = root.appendingPathComponent("SnoopyAssets/" + record.assetPath + "/metadata.icmetadata")
            try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: file)
            let store = try AssetStore(indexURL: url)
            var tokyo = Calendar(identifier: .japanese)
            tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
            let evening = date(12, 22, hour: 18)
            XCTAssertEqual(store.customEvents(on: evening, calendar: tokyo), ["holiday"])
            XCTAssertTrue(store.customEvents(on: evening, calendar: utc).isEmpty)
            XCTAssertEqual(store.customEvents(on: date(1, 1), calendar: utc), ["holiday"])
            XCTAssertTrue(store.customEvents(on: date(1, 2), calendar: utc).isEmpty)
            try Data("broken".utf8).write(to: file)
            let broken = try AssetStore(indexURL: url)
            XCTAssertTrue(broken.customEvents(on: date(1, 1), calendar: utc).isEmpty)
        }
    }

    func testBothGenerationsInstalledPreferNewestCopyOfSharedIDs() throws {
        try temporary { root in
            let store = try AssetStore(indexURL: pack(mixedRecords, in: root))
            XCTAssertEqual(ids(store), [
                "101_AP010@" + newBundle, "101_AP010_MX@" + newBundle, "AMB_BC_ForestDay_01_MX@" + newBundle,
                "106_AP060@" + newBundle, "101_AP001@" + oldBundle,
                "103_AS032@" + Self.seasonalA, "103_AS032@" + Self.seasonalB, "104_AS057@" + newBundle,
            ])
            XCTAssertEqual(store.index.bundles?.map(\.name), Self.bundles.map(\.name))
            XCTAssertEqual(store.index.assetRoot, "SnoopyAssets")
        }
    }

    func testOnlyOldGenerationInstalledKeepsSilentRecords() throws {
        try temporary { root in
            let store = try AssetStore(indexURL: pack(mixedRecords, installing: Self.oldBundles, in: root))
            XCTAssertEqual(ids(store), [
                "101_AP010@" + oldBundle, "101_AP001@" + oldBundle,
                "103_AS032@" + Self.seasonalA, "103_AS032@" + Self.seasonalB,
                "104_AS057@" + Self.seasonalA, "104_AS057@" + Self.seasonalB,
            ])
            XCTAssertFalse(store.index.assets.contains(where: \.isAudioOnly))
            XCTAssertEqual(store.playableAssets().count, 6)
            XCTAssertTrue(SpriteAudioCatalog(store: store).isEmpty)
            let resolver = AmbientBedResolver(store: store)
            XCTAssertTrue(resolver.isEmpty)
            XCTAssertTrue(resolver.plan(for: scene("101_IS001", at: nil), context: ambience("morning", "summer"), seed: 1).isSilent)
        }
    }

    func testOnlyNewGenerationInstalledDropsSilentRecords() throws {
        try temporary { root in
            let store = try AssetStore(indexURL: pack(mixedRecords, installing: [newBundle], in: root))
            XCTAssertEqual(ids(store), [
                "101_AP010@" + newBundle, "101_AP010_MX@" + newBundle, "AMB_BC_ForestDay_01_MX@" + newBundle,
                "106_AP060@" + newBundle, "104_AS057@" + newBundle,
            ])
            XCTAssertFalse(SpriteAudioCatalog(store: store).isEmpty)
            XCTAssertFalse(AmbientBedResolver(store: store).isEmpty)
        }
        try temporary { root in
            // A partial old generation next to the new one.
            let store = try AssetStore(indexURL: pack(mixedRecords, installing: [newBundle, Self.seasonalA], in: root))
            XCTAssertEqual(ids(store).suffix(2), ["103_AS032@" + Self.seasonalA, "104_AS057@" + newBundle])
        }
    }

    func testRecordsWithoutBundleAndUnknownGenerationsAreKept() throws {
        try temporary { root in
            let loose = [video("loose", in: nil), video("loose", in: nil), video("other", in: nil)]
            for bundles in [nil, Self.bundles] as [[BundleRecord]?] {
                let index = AssetIndex(schemaVersion: 1, assetRoot: nil, assetsRoot: nil, assets: loose, bundles: bundles)
                let kept = AssetStore.installedGeneration(of: index, assetsRoot: root.appendingPathComponent("absent"))
                XCTAssertEqual(kept.assets.map(\.assetPath), loose.map(\.assetPath))
            }

            // `{"major": null}` and bundles missing from the list are generation 1,
            // so their copies of an ID are same-generation duplicates.
            let unknown = [BundleRecord(name: "custom_a", compatibilityVersion: CompatibilityVersionRecord()),
                           BundleRecord(name: oldBundle)]
            let records = [video("shared", in: "custom_a"), video("shared", in: "custom_b"),
                           video("shared", in: oldBundle), video("loose", in: nil), video("ghost", in: "custom_c")]
            let indexURL = try pack(records, bundles: unknown, installing: ["custom_a", "custom_b", oldBundle], in: root)
            // A regular file is not an installed bundle.
            try Data().write(to: root.appendingPathComponent("SnoopyAssets/custom_c"))
            let store = try AssetStore(indexURL: indexURL)
            XCTAssertEqual(ids(store), ["shared@custom_a", "shared@custom_b", "shared@" + oldBundle, "loose@-"])
        }
    }

    func testPackListingUninstalledBundlesResolvesButInstalledBundlesMustBeComplete() throws {
        try temporary { root in
            func resolve(_ name: String) -> AssetPackLocation? {
                AssetPackSupport.resolve(bundleResourcesURL: nil, externalRoot: root.appendingPathComponent(name))
            }
            func assets(_ name: String) -> URL { root.appendingPathComponent(name + "/SnoopyAssets") }

            try pack(mixedRecords, installing: Self.oldBundles, in: root.appendingPathComponent("old"))
            XCTAssertEqual(resolve("old")?.origin, .applicationSupport)
            XCTAssertEqual(resolve("old")?.assetStore.index.assets.count, 6)
            XCTAssertEqual(resolve("old")?.assetStore.index.assets.contains { $0.bundle == newBundle }, false)
            let configured = AssetPackSupport.resolve(
                bundleResourcesURL: nil, configuredIndexURL: root.appendingPathComponent("old/asset-index.json"),
                externalRoot: root.appendingPathComponent("absent"))
            XCTAssertEqual(configured?.origin, .configured)
            try FileManager.default.removeItem(
                at: assets("old").appendingPathComponent(oldBundle + "/101_AP001.icasset/101_AP001_Loop.mov"))
            XCTAssertNil(resolve("old"))

            try pack(mixedRecords, installing: [newBundle], in: root.appendingPathComponent("new"))
            XCTAssertEqual(resolve("new")?.assetStore.index.assets.count, 5)
            try FileManager.default.removeItem(
                at: assets("new").appendingPathComponent(newBundle + "/101_AP010_MX.icasset/101_AP010_Loop_MX.m4a"))
            XCTAssertNil(resolve("new"))

            try pack(mixedRecords, in: root.appendingPathComponent("both"))
            XCTAssertEqual(resolve("both")?.assetStore.index.assets.count, 8)
            try FileManager.default.removeItem(at: assets("both").appendingPathComponent(newBundle + "/106_AP060.icasset"))
            XCTAssertNil(resolve("both"))

            try pack(mixedRecords, installing: [], in: root.appendingPathComponent("none"))
            XCTAssertNil(resolve("none"))
        }
    }

    func testPlayableAssetsExcludeAudioOnlyRecordsAndGraphUsesNewGeneration() throws {
        try temporary { root in
            let store = try AssetStore(indexURL: pack(mixedRecords, in: root))
            XCTAssertEqual(store.index.assets.filter { $0.audio != nil }.map(\.id), ["101_AP010_MX"])
            XCTAssertEqual(store.index.assets.filter { $0.ambientBed != nil }.map(\.id), ["AMB_BC_ForestDay_01_MX"])
            XCTAssertEqual(store.playableAssets().map(\.id),
                           ["101_AP010", "106_AP060", "101_AP001", "103_AS032", "103_AS032", "104_AS057"])
            XCTAssertFalse(store.playableAssets().contains(where: \.isAudioOnly))
            XCTAssertEqual(store.activeScenes().map(\.id), ["103_AS032", "103_AS032", "104_AS057"])

            let graph = PlaybackGraph(assets: store.index.assets)
            XCTAssertEqual(graph.assetsByID["101_AP010"]?.bundle, newBundle)
            XCTAssertEqual(graph.assetsByID["104_AS057"]?.bundle, newBundle)
            XCTAssertEqual(graph.assetsByID["101_AP001"]?.bundle, oldBundle)
            XCTAssertEqual(Set(graph.assetsByID.keys), Set(store.index.assets.map(\.id)))
        }
        // The metadata type alone marks a record as sound, even with media.
        let media = [MediaRecord(name: "clip.m4a")]
        XCTAssertTrue(AssetRecord(id: "a", metadataType: "spriteContainerAudio", media: media).isAudioOnly)
        XCTAssertTrue(AssetRecord(id: "b", metadataType: "ambientBedClipSequence", media: media).isAudioOnly)
        XCTAssertFalse(AssetRecord(id: "c", metadataType: "activeScene", media: media).isAudioOnly)
    }

    // MARK: Sprite audio

    func testSpriteAudioCatalogResolvesVariantsInsideAudioAssetDirectory() throws {
        try temporary { root in
            let loop = ["101_AP010_Loop_MX.m4a", "101_AP010_Loop_MX_A1.m4a", "101_AP010_Loop_MX_A2.m4a"]
            let audio = spriteAudio(for: "101_AP010", in: newBundle, clips: [
                ("101_AP010_Loop", loop),
                ("101_AP010_Intro_From_BP001", ["101_AP010_Intro_From_BP001_MX.m4a"]),
                ("101_AP010_Outro_To_BP002", ["../101_AP010.icasset/101_AP010_Loop.mov", "101_AP010_Outro_To_BP002_MX.m4a"]),
                ("101_AP010_Escape", ["../../../escape.m4a", "/etc/hosts", ""]),
            ])
            let invalid = spriteAudio(for: "106_AP060", in: newBundle,
                                      clips: [("106_AP060_Loop", ["106_AP060_Loop_MX.m4a"])], valid: false)
            let store = try AssetStore(indexURL: pack(
                [video("101_AP010", in: newBundle), audio, video("106_AP060", in: newBundle), invalid], in: root))
            let catalog = SpriteAudioCatalog(store: store)
            let directory = try store.url(for: audio)
            XCTAssertEqual(directory.lastPathComponent, "101_AP010_MX.icasset")
            XCTAssertFalse(catalog.isEmpty)

            let loops = catalog.variants(assetID: "101_AP010", spriteBaseName: "101_AP010_Loop")
            XCTAssertEqual(loops.map(\.path), loop.map { directory.appendingPathComponent($0).path })
            XCTAssertTrue(loops.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
            XCTAssertEqual(catalog.variants(assetID: "101_AP010", spriteBaseName: "101_AP010_Intro_From_BP001").map(\.path),
                           [directory.appendingPathComponent("101_AP010_Intro_From_BP001_MX.m4a").path])
            XCTAssertEqual(catalog.variants(assetID: "101_AP010", spriteBaseName: "101_AP010_Outro_To_BP002").map(\.path),
                           [directory.appendingPathComponent("101_AP010_Outro_To_BP002_MX.m4a").path])
            XCTAssertTrue(catalog.variants(assetID: "101_AP010", spriteBaseName: "101_AP010_Escape").isEmpty)
            XCTAssertTrue(catalog.variants(assetID: "101_AP010", spriteBaseName: "101_AP010_Unknown").isEmpty)
            XCTAssertTrue(catalog.variants(assetID: "101_AP010_MX", spriteBaseName: "101_AP010_Loop").isEmpty)
            XCTAssertTrue(catalog.variants(assetID: "101_AP001", spriteBaseName: "101_AP010_Loop").isEmpty)
            XCTAssertTrue(catalog.variants(assetID: "106_AP060", spriteBaseName: "106_AP060_Loop").isEmpty)
        }
        try temporary { root in
            let silent = try AssetStore(indexURL: pack([video("101_AP010", in: oldBundle)], in: root))
            XCTAssertTrue(SpriteAudioCatalog(store: silent).isEmpty)
        }
    }

    // MARK: Ambient beds

    func testAmbientPlanUsesSceneLocationTagAndDefaultsToBackyard() throws {
        XCTAssertEqual(scene("102_IS013", at: "woodlands", info: events("fall", "spring")).sceneLocation, "woodlands")
        XCTAssertEqual(scene("101_IS004", at: "backyard").sceneLocation, "backyard")
        XCTAssertNil(scene("101_IS001", at: nil).sceneLocation)
        XCTAssertNil(AssetRecord(id: "bare").sceneLocation)
        XCTAssertEqual(AmbientBedResolver.defaultSceneLocation, "backyard")

        try withResolver { resolver in
            let context = ambience("morning", "summer")
            let woodlands = resolver.plan(for: scene("102_IS013", at: "woodlands"), context: context, seed: 3)
            let tagged = resolver.plan(for: scene("101_IS004", at: "backyard"), context: context, seed: 3)
            let untagged = resolver.plan(for: scene("101_IS001", at: nil), context: context, seed: 3)
            XCTAssertEqual(woodlands.sceneLocation, "woodlands")
            XCTAssertEqual(untagged.sceneLocation, "backyard")
            XCTAssertEqual(untagged, tagged)
            XCTAssertNotEqual(woodlands, tagged)

            // The mounted scene decides, whatever the caller's context says.
            var stale = context
            stale.sceneLocation = "woodlands"
            stale.activeCategories = ["sceneFullscreenEffectVisitor"]
            XCTAssertEqual(resolver.plan(for: scene("101_IS004", at: "backyard"), context: stale, seed: 3), tagged)
        }
    }

    func testAmbientBaseBedFollowsSeasonDayPartAndLocation() throws {
        try withResolver { resolver in
            let backyard = scene("101_IS004", at: "backyard"), woodlands = scene("102_IS013", at: "woodlands")
            func base(_ idle: AssetRecord, _ timeOfDay: String, _ season: String) -> AmbientBedPlan.Clip? {
                resolver.plan(for: idle, context: ambience(timeOfDay, season), seed: 11).base
            }
            let springSummerDay: Set<String?> = ["AMB_BC_SpringSummerDay_01_MX", "AMB_BC_SpringSummerDay_02_MX"]
            XCTAssertTrue(springSummerDay.contains(base(backyard, "morning", "summer")?.id))
            XCTAssertTrue(springSummerDay.contains(base(backyard, "afternoon", "spring")?.id))
            XCTAssertEqual(base(backyard, "lateNight", "winter")?.id, "AMB_BC_WinterNight_01_MX")
            XCTAssertEqual(base(backyard, "evening", "winter")?.id, "AMB_BC_WinterNight_01_MX")
            XCTAssertEqual(base(woodlands, "morning", "summer")?.id, "AMB_BC_ForestDay_01_MX")
            XCTAssertEqual(base(woodlands, "afternoon", "winter")?.id, "AMB_BC_ForestDay_01_MX")
            XCTAssertEqual(base(woodlands, "lateNight", "fall")?.id, "AMB_BC_ForestNight_01_MX")

            let clip = try XCTUnwrap(base(backyard, "lateNight", "winter"))
            XCTAssertTrue(clip.fadesIn)
            XCTAssertTrue(clip.fadesOut)
            XCTAssertEqual(clip.url.lastPathComponent, "AMB_BC_WinterNight_01_MX.m4a")
            XCTAssertEqual(clip.url.deletingLastPathComponent().lastPathComponent, "AMB_BC_WinterNight_01_MX.icasset")
            XCTAssertTrue(FileManager.default.fileExists(atPath: clip.url.path))
        }
    }

    func testAmbientDiscreteLayersSplitAndOtherLocationsNeverLeak() throws {
        try withResolver { resolver in
            let day = resolver.plan(for: scene("101_IS004", at: "backyard"), context: ambience("morning", "summer"), seed: 5)
            XCTAssertEqual(day.background.map(\.id),
                           ["AMB_DB_Chickadee_MX", "AMB_DB_LightWindGust_MX", "AMB_DB_Silence5Sec_01_MX"])
            XCTAssertEqual(day.foreground.map(\.id), ["AMB_DF_Crows_01_MX"])
            XCTAssertTrue((day.background + day.foreground).allSatisfy { !$0.fadesIn && !$0.fadesOut })
            XCTAssertTrue((day.background + day.foreground).allSatisfy {
                $0.url.deletingLastPathComponent().lastPathComponent == $0.id + ".icasset"
                    && FileManager.default.fileExists(atPath: $0.url.path)
            })

            let winterNight = resolver.plan(for: scene("101_IS004", at: "backyard"),
                                            context: ambience("lateNight", "winter"), seed: 5)
            XCTAssertEqual(winterNight.background.map(\.id), ["AMB_DB_LightWindGust_MX", "AMB_DB_Silence5Sec_01_MX"])
            XCTAssertEqual(winterNight.foreground.map(\.id), ["AMB_DF_Owl_01_MX"])

            let forest = resolver.plan(for: scene("102_IS013", at: "woodlands"), context: ambience("lateNight", "summer"), seed: 5)
            XCTAssertEqual(forest.background.map(\.id), ["AMB_DB_ForestSilence10Sec_01_MX", "AMB_DB_LightWindGust_MX"])
            XCTAssertEqual(forest.foreground.map(\.id), ["AMB_DF_ForestSilence3Sec_01_MX", "AMB_DF_Owl_01_MX"])

            let backyardOnly: Set<String> = ["AMB_BC_SpringSummerDay_01_MX", "AMB_BC_SpringSummerDay_02_MX",
                                             "AMB_BC_WinterNight_01_MX", "AMB_DB_Chickadee_MX",
                                             "AMB_DB_Silence5Sec_01_MX", "AMB_DF_Crows_01_MX"]
            let woodlandsOnly: Set<String> = ["AMB_BC_ForestDay_01_MX", "AMB_BC_ForestNight_01_MX",
                                              "AMB_DB_ForestSilence10Sec_01_MX", "AMB_DF_ForestSilence3Sec_01_MX"]
            for timeOfDay in ["morning", "afternoon", "evening", "lateNight"] {
                for season in ["spring", "summer", "fall", "winter"] {
                    for (location, foreign) in [("backyard", woodlandsOnly), ("woodlands", backyardOnly),
                                                ("publicPark", backyardOnly.union(woodlandsOnly))] {
                        let plan = resolver.plan(for: scene("scene", at: location), context: ambience(timeOfDay, season), seed: 5)
                        let used = Set(([plan.base].compactMap { $0 } + plan.background + plan.foreground).map(\.id))
                        XCTAssertTrue(used.isDisjoint(with: foreign), "\(location) \(season) \(timeOfDay): \(used)")
                        XCTAssertFalse(used.contains("AMB_DF_SeashoreSilence10Sec_01_MX") && location != "publicPark")
                    }
                }
            }
        }
    }

    func testAmbientPlanWithoutEligibleBaseAndEmptyResolverIsSilent() throws {
        try withResolver { resolver in
            XCTAssertFalse(resolver.isEmpty)
            let backyard = scene("101_IS004", at: "backyard")
            // No winter-day or summer-night base bed in this pack.
            for (timeOfDay, season) in [("morning", "winter"), ("evening", "summer"), ("lateNight", "fall")] {
                let plan = resolver.plan(for: backyard, context: ambience(timeOfDay, season), seed: 2)
                XCTAssertNil(plan.base, "\(season) \(timeOfDay)")
                XCTAssertFalse(plan.isSilent)
            }
            // Only one-shots are authored for this location.
            let park = resolver.plan(for: scene("107_IS050", at: "publicPark"), context: ambience("morning", "summer"), seed: 2)
            XCTAssertNil(park.base)
            XCTAssertTrue(park.background.isEmpty)
            XCTAssertEqual(park.foreground.map(\.id), ["AMB_DF_SeashoreSilence10Sec_01_MX"])
            XCTAssertFalse(park.isSilent)
            // Without a day part no time-of-day bed matches.
            var undated = ambience("morning", "summer")
            undated.timeOfDay = nil
            XCTAssertNil(resolver.plan(for: backyard, context: undated, seed: 2).base)
        }
        try temporary { root in
            let silentStore = try AssetStore(indexURL: pack([video("101_AP010", in: oldBundle)], in: root))
            let resolver = AmbientBedResolver(store: silentStore)
            XCTAssertTrue(resolver.isEmpty)
            let plan = resolver.plan(for: scene("102_IS013", at: "woodlands"), context: ambience("morning", "summer"), seed: 2)
            XCTAssertTrue(plan.isSilent)
            XCTAssertNil(plan.base)
            XCTAssertEqual(plan.sceneLocation, "woodlands")
        }
    }

    func testAmbientPlanIsDeterministicAndSeedsReachEveryEligibleBaseAndVariant() throws {
        try withResolver { resolver in
            let backyard = scene("101_IS004", at: "backyard")
            let context = ambience("afternoon", "summer")
            var bases = Set<String>(), chickadees = Set<String>()
            for seed in UInt64(0)..<64 {
                let plan = resolver.plan(for: backyard, context: context, seed: seed)
                XCTAssertEqual(plan, resolver.plan(for: backyard, context: context, seed: seed))
                XCTAssertEqual(plan.background.map(\.id),
                               ["AMB_DB_Chickadee_MX", "AMB_DB_LightWindGust_MX", "AMB_DB_Silence5Sec_01_MX"])
                XCTAssertEqual(plan.foreground.map(\.id), ["AMB_DF_Crows_01_MX"])
                bases.insert(plan.base?.id ?? "none")
                chickadees.insert(plan.background[0].url.lastPathComponent)
            }
            XCTAssertEqual(bases, ["AMB_BC_SpringSummerDay_01_MX", "AMB_BC_SpringSummerDay_02_MX"])
            XCTAssertEqual(chickadees, ["AMB_DB_chickadee_01_MX.m4a", "AMB_DB_chickadee_02_MX.m4a"])
        }
    }

    // MARK: Relevancy

    func testDescriptiveInfoTagsAreNotConditionsOnTheTaggedAsset() {
        let scorer = RelevancyScorer()
        let baseball = scene("103_IS022", at: "backyard", info: events("baseballSeason"))
        let tagged = scene("101_IS004", at: "backyard")
        let generic = scene("101_IS001", at: nil)
        let july = SelectionContext(calendarEvents: ["anyDay", "summer", "baseballSeason"])
        let january = SelectionContext(calendarEvents: ["anyDay", "winter", "basketballSeason"])

        XCTAssertGreaterThan(scorer.relevanceScore(baseball, context: july) ?? -1, 0)
        XCTAssertNil(scorer.relevanceScore(baseball, context: january))
        XCTAssertNil(scorer.relevanceScore(baseball, context: SelectionContext(sceneLocation: "backyard")))
        let contexts = [SelectionContext(), july, january, SelectionContext(sceneLocation: "backyard"),
                        SelectionContext(timeOfDay: "lateNight", activeCategories: ["idleScene"], sceneLocation: "woodlands")]
        for context in contexts {
            XCTAssertEqual(scorer.relevanceScore(tagged, context: context), 0)
            XCTAssertEqual(scorer.relevanceScore(generic, context: context), 0)
            XCTAssertNotNil(scorer.score(tagged, context: context, memory: SelectionMemory()))
        }

        // `specialCharacteristic` is descriptive too; the real conditions next to it still apply.
        let frisbee = video("101_VI005", in: newBundle, kind: "idleSceneVisitor",
                            info: dayParts("morning", "afternoon")
                                + clauses("specialCharacteristic", "specialCharacteristic", ["Frisbee"]))
        XCTAssertNotNil(scorer.relevanceScore(frisbee, context: SelectionContext(timeOfDay: "morning")))
        XCTAssertNil(scorer.relevanceScore(frisbee, context: SelectionContext(timeOfDay: "lateNight")))
        let character = video("105_AS068", in: newBundle, kind: "activeScene",
                              info: clauses("specialCharacteristic", "specialCharacteristic", ["additionalCharacter"]))
        XCTAssertEqual(scorer.relevanceScore(character, context: january), 0)

        // Ordinary conditional assets keep their semantics.
        let christmas = video("xmas", in: oldBundle, kind: "activeScene", info: events("christmasSeason"))
        XCTAssertNil(scorer.relevanceScore(christmas, context: july))
        XCTAssertGreaterThan(scorer.relevanceScore(
            christmas, context: SelectionContext(calendarEvents: ["anyDay", "winter", "christmasSeason"])) ?? -1, 0)

        // In the weighted pool a tagged scene is an ordinary generic candidate.
        let policy = SelectionPolicy()
        let winter = Dictionary(uniqueKeysWithValues: policy.weightedAssets(
            from: [baseball, tagged, generic], context: january, memory: SelectionMemory(), pool: "idleScenes"
        ).map { ($0.asset.id, $0.weight) })
        XCTAssertEqual(Set(winter.keys), ["101_IS004", "101_IS001"])
        XCTAssertEqual(winter["101_IS004"], winter["101_IS001"])
        let summer = Dictionary(uniqueKeysWithValues: policy.weightedAssets(
            from: [baseball, tagged, generic], context: july, memory: SelectionMemory(), pool: "idleScenes"
        ).map { ($0.asset.id, $0.weight) })
        XCTAssertEqual(summer.count, 3)
        XCTAssertGreaterThan(summer["103_IS022"] ?? 0, summer["101_IS004"] ?? .max)
    }

    func testSceneLocationTagAloneDoesNotCountAsCondition() {
        XCTAssertFalse(scene("101_IS001", at: nil).hasConditions)
        XCTAssertTrue(scene("103_IS022", at: "backyard", info: events("baseballSeason")).hasConditions)

        // Baseline: when nothing scores, an unconditional asset is still the fallback.
        func stranded(_ id: String, at location: String?) -> AssetRecord {
            let idle = scene(id, at: location)
            return AssetRecord(id: idle.id, bundle: idle.bundle, relativePath: idle.relativePath, metadataType: idle.kind,
                               relevancyData: .object(["dependencies": .array([.string("unfulfilled")]),
                                                       "info": idle.relevancyData?.objectValue?["info"] ?? .array([])]),
                               sprites: idle.sprites, media: idle.media, integrity: idle.integrity)
        }
        var memory = SelectionMemory()
        XCTAssertEqual(SelectionEngine().choose(from: [stranded("101_IS001", at: nil)], context: SelectionContext(),
                                                memory: &memory)?.id, "101_IS001")

        XCTAssertFalse(scene("101_IS004", at: "backyard").hasConditions)
        XCTAssertEqual(SelectionEngine().choose(from: [stranded("101_IS004", at: "backyard")], context: SelectionContext(),
                                                memory: &memory)?.id, "101_IS004")
    }

    func testSceneLocationClauseMatchesUnsetOrEqualContextLocation() {
        let scorer = RelevancyScorer()
        let dependent = AssetRecord(id: "dependent", relevancyData: relevancy(dependencies: idleSceneRule(["backyard"])))
        let excluded = AssetRecord(id: "excluded",
                                   relevancyData: relevancy(exclusions: idleSceneRule(["woodlands", "publicPark"])))
        func context(_ location: String?, categories: Set<String> = ["idleScene"]) -> SelectionContext {
            SelectionContext(activeCategories: categories, sceneLocation: location)
        }
        XCTAssertNotNil(scorer.relevanceScore(dependent, context: context("backyard")))
        XCTAssertNotNil(scorer.relevanceScore(dependent, context: context(nil)))
        XCTAssertNil(scorer.relevanceScore(dependent, context: context("woodlands")))
        XCTAssertNil(scorer.relevanceScore(dependent, context: context("publicPark")))
        XCTAssertNil(scorer.relevanceScore(dependent, context: context("backyard", categories: [])))

        XCTAssertNotNil(scorer.relevanceScore(excluded, context: context("backyard")))
        XCTAssertNil(scorer.relevanceScore(excluded, context: context("woodlands")))
        XCTAssertNil(scorer.relevanceScore(excluded, context: context("publicPark")))
        XCTAssertNotNil(scorer.relevanceScore(excluded, context: context("woodlands", categories: [])))
    }

    func testAmbientBedsNeedOneMatchOfEveryClauseKind() {
        let scorer = RelevancyScorer()
        let chickadee = bed("AMB_DB_Chickadee_MX", .background, at: "backyard",
                            info: dayParts("morning", "afternoon") + events("spring", "summer"))
        func context(_ timeOfDay: String?, _ season: String, at location: String? = "backyard",
                     categories: Set<String> = ["idleScene"]) -> SelectionContext {
            SelectionContext(timeOfDay: timeOfDay, calendarEvents: ["anyDay", season],
                             activeCategories: categories, sceneLocation: location)
        }
        XCTAssertTrue(scorer.matchesEveryKind(chickadee, context: context("morning", "summer")))
        XCTAssertTrue(scorer.matchesEveryKind(chickadee, context: context("afternoon", "spring")))
        XCTAssertFalse(scorer.matchesEveryKind(chickadee, context: context("evening", "summer")))
        XCTAssertFalse(scorer.matchesEveryKind(chickadee, context: context("morning", "winter")))
        XCTAssertFalse(scorer.matchesEveryKind(chickadee, context: context(nil, "summer")))
        // The ordinary scorer combines kinds the same way.
        XCTAssertNil(scorer.relevanceScore(chickadee, context: context("evening", "summer")))
        XCTAssertNotNil(scorer.relevanceScore(chickadee, context: context("morning", "summer")))

        XCTAssertFalse(scorer.matchesEveryKind(chickadee, context: context("morning", "summer", at: "woodlands")))
        XCTAssertFalse(scorer.matchesEveryKind(chickadee, context: context("morning", "summer", at: "publicPark")))
        XCTAssertFalse(scorer.matchesEveryKind(chickadee, context: context("morning", "summer", categories: [])))

        let silence = bed("AMB_DB_Silence5Sec_01_MX", .background, at: "backyard")
        XCTAssertTrue(scorer.matchesEveryKind(silence, context: context(nil, "winter")))
        XCTAssertFalse(scorer.matchesEveryKind(silence, context: context(nil, "winter", at: "woodlands")))

        let gust = bed("AMB_DB_LightWindGust_MX", .background, at: nil, excluding: ["publicPark"])
        XCTAssertTrue(scorer.matchesEveryKind(gust, context: context("evening", "fall", at: "backyard")))
        XCTAssertTrue(scorer.matchesEveryKind(gust, context: context("evening", "fall", at: "woodlands")))
        XCTAssertFalse(scorer.matchesEveryKind(gust, context: context("evening", "fall", at: "publicPark")))

        let invalid = AssetRecord(id: "invalid", relevancyData: relevancy(), integrity: IntegrityRecord(valid: false))
        XCTAssertFalse(scorer.matchesEveryKind(invalid, context: context("morning", "summer")))
        XCTAssertTrue(scorer.matchesEveryKind(AssetRecord(id: "bare"), context: context("morning", "summer")))
    }

    func testSelectionContextCarriesSceneLocationAndDecodesPayloadWithoutIt() throws {
        let context = SelectionContext(date: Date(timeIntervalSinceReferenceDate: 800_000_000), timeOfDay: "morning",
                                       activeCategories: ["idleScene"], sceneLocation: "woodlands")
        let data = try JSONEncoder().encode(context)
        XCTAssertEqual(try JSONDecoder().decode(SelectionContext.self, from: data), context)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNotNil(legacy.removeValue(forKey: "sceneLocation"))
        let decoded = try JSONDecoder().decode(SelectionContext.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(decoded.sceneLocation)
        XCTAssertEqual(decoded.timeOfDay, "morning")
        XCTAssertEqual(decoded.activeCategories, ["idleScene"])
        XCTAssertNil(SelectionContext().sceneLocation)
    }

    // MARK: Calendar

    private static let sportsSeasons = ["baseballSeason", "basketballSeason", "footballSeason", "soccerSeason", "tennisSeason",
                                        "hockeySeason", "golfSeason", "formula1Season", "awardsSeason"]

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func date(_ month: Int, _ day: Int, year: Int = 2026, hour: Int = 12) -> Date {
        utc.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func calendarEvents(_ month: Int, _ day: Int, year: Int = 2026) -> Set<String> {
        SnoopyCalendarResolver.events(for: date(month, day, year: year), calendar: utc)
    }

    func testSouthernSeasonsAreHalfAYearApartAndHolidaysStay() {
        let seasons: Set<String> = ["spring", "summer", "fall", "winter",
                                    "startOfSpring", "startOfSummer", "startOfFall", "startOfWinter"]
        func south(_ day: Date) -> Set<String> {
            SnoopyCalendarResolver.events(for: day, calendar: utc, southernHemisphere: true)
        }
        let boundaries: [(month: Int, day: Int, north: Set<String>, south: Set<String>)] = [
            (3, 19, ["winter"], ["summer"]), (3, 20, ["spring", "startOfSpring"], ["fall", "startOfFall"]),
            (6, 20, ["spring"], ["fall"]), (6, 21, ["summer", "startOfSummer"], ["winter", "startOfWinter"]),
            (9, 21, ["summer"], ["winter"]), (9, 22, ["fall", "startOfFall"], ["spring", "startOfSpring"]),
            (12, 20, ["fall"], ["spring"]), (12, 21, ["winter", "startOfWinter"], ["summer", "startOfSummer"]),
            (1, 1, ["winter"], ["summer"]),
        ]
        for (month, day, expectedNorth, expectedSouth) in boundaries {
            XCTAssertEqual(calendarEvents(month, day).intersection(seasons), expectedNorth, "\(month)/\(day)")
            XCTAssertEqual(south(date(month, day)).intersection(seasons), expectedSouth, "\(month)/\(day)")
        }
        for offset in 0..<365 {
            let day = utc.date(byAdding: .day, value: offset, to: date(1, 1))!
            XCTAssertEqual(south(day).subtracting(seasons),
                           SnoopyCalendarResolver.events(for: day, calendar: utc).subtracting(seasons), "\(day)")
        }
    }

    func testHemisphereFollowsTheLatitudeThenTheTimeZone() {
        func south(_ latitude: Double?, _ zone: String) -> Bool {
            SnoopyCalendarResolver.isSouthernHemisphere(latitude: latitude, timeZone: TimeZone(identifier: zone)!)
        }
        XCTAssertTrue(south(-33.87, "Asia/Shanghai"))
        XCTAssertFalse(south(39.9, "Australia/Sydney"))
        XCTAssertFalse(south(0, "Australia/Sydney"))
        for zone in ["Australia/Sydney", "Pacific/Auckland", "America/Sao_Paulo", "America/Argentina/Buenos_Aires",
                     "America/Santiago", "Africa/Johannesburg"] {
            XCTAssertTrue(south(nil, zone), zone)
        }
        for zone in ["Asia/Shanghai", "Asia/Singapore", "America/New_York", "America/Bogota", "Europe/London", "GMT"] {
            XCTAssertFalse(south(nil, zone), zone)
        }
    }

    func testAnyDayIsAlwaysAmongCalendarEvents() {
        let start = date(1, 1, year: 2028)
        for offset in 0..<366 {
            let day = utc.date(byAdding: .day, value: offset, to: start)!
            XCTAssertTrue(SnoopyCalendarResolver.events(for: day, calendar: utc).contains("anyDay"), "\(day)")
        }
        for identifier in [Calendar.Identifier.chinese, .persian, .hebrew, .islamicUmmAlQura] {
            var calendar = Calendar(identifier: identifier)
            calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
            XCTAssertTrue(SnoopyCalendarResolver.events(for: date(7, 11), calendar: calendar).contains("anyDay"))
        }
    }

    func testSportsSeasonBoundariesIncludingYearWrap() {
        let windows: [(event: String, first: (Int, Int), last: (Int, Int))] = [
            ("baseballSeason", (3, 20), (11, 5)), ("basketballSeason", (10, 15), (6, 25)), ("footballSeason", (9, 1), (2, 15)),
        ]
        for (event, first, last) in windows {
            let start = date(first.0, first.1), end = date(last.0, last.1)
            func contains(_ day: Date, offset: Int = 0) -> Bool {
                SnoopyCalendarResolver.events(for: utc.date(byAdding: .day, value: offset, to: day)!, calendar: utc).contains(event)
            }
            XCTAssertTrue(contains(start), event)
            XCTAssertTrue(contains(start, offset: 1), event)
            XCTAssertFalse(contains(start, offset: -1), event)
            XCTAssertTrue(contains(end), event)
            XCTAssertTrue(contains(end, offset: -1), event)
            XCTAssertFalse(contains(end, offset: 1), event)
        }
        // Winter leagues span New Year; baseball does not.
        for (month, day, year) in [(12, 31, 2026), (1, 1, 2027), (2, 1, 2027)] {
            let events = calendarEvents(month, day, year: year)
            XCTAssertTrue(events.isSuperset(of: ["basketballSeason", "footballSeason", "hockeySeason"]), "\(month)/\(day)")
            XCTAssertFalse(events.contains("baseballSeason"), "\(month)/\(day)")
        }
        let july = calendarEvents(7, 15)
        XCTAssertTrue(july.contains("baseballSeason"))
        XCTAssertTrue(july.isDisjoint(with: ["basketballSeason", "footballSeason", "hockeySeason"]))
        XCTAssertTrue(calendarEvents(2, 29, year: 2028).contains("basketballSeason"))
        XCTAssertFalse(calendarEvents(2, 29, year: 2028).contains("footballSeason"))

        // The boundary is a local date: 20:00 UTC on March 19 is already opening day in Tokyo.
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let evening = date(3, 19, hour: 20)
        XCTAssertFalse(SnoopyCalendarResolver.events(for: evening, calendar: utc).contains("baseballSeason"))
        XCTAssertTrue(SnoopyCalendarResolver.events(for: evening, calendar: tokyo).contains("baseballSeason"))
        var persian = Calendar(identifier: .persian)
        persian.timeZone = tokyo.timeZone
        XCTAssertTrue(SnoopyCalendarResolver.events(for: evening, calendar: persian).contains("baseballSeason"))
    }

    func testEverySportsSeasonIsOneContiguousWindowOfTheYear() {
        let start = date(1, 1)
        let days = (0..<365).map { SnoopyCalendarResolver.events(for: utc.date(byAdding: .day, value: $0, to: start)!, calendar: utc) }
        for event in Self.sportsSeasons {
            let active = days.map { $0.contains(event) }
            XCTAssertTrue(active.contains(true), event)
            XCTAssertTrue(active.contains(false), event)
            let changes = zip(active, active.dropFirst() + [active[0]]).filter { $0 != $1 }.count
            XCTAssertEqual(changes, 2, event)
        }
        // Summer tournaments and the winter awards run.
        XCTAssertTrue(calendarEvents(6, 1).isSuperset(of: ["soccerSeason", "tennisSeason", "golfSeason", "formula1Season"]))
        XCTAssertTrue(calendarEvents(2, 1).contains("awardsSeason"))
        XCTAssertFalse(calendarEvents(7, 15).contains("awardsSeason"))
        // Existing events are unaffected.
        XCTAssertTrue(calendarEvents(12, 25).isSuperset(of: ["christmas", "christmasSeason", "winter", "anyDay"]))
        XCTAssertFalse(calendarEvents(7, 15).contains("christmasSeason"))
    }
}

/// `SnoopyPreferences.defaults` is created once per process from
/// `SNOOPY_PREFERENCES_SUITE`. These tests point it at a throw-away plist in
/// the temporary directory before anything else reads it, and skip rather
/// than touch the user's real settings when that was not possible.
final class SoundPreferenceTests: XCTestCase {
    private static let keys = ["SnoopySoundEnabled", "SnoopyWallpaperSoundEnabled", "SnoopySoundVolume",
                               SnoopyPreferences.unifiedDisplaysEnabledKey]
    private static let isolatedSuite = FileManager.default.temporaryDirectory
        .appendingPathComponent("SnoopySoundPreferences-" + UUID().uuidString).path
    private static var previousSuite: String?

    private static var isIsolated: Bool {
        SnoopyPreferences.suiteName == isolatedSuite && SnoopyPreferences.defaults !== UserDefaults.standard
            && !SnoopyPreferences.readsUserDomainFile
    }

    override class func setUp() {
        super.setUp()
        previousSuite = ProcessInfo.processInfo.environment["SNOOPY_PREFERENCES_SUITE"]
        setenv("SNOOPY_PREFERENCES_SUITE", isolatedSuite, 1)
        _ = SnoopyPreferences.suiteName
    }

    override class func tearDown() {
        if let previousSuite { setenv("SNOOPY_PREFERENCES_SUITE", previousSuite, 1) } else { unsetenv("SNOOPY_PREFERENCES_SUITE") }
        if isIsolated { SnoopyPreferences.defaults.synchronize() }
        try? FileManager.default.removeItem(atPath: isolatedSuite + ".plist")
        super.tearDown()
    }

    override func tearDown() {
        if Self.isIsolated { Self.keys.forEach(SnoopyPreferences.defaults.removeObject(forKey:)) }
        super.tearDown()
    }

    private func isolatedDefaults() throws -> UserDefaults {
        try XCTSkipUnless(Self.isIsolated, "SnoopyPreferences was already bound to \(SnoopyPreferences.suiteName)")
        Self.keys.forEach(SnoopyPreferences.defaults.removeObject(forKey:))
        return SnoopyPreferences.defaults
    }

    func testSoundDefaultsAreOffWithUnifiedDisplaysOnAtFullVolume() throws {
        _ = try isolatedDefaults()
        XCTAssertFalse(SnoopyPreferences.soundEnabled)
        XCTAssertFalse(SnoopyPreferences.wallpaperSoundEnabled)
        XCTAssertEqual(SnoopyPreferences.soundVolume, 1)
        XCTAssertTrue(SnoopyPreferences.unifiedDisplaysEnabled)
        SnoopyPreferences.unifiedDisplaysEnabled = false
        XCTAssertFalse(SnoopyPreferences.unifiedDisplaysEnabled)
    }

    func testSoundNeedsUnifiedDisplaysOnlyWithSeveralDisplays() {
        XCTAssertTrue(SnoopyPreferences.soundAllowed(unifiedDisplays: false, displayCount: 1))
        XCTAssertFalse(SnoopyPreferences.soundAllowed(unifiedDisplays: false, displayCount: 2))
        XCTAssertTrue(SnoopyPreferences.soundAllowed(unifiedDisplays: true, displayCount: 2))
    }

    func testSoundSettingsRoundTrip() throws {
        let defaults = try isolatedDefaults()
        SnoopyPreferences.soundEnabled = false
        SnoopyPreferences.wallpaperSoundEnabled = true
        SnoopyPreferences.soundVolume = 0.35
        XCTAssertFalse(SnoopyPreferences.soundEnabled)
        XCTAssertTrue(SnoopyPreferences.wallpaperSoundEnabled)
        XCTAssertEqual(SnoopyPreferences.soundVolume, 0.35, accuracy: 1e-9)
        XCTAssertEqual(defaults.object(forKey: "SnoopySoundEnabled") as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: "SnoopyWallpaperSoundEnabled") as? Bool, true)
        XCTAssertEqual(defaults.double(forKey: "SnoopySoundVolume"), 0.35, accuracy: 1e-9)

        SnoopyPreferences.soundEnabled = true
        SnoopyPreferences.wallpaperSoundEnabled = false
        SnoopyPreferences.soundVolume = 0
        XCTAssertTrue(SnoopyPreferences.soundEnabled)
        XCTAssertFalse(SnoopyPreferences.wallpaperSoundEnabled)
        XCTAssertEqual(SnoopyPreferences.soundVolume, 0)
    }

    func testSoundVolumeIsClampedOnWriteAndRead() throws {
        let defaults = try isolatedDefaults()
        for (written, expected) in [(1.5, 1.0), (-0.2, 0.0), (Double.infinity, 1.0), (-Double.infinity, 0.0), (0.5, 0.5)] {
            SnoopyPreferences.soundVolume = written
            XCTAssertEqual(defaults.double(forKey: "SnoopySoundVolume"), expected, "\(written)")
            XCTAssertEqual(SnoopyPreferences.soundVolume, expected, "\(written)")
        }
        SnoopyPreferences.soundVolume = .nan
        XCTAssertTrue((0...1).contains(SnoopyPreferences.soundVolume))
        for (stored, expected) in [(7.0, 1.0), (-3.0, 0.0), (0.25, 0.25)] {
            defaults.set(stored, forKey: "SnoopySoundVolume")
            XCTAssertEqual(SnoopyPreferences.soundVolume, expected, "\(stored)")
        }
    }

    func testSoundSettingsAcceptStringsWrittenByDefaultsCommand() throws {
        let defaults = try isolatedDefaults()
        defaults.set("NO", forKey: "SnoopySoundEnabled")
        defaults.set("YES", forKey: "SnoopyWallpaperSoundEnabled")
        XCTAssertFalse(SnoopyPreferences.soundEnabled)
        XCTAssertTrue(SnoopyPreferences.wallpaperSoundEnabled)
        for (stored, expected) in [("0.25", 0.25), ("3", 1.0), ("-1", 0.0), ("loud", 1.0), ("nan", 1.0)] {
            defaults.set(stored, forKey: "SnoopySoundVolume")
            XCTAssertEqual(SnoopyPreferences.soundVolume, expected, stored)
        }
    }
}

// MARK: Index text shaped like the generator output

private extension AudioTests {
    /// Records copied from a merged tvOS 27.3 index (media lists shortened).
    static let generatorIndex = #"""
    {
      "assetRoot": "SnoopyAssets",
      "assets": [
        {
          "bundle": "BDL_000_CORE_4K_v22", "endCharacterBasePoseID": "101_BP002", "id": "101_AP010",
          "integrity": {"mediaFileCount": 1, "metadata": true, "missingAudio": [], "missingMedia": [], "missingSpriteMedia": [], "status": false, "valid": true, "version": true},
          "media": [{"bytes": 2179924, "name": "101_AP010_Loop.mov", "relativePath": "BDL_000_CORE_4K_v22/101_AP010.icasset/101_AP010_Loop.mov", "suffix": ".mov"}],
          "metadataType": "characterAdditionalPose", "parentIdleSceneIDs": null,
          "relativePath": "BDL_000_CORE_4K_v22/101_AP010.icasset",
          "relevancyData": {"dependencies": [], "exclusions": [{"category": "sceneFullscreenEffectVisitor", "info": [{"weather": {"condition": "windy"}}, {"weather": {"condition": "rainy"}}]}], "info": []},
          "sprites": [{"assetBaseName": "101_AP010_Loop", "assetSize": [1920.0, 1080.0], "contentPath": "assetContainer.content.phasedSprites.phasedSprites.loopSprites.sprites.0", "customTiming": null, "endBehavior": "loop", "frameIndexDigitCount": 2, "mediaFiles": ["101_AP010_Loop.mov"], "metadataPath": "assetContainer.content.phasedSprites.phasedSprites.loopSprites.sprites.0", "phase": "loop", "placement": {"anchored": {"alignment": "center", "to": "viewport"}}, "plane": "foregroundCharacter", "spriteType": "video"}],
          "startCharacterBasePoseID": "101_BP001", "status": null, "transitionCategoryIDs": [], "version": {"majorVersion": 3, "minorVersion": 0}
        },
        {
          "audio": {
            "clips": [
              {"spriteBaseName": "101_AP010_Loop", "variants": ["101_AP010_Loop_MX.m4a", "101_AP010_Loop_MX_A10.m4a", "101_AP010_Loop_MX_A3.m4a"]},
              {"spriteBaseName": "101_AP010_Intro_From_BP001", "variants": ["101_AP010_Intro_From_BP001_MX.m4a"]}
            ],
            "parentItemID": "101_AP010"
          },
          "bundle": "BDL_000_CORE_4K_v22", "endCharacterBasePoseID": null, "id": "101_AP010_MX",
          "integrity": {"mediaFileCount": 4, "metadata": true, "missingAudio": [], "missingMedia": [], "missingSpriteMedia": [], "status": false, "valid": true, "version": true},
          "media": [
            {"bytes": 213929, "name": "101_AP010_Intro_From_BP001_MX.m4a", "relativePath": "BDL_000_CORE_4K_v22/101_AP010_MX.icasset/101_AP010_Intro_From_BP001_MX.m4a", "suffix": ".m4a"},
            {"bytes": 32385, "name": "101_AP010_Loop_MX.m4a", "relativePath": "BDL_000_CORE_4K_v22/101_AP010_MX.icasset/101_AP010_Loop_MX.m4a", "suffix": ".m4a"},
            {"bytes": 32269, "name": "101_AP010_Loop_MX_A10.m4a", "relativePath": "BDL_000_CORE_4K_v22/101_AP010_MX.icasset/101_AP010_Loop_MX_A10.m4a", "suffix": ".m4a"},
            {"bytes": 32359, "name": "101_AP010_Loop_MX_A3.m4a", "relativePath": "BDL_000_CORE_4K_v22/101_AP010_MX.icasset/101_AP010_Loop_MX_A3.m4a", "suffix": ".m4a"}
          ],
          "metadataType": "spriteContainerAudio", "parentIdleSceneIDs": null,
          "relativePath": "BDL_000_CORE_4K_v22/101_AP010_MX.icasset",
          "relevancyData": {"dependencies": [], "exclusions": [], "info": []},
          "sprites": [], "startCharacterBasePoseID": null, "status": null, "transitionCategoryIDs": [],
          "version": {"majorVersion": 3, "minorVersion": 0}
        },
        {
          "ambientBed": {"discreteLayer": null, "layer": "baseContinuous", "loopable": true, "requiresFadeIn": true, "requiresFadeOut": true, "variants": ["AMB_BC_ForestDay_01_MX.m4a"]},
          "bundle": "BDL_000_CORE_4K_v22", "endCharacterBasePoseID": null, "id": "AMB_BC_ForestDay_01_MX",
          "integrity": {"mediaFileCount": 1, "metadata": true, "missingAudio": [], "missingMedia": [], "missingSpriteMedia": [], "status": false, "valid": true, "version": true},
          "media": [{"bytes": 10162541, "name": "AMB_BC_ForestDay_01_MX.m4a", "relativePath": "BDL_000_CORE_4K_v22/AMB_BC_ForestDay_01_MX.icasset/AMB_BC_ForestDay_01_MX.m4a", "suffix": ".m4a"}],
          "metadataType": "ambientBedClipSequence", "parentIdleSceneIDs": null,
          "relativePath": "BDL_000_CORE_4K_v22/AMB_BC_ForestDay_01_MX.icasset",
          "relevancyData": {
            "dependencies": [{"category": "idleScene", "info": [{"sceneLocation": {"sceneLocation": "woodlands"}}]}],
            "exclusions": [{"category": "idleScene", "info": [{"sceneLocation": {"sceneLocation": "backyard"}}, {"sceneLocation": {"sceneLocation": "publicPark"}}]}],
            "info": [{"timeOfDay": {"timeOfDay": "morning"}}, {"timeOfDay": {"timeOfDay": "afternoon"}}]
          },
          "sprites": [], "startCharacterBasePoseID": null, "status": null, "transitionCategoryIDs": [],
          "version": {"majorVersion": 3, "minorVersion": 0}
        },
        {
          "ambientBed": {"discreteLayer": "background", "layer": "discrete", "loopable": false, "requiresFadeIn": false, "requiresFadeOut": false, "variants": ["AMB_DB_chickadee_01_MX.m4a"]},
          "bundle": "BDL_000_CORE_4K_v22", "endCharacterBasePoseID": null, "id": "AMB_DB_Chickadee_MX",
          "integrity": {"mediaFileCount": 1, "metadata": true, "missingAudio": [], "missingMedia": [], "missingSpriteMedia": [], "status": false, "valid": true, "version": true},
          "media": [{"bytes": 709889, "name": "AMB_DB_chickadee_01_MX.m4a", "relativePath": "BDL_000_CORE_4K_v22/AMB_DB_Chickadee_MX.icasset/AMB_DB_chickadee_01_MX.m4a", "suffix": ".m4a"}],
          "metadataType": "ambientBedClipSequence", "parentIdleSceneIDs": null,
          "relativePath": "BDL_000_CORE_4K_v22/AMB_DB_Chickadee_MX.icasset",
          "relevancyData": {
            "dependencies": [{"category": "idleScene", "info": [{"sceneLocation": {"sceneLocation": "backyard"}}]}],
            "exclusions": [{"category": "idleScene", "info": [{"sceneLocation": {"sceneLocation": "publicPark"}}, {"sceneLocation": {"sceneLocation": "woodlands"}}]}],
            "info": [{"timeOfDay": {"timeOfDay": "morning"}}, {"timeOfDay": {"timeOfDay": "afternoon"}}, {"calendar": {"event": "spring"}}, {"calendar": {"event": "summer"}}]
          },
          "sprites": [], "startCharacterBasePoseID": null, "status": null, "transitionCategoryIDs": [],
          "version": {"majorVersion": 3, "minorVersion": 0}
        },
        {
          "bundle": "BDL_000_CORE_4K_v22", "endCharacterBasePoseID": null, "id": "103_IS022",
          "idleScene": {"exclusions": {"excludedCharacterAdditionalPoses": [], "excludedCharacterMoments": [], "excludedPalettes": [], "excludedVisitors": []}, "sceneOffset": null},
          "integrity": {"mediaFileCount": 1, "metadata": true, "missingAudio": [], "missingMedia": [], "missingSpriteMedia": [], "status": false, "valid": true, "version": true},
          "media": [{"bytes": 259864, "name": "103_IS022_00.heic", "relativePath": "BDL_000_CORE_4K_v22/103_IS022.icasset/103_IS022_00.heic", "suffix": ".heic"}],
          "metadataType": "idleScene", "parentIdleSceneIDs": null,
          "relativePath": "BDL_000_CORE_4K_v22/103_IS022.icasset",
          "relevancyData": {"dependencies": [], "exclusions": [], "info": [{"calendar": {"event": "baseballSeason"}}, {"sceneLocation": {"sceneLocation": "backyard"}}]},
          "sprites": [{"assetBaseName": "103_IS022", "assetSize": [960.0, 720.0], "contentPath": "assetContainer.content.oneShotSprites.oneShotSprites.sprites.0", "customTiming": {"end": 0, "start": 0}, "endBehavior": "freeze", "frameIndexDigitCount": 2, "mediaFiles": ["103_IS022_00.heic"], "metadataPath": "assetContainer.content.oneShotSprites.oneShotSprites.sprites.0", "phase": "oneShot", "placement": {"anchored": {"alignment": "bottom", "to": "viewport"}}, "plane": "centerpiece", "spriteType": "frameSequence"}],
          "startCharacterBasePoseID": null, "status": null, "transitionCategoryIDs": [], "version": {"majorVersion": 1, "minorVersion": 0}
        },
        {
          "bundle": "idlechara_bundle1-5_4K_v2", "endCharacterBasePoseID": null, "id": "101_AS003",
          "integrity": {"mediaFileCount": 1, "metadata": true, "missingAudio": [], "missingMedia": [], "missingSpriteMedia": [], "status": true, "valid": true, "version": true},
          "media": [{"bytes": 139121752, "durationSeconds": 40, "effectiveEndSeconds": 33.62, "name": "101_AS003.mov", "relativePath": "idlechara_bundle1-5_4K_v2/101_AS003.icasset/101_AS003.mov", "suffix": ".mov"}],
          "metadataType": "activeScene", "parentIdleSceneIDs": null,
          "relativePath": "idlechara_bundle1-5_4K_v2/101_AS003.icasset",
          "relevancyData": {"dependencies": [], "exclusions": [], "info": [{"calendar": {"event": "spring"}}, {"calendar": {"event": "summer"}}]},
          "sprites": [{"assetBaseName": "101_AS003", "assetSize": [1920.0, 1080.0], "contentPath": "assetContainer.content.oneShotSprites.oneShotSprites.sprites.0", "customTiming": null, "endBehavior": "freeze", "frameIndexDigitCount": 2, "mediaFiles": ["101_AS003.mov"], "metadataPath": "assetContainer.content.oneShotSprites.oneShotSprites.sprites.0", "phase": "oneShot", "placement": {"anchored": {"alignment": "center", "to": "viewport"}}, "plane": "centerpiece", "spriteType": "video"}],
          "startCharacterBasePoseID": null, "status": 2, "transitionCategoryIDs": ["Category_DayDreamOneGood", "Category_DayDreamTwoGood"],
          "version": {"majorVersion": 1, "minorVersion": 0}
        }
      ],
      "bundles": [
        {"activeDateRange": null, "assetCount": 206, "compatibilityVersion": {"major": 4, "minor": 0}, "manifest": {"assetPaths": ["101_AP010.icasset", "101_AP010_MX.icasset"]}, "name": "BDL_000_CORE_4K_v22", "preferredOrder": 1},
        {"activeDateRange": null, "assetCount": 146, "compatibilityVersion": {"major": 1, "minor": 0}, "manifest": {"assetPaths": ["101_AP001.icasset"], "overrideModelVersion": {"majorVersion": 1, "minorVersion": 0}}, "name": "idlechara_bundle0_4K_v9", "preferredOrder": 0},
        {"activeDateRange": null, "assetCount": 8, "compatibilityVersion": {"major": null, "minor": null}, "manifest": null, "name": "idlechara_bundle1-5_4K_v2", "preferredOrder": 3},
        {"activeDateRange": {"endDate": "2025-02-01", "startDate": "2024-11-01"}, "assetCount": 11, "compatibilityVersion": null, "manifest": null, "name": "idlechara_bundle2_4K_v4", "preferredOrder": 2},
        {"activeDateRange": null, "assetCount": 7, "manifest": null, "name": "idlechara_bundle3_4K_v1", "preferredOrder": 4}
      ],
      "errors": [],
      "generatedAt": "2026-12-03T06:58:40.281165+00:00",
      "schemaVersion": 1,
      "summary": {"assetCount": 6, "audioAssetCount": 3, "bundleCount": 5, "metadataTypes": {"activeScene": 1, "ambientBedClipSequence": 2, "characterAdditionalPose": 1, "idleScene": 1, "spriteContainerAudio": 1}, "validAssetCount": 6}
    }
    """#

    /// The index format shipped before the tvOS 27.3 assets were known.
    static let oldFormatIndex = #"""
    {
      "assetRoot": "SnoopyAssets",
      "assets": [
        {
          "bundle": "idlechara_bundle0_4K_v9", "endCharacterBasePoseID": "101_BP001", "id": "101_AP001",
          "integrity": {"mediaFileCount": 1, "metadata": true, "missingMedia": [], "valid": true},
          "media": [{"bytes": 118859, "name": "101_AP001_Intro_From_BP003.mov", "relativePath": "idlechara_bundle0_4K_v9/101_AP001.icasset/101_AP001_Intro_From_BP003.mov", "suffix": ".mov"}],
          "metadataType": "characterAdditionalPose", "relativePath": "idlechara_bundle0_4K_v9/101_AP001.icasset",
          "relevancyData": {"dependencies": [], "exclusions": [], "info": []},
          "sprites": [{"assetBaseName": "101_AP001_Intro_From_BP003", "assetSize": [1920, 1080], "customTiming": null, "endBehavior": "freeze", "frameIndexDigitCount": 2, "mediaFiles": ["101_AP001_Intro_From_BP003.mov"], "metadataPath": "characterAdditionalPose._0.assetContainer.content.phasedSprites.phasedSprites.introSprites.sprites.0", "phase": "intro", "placement": {"anchored": {"alignment": "center", "to": "viewport"}}, "plane": "foregroundCharacter", "spriteType": "video"}],
          "startCharacterBasePoseID": "101_BP003", "status": null, "transitionCategoryIDs": [], "version": {"majorVersion": 1, "minorVersion": 0}
        },
        {
          "bundle": "idlechara_bundle1-5_4K_v2", "id": "101_AS003",
          "integrity": {"mediaFileCount": 1, "metadata": true, "missingMedia": [], "valid": true},
          "media": [{"bytes": 139121752, "durationSeconds": 40.0, "effectiveEndSeconds": 33.62, "name": "101_AS003.mov", "relativePath": "idlechara_bundle1-5_4K_v2/101_AS003.icasset/101_AS003.mov", "suffix": ".mov"}],
          "metadataType": "activeScene", "relativePath": "idlechara_bundle1-5_4K_v2/101_AS003.icasset",
          "relevancyData": {"dependencies": [], "exclusions": [], "info": [{"calendar": {"event": "spring"}}, {"calendar": {"event": "summer"}}]},
          "sprites": [{"assetBaseName": "101_AS003", "assetSize": [1920, 1080], "customTiming": null, "endBehavior": "freeze", "frameIndexDigitCount": 2, "mediaFiles": ["101_AS003.mov"], "metadataPath": "activeScene._0.assetContainer.content.oneShotSprites.oneShotSprites.sprites.0", "phase": "oneShot", "placement": {"anchored": {"alignment": "center", "to": "viewport"}}, "plane": "centerpiece", "spriteType": "video"}],
          "status": "2", "transitionCategoryIDs": ["Category_DayDreamOneGood"], "version": {"majorVersion": 1, "minorVersion": 0}
        }
      ],
      "bundles": [{"assetCount": 146, "name": "idlechara_bundle0_4K_v9"}, {"assetCount": 8, "name": "idlechara_bundle1-5_4K_v2"}],
      "errors": [],
      "schemaVersion": 1,
      "summary": {"assetCount": 2, "bundleCount": 2, "invalidAssetCount": 0, "videoTimingCount": 1}
    }
    """#
}
