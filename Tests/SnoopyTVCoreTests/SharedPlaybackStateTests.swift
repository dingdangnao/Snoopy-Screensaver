import Foundation
import XCTest
@testable import SnoopyTVCore

final class SharedPlaybackStateTests: XCTestCase {
    private func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    func testSelectionContextRetainsEveryDecisionCondition() throws {
        let context = SelectionContext(
            date: Date(timeIntervalSinceReferenceDate: 800_000_000.125),
            calendarIdentifier: .chinese,
            timeOfDay: "morning", routine: "school",
            routineConditions: ["morning", "school"], weatherConditions: ["rain", "wind"],
            calendarEvents: ["birthday"], hourlyEvents: ["sunrise"], moonPhases: ["fullMoon"],
            fulfilledDependencies: ["outdoors"], excludedValues: ["snow"],
            activeCategories: ["sceneFullscreenEffectVisitor"]
        )
        XCTAssertEqual(try roundTrip(context), context)
    }

    func testSessionRoundTripPreservesFutureChoicesAndAnimationMix() throws {
        let assets = (0..<5).map { AssetRecord(id: "pose-\($0)", type: "characterBasePose") }
        let weighted = assets.enumerated().map { WeightedAsset(asset: $0.element, weight: $0.offset + 1) }
        var original = PlaybackSessionState(currentBasePoseID: "pose-2", currentIdleSceneID: "room-1")
        _ = original.choose(from: assets, pool: "basePoses", seed: 41)
        _ = original.choose(from: assets, pool: "basePoses", seed: 42)
        _ = original.chooseWeighted(from: weighted, pool: "actions", seed: 43)
        ["wipe-1", "wipe-2", "wipe-3", "wipe-2"].forEach { original.recordTransitionPair($0) }
        original.recordCharacterAnimation(.basePose, duration: 71.5)
        original.recordCharacterAnimation(.additionalPose, duration: 20.25)
        original.recordCharacterAnimation(.moment, duration: 9.125)

        var restored = try roundTrip(original)
        XCTAssertEqual(restored.currentBasePoseID, original.currentBasePoseID)
        XCTAssertEqual(restored.currentIdleSceneID, original.currentIdleSceneID)
        XCTAssertEqual(restored.usedIDsByPool, original.usedIDsByPool)
        XCTAssertEqual(restored.lastSelectedIDByPool, original.lastSelectedIDByPool)
        XCTAssertEqual(restored.recentTransitionPairIDs, original.recentTransitionPairIDs)
        XCTAssertEqual(restored.characterDurationByKind, original.characterDurationByKind)
        XCTAssertEqual(restored.requiresBasePoseAfterVariation, original.requiresBasePoseAfterVariation)
        let available = Set(CharacterAnimationKind.allCases)
        for seed in UInt64(0)..<40 {
            XCTAssertEqual(restored.choose(from: assets, pool: "basePoses", seed: seed)?.id,
                           original.choose(from: assets, pool: "basePoses", seed: seed)?.id)
            XCTAssertEqual(restored.chooseWeighted(from: weighted, pool: "actions", seed: seed)?.id,
                           original.chooseWeighted(from: weighted, pool: "actions", seed: seed)?.id)
            let expectedKind = try XCTUnwrap(original.nextCharacterAnimationKind(available: available, seed: seed))
            XCTAssertEqual(restored.nextCharacterAnimationKind(available: available, seed: seed), expectedKind)
            let duration = Double(seed % 7 + 1)
            original.recordCharacterAnimation(expectedKind, duration: duration)
            restored.recordCharacterAnimation(expectedKind, duration: duration)
        }
    }

    func testSelectionMemoryRetainsRecencyAndCountsForEachPool() throws {
        var original = SelectionMemory()
        original.record("room-1", in: "idleScenes")
        original.record("pose-1", in: "basePoses")
        original.record("room-2", in: "idleScenes")
        original.record("room-1", in: "idleScenes")
        let restored = try roundTrip(original)
        XCTAssertEqual(restored.lastSelectedID, original.lastSelectedID)
        XCTAssertEqual(restored.recentIDs, original.recentIDs)
        XCTAssertEqual(restored.playCounts, original.playCounts)
        XCTAssertEqual(restored.lastSelectedIDByPool, original.lastSelectedIDByPool)
        XCTAssertEqual(restored.recentIDsByPool, original.recentIDsByPool)
        XCTAssertEqual(restored.playCountsByPool, original.playCountsByPool)
    }

    func testCharacterQueueAndTransitionMetadataRetainOrder() throws {
        let sequence = CharacterPlaybackSequence(startPoseID: "RPH", endPoseID: "pose-2", assets: [
            AssetRecord(id: "reaction-exit", type: "characterReactionTransitionPose",
                        sprites: [SpriteRecord(spriteType: "video", assetBaseName: "exit")],
                        media: [MediaRecord(name: "exit.mov", durationSeconds: 1.25)],
                        endCharacterBasePoseID: "pose-2"),
            AssetRecord(id: "pose-2", type: "characterBasePose"),
        ])
        let restored = try roundTrip(sequence)
        XCTAssertEqual(restored.startPoseID, sequence.startPoseID)
        XCTAssertEqual(restored.endPoseID, sequence.endPoseID)
        XCTAssertEqual(restored.assets.map(\.id), ["reaction-exit", "pose-2"])
        XCTAssertEqual(restored.assets.first?.endCharacterBasePoseID, "pose-2")
        XCTAssertEqual(restored.assets.first?.sprites.first?.assetBaseName, "exit")
        XCTAssertEqual(restored.assets.first?.media?.first?.durationSeconds, 1.25)
        let transition = SceneTransitionSelection(
            categoryID: "real-world", pairID: "wipe", hideParametersID: "hide", revealParametersID: "reveal",
            hideCharacterPoseIDs: ["hide-2", "hide-1"], revealCharacterPoseIDs: ["reveal-1", "reveal-2"],
            preventsIdleSceneChange: true
        )
        XCTAssertEqual(try roundTrip(transition), transition)
    }
}
