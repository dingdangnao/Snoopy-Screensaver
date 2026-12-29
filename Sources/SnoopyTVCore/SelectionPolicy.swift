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
        let lookup = RelevancyScorer.ContextLookup(context)
        let uniqueAssets = assets.reduce(into: [String: AssetRecord]()) { result, asset in
            result[asset.id] = asset
        }
        var candidates = uniqueAssets.values.compactMap { asset -> (AssetRecord, Int)? in
            guard let relevance = scorer.relevanceScore(asset, lookup: lookup) else { return nil }
            return (asset, relevanceWeight(for: relevance))
        }
        if candidates.isEmpty {
            candidates = uniqueAssets.values
                .filter { $0.integrity?.valid != false && !$0.hasConditions }
                .map { ($0, 1) }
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

/// The kinds of item tvOS's RelevancyEngine scores (IdleCharacterCore's
/// RelevancyItemCategory). Group recency applies to all but wipes and
/// palettes.
public enum RelevancyCategory: String, Sendable, CaseIterable {
    case activeScene, idleScene, sceneTransition, scenePalette
    case sceneVisitor, sceneFullscreenEffectVisitor, characterAnimation

    public init?(asset: AssetRecord) {
        switch asset.kind {
        case "activeScene": self = .activeScene
        case "idleScene": self = .idleScene
        case "sceneTransitionPair": self = .sceneTransition
        case "scenePalette": self = .scenePalette
        case "idleSceneVisitor":
            self = asset.visitor?.isFullscreenEffect == true ? .sceneFullscreenEffectVisitor : .sceneVisitor
        case "characterMoment", "characterAdditionalPose": self = .characterAnimation
        default: return nil
        }
    }

    public var groupRecencyEnabled: Bool { self != .sceneTransition && self != .scenePalette }
}

/// The relevancy boosters' product for one asset, and whether a special
/// day made it relevant (which selects the special-day frecency parameters).
public struct RelevancyBoost: Sendable, Equatable {
    public let factor: Double
    public let matchesSpecialDay: Bool
}

/// The booster values of tvOS 27.3 (IdleCharacterUI's RelevancyBoostValue
/// constants and the ICCoreUserDefaults they default to).
public enum RelevancyBoosts {
    public static let weatherNew = 1.8
    public static let weatherOld = 1.0
    public static let hourlyEvent = 1.8
    public static let specialDay = 2.0
    public static let season = 1.0
    public static let holidaySeasonIdleScene = 1.8
    public static let holidaySeasonActiveScene = 1.2
    public static let holidaySeasonAnimation = 1.5
    public static let dependenciesFulfilled = 2.0

    /// IdleCharacterCore's RelevancyCalendarEventCategory.
    public enum CalendarEventCategory: Equatable, Sendable {
        case holiday, holidaySeason, heliacalEvent, season, peanutsDay, specialEvents, sportsSeason, anyDay

        public init(event: String) {
            switch event {
            case "spring", "summer", "fall", "winter", "tropicalWet", "tropicalDry", "arcticDay", "arcticNight",
                 "christmasMonth", "halloweenWeek":
                self = .season
            case "halloweenSeason", "thanksgivingSeason", "christmasSeason": self = .holidaySeason
            case "startOfSpring", "startOfSummer", "startOfFall", "startOfWinter": self = .heliacalEvent
            case "anyDay": self = .anyDay
            default:
                if event.hasPrefix("peanuts") { self = .peanutsDay }
                else if event.hasSuffix("Season") { self = .sportsSeason }
                else { self = .holiday }
            }
        }
    }

    /// CalendarBooster: a holiday, a solstice or equinox, or a Peanuts day
    /// is a special day; a season (whose bounds both default to 1), a
    /// sports season outside its peak days and `anyDay` only filter; a
    /// holiday season boosts by the item's category. Apple resolves the peak
    /// days of a sports season from league schedules, which we do not have.
    static func calendar(_ event: String, category: RelevancyCategory) -> Double {
        switch CalendarEventCategory(event: event) {
        case .holiday, .heliacalEvent, .peanutsDay, .specialEvents: return specialDay
        case .season, .sportsSeason, .anyDay: return season
        case .holidaySeason:
            switch category {
            case .activeScene: return holidaySeasonActiveScene
            case .characterAnimation: return holidaySeasonAnimation
            default: return holidaySeasonIdleScene
            }
        }
    }
}

/// tvOS's FrecencyBooster.Parameters (IdleCharacterUI, tvOS 27.3).
public struct FrecencyParameters: Sendable, Equatable {
    public let maxFrequencyCount: Int
    public let groupRecencyInterval: TimeInterval
    public let globalGroupRecencyInterval: TimeInterval
    public let maxRecencyInterval: TimeInterval
    public let maxFrequencyInterval: TimeInterval
    public let deboost: Double

    public static let standard = FrecencyParameters(
        maxFrequencyCount: 3, groupRecencyInterval: 1800, globalGroupRecencyInterval: 900,
        maxRecencyInterval: 7200, maxFrequencyInterval: 7200, deboost: 0.001
    )
    /// Items with a calendar tag other than a season come back after half
    /// an hour rather than two.
    public static let specialDay = FrecencyParameters(
        maxFrequencyCount: 3, groupRecencyInterval: 900, globalGroupRecencyInterval: 900,
        maxRecencyInterval: 1800, maxFrequencyInterval: 1800, deboost: 0.001
    )
    /// Full-screen weather visitors come back after twelve minutes.
    public static let fullscreenEffect = FrecencyParameters(
        maxFrequencyCount: 3, groupRecencyInterval: 480, globalGroupRecencyInterval: 900,
        maxRecencyInterval: 720, maxFrequencyInterval: 720, deboost: 0.001
    )
}

/// tvOS's FrecencyBooster. An item's score is multiplied by zero when its
/// pool played it last; otherwise by the mean of a recency factor, which
/// climbs linearly from `deboost` back to one over `maxRecencyInterval`,
/// and a frequency factor, which falls towards `deboost` as the plays inside
/// `maxFrequencyInterval` approach `maxFrequencyCount`; and by `deboost`
/// when an item of its group was seen recently.
public enum Frecency {
    public static let maxRecencyInterval: TimeInterval = FrecencyParameters.standard.maxRecencyInterval
    public static let maxFrequencyInterval: TimeInterval = FrecencyParameters.standard.maxFrequencyInterval
    public static let maxFrequencyCount = FrecencyParameters.standard.maxFrequencyCount
    public static let deboost = FrecencyParameters.standard.deboost

    public static func factor(
        for id: String, in pool: String, memory: SelectionMemory, now: Date,
        parameters: FrecencyParameters = .standard
    ) -> Double {
        if memory.lastSelectedID(in: pool) == id { return 0 }
        let ages = memory.playTimes(for: id, in: pool).map { now.timeIntervalSince($0) }.filter { $0 >= 0 }
        var factors: [Double] = []
        if let age = ages.min(), age < parameters.maxRecencyInterval {
            factors.append(lerp(parameters.deboost, 1, age / parameters.maxRecencyInterval))
        }
        let count = ages.filter { $0 < parameters.maxFrequencyInterval }.count
        if count > 0 {
            let progress = Double(min(count, parameters.maxFrequencyCount)) / Double(parameters.maxFrequencyCount)
            factors.append(lerp(1, parameters.deboost, progress))
        }
        return factors.isEmpty ? 1 : factors.reduce(0, +) / Double(factors.count)
    }

    /// `deboost` when one of `tags` was seen in `category` within
    /// `groupRecencyInterval`, or in any category within
    /// `globalGroupRecencyInterval`; one otherwise.
    public static func groupFactor(
        tags: Set<String>, category: RelevancyCategory, memory: SelectionMemory, now: Date,
        parameters: FrecencyParameters = .standard
    ) -> Double {
        guard category.groupRecencyEnabled else { return 1 }
        for tag in tags {
            if let seen = memory.groupSeen[groupKey(tag, category: category)] {
                let age = now.timeIntervalSince(seen)
                if age >= -60, age < parameters.groupRecencyInterval {
                    return parameters.deboost
                }
            }
            // Holiday and weather themes are meant to carry across a movie,
            // its room, and in-room actions/visitors. Keep per-category
            // cooldowns so consecutive movies or rooms still space out,
            // without letting in-room animations starve matching movies or
            // letting a movie suppress its matching room.
            if skipsGlobalGroupRecency(for: tag, category: category) { continue }
            if let seen = memory.groupSeen[groupKey(tag, category: nil)] {
                let age = now.timeIntervalSince(seen)
                if age >= -60, age < parameters.globalGroupRecencyInterval {
                    return parameters.deboost
                }
            }
        }
        return 1
    }

    static func skipsGlobalGroupRecency(for tag: String, category: RelevancyCategory) -> Bool {
        guard category == .idleScene || category == .activeScene else { return false }
        return tag.hasPrefix("calendar:") || tag.hasPrefix("weather:")
    }

    public static func groupKey(_ tag: String, category: RelevancyCategory?) -> String {
        "\(category?.rawValue ?? "global")|\(tag)"
    }

    private static func lerp(_ from: Double, _ to: Double, _ progress: Double) -> Double {
        from + (to - from) * min(1, max(0, progress))
    }
}

/// How tvOS's RelevancyEngine picks an item (IdleCharacterUI, tvOS 27.3):
/// every candidate is scored as the product of the relevancy boosters and
/// the FrecencyBooster, and the best score wins, a tie by chance. When no
/// candidate is eligible, a generic one is picked by chance. Character
/// animations need a score of at least `minimumAnimationScore`; the
/// character keeps its base pose otherwise.
public enum RelevancyEngine {
    public static let minimumAnimationScore = 0.05

    /// The Jan 1 variant reuses the countdown movie and its soundtrack.
    /// Share playback history across midnight, but keep the authored ID for
    /// file lookup, audio and transition selection.
    private static func historyID(_ asset: AssetRecord) -> String {
        if asset.id == "104_AS053_A1", asset.sprites.first?.assetBaseName == "104_AS053" {
            return "104_AS053"
        }
        return asset.id
    }

    public static func score(
        _ asset: AssetRecord, pool: String, context: SelectionContext, memory: SelectionMemory,
        yesterdaysWeather: Set<String>?
    ) -> Double? {
        score(asset, pool: pool, lookup: RelevancyScorer.ContextLookup(context),
              memory: memory, yesterdaysWeather: yesterdaysWeather)
    }

    private static func score(
        _ asset: AssetRecord, pool: String, lookup: RelevancyScorer.ContextLookup,
        memory: SelectionMemory, yesterdaysWeather: Set<String>?
    ) -> Double? {
        let context = lookup.context
        let scorer = RelevancyScorer()
        guard let category = RelevancyCategory(asset: asset) else {
            return scorer.relevanceScore(asset, lookup: lookup).map { _ in
                Frecency.factor(for: asset.id, in: pool, memory: memory, now: context.date)
            }
        }
        guard let evaluation = scorer.evaluate(
            asset, category: category, lookup: lookup, yesterdaysWeather: yesterdaysWeather
        ) else { return nil }
        let parameters = Self.parameters(for: category, calendarTags: evaluation.calendarTags)
        // The brief countdown window can otherwise be entirely consumed by
        // the cooldown from a preceding New Year's Eve scene.
        let countdown = context.hourlyEvents.contains("beforeMidnight")
            && evaluation.calendarTags.contains("newYearsEve") && evaluation.groupTags.contains("hourlyEvent:midnight")
        return evaluation.boost.factor
            * Frecency.factor(for: historyID(asset), in: pool, memory: memory, now: context.date, parameters: parameters)
            * Frecency.groupFactor(
                tags: countdown ? ["hourlyEvent:midnight"] : evaluation.groupTags, category: category, memory: memory,
                now: context.date, parameters: parameters
            )
    }

    /// `randomIndex(n)` returns a number below n.
    public static func choose(
        from assets: [AssetRecord], pool: String, context: SelectionContext, memory: SelectionMemory,
        yesterdaysWeather: Set<String>?, minimumScore: Double = 0, randomIndex: (Int) -> Int
    ) -> AssetRecord? {
        var seen = Set<String>()
        let unique = assets.filter { seen.insert($0.id).inserted }.sorted { $0.id < $1.id }
        let lookup = RelevancyScorer.ContextLookup(context)
        let scored = unique.compactMap { asset in
            score(asset, pool: pool, lookup: lookup, memory: memory, yesterdaysWeather: yesterdaysWeather)
                .map { (asset: asset, score: $0) }
        }
        guard !scored.isEmpty else {
            // When minimumScore > 0 (character animations), an empty eligible
            // set means stay in base pose rather than reviving an excluded item.
            guard minimumScore <= 0 else { return nil }
            let generic = unique.filter { $0.integrity?.valid != false && !$0.hasConditions }
            return generic.isEmpty ? nil : generic[index(randomIndex(generic.count), count: generic.count)]
        }
        let best = scored.map(\.score).max() ?? 0
        if minimumScore > 0, best < minimumScore { return nil }
        let winners = best > 0 ? scored.filter { $0.score >= best * (1 - 1e-9) } : scored
        return winners[index(randomIndex(winners.count), count: winners.count)].asset
    }

    /// Records a pick for the FrecencyBooster: its time in `pool`, and its
    /// group tags in its category and globally. When `context` is supplied,
    /// only tags that actually matched `context` are recorded.
    public static func record(
        _ asset: AssetRecord, pool: String, at date: Date, memory: inout SelectionMemory,
        recentLimit: Int, context: SelectionContext? = nil
    ) {
        let id = historyID(asset)
        memory.record(id, in: pool, recentLimit: recentLimit)
        memory.recordPlayTime(id, in: pool, at: date)
        guard let category = RelevancyCategory(asset: asset), category.groupRecencyEnabled else { return }
        let scorer = RelevancyScorer()
        let tags = context.map { scorer.groupTags(asset, matching: $0) } ?? scorer.groupTags(asset)
        let keys = tags.flatMap { tag -> [String] in
            let local = Frecency.groupKey(tag, category: category)
            if Frecency.skipsGlobalGroupRecency(for: tag, category: category) { return [local] }
            return [local, Frecency.groupKey(tag, category: nil)]
        }
        memory.recordGroupSeen(keys, at: date, keepingFor: FrecencyParameters.standard.groupRecencyInterval)
    }

    /// FrecencyBooster.Parameters.resolved: full-screen effects have their
    /// own; an item with a calendar tag that is not a season gets the
    /// special-day ones, whether or not the tag matches today.
    static func parameters(for category: RelevancyCategory, calendarTags: Set<String>) -> FrecencyParameters {
        if category == .sceneFullscreenEffectVisitor { return .fullscreenEffect }
        let special = calendarTags.contains { RelevancyBoosts.CalendarEventCategory(event: $0) != .season }
        return special ? .specialDay : .standard
    }

    private static func index(_ value: Int, count: Int) -> Int {
        min(max(0, value), count - 1)
    }
}

/// How tvOS's TransitionCoordinator picks the wipe between an IdleScene and
/// an ActiveScene (IdleCharacterUI, tvOS 27.3):
/// 1. the ActiveScene's categories; after `maxConsecutiveTransitionsPreventingIdleSceneChange`
///    wipes in a row that kept the room, those that keep it are dropped;
/// 2. categories whose Reveal pose played last time are dropped, unless
///    that leaves none or there was only one;
/// 3. every pair of what is left is scored, and the best one wins, a tie
///    by chance;
/// 4. the category is picked by chance among those that hold that pair.
public enum SceneTransitionChooser {
    public static let maxConsecutiveTransitionsPreventingIdleSceneChange = 3
    /// WeatherBooster: a weather entry that matches today's condition
    /// multiplies the score by 1.8 when yesterday's condition was another,
    /// by 1 when it was the same. A matching time of day multiplies it by 1.
    public static let weatherNewBoost = RelevancyBoosts.weatherNew
    public static let weatherOldBoost = RelevancyBoosts.weatherOld

    /// `candidates` hold only wipes that are relevant and playable now.
    /// `pairScore` is a pair's score before ties; `randomIndex(n)` returns
    /// a number below n.
    public static func choose(
        from candidates: [SceneTransitionSelection],
        consecutiveTransitionsPreventingIdleSceneChange: Int,
        requiresSceneChange: Bool,
        lastRevealPoseID: String?,
        pairScore: (String) -> Double,
        randomIndex: (Int) -> Int
    ) -> SceneTransitionSelection? {
        var remaining = candidates
        if requiresSceneChange
            || consecutiveTransitionsPreventingIdleSceneChange >= maxConsecutiveTransitionsPreventingIdleSceneChange {
            remaining.removeAll { $0.preventsIdleSceneChange }
        }
        if let lastRevealPoseID, Set(remaining.map(\.categoryID)).count > 1 {
            let fresh = remaining.filter { !$0.revealCharacterPoseIDs.contains(lastRevealPoseID) }
            if !fresh.isEmpty { remaining = fresh }
        }
        let pairIDs = Set(remaining.map(\.pairID)).sorted()
        guard !pairIDs.isEmpty else { return nil }
        let scores = pairIDs.map { max(0, pairScore($0)) }
        let best = scores.max() ?? 0
        // Every pair fully deboosted: tvOS falls back to any of them.
        let winners = best > 0
            ? zip(pairIDs, scores).filter { $0.1 >= best * (1 - 1e-6) }.map(\.0)
            : pairIDs
        let pairID = winners[index(randomIndex(winners.count), count: winners.count)]
        let categories = remaining.filter { $0.pairID == pairID }.sorted { $0.categoryID < $1.categoryID }
        return categories[index(randomIndex(categories.count), count: categories.count)]
    }

    /// The pair's relevancy factor: nil when the pair is not eligible now.
    public static func relevancyFactor(
        of pair: AssetRecord, context: SelectionContext, yesterdaysWeather: Set<String>?
    ) -> Double? {
        RelevancyScorer().boost(
            pair, category: .sceneTransition, context: context, yesterdaysWeather: yesterdaysWeather
        )?.factor
    }

    private static func index(_ value: Int, count: Int) -> Int {
        min(max(0, value), count - 1)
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
        let safeInterval = interval.isFinite && interval > 0 ? interval : Self.interval
        let raw = (date.timeIntervalSince1970 / safeInterval).rounded(.down)
        guard raw.isFinite else { return 0 }
        return Int64(clamping: Int64(max(Double(Int64.min), min(Double(Int64.max / 2), raw))))
    }

    public static func start(of slot: Int64, interval: TimeInterval = interval) -> Date {
        let safeInterval = interval.isFinite && interval > 0 ? interval : Self.interval
        return Date(timeIntervalSince1970: TimeInterval(slot) * safeInterval)
    }

    /// The slot boundary at which the still scene next changes. Entering
    /// power saving keeps the room on screen for at least `minimumDelay`:
    /// a boundary only seconds away would swap it right after the switch.
    /// Displays that enter together still change together.
    public static func nextChange(after date: Date, interval: TimeInterval = interval,
                                  minimumDelay: TimeInterval = 0) -> Date {
        let safeInterval = interval.isFinite && interval > 0 ? interval : Self.interval
        let safeDelay = minimumDelay.isFinite ? max(0, minimumDelay) : safeInterval
        var next = start(of: slot(at: date, interval: safeInterval) + 1, interval: safeInterval)
        if next.timeIntervalSince(date) < safeDelay {
            let needed = ceil((safeDelay - next.timeIntervalSince(date)) / safeInterval)
            next = next.addingTimeInterval(max(0, needed) * safeInterval)
        }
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
