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
}
