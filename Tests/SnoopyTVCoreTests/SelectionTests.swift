import XCTest
@testable import SnoopyTVCore

final class SelectionTests: XCTestCase {
    private func asset(_ id: String, condition: String? = nil) -> AssetRecord {
        let info: JSONValue = condition.map { .array([.object(["weather": .object(["condition": .string($0)])])]) } ?? .array([])
        return AssetRecord(id: id, bundle: "bundle", relativePath: id, path: nil, metadataType: "activeScene", type: nil, status: nil,
                           relevancyData: .object(["info": info]), sprites: [SpriteRecord(metadataPath: nil, contentPath: nil, spriteType: "video", assetBaseName: id,
                           assetSize: [1920,1080], frameIndexDigitCount: 2, mediaFiles: [id + ".mov"], media: nil, endBehavior: "freeze",
                           customTiming: nil, placement: nil, plane: "centerpiece")], integrity: IntegrityRecord(valid: true, metadata: nil, version: nil, status: nil, missingMedia: nil, missingSpriteMedia: nil))
    }

    func testWeatherSpecificAssetWins() {
        let engine = SelectionEngine()
        var memory = SelectionMemory()
        let context = SelectionContext(weatherConditions: ["snowy"])
        let selected = engine.choose(from: [asset("generic"), asset("snow", condition: "snowy")], context: context, memory: &memory, seed: 1)
        XCTAssertEqual(selected?.id, "snow")
    }

    func testEmptyInfoRemainsGenericCandidate() {
        XCTAssertNotNil(RelevancyScorer().score(
            asset("generic"), context: SelectionContext(), memory: SelectionMemory()
        ))
    }

    func testRecentAssetIsAvoidedWhenTie() {
        let engine = SelectionEngine()
        var memory = SelectionMemory(lastSelectedID: "one")
        let context = SelectionContext(weatherConditions: ["clear"])
        let selected = engine.choose(from: [asset("one"), asset("two")], context: context, memory: &memory, seed: 2)
        XCTAssertEqual(selected?.id, "two")
    }

    func testTieBreakVariesAcrossRandomSeeds() {
        let engine = SelectionEngine()
        let values = Set((0..<64).compactMap { seed -> String? in
            var memory = SelectionMemory()
            return engine.choose(
                from: [asset("one"), asset("two"), asset("three")],
                context: SelectionContext(), memory: &memory, seed: UInt64(seed)
            )?.id
        })
        XCTAssertEqual(values, ["one", "two", "three"])
    }

    func testSelectionMemoryDecodesLegacyPayloadAndTracksPoolsIndependently() throws {
        let legacy = #"{"lastSelectedID":"old","recentIDs":["old"],"playCounts":{"old":2}}"#.data(using: .utf8)!
        var memory = try JSONDecoder().decode(SelectionMemory.self, from: legacy)
        XCTAssertEqual(memory.lastSelectedID, "old")
        XCTAssertTrue(memory.recentIDsByPool.isEmpty)

        memory.record("active-a", in: "activeVideos")
        memory.record("idle-a", in: "idleScenes")
        XCTAssertEqual(memory.lastSelectedID(in: "activeVideos"), "active-a")
        XCTAssertEqual(memory.lastSelectedID(in: "idleScenes"), "idle-a")
        XCTAssertEqual(memory.recentIDs(in: "activeVideos"), ["active-a"])

        let roundTrip = try JSONDecoder().decode(
            SelectionMemory.self, from: JSONEncoder().encode(memory)
        )
        XCTAssertEqual(roundTrip.recentIDs(in: "idleScenes"), ["idle-a"])
    }

    func testWeightedSessionChoiceUsesEveryCandidateWithoutReplacement() {
        var state = PlaybackSessionState()
        let weighted = [
            WeightedAsset(asset: asset("generic"), weight: 1),
            WeightedAsset(asset: asset("seasonal"), weight: 8),
            WeightedAsset(asset: asset("other"), weight: 2),
        ]
        let firstCycle = (0..<3).compactMap {
            state.chooseWeighted(from: weighted, pool: "active", seed: UInt64($0))?.id
        }
        XCTAssertEqual(Set(firstCycle), Set(["generic", "seasonal", "other"]))
    }

    func testWeightedChoiceFavorsRelevantAssetsAcrossSeedsWithoutExcludingGeneric() {
        let weighted = [
            WeightedAsset(asset: asset("generic"), weight: 1),
            WeightedAsset(asset: asset("holiday"), weight: 8),
        ]
        var holidayCount = 0
        var genericCount = 0
        for seed in UInt64(0)..<256 {
            var state = PlaybackSessionState()
            switch state.chooseWeighted(from: weighted, pool: "active", seed: seed)?.id {
            case "holiday": holidayCount += 1
            case "generic": genericCount += 1
            default: break
            }
        }
        XCTAssertGreaterThan(holidayCount, genericCount)
        XCTAssertGreaterThan(genericCount, 0)
    }

    func testSelectionPolicyKeepsContextBoostButCorrectsHistoricalOverplay() {
        let generic = asset("generic")
        let snow = asset("snow", condition: "snowy")
        let policy = SelectionPolicy()
        let context = SelectionContext(weatherConditions: ["snowy"])

        let fresh = Dictionary(uniqueKeysWithValues: policy.weightedAssets(
            from: [generic, snow], context: context, memory: SelectionMemory(), pool: "activeVideos"
        ).map { ($0.asset.id, $0.weight) })
        XCTAssertGreaterThan(fresh["snow"]!, fresh["generic"]!)

        let historical = SelectionMemory(
            playCountsByPool: ["activeVideos": ["generic": 0, "snow": 15]]
        )
        let corrected = Dictionary(uniqueKeysWithValues: policy.weightedAssets(
            from: [generic, snow], context: context, memory: historical, pool: "activeVideos"
        ).map { ($0.asset.id, $0.weight) })
        XCTAssertLessThan(corrected["snow"]!, corrected["generic"]!)
    }

    func testPrimaryVisualPoolsKeepLongCooldownAcrossSessionRestarts() {
        let assets = (0..<25).map { asset("scene-\($0)") }
        let policy = SelectionPolicy()
        let context = SelectionContext()
        var memory = SelectionMemory()
        var selectedIDs: [String] = []

        for seed in UInt64(0)..<100 {
            var weighted = policy.weightedAssets(
                from: assets, context: context, memory: memory, pool: "activeVideos"
            )
            let limit = policy.recentLimit(for: "activeVideos", candidateCount: weighted.count)
            let recent = Set(memory.recentIDs(in: "activeVideos", limit: limit))
            let fresh = weighted.filter { !recent.contains($0.asset.id) }
            if !fresh.isEmpty { weighted = fresh }
            var session = PlaybackSessionState()
            let selected = session.chooseWeighted(
                from: weighted, pool: "activeVideos", seed: seed
            )!
            XCTAssertFalse(memory.recentIDs(in: "activeVideos", limit: limit).contains(selected.id))
            memory.record(selected.id, in: "activeVideos", recentLimit: limit)
            selectedIDs.append(selected.id)
        }

        XCTAssertEqual(policy.recentLimit(for: "activeVideos", candidateCount: assets.count), 12)
        for index in selectedIDs.indices where index >= 12 {
            XCTAssertFalse(selectedIDs[(index - 12)..<index].contains(selectedIDs[index]))
        }
    }

    func testFreeWeatherCodesMapToAuthoredSnoopyConditions() {
        XCTAssertEqual(
            SnoopyWeatherConditionMapper.conditions(wmoCode: 0, isDay: true),
            ["clear", "sunny"]
        )
        XCTAssertEqual(
            SnoopyWeatherConditionMapper.conditions(wmoCode: 63, windSpeed: 35),
            ["rainy", "windy"]
        )
        XCTAssertEqual(
            SnoopyWeatherConditionMapper.conditions(wmoCode: 67),
            ["icy", "rainy"]
        )
        XCTAssertEqual(
            SnoopyWeatherConditionMapper.conditions(wmoCode: 95),
            ["stormy"]
        )
        XCTAssertEqual(
            SnoopyWeatherConditionMapper.conditions(wmoCode: -1),
            []
        )
    }

    func testCalendarResolverCoversSummerAndPeanutsDates() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let birthday = calendar.date(from: DateComponents(year: 2026, month: 8, day: 10))!
        let events = SnoopyCalendarResolver.events(for: birthday, calendar: calendar)
        XCTAssertTrue(events.contains("summer"))
        XCTAssertTrue(events.contains("peanutsSnoopysBirthday"))
    }

    func testNestedHourlyEventMatchesRuntimeMetadataShape() {
        let hourly = AssetRecord(
            id: "sunrise", bundle: "bundle", relativePath: "sunrise", metadataType: "activeScene",
            relevancyData: .object(["info": .array([
                .object(["hourlyEvent": .object(["hourlyEvent": .object(["sunrise": .object([:])])])])
            ])])
        )
        XCTAssertNotNil(RelevancyScorer().score(
            hourly, context: SelectionContext(hourlyEvents: ["sunrise"]), memory: SelectionMemory()
        ))
        XCTAssertNil(RelevancyScorer().score(
            hourly, context: SelectionContext(hourlyEvents: ["sunset"]), memory: SelectionMemory()
        ))
    }

    func testMoonWeatherConditionMatchesEphemerisContext() {
        let moonVisitor = asset("moon", condition: "moonFull")
        XCTAssertNotNil(RelevancyScorer().score(
            moonVisitor,
            context: SelectionContext(moonPhases: ["moonFull"]),
            memory: SelectionMemory()
        ))
    }

    func testMoonVisitorNeedsItsTimeOfDayAndPhase() {
        // 102_VI015 as authored: evening or late night, and a crescent moon.
        let crescent = AssetRecord(
            id: "crescent", metadataType: "sceneVisitor",
            relevancyData: .object(["info": .array([
                .object(["timeOfDay": .object(["timeOfDay": .string("evening")])]),
                .object(["timeOfDay": .object(["timeOfDay": .string("lateNight")])]),
                .object(["weather": .object(["condition": .string("moonWaningCrescent")])]),
                .object(["weather": .object(["condition": .string("moonWaxingCrescent")])])
            ])])
        )
        let scorer = RelevancyScorer()
        XCTAssertNil(scorer.relevanceScore(crescent, context: SelectionContext(
            timeOfDay: "afternoon", moonPhases: ["moonWaningCrescent"])))
        XCTAssertNil(scorer.relevanceScore(crescent, context: SelectionContext(
            timeOfDay: "evening", moonPhases: ["moonFull"])))
        XCTAssertEqual(scorer.relevanceScore(crescent, context: SelectionContext(
            timeOfDay: "lateNight", moonPhases: ["moonWaningCrescent"])), 50)
    }

    func testWeatherPaletteNeedsItsWeatherAndTimeOfDay() {
        // ScenePalette_Cloudy_Day as authored.
        let cloudyDay = AssetRecord(
            id: "cloudy-day", metadataType: "scenePalette",
            relevancyData: .object(["info": .array([
                .object(["weather": .object(["condition": .string("cloudy")])]),
                .object(["timeOfDay": .object(["timeOfDay": .string("morning")])]),
                .object(["timeOfDay": .object(["timeOfDay": .string("afternoon")])])
            ])])
        )
        let scorer = RelevancyScorer()
        XCTAssertNil(scorer.relevanceScore(cloudyDay, context: SelectionContext(
            timeOfDay: "morning", weatherConditions: ["sunny"])))
        XCTAssertNil(scorer.relevanceScore(cloudyDay, context: SelectionContext(
            timeOfDay: "lateNight", weatherConditions: ["cloudy"])))
        XCTAssertNotNil(scorer.relevanceScore(cloudyDay, context: SelectionContext(
            timeOfDay: "afternoon", weatherConditions: ["cloudy"])))
    }

    func testCategoryDependencyRequiresMatchingActiveVisitorAndWeather() {
        let dependent = AssetRecord(
            id: "rain-companion", metadataType: "characterMoment",
            relevancyData: .object([
                "dependencies": .array([.object([
                    "category": .string("sceneFullscreenEffectVisitor"),
                    "info": .array([.object([
                        "weather": .object(["condition": .string("rainy")])
                    ])])
                ])]),
                "exclusions": .array([]), "info": .array([])
            ])
        )
        let scorer = RelevancyScorer()
        XCTAssertNil(scorer.score(
            dependent,
            context: SelectionContext(weatherConditions: ["rainy"]),
            memory: SelectionMemory()
        ))
        XCTAssertNotNil(scorer.score(
            dependent,
            context: SelectionContext(
                weatherConditions: ["rainy"],
                activeCategories: ["sceneFullscreenEffectVisitor"]
            ),
            memory: SelectionMemory()
        ))
        XCTAssertNil(scorer.score(
            dependent,
            context: SelectionContext(
                weatherConditions: ["sunny"],
                activeCategories: ["sceneFullscreenEffectVisitor"]
            ),
            memory: SelectionMemory()
        ))
    }

    func testConditionalCategoryExclusionDoesNotRemoveOrdinaryWeatherAction() {
        let excludedWithRainEffect = AssetRecord(
            id: "paper-kite", metadataType: "characterAdditionalPose",
            relevancyData: .object([
                "dependencies": .array([]),
                "exclusions": .array([.object([
                    "category": .string("sceneFullscreenEffectVisitor"),
                    "info": .array([.object([
                        "weather": .object(["condition": .string("rainy")])
                    ])])
                ])]),
                "info": .array([])
            ])
        )
        let scorer = RelevancyScorer()
        XCTAssertNotNil(scorer.score(
            excludedWithRainEffect,
            context: SelectionContext(weatherConditions: ["rainy"]),
            memory: SelectionMemory()
        ))
        XCTAssertNil(scorer.score(
            excludedWithRainEffect,
            context: SelectionContext(
                weatherConditions: ["rainy"],
                activeCategories: ["sceneFullscreenEffectVisitor"]
            ),
            memory: SelectionMemory()
        ))
    }

    func testHistoricalSeasonalBundleRepeatsMonthDayWindow() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let indexURL = root.appendingPathComponent("asset-index.json")
        let seasonal = asset("seasonal")
        let index = AssetIndex(
            schemaVersion: 1, assetRoot: ".", assetsRoot: nil, assets: [seasonal],
            bundles: [BundleRecord(name: "bundle", preferredOrder: 2,
                                   activeDateRange: DateRange(startDate: "2025-05-01", endDate: "2025-08-01"))]
        )
        try JSONEncoder().encode(index).write(to: indexURL)
        let store = try AssetStore(indexURL: indexURL)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let july2026 = calendar.date(from: DateComponents(year: 2026, month: 7, day: 11))!
        XCTAssertEqual(store.eligible([seasonal], on: july2026, calendar: calendar).map(\.id), ["seasonal"])
    }

    func testDuplicateBundleNamesKeepAssetsEligible() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let indexURL = root.appendingPathComponent("asset-index.json")
        let seasonal = asset("seasonal")
        let range = DateRange(startDate: "2025-05-01", endDate: "2025-08-01")
        let index = AssetIndex(
            schemaVersion: 1, assetRoot: ".", assetsRoot: nil, assets: [seasonal],
            bundles: [BundleRecord(name: "bundle", activeDateRange: range),
                      BundleRecord(name: "bundle", activeDateRange: range)]
        )
        try JSONEncoder().encode(index).write(to: indexURL)
        let store = try AssetStore(indexURL: indexURL)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let july = calendar.date(from: DateComponents(year: 2026, month: 7, day: 11))!
        let december = calendar.date(from: DateComponents(year: 2026, month: 12, day: 11))!
        XCTAssertEqual(store.eligible([seasonal], on: july, calendar: calendar).map(\.id), ["seasonal"])
        XCTAssertTrue(store.eligible([seasonal], on: december, calendar: calendar).isEmpty)
    }

    func testAuthoredDatesUseGregorianMonthsForAnySystemCalendar() throws {
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = TimeZone(secondsFromGMT: 0)!
        let christmas = gregorian.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 12))!
        let july = gregorian.date(from: DateComponents(year: 2026, month: 7, day: 11, hour: 12))!
        for identifier in [Calendar.Identifier.islamicUmmAlQura, .persian, .hebrew, .chinese] {
            var calendar = Calendar(identifier: identifier)
            calendar.timeZone = gregorian.timeZone
            XCTAssertTrue(SnoopyCalendarResolver.events(for: christmas, calendar: calendar).isSuperset(
                of: ["christmas", "christmasSeason", "winter"]
            ), "\(identifier)")
            XCTAssertFalse(SnoopyCalendarResolver.events(for: july, calendar: calendar).contains("christmasSeason"),
                           "\(identifier)")
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let indexURL = root.appendingPathComponent("asset-index.json")
        let seasonal = asset("seasonal")
        let index = AssetIndex(
            schemaVersion: 1, assetRoot: ".", assetsRoot: nil, assets: [seasonal],
            bundles: [BundleRecord(name: "bundle",
                                   activeDateRange: DateRange(startDate: "2025-05-01", endDate: "2025-08-01"))]
        )
        try JSONEncoder().encode(index).write(to: indexURL)
        let store = try AssetStore(indexURL: indexURL)
        var persian = Calendar(identifier: .persian)
        persian.timeZone = gregorian.timeZone
        XCTAssertEqual(store.eligible([seasonal], on: july, calendar: persian).map(\.id), ["seasonal"])
        XCTAssertTrue(store.eligible([seasonal], on: christmas, calendar: persian).isEmpty)
    }

    func testIdleSceneAndCharacterShareDesignViewport() {
        let idle = SpriteRecord(
            spriteType: "frameSequence", assetBaseName: "house", assetSize: [960, 720],
            placement: .object(["anchored": .object(["alignment": .string("bottom"), "to": .string("viewport")])])
        )
        let character = SpriteRecord(
            spriteType: "frameSequence", assetBaseName: "snoopy", assetSize: [1920, 1080],
            placement: .object(["anchored": .object(["alignment": .string("center"), "to": .string("viewport")])])
        )
        let viewport = CGRect(x: 0, y: 0, width: 960, height: 540)
        XCTAssertEqual(SpritePlacementResolver.frame(for: idle, in: viewport), CGRect(x: 240, y: 0, width: 480, height: 360))
        XCTAssertEqual(SpritePlacementResolver.frame(for: character, in: viewport), viewport)

        let sixteenByTen = CGRect(x: 0, y: 0, width: 960, height: 600)
        let idleFit = SpritePlacementResolver.frame(for: idle, in: sixteenByTen)
        XCTAssertEqual(idleFit.origin.x, 240, accuracy: 0.001)
        XCTAssertEqual(idleFit.origin.y, 30, accuracy: 0.001)
        XCTAssertEqual(idleFit.width, 480, accuracy: 0.001)
        XCTAssertEqual(idleFit.height, 360, accuracy: 0.001)
        let characterFit = SpritePlacementResolver.frame(for: character, in: sixteenByTen)
        XCTAssertEqual(characterFit.origin.x, 0, accuracy: 0.001)
        XCTAssertEqual(characterFit.origin.y, 30, accuracy: 0.001)
        XCTAssertEqual(characterFit.width, 960, accuracy: 0.001)
        XCTAssertEqual(characterFit.height, 540, accuracy: 0.001)
        let fit = SpritePlacementResolver.aspectFitFrame(
            contentSize: CGSize(width: 1920, height: 1080), in: sixteenByTen
        )
        XCTAssertEqual(fit, characterFit)
        XCTAssertTrue(sixteenByTen.contains(fit))
        let offsetCharacter = SpritePlacementResolver.frame(
            for: character, in: sixteenByTen, sceneOffset: PointRecord(x: 96, y: -54)
        )
        XCTAssertEqual(offsetCharacter.origin.x, 48, accuracy: 0.001)
        // tvOS y=-54 moves the scene up; AppKit's unflipped layers move up by +27.
        XCTAssertEqual(offsetCharacter.origin.y, 57, accuracy: 0.001)
        XCTAssertEqual(offsetCharacter.size, characterFit.size)

        let ultrawide = CGRect(x: 0, y: 0, width: 1200, height: 500)
        let ultrawideFit = SpritePlacementResolver.frame(for: character, in: ultrawide)
        XCTAssertEqual(ultrawideFit.width, 888.889, accuracy: 0.001)
        XCTAssertEqual(ultrawideFit.height, 500, accuracy: 0.001)
        XCTAssertEqual(ultrawideFit.midX, ultrawide.midX, accuracy: 0.001)
        XCTAssertTrue(ultrawide.contains(ultrawideFit))
        let fill = SpritePlacementResolver.aspectFillFrame(
            contentSize: CGSize(width: 1920, height: 1080), in: sixteenByTen
        )
        XCTAssertEqual(fill.height, 600, accuracy: 0.001)
        XCTAssertGreaterThan(fill.width, 960)
        XCTAssertEqual(fill.midX, sixteenByTen.midX, accuracy: 0.001)

        let fourByThree = CGRect(x: 0, y: 0, width: 1024, height: 768)
        let fourByThreeFit = SpritePlacementResolver.frame(for: character, in: fourByThree)
        XCTAssertEqual(fourByThreeFit.width, 1024, accuracy: 0.001)
        XCTAssertEqual(fourByThreeFit.height, 576, accuracy: 0.001)
        XCTAssertEqual(fourByThreeFit.midX, fourByThree.midX, accuracy: 0.001)
        XCTAssertEqual(fourByThreeFit.midY, fourByThree.midY, accuracy: 0.001)
        XCTAssertTrue(fourByThree.contains(fourByThreeFit))
    }

    func testActiveVideoCoversEveryDisplayShape() {
        let shapes = [CGSize(width: 1920, height: 1080), CGSize(width: 1512, height: 982), CGSize(width: 1024, height: 768),
                      CGSize(width: 3440, height: 1440), CGSize(width: 5120, height: 1440), CGSize(width: 1080, height: 1920)]
        for size in shapes {
            let bounds = CGRect(origin: .zero, size: size)
            let viewport = SpritePlacementResolver.activeVideoViewport(in: bounds)
            XCTAssertTrue(viewport.insetBy(dx: -0.001, dy: -0.001).contains(bounds), "\(size)")
            XCTAssertEqual(viewport.width / viewport.height, 16.0 / 9.0, accuracy: 0.0001, "\(size)")
            XCTAssertEqual(viewport.midX, bounds.midX, accuracy: 0.001, "\(size)")
            XCTAssertEqual(viewport.midY, bounds.midY, accuracy: 0.001, "\(size)")
            // Exactly one axis is cropped, never both.
            XCTAssertTrue(abs(viewport.width - size.width) < 0.001 || abs(viewport.height - size.height) < 0.001, "\(size)")
        }
        XCTAssertEqual(SpritePlacementResolver.activeVideoViewport(in: .zero), .zero)
    }

    func testAllAuthoredCharacterFilenamesAgreeWithPoseMetadata() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let index = try JSONDecoder().decode(
            AssetIndex.self, from: Data(contentsOf: root.appendingPathComponent("Resources/asset-index.json"))
        )
        // The index lists the silent generation and the tvOS 27.3 generation
        // side by side; each alone, and both merged, must form a complete graph.
        let majors = Dictionary((index.bundles ?? []).map { ($0.name, $0.compatibilityVersion?.major ?? 1) },
                                uniquingKeysWith: { first, _ in first })
        let generation: (AssetRecord) -> Int = { $0.bundle.flatMap { majors[$0] } ?? 1 }
        let newest = Dictionary(index.assets.map { ($0.id, generation($0)) }, uniquingKeysWith: max)
        // The catalog grows independently of app releases. Keep a minimum
        // inventory and verify the pose edges of every additional record.
        let inventories: [(name: String, assets: [AssetRecord], minimum: (additional: Int, moments: Int))] = [
            ("silent", index.assets.filter { generation($0) == 1 }, (31, 42)),
            ("sound", index.assets.filter { generation($0) == 4 }, (31, 46)),
            ("merged", index.assets.filter { generation($0) == newest[$0.id] }, (36, 57)),
        ]
        for (name, assets, minimum) in inventories {
            let additional = assets.filter { $0.kind == "characterAdditionalPose" }
            let moments = assets.filter { $0.kind == "characterMoment" }
            let bridges = assets.filter { $0.kind == "characterPoseTransition" }
            let reactions = assets.filter { $0.kind == "characterReactionTransitionPose" }
            XCTAssertGreaterThanOrEqual(additional.count, minimum.additional, name)
            XCTAssertGreaterThanOrEqual(moments.count, minimum.moments, name)
            XCTAssertEqual(bridges.count, 12, name)
            XCTAssertEqual(reactions.count, 8, name)

            func shortPose(_ id: String?) -> String { id?.split(separator: "_").last.map(String.init) ?? "" }
            for asset in additional {
                let names = asset.sprites.compactMap(\.assetBaseName)
                XCTAssertTrue(names.contains { $0.contains("Intro_From_\(shortPose(asset.startCharacterBasePoseID))") }, asset.id)
                XCTAssertTrue(names.contains { $0.contains("Outro_To_\(shortPose(asset.endCharacterBasePoseID))") }, asset.id)
            }
            for asset in moments + bridges {
                XCTAssertTrue(asset.id.contains("\(shortPose(asset.startCharacterBasePoseID))_To_\(shortPose(asset.endCharacterBasePoseID))"), asset.id)
            }
            XCTAssertEqual(reactions.filter { $0.phase?.kind == "enter" }.count, 4)
            XCTAssertEqual(reactions.filter { $0.phase?.kind == "exit" }.count, 4)
            let graph = PlaybackGraph(assets: assets)
            let baseIDs = assets.filter { $0.kind == "characterBasePose" }.map(\.id)
            for start in baseIDs {
                XCTAssertNotNil(graph.idleExitSequence(from: start), start)
                for action in additional + moments {
                    XCTAssertNotNil(graph.actionSequence(currentPoseID: start, target: action), "\(start) -> \(action.id)")
                }
            }
            for target in baseIDs { XCTAssertNotNil(graph.idleEntrySequence(to: target), target) }
        }
    }

    func testSessionBagDoesNotRepeatBeforeExhaustionAndLoopRangeIsFiveToTen() {
        var state = PlaybackSessionState()
        let assets = [asset("one"), asset("two"), asset("three")]
        let firstCycle = (0..<3).compactMap { state.choose(from: assets, pool: "moments", seed: UInt64($0))?.id }
        XCTAssertEqual(Set(firstCycle), Set(assets.map(\.id)))
        let afterReset = state.choose(from: assets, pool: "moments", seed: 4)?.id
        XCTAssertNotEqual(afterReset, firstCycle.last)
        XCTAssertTrue((5...10).contains(state.loopCount(seed: 1)))
        XCTAssertEqual(Set((0..<128).map { state.loopCount(seed: UInt64($0)) }), Set(5...10))
    }

    func testAppleCharacterDurationRatiosAndForcedBasePoseReturn() {
        var state = PlaybackSessionState()
        let all: Set<CharacterAnimationKind> = [.basePose, .additionalPose, .moment]
        XCTAssertEqual(state.nextCharacterAnimationKind(available: all, seed: 1), .basePose)

        state.recordCharacterAnimation(.basePose, duration: 71)
        state.recordCharacterAnimation(.additionalPose, duration: 20)
        XCTAssertTrue(state.requiresBasePoseAfterVariation)
        XCTAssertEqual(state.nextCharacterAnimationKind(available: all, seed: 2), .basePose)

        state.recordCharacterAnimation(.basePose, duration: 1)
        XCTAssertFalse(state.requiresBasePoseAfterVariation)
        XCTAssertEqual(state.characterRatio(for: .basePose), 72.0 / 92.0, accuracy: 0.0001)
        XCTAssertEqual(PlaybackSessionState.targetCharacterRatios[.basePose], 0.71)
        XCTAssertEqual(PlaybackSessionState.targetCharacterRatios[.additionalPose], 0.20)
        XCTAssertEqual(PlaybackSessionState.targetCharacterRatios[.moment], 0.09)
    }

    func testAppleVisitorScheduleCentresVisitorsInBlocks() {
        // 360 s, 3 visitors, no jitter: bounds 10...350, blocks of 103.33 s.
        let schedule = PlaybackSessionState.visitorSchedule(idleSceneDuration: 360, count: 3)
        XCTAssertEqual(schedule.effectiveMaximumDuration, 45)
        XCTAssertEqual(schedule.times.count, 3)
        let block = 340.0 / 3 - 10
        for (index, time) in schedule.times.enumerated() {
            XCTAssertEqual(time, 10 + Double(index) * block + (block - 45) / 2, accuracy: 1e-9)
        }
        // A short scene fits fewer, shorter visitor blocks.
        let short = PlaybackSessionState.visitorSchedule(idleSceneDuration: 60, count: 4)
        XCTAssertEqual(short.times.count, 4)
        XCTAssertEqual(short.effectiveMaximumDuration, 10)
        XCTAssertTrue(PlaybackSessionState.visitorSchedule(idleSceneDuration: 20, count: 3).times.isEmpty)
    }

    func testIdleSceneResidenciesFollowApplesDefaults() {
        var state = PlaybackSessionState()
        let first = state.beginIdleSceneResidency(seed: 1)
        XCTAssertEqual(first.duration, 240)
        XCTAssertTrue((2...3).contains(first.visitorTimes.count))
        var laterCounts: [Int] = []
        for seed in UInt64(2)..<12 {
            let later = state.beginIdleSceneResidency(seed: seed)
            XCTAssertEqual(later.duration, 360)
            laterCounts.append(later.visitorTimes.count)
            XCTAssertTrue(later.visitorTimes.allSatisfy { (10...350).contains($0) })
        }
        // The visitor-count bag holds 3, 3, 3, 4, 4: two passes give each twice over.
        XCTAssertEqual(laterCounts.filter { $0 == 4 }.count, 4)
        XCTAssertEqual(laterCounts.filter { $0 == 3 }.count, 6)
    }

    func testDurationPoolsAlternateShuffleBags() {
        var pool = DurationPool([[12, 13], [14, 15, 16, 17]])
        let draws = (0..<12).map { pool.next(seed: UInt64($0)) }
        let short = stride(from: 0, to: 12, by: 2).map { draws[$0] }
        let long = stride(from: 1, to: 12, by: 2).map { draws[$0] }
        XCTAssertTrue(short.allSatisfy { [12, 13].contains($0) })
        XCTAssertTrue(long.allSatisfy { (14...17).contains($0) })
        XCTAssertEqual(Set(long.prefix(4)), [14, 15, 16, 17])
        XCTAssertEqual(Set(short.prefix(2)), [12, 13])
        XCTAssertEqual(pool.minimum, 12)
        var empty = DurationPool([])
        XCTAssertEqual(empty.next(seed: 0), DurationPool.fallbackDuration)
    }

    func testAnimationDurationsComeFromApplesPools() {
        var state = PlaybackSessionState()
        for seed in UInt64(0)..<40 {
            XCTAssertTrue((12...32).contains(state.basePoseDuration(remainingIdleSceneTime: 100, seed: seed)))
            XCTAssertTrue((12...17).contains(state.additionalPoseDuration(seed: seed)))
            XCTAssertTrue((13...21).contains(state.characterMomentDuration(seed: seed)))
            XCTAssertTrue((18...32).contains(state.visitorDuration(isWeather: false, seed: seed)))
            XCTAssertTrue((35...45).contains(state.visitorDuration(isWeather: true, seed: seed)))
        }
        // The final base pose fills what is left of the IdleScene.
        XCTAssertEqual(state.basePoseDuration(remainingIdleSceneTime: 18, seed: 0), 18)
        XCTAssertEqual(state.basePoseDuration(remainingIdleSceneTime: 3, seed: 0), 12)
        XCTAssertEqual(PhasedTimeline.loopCount(toFill: 20, intro: 2, loop: 4, outro: 2), 4)
        XCTAssertEqual(PhasedTimeline.loopCount(toFill: 2, intro: 2, loop: 4, outro: 2), 1)
    }

    func testSessionStateWithoutTimingStillDecodes() throws {
        // A fresh state encodes like one of an earlier version: no timing key.
        let data = try JSONEncoder().encode(PlaybackSessionState())
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("timing"))
        var state = try JSONDecoder().decode(PlaybackSessionState.self, from: data)
        XCTAssertEqual(state.beginIdleSceneResidency(seed: 0).duration, 240)
        let round = try JSONDecoder().decode(PlaybackSessionState.self, from: JSONEncoder().encode(state))
        var copy = round
        XCTAssertEqual(copy.beginIdleSceneResidency(seed: 0).duration, 360)
    }

    func testPlaybackGraphFollowsPoseEdgesAndTransitionCategories() {
        let action = AssetRecord(
            id: "action", metadataType: "characterAdditionalPose",
            startCharacterBasePoseID: "BP001", endCharacterBasePoseID: "BP003"
        )
        let poseTransition = AssetRecord(
            id: "BP003_To_BP001", metadataType: "characterPoseTransition",
            startCharacterBasePoseID: "BP003", endCharacterBasePoseID: "BP001"
        )
        let reactionEnter = AssetRecord(
            id: "BP001_To_RPH", metadataType: "characterReactionTransitionPose",
            phase: TransitionPhaseRecord(kind: "enter", startCharacterPoseID: "BP001")
        )
        let reactionExit = AssetRecord(
            id: "RPH_To_BP003", metadataType: "characterReactionTransitionPose",
            phase: TransitionPhaseRecord(kind: "exit", endCharacterPoseID: "BP003")
        )
        let pair = AssetRecord(
            id: "pair", metadataType: "sceneTransitionPair",
            transitionPair: TransitionPairRecord(hideParametersID: "hide", revealParametersID: "reveal")
        )
        let category = AssetRecord(
            id: "category", metadataType: "sceneTransitionCategory",
            transitionCategory: TransitionCategoryRecord(
                hideCharacterPoseIDs: ["hidePose"], revealCharacterPoseIDs: ["revealPose"],
                sceneTransitionPairIDs: ["pair"], preventsIdleSceneChange: true
            )
        )
        let active = AssetRecord(id: "active", metadataType: "activeScene", transitionCategoryIDs: ["category"])
        let graph = PlaybackGraph(assets: [
            action, poseTransition, reactionEnter, reactionExit, pair, category, active,
        ])
        XCTAssertEqual(graph.actions(startingAt: "BP001", among: [action]).map(\.id), ["action"])
        XCTAssertEqual(graph.poseTransition(from: "BP003", to: "BP001")?.id, poseTransition.id)
        XCTAssertEqual(graph.animationQueue(currentPoseID: "BP003", target: action)?.map(\.id),
                       [poseTransition.id, action.id])
        XCTAssertEqual(graph.reactionQueue(from: "BP001", to: "BP003")?.map(\.id),
                       [reactionEnter.id, reactionExit.id])
        let transition = graph.transitionCandidates(for: active).first
        XCTAssertEqual(transition,
                       SceneTransitionSelection(categoryID: "category", pairID: "pair",
                                                hideParametersID: "hide", revealParametersID: "reveal",
                                                hideCharacterPoseIDs: ["hidePose"], revealCharacterPoseIDs: ["revealPose"],
                                                preventsIdleSceneChange: true))
        XCTAssertEqual(transition?.parameterFamilyID, "hide|reveal")
    }

    func testLateNightKeepsOnlyActiveScenesAWipeCanReach() {
        func timeOfDay(_ value: String) -> JSONValue {
            .object(["timeOfDay": .object(["timeOfDay": .string(value)])])
        }
        let daytimePair = AssetRecord(
            id: "daytimePair", metadataType: "sceneTransitionPair",
            relevancyData: .object(["info": .array(["morning", "afternoon", "evening"].map(timeOfDay))]),
            transitionPair: TransitionPairRecord(hideParametersID: "hide", revealParametersID: "reveal")
        )
        let anytimePair = AssetRecord(
            id: "anytimePair", metadataType: "sceneTransitionPair",
            relevancyData: .object(["info": .array([])]),
            transitionPair: TransitionPairRecord(hideParametersID: "hide", revealParametersID: "reveal")
        )
        func category(_ id: String, pair: String) -> AssetRecord {
            AssetRecord(id: id, metadataType: "sceneTransitionCategory", transitionCategory: TransitionCategoryRecord(
                hideCharacterPoseIDs: [], revealCharacterPoseIDs: [],
                sceneTransitionPairIDs: [pair], preventsIdleSceneChange: false
            ))
        }
        let daytimeOnly = AssetRecord(id: "daytimeOnly", metadataType: "activeScene",
                                      transitionCategoryIDs: ["daytimeCategory"])
        let anytime = AssetRecord(id: "anytime", metadataType: "activeScene",
                                  transitionCategoryIDs: ["anytimeCategory"])
        let graph = PlaybackGraph(assets: [
            daytimePair, anytimePair, category("daytimeCategory", pair: "daytimePair"),
            category("anytimeCategory", pair: "anytimePair"), daytimeOnly, anytime,
        ])
        let night = SelectionContext(timeOfDay: "lateNight")
        let evening = SelectionContext(timeOfDay: "evening")

        XCTAssertEqual(graph.activeScenesWithTransition([daytimeOnly, anytime], context: night).map(\.id),
                       ["anytime"])
        XCTAssertEqual(graph.activeScenesWithTransition([daytimeOnly, anytime], context: evening).map(\.id),
                       ["daytimeOnly", "anytime"])
        XCTAssertEqual(graph.activeScenesWithTransition([daytimeOnly, anytime], context: evening,
                                                        isPlayable: { $0.pairID != "anytimePair" }).map(\.id),
                       ["daytimeOnly"])
        // With no reachable scene at all, nothing is withheld.
        XCTAssertEqual(graph.activeScenesWithTransition([daytimeOnly], context: night).map(\.id),
                       ["daytimeOnly"])
    }

    func testPlaybackGraphBuildsCompleteActionAndIdleBoundarySequences() {
        let bp1 = AssetRecord(id: "101_BP001", metadataType: "characterBasePose")
        let bp2 = AssetRecord(id: "101_BP002", metadataType: "characterBasePose")
        let bridge = AssetRecord(id: "101_BP001_To_BP002", metadataType: "characterPoseTransition",
                                 startCharacterBasePoseID: bp1.id, endCharacterBasePoseID: bp2.id)
        let action = AssetRecord(id: "101_CM001_From_BP002_To_BP001", metadataType: "characterMoment",
                                 startCharacterBasePoseID: bp2.id, endCharacterBasePoseID: bp1.id)
        let enter = AssetRecord(
            id: "101_BP001_To_RPH", metadataType: "characterReactionTransitionPose",
            phase: TransitionPhaseRecord(kind: "enter", startCharacterPoseID: bp1.id)
        )
        let exit = AssetRecord(
            id: "101_RPH_To_BP002", metadataType: "characterReactionTransitionPose",
            phase: TransitionPhaseRecord(kind: "exit", endCharacterPoseID: bp2.id)
        )
        let graph = PlaybackGraph(assets: [bp1, bp2, bridge, action, enter, exit])

        XCTAssertEqual(graph.actionSequence(currentPoseID: bp1.id, target: action)?.assets.map(\.id),
                       [bridge.id, action.id, bp1.id])
        XCTAssertEqual(graph.idleExitSequence(from: bp1.id)?.assets.map(\.id), [enter.id])
        XCTAssertEqual(graph.idleEntrySequence(to: bp2.id)?.assets.map(\.id), [exit.id, bp2.id])
        XCTAssertEqual(graph.idleEntrySequence(to: bp2.id)?.startPoseID, "RPH")
        XCTAssertEqual(graph.idleExitSequence(from: bp1.id)?.endPoseID, "RPH")
    }

    func testPlaybackGraphKeepsEveryAuthoredPoseBranchReachable() {
        let toB = AssetRecord(
            id: "BP_A_To_BP_B", metadataType: "characterPoseTransition",
            startCharacterBasePoseID: "BP_A", endCharacterBasePoseID: "BP_B"
        )
        let toC = AssetRecord(
            id: "BP_A_To_BP_C", metadataType: "characterPoseTransition",
            startCharacterBasePoseID: "BP_A", endCharacterBasePoseID: "BP_C"
        )
        let actionFromB = AssetRecord(
            id: "actionFromB", metadataType: "characterAdditionalPose",
            startCharacterBasePoseID: "BP_B", endCharacterBasePoseID: "BP_A"
        )
        let actionFromC = AssetRecord(
            id: "actionFromC", metadataType: "characterAdditionalPose",
            startCharacterBasePoseID: "BP_C", endCharacterBasePoseID: "BP_A"
        )
        let graph = PlaybackGraph(assets: [toB, toC, actionFromB, actionFromC])

        XCTAssertEqual(
            graph.animationQueue(currentPoseID: "BP_A", target: actionFromB)?.map(\.id),
            [toB.id, actionFromB.id]
        )
        XCTAssertEqual(
            graph.animationQueue(currentPoseID: "BP_A", target: actionFromC)?.map(\.id),
            [toC.id, actionFromC.id]
        )

        var state = PlaybackSessionState(currentBasePoseID: "BP_A")
        let branches = [actionFromB, actionFromC]
        let first = state.choose(from: branches, pool: "characterActions", seed: 1)
        let second = state.choose(from: branches, pool: "characterActions", seed: 2)
        XCTAssertEqual(Set([first?.id, second?.id].compactMap { $0 }), Set(branches.map(\.id)))
    }

    func testPlaybackGraphUsesGlobalAuthoringPoolsAndExplicitSceneExclusions() {
        let idle = AssetRecord(
            id: "104_IS031", metadataType: "idleScene",
            idleScene: IdleSceneRecord(exclusions: IdleSceneExclusionsRecord(
                excludedCharacterAdditionalPoses: ["103_AP025"],
                excludedVisitors: ["101_VI001"]
            ))
        )
        let allowedAction = AssetRecord(id: "102_AP018", metadataType: "characterAdditionalPose")
        let excludedAction = AssetRecord(id: "103_AP025", metadataType: "characterAdditionalPose")
        let allowedVisitor = AssetRecord(id: "103_VI024", metadataType: "idleSceneVisitor")
        let excludedVisitor = AssetRecord(id: "101_VI001", metadataType: "idleSceneVisitor")
        let assets = [idle, allowedAction, excludedAction, allowedVisitor, excludedVisitor]
        let graph = PlaybackGraph(assets: assets)

        XCTAssertEqual(
            graph.characterActions(ofKind: "characterAdditionalPose", for: idle, among: assets).map(\.id),
            [allowedAction.id]
        )
        XCTAssertEqual(graph.visitors(for: idle, among: assets).map(\.id), [allowedVisitor.id])
    }

    func testMothersFathersAndHalloweenSeasonWindows() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let mothersDay = calendar.date(from: DateComponents(year: 2026, month: 5, day: 10))!
        let fathersDay = calendar.date(from: DateComponents(year: 2026, month: 6, day: 21))!
        let octoberFirst = calendar.date(from: DateComponents(year: 2026, month: 10, day: 1))!
        XCTAssertTrue(SnoopyCalendarResolver.events(for: mothersDay, calendar: calendar).contains("mothersDay"))
        XCTAssertTrue(SnoopyCalendarResolver.events(for: fathersDay, calendar: calendar).contains("fathersDay"))
        XCTAssertTrue(SnoopyCalendarResolver.events(for: octoberFirst, calendar: calendar).contains("halloweenSeason"))
    }

    func testHolidayThemesCoverHalloweenThanksgivingAndChristmas() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let halloween = calendar.date(from: DateComponents(year: 2026, month: 10, day: 31))!
        let thanksgiving = calendar.date(from: DateComponents(year: 2026, month: 11, day: 26))!
        let christmasEve = calendar.date(from: DateComponents(year: 2026, month: 12, day: 24))!
        let christmas = calendar.date(from: DateComponents(year: 2026, month: 12, day: 25))!

        XCTAssertTrue(SnoopyCalendarResolver.events(for: halloween, calendar: calendar).isSuperset(
            of: ["halloween", "halloweenSeason"]
        ))
        XCTAssertTrue(SnoopyCalendarResolver.events(for: thanksgiving, calendar: calendar).isSuperset(
            of: ["thanksgiving", "thanksgivingSeason", "peanutsCharlieBrownThanksgiving"]
        ))
        XCTAssertTrue(SnoopyCalendarResolver.events(for: christmasEve, calendar: calendar).isSuperset(
            of: ["christmasEve", "christmasSeason"]
        ))
        XCTAssertTrue(SnoopyCalendarResolver.events(for: christmas, calendar: calendar).isSuperset(
            of: ["christmas", "christmasSeason"]
        ))

        let christmasAsset = AssetRecord(
            id: "christmas", metadataType: "idleScene",
            relevancyData: .object(["info": .array([.object([
                "calendar": .object(["event": .object(["christmas": .object([:])])])
            ])])])
        )
        XCTAssertNotNil(RelevancyScorer().score(
            christmasAsset,
            context: SelectionContext(calendarEvents: SnoopyCalendarResolver.events(
                for: christmas, calendar: calendar
            )),
            memory: SelectionMemory()
        ))
        XCTAssertNil(RelevancyScorer().score(
            christmasAsset,
            context: SelectionContext(calendarEvents: SnoopyCalendarResolver.events(
                for: halloween, calendar: calendar
            )),
            memory: SelectionMemory()
        ))
    }

    // MARK: Still scenes (wallpaper power saving)

    private func weighted(_ ids: [String]) -> [WeightedAsset] {
        ids.map { WeightedAsset(asset: AssetRecord(id: $0), weight: 1) }
    }

    private func stillChoice(slot: Int64, salt: UInt64 = 0, avoiding: String? = nil, scenes: [String]) -> StillSceneChoice? {
        StillScenePlanner.choice(
            slot: slot, salt: salt, avoiding: avoiding, idleScenes: weighted(scenes),
            palettes: { [weak self] idle in self?.weighted(["\(idle.id)_P1", "\(idle.id)_P2"]) ?? [] },
            basePoses: weighted(["BP1", "BP2", "BP3"])
        )
    }

    func testStillSceneDependsOnlyOnSlotAndSalt() {
        let scenes = (1...12).map { "IS\($0)" }
        for slot in Int64(1000)..<1050 {
            // Displays given the scenes in any order agree.
            XCTAssertEqual(stillChoice(slot: slot, scenes: scenes), stillChoice(slot: slot, scenes: scenes.reversed()))
        }
        let unified = (Int64(0)..<40).map { stillChoice(slot: $0, scenes: scenes) }
        let separate = (Int64(0)..<40).map { stillChoice(slot: $0, salt: 99, scenes: scenes) }
        XCTAssertNotEqual(unified, separate)
    }

    func testStillSceneChangesRoomEverySlot() {
        let scenes = ["IS1", "IS2", "IS3"]
        var shown: String?
        var rooms = Set<String>()
        for slot in Int64(0)..<500 {
            let next = stillChoice(slot: slot, avoiding: shown, scenes: scenes)
            XCTAssertNotNil(next)
            XCTAssertNotEqual(next?.idleSceneID, shown, "slot \(slot)")
            XCTAssertTrue(next?.paletteID?.hasPrefix(next!.idleSceneID + "_") == true)
            shown = next?.idleSceneID
            rooms.insert(shown ?? "")
        }
        XCTAssertEqual(rooms, Set(scenes))
        XCTAssertEqual(stillChoice(slot: 7, avoiding: "Only", scenes: ["Only"])?.idleSceneID, "Only")
        XCTAssertNil(stillChoice(slot: 7, scenes: []))
    }

    func testDisplaysThatDisagreeConverge() {
        let scenes = (1...10).map { "IS\($0)" }
        var left: String? = "IS1", right: String? = "IS2"
        var agreed = false
        for slot in Int64(0)..<20 {
            left = stillChoice(slot: slot, avoiding: left, scenes: scenes)?.idleSceneID
            right = stillChoice(slot: slot, avoiding: right, scenes: scenes)?.idleSceneID
            if left == right { agreed = true; break }
        }
        XCTAssertTrue(agreed)
    }

    func testSelectionMemoryIsKeptInTheHostsOwnFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SnoopyMemory-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Snoopy/SelectionMemory.json")
        var memory = SelectionMemory()
        memory.record("IS1", in: "idleScenes")
        memory.record("IS2", in: "idleScenes")
        SnoopyPreferences.save(selectionMemory: memory, file: file)
        XCTAssertEqual(SnoopyPreferences.selectionMemory(file: file)?.recentIDs(in: "idleScenes"), ["IS2", "IS1"])
        memory.record("IS3", in: "idleScenes")
        SnoopyPreferences.save(selectionMemory: memory, file: file)
        XCTAssertEqual(SnoopyPreferences.selectionMemory(file: file)?.lastSelectedID(in: "idleScenes"), "IS3")
        // A damaged file starts over instead of failing.
        try Data("{".utf8).write(to: file)
        XCTAssertNil(SnoopyPreferences.selectionMemory(file: file))
    }

    func testStillSlotsFollowTheWallClock() {
        let date = Date(timeIntervalSince1970: 1_800_000_123)
        let slot = StillScenePlanner.slot(at: date)
        XCTAssertEqual(slot, 6_000_000)
        XCTAssertLessThanOrEqual(StillScenePlanner.start(of: slot), date)
        XCTAssertGreaterThan(StillScenePlanner.start(of: slot + 1), date)
    }

    func testEnteringPowerSavingKeepsTheRoomForHalfAnInterval() {
        let boundary = StillScenePlanner.start(of: 6_000_001)
        // Four seconds before a boundary: that one is skipped.
        let late = boundary.addingTimeInterval(-4)
        XCTAssertEqual(StillScenePlanner.nextChange(after: late, minimumDelay: 150), boundary.addingTimeInterval(300))
        // Well before it: the boundary stays.
        let early = boundary.addingTimeInterval(-200)
        XCTAssertEqual(StillScenePlanner.nextChange(after: early, minimumDelay: 150), boundary)
        // Rotations themselves change at every boundary; displays entering
        // together get the same time.
        XCTAssertEqual(StillScenePlanner.nextChange(after: late), boundary)
        XCTAssertEqual(StillScenePlanner.nextChange(after: boundary), boundary.addingTimeInterval(300))
    }

    func testOnlyAnInternalBatteryMakesPowerSavingOnBatteryApply() {
        let battery: [String: Any] = ["Type": "InternalBattery", "Transport Type": "Internal", "Is Present": true]
        let ups: [String: Any] = ["Type": "UPS", "Transport Type": "USB", "Is Present": true]
        XCTAssertTrue(SnoopyPreferences.includesInternalBattery([battery]))
        XCTAssertTrue(SnoopyPreferences.includesInternalBattery([ups, battery]))
        XCTAssertFalse(SnoopyPreferences.includesInternalBattery([ups]))
        XCTAssertFalse(SnoopyPreferences.includesInternalBattery([]))
    }
}

final class SceneTransitionChooserTests: XCTestCase {
    private func wipe(_ category: String, _ pair: String, reveal: String? = nil,
                      keepsRoom: Bool = false) -> SceneTransitionSelection {
        SceneTransitionSelection(categoryID: category, pairID: pair, hideParametersID: pair + "Hide",
                                 revealParametersID: pair + "Reveal", hideCharacterPoseIDs: [],
                                 revealCharacterPoseIDs: reveal.map { [$0] } ?? [],
                                 preventsIdleSceneChange: keepsRoom)
    }

    private let wipes: [SceneTransitionSelection] = [
        SceneTransitionSelection(categoryID: "RealWorldOne", pairID: "Clock", hideParametersID: nil,
                                 revealParametersID: nil, hideCharacterPoseIDs: [],
                                 revealCharacterPoseIDs: ["ST001"], preventsIdleSceneChange: false),
        SceneTransitionSelection(categoryID: "RealWorldTwo", pairID: "Clock", hideParametersID: nil,
                                 revealParametersID: nil, hideCharacterPoseIDs: [],
                                 revealCharacterPoseIDs: ["ST005"], preventsIdleSceneChange: false),
        SceneTransitionSelection(categoryID: "DayDream", pairID: "Bubble", hideParametersID: nil,
                                 revealParametersID: nil, hideCharacterPoseIDs: [],
                                 revealCharacterPoseIDs: ["ST002"], preventsIdleSceneChange: true),
    ]

    private func choose(_ candidates: [SceneTransitionSelection], consecutive: Int = 0,
                        requiresSceneChange: Bool = false, lastReveal: String? = nil,
                        scores: [String: Double] = [:], random: Int = 0) -> SceneTransitionSelection? {
        SceneTransitionChooser.choose(
            from: candidates, consecutiveTransitionsPreventingIdleSceneChange: consecutive,
            requiresSceneChange: requiresSceneChange, lastRevealPoseID: lastReveal,
            pairScore: { scores[$0] ?? 1 }, randomIndex: { _ in random }
        )
    }

    func testBestScoringPairWins() {
        XCTAssertEqual(choose(wipes, scores: ["Clock": 0.4, "Bubble": 0.9])?.pairID, "Bubble")
        XCTAssertEqual(choose(wipes, scores: ["Clock": 1.8, "Bubble": 1])?.pairID, "Clock")
    }

    func testTieIsDecidedByChance() {
        XCTAssertEqual(choose(wipes, random: 0)?.pairID, "Bubble")
        XCTAssertEqual(choose(wipes, random: 1)?.pairID, "Clock")
    }

    func testCategoryIsChosenByChanceAmongThoseHoldingThePair() {
        let clockOnly = Array(wipes.prefix(2))
        XCTAssertEqual(choose(clockOnly, random: 0)?.categoryID, "RealWorldOne")
        XCTAssertEqual(choose(clockOnly, random: 1)?.categoryID, "RealWorldTwo")
    }

    func testThreeRoomKeepingWipesInARowForceAChange() {
        XCTAssertEqual(SceneTransitionChooser.maxConsecutiveTransitionsPreventingIdleSceneChange, 3)
        let scores = ["Clock": 0.1, "Bubble": 1.0]
        XCTAssertEqual(choose(wipes, consecutive: 2, scores: scores)?.pairID, "Bubble")
        XCTAssertEqual(choose(wipes, consecutive: 3, scores: scores)?.pairID, "Clock")
        XCTAssertEqual(choose(wipes, requiresSceneChange: true, scores: scores)?.pairID, "Clock")
        XCTAssertNil(choose([wipes[2]], consecutive: 3))
    }

    func testLastRevealPoseIsAvoidedUnlessNothingElseRemains() {
        let clockOnly = Array(wipes.prefix(2))
        XCTAssertEqual(choose(clockOnly, lastReveal: "ST001")?.categoryID, "RealWorldTwo")
        XCTAssertEqual(choose([wipes[0]], lastReveal: "ST001")?.categoryID, "RealWorldOne")
    }

    func testFullyDeboostedPairsFallBackToAnyOfThem() {
        XCTAssertNotNil(choose(wipes, scores: ["Clock": 0, "Bubble": 0]))
    }

    func testTimeOfDayIsAFilterAndFreshWeatherBoosts() {
        func pair(_ info: [JSONValue]) -> AssetRecord {
            AssetRecord(id: "pair", bundle: "bundle", relativePath: "pair", path: nil,
                        metadataType: "sceneTransitionPair", type: nil, status: nil,
                        relevancyData: .object(["info": .array(info)]), sprites: [],
                        integrity: IntegrityRecord(valid: true, metadata: nil, version: nil, status: nil,
                                                   missingMedia: nil, missingSpriteMedia: nil))
        }
        let daytime = pair(["morning", "afternoon"].map { .object(["timeOfDay": .object(["timeOfDay": .string($0)])]) })
        let fair = pair(["clear", "sunny"].map { .object(["weather": .object(["condition": .string($0)])]) })
        let morning = SelectionContext(timeOfDay: "morning", weatherConditions: ["clear"])
        let night = SelectionContext(timeOfDay: "lateNight", weatherConditions: ["clear"])
        XCTAssertEqual(SceneTransitionChooser.relevancyFactor(of: daytime, context: morning, yesterdaysWeather: nil), 1)
        XCTAssertNil(SceneTransitionChooser.relevancyFactor(of: daytime, context: night, yesterdaysWeather: nil))
        XCTAssertEqual(SceneTransitionChooser.relevancyFactor(of: fair, context: morning, yesterdaysWeather: ["rainy"]), 1.8)
        XCTAssertEqual(SceneTransitionChooser.relevancyFactor(of: fair, context: morning, yesterdaysWeather: ["clear"]), 1)
        XCTAssertEqual(SceneTransitionChooser.relevancyFactor(of: fair, context: morning, yesterdaysWeather: nil), 1)
    }

    func testFrecencyExcludesTheLastPairAndRecovers() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var memory = SelectionMemory()
        XCTAssertEqual(Frecency.factor(for: "Clock", in: "pairs", memory: memory, now: now), 1)
        memory.record("Clock", in: "pairs")
        memory.recordPlayTime("Clock", in: "pairs", at: now)
        XCTAssertEqual(Frecency.factor(for: "Clock", in: "pairs", memory: memory, now: now), 0)
        memory.record("Bubble", in: "pairs")
        memory.recordPlayTime("Bubble", in: "pairs", at: now)
        let soon = Frecency.factor(for: "Clock", in: "pairs", memory: memory, now: now.addingTimeInterval(600))
        let later = Frecency.factor(for: "Clock", in: "pairs", memory: memory, now: now.addingTimeInterval(5400))
        XCTAssertLessThan(soon, later)
        XCTAssertLessThan(later, 1)
        XCTAssertEqual(Frecency.factor(for: "Clock", in: "pairs", memory: memory, now: now.addingTimeInterval(7300)), 1)
    }

    func testPlayTimesAndWeatherSurviveEncoding() throws {
        var memory = SelectionMemory()
        memory.recordPlayTime("Clock", in: "pairs", at: Date(timeIntervalSince1970: 100))
        memory.recordWeather(["rainy"], onDay: "2026-12-06")
        memory.recordWeather(["clear"], onDay: "2026-12-07")
        memory.recordWeather(["sunny"], onDay: "2026-12-08")
        let restored = try JSONDecoder().decode(SelectionMemory.self, from: JSONEncoder().encode(memory))
        XCTAssertEqual(restored.playTimes(for: "Clock", in: "pairs"), [Date(timeIntervalSince1970: 100)])
        XCTAssertNil(restored.weather(onDay: "2026-12-06"))
        XCTAssertEqual(restored.weather(onDay: "2026-12-07"), ["clear"])
    }
}

final class RelevancyEngineTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000)

    private func item(_ id: String, kind: String = "idleScene", info: [JSONValue] = [],
                      dependencies: [JSONValue] = []) -> AssetRecord {
        AssetRecord(id: id, bundle: "bundle", relativePath: id, path: nil, metadataType: kind, type: nil, status: nil,
                    relevancyData: .object(["info": .array(info), "dependencies": .array(dependencies)]),
                    sprites: [], integrity: IntegrityRecord(valid: true, metadata: nil, version: nil, status: nil,
                                                            missingMedia: nil, missingSpriteMedia: nil))
    }

    private func calendar(_ event: String) -> JSONValue {
        .object(["calendar": .object(["event": .string(event)])])
    }

    private func routine(_ value: String) -> JSONValue {
        .object(["routine": .object(["routine": .string(value)])])
    }

    private func pick(_ items: [AssetRecord], pool: String = "idle", context: SelectionContext? = nil,
                      memory: SelectionMemory = SelectionMemory(), minimumScore: Double = 0,
                      random: Int = 0) -> String? {
        RelevancyEngine.choose(
            from: items, pool: pool, context: context ?? SelectionContext(date: now), memory: memory,
            yesterdaysWeather: nil, minimumScore: minimumScore, randomIndex: { _ in random }
        )?.id
    }

    func testCalendarBoostsFollowTheKindOfDate() {
        let scorer = RelevancyScorer()
        let context = SelectionContext(date: now, calendarEvents: ["winter", "christmasSeason", "christmas"])
        func factor(_ event: String, _ category: RelevancyCategory) -> Double? {
            scorer.boost(item("x", info: [calendar(event)]), category: category, context: context,
                         yesterdaysWeather: nil)?.factor
        }
        XCTAssertEqual(factor("winter", .idleScene), 1)
        XCTAssertEqual(factor("christmas", .activeScene), 2)
        XCTAssertEqual(factor("christmasSeason", .idleScene), 1.8)
        XCTAssertEqual(factor("christmasSeason", .activeScene), 1.2)
        XCTAssertEqual(factor("christmasSeason", .characterAnimation), 1.5)
        XCTAssertNil(factor("halloween", .idleScene))
    }

    func testHourlyEventsAndFulfilledDependenciesBoost() {
        let scorer = RelevancyScorer()
        let context = SelectionContext(date: now, hourlyEvents: ["noon"], fulfilledDependencies: ["moon"])
        let hourly = item("h", info: [.object(["hourlyEvent": .object(["event": .string("noon")])])])
        let dependent = item("d", dependencies: [.string("moon")])
        XCTAssertEqual(scorer.boost(hourly, category: .sceneVisitor, context: context, yesterdaysWeather: nil)?.factor, 1.8)
        XCTAssertEqual(scorer.boost(dependent, category: .sceneVisitor, context: context, yesterdaysWeather: nil)?.factor, 2)
    }

    func testBestScoreWinsAndTiesGoByChance() {
        let context = SelectionContext(date: now, calendarEvents: ["christmasSeason"])
        let items = [item("a"), item("b"), item("festive", info: [calendar("christmasSeason")])]
        XCTAssertEqual(pick(items, context: context, random: 1), "festive")
        XCTAssertEqual(pick([item("a"), item("b")], random: 0), "a")
        XCTAssertEqual(pick([item("a"), item("b")], random: 1), "b")
    }

    func testPlayedItemsGiveWayUntilTheyRecover() {
        var memory = SelectionMemory()
        RelevancyEngine.record(item("a"), pool: "idle", at: now, memory: &memory, recentLimit: 5)
        RelevancyEngine.record(item("b"), pool: "idle", at: now.addingTimeInterval(60), memory: &memory, recentLimit: 5)
        let items = [item("a"), item("b"), item("c")]
        XCTAssertEqual(pick(items, context: SelectionContext(date: now.addingTimeInterval(120)), memory: memory), "c")
        let later = SelectionContext(date: now.addingTimeInterval(7300))
        XCTAssertEqual(pick([item("a"), item("b")], context: later, memory: memory), "a")
    }

    func testGroupRecencyHoldsBackItemsSharingATag() {
        var memory = SelectionMemory()
        let lunch = item("lunchA", kind: "idleSceneVisitor", info: [routine("lunch")])
        RelevancyEngine.record(lunch, pool: "visitors", at: now, memory: &memory, recentLimit: 5)
        let other = item("lunchB", kind: "idleSceneVisitor", info: [routine("lunch")])
        let generic = item("plain", kind: "idleSceneVisitor")
        let context = SelectionContext(date: now.addingTimeInterval(600), routine: "lunch")
        XCTAssertEqual(pick([other, generic], pool: "visitors", context: context, memory: memory), "plain")
        // Another category shares the tag globally for fifteen minutes.
        let scene = item("lunchScene", kind: "activeScene", info: [routine("lunch")])
        let soon = SelectionContext(date: now.addingTimeInterval(600), routine: "lunch")
        let late = SelectionContext(date: now.addingTimeInterval(1000), routine: "lunch")
        let history = memory
        func score(_ context: SelectionContext) -> Double? {
            RelevancyEngine.score(scene, pool: "scenes", context: context, memory: history, yesterdaysWeather: nil)
        }
        XCTAssertEqual(score(soon), 0.001)
        XCTAssertEqual(score(late), 1)
        // Within its own category the group lasts half an hour.
        let afterHalfHour = SelectionContext(date: now.addingTimeInterval(1900), routine: "lunch")
        XCTAssertEqual(pick([other, generic], pool: "visitors", context: afterHalfHour, memory: memory, random: 0), "lunchB")
    }

    func testHolidayMovieAllowsMatchingBackdropButRoomsStillHaveCooldown() {
        let tags = [calendar("christmasSeason"), calendar("christmasMonth")]
        let movie = item("movie", kind: "activeScene", info: tags)
        let room = item("room", info: tags)
        var memory = SelectionMemory()
        RelevancyEngine.record(movie, pool: "activeVideos", at: now, memory: &memory, recentLimit: 5)
        let context = SelectionContext(date: now.addingTimeInterval(35), calendarEvents: ["christmasSeason", "christmasMonth"])
        XCTAssertEqual(pick([room, item("plain")], context: context, memory: memory), "room")
        RelevancyEngine.record(room, pool: "idle", at: context.date, memory: &memory, recentLimit: 5)
        XCTAssertEqual(pick([item("other", info: tags), item("plain")], context: context, memory: memory), "plain")
        XCTAssertEqual(RelevancyBoosts.CalendarEventCategory(event: "christmasMonth"), .season)
        XCTAssertEqual(RelevancyBoosts.CalendarEventCategory(event: "halloweenWeek"), .season)
    }

    func testCountdownAndNewYearVariantUseLocalMidnightAndShareHistory() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let index = try JSONDecoder().decode(
            AssetIndex.self, from: Data(contentsOf: root.appendingPathComponent("Resources/asset-index.json")))
        func scene(_ id: String) throws -> AssetRecord {
            try XCTUnwrap(index.assets.first { $0.id == id && $0.bundle?.hasPrefix("BDL_") == true })
        }
        let countdown = try scene("104_AS053"), newYear = try scene("104_AS053_A1")
        let fireworks = try scene("104_AS057")
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Singapore")!
        let midnight = cal.date(from: DateComponents(year: 2027, month: 1, day: 1))!
        func context(_ minutes: Int) -> SelectionContext {
            let date = midnight.addingTimeInterval(TimeInterval(minutes * 60))
            return SelectionContext(
                date: date, timeOfDay: SnoopyCalendarResolver.timeOfDay(for: date, sunrise: nil, sunset: nil, calendar: cal),
                calendarEvents: SnoopyCalendarResolver.events(for: date, calendar: cal),
                hourlyEvents: SnoopyCalendarResolver.hourlyEvents(for: date, sunrise: nil, sunset: nil, calendar: cal))
        }
        for minutes in [-1440, -16, -15, -1, 0, 14, 419, 420] {
            let ctx = context(minutes)
            let inWindow = (-15..<0).contains(minutes)
            XCTAssertEqual(RelevancyScorer().relevanceScore(countdown, context: ctx) != nil, inWindow)
            XCTAssertEqual(pick([countdown], context: ctx) != nil, inWindow)
            XCTAssertEqual(pick([newYear], context: ctx) != nil, (0..<420).contains(minutes))
        }
        XCTAssertTrue(context(-1440).hourlyEvents.contains("midnight"))
        XCTAssertFalse(context(-1).hourlyEvents.contains("midnight"))
        var memory = SelectionMemory()
        let plain = item("plain", kind: "activeScene")
        RelevancyEngine.record(fireworks, pool: "activeVideos", at: context(-16).date, memory: &memory, recentLimit: 5)
        XCTAssertEqual(pick([plain, countdown], pool: "activeVideos", context: context(-15), memory: memory), countdown.id)
        RelevancyEngine.record(countdown, pool: "activeVideos", at: context(-1).date, memory: &memory, recentLimit: 5)
        XCTAssertEqual(pick([plain, newYear], pool: "activeVideos", context: context(0), memory: memory), plain.id)
    }

    func testAnimationsBelowTheThresholdLeaveTheBasePose() {
        var memory = SelectionMemory()
        let action = item("AP001", kind: "characterAdditionalPose")
        RelevancyEngine.record(action, pool: "actions", at: now, memory: &memory, recentLimit: 5)
        XCTAssertNil(pick([action], pool: "actions", memory: memory, minimumScore: RelevancyEngine.minimumAnimationScore))
        XCTAssertEqual(pick([action], pool: "actions", memory: memory), "AP001")
    }

    func testNothingEligibleFallsBackToAGenericItem() {
        let context = SelectionContext(date: now, calendarEvents: ["summer"])
        let tagged = item("winterOnly", info: [calendar("winter")])
        XCTAssertNil(pick([tagged], context: context))
        XCTAssertEqual(pick([tagged, item("plain")], context: context), "plain")
    }

    func testRoutineWindowsOverlapAndFollowTheWeek() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
            // 2026-12-07 is a Monday, 2026-12-12 a Saturday.
            calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
        }
        XCTAssertEqual(SnoopyCalendarResolver.routineConditions(for: date(7, 8, 30), calendar: calendar),
                       ["morning", "goingToSchool", "goingToWork"])
        XCTAssertEqual(SnoopyCalendarResolver.routineConditions(for: date(12, 8, 30), calendar: calendar),
                       ["morning", "brunch"])
        XCTAssertEqual(SnoopyCalendarResolver.routineConditions(for: date(12, 14), calendar: calendar),
                       ["afternoon", "weekend"])
        XCTAssertEqual(SnoopyCalendarResolver.routineConditions(for: date(7, 19, 15), calendar: calendar), ["dinner"])
        XCTAssertEqual(SnoopyCalendarResolver.routineConditions(for: date(7, 19, 45), calendar: calendar), ["bedtime"])
        XCTAssertEqual(SnoopyCalendarResolver.routineConditions(for: date(7, 2), calendar: calendar), ["lateNight"])
        XCTAssertEqual(SnoopyCalendarResolver.routine(for: date(7, 23, 30), calendar: calendar), "lateNight")
    }

    func testTimeOfDayFollowsTheSun() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        func at(_ hour: Int, _ minute: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 6, day: 21, hour: hour, minute: minute))!
        }
        let rise = at(5), set = at(21)   // solar noon at 13:00
        XCTAssertEqual(SnoopyCalendarResolver.timeOfDay(for: at(4), sunrise: rise, sunset: set, calendar: calendar), "lateNight")
        XCTAssertEqual(SnoopyCalendarResolver.timeOfDay(for: at(12, 30), sunrise: rise, sunset: set, calendar: calendar), "morning")
        XCTAssertEqual(SnoopyCalendarResolver.timeOfDay(for: at(20), sunrise: rise, sunset: set, calendar: calendar), "afternoon")
        XCTAssertEqual(SnoopyCalendarResolver.timeOfDay(for: at(21, 30), sunrise: rise, sunset: set, calendar: calendar), "evening")
        // Without sun times: sunrise 7, noon 12, sunset 19.
        XCTAssertEqual(SnoopyCalendarResolver.timeOfDay(for: at(6), sunrise: nil, sunset: nil, calendar: calendar), "lateNight")
        XCTAssertEqual(SnoopyCalendarResolver.timeOfDay(for: at(18), sunrise: nil, sunset: nil, calendar: calendar), "afternoon")
        XCTAssertEqual(SnoopyCalendarResolver.timeOfDay(for: at(19), sunrise: nil, sunset: nil, calendar: calendar), "evening")
    }

    func testCalendarCategoriesAndFrecencyParameters() {
        typealias Category = RelevancyBoosts.CalendarEventCategory
        XCTAssertEqual(Category(event: "winter"), .season)
        XCTAssertEqual(Category(event: "christmasSeason"), .holidaySeason)
        XCTAssertEqual(Category(event: "startOfSpring"), .heliacalEvent)
        XCTAssertEqual(Category(event: "peanutsBirthday"), .peanutsDay)
        XCTAssertEqual(Category(event: "baseballSeason"), .sportsSeason)
        XCTAssertEqual(Category(event: "anyDay"), .anyDay)
        XCTAssertEqual(Category(event: "halloween"), .holiday)
        XCTAssertEqual(RelevancyEngine.parameters(for: .idleScene, calendarTags: ["winter"]), .standard)
        XCTAssertEqual(RelevancyEngine.parameters(for: .idleScene, calendarTags: ["winter", "christmas"]), .specialDay)
        XCTAssertEqual(RelevancyEngine.parameters(for: .sceneFullscreenEffectVisitor, calendarTags: ["christmas"]),
                       .fullscreenEffect)
        XCTAssertEqual(FrecencyParameters.fullscreenEffect.groupRecencyInterval, 480)
        XCTAssertEqual(FrecencyParameters.fullscreenEffect.maxRecencyInterval, 720)
    }

    func testGroupSeenSurvivesEncoding() throws {
        var memory = SelectionMemory()
        memory.recordGroupSeen(["sceneVisitor|routine:lunch"], at: now, keepingFor: 1800)
        let restored = try JSONDecoder().decode(SelectionMemory.self, from: JSONEncoder().encode(memory))
        XCTAssertEqual(restored.groupSeen, ["sceneVisitor|routine:lunch": now])
    }
}
