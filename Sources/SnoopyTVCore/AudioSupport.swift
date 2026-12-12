import Foundation

public extension AssetRecord {
    /// The `sceneLocation` tag tvOS 27.3 adds to IdleScenes.
    var sceneLocation: String? {
        guard case .array(let info)? = relevancyData?.objectValue?["info"] else { return nil }
        return info.lazy.compactMap {
            $0.objectValue?["sceneLocation"]?.objectValue?["sceneLocation"]?.stringValue
        }.first
    }
}

/// Sprite sound of the tvOS 27.3 assets. Every clip belongs to one sprite of
/// its parent asset, is exactly as long as that sprite and starts on its
/// first frame; assets of the silent generation simply have no entry.
public struct SpriteAudioCatalog: Sendable {
    private let variantsBySprite: [String: [URL]]

    public init(store: AssetStore, assets: [AssetRecord]? = nil) {
        var variantsBySprite: [String: [URL]] = [:]
        for asset in assets ?? store.index.assets {
            guard let audio = asset.audio, asset.integrity?.valid != false,
                  let directory = try? store.url(for: asset) else { continue }
            for clip in audio.clips {
                let urls = clip.variants.compactMap { try? AssetStore.containedURL($0, in: directory) }
                if !urls.isEmpty { variantsBySprite[Self.key(audio.parentItemID, clip.spriteBaseName)] = urls }
            }
        }
        self.variantsBySprite = variantsBySprite
    }

    public var isEmpty: Bool { variantsBySprite.isEmpty }

    /// Interchangeable takes for one sprite; more than one only for a few loops.
    public func variants(assetID: String, spriteBaseName: String) -> [URL] {
        variantsBySprite[Self.key(assetID, spriteBaseName)] ?? []
    }

    private static func key(_ assetID: String, _ spriteBaseName: String) -> String {
        assetID + "\u{0}" + spriteBaseName
    }
}

/// The ambience of one mounted IdleScene: a looping base bed plus the
/// one-shots (many of them authored silences that set the density) from
/// which the background and foreground layers each chain a random sequence.
public struct AmbientBedPlan: Sendable, Equatable {
    public struct Clip: Sendable, Equatable {
        public let id: String
        public let url: URL
        public let fadesIn: Bool
        public let fadesOut: Bool
    }

    public let sceneLocation: String
    public let base: Clip?
    public let background: [Clip]
    public let foreground: [Clip]

    public var isSilent: Bool { base == nil && background.isEmpty && foreground.isEmpty }
}

public struct AmbientBedResolver: Sendable {
    /// IdleScenes of the silent generation carry no `sceneLocation`. Nearly
    /// every authored scene is Snoopy's doghouse in the backyard.
    public static let defaultSceneLocation = "backyard"

    private let beds: [(asset: AssetRecord, bed: AmbientBedRecord, urls: [URL])]

    public init(store: AssetStore, assets: [AssetRecord]? = nil) {
        beds = (assets ?? store.index.assets).compactMap { asset in
            guard let bed = asset.ambientBed, asset.integrity?.valid != false,
                  let directory = try? store.url(for: asset) else { return nil }
            let urls = bed.variants.compactMap { try? AssetStore.containedURL($0, in: directory) }
            return urls.isEmpty ? nil : (asset, bed, urls)
        }
    }

    public var isEmpty: Bool { beds.isEmpty }

    public func plan(for idleScene: AssetRecord, context: SelectionContext, seed: UInt64) -> AmbientBedPlan {
        var context = context
        let location = idleScene.sceneLocation ?? Self.defaultSceneLocation
        context.sceneLocation = location
        context.activeCategories.insert("idleScene")
        let scorer = RelevancyScorer()
        var base: [AmbientBedPlan.Clip] = []
        var background: [AmbientBedPlan.Clip] = []
        var foreground: [AmbientBedPlan.Clip] = []
        for (index, entry) in beds.enumerated() where scorer.matchesEveryKind(entry.asset, context: context) {
            let url = entry.urls[PlaybackSessionState.mixedIndex(seed: seed &+ UInt64(index), count: entry.urls.count)]
            let clip = AmbientBedPlan.Clip(id: entry.asset.id, url: url,
                                           fadesIn: entry.bed.requiresFadeIn ?? false,
                                           fadesOut: entry.bed.requiresFadeOut ?? false)
            switch (entry.bed.layer, entry.bed.discreteLayer) {
            case ("baseContinuous", _): base.append(clip)
            case ("discrete", "background"?): background.append(clip)
            case ("discrete", _): foreground.append(clip)
            default: break
            }
        }
        base.sort { $0.id < $1.id }
        return AmbientBedPlan(
            sceneLocation: location,
            base: base.isEmpty ? nil : base[PlaybackSessionState.mixedIndex(seed: seed, count: base.count)],
            background: background.sorted { $0.id < $1.id },
            foreground: foreground.sorted { $0.id < $1.id }
        )
    }
}
