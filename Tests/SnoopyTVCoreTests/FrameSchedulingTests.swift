import Foundation
import XCTest
@testable import SnoopyTVCore

final class FrameSchedulingTests: XCTestCase {
    func testAuthoredCadenceAcrossDisplayRefreshRates() {
        for refreshRate in [60, 120, 144] {
            var cadence = FrameCadence()
            var frames = 0
            for tick in 0...(refreshRate * 10) {
                if cadence.consume(at: Double(tick) / Double(refreshRate)) { frames += 1 }
            }
            XCTAssertEqual(frames, 240, "refresh rate \(refreshRate)")
        }
    }

    func testStallRebasesWithoutBurstOrSkippingImages() {
        var cadence = FrameCadence()
        XCTAssertFalse(cadence.consume(at: 0))
        XCTAssertTrue(cadence.consume(at: 1))
        XCTAssertFalse(cadence.consume(at: 1))
        XCTAssertFalse(cadence.consume(at: 1.01))
        XCTAssertTrue(cadence.consume(at: 1 + 1.0 / 24))
    }

    func testGateCoalescesAndRejectsStoppedCallbacks() throws {
        let gate = FrameTickGate()
        gate.start()
        XCTAssertNil(gate.takeTick(at: 0))
        let first = try XCTUnwrap(gate.takeTick(at: 0.05))
        XCTAssertNil(gate.takeTick(at: 2))
        XCTAssertEqual(gate.pendingCount, 1)
        gate.stop()
        XCTAssertFalse(gate.isCurrent(first))
        XCTAssertEqual(gate.pendingCount, 0)
        gate.start()
        XCTAssertNil(gate.takeTick(at: 3))
        let next = try XCTUnwrap(gate.takeTick(at: 3.05))
        gate.complete(first)
        XCTAssertEqual(gate.pendingCount, 1)
        gate.complete(next)
        XCTAssertEqual(gate.pendingCount, 0)
    }

    func testCacheBudgetsResolutionKeysAndPendingLimit() throws {
        let cache = DecodedFrameCache<String>(byteLimit: 8, countLimit: 2)
        let small = DecodedFrameKey(path: "frame", maximumPixelSize: 240)
        let large = DecodedFrameKey(path: "frame", maximumPixelSize: 1440)
        let third = DecodedFrameKey(path: "next", maximumPixelSize: 1440)
        let a = try XCTUnwrap(cache.request(small))
        let b = try XCTUnwrap(cache.request(large))
        XCTAssertNil(cache.request(third))
        cache.finish(a, value: "small", cost: 3)
        cache.finish(b, value: "large", cost: 4)
        XCTAssertEqual(cache.value(for: small), "small")
        XCTAssertEqual(cache.value(for: large), "large")
        let c = try XCTUnwrap(cache.request(third))
        cache.finish(c, value: "next", cost: 4)
        XCTAssertNil(cache.value(for: small))
        XCTAssertEqual(cache.statistics.bytes, 8)
        XCTAssertEqual(cache.statistics.count, 2)
    }

    func testInFlightDecodeCannotRepopulateCacheAfterCleanup() throws {
        let cache = DecodedFrameCache<String>(byteLimit: 8, countLimit: 2)
        let key = DecodedFrameKey(path: "frame", maximumPixelSize: 240)
        let old = try XCTUnwrap(cache.request(key))
        cache.invalidate(clearCache: true)
        let current = try XCTUnwrap(cache.request(key))
        cache.finish(old, value: "stale", cost: 4)
        XCTAssertNil(cache.value(for: key))
        XCTAssertEqual(cache.statistics.pending, 1)
        cache.finish(current, value: "new", cost: 4)
        XCTAssertEqual(cache.value(for: key), "new")
        cache.invalidate(clearCache: true)
        XCTAssertEqual(cache.statistics.bytes, 0)
        XCTAssertEqual(cache.statistics.count, 0)
        XCTAssertEqual(cache.statistics.pending, 0)
    }
}

final class PlaybackClockTests: XCTestCase {
    func testPauseFreezesClockAndRemainingCallbackDelay() {
        let clock = PlaybackClock()
        var fired = 0
        clock.asyncAfter(deadline: .now() + 0.1) { fired += 1 }
        clock.setPaused(true)
        let frozen = clock.now
        RunLoop.main.run(until: Date().addingTimeInterval(0.16))
        XCTAssertEqual(clock.now, frozen, accuracy: 0.005)
        XCTAssertEqual(fired, 0)
        clock.setPaused(false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.16))
        XCTAssertEqual(fired, 1)
        clock.cancelAll()
    }
    func testCancelledCallbackAndPausedTimerDoNotLeakAcrossResume() {
        let clock = PlaybackClock()
        var callbacks = 0, ticks = 0
        clock.setPaused(true)
        let work = DispatchWorkItem { callbacks += 1 }
        clock.asyncAfter(deadline: .now() + 0.01, execute: work)
        work.cancel()
        let timer = clock.timer(timeInterval: 0.03, repeats: false) { _ in ticks += 1 }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        XCTAssertEqual(ticks, 0)
        clock.setPaused(false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(callbacks, 0)
        XCTAssertEqual(ticks, 1)
        clock.cancelAll()
    }
}
