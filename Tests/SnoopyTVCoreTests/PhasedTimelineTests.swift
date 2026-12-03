import XCTest
@testable import SnoopyTVCore

final class PhasedTimelineTests: XCTestCase {
    private func ends(_ durations: [TimeInterval]) -> [TimeInterval] {
        var total = 0.0
        return durations.map { total += $0; return total }
    }

    func testBasePoseStopsAfterTheRunningPass() {
        let roles = [PhasedPieceRole](repeating: .rest, count: 6)
        let ends = ends([Double](repeating: 2, count: 6))
        let cut = PhasedTimeline.earlyEnd(roles: roles, ends: ends, notBefore: 4.5)
        XCTAssertEqual(cut?.pieceCount, 3)
        XCTAssertNil(cut?.outroAssetID)
        // A pass that is about to end is not raced: the next one finishes.
        XCTAssertEqual(PhasedTimeline.earlyEnd(roles: roles, ends: ends, notBefore: 4)?.pieceCount, 2)
        XCTAssertEqual(PhasedTimeline.earlyEnd(roles: roles, ends: ends, notBefore: 4.01)?.pieceCount, 3)
        // At least one pass plays, and the last pass has nothing left to drop.
        XCTAssertEqual(PhasedTimeline.earlyEnd(roles: roles, ends: ends, notBefore: 0)?.pieceCount, 1)
        XCTAssertNil(PhasedTimeline.earlyEnd(roles: roles, ends: ends, notBefore: 10.5))
    }

    func testAdditionalPoseKeepsOneLoopAndItsOutro() {
        // Bridge, Intro, Loop x3, Outro, base pose x2.
        let loop = PhasedPieceRole.repeatedLoop(assetID: "101_AP010")
        let roles: [PhasedPieceRole] = [.authored, .authored, .authored, loop, loop, .authored, .rest, .rest]
        let ends = ends([1, 8, 1, 1, 1, 10, 2, 2])
        for time in [0.0, 5, 9.5] {
            let cut = PhasedTimeline.earlyEnd(roles: roles, ends: ends, notBefore: time)
            XCTAssertEqual(cut?.pieceCount, 3, "the first Loop pass always plays")
            XCTAssertEqual(cut?.outroAssetID, "101_AP010")
        }
        let second = PhasedTimeline.earlyEnd(roles: roles, ends: ends, notBefore: 10.5)
        XCTAssertEqual(second?.pieceCount, 4)
        XCTAssertEqual(second?.outroAssetID, "101_AP010")
        // In the last Loop pass or the Outro only the trailing rest is dropped.
        for time in [11.5, 15, 22] {
            let cut = PhasedTimeline.earlyEnd(roles: roles, ends: ends, notBefore: time)
            XCTAssertEqual(cut?.pieceCount, 6)
            XCTAssertNil(cut?.outroAssetID)
        }
        XCTAssertEqual(PhasedTimeline.earlyEnd(roles: roles, ends: ends, notBefore: 22.5)?.pieceCount, 7)
        XCTAssertNil(PhasedTimeline.earlyEnd(roles: roles, ends: ends, notBefore: 24.5))
    }

    func testMomentPlaysToItsEnd() {
        let roles: [PhasedPieceRole] = [.authored, .rest, .rest]
        let ends = ends([30, 2, 2])
        XCTAssertEqual(PhasedTimeline.earlyEnd(roles: roles, ends: ends, notBefore: 3)?.pieceCount, 1)
        XCTAssertNil(PhasedTimeline.earlyEnd(roles: [.authored, .authored], ends: [2, 4], notBefore: 0))
    }

    func testRestIsOnlyDroppedAtTheTail() {
        let roles: [PhasedPieceRole] = [.rest, .rest, .authored, .rest]
        XCTAssertEqual(PhasedTimeline.earlyEnd(roles: roles, ends: [2, 4, 6, 8], notBefore: 0)?.pieceCount, 3)
        XCTAssertNil(PhasedTimeline.earlyEnd(roles: roles, ends: [2, 4, 6], notBefore: 0))
    }
}
