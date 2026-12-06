import Foundation

/// Shared runtime policy for contextual weighting and long-term variety.
///
/// Context still makes matching material more likely, but a contextual clip
/// cannot keep winning merely because a new screen-saver host starts with an
/// empty session bag. Persisted play counts softly reduce historically
/// overrepresented items, while a longer per-pool cooldown prevents quick
/// repeats across separate screen-saver sessions.
public struct SelectionPolicy: Sendable {
    public init() {}

    public func weightedAssets(
        from assets: [AssetRecord],
        context: SelectionContext,
        memory: SelectionMemory,
        pool: String
    ) -> [WeightedAsset] {
        let scorer = RelevancyScorer()
        let uniqueAssets = assets.reduce(into: [String: AssetRecord]()) { result, asset in
            result[asset.id] = asset
        }
        var candidates = uniqueAssets.values.compactMap { asset -> (AssetRecord, Int)? in
            guard let relevance = scorer.relevanceScore(asset, context: context) else { return nil }
            return (asset, relevanceWeight(for: relevance))
        }
        if candidates.isEmpty {
            candidates = uniqueAssets.values.filter { !$0.hasConditions }.map { ($0, 1) }
        }
        let minimumPlayCount = candidates.map {
            memory.playCount(for: $0.0.id, in: pool)
        }.min() ?? 0
        return candidates.map { asset, weight in
            WeightedAsset(
                asset: asset,
                weight: historyAdjustedWeight(
                    weight,
                    playCount: memory.playCount(for: asset.id, in: pool),
                    minimumPlayCount: minimumPlayCount
                )
            )
        }
    }

    /// Authored calendar/hourly matches should feel like occasional inserts,
    /// not a replacement for the ordinary scene pool. These weights preserve
    /// the priority order while avoiding the old 8:1 startup bias.
    public func relevanceWeight(for relevance: Int) -> Int {
        switch relevance {
        case 65...: return 4
        case 25...: return 3
        case 1...: return 2
        default: return 1
        }
    }

    /// Primary visual pools retain enough history to span multiple short
    /// previews. Small pools always leave at least one item outside the
    /// cooldown so selection cannot deadlock.
    public func recentLimit(for pool: String, candidateCount: Int) -> Int {
        guard candidateCount > 1 else { return 1 }
        let desired: Int
        switch pool {
        case "activeVideos", "idleScenes": desired = 12
        case "characterActions", "visitors": desired = 10
        case "palettes": desired = 8
        case "basePoses": desired = 3
        default: desired = 5
        }
        return min(desired, candidateCount - 1)
    }

    /// Apply an inverse-square-root history correction. It is deliberately
    /// soft: contextual assets retain a boost, but the correction converges
    /// when their observed count has already grown much faster than peers.
    public func historyAdjustedWeight(
        _ relevanceWeight: Int,
        playCount: Int,
        minimumPlayCount: Int
    ) -> Int {
        let historyFactor = sqrt(
            Double(max(0, minimumPlayCount) + 1) / Double(max(0, playCount) + 1)
        )
        return max(1, Int((Double(max(1, relevanceWeight)) * historyFactor * 100).rounded()))
    }
}

/// One still scene of the wallpaper's power saving mode: an IdleScene with
/// its palette and the character resting in a base pose.
public struct StillSceneChoice: Codable, Sendable, Equatable {
    public let idleSceneID: String
    public let paletteID: String?
    public let basePoseID: String

    public init(idleSceneID: String, paletteID: String?, basePoseID: String) {
        self.idleSceneID = idleSceneID
        self.paletteID = paletteID
        self.basePoseID = basePoseID
    }
}

/// Still scenes change at wall-clock boundaries and are chosen from the slot
/// number alone, so every display of a host shows the same scene and changes
/// it at the same moment without coordinating.
public enum StillScenePlanner {
    public static let interval: TimeInterval = 300

    public static func slot(at date: Date, interval: TimeInterval = interval) -> Int64 {
        Int64((date.timeIntervalSince1970 / interval).rounded(.down))
    }

    public static func start(of slot: Int64, interval: TimeInterval = interval) -> Date {
        Date(timeIntervalSince1970: TimeInterval(slot) * interval)
    }

    /// The slot boundary at which the still scene next changes. Entering
    /// power saving keeps the room on screen for at least `minimumDelay`:
    /// a boundary only seconds away would swap it right after the switch.
    /// Displays that enter together still change together.
    public static func nextChange(after date: Date, interval: TimeInterval = interval,
                                  minimumDelay: TimeInterval = 0) -> Date {
        var next = start(of: slot(at: date, interval: interval) + 1, interval: interval)
        while next.timeIntervalSince(date) < minimumDelay { next = next.addingTimeInterval(interval) }
        return next
    }

    /// `salt` is zero for displays that show one scene together; a display
    /// playing on its own passes its own value. The room differs from
    /// `avoiding`, the one on screen, whenever there is a choice; displays
    /// that disagree on it still agree whenever neither is the slot's pick.
    public static func choice(
        slot: Int64, salt: UInt64, avoiding: String? = nil,
        idleScenes: [WeightedAsset],
        palettes: (AssetRecord) -> [WeightedAsset],
        basePoses: [WeightedAsset]
    ) -> StillSceneChoice? {
        let scenes = sorted(idleScenes)
        guard var index = pick(scenes, seed: seed(slot, salt, 1)) else { return nil }
        if scenes.count > 1, scenes[index].asset.id == avoiding {
            index = (index + 1) % scenes.count
        }
        let idle = scenes[index].asset
        let paletteChoices = sorted(palettes(idle))
        let poses = sorted(basePoses)
        guard let pose = pick(poses, seed: seed(slot, salt, 3)) else { return nil }
        return StillSceneChoice(
            idleSceneID: idle.id,
            paletteID: pick(paletteChoices, seed: seed(slot, salt, 2)).map { paletteChoices[$0].asset.id },
            basePoseID: poses[pose].asset.id
        )
    }

    private static func sorted(_ assets: [WeightedAsset]) -> [WeightedAsset] {
        assets.reduce(into: [String: WeightedAsset]()) { result, entry in
            if let existing = result[entry.asset.id], existing.weight >= entry.weight { return }
            result[entry.asset.id] = entry
        }.values.sorted { $0.asset.id < $1.asset.id }
    }

    private static func pick(_ assets: [WeightedAsset], seed: UInt64) -> Int? {
        let total = assets.reduce(0) { $0 + $1.weight }
        guard total > 0 else { return nil }
        var ticket = Int(mix(seed) % UInt64(total))
        for (index, entry) in assets.enumerated() {
            if ticket < entry.weight { return index }
            ticket -= entry.weight
        }
        return assets.count - 1
    }

    private static func seed(_ slot: Int64, _ salt: UInt64, _ stream: UInt64) -> UInt64 {
        UInt64(bitPattern: slot) &* 0x9E37_79B9_7F4A_7C15 ^ salt ^ (stream &* 0xD1B5_4A32_D192_ED03)
    }

    /// SplitMix64 finalizer.
    private static func mix(_ value: UInt64) -> UInt64 {
        var z = value &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
