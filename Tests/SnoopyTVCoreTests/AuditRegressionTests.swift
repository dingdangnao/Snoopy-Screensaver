import Foundation
import XCTest
@testable import SnoopyTVCore

final class AuditRegressionTests: XCTestCase {
    func testZeroVersionDoesNotCrashAndObeysComparableContract() throws {
        let zero = try XCTUnwrap(SnoopyVersion("0"))
        let zeroZero = try XCTUnwrap(SnoopyVersion("0.0.0"))
        XCTAssertEqual(zero, zeroZero)
        XCTAssertEqual(Set([zero, zeroZero]).count, 1)
        XCTAssertFalse(zero < zeroZero)
        XCTAssertFalse(zeroZero < zero)

        let beta01 = try XCTUnwrap(SnoopyVersion("2.0-beta01"))
        let beta1 = try XCTUnwrap(SnoopyVersion("2.0-beta1"))
        let beta2 = try XCTUnwrap(SnoopyVersion("2.0-beta2"))
        let beta10 = try XCTUnwrap(SnoopyVersion("2.0-beta10"))
        XCTAssertEqual(beta01, beta1)
        XCTAssertEqual(Set([beta01, beta1]).count, 1)
        XCTAssertFalse(beta01 < beta1)
        XCTAssertFalse(beta1 < beta01)
        XCTAssertLessThan(beta1, beta2)
        XCTAssertLessThan(beta2, beta10)

        // SemVer +build metadata is ignored rather than treated as prerelease.
        let release = try XCTUnwrap(SnoopyVersion("2.0.1"))
        let withBuild = try XCTUnwrap(SnoopyVersion("2.0.1+20261208"))
        XCTAssertEqual(release, withBuild)
        XCTAssertNil(withBuild.prerelease)
        XCTAssertFalse(withBuild < release)
    }

    func testRelevancyEngineRespectsMinimumScoreAndIntegrityOnFallback() {
        let invalid = AssetRecord(
            id: "broken", metadataType: "characterMoment",
            relevancyData: .object(["info": .array([])]),
            integrity: IntegrityRecord(valid: false, metadata: nil, version: nil, status: nil,
                                       missingMedia: nil, missingSpriteMedia: nil)
        )
        let excluded = AssetRecord(
            id: "excluded", metadataType: "characterMoment",
            relevancyData: .object([
                "exclusions": .array([.string("blockMe")]),
                "info": .array([]),
            ])
        )
        let ctx = SelectionContext(excludedValues: ["blockMe"])
        // Must not revive an invalid or excluded animation when minimumScore > 0.
        XCTAssertNil(RelevancyEngine.choose(
            from: [invalid, excluded], pool: "characterActions",
            context: ctx, memory: SelectionMemory(), yesterdaysWeather: nil,
            minimumScore: RelevancyEngine.minimumAnimationScore, randomIndex: { _ in 0 }
        ))
        // Even with minimumScore == 0, invalid integrity assets are never chosen.
        XCTAssertNil(RelevancyEngine.choose(
            from: [invalid], pool: "activeVideos",
            context: SelectionContext(), memory: SelectionMemory(), yesterdaysWeather: nil,
            minimumScore: 0, randomIndex: { _ in 0 }
        ))
    }

    func testGroupRecencyDoesNotPermanentlyDeboostAfterClockRollback() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // A timestamp 2 hours in the future from an old clock skew must not
        // permanently deboost the group once the clock steps back.
        let skewed = SelectionMemory(groupSeen: [
            Frecency.groupKey("weather:rainy", category: .activeScene): now.addingTimeInterval(7200)
        ])
        XCTAssertEqual(
            Frecency.groupFactor(tags: ["weather:rainy"], category: .activeScene, memory: skewed, now: now),
            1.0, accuracy: 1e-9
        )
    }

    func testRecordWeatherDropsFutureClockSkewDates() {
        var memory = SelectionMemory(weatherByDay: [
            "2026-12-07": ["rainy"],
            "2027-01-01": ["snowy"],
        ])
        memory.recordWeather(["clear"], onDay: "2026-12-08")
        XCTAssertEqual(memory.weather(onDay: "2026-12-07"), ["rainy"])
        XCTAssertEqual(memory.weather(onDay: "2026-12-08"), ["clear"])
        XCTAssertNil(memory.weather(onDay: "2027-01-01"))
    }

    /// Yesterday's record holds its moon phase too, so a phase is boosted on
    /// its first day only, not every night it lasts.
    func testMoonPhaseIsBoostedOnlyOnItsFirstDay() {
        let moonVisitor = AssetRecord(
            id: "moon-full", metadataType: "idleSceneVisitor",
            relevancyData: .object(["info": .array([
                .object(["weather": .object(["condition": .string("moonFull")])])
            ])])
        )
        let context = SelectionContext(weatherConditions: ["clear"], moonPhases: ["moonFull"])
        let scorer = RelevancyScorer()
        let sameAsYesterday = scorer.boost(
            moonVisitor, category: .sceneVisitor, context: context, yesterdaysWeather: ["clear", "moonFull"]
        )
        XCTAssertEqual(sameAsYesterday?.factor ?? -1, RelevancyBoosts.weatherOld, accuracy: 1e-9)
        let newPhase = scorer.boost(
            moonVisitor, category: .sceneVisitor, context: context, yesterdaysWeather: ["clear", "moonWaxingGibbous"]
        )
        XCTAssertEqual(newPhase?.factor ?? -1, RelevancyBoosts.weatherNew, accuracy: 1e-9)
    }

    func testHourlyEventsMatchSunriseAcrossMidnightWithCachedSnapshot() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let yesterdaysSunrise = cal.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 6, minute: 30))!
        let nextMorning = cal.date(from: DateComponents(year: 2026, month: 6, day: 11, hour: 6, minute: 35))!
        let events = SnoopyCalendarResolver.hourlyEvents(
            for: nextMorning, sunrise: yesterdaysSunrise, sunset: nil, calendar: cal
        )
        XCTAssertTrue(events.contains("sunrise"))
    }

    func testWeatherStatusReportsProblemExcludesNonErrorStatuses() {
        XCTAssertFalse(SnoopyWeatherStatus.reportsProblem(SnoopyWeatherStatus.cancelled))
        XCTAssertFalse(SnoopyWeatherStatus.reportsProblem(SnoopyWeatherStatus.locationUpdated))
        XCTAssertFalse(SnoopyWeatherStatus.reportsProblem(SnoopyWeatherStatus.usingCachedLocation))
        XCTAssertTrue(SnoopyWeatherStatus.reportsProblem(SnoopyWeatherStatus.failed(.openMeteo, LM("网络未连接"))))
    }

    func testOpenMeteoHourlyNullEntryDoesNotDropOtherHoursAndRejectsBooleans() throws {
        let payload = #"""
        {
          "timezone": "UTC",
          "current": { "time": "2026-12-08T10:00", "weather_code": 61, "wind_speed_10m": 10.0, "is_day": 1 },
          "hourly": {
            "time": ["2026-12-08T10:00", "2026-12-08T11:00"],
            "weather_code": [null, 71],
            "wind_speed_10m": [null, 5.0],
            "is_day": [1, 1]
          },
          "daily": { "sunrise": ["2026-12-08T07:00"], "sunset": ["2026-12-08T17:00"] }
        }
        """#
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 10, minute: 0))!
        let location = SnoopyWeatherLocation(name: "Test", latitude: 0, longitude: 0, timeZoneIdentifier: "UTC")
        let snapshot = try SnoopyWeatherClient.decode(
            provider: .openMeteo, current: Data(payload.utf8), location: location, now: now
        )
        XCTAssertEqual(snapshot.todayForecast?.count, 1)
        XCTAssertEqual(snapshot.todayForecast?.first?.conditions, ["snowy"])

        // Boolean weather_code must be rejected rather than coerced to WMO code 1.
        let boolPayload = #"{"current": {"weather_code": true}}"#
        XCTAssertThrowsError(try SnoopyWeatherClient.decode(
            provider: .openMeteo, current: Data(boolPayload.utf8), location: location, now: now
        ))

        // Bare ".qweatherapi.com" must be rejected.
        XCTAssertThrowsError(try SnoopyWeatherClient.normalizedQWeatherHost(".qweatherapi.com"))
    }

    func testLocalizedMessageFormatHandlesMalformedSpecifiersSafely() {
        let message = SnoopyLocalizedMessage(key: "Bad %s %d %@ and %2$@ and %1$@ %%", arguments: [.text("A"), .text("B")])
        XCTAssertEqual(message.source, "Bad %s %d A and B and A %")

        let tooFew = SnoopyLocalizedMessage(key: "%@ then %@", arguments: [.text("only")])
        XCTAssertEqual(tooFew.source, "only then %@")
    }

    func testDecodedFrameCacheLRUEvictionAndBackwardCadenceRecovery() {
        let cache = DecodedFrameCache<Int>(byteLimit: 200, countLimit: 2)
        let k1 = DecodedFrameKey(path: "a", maximumPixelSize: 0)
        let k2 = DecodedFrameKey(path: "b", maximumPixelSize: 0)
        let k3 = DecodedFrameKey(path: "c", maximumPixelSize: 0)
        cache.finish(cache.request(k1)!, value: 1, cost: 50)
        cache.finish(cache.request(k2)!, value: 2, cost: 50)
        // Touch k1 so k2 becomes least-recently-used.
        XCTAssertEqual(cache.value(for: k1), 1)
        cache.finish(cache.request(k3)!, value: 3, cost: 50)
        XCTAssertEqual(cache.value(for: k1), 1)
        XCTAssertNil(cache.value(for: k2))
        XCTAssertEqual(cache.value(for: k3), 3)

        var cadence = FrameCadence(framesPerSecond: 24)
        XCTAssertFalse(cadence.consume(at: 100.0))
        XCTAssertTrue(cadence.consume(at: 100.05))
        // Backward clock jump must recover cleanly instead of stalling forever.
        XCTAssertFalse(cadence.consume(at: 10.0))
        XCTAssertTrue(cadence.consume(at: 10.05))
    }

    func testDurationPoolDecodesMalformedNegativeIndexSafely() throws {
        let json = #"{"pools":[[10,20],[]],"bags":[],"poolIndex":-5}"#
        var pool = try JSONDecoder().decode(DurationPool.self, from: Data(json.utf8))
        let drawn = pool.next(seed: 42)
        XCTAssertTrue([10, 20].contains(drawn))
    }

    func testAssetStoreEligibleHandlesEmptyRangeAndDSTTimeZone() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let indexURL = root.appendingPathComponent("asset-index.json")
        let emptyRangeAsset = AssetRecord(id: "empty-range", bundle: "empty", relativePath: "a", metadataType: "activeScene")
        let springDSTAsset = AssetRecord(id: "santiago", bundle: "dst", relativePath: "b", metadataType: "activeScene")
        let index = AssetIndex(
            schemaVersion: 1, assetRoot: ".", assetsRoot: nil,
            assets: [emptyRangeAsset, springDSTAsset],
            bundles: [
                BundleRecord(name: "empty", activeDateRange: DateRange(startDate: "2025-05-01", endDate: "2025-05-01")),
                BundleRecord(name: "dst", activeDateRange: DateRange(startDate: "2025-09-07", endDate: "2025-10-01")),
            ]
        )
        try JSONEncoder().encode(index).write(to: indexURL)
        let store = try AssetStore(indexURL: indexURL)
        var santiago = Calendar(identifier: .gregorian)
        santiago.timeZone = TimeZone(identifier: "America/Santiago")!
        let date = santiago.date(from: DateComponents(year: 2026, month: 9, day: 15, hour: 12))!
        XCTAssertTrue(store.eligible([emptyRangeAsset], on: date, calendar: santiago).isEmpty)
        XCTAssertEqual(store.eligible([springDSTAsset], on: date, calendar: santiago).map(\.id), ["santiago"])
    }

    func testMultiHolidayClipDoesNotPolluteUnmatchedDayGroupRecency() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let index = try JSONDecoder().decode(
            AssetIndex.self, from: Data(contentsOf: root.appendingPathComponent("Resources/asset-index.json")))
        func scene(_ id: String) throws -> AssetRecord {
            try XCTUnwrap(
                index.assets.first { $0.id == id && $0.bundle?.hasPrefix("BDL_") == true }
                    ?? index.assets.first { $0.id == id }
            )
        }
        let fireworks = try scene("104_AS057")
        let newYearsDayScene = try scene("104_AS070")
        let plain = AssetRecord(
            id: "plain", metadataType: "activeScene",
            relevancyData: .object(["info": .array([])]),
            integrity: IntegrityRecord(valid: true)
        )
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Singapore")!
        let dec31 = cal.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 23, minute: 50))!
        let jan1 = cal.date(from: DateComponents(year: 2027, month: 1, day: 1, hour: 0, minute: 1))!
        func context(_ date: Date) -> SelectionContext {
            SelectionContext(
                date: date,
                timeOfDay: SnoopyCalendarResolver.timeOfDay(for: date, sunrise: nil, sunset: nil, calendar: cal),
                calendarEvents: SnoopyCalendarResolver.events(for: date, calendar: cal),
                hourlyEvents: SnoopyCalendarResolver.hourlyEvents(for: date, sunrise: nil, sunset: nil, calendar: cal)
            )
        }
        var memory = SelectionMemory()
        let dec31Ctx = context(dec31)
        RelevancyEngine.record(fireworks, pool: "activeVideos", at: dec31, memory: &memory,
                               recentLimit: 12, context: dec31Ctx)
        XCTAssertNotNil(memory.groupSeen[Frecency.groupKey("calendar:newYearsEve", category: .activeScene)])
        XCTAssertNil(memory.groupSeen[Frecency.groupKey("calendar:newYearsDay", category: .activeScene)])
        XCTAssertNil(memory.groupSeen[Frecency.groupKey("calendar:lunarNewYear", category: .activeScene)])
        XCTAssertNil(memory.groupSeen[Frecency.groupKey("calendar:fourthOfJuly", category: .activeScene)])
        XCTAssertNil(memory.groupSeen[Frecency.groupKey("calendar:newYearsEve", category: nil)])

        let jan1Ctx = context(jan1)
        let nydScore = RelevancyEngine.score(newYearsDayScene, pool: "activeVideos", context: jan1Ctx,
                                             memory: memory, yesterdaysWeather: nil)
        XCTAssertEqual(nydScore ?? -1, RelevancyBoosts.specialDay, accuracy: 1e-9)
        let picked = RelevancyEngine.choose(
            from: [plain, newYearsDayScene], pool: "activeVideos", context: jan1Ctx,
            memory: memory, yesterdaysWeather: nil, randomIndex: { _ in 0 }
        )
        XCTAssertEqual(picked?.id, newYearsDayScene.id)
        // Evaluating fireworks on Jan 1 must not check Dec 31's unmatched newYearsEve tag.
        let fireworksJan1Group = RelevancyScorer().groupTags(fireworks, matching: jan1Ctx)
        XCTAssertEqual(fireworksJan1Group, ["calendar:newYearsDay"])
    }

    func testInRoomHolidayAndWeatherAnimationsDoNotStarveActiveScenes() {
        func makeAsset(_ id: String, kind: String, info: [JSONValue], fullscreen: Bool = false) -> AssetRecord {
            AssetRecord(
                id: id, metadataType: kind,
                relevancyData: .object(["info": .array(info)]),
                integrity: IntegrityRecord(valid: true),
                visitor: kind == "idleSceneVisitor" ? VisitorRecord(isFullscreenEffect: fullscreen) : nil
            )
        }
        let xmasTags: [JSONValue] = [
            .object(["calendar": .object(["event": .string("christmas")])]),
            .object(["calendar": .object(["event": .string("christmasSeason")])]),
        ]
        let xmasAP = makeAsset("xmasAP", kind: "characterAdditionalPose", info: xmasTags)
        let xmasMovie1 = makeAsset("xmasMovie1", kind: "activeScene", info: xmasTags)
        let xmasMovie2 = makeAsset("xmasMovie2", kind: "activeScene", info: xmasTags)
        let xmasRoom = makeAsset("xmasRoom", kind: "idleScene", info: xmasTags)
        let plainMovie = makeAsset("plainMovie", kind: "activeScene", info: [])

        let base = Date(timeIntervalSince1970: 2_000_000)
        func xmasContext(_ offset: TimeInterval) -> SelectionContext {
            SelectionContext(date: base.addingTimeInterval(offset),
                             calendarEvents: ["anyDay", "winter", "christmasSeason", "christmas"])
        }
        var memory = SelectionMemory()
        // In-room Christmas animation fires at t=0 and t=120s.
        RelevancyEngine.record(xmasAP, pool: "characterActions", at: base, memory: &memory,
                               recentLimit: 10, context: xmasContext(0))
        RelevancyEngine.record(xmasAP, pool: "characterActions", at: base.addingTimeInterval(120),
                               memory: &memory, recentLimit: 10, context: xmasContext(120))
        // At t=300s (inside 900s global cooldown), Christmas movie still beats plain.
        let pick1 = RelevancyEngine.choose(
            from: [plainMovie, xmasMovie1], pool: "activeVideos", context: xmasContext(300),
            memory: memory, yesterdaysWeather: nil, randomIndex: { _ in 0 }
        )
        XCTAssertEqual(pick1?.id, xmasMovie1.id)
        RelevancyEngine.record(xmasMovie1, pool: "activeVideos", at: base.addingTimeInterval(300),
                               memory: &memory, recentLimit: 12, context: xmasContext(300))
        // At t=600s (within 900s activeScene-local cooldown), a second Christmas movie yields to plain.
        let pick2 = RelevancyEngine.choose(
            from: [plainMovie, xmasMovie2], pool: "activeVideos", context: xmasContext(600),
            memory: memory, yesterdaysWeather: nil, randomIndex: { _ in 0 }
        )
        XCTAssertEqual(pick2?.id, plainMovie.id)
        // Meanwhile, a matching Christmas room is still allowed right after the movie.
        let roomPick = RelevancyEngine.choose(
            from: [makeAsset("plainRoom", kind: "idleScene", info: []), xmasRoom], pool: "idleScenes",
            context: xmasContext(360), memory: memory, yesterdaysWeather: nil, randomIndex: { _ in 0 }
        )
        XCTAssertEqual(roomPick?.id, xmasRoom.id)
        // Even if another Christmas AP plays at t=1140s, at t=1260s (>900s after xmasMovie1) xmasMovie2 plays.
        RelevancyEngine.record(xmasAP, pool: "characterActions", at: base.addingTimeInterval(1140),
                               memory: &memory, recentLimit: 10, context: xmasContext(1140))
        let pick3 = RelevancyEngine.choose(
            from: [plainMovie, xmasMovie2], pool: "activeVideos", context: xmasContext(1260),
            memory: memory, yesterdaysWeather: nil, randomIndex: { _ in 0 }
        )
        XCTAssertEqual(pick3?.id, xmasMovie2.id)

        // Same guarantee for weather: full-screen snow effect + snow AP must not starve snowy movies or rooms.
        let snowTag: [JSONValue] = [.object(["weather": .object(["condition": .string("snowy")])])]
        let snowEffect = makeAsset("snowWE", kind: "idleSceneVisitor", info: snowTag, fullscreen: true)
        let snowMovie = makeAsset("snowMovie", kind: "activeScene", info: snowTag)
        let snowRoom = makeAsset("snowRoom", kind: "idleScene", info: snowTag)
        var weatherMem = SelectionMemory()
        let snowCtx0 = SelectionContext(date: base, weatherConditions: ["snowy"])
        let snowCtx240 = SelectionContext(date: base.addingTimeInterval(240), weatherConditions: ["snowy"])
        RelevancyEngine.record(snowEffect, pool: "visitors", at: base, memory: &weatherMem,
                               recentLimit: 10, context: snowCtx0)
        XCTAssertEqual(
            RelevancyEngine.choose(from: [plainMovie, snowMovie], pool: "activeVideos", context: snowCtx240,
                                   memory: weatherMem, yesterdaysWeather: ["clear"], randomIndex: { _ in 0 })?.id,
            snowMovie.id
        )
        XCTAssertEqual(
            RelevancyEngine.choose(
                from: [makeAsset("plainRoom", kind: "idleScene", info: []), snowRoom], pool: "idleScenes",
                context: snowCtx240, memory: weatherMem, yesterdaysWeather: ["clear"], randomIndex: { _ in 0 }
            )?.id,
            snowRoom.id
        )
    }

    func testEvergreenAnyDayTagDoesNotCrossThrottleUnrelatedAssets() {
        let football = AssetRecord(
            id: "101_AS005", metadataType: "activeScene",
            relevancyData: .object(["info": .array([
                .object(["calendar": .object(["event": .string("anyDay")])]),
                .object(["calendar": .object(["event": .string("footballSeason")])]),
            ])]),
            integrity: IntegrityRecord(valid: true)
        )
        let aviation = AssetRecord(
            id: "102_AS012", metadataType: "activeScene",
            relevancyData: .object(["info": .array([
                .object(["calendar": .object(["event": .string("anyDay")])]),
                .object(["calendar": .object(["event": .string("aviationDay")])]),
            ])]),
            integrity: IntegrityRecord(valid: true)
        )
        let plain = AssetRecord(
            id: "plain", metadataType: "activeScene",
            relevancyData: .object(["info": .array([])]),
            integrity: IntegrityRecord(valid: true)
        )
        let now = Date(timeIntervalSince1970: 2_500_000)
        let aviationCtx = SelectionContext(date: now, calendarEvents: ["anyDay", "summer", "aviationDay"])
        var memory = SelectionMemory()
        RelevancyEngine.record(football, pool: "activeVideos", at: now, memory: &memory,
                               recentLimit: 12, context: aviationCtx)
        XCTAssertNil(memory.groupSeen[Frecency.groupKey("calendar:anyDay", category: .activeScene)])
        let picked = RelevancyEngine.choose(
            from: [plain, aviation], pool: "activeVideos",
            context: SelectionContext(date: now.addingTimeInterval(300),
                                      calendarEvents: ["anyDay", "summer", "aviationDay"]),
            memory: memory, yesterdaysWeather: nil, randomIndex: { _ in 0 }
        )
        XCTAssertEqual(picked?.id, aviation.id)
    }

    func testCrossMidnightForecastRemainsPopulatedAcrossAllProviders() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let lateEvening = cal.date(from: DateComponents(year: 2026, month: 10, day: 13, hour: 22, minute: 30))!
        let afterMidnight = cal.date(from: DateComponents(year: 2026, month: 10, day: 14, hour: 1, minute: 30))!
        let location = SnoopyWeatherLocation(name: "Shanghai", latitude: 31.2, longitude: 121.5, timeZoneIdentifier: "Asia/Shanghai")

        // Open-Meteo: hourly forecast after 00:00 retained through refreshHours window.
        let om = try SnoopyWeatherClient.decode(provider: .openMeteo, current: Data("""
        {"timezone":"Asia/Shanghai","current":{"time":"2026-10-13T22:30","weather_code":0,"wind_speed_10m":0,"is_day":0},"daily":{"sunrise":["2026-10-13T06:00","2026-10-14T06:01"],"sunset":["2026-10-13T17:30","2026-10-14T17:29"]},"hourly":{"time":["2026-10-13T23:00","2026-10-14T01:00"],"weather_code":[0,71],"wind_speed_10m":[0,0],"is_day":[0,0]}}
        """.utf8), location: location, refreshHours: 8, now: lateEvening)
        XCTAssertEqual(om.schedulingConditions(at: afterMidnight), ["snowy"])

        // Caiyun with hourly payload: post-midnight hourly overrides overnight gap.
        let caiyunHourly = try SnoopyWeatherClient.decode(provider: .caiyun, current: Data("""
        {"status":"ok","timezone":"Asia/Shanghai","result":{"realtime":{"status":"ok","skycon":"CLEAR_NIGHT"},"daily":{"astro":[{"date":"2026-10-13T00:00+08:00","sunrise":{"time":"06:00"},"sunset":{"time":"17:30"}}],"skycon":[{"date":"2026-10-13T00:00+08:00","value":"CLEAR_NIGHT"}],"skycon_08h_20h":[{"date":"2026-10-13T00:00+08:00","value":"CLEAR_DAY"}],"skycon_20h_32h":[{"date":"2026-10-13T00:00+08:00","value":"CLOUDY"}]},"hourly":{"skycon":[{"datetime":"2026-10-14T01:00+08:00","value":"LIGHT_RAIN"}]}}}
        """.utf8), location: location, refreshHours: 8, now: lateEvening)
        XCTAssertEqual(caiyunHourly.schedulingConditions(at: afterMidnight), ["rainy"])

        // Caiyun daily-only payload: skycon_20h_32h spans through 08:00 next morning.
        let caiyunDailyOnly = try SnoopyWeatherClient.decode(provider: .caiyun, current: Data("""
        {"status":"ok","timezone":"Asia/Shanghai","result":{"realtime":{"status":"ok","skycon":"CLEAR_NIGHT"},"daily":{"astro":[{"date":"2026-10-13T00:00+08:00","sunrise":{"time":"06:00"},"sunset":{"time":"17:30"}}],"skycon":[{"date":"2026-10-13T00:00+08:00","value":"CLEAR_NIGHT"}],"skycon_08h_20h":[{"date":"2026-10-13T00:00+08:00","value":"CLEAR_DAY"}],"skycon_20h_32h":[{"date":"2026-10-13T00:00+08:00","value":"LIGHT_SNOW"}]}}}
        """.utf8), location: location, refreshHours: 8, now: lateEvening)
        XCTAssertEqual(caiyunDailyOnly.schedulingConditions(at: afterMidnight), ["snowy"])

        // QWeather: nighttime window 19:00..07:00 stays valid past midnight and keeps today's sunrise.
        let qweather = try SnoopyWeatherClient.decode(provider: .qweather, current: Data("""
        {"condition":{"code":"150"},"wind":{"speed":{"value":1,"unit":"m/s"}}}
        """.utf8), forecast: Data("""
        {"days":[{"forecastStartTime":"2026-10-13T00:00+08:00","forecastEndTime":"2026-10-14T00:00+08:00","astro":{"sunrise":"2026-10-13T06:00+08:00","sunset":"2026-10-13T17:30+08:00"},"daytime":{"forecastStartTime":"2026-10-13T07:00+08:00","forecastEndTime":"2026-10-13T19:00+08:00","condition":{"code":"100"}},"nighttime":{"forecastStartTime":"2026-10-13T19:00+08:00","forecastEndTime":"2026-10-14T07:00+08:00","condition":{"code":"305"}}},{"forecastStartTime":"2026-10-14T00:00+08:00","forecastEndTime":"2026-10-15T00:00+08:00","astro":{"sunrise":"2026-10-14T06:02+08:00","sunset":"2026-10-14T17:28+08:00"},"daytime":{"forecastStartTime":"2026-10-14T07:00+08:00","forecastEndTime":"2026-10-14T19:00+08:00","condition":{"code":"100"}}}]}
        """.utf8), location: location, refreshHours: 8, now: lateEvening)
        XCTAssertEqual(qweather.schedulingConditions(at: afterMidnight), ["rainy"])
        XCTAssertEqual(qweather.sunrise, cal.date(from: DateComponents(year: 2026, month: 10, day: 13, hour: 6, minute: 0)))

        // OpenWeather: 3-hour forecast entry after midnight is retained through expiresAt.
        let ow = try SnoopyWeatherClient.decode(provider: .openWeather, current: Data("""
        {"dt":\(lateEvening.timeIntervalSince1970),"timezone":28800,"weather":[{"id":800,"icon":"01n"}],"wind":{"speed":1},"sys":{"sunrise":\(lateEvening.timeIntervalSince1970 - 59400),"sunset":\(lateEvening.timeIntervalSince1970 - 18000)}}
        """.utf8), forecast: Data("""
        {"city":{"timezone":28800},"list":[{"dt":\(afterMidnight.timeIntervalSince1970 - 1800),"weather":[{"id":601,"icon":"13n"}]}]}
        """.utf8), location: location, refreshHours: 8, now: lateEvening)
        XCTAssertEqual(ow.schedulingConditions(at: afterMidnight), ["snowy"])
    }
}
