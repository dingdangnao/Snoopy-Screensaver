import Foundation

public struct AssetIndex: Codable, Sendable {
    public let schemaVersion: Int
    public let assetRoot: String?
    public let assetsRoot: String?
    public let assets: [AssetRecord]
    public let bundles: [BundleRecord]?

    public init(schemaVersion: Int, assetRoot: String?, assetsRoot: String?, assets: [AssetRecord], bundles: [BundleRecord]? = nil) {
        self.schemaVersion = schemaVersion
        self.assetRoot = assetRoot
        self.assetsRoot = assetsRoot
        self.assets = assets
        self.bundles = bundles
    }
}

public struct BundleRecord: Codable, Sendable {
    public let name: String
    public let preferredOrder: Int?
    public let activeDateRange: DateRange?
    public let version: String?
    /// Apple's catalog model generation: 1 for the silent `idlechara_bundle*`
    /// packs, 4 for the tvOS 27.3 `BDL_*` packs that carry audio.
    public let compatibilityVersion: CompatibilityVersionRecord?

    public init(name: String, preferredOrder: Int? = nil, activeDateRange: DateRange? = nil, version: String? = nil,
                compatibilityVersion: CompatibilityVersionRecord? = nil) {
        self.name = name
        self.preferredOrder = preferredOrder
        self.activeDateRange = activeDateRange
        self.version = version
        self.compatibilityVersion = compatibilityVersion
    }
}

public struct CompatibilityVersionRecord: Codable, Sendable, Equatable {
    public let major: Int?
    public let minor: Int?

    public init(major: Int? = nil, minor: Int? = nil) {
        self.major = major
        self.minor = minor
    }
}

public struct DateRange: Codable, Sendable {
    public let startDate: String?
    public let endDate: String?

    public init(startDate: String? = nil, endDate: String? = nil) {
        self.startDate = startDate
        self.endDate = endDate
    }
}

public struct AssetRecord: Codable, Sendable, Identifiable {
    public let id: String
    public let bundle: String?
    public let relativePath: String?
    public let path: String?
    public let metadataType: String?
    public let type: String?
    public let status: JSONValue?
    public let relevancyData: JSONValue?
    public let sprites: [SpriteRecord]
    public let media: [MediaRecord]?
    public let integrity: IntegrityRecord?
    public let startCharacterBasePoseID: String?
    public let endCharacterBasePoseID: String?
    public let phase: TransitionPhaseRecord?
    public let transitionPhase: String?
    public let transitionCategoryIDs: [String]?
    public let transitionPair: TransitionPairRecord?
    public let transitionCategory: TransitionCategoryRecord?
    public let scenePalette: ScenePaletteRecord?
    public let parentIdleSceneIDs: [String]?
    public let idleScene: IdleSceneRecord?
    public let visitor: VisitorRecord?
    public let audio: SpriteAudioRecord?
    public let ambientBed: AmbientBedRecord?

    public init(id: String, bundle: String? = nil, relativePath: String? = nil, path: String? = nil,
                metadataType: String? = nil, type: String? = nil, status: JSONValue? = nil,
                relevancyData: JSONValue? = nil, sprites: [SpriteRecord] = [], media: [MediaRecord]? = nil,
                integrity: IntegrityRecord? = nil, startCharacterBasePoseID: String? = nil,
                endCharacterBasePoseID: String? = nil, phase: TransitionPhaseRecord? = nil,
                transitionPhase: String? = nil, transitionCategoryIDs: [String]? = nil,
                transitionPair: TransitionPairRecord? = nil, transitionCategory: TransitionCategoryRecord? = nil,
                scenePalette: ScenePaletteRecord? = nil, parentIdleSceneIDs: [String]? = nil,
                idleScene: IdleSceneRecord? = nil, visitor: VisitorRecord? = nil,
                audio: SpriteAudioRecord? = nil, ambientBed: AmbientBedRecord? = nil) {
        self.id = id
        self.bundle = bundle
        self.relativePath = relativePath
        self.path = path
        self.metadataType = metadataType
        self.type = type
        self.status = status
        self.relevancyData = relevancyData
        self.sprites = sprites
        self.media = media
        self.integrity = integrity
        self.startCharacterBasePoseID = startCharacterBasePoseID
        self.endCharacterBasePoseID = endCharacterBasePoseID
        self.phase = phase
        self.transitionPhase = transitionPhase
        self.transitionCategoryIDs = transitionCategoryIDs
        self.transitionPair = transitionPair
        self.transitionCategory = transitionCategory
        self.scenePalette = scenePalette
        self.parentIdleSceneIDs = parentIdleSceneIDs
        self.idleScene = idleScene
        self.visitor = visitor
        self.audio = audio
        self.ambientBed = ambientBed
    }

    public var assetPath: String { relativePath ?? path ?? id }
    public var kind: String { metadataType ?? type ?? "unknown" }
    /// `spriteContainerAudio` and `ambientBedClipSequence` records only carry
    /// sound for other assets; they never join a visual selection pool.
    public var isAudioOnly: Bool { audio != nil || ambientBed != nil
        || kind == "spriteContainerAudio" || kind == "ambientBedClipSequence" }
    public var hasConditions: Bool {
        guard case .array(let values)? = relevancyData?.objectValue?["info"] else { return false }
        return values.contains { entry in
            guard let clauses = entry.objectValue, !clauses.isEmpty else { return true }
            return !clauses.keys.allSatisfy(RelevancyScorer.descriptiveKeys.contains)
        }
    }
}

public struct SpriteRecord: Codable, Sendable {
    public let metadataPath: String?
    public let contentPath: String?
    public let spriteType: String?
    public let assetBaseName: String?
    public let assetSize: [Int]?
    public let frameIndexDigitCount: Int?
    public let mediaFiles: [String]?
    public let media: [MediaRecord]?
    public let endBehavior: String?
    public let customTiming: JSONValue?
    public let placement: JSONValue?
    public let plane: String?
    public let phase: String?

    public init(metadataPath: String? = nil, contentPath: String? = nil, spriteType: String? = nil, assetBaseName: String? = nil,
                assetSize: [Int]? = nil, frameIndexDigitCount: Int? = nil, mediaFiles: [String]? = nil, media: [MediaRecord]? = nil,
                endBehavior: String? = nil, customTiming: JSONValue? = nil, placement: JSONValue? = nil, plane: String? = nil,
                phase: String? = nil) {
        self.metadataPath = metadataPath
        self.contentPath = contentPath
        self.spriteType = spriteType
        self.assetBaseName = assetBaseName
        self.assetSize = assetSize
        self.frameIndexDigitCount = frameIndexDigitCount
        self.mediaFiles = mediaFiles
        self.media = media
        self.endBehavior = endBehavior
        self.customTiming = customTiming
        self.placement = placement
        self.plane = plane
        self.phase = phase
    }
}

public struct TransitionPhaseRecord: Codable, Sendable, Equatable {
    public let kind: String?
    public let startCharacterPoseID: String?
    public let endCharacterPoseID: String?

    public init(kind: String? = nil, startCharacterPoseID: String? = nil, endCharacterPoseID: String? = nil) {
        self.kind = kind
        self.startCharacterPoseID = startCharacterPoseID
        self.endCharacterPoseID = endCharacterPoseID
    }
}

public struct TransitionPairRecord: Codable, Sendable, Equatable {
    public let hideParametersID: String?
    public let revealParametersID: String?

    public init(hideParametersID: String? = nil, revealParametersID: String? = nil) {
        self.hideParametersID = hideParametersID
        self.revealParametersID = revealParametersID
    }
}

public struct TransitionCategoryRecord: Codable, Sendable, Equatable {
    public let hideCharacterPoseIDs: [String]
    public let revealCharacterPoseIDs: [String]
    public let sceneTransitionPairIDs: [String]
    public let preventsIdleSceneChange: Bool

    public init(hideCharacterPoseIDs: [String] = [], revealCharacterPoseIDs: [String] = [],
                sceneTransitionPairIDs: [String] = [], preventsIdleSceneChange: Bool = false) {
        self.hideCharacterPoseIDs = hideCharacterPoseIDs
        self.revealCharacterPoseIDs = revealCharacterPoseIDs
        self.sceneTransitionPairIDs = sceneTransitionPairIDs
        self.preventsIdleSceneChange = preventsIdleSceneChange
    }
}

public struct ColorRecord: Codable, Sendable, Equatable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }
}

public struct ScenePaletteRecord: Codable, Sendable, Equatable {
    public let backgroundColor: ColorRecord?
    public let overlayColor: ColorRecord?
    public let parentIdleSceneIDs: [String]?

    public init(backgroundColor: ColorRecord? = nil, overlayColor: ColorRecord? = nil,
                parentIdleSceneIDs: [String]? = nil) {
        self.backgroundColor = backgroundColor
        self.overlayColor = overlayColor
        self.parentIdleSceneIDs = parentIdleSceneIDs
    }
}

public struct PointRecord: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double

    public init(x: Double = 0, y: Double = 0) {
        self.x = x
        self.y = y
    }
}

public struct IdleSceneExclusionsRecord: Codable, Sendable, Equatable {
    public let excludedCharacterAdditionalPoses: [String]
    public let excludedCharacterMoments: [String]
    public let excludedPalettes: [String]
    public let excludedVisitors: [String]

    public init(excludedCharacterAdditionalPoses: [String] = [], excludedCharacterMoments: [String] = [],
                excludedPalettes: [String] = [], excludedVisitors: [String] = []) {
        self.excludedCharacterAdditionalPoses = excludedCharacterAdditionalPoses
        self.excludedCharacterMoments = excludedCharacterMoments
        self.excludedPalettes = excludedPalettes
        self.excludedVisitors = excludedVisitors
    }
}

public struct IdleSceneRecord: Codable, Sendable, Equatable {
    public let sceneOffset: PointRecord?
    public let exclusions: IdleSceneExclusionsRecord?

    public init(sceneOffset: PointRecord? = nil, exclusions: IdleSceneExclusionsRecord? = nil) {
        self.sceneOffset = sceneOffset
        self.exclusions = exclusions
    }
}

public struct VisitorRecord: Codable, Sendable, Equatable {
    public let ignoresSceneOffset: Bool
    public let isFullscreenEffect: Bool

    public init(ignoresSceneOffset: Bool = false, isFullscreenEffect: Bool = false) {
        self.ignoresSceneOffset = ignoresSceneOffset
        self.isFullscreenEffect = isFullscreenEffect
    }
}

/// tvOS 27.3 `spriteContainerAudio`: one clip set per sprite of the parent
/// asset. A clip is exactly as long as its sprite and starts on its first frame.
public struct SpriteAudioRecord: Codable, Sendable, Equatable {
    public struct Clip: Codable, Sendable, Equatable {
        public let spriteBaseName: String
        /// File names inside the audio asset's directory. Looping sprites may
        /// carry several interchangeable takes.
        public let variants: [String]

        public init(spriteBaseName: String, variants: [String]) {
            self.spriteBaseName = spriteBaseName
            self.variants = variants
        }
    }

    public let parentItemID: String
    public let clips: [Clip]

    public init(parentItemID: String, clips: [Clip]) {
        self.parentItemID = parentItemID
        self.clips = clips
    }
}

/// tvOS 27.3 `ambientBedClipSequence`: either the looping base bed of a
/// location, or a one-shot (often silent spacer) for a discrete layer.
public struct AmbientBedRecord: Codable, Sendable, Equatable {
    public let layer: String
    public let discreteLayer: String?
    public let loopable: Bool?
    public let requiresFadeIn: Bool?
    public let requiresFadeOut: Bool?
    public let variants: [String]

    public init(layer: String, discreteLayer: String? = nil, loopable: Bool? = nil,
                requiresFadeIn: Bool? = nil, requiresFadeOut: Bool? = nil, variants: [String]) {
        self.layer = layer
        self.discreteLayer = discreteLayer
        self.loopable = loopable
        self.requiresFadeIn = requiresFadeIn
        self.requiresFadeOut = requiresFadeOut
        self.variants = variants
    }
}

public struct MediaRecord: Codable, Sendable {
    public let name: String?
    public let relativePath: String?
    public let suffix: String?
    public let bytes: Int?
    /// Encoded container duration and the last visually-changing timestamp.
    /// Fetcher-generated indexes may omit these for non-video media.
    public let durationSeconds: Double?
    public let effectiveEndSeconds: Double?

    public init(name: String? = nil, relativePath: String? = nil, suffix: String? = nil, bytes: Int? = nil,
                durationSeconds: Double? = nil, effectiveEndSeconds: Double? = nil) {
        self.name = name
        self.relativePath = relativePath
        self.suffix = suffix
        self.bytes = bytes
        self.durationSeconds = durationSeconds
        self.effectiveEndSeconds = effectiveEndSeconds
    }
}

public struct IntegrityRecord: Codable, Sendable {
    public let valid: Bool?
    public let metadata: JSONValue?
    public let version: JSONValue?
    public let status: JSONValue?
    public let missingMedia: [String]?
    public let missingSpriteMedia: [String]?

    public init(valid: Bool? = nil, metadata: JSONValue? = nil, version: JSONValue? = nil, status: JSONValue? = nil,
                missingMedia: [String]? = nil, missingSpriteMedia: [String]? = nil) {
        self.valid = valid
        self.metadata = metadata
        self.version = version
        self.status = status
        self.missingMedia = missingMedia
        self.missingSpriteMedia = missingSpriteMedia
    }
}

public struct SelectionContext: Codable, Sendable, Equatable {
    public var date: Date
    public var calendarIdentifier: Calendar.Identifier
    public var timeOfDay: String?
    public var routine: String?
    /// Extra routine states that may overlap the ordinary day-part routine.
    /// For example, `morning` remains active while school/work commute states
    /// are added as occasional-insert conditions in their authored windows.
    public var routineConditions: Set<String>
    public var weatherConditions: Set<String>
    public var calendarEvents: Set<String>
    public var hourlyEvents: Set<String>
    public var moonPhases: Set<String>
    public var fulfilledDependencies: Set<String>
    public var excludedValues: Set<String>
    /// Runtime categories currently installed by another selected asset.
    /// IdleCharacter uses this to couple weather/full-screen visitors with
    /// character actions whose relevancy metadata depends on, or excludes,
    /// `sceneFullscreenEffectVisitor`.
    public var activeCategories: Set<String>
    /// `sceneLocation` of the mounted IdleScene (backyard, woodlands,
    /// publicPark). Only set while resolving assets that depend on that
    /// scene, such as ambient beds; nil leaves location clauses unconstrained.
    public var sceneLocation: String?

    public init(date: Date = .now, calendarIdentifier: Calendar.Identifier = .gregorian, timeOfDay: String? = nil,
                routine: String? = nil, routineConditions: Set<String> = [],
                weatherConditions: Set<String> = [], calendarEvents: Set<String> = [],
                hourlyEvents: Set<String> = [], moonPhases: Set<String> = [], fulfilledDependencies: Set<String> = [],
                excludedValues: Set<String> = [], activeCategories: Set<String> = [],
                sceneLocation: String? = nil) {
        self.date = date
        self.calendarIdentifier = calendarIdentifier
        self.timeOfDay = timeOfDay
        self.routine = routine
        self.routineConditions = routineConditions
        self.weatherConditions = weatherConditions
        self.calendarEvents = calendarEvents
        self.hourlyEvents = hourlyEvents
        self.moonPhases = moonPhases
        self.fulfilledDependencies = fulfilledDependencies
        self.excludedValues = excludedValues
        self.activeCategories = activeCategories
        self.sceneLocation = sceneLocation
    }
}

public struct SelectionMemory: Codable, Sendable {
    public var lastSelectedID: String?
    public var recentIDs: [String]
    public var playCounts: [String: Int]
    public var lastSelectedIDByPool: [String: String]
    public var recentIDsByPool: [String: [String]]
    public var playCountsByPool: [String: [String: Int]]
    /// When each item of a pool played, within the frecency window: the
    /// timestamps tvOS's FrecencyBooster keeps per item.
    public var playTimesByPool: [String: [String: [Date]]]
    /// The weather conditions last seen on each day ("yyyy-MM-dd"), so a
    /// condition can be compared with yesterday's as tvOS's WeatherBooster does.
    public var weatherByDay: [String: [String]]
    /// When an item of each group ("category|kind:value", or
    /// "global|kind:value") was last picked, for tvOS's group recency.
    public var groupSeen: [String: Date]

    public init(
        lastSelectedID: String? = nil,
        recentIDs: [String] = [],
        playCounts: [String: Int] = [:],
        lastSelectedIDByPool: [String: String] = [:],
        recentIDsByPool: [String: [String]] = [:],
        playCountsByPool: [String: [String: Int]] = [:],
        playTimesByPool: [String: [String: [Date]]] = [:],
        weatherByDay: [String: [String]] = [:],
        groupSeen: [String: Date] = [:]
    ) {
        self.lastSelectedID = lastSelectedID
        self.recentIDs = recentIDs
        self.playCounts = playCounts
        self.lastSelectedIDByPool = lastSelectedIDByPool
        self.recentIDsByPool = recentIDsByPool
        self.playCountsByPool = playCountsByPool
        self.playTimesByPool = playTimesByPool
        self.weatherByDay = weatherByDay
        self.groupSeen = groupSeen
    }

    public func playTimes(for id: String, in pool: String) -> [Date] {
        playTimesByPool[pool]?[id] ?? []
    }

    /// Keeps only the plays inside the frecency window, and at most as many
    /// as the frequency deboost counts.
    public mutating func recordPlayTime(_ id: String, in pool: String, at date: Date) {
        var items = playTimesByPool[pool, default: [:]]
        items[id, default: []].append(date)
        let window = max(Frecency.maxRecencyInterval, Frecency.maxFrequencyInterval)
        let futureLimit = date.addingTimeInterval(60)
        for key in Array(items.keys) {
            guard let times = items[key] else { continue }
            let needsPrune = times.count > Frecency.maxFrequencyCount
                || times.contains { date.timeIntervalSince($0) >= window || $0 > futureLimit }
            guard needsPrune else { continue }
            let kept = times.filter { date.timeIntervalSince($0) < window && $0 <= futureLimit }
            items[key] = kept.isEmpty ? nil : Array(kept.suffix(Frecency.maxFrequencyCount))
        }
        playTimesByPool[pool] = items
    }

    /// Marks `keys` as seen at `date` and forgets groups not seen within
    /// `interval`.
    public mutating func recordGroupSeen(_ keys: [String], at date: Date, keepingFor interval: TimeInterval) {
        for key in keys { groupSeen[key] = date }
        groupSeen = groupSeen.filter { date.timeIntervalSince($0.value) < interval && $0.value <= date.addingTimeInterval(60) }
    }

    public func weather(onDay day: String) -> Set<String>? {
        weatherByDay[day].map(Set.init)
    }

    /// Remembers the latest conditions of `day` and drops days older than
    /// the previous one (as well as future dates from transient clock skew).
    public mutating func recordWeather(_ conditions: Set<String>, onDay day: String) {
        guard !conditions.isEmpty else { return }
        weatherByDay[day] = conditions.sorted()
        let validKeys = weatherByDay.keys.filter { $0 <= day }.sorted()
        let kept = Set(validKeys.suffix(2))
        weatherByDay = weatherByDay.filter { kept.contains($0.key) }
    }

    public func recentIDs(in pool: String, limit: Int = 5) -> [String] {
        Array(recentIDsByPool[pool, default: []].prefix(max(0, limit)))
    }

    public func lastSelectedID(in pool: String) -> String? {
        lastSelectedIDByPool[pool]
    }

    public func playCount(for id: String, in pool: String) -> Int {
        playCountsByPool[pool]?[id] ?? 0
    }

    public mutating func record(_ id: String, in pool: String, recentLimit: Int = 5) {
        lastSelectedID = id
        recentIDs.removeAll { $0 == id }
        recentIDs.insert(id, at: 0)
        recentIDs = Array(recentIDs.prefix(20))
        playCounts[id, default: 0] += 1

        lastSelectedIDByPool[pool] = id
        var poolRecent = recentIDsByPool[pool, default: []]
        poolRecent.removeAll { $0 == id }
        poolRecent.insert(id, at: 0)
        recentIDsByPool[pool] = Array(poolRecent.prefix(max(1, recentLimit)))
        playCountsByPool[pool, default: [:]][id, default: 0] += 1
    }

    private enum CodingKeys: String, CodingKey {
        case lastSelectedID, recentIDs, playCounts
        case lastSelectedIDByPool, recentIDsByPool, playCountsByPool
        case playTimesByPool, weatherByDay, groupSeen
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        lastSelectedID = try container.decodeIfPresent(String.self, forKey: .lastSelectedID)
        recentIDs = try container.decodeIfPresent([String].self, forKey: .recentIDs) ?? []
        playCounts = try container.decodeIfPresent([String: Int].self, forKey: .playCounts) ?? [:]
        lastSelectedIDByPool = try container.decodeIfPresent(
            [String: String].self, forKey: .lastSelectedIDByPool
        ) ?? [:]
        recentIDsByPool = try container.decodeIfPresent(
            [String: [String]].self, forKey: .recentIDsByPool
        ) ?? [:]
        playCountsByPool = try container.decodeIfPresent(
            [String: [String: Int]].self, forKey: .playCountsByPool
        ) ?? [:]
        playTimesByPool = try container.decodeIfPresent(
            [String: [String: [Date]]].self, forKey: .playTimesByPool
        ) ?? [:]
        weatherByDay = try container.decodeIfPresent([String: [String]].self, forKey: .weatherByDay) ?? [:]
        groupSeen = try container.decodeIfPresent([String: Date].self, forKey: .groupSeen) ?? [:]
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(lastSelectedID, forKey: .lastSelectedID)
        try container.encode(recentIDs, forKey: .recentIDs)
        try container.encode(playCounts, forKey: .playCounts)
        try container.encode(lastSelectedIDByPool, forKey: .lastSelectedIDByPool)
        try container.encode(recentIDsByPool, forKey: .recentIDsByPool)
        try container.encode(playCountsByPool, forKey: .playCountsByPool)
        try container.encode(playTimesByPool, forKey: .playTimesByPool)
        try container.encode(weatherByDay, forKey: .weatherByDay)
        try container.encode(groupSeen, forKey: .groupSeen)
    }
}
