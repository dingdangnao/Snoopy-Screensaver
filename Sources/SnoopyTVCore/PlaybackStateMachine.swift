import Foundation

public enum CharacterAnimationKind: String, Codable, Sendable, CaseIterable {
    case basePose
    case additionalPose
    case moment
}

public struct WeightedAsset: Sendable {
    public let asset: AssetRecord
    public let weight: Int

    public init(asset: AssetRecord, weight: Int) {
        self.asset = asset
        self.weight = max(1, weight)
    }
}

public struct PlaybackSessionState: Codable, Sendable {
    public var currentBasePoseID: String?
    public var currentIdleSceneID: String?
    public private(set) var usedIDsByPool: [String: Set<String>] = [:]
    public private(set) var lastSelectedIDByPool: [String: String] = [:]
    public private(set) var recentTransitionPairIDs: [String] = []
    public private(set) var characterDurationByKind: [CharacterAnimationKind: TimeInterval] = [:]
    public private(set) var requiresBasePoseAfterVariation = false

    /// Values emitted by Apple's CharacterAnimationManager on tvOS 18.2.
    public static let targetCharacterRatios: [CharacterAnimationKind: Double] = [
        .basePose: 0.71,
        .additionalPose: 0.20,
        .moment: 0.09,
    ]

    public init(currentBasePoseID: String? = nil, currentIdleSceneID: String? = nil) {
        self.currentBasePoseID = currentBasePoseID
        self.currentIdleSceneID = currentIdleSceneID
    }

    /// A no-replacement session choice. A pool is reset only after every
    /// currently eligible item has been used.
    public mutating func choose(from assets: [AssetRecord], pool: String, seed: UInt64) -> AssetRecord? {
        guard !assets.isEmpty else { return nil }
        // Collapse duplicate historical copies by asset ID deterministically so
        // multi-bundle assets never get extra weight.
        let uniqueByID = assets.reduce(into: [String: AssetRecord]()) { result, asset in
            if result[asset.id] == nil { result[asset.id] = asset }
        }
        let unique = Array(uniqueByID.values)
        var used = usedIDsByPool[pool, default: []]
        var candidates = unique.filter { !used.contains($0.id) }
        if candidates.isEmpty {
            used.removeAll()
            candidates = unique
        }
        if let lastID = lastSelectedIDByPool[pool], candidates.count > 1 {
            candidates.removeAll { $0.id == lastID }
        }
        let sorted = candidates.sorted { $0.id < $1.id }
        let selected = sorted[Int(Self.mix(seed ^ UInt64(sorted.count)) % UInt64(sorted.count))]
        used.insert(selected.id)
        usedIDsByPool[pool] = used
        lastSelectedIDByPool[pool] = selected.id
        return selected
    }

    /// A no-replacement weighted choice. Duplicate historical copies of an
    /// asset ID are collapsed so they cannot receive accidental extra weight.
    public mutating func chooseWeighted(
        from weightedAssets: [WeightedAsset], pool: String, seed: UInt64
    ) -> AssetRecord? {
        guard !weightedAssets.isEmpty else { return nil }
        let unique = weightedAssets.reduce(into: [String: WeightedAsset]()) { result, entry in
            if let existing = result[entry.asset.id], existing.weight >= entry.weight { return }
            result[entry.asset.id] = entry
        }
        var used = usedIDsByPool[pool, default: []]
        var candidates = unique.values.filter { !used.contains($0.asset.id) }
        if candidates.isEmpty {
            used.removeAll()
            candidates = Array(unique.values)
        }
        if let lastID = lastSelectedIDByPool[pool], candidates.count > 1 {
            candidates.removeAll { $0.asset.id == lastID }
        }
        candidates.sort { $0.asset.id < $1.asset.id }
        let totalWeight = candidates.reduce(0) { $0 + $1.weight }
        guard totalWeight > 0 else { return nil }
        var ticket = Int(Self.mix(seed ^ UInt64(candidates.count)) % UInt64(totalWeight))
        let selected = candidates.first { entry in
            if ticket < entry.weight { return true }
            ticket -= entry.weight
            return false
        } ?? candidates[candidates.count - 1]
        used.insert(selected.asset.id)
        usedIDsByPool[pool] = used
        lastSelectedIDByPool[pool] = selected.asset.id
        return selected.asset
    }

    public func lastSelectedID(in pool: String) -> String? {
        lastSelectedIDByPool[pool]
    }

    public static func mixedIndex(seed: UInt64, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return Int(mix(seed ^ UInt64(count)) % UInt64(count))
    }

    public mutating func resetCharacterMix() {
        characterDurationByKind.removeAll()
        requiresBasePoseAfterVariation = false
    }

    public mutating func recordCharacterAnimation(_ kind: CharacterAnimationKind, duration: TimeInterval) {
        characterDurationByKind[kind, default: 0] += max(0, duration)
        requiresBasePoseAfterVariation = kind != .basePose
    }

    public func characterRatio(for kind: CharacterAnimationKind) -> Double {
        let total = characterDurationByKind.values.reduce(0, +)
        return total > 0 ? characterDurationByKind[kind, default: 0] / total : 0
    }

    /// Apple balances elapsed animation time, not item counts. Variations are
    /// chosen from whichever target pools are currently underrepresented;
    /// after every AP or Moment, the next animation is unconditionally a BP.
    public func nextCharacterAnimationKind(
        available: Set<CharacterAnimationKind>, seed: UInt64
    ) -> CharacterAnimationKind? {
        guard !available.isEmpty else { return nil }
        if requiresBasePoseAfterVariation, available.contains(.basePose) { return .basePose }
        if characterDurationByKind.values.reduce(0, +) == 0, available.contains(.basePose) { return .basePose }

        let ordered = CharacterAnimationKind.allCases.filter(available.contains)
        let deficits = ordered.map { kind in
            max(0, Self.targetCharacterRatios[kind, default: 0] - characterRatio(for: kind))
        }
        let totalDeficit = deficits.reduce(0, +)
        let weights = totalDeficit > 0
            ? deficits
            : ordered.map { Self.targetCharacterRatios[$0, default: 0] }
        let totalWeight = weights.reduce(0, +)
        guard totalWeight > 0 else { return ordered.first }
        let unit = Double(Self.mix(seed) % 1_000_000) / 1_000_000
        let threshold = unit * totalWeight
        var accumulated = 0.0
        for (kind, weight) in zip(ordered, weights) {
            accumulated += weight
            if threshold < accumulated { return kind }
        }
        return ordered.last
    }

    /// Apple's visitor scheduler (IdleCharacterUI, tvOS 27.3). The
    /// scheduling bounds keep a 10 s edge at both ends, the start edge
    /// jittered by `startVariance`. The bounds are cut into `count` blocks
    /// laid end to end, each 10 s shorter than an even share (never under
    /// 10 s), and a visitor starts centred in its block as if it ran for the
    /// effective maximum duration: the block length, at most 45 s.
    public static func visitorSchedule(
        idleSceneDuration: TimeInterval, count: Int, startVariance: TimeInterval = 0,
        maximumVisitorDuration: TimeInterval = 45
    ) -> VisitorSchedule {
        let edge = AppleTiming.visitorEdgeBuffer
        let start = min(edge + startVariance, idleSceneDuration)
        let end = max(start, idleSceneDuration - edge)
        let length = end - start
        guard count > 0, length > 0 else {
            return VisitorSchedule(times: [], effectiveMaximumDuration: maximumVisitorDuration)
        }
        let block = max(length / Double(count) - 10, 10)
        let fitting = min(Int(length / block), count)
        let effectiveMaximum = (min(block, maximumVisitorDuration)).rounded(.down)
        let times = (0..<fitting).compactMap { index -> TimeInterval? in
            let blockStart = start + Double(index) * block
            let time = blockStart + (block - effectiveMaximum) / 2
            return time >= start && blockStart + block <= end + 1e-9 ? time : nil
        }
        return VisitorSchedule(times: times, effectiveMaximumDuration: effectiveMaximum)
    }

    /// Starts an IdleScene residency the way Apple sizes it: the session's
    /// first IdleScene lasts 240 s with 2–3 visitors, every later one 360 s
    /// with 3–4, each count drawn from a shuffle bag.
    public mutating func beginIdleSceneResidency(seed: UInt64) -> IdleSceneResidency {
        var timing = self.timing
        let first = timing.idleScenesBegun == 0
        let duration = first ? AppleTiming.firstIdleSceneDuration : AppleTiming.idleSceneDuration
        let count = Int(first
            ? timing.firstIdleSceneVisitorCount.next(seed: seed)
            : timing.visitorCount.next(seed: seed))
        let variance = timing.edgeBufferVariance.next(seed: seed ^ 0x45_44_47_45)
        let schedule = Self.visitorSchedule(
            idleSceneDuration: duration, count: count, startVariance: variance,
            maximumVisitorDuration: timing.maximumVisitorDuration
        )
        timing.idleScenesBegun += 1
        timing.effectiveMaximumVisitorDuration = schedule.effectiveMaximumDuration
        self.timing = timing
        return IdleSceneResidency(duration: duration, visitorTimes: schedule.times)
    }

    /// How long a base pose holds. Within the last 20 s of the IdleScene it
    /// fills what is left (at least the pool's shortest value), as Apple's
    /// final filler base pose does.
    public mutating func basePoseDuration(remainingIdleSceneTime remaining: TimeInterval?, seed: UInt64) -> TimeInterval {
        if let remaining, remaining <= AppleTiming.finalFillerBasePoseTimeThreshold {
            return max(remaining, timing.basePose.minimum)
        }
        return timing.basePose.next(seed: seed)
    }

    public mutating func additionalPoseDuration(seed: UInt64) -> TimeInterval {
        timing.additionalPose.next(seed: seed)
    }

    /// Only a phased moment (Intro/Loop/Outro) is stretched to a duration;
    /// any other moment plays once.
    public mutating func characterMomentDuration(seed: UInt64) -> TimeInterval {
        timing.characterMoment.next(seed: seed)
    }

    /// A visitor runs for its pool's next value (weather visitors have their
    /// own, longer pool), cut to the IdleScene's effective maximum.
    public mutating func visitorDuration(isWeather: Bool, seed: UInt64) -> TimeInterval {
        let value = isWeather ? timing.weatherVisitor.next(seed: seed) : timing.visitor.next(seed: seed)
        return min(timing.effectiveMaximumVisitorDuration, value)
    }

    /// Absent from snapshots of earlier versions.
    private var timingState: AppleTiming?
    private var timing: AppleTiming {
        get { timingState ?? AppleTiming() }
        set { timingState = newValue }
    }

    static func shuffled(_ values: [Double], seed: UInt64) -> [Double] {
        var result = values
        guard result.count > 1 else { return result }
        var state = seed
        for index in stride(from: result.count - 1, to: 0, by: -1) {
            state = mix(state &+ UInt64(index))
            result.swapAt(index, Int(state % UInt64(index + 1)))
        }
        return result
    }

    public mutating func recordTransitionPair(_ id: String) {
        recentTransitionPairIDs.removeAll { $0 == id }
        recentTransitionPairIDs.insert(id, at: 0)
        recentTransitionPairIDs = Array(recentTransitionPairIDs.prefix(3))
    }

    public func loopCount(seed: UInt64) -> Int {
        5 + Int(Self.mix(seed) % 6)
    }

    private static func mix(_ value: UInt64) -> UInt64 {
        var x = value &+ 0x9e3779b97f4a7c15
        x = (x ^ (x >> 30)) &* 0xbf58476d1ce4e5b9
        x = (x ^ (x >> 27)) &* 0x94d049bb133111eb
        return x ^ (x >> 31)
    }
}

/// Apple's DurationPool (IdleCharacterCore): shuffle bags drawn in turn.
/// Each bag gives its values without replacement and is reshuffled once
/// empty, and the bags alternate, so a short draw is followed by a long one.
public struct DurationPool: Codable, Sendable, Equatable {
    public static let fallbackDuration: TimeInterval = 35
    public let pools: [[Double]]
    private var bags: [[Double]]
    private var poolIndex = 0

    public init(_ pools: [[Double]]) {
        self.pools = pools.filter { !$0.isEmpty }
        bags = self.pools.map { _ in [] }
    }

    private enum CodingKeys: String, CodingKey {
        case pools, bags, poolIndex
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedPools = try container.decode([[Double]].self, forKey: .pools).filter { !$0.isEmpty }
        self.pools = decodedPools
        let decodedBags = try container.decodeIfPresent([[Double]].self, forKey: .bags) ?? []
        if decodedBags.count == decodedPools.count {
            self.bags = decodedBags
        } else {
            self.bags = decodedPools.map { _ in [] }
        }
        let decodedIndex = try container.decodeIfPresent(Int.self, forKey: .poolIndex) ?? 0
        self.poolIndex = decodedPools.isEmpty ? 0 : ((decodedIndex % decodedPools.count) + decodedPools.count) % decodedPools.count
    }

    public var minimum: Double { pools.joined().min() ?? Self.fallbackDuration }
    public var maximum: Double { pools.joined().max() ?? Self.fallbackDuration }

    public mutating func next(seed: UInt64) -> Double {
        guard !pools.isEmpty else { return Self.fallbackDuration }
        let index = ((poolIndex % pools.count) + pools.count) % pools.count
        poolIndex = (index + 1) % pools.count
        if bags.count != pools.count { bags = pools.map { _ in [] } }
        if bags[index].isEmpty { bags[index] = PlaybackSessionState.shuffled(pools[index], seed: seed) }
        return bags[index].removeLast()
    }
}

/// The defaults of Apple's ICCoreUserDefaults (tvOS 27.3) that size an
/// IdleScene and its animations, with the session's draws from them.
public struct AppleTiming: Codable, Sendable, Equatable {
    public static let idleSceneDuration: TimeInterval = 360
    public static let firstIdleSceneDuration: TimeInterval = 240
    public static let finalFillerBasePoseTimeThreshold: TimeInterval = 20
    public static let visitorEdgeBuffer: TimeInterval = 10

    public var basePose = DurationPool([[12, 18, 22, 22, 26], [26, 26, 30, 30, 32]])
    public var additionalPose = DurationPool([[12, 13], [14, 15, 16, 17]])
    public var characterMoment = DurationPool([[13, 14, 15, 16], [17, 18, 20, 21]])
    public var visitor = DurationPool([[18, 18, 22], [28, 28, 32, 32]])
    public var weatherVisitor = DurationPool([[35, 35, 40], [40, 45, 45, 45]])
    public var visitorCount = DurationPool([[3, 3, 3, 4, 4]])
    public var firstIdleSceneVisitorCount = DurationPool([[2, 2, 2, 3]])
    public var edgeBufferVariance = DurationPool([[0, 0, 5, 5, 7, 7, 10]])
    public var idleScenesBegun = 0
    public var effectiveMaximumVisitorDuration: TimeInterval = 45

    public init() {}

    public var maximumVisitorDuration: TimeInterval { max(visitor.maximum, weatherVisitor.maximum) }
}

public struct VisitorSchedule: Sendable, Equatable {
    public let times: [TimeInterval]
    public let effectiveMaximumDuration: TimeInterval
}

public struct IdleSceneResidency: Sendable, Equatable {
    public let duration: TimeInterval
    public let visitorTimes: [TimeInterval]
}

public struct PlaybackGraph: Sendable {
    private struct PosePair: Hashable, Sendable {
        let start: String
        let end: String
    }

    public let assetsByID: [String: AssetRecord]
    private let poseTransitionsByPair: [PosePair: AssetRecord]
    private let reactionEnterByPose: [String: AssetRecord]
    private let reactionExitByPose: [String: AssetRecord]

    public init(assets: [AssetRecord]) {
        // Apple keeps historical copies of a few active scenes in multiple
        // bundles with the same asset ID. State-machine references only need
        // one record, so merge deterministically instead of trapping during
        // saver initialization. Newer bundle names sort after older ones.
        let byID = assets.sorted {
            (($0.bundle ?? ""), $0.assetPath) < (($1.bundle ?? ""), $1.assetPath)
        }.reduce(into: [String: AssetRecord]()) { result, asset in
            result[asset.id] = asset
        }
        self.assetsByID = byID

        // Pre-index pose/reaction transitions once in sorted ID order so
        // character-graph queries run in O(1) instead of sorting the entire
        // index on every candidate check on the main thread.
        var transitions: [PosePair: AssetRecord] = [:]
        var enters: [String: AssetRecord] = [:]
        var exits: [String: AssetRecord] = [:]
        for asset in byID.values.sorted(by: { $0.id < $1.id }) {
            if asset.kind == "characterPoseTransition",
               let start = asset.startCharacterBasePoseID,
               let end = asset.endCharacterBasePoseID {
                let key = PosePair(start: start, end: end)
                if transitions[key] == nil { transitions[key] = asset }
            } else if asset.kind == "characterReactionTransitionPose", let phase = asset.phase {
                if phase.kind == "enter", let start = phase.startCharacterPoseID, enters[start] == nil {
                    enters[start] = asset
                } else if phase.kind == "exit", let end = phase.endCharacterPoseID, exits[end] == nil {
                    exits[end] = asset
                }
            }
        }
        self.poseTransitionsByPair = transitions
        self.reactionEnterByPose = enters
        self.reactionExitByPose = exits
    }

    public func actions(startingAt poseID: String, among assets: [AssetRecord]) -> [AssetRecord] {
        assets.filter {
            ($0.kind == "characterAdditionalPose" || $0.kind == "characterMoment")
                && $0.startCharacterBasePoseID == poseID
        }
    }

    /// Apple asset prefixes identify authoring batches, not isolated scene
    /// families. Idle-scene exclusion lists intentionally reference AP/CM
    /// assets from other prefixes, so the pool is global and is narrowed only
    /// by explicit metadata relationships.
    public func characterActions(
        ofKind kind: String, for idleScene: AssetRecord, among assets: [AssetRecord]
    ) -> [AssetRecord] {
        let exclusions: Set<String>
        switch kind {
        case "characterAdditionalPose":
            exclusions = Set(idleScene.idleScene?.exclusions?.excludedCharacterAdditionalPoses ?? [])
        case "characterMoment":
            exclusions = Set(idleScene.idleScene?.exclusions?.excludedCharacterMoments ?? [])
        default:
            return []
        }
        return assets.filter { asset in
            guard asset.kind == kind, !exclusions.contains(asset.id) else { return false }
            guard let parents = asset.parentIdleSceneIDs, !parents.isEmpty else { return true }
            return parents.contains(idleScene.id)
        }
    }

    /// Visitors use the same global-pool rule. Cross-prefix visitor IDs in
    /// `excludedVisitors` are direct authored evidence for this behavior.
    public func visitors(for idleScene: AssetRecord, among assets: [AssetRecord]) -> [AssetRecord] {
        let excluded = Set(idleScene.idleScene?.exclusions?.excludedVisitors ?? [])
        return assets.filter { $0.kind == "idleSceneVisitor" && !excluded.contains($0.id) }
    }

    public func poseTransition(from startID: String, to endID: String) -> AssetRecord? {
        poseTransitionsByPair[PosePair(start: startID, end: endID)]
    }

    public func animationQueue(currentPoseID: String, target: AssetRecord) -> [AssetRecord]? {
        guard target.kind == "characterAdditionalPose" || target.kind == "characterMoment",
              let start = target.startCharacterBasePoseID else { return nil }
        if start == currentPoseID { return [target] }
        guard let transition = poseTransition(from: currentPoseID, to: start) else { return nil }
        return [transition, target]
    }

    /// A fully resolved character action. The final base pose is part of the
    /// queue so callers can build one uninterrupted media timeline instead of
    /// selecting or mounting it after the action has already ended.
    public func actionSequence(currentPoseID: String, target: AssetRecord) -> CharacterPlaybackSequence? {
        guard target.kind == "characterAdditionalPose" || target.kind == "characterMoment",
              let start = target.startCharacterBasePoseID,
              let end = target.endCharacterBasePoseID,
              let basePose = assetsByID[end], basePose.kind == "characterBasePose" else { return nil }
        var assets: [AssetRecord] = []
        if start != currentPoseID {
            guard let bridge = poseTransition(from: currentPoseID, to: start) else { return nil }
            assets.append(bridge)
        }
        assets.append(target)
        assets.append(basePose)
        return CharacterPlaybackSequence(startPoseID: currentPoseID, endPoseID: end, assets: assets)
    }

    /// ST Hide finishes in the shared reaction pose. The authored RPH exit
    /// and target BP are inseparable when entering an IdleScene.
    public func idleEntrySequence(to targetPoseID: String) -> CharacterPlaybackSequence? {
        guard let exit = reactionExit(to: targetPoseID),
              let basePose = assetsByID[targetPoseID], basePose.kind == "characterBasePose" else { return nil }
        return CharacterPlaybackSequence(startPoseID: "RPH", endPoseID: targetPoseID,
                                         assets: [exit, basePose])
    }

    /// Before ST Reveal, the current BP must enter the shared reaction pose.
    public func idleExitSequence(from currentPoseID: String) -> CharacterPlaybackSequence? {
        guard let enter = reactionEnter(from: currentPoseID) else { return nil }
        return CharacterPlaybackSequence(startPoseID: currentPoseID, endPoseID: "RPH", assets: [enter])
    }

    public func reactionQueue(from startID: String, to endID: String) -> [AssetRecord]? {
        guard let enter = reactionEnter(from: startID), let exit = reactionExit(to: endID) else { return nil }
        return [enter, exit]
    }

    public func reactionEnter(from poseID: String) -> AssetRecord? {
        reactionEnterByPose[poseID]
    }

    public func reactionExit(to poseID: String) -> AssetRecord? {
        reactionExitByPose[poseID]
    }

    public func phaseSprites(in asset: AssetRecord, phase: String) -> [SpriteRecord] {
        asset.sprites.filter { sprite in
            if let explicit = sprite.phase { return explicit.caseInsensitiveCompare(phase) == .orderedSame }
            let path = sprite.contentPath ?? sprite.metadataPath ?? ""
            return path.localizedCaseInsensitiveContains(phase)
        }
    }

    public func transitionCandidates(for activeScene: AssetRecord) -> [SceneTransitionSelection] {
        let categories = (activeScene.transitionCategoryIDs ?? []).compactMap { assetsByID[$0] }
        return categories.flatMap { categoryAsset -> [SceneTransitionSelection] in
            guard let category = categoryAsset.transitionCategory else { return [] }
            return category.sceneTransitionPairIDs.compactMap { pairID in
                guard let pairAsset = assetsByID[pairID], let pair = pairAsset.transitionPair else { return nil }
                return SceneTransitionSelection(
                    categoryID: categoryAsset.id,
                    pairID: pairID,
                    hideParametersID: pair.hideParametersID,
                    revealParametersID: pair.revealParametersID,
                    hideCharacterPoseIDs: category.hideCharacterPoseIDs,
                    revealCharacterPoseIDs: category.revealCharacterPoseIDs,
                    preventsIdleSceneChange: category.preventsIdleSceneChange
                )
            }
        }
    }

    /// The ActiveScenes that can be entered and left through a wipe now.
    /// A scene whose wipes are all ruled out (the RealWorld wipes exclude
    /// late night) would otherwise cut straight to and from the IdleScene.
    /// When no scene has one, every scene stays a candidate.
    public func activeScenesWithTransition(
        _ activeScenes: [AssetRecord], context: SelectionContext,
        isPlayable: (SceneTransitionSelection) -> Bool = { _ in true }
    ) -> [AssetRecord] {
        let scorer = RelevancyScorer()
        var pairRelevantCache: [String: Bool] = [:]
        var playableCache: [String: Bool] = [:]
        let reachable = activeScenes.filter { active in
            transitionCandidates(for: active).contains { candidate in
                let relevant: Bool
                if let known = pairRelevantCache[candidate.pairID] {
                    relevant = known
                } else {
                    let verdict = assetsByID[candidate.pairID]
                        .map { scorer.relevanceScore($0, context: context) != nil } ?? false
                    pairRelevantCache[candidate.pairID] = verdict
                    relevant = verdict
                }
                guard relevant else { return false }
                let key = candidate.categoryID + "|" + candidate.pairID
                if let known = playableCache[key] { return known }
                let playable = isPlayable(candidate)
                playableCache[key] = playable
                return playable
            }
        }
        return reachable.isEmpty ? activeScenes : reachable
    }
}

public struct CharacterPlaybackSequence: Codable, Sendable {
    public let startPoseID: String
    public let endPoseID: String
    public let assets: [AssetRecord]

    public init(startPoseID: String, endPoseID: String, assets: [AssetRecord]) {
        self.startPoseID = startPoseID
        self.endPoseID = endPoseID
        self.assets = assets
    }
}

public struct SceneTransitionSelection: Codable, Sendable, Equatable {
    public let categoryID: String
    public let pairID: String
    public let hideParametersID: String?
    public let revealParametersID: String?
    public let hideCharacterPoseIDs: [String]
    public let revealCharacterPoseIDs: [String]
    public let preventsIdleSceneChange: Bool

    /// The authored pair records include several contextual variants of the
    /// same wipe (for example ClockWipe with weather/time exclusions). Treat
    /// the actual Hide/Reveal parameter pair as the visual family so runtime
    /// recency rotates real artwork instead of merely rotating metadata IDs.
    public var parameterFamilyID: String {
        (hideParametersID ?? "none") + "|" + (revealParametersID ?? "none")
    }
}

/// One clip pass of a character timeline that plays as a single item.
public enum PhasedPieceRole: Sendable, Equatable {
    /// Authored once; the timeline cannot stop before it.
    case authored
    /// A base-pose pass. Snoopy is at rest, so the timeline may stop here.
    case rest
    /// A further pass of an action's Loop; that action's Outro may take its place.
    case repeatedLoop(assetID: String)
}

public enum PhasedTimeline {
    /// How many passes of a Loop make an Intro, the Loop and an Outro last
    /// about `duration`, as Apple stretches a phased animation to the length
    /// its duration pool gave. At least one pass.
    public static func loopCount(
        toFill duration: TimeInterval, intro: TimeInterval, loop: TimeInterval, outro: TimeInterval
    ) -> Int {
        guard loop.isFinite, loop > 0, duration.isFinite, intro.isFinite, outro.isFinite else { return 1 }
        let raw = ((duration - intro - outro) / loop).rounded()
        guard raw.isFinite, raw >= 1 else { return 1 }
        return Int(min(raw, Double(Int.max / 2)))
    }

    /// Where a playing timeline may stop ahead of its authored length: in
    /// front of the first droppable piece that starts at or after `time`.
    /// `outroAssetID` names the action whose Outro must still follow. Nil
    /// lets the timeline run to its end.
    public static func earlyEnd(
        roles: [PhasedPieceRole], ends: [TimeInterval], notBefore time: TimeInterval
    ) -> (pieceCount: Int, outroAssetID: String?)? {
        guard roles.count == ends.count else { return nil }
        for index in roles.indices.dropFirst() where ends[index - 1] >= time {
            switch roles[index] {
            case .authored: continue
            case .rest:
                if roles[index...].allSatisfy({ $0 == .rest }) { return (index, nil) }
            case .repeatedLoop(let assetID): return (index, assetID)
            }
        }
        return nil
    }
}
