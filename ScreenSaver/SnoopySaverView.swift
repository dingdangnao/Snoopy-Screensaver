import AVFoundation
import Cocoa
import CoreVideo
import ImageIO
import ScreenSaver

/// AppKit owns a view's backing contents and may clear them during a redraw.
/// Keep decoded sequence frames on a separate layer throughout that redraw.
private final class SnoopyFrameSequenceView: NSView {
    let imageLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        installImageLayer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        installImageLayer()
    }

    private func installImageLayer() {
        wantsLayer = true
        imageLayer.contentsGravity = .resize
        imageLayer.frame = bounds
        layer?.addSublayer(imageLayer)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = bounds
        CATransaction.commit()
    }
}

/// One IdleScene drawn once, without animation: palette, overlay, halftone,
/// backdrop and the character resting in a base pose. Static layers cost the
/// window server nothing until the next scene fades in over them.
private final class SnoopyStillSceneView: NSView {
    struct Piece {
        let layer: CALayer
        /// nil fills the view; otherwise placed like the playing sprite.
        let sprite: SpriteRecord?
        let fills: Bool
    }

    let choice: StillSceneChoice
    private let sceneOffset: PointRecord?
    private var pieces: [Piece] = []

    init(frame: NSRect, choice: StillSceneChoice, background: NSColor, overlay: NSColor?,
         halftone: CGImage?, backdrop: (image: CGImage, sprite: SpriteRecord?)?,
         character: (image: CGImage, sprite: SpriteRecord?)?, sceneOffset: PointRecord?) {
        self.choice = choice
        self.sceneOffset = sceneOffset
        super.init(frame: frame)
        wantsLayer = true
        autoresizingMask = [.width, .height]
        layer?.backgroundColor = background.cgColor
        func add(_ layer: CALayer, sprite: SpriteRecord?, fills: Bool) {
            layer.contentsGravity = .resize
            self.layer?.addSublayer(layer)
            pieces.append(Piece(layer: layer, sprite: sprite, fills: fills))
        }
        if let overlay {
            let layer = CALayer()
            layer.backgroundColor = overlay.cgColor
            add(layer, sprite: nil, fills: true)
        }
        if let halftone {
            let layer = CALayer()
            layer.contents = halftone
            layer.opacity = 0.1
            add(layer, sprite: nil, fills: true)
        }
        for piece in [backdrop, character].compactMap({ $0 }) {
            let layer = CALayer()
            layer.contents = piece.image
            add(layer, sprite: piece.sprite, fills: false)
        }
        placePieces()
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        placePieces()
    }

    private func placePieces() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for piece in pieces {
            piece.layer.frame = piece.fills ? bounds
                : SpritePlacementResolver.frame(for: piece.sprite, in: bounds, sceneOffset: sceneOffset)
        }
        CATransaction.commit()
    }
}

private final class SnoopyMissingAssetsView: NSView {
    private let message = NSTextField(wrappingLabelWithString: "")
    private let destination: String

    init(frame: NSRect, destination: URL) {
        self.destination = destination.path
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        message.textColor = .white
        message.isSelectable = false
        message.maximumNumberOfLines = 0
        message.lineBreakMode = .byWordWrapping
        message.cell?.usesSingleLineMode = false
        message.setAccessibilityIdentifier("missing-assets-message")
        addSubview(message)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        let inset = min(40, min(bounds.width, bounds.height) * 0.1)
        let available = bounds.insetBy(dx: inset, dy: inset)
        let width = max(1, min(1000, available.width))
        let text = String(format: L("请将解压出的 AssetPack 文件夹放到\n%@ 中。"), destination)
        let title = String(text.prefix { $0 != "\n" })
        var fontSize = min(24, max(10, min(bounds.width, bounds.height) / 24))
        var measured = NSSize.zero
        var attributed = NSAttributedString(string: "")
        repeat {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineBreakMode = .byWordWrapping
            paragraph.lineSpacing = fontSize * 0.45
            let value = NSMutableAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: fontSize),
                .foregroundColor: NSColor.white,
                .paragraphStyle: paragraph,
            ])
            value.addAttribute(.font, value: NSFont.systemFont(ofSize: fontSize, weight: .medium),
                               range: NSRange(location: 0, length: (title as NSString).length))
            attributed = value
            message.attributedStringValue = value
            measured = message.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width,
                                                                height: .greatestFiniteMagnitude)) ?? .zero
            if measured.height + 4 <= available.height || fontSize <= 5 { break }
            fontSize -= 0.5
        } while true
        message.attributedStringValue = attributed
        let height = min(available.height, ceil(measured.height) + 4)
        message.frame = NSRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2,
                               width: width, height: height)
    }
}

/// Offline Apple TV-style Snoopy screen saver. Full-screen active-scene videos
/// and metadata-driven HEIC composites share one randomized playback queue.
@objc(DingDangSnoopySaverView)
final class SnoopySaverView: ScreenSaverView {
    private enum PlaybackKind { case video, composite }
    private enum TransitionStage: String, Codable { case hide, reveal }
    private enum PendingSceneStage: Codable {
        case activeScene(AssetRecord)
        case activeSceneWithReveal(AssetRecord, SceneTransitionSelection)
        case transition(TransitionStage, SceneTransitionSelection)
    }

    /// Share the decision inputs, including recency and queued transitions,
    /// rather than only a random seed. Rendering remains local to each screen.
    private struct DisplayPlaybackSnapshot: Codable {
        enum Event: String, Codable { case advance, idleEntry }
        var event: Event
        var sessionID: String
        var previousRevision: String
        var context: SelectionContext
        var uptime: TimeInterval
        var seed: UInt64
        var memory: SelectionMemory
        var sessionState: PlaybackSessionState
        var pendingBasePoseID: String?
        var pendingCharacterAssetIDs: [String]
        var pendingIdleEntrySequence: CharacterPlaybackSequence?
        var pendingSceneStages: [PendingSceneStage]
        var currentPaletteAssetID: String?
        var lastRevealTransitionPoseID: String?
        var consecutiveTransitionsPreventingIdleSceneChange: Int
        var idleSceneStartedAt: TimeInterval?
        var idleSceneTargetDuration: TimeInterval
        var idleSceneAnimationCount: Int
        var idleSceneTargetAnimationCount: Int
        var visitorScheduleTimes: [TimeInterval]
        var nextVisitorScheduleIndex: Int
        var idleSceneChangeRequested: Bool
        var hasPlayedInitialActiveScene: Bool
        var holdingActiveFrameForIdleEntry: Bool
        // "Next scene" state; absent from snapshots of earlier versions.
        var pendingOutroAssetID: String?
        var requestedIdleEntryMovieTime: TimeInterval?
        /// Where the leader's ActiveScene movie stood at an uptime, added once
        /// it plays; a display joining mid-movie starts its copy from there.
        var activeVideoAnchor: ActiveVideoAnchor?
        /// "Next scene" asked for a new action in the room; absent from earlier versions.
        var nextActionRequested: Bool?
        /// The IdleScene layers that outlive single decisions, as the leader
        /// shows them; a joining display starts its own copies in step.
        var layerAnchor: LayerAnchor?
    }

    private struct ActiveVideoAnchor: Codable {
        var movieTime: TimeInterval
        var uptime: TimeInterval
        func movieTime(at uptime: TimeInterval) -> TimeInterval { movieTime + uptime - self.uptime }
    }

    private struct LayerAnchor: Codable {
        var uptime: TimeInterval
        /// The IdleScene's looping background movie and where it stood.
        var backgroundPath: String?
        var backgroundTime: TimeInterval?
        /// A visitor on screen, which may have come with an earlier decision.
        var visitor: VisitorAnchor?
    }

    private struct VisitorAnchor: Codable {
        var assetID: String
        var paths: [String]
        var sprite: SpriteRecord
        var ignoresSceneOffset: Bool
        var isFullscreenEffect: Bool
        var isBackgroundPlane: Bool
        var itemIndex: Int
        var itemTime: TimeInterval
        var finishesPlayback: Bool

        var plan: VisitorPlaybackPlan {
            VisitorPlaybackPlan(
                assetID: assetID,
                media: PhasedVideoPlan(urls: paths.map { URL(fileURLWithPath: $0) }, sprite: sprite, loopCount: 0),
                ignoresSceneOffset: ignoresSceneOffset, isFullscreenEffect: isFullscreenEffect,
                isBackgroundPlane: isBackgroundPlane)
        }
    }

    private static let displaySyncNotification = Notification.Name("com.dingdangnao.snoopy.display-playback")
    private static let screenSaverWillStopNotification = Notification.Name("com.apple.screensaver.willstop")
    private static let screenSaverDidStartNotification = Notification.Name("com.apple.screensaver.didstart")
    private static let screenLockedNotification = Notification.Name("com.apple.screenIsLocked")
    private static let screenUnlockedNotification = Notification.Name("com.apple.screenIsUnlocked")
    private var screenSaverStopObserver: NSObjectProtocol?
    /// Set while WallpaperAgent shows this saver as the desktop picture. The
    /// same view then also serves the screen saver and the lock screen, so it
    /// keeps playing when the saver is dismissed.
    private var hostedAsDesktop = false
    private var systemSaverActive = false
    private var screenLocked = false
    private var presentationObservers: [NSObjectProtocol] = []
    private var animationGeneration: UInt64 = 0
    private var displayCoordinator: SharedDisplayCoordinator?
    private var displaySyncTimer: Timer?
    private var displaySyncObserver: NSObjectProtocol?
    private var displaySessionID = UUID().uuidString
    private var displaySyncRevision = ""
    private var synchronizedContext: SelectionContext?
    private var synchronizedDecisionUptime: TimeInterval?
    private var applyingDisplaySnapshot = false
    private var deferredDisplaySnapshot: (DisplayPlaybackSnapshot, String)?
    private var awaitingDisplayRestart = false
    private var lastDisplaySyncAttempt = Date.distantPast
    /// When this display began or joined the shared session.
    private var displaySessionStartedAt: TimeInterval?
    /// When this display last asked to join; older decisions are not replayed.
    private var displayJoinRequestedAt: TimeInterval = 0
    /// The leader's latest decision, and the revision whose movie it anchored.
    private var publishedDisplaySnapshot: DisplayPlaybackSnapshot?
    private var anchoredDisplayRevision = ""
    /// Set while a joining display starts the leader's running movie.
    private var joinVideoAnchor: ActiveVideoAnchor?
    private var joinLayerAnchor: LayerAnchor?
    /// The visitor on screen, so the leader can hand it to a joining display.
    private var currentVisitorPlan: (plan: VisitorPlaybackPlan, finishesPlayback: Bool)?
    private var alignedStartObservations: [NSKeyValueObservation] = []
    /// Displays that join a session this young start it again with the
    /// leader, as when the saver starts on every display at once. Later the
    /// leader keeps playing and they join at its next decision, so connecting
    /// or waking a display never changes what the others show.
    private static let displaySessionJoinWindow: TimeInterval = 5
    var usesUnifiedDisplays: Bool { !isPreview && SnoopyPreferences.unifiedDisplaysEnabled }
    private var isDisplayFollower: Bool { displayCoordinator != nil && displayCoordinator?.isLeader == false }
    private var decisionUptime: TimeInterval { synchronizedDecisionUptime ?? ProcessInfo.processInfo.systemUptime }

    private var store: AssetStore?
    private var inactiveBundles: Set<String>?
    private var eligiblePlayable: [AssetRecord] = []
    private var eligiblePalettes: [AssetRecord] = []
    private var derivedMediaStore: DerivedMediaStore?
    private var spriteAudio: SpriteAudioCatalog?
    private var ambientBeds: AmbientBedResolver?
    /// Sound clips of the sprite a movie (or the first frame of a HEIC
    /// sequence) belongs to, recorded when that media is resolved.
    private var spriteAudioByMediaURL: [URL: [URL]] = [:]
    private var frameAudioPlayer: AVPlayer?
    /// Opening a movie only to read its length blocks the main thread while
    /// the outgoing surface is held on its last frame.
    private var mediaDurations: [URL: TimeInterval] = [:]
    /// Reuse AVURLAsset handles across a session so seamless composition and
    /// duration reads avoid reparsing QuickTime atoms on the main thread.
    private var urlAssetCache: [URL: AVURLAsset] = [:]
    /// Whether each wipe (category and pair) has all its media. Choosing an
    /// ActiveScene asks for dozens of them, each a few file-system lookups,
    /// on the main thread while the outgoing surface is held.
    private var sceneTransitionPlayability: [String: Bool] = [:]
    private var idleBackdropImage: (url: URL, maxPixelSize: Int, image: CGImage)?
    private lazy var cachedHalftoneNSImage: NSImage? = halftoneImageURL().flatMap(NSImage.init(contentsOf:))
    private let ambientAudio = SnoopyAmbientAudio()
    private var ambientPlanKey: String?
    private var soundSuppressed = false
    private var displaySleepObservers: [NSObjectProtocol] = []
    private var soundSettingsObserver: NSObjectProtocol?
    private var playbackGraph: PlaybackGraph?
    private var sessionState = PlaybackSessionState()
    private var pendingBasePoseID: String?
    private var pendingCharacterAssetIDs: [String] = []
    /// The queued action already played up to a Loop pass; only its Outro is left.
    private var pendingOutroAssetID: String?
    private var pendingIdleEntrySequence: CharacterPlaybackSequence?
    private var pendingSceneStages: [PendingSceneStage] = []
    private var currentPaletteAssetID: String?
    private var currentSceneOffset: PointRecord?
    private var lastRevealTransitionPoseID: String?
    private var consecutiveTransitionsPreventingIdleSceneChange = 0
    private var idleSceneStartedAt: TimeInterval?
    private var idleSceneTargetDuration: TimeInterval = 240
    private var idleSceneAnimationCount = 0
    private var idleSceneTargetAnimationCount = Int.max
    private var visitorScheduleTimes: [TimeInterval] = []
    private var nextVisitorScheduleIndex = 0
    private var idleSceneChangeRequested = false
    /// "Next scene" in an IdleScene asked for a new action in the same room:
    /// at the character's next rest an AP or moment follows, not a base pose.
    private var nextActionRequested = false
    private var hasPlayedInitialActiveScene = false
    private var player: AVPlayer?
    private var playerLayer: AVPlayerLayer?
    private var playerReadyObservation: NSKeyValueObservation?
    private var activeVideoPlaceholderLayer: CALayer?
    private var activeVideoAssetID: String?
    private var compositeVideoLayer: AVPlayerLayer?
    private var compositeVideoHostView: NSView?
    private var retiringCompositePlayer: AVPlayer?
    private var retiringCompositeHostView: NSView?
    private var retiringFrameView: SnoopyFrameSequenceView?
    private var compositeVideoPlaceholderLayer: CALayer?
    private var compositeVideoReadyObservation: NSKeyValueObservation?
    private var compositeBackdropReadyObservation: NSKeyValueObservation?
    private var compositeItemStatusObservation: NSKeyValueObservation?
    private var compositePrerollTimeout: DispatchWorkItem?
    private var compositePlaybackGeneration: UInt64 = 0
    private var compositeAbandonCount = 0
    private static let maxCompositeAbandonRollbacks = 2
    private var compositeTimeline: (ends: [CMTime], roles: [PhasedPieceRole])?
    private var compositeDrawablePoll: (() -> Void)?
    private var visitorPlayer: AVQueuePlayer?
    private var visitorLayer: AVPlayerLayer?
    private var visitorPlaceholderLayer: CALayer?
    private var visitorReadyObservation: NSKeyValueObservation?
    private var visitorHostView: NSView?
    private var visitorSprite: SpriteRecord?
    private var visitorIgnoresSceneOffset = false
    private var visitorIsFullscreenEffect = false
    private var visitorStartDeferred = false
    private var visitorEndObserver: NSObjectProtocol?
    private var visitorFailureObserver: NSObjectProtocol?
    private var visitorItemStatusObservations: [NSKeyValueObservation] = []
    private var transitionPlayers: [AVPlayer] = []
    private var transitionLayers: [CALayer] = []
    private var transitionEndObserver: NSObjectProtocol?
    private var transitionMaskEndObserver: NSObjectProtocol?
    private var transitionHostView: NSView?
    private var retiringTransitionPlayers: [AVPlayer] = []
    private var retiringTransitionHostView: NSView?
    private var holdingCompletedIdleEntrySurface = false
    private var transitionPrerollTimeout: DispatchWorkItem?
    private var transitionStartWorkItem: DispatchWorkItem?
    private var transitionRetryWorkItem: DispatchWorkItem?
    private var transitionPreparationRetryCount = 0
    private static let maxTransitionPreparationRetries = 4
    private var transitionPlaybackGeneration: UInt64 = 0
    private var transitionItemStatusObservations: [NSKeyValueObservation] = []
    private var transitionDrawableObservations: [NSKeyValueObservation] = []
    private var transitionDrawablePoll: (() -> Void)?
    private var idleExitTransitionInProgress = false
    private var idleEntryTransitionInProgress = false
    private var idleEntryRequestedWhileExiting = false
    private var holdingActiveFrameForIdleEntry = false
    private static let idleEntryPreparationLead: TimeInterval = 2.5
    /// A requested Hide leaves its renderers this long to become drawable.
    private static let requestedIdleEntryLead: TimeInterval = 0.75
    private var idleEntryMovieTime: TimeInterval?
    private var idleEntryStartScheduled = false
    private var playerEndObserver: NSObjectProtocol?
    private var playerFailureObserver: NSObjectProtocol?
    private var playerStallObserver: NSObjectProtocol?
    private var playerBoundaryObserver: Any?
    private var watchdogWorkItem: DispatchWorkItem?
    private var advanceWorkItem: DispatchWorkItem?
    private var frameDisplayLink: CVDisplayLink?
    private var frameSequenceURLs: [URL] = []
    private var frameSequenceIndex = 0
    private var frameSequenceGeneration: UInt64 = 0
    private var frameSequenceLastHostTime: UInt64 = 0
    private let frameTickGate = FrameTickGate()
    private var frameSequenceMaxPixelSize = 0
    private var frameSequenceVisitorControlsCompletion = false
    private var frameSequenceDecodeMisses = 0
    private var frameDrawablePoll: (() -> Void)?
    private var frameBackdropReadyObservation: NSKeyValueObservation?
    private var framePrerollTimeout: DispatchWorkItem?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var backgroundColorView: NSView?
    private var halftoneView: NSImageView?
    private var backgroundImageView: NSImageView?
    private var backgroundVideoHostView: NSView?
    private var backgroundVideoLayer: AVPlayerLayer?
    private var backgroundVideoPlayer: AVQueuePlayer?
    private var backgroundVideoLooper: AVPlayerLooper?
    private var backgroundVideoReadyObservation: NSKeyValueObservation?
    private var backgroundVideoPlaceholderLayer: CALayer?
    private var overlayView: NSView?
    private var frameView: SnoopyFrameSequenceView?
    private var backgroundSprite: SpriteRecord?
    private var foregroundSprite: SpriteRecord?
    private var frameGeneration: UInt64 = 0
    private var framePrefetchCount: Int { isPreview ? 2 : 4 }
    private lazy var decodedFrameCache = DecodedFrameCache<CGImage>(
        // Native frames are up to 2880x1620 BGRA (~18 MB each): room for the
        // whole prefetch window.
        byteLimit: (isPreview ? 8 : 96) * 1024 * 1024,
        countLimit: framePrefetchCount
    )
    private let frameDecodeQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "com.dingdangnao.snoopy.frame-decode"
        queue.qualityOfService = .userInitiated
        // One decoder is fast enough to stay ahead of 24 fps and avoids the
        // large CPU spikes caused by two HEIC decoders racing at startup.
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private var memory = SelectionMemory()
    private var seed = UInt64.random(in: UInt64.min...UInt64.max)
    private var isPlaying = false
    private var isStopping = true
    private var currentAssetID: String?
    private var startupFadeView: NSView?
    /// Set by the wallpaper host while the saver or lock screen covers it.
    @objc var hostSuppressesSound = false {
        didSet { if hostSuppressesSound != oldValue { refreshSoundOutput() } }
    }
    private var startupFadeHasBegun = false
    /// Set by the wallpaper host on battery or in Low Power Mode: show still
    /// scenes that change every few minutes instead of animation.
    @objc var hostPowerSaving = false {
        didSet {
            guard hostPowerSaving != oldValue else { return }
            DispatchQueue.main.async { [weak self] in self?.applyPowerSaving() }
        }
    }
    private var stillMode = false
    private var stillView: SnoopyStillSceneView?
    private var retiringStillViews: [SnoopyStillSceneView] = []
    private var stillTimer: Timer?
    private var stillGeneration: UInt64 = 0
    /// "Next scene" presses while still; every display counts them alike,
    /// and one that appears later takes up the count of those it joins.
    private var stillNudges: UInt64 = 0
    private static var unifiedStillNudges: UInt64 = 0
    private let stillSalt = UInt64.random(in: 1...UInt64.max)
    /// The still scene animation resumes in, so leaving is not a cut.
    private var stillResume: StillSceneChoice?
    private var stillExitPoll: Timer?
    private var missingAssetsView: SnoopyMissingAssetsView?
    private var missingAssetsTimer: Timer?
    private let companionUsageID = UUID().uuidString
    private var lastCompanionHeartbeat = Date.distantPast
    private lazy var configurationController = SnoopyConfigurationController()
    private lazy var settingsHandoffController = SnoopySettingsHandoffController()

    @objc(initWithFrame:isPreview:)
    override init?(frame: NSRect, isPreview: Bool) {
        super.init(frame: frame, isPreview: isPreview)
        configureView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureView()
    }

    private func configureView() {
        animationTimeInterval = 1
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        installMemoryPressureHandler()
        loadSelectionMemory()
        loadStore()
    }

    private func installStartupFade() {
        startupFadeView?.removeFromSuperview()
        startupFadeView = nil
        startupFadeHasBegun = false
        // Only the screen saver fades in from black. The desktop wallpaper
        // resumes behind the saver or lock screen, so its first frame
        // appears directly instead of fading in from black after unlock.
        // The wallpaper extension is one playback for the desktop, lock
        // screen and saver; leaving still scenes there must not go black.
        guard isPreview || (!SnoopyCompanionBridge.isCompanion && !Self.hostedByWallpaperExtension) else { return }
        let fade = NSView(frame: bounds)
        fade.autoresizingMask = [.width, .height]
        fade.wantsLayer = true
        fade.layer?.backgroundColor = NSColor.black.cgColor
        fade.layer?.zPosition = 10_000
        fade.alphaValue = 1
        addSubview(fade, positioned: .above, relativeTo: nil)
        startupFadeView = fade
    }

    private func revealStartupFadeIfNeeded() {
        guard !startupFadeHasBegun, let fade = startupFadeView else { return }
        startupFadeHasBegun = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 1.0
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            fade.animator().alphaValue = 0
        } completionHandler: { [weak self, weak fade] in
            DispatchQueue.main.async {
                guard let self, let fade, self.startupFadeView === fade else { return }
                fade.removeFromSuperview()
                self.startupFadeView = nil
            }
        }
    }

    // legacyScreenSaver can start replacement views without stopping the old ones.
    private struct LiveSaver {
        weak var view: SnoopySaverView?
    }
    private static var liveSavers: [LiveSaver] = []

    private func retireReplacedSavers() {
        guard !isPreview, !hostedAsDesktop, !Self.hostedByWallpaperExtension,
              !SnoopyCompanionBridge.isCompanion,
              ProcessInfo.processInfo.processName == "legacyScreenSaver" else { return }
        Self.liveSavers.removeAll { $0.view === self || $0.view?.isStopping != false }
        let capacity = max(1, NSScreen.screens.count)
        while Self.liveSavers.count >= capacity {
            // Screen coordinates can be unavailable in the remote host.
            let index = Self.liveSavers.firstIndex { $0.view?.bounds.size == bounds.size } ?? 0
            let previous = Self.liveSavers.remove(at: index).view
            previous?.stopAnimation()
        }
        Self.liveSavers.append(LiveSaver(view: self))
    }

    override func startAnimation() {
        guard isStopping else { return }
        super.startAnimation()
        installMemoryPressureHandler()
        isStopping = false
        soundSuppressed = false
        animationGeneration &+= 1
        observeScreenSaverStop()
        retireReplacedSavers()
        observeDisplaySleep()
        resetPlaybackSession()
        // A stopped or newly-created view may outlive an externally removed pack.
        loadStore()
        guard store != nil else {
            showMissingAssets()
            startMissingAssetsMonitoring()
            return
        }
        beginAvailablePlayback()
    }

    /// loginwindow posts willstop when the saver is dismissed, but the macOS 14+
    /// legacyScreenSaver host can keep views animating for some time without
    /// calling stopAnimation. Stop decoding and release display leadership
    /// shortly after. Previews and the companion's desktop views are not part of it.
    private func observeScreenSaverStop() {
        guard !isPreview, !SnoopyCompanionBridge.isCompanion, screenSaverStopObserver == nil else { return }
        refreshDesktopHosting()
        observePresentation()
        screenSaverStopObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.screenSaverWillStopNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.refreshDesktopHosting()
            if self.hostedAsDesktop {
                // The desktop goes on behind the dismissed saver; only its sound
                // setting changes.
                guard self.hostPresentationMode == nil else { return }
                self.systemSaverActive = false
                self.refreshSoundOutput()
                return
            }
            let generation = self.animationGeneration
            // The picture may linger for the dismissal fade; sound may not.
            self.soundSuppressed = true
            self.refreshSoundOutput()
            // Let the system's dismissal fade finish over the current frame.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, !self.isStopping, self.animationGeneration == generation else { return }
                NSLog("SnoopyTVScreenSaver: screen saver stopped without stopAnimation; stopping playback")
                self.stopAnimation()
            }
        }
    }

    /// Set by the wallpaper extension, whose views are always the desktop
    /// picture and also serve the lock screen and the screen saver.
    static var hostedByWallpaperExtension = false

    /// Set by the wallpaper extension from WallpaperAgent's presentation
    /// mode: "default" (desktop), "locked" or "idle" (screen saver). Once
    /// set, it decides what is showing instead of the system notifications,
    /// which can arrive after the change.
    /// The display a host that draws without a window on screen shows.
    var hostDisplayID: CGDirectDisplayID?
    @objc var hostPresentationMode: String? {
        didSet {
            guard hostPresentationMode != oldValue, let mode = hostPresentationMode else { return }
            systemSaverActive = mode == "idle"
            screenLocked = mode == "locked"
            refreshSoundOutput()
        }
    }

    private func refreshDesktopHosting() {
        let hosted = !isPreview && !SnoopyCompanionBridge.isCompanion
            && (Self.hostedByWallpaperExtension
                || SystemDesktopHosting.showsAsDesktop(module: Bundle(for: SnoopySaverView.self).bundleURL))
        guard hosted != hostedAsDesktop else { return }
        hostedAsDesktop = hosted
        NSLog("SnoopyTVScreenSaver: %@", hosted ? "shown as the desktop picture" : "shown as the screen saver only")
    }

    /// The desktop, the screen saver and the lock screen share the view while
    /// it is the desktop picture; the sound setting follows what is showing.
    private func observePresentation() {
        guard presentationObservers.isEmpty else { return }
        if hostPresentationMode == nil { screenLocked = SystemDesktopHosting.screenIsLocked }
        let center = DistributedNotificationCenter.default()
        let updates: [(Notification.Name, (SnoopySaverView) -> Void)] = [
            (Self.screenSaverDidStartNotification, { $0.systemSaverActive = true }),
            (Self.screenLockedNotification, { $0.screenLocked = true }),
            (Self.screenUnlockedNotification, { $0.screenLocked = false; $0.systemSaverActive = false }),
        ]
        for (name, update) in updates {
            presentationObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self, self.hostPresentationMode == nil else { return }
                update(self)
                if self.hostedAsDesktop { self.refreshSoundOutput() }
            })
        }
    }

    private func stopObservingPresentation() {
        presentationObservers.forEach(DistributedNotificationCenter.default().removeObserver)
        presentationObservers.removeAll()
    }

    /// Desktop sound follows the wallpaper setting, as the companion's
    /// desktop does; the screen saver and the lock screen follow the saver's.
    private var showsDesktopOnly: Bool {
        SnoopyCompanionBridge.isCompanion || (hostedAsDesktop && !systemSaverActive && !screenLocked)
    }

    private func beginAvailablePlayback() {
        missingAssetsTimer?.invalidate()
        missingAssetsTimer = nil
        missingAssetsView?.removeFromSuperview()
        missingAssetsView = nil
        if hostPowerSaving, enterStillMode(fadeDuration: 0) { return }
        installStartupFade()
        refreshWeatherIfNeeded()
        startDisplaySynchronization()
        if displayCoordinator == nil {
            cancelPendingAdvance()
            playNext()
        }
    }

    // MARK: Power saving: still scenes

    /// Normal playback has been torn down under the still scene.
    private var normalPlaybackSuspended = false

    private var stillInterval: TimeInterval {
        ProcessInfo.processInfo.environment["SNOOPY_TEST_STILL_SECONDS"].flatMap(Double.init)
            .map { max(5, $0) } ?? StillScenePlanner.interval
    }

    private lazy var stillHalftoneImage: CGImage? = halftoneImageURL()
        .flatMap { CGImageSourceCreateWithURL($0 as CFURL, nil) }
        .flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }

    private func applyPowerSaving() {
        guard !isStopping, store != nil, missingAssetsView == nil else { return }
        if hostPowerSaving, !stillMode {
            enterStillMode(fadeDuration: 1)
        } else if !hostPowerSaving, stillMode {
            exitStillMode()
        }
    }

    @discardableResult
    private func enterStillMode(fadeDuration: TimeInterval) -> Bool {
        guard let store else { return false }
        stillExitPoll?.invalidate()
        stillExitPoll = nil
        if usesUnifiedDisplays { stillNudges = max(stillNudges, Self.unifiedStillNudges) }
        // Settle into the room already on screen; the planned scenes take
        // over at the next boundary.
        let choice = stillView?.choice ?? currentStillChoice() ?? plannedStillChoice(store: store)
        guard let choice, let view = makeStillView(choice, store: store) else {
            NSLog("SnoopyTVScreenSaver: no still scene available; power saving keeps animating")
            return false
        }
        stillMode = true
        NSLog("SnoopyTVScreenSaver: power saving on; still scene %@+%@", choice.idleSceneID, choice.basePoseID)
        showStill(view, fadeDuration: fadeDuration)
        scheduleStillRotation(minimumDelay: stillInterval / 2)
        return true
    }

    private func exitStillMode() {
        stillMode = false
        stillTimer?.invalidate()
        stillTimer = nil
        // A fade that has not finished must not tear the animation down.
        stillGeneration &+= 1
        NSLog("SnoopyTVScreenSaver: power saving off")
        guard normalPlaybackSuspended, let still = stillView else {
            // The animation never stopped: let it show through again.
            fadeOutStills(duration: 0.6)
            return
        }
        normalPlaybackSuspended = false
        stillResume = still.choice
        resetPlaybackSession()
        beginAvailablePlayback()
        // The animation mounts its surfaces above the still scene, starting
        // from the same room and pose. Keep the still underneath until then,
        // so a slow start never shows the black root layer.
        let startedAt = ProcessInfo.processInfo.systemUptime
        var mountedAt: TimeInterval?
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] timer in
            guard let self, !self.stillMode, !self.isStopping else { timer.invalidate(); return }
            let now = ProcessInfo.processInfo.systemUptime
            if mountedAt == nil, self.isPlaying, self.hasMountedNormalIdleSurface || self.playerLayer != nil {
                mountedAt = now
            }
            if let mountedAt, now - mountedAt >= 1 {
                self.removeStills()
            } else if now - startedAt < 60 {
                return
            }
            timer.invalidate()
            if self.stillExitPoll === timer { self.stillExitPoll = nil }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        stillExitPoll = timer
    }

    /// Stopping the view: no fades, nothing left behind.
    private func endStillMode() {
        stillMode = false
        normalPlaybackSuspended = false
        stillTimer?.invalidate()
        stillTimer = nil
        stillExitPoll?.invalidate()
        stillExitPoll = nil
        stillGeneration &+= 1
        stillResume = nil
        removeStills()
    }

    private func removeStills() {
        stillView?.removeFromSuperview()
        stillView = nil
        retiringStillViews.forEach { $0.removeFromSuperview() }
        retiringStillViews.removeAll()
    }

    private func fadeOutStills(duration: TimeInterval) {
        let views = [stillView].compactMap { $0 } + retiringStillViews
        stillView = nil
        retiringStillViews.removeAll()
        guard !views.isEmpty else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            views.forEach { $0.animator().alphaValue = 0 }
        } completionHandler: {
            DispatchQueue.main.async { views.forEach { $0.removeFromSuperview() } }
        }
    }

    /// Fades `view` in above everything; once it covers the screen the
    /// animation underneath (or the previous still scene) is released.
    private func showStill(_ view: SnoopyStillSceneView, fadeDuration: TimeInterval) {
        stillGeneration &+= 1
        let generation = stillGeneration
        if let previous = stillView { retiringStillViews.append(previous) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.alphaValue = fadeDuration > 0 ? 0 : 1
        addSubview(view, positioned: .above, relativeTo: nil)
        CATransaction.commit()
        stillView = view
        let finish = { [weak self] in
            guard let self, self.stillGeneration == generation, self.stillMode else { return }
            self.retiringStillViews.forEach { $0.removeFromSuperview() }
            self.retiringStillViews.removeAll()
            self.suspendNormalPlayback()
        }
        guard fadeDuration > 0 else { finish(); return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = fadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            view.animator().alphaValue = 1
        } completionHandler: {
            DispatchQueue.main.async(execute: finish)
        }
    }

    private func suspendNormalPlayback() {
        guard !normalPlaybackSuspended else { return }
        normalPlaybackSuspended = true
        cancelPendingAdvance()
        stopDisplaySynchronization()
        cleanCurrentPlayback()
        retirePreviousPlaybackSurfaces()
        setAmbientScene(nil, context: nil, fadeDuration: 0.3)
        SnoopyAudioFocus.release(self)
        frameDecodeQueue.cancelAllOperations()
        decodedFrameCache.invalidate(clearCache: true)
        idleBackdropImage = nil
        mediaDurations.removeAll()
        urlAssetCache.removeAll()
        startupFadeView?.removeFromSuperview()
        startupFadeView = nil
        layer?.backgroundColor = NSColor.black.cgColor
    }

    private func scheduleStillRotation(minimumDelay: TimeInterval = 0) {
        stillTimer?.invalidate()
        let next = StillScenePlanner.nextChange(after: Date(), interval: stillInterval, minimumDelay: minimumDelay)
        let timer = Timer(fire: next.addingTimeInterval(0.05), interval: 0, repeats: false) { [weak self] _ in
            guard let self, self.stillMode, !self.isStopping else { return }
            self.showPlannedStill(fadeDuration: 1.5)
            self.scheduleStillRotation()
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        stillTimer = timer
    }

    private func showPlannedStill(fadeDuration: TimeInterval) {
        guard let store else { return }
        guard let choice = plannedStillChoice(store: store), choice != stillView?.choice,
              let view = makeStillView(choice, store: store) else { return }
        NSLog("SnoopyTVScreenSaver: still scene %@+%@", choice.idleSceneID, choice.basePoseID)
        showStill(view, fadeDuration: fadeDuration)
    }

    /// The IdleScene and pose playing now, when it can be shown still.
    private func currentStillChoice() -> StillSceneChoice? {
        guard let idleID = sessionState.currentIdleSceneID,
              let poseID = sessionState.currentBasePoseID ?? pendingBasePoseID,
              let idle = playbackGraph?.assetsByID[idleID], firstHEICName(in: idle) != nil,
              playbackGraph?.assetsByID[poseID]?.kind == "characterBasePose" else { return nil }
        return StillSceneChoice(idleSceneID: idleID, paletteID: currentPaletteAssetID, basePoseID: poseID)
    }

    private func plannedStillChoice(store: AssetStore) -> StillSceneChoice? {
        let context = currentContext()
        refreshPlaybackAssets(store, on: context.date)
        let eligible = eligiblePlayable
        let policy = SelectionPolicy()
        let memory = SelectionMemory()
        let scenes = policy.weightedAssets(
            from: eligible.filter { $0.kind == "idleScene" && firstHEICName(in: $0) != nil },
            context: context, memory: memory, pool: "idleScenes")
        let poses = policy.weightedAssets(
            from: eligible.filter { $0.kind == "characterBasePose" },
            context: context, memory: memory, pool: "basePoses")
        let allPalettes = eligiblePalettes
        // Displays showing one scene share the plan; others each pick their own.
        let salt = (usesUnifiedDisplays ? 0 : stillSalt) ^ (stillNudges &* 0xA24B_AED4_963E_E407)
        return StillScenePlanner.choice(
            slot: StillScenePlanner.slot(at: context.date, interval: stillInterval), salt: salt,
            avoiding: stillView?.choice.idleSceneID,
            idleScenes: scenes,
            palettes: { idle in
                var palettes = allPalettes
                let related = palettes.filter { $0.scenePalette?.parentIdleSceneIDs?.contains(idle.id) == true }
                if !related.isEmpty { palettes = related }
                let excluded = Set(idle.idleScene?.exclusions?.excludedPalettes ?? [])
                palettes.removeAll { excluded.contains($0.id) }
                return policy.weightedAssets(from: palettes, context: context, memory: memory, pool: "palettes")
            },
            basePoses: poses
        )
    }

    private func stillPixelSize(for sprite: SpriteRecord?) -> Int {
        maximumPixelSize(for: sprite)
    }

    private func makeStillView(_ choice: StillSceneChoice, store: AssetStore) -> SnoopyStillSceneView? {
        guard let graph = playbackGraph, let idle = graph.assetsByID[choice.idleSceneID],
              let pose = graph.assetsByID[choice.basePoseID],
              let directory = try? store.url(for: idle),
              let backdropName = firstHEICName(in: idle) else { return nil }
        let backdropSprite = idle.sprites.first
        guard let backdrop = decodedCGImage(at: directory.appendingPathComponent(backdropName),
                                            maxPixelSize: stillPixelSize(for: backdropSprite)) else { return nil }
        // The first frame of the base pose's loop: where its animation
        // starts again when power saving ends.
        let poseSprite = pose.sprites.first { $0.spriteType == "frameSequence" }
        let character = phasedFrameURLs(for: pose, store: store, minimumDuration: 0).first
            .flatMap { decodedCGImage(at: $0, maxPixelSize: stillPixelSize(for: poseSprite)) }
        let palette = colors(ofPalette: choice.paletteID.flatMap { graph.assetsByID[$0] }, store: store)
        return SnoopyStillSceneView(
            frame: bounds, choice: choice, background: palette.background, overlay: palette.overlay,
            halftone: stillHalftoneImage, backdrop: (backdrop, backdropSprite),
            character: character.map { ($0, poseSprite) }, sceneOffset: idle.idleScene?.sceneOffset
        )
    }

    private func showMissingAssets() {
        startupFadeView?.removeFromSuperview()
        startupFadeView = nil
        startupFadeHasBegun = false
        layer?.backgroundColor = NSColor.black.cgColor
        guard missingAssetsView == nil else { return }
        let message = SnoopyMissingAssetsView(frame: bounds, destination: AssetPackSupport.placementDirectory)
        message.autoresizingMask = [.width, .height]
        addSubview(message, positioned: .above, relativeTo: nil)
        missingAssetsView = message
    }

    private func startMissingAssetsMonitoring() {
        guard missingAssetsTimer == nil else { return }
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, !self.isStopping else { return }
            self.loadStore()
            guard self.store != nil else { return }
            self.resetPlaybackSession()
            self.beginAvailablePlayback()
        }
        timer.tolerance = 1
        missingAssetsTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func resetPlaybackSession() {
        seed = UInt64.random(in: UInt64.min...UInt64.max)
        sessionState = PlaybackSessionState()
        pendingBasePoseID = nil
        pendingCharacterAssetIDs.removeAll()
        pendingOutroAssetID = nil
        pendingIdleEntrySequence = nil
        pendingSceneStages.removeAll()
        currentPaletteAssetID = nil
        currentSceneOffset = nil
        lastRevealTransitionPoseID = nil
        consecutiveTransitionsPreventingIdleSceneChange = 0
        idleSceneStartedAt = nil
        idleSceneAnimationCount = 0
        visitorScheduleTimes.removeAll()
        nextVisitorScheduleIndex = 0
        idleSceneChangeRequested = false
        nextActionRequested = false
        hasPlayedInitialActiveScene = false
        holdingActiveFrameForIdleEntry = false
        synchronizedContext = nil
        synchronizedDecisionUptime = nil
        deferredDisplaySnapshot = nil
        awaitingDisplayRestart = false
        if let resume = stillResume {
            // Continue in the room the still scene showed, from the pose it
            // showed, rather than opening with an ActiveScene.
            beginIdleScene(resume.idleSceneID)
            sessionState.currentBasePoseID = resume.basePoseID
            currentPaletteAssetID = resume.paletteID
            hasPlayedInitialActiveScene = true
        }
    }

    private func startDisplaySynchronization() {
        guard !isPreview else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.updateDisplaySynchronization()
        }
        timer.tolerance = 0.025
        displaySyncTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        displaySyncObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.displaySyncNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.updateDisplaySynchronization() }
        // Join before the first poll. Displays started together then share
        // one fresh session; polling at once made the first display lead a
        // session and restart it when the next display joined a moment later.
        if usesUnifiedDisplays, displayCoordinator == nil,
           let coordinator = try? makeDisplayCoordinator() {
            lastDisplaySyncAttempt = .now
            displayCoordinator = coordinator
        }
        DispatchQueue.main.async { [weak self] in self?.updateDisplaySynchronization() }
    }

    private func makeDisplayCoordinator() throws -> SharedDisplayCoordinator {
        displayJoinRequestedAt = ProcessInfo.processInfo.systemUptime
        return try SharedDisplayCoordinator(
            directory: SharedDisplayCoordinator.playbackDirectory(
                preferred: SnoopyCompanionBridge.runtimeRoot.appendingPathComponent("DisplayPlayback")
            ),
            group: SnoopyCompanionBridge.isCompanion ? "wallpaper" : "screensaver",
            prefersLeadership: isOnMainDisplay
        )
    }

    /// Once the leader's ActiveScene movie or composited character plays,
    /// record where it stands so a display connected during it can start
    /// there instead of waiting for the next scene.
    private func anchorActiveVideoIfNeeded() {
        guard let coordinator = displayCoordinator, coordinator.isLeader,
              !displaySyncRevision.isEmpty, anchoredDisplayRevision != displaySyncRevision,
              var snapshot = publishedDisplaySnapshot, snapshot.event == .advance,
              // An ActiveScene movie already runs under its Reveal.
              playerLayer != nil || (compositeVideoLayer != nil && transitionHostView == nil),
              let player, player.rate > 0,
              // The player reports its rate before its clock moves; a time
              // read then lags and a joining display would run ahead.
              let timebase = player.currentItem?.timebase, CMTimebaseGetRate(timebase) > 0 else { return }
        let movieTime = CMTimebaseGetTime(timebase).seconds
        guard movieTime.isFinite, movieTime > 0.3 else { return }
        anchoredDisplayRevision = displaySyncRevision
        snapshot.activeVideoAnchor = ActiveVideoAnchor(movieTime: movieTime,
                                                       uptime: ProcessInfo.processInfo.systemUptime)
        snapshot.layerAnchor = currentLayerAnchor()
        try? coordinator.amend(JSONEncoder().encode(snapshot))
    }

    /// The background loop and visitor this display shows now.
    private func currentLayerAnchor() -> LayerAnchor? {
        var anchor = LayerAnchor(uptime: ProcessInfo.processInfo.systemUptime)
        if let background = backgroundVideoPlayer, background.rate > 0,
           let url = (background.currentItem?.asset as? AVURLAsset)?.url {
            let time = background.currentTime().seconds
            if time.isFinite {
                anchor.backgroundPath = url.path
                anchor.backgroundTime = time
            }
        }
        if let current = currentVisitorPlan, let visitor = visitorPlayer, !visitor.items().isEmpty {
            let plan = current.plan
            let time = visitor.currentTime().seconds
            anchor.visitor = VisitorAnchor(
                assetID: plan.assetID, paths: plan.media.urls.map(\.path), sprite: plan.media.sprite,
                ignoresSceneOffset: plan.ignoresSceneOffset, isFullscreenEffect: plan.isFullscreenEffect,
                isBackgroundPlane: plan.isBackgroundPlane,
                itemIndex: max(0, plan.media.urls.count - visitor.items().count),
                itemTime: time.isFinite ? time : 0, finishesPlayback: current.finishesPlayback)
        }
        return anchor.backgroundPath == nil && anchor.visitor == nil ? nil : anchor
    }

    /// The main display (the one with the menu bar) leads Unified Displays.
    private var isOnMainDisplay: Bool {
        // The wallpaper extension's window is never on a screen; its host
        // names the display.
        if let hostDisplayID { return hostDisplayID == CGMainDisplayID() }
        guard let number = window?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { return true }
        return number.uint32Value == CGMainDisplayID()
    }

    private var displaySessionIsEstablished: Bool {
        guard let started = displaySessionStartedAt else { return false }
        return ProcessInfo.processInfo.systemUptime - started >= Self.displaySessionJoinWindow
    }

    /// A follower in step with the session it followed can lead it on.
    private var canContinueDisplaySession: Bool {
        displaySessionStartedAt != nil && !displaySyncRevision.isEmpty && !awaitingDisplayRestart
    }

    private func stopDisplaySynchronization() {
        displaySyncTimer?.invalidate()
        displaySyncTimer = nil
        if let displaySyncObserver { DistributedNotificationCenter.default().removeObserver(displaySyncObserver) }
        displaySyncObserver = nil
        displayCoordinator?.stop()
        displayCoordinator = nil
        displaySyncRevision = ""
        synchronizedContext = nil
        synchronizedDecisionUptime = nil
        deferredDisplaySnapshot = nil
        awaitingDisplayRestart = false
        lastDisplaySyncAttempt = .distantPast
        displaySessionStartedAt = nil
        publishedDisplaySnapshot = nil
        anchoredDisplayRevision = ""
    }

    private func updateDisplaySynchronization() {
        guard !isStopping, !applyingDisplaySnapshot else { return }
        guard usesUnifiedDisplays else {
            if displayCoordinator != nil {
                displayCoordinator?.stop()
                displayCoordinator = nil
                displaySyncRevision = ""
                displaySessionStartedAt = nil
                lastDisplaySyncAttempt = .distantPast
                cancelPendingAdvance()
                cleanCurrentPlayback()
                resetPlaybackSession()
                playNext()
            }
            return
        }
        do {
            if displayCoordinator == nil {
                guard Date().timeIntervalSince(lastDisplaySyncAttempt) >= 5 else { return }
                lastDisplaySyncAttempt = .now
                displayCoordinator = try makeDisplayCoordinator()
                cancelPendingAdvance()
            }
            // The leader asks for a restart itself when its playback fails.
            anchorActiveVideoIfNeeded()
            let restartsForJoiners = !displaySessionIsEstablished || awaitingDisplayRestart
            guard let update = try displayCoordinator?.poll(restartingSession: restartsForJoiners) else { return }
            if update.restartRequested, update.isLeader {
                if update.tookLeadership, canContinueDisplaySession {
                    // The leading display went away: carry on with the scene
                    // this one already shows. Its own boundaries now decide;
                    // one already passed is picked up by animateOneFrame.
                    NSLog("SnoopyTVScreenSaver: took display leadership; continuing session")
                    synchronizedContext = nil
                    synchronizedDecisionUptime = nil
                    return
                }
                if !update.tookLeadership, !restartsForJoiners {
                    // The joining display follows from the next decision.
                    NSLog("SnoopyTVScreenSaver: display joining; it follows from the next scene")
                    return
                }
                // Displays starting together begin one session. This also
                // recovers ownership when its previous host exits mid-start.
                cancelPendingAdvance()
                cleanCurrentPlayback()
                resetPlaybackSession()
                displaySessionID = UUID().uuidString
                displaySyncRevision = ""
                displaySessionStartedAt = ProcessInfo.processInfo.systemUptime
                playNext()
            } else if !update.isLeader, let payload = update.payload {
                let snapshot = try JSONDecoder().decode(DisplayPlaybackSnapshot.self, from: payload)
                applyDisplaySnapshot(snapshot, revision: update.revision)
            }
        } catch {
            // A sandbox denying the shared directory must not black out the
            // saver. Retry coordination later while local playback continues.
            NSLog("SnoopyTVScreenSaver: display coordination unavailable; retrying")
            displayCoordinator?.stop()
            displayCoordinator = nil
            displaySyncRevision = ""
            displaySessionStartedAt = nil
            synchronizedContext = nil
            synchronizedDecisionUptime = nil
            if !isPlaying { scheduleNext(after: 0.05) }
        }
    }

    private func publishDisplaySnapshot(
        _ event: DisplayPlaybackSnapshot.Event, requestedIdleEntryMovieTime: TimeInterval? = nil
    ) {
        guard let coordinator = displayCoordinator, coordinator.isLeader else { return }
        synchronizedContext = nil
        let context = currentContext()
        let uptime = ProcessInfo.processInfo.systemUptime
        var snapshot = DisplayPlaybackSnapshot(
            event: event, sessionID: displaySessionID, previousRevision: displaySyncRevision,
            context: context, uptime: uptime,
            seed: seed, memory: memory, sessionState: sessionState,
            pendingBasePoseID: pendingBasePoseID, pendingCharacterAssetIDs: pendingCharacterAssetIDs,
            pendingIdleEntrySequence: pendingIdleEntrySequence, pendingSceneStages: pendingSceneStages,
            currentPaletteAssetID: currentPaletteAssetID, lastRevealTransitionPoseID: lastRevealTransitionPoseID,
            consecutiveTransitionsPreventingIdleSceneChange: consecutiveTransitionsPreventingIdleSceneChange,
            idleSceneStartedAt: idleSceneStartedAt, idleSceneTargetDuration: idleSceneTargetDuration,
            idleSceneAnimationCount: idleSceneAnimationCount, idleSceneTargetAnimationCount: idleSceneTargetAnimationCount,
            visitorScheduleTimes: visitorScheduleTimes, nextVisitorScheduleIndex: nextVisitorScheduleIndex,
            idleSceneChangeRequested: idleSceneChangeRequested, hasPlayedInitialActiveScene: hasPlayedInitialActiveScene,
            holdingActiveFrameForIdleEntry: holdingActiveFrameForIdleEntry,
            pendingOutroAssetID: pendingOutroAssetID, requestedIdleEntryMovieTime: requestedIdleEntryMovieTime
        )
        snapshot.layerAnchor = currentLayerAnchor()
        snapshot.nextActionRequested = nextActionRequested
        synchronizedContext = context
        synchronizedDecisionUptime = uptime
        publishedDisplaySnapshot = snapshot
        do {
            displaySyncRevision = try coordinator.publish(JSONEncoder().encode(snapshot))
            DistributedNotificationCenter.default().postNotificationName(
                Self.displaySyncNotification, object: nil, userInfo: nil, deliverImmediately: true
            )
        } catch {
            NSLog("SnoopyTVScreenSaver: could not share playback decision")
        }
    }

    @discardableResult
    private func requestDisplayRestart() -> Bool {
        guard let displayCoordinator else { return false }
        // The leader may consume our request and publish more than once before
        // this view polls. The restart is then missed, and only a new request
        // can recover. Without one, a follower rejects every later decision
        // and freezes while the other displays keep playing.
        if !awaitingDisplayRestart || !displayCoordinator.hasPendingRestartRequest() {
            if !awaitingDisplayRestart { displayJoinRequestedAt = ProcessInfo.processInfo.systemUptime }
            try? displayCoordinator.requestRestart()
        }
        awaitingDisplayRestart = true
        cancelPendingAdvance()
        return true
    }

    private func applyDisplaySnapshot(_ snapshot: DisplayPlaybackSnapshot, revision: String) {
        // An amended decision this display has already applied.
        guard !isStopping, revision != displaySyncRevision else { return }
        let beginsSession = snapshot.previousRevision.isEmpty
        let followsCurrent = snapshot.sessionID == displaySessionID
            && snapshot.previousRevision == displaySyncRevision
        // A display that has not followed yet, or lost step, takes the
        // session up at a decision made after it asked: a new session, or the
        // next scene of a running one. A Hide needs the movie it covers.
        let joining = displaySyncRevision.isEmpty || awaitingDisplayRestart
        var joinAnchor: ActiveVideoAnchor?
        if joining, snapshot.uptime < displayJoinRequestedAt {
            // Only a movie already playing can be joined part way through.
            guard snapshot.event == .advance, let anchor = snapshot.activeVideoAnchor else { return }
            joinAnchor = anchor
        }
        let joinsSession = joining && (beginsSession || snapshot.event == .advance)
        guard joinsSession || (!joining && (beginsSession || followsCurrent)) else {
            // Notifications can coalesce while a screen is decoding. Never
            // apply a transition against a renderer from an older decision.
            if !joining { requestDisplayRestart() }
            deferredDisplaySnapshot = nil
            return
        }
        // A slower screen may still be revealing the movie when the leader
        // enters Hide, or still finishing Hide when the leader advances to
        // the next composite. Apply that decision after the local transition
        // restores its surface instead of hard-cutting mid-wipe.
        if !joining {
            if snapshot.event == .idleEntry, idleExitTransitionInProgress {
                deferredDisplaySnapshot = (snapshot, revision)
                return
            }
            if snapshot.event == .advance, idleEntryTransitionInProgress {
                deferredDisplaySnapshot = (snapshot, revision)
                return
            }
        }
        deferredDisplaySnapshot = nil
        applyingDisplaySnapshot = true
        defer { applyingDisplaySnapshot = false }
        cancelPendingAdvance()
        if joining || displaySessionID != snapshot.sessionID {
            cleanCurrentPlayback()
            resetPlaybackSession()
            displaySessionID = snapshot.sessionID
            displaySessionStartedAt = ProcessInfo.processInfo.systemUptime
        }
        displaySyncRevision = revision
        synchronizedContext = snapshot.context
        synchronizedDecisionUptime = snapshot.uptime
        seed = snapshot.seed
        memory = snapshot.memory
        sessionState = snapshot.sessionState
        pendingBasePoseID = snapshot.pendingBasePoseID
        pendingCharacterAssetIDs = snapshot.pendingCharacterAssetIDs
        pendingOutroAssetID = snapshot.pendingOutroAssetID
        pendingIdleEntrySequence = snapshot.pendingIdleEntrySequence
        pendingSceneStages = snapshot.pendingSceneStages
        currentPaletteAssetID = snapshot.currentPaletteAssetID
        lastRevealTransitionPoseID = snapshot.lastRevealTransitionPoseID
        consecutiveTransitionsPreventingIdleSceneChange = snapshot.consecutiveTransitionsPreventingIdleSceneChange
        idleSceneStartedAt = snapshot.idleSceneStartedAt
        idleSceneTargetDuration = snapshot.idleSceneTargetDuration
        idleSceneAnimationCount = snapshot.idleSceneAnimationCount
        idleSceneTargetAnimationCount = snapshot.idleSceneTargetAnimationCount
        visitorScheduleTimes = snapshot.visitorScheduleTimes
        nextVisitorScheduleIndex = snapshot.nextVisitorScheduleIndex
        idleSceneChangeRequested = snapshot.idleSceneChangeRequested
        nextActionRequested = snapshot.nextActionRequested ?? false
        hasPlayedInitialActiveScene = snapshot.hasPlayedInitialActiveScene
        holdingActiveFrameForIdleEntry = snapshot.holdingActiveFrameForIdleEntry
        switch snapshot.event {
        case .advance:
            joinVideoAnchor = joinAnchor
            joinLayerAnchor = joining ? snapshot.layerAnchor : nil
            defer { joinVideoAnchor = nil; joinLayerAnchor = nil }
            playNext()
        case .idleEntry:
            guard playerLayer != nil else {
                requestDisplayRestart()
                return
            }
            isPlaying = true
            beginPendingIdleEntryTransition(at: snapshot.requestedIdleEntryMovieTime)
        }
    }

    override func stopAnimation() {
        isStopping = true
        endStillMode()
        if let screenSaverStopObserver { DistributedNotificationCenter.default().removeObserver(screenSaverStopObserver) }
        screenSaverStopObserver = nil
        stopObservingPresentation()
        missingAssetsTimer?.invalidate()
        missingAssetsTimer = nil
        stopDisplaySynchronization()
        startupFadeView?.removeFromSuperview()
        startupFadeView = nil
        startupFadeHasBegun = false
        SnoopyCompanionBridge.setUsage(id: companionUsageID, active: false, kind: isPreview ? "preview" : "screensaver")
        cancelPendingAdvance()
        cleanCurrentPlayback()
        setAmbientScene(nil, context: nil, fadeDuration: 0.3)
        SnoopyAudioFocus.release(self)
        stopObservingDisplaySleep()
        idleBackdropImage = nil
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        super.stopAnimation()
    }

    deinit {
        missingAssetsTimer?.invalidate()
        displaySyncTimer?.invalidate()
        stillTimer?.invalidate()
        stillExitPoll?.invalidate()
        if let displaySyncObserver { DistributedNotificationCenter.default().removeObserver(displaySyncObserver) }
        if let screenSaverStopObserver { DistributedNotificationCenter.default().removeObserver(screenSaverStopObserver) }
        presentationObservers.forEach(DistributedNotificationCenter.default().removeObserver)
        displayCoordinator?.stop()
        frameTickGate.stop()
        ambientAudio.stop(fadeDuration: 0)
        teardownPlayer(frameAudioPlayer)
        displaySleepObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        if let soundSettingsObserver { DistributedNotificationCenter.default().removeObserver(soundSettingsObserver) }
        if let frameDisplayLink { CVDisplayLinkStop(frameDisplayLink) }
        SnoopyCompanionBridge.setUsage(id: companionUsageID, active: false, kind: isPreview ? "preview" : "screensaver")
        advanceWorkItem?.cancel()
        watchdogWorkItem?.cancel()
        framePrerollTimeout?.cancel()
        compositePrerollTimeout?.cancel()
        transitionPrerollTimeout?.cancel()
        transitionStartWorkItem?.cancel()
        transitionRetryWorkItem?.cancel()
        frameDecodeQueue.cancelAllOperations()
        decodedFrameCache.invalidate(clearCache: true)
        memoryPressureSource?.cancel()
        if let observer = playerBoundaryObserver { player?.removeTimeObserver(observer) }
        for observer in [playerEndObserver, playerFailureObserver, playerStallObserver,
                         visitorEndObserver, visitorFailureObserver,
                         transitionEndObserver, transitionMaskEndObserver].compactMap({ $0 }) {
            NotificationCenter.default.removeObserver(observer)
        }
        visitorItemStatusObservations.removeAll()
        [player, retiringCompositePlayer, visitorPlayer, backgroundVideoPlayer]
            .compactMap { $0 }.forEach { teardownPlayer($0) }
        (transitionPlayers + retiringTransitionPlayers).forEach { teardownPlayer($0) }
    }

    private func finite(_ seconds: Double?) -> Double {
        guard let seconds, seconds.isFinite else { return -1 }
        return seconds
    }

    /// Read by the host and smoke harness without retaining player objects.
    @objc var playbackDiagnostics: NSDictionary {
        let stats = decodedFrameCache.statistics
        let allPlayers = [player, retiringCompositePlayer, visitorPlayer, backgroundVideoPlayer]
            .compactMap { $0 } + transitionPlayers + retiringTransitionPlayers
        return [
            "stopped": isStopping,
            "assetsAvailable": store != nil,
            "missingAssetsVisible": missingAssetsView != nil,
            "missingAssetsMonitoring": missingAssetsTimer != nil,
            "unifiedDisplaysEnabled": usesUnifiedDisplays,
            "displaySyncRole": displayCoordinator.map { $0.isLeader ? "leader" : "follower" } ?? "independent",
            "displaySyncRevision": displaySyncRevision,
            "displaySessionID": displayCoordinator == nil ? "" : displaySessionID,
            "movieTime": playerLayer == nil && compositeVideoLayer == nil ? -1 : finite(player?.currentTime().seconds),
            "backgroundTime": finite(backgroundVideoPlayer?.currentTime().seconds),
            "visitorID": currentVisitorPlan?.plan.assetID ?? "",
            "visitorTime": visitorPlayer.map { player in
                Double(max(0, (currentVisitorPlan?.plan.media.urls.count ?? 0) - player.items().count)) * 1000
                    + finite(player.currentTime().seconds)
            } ?? -1,
            "displaySyncDirectory": displayCoordinator?.coordinationDirectory.path ?? "",
            "currentAssetID": currentAssetID ?? "",
            "powerSaving": stillMode,
            "stillSceneID": stillView.map { "\($0.choice.idleSceneID)+\($0.choice.basePoseID)" } ?? "",
            "soundAudible": emitsSound,
            "soundClipsResolved": spriteAudioByMediaURL.count,
            "ambientBed": ambientAudio.diagnostics,
            "idleSceneID": sessionState.currentIdleSceneID ?? "",
            "paletteID": currentPaletteAssetID ?? "",
            "activePlayers": Set(allPlayers.filter { $0.currentItem != nil }.map(ObjectIdentifier.init)).count,
            "cachedFrameBytes": stats.bytes,
            "cachedFrames": stats.count,
            "pendingDecodes": stats.pending,
            "decodeOperations": frameDecodeQueue.operationCount,
            "pendingFrameTicks": frameTickGate.pendingCount,
            "displayLinkActive": frameDisplayLink != nil,
            "advanceScheduled": advanceWorkItem != nil,
            "watchdogScheduled": watchdogWorkItem != nil,
            "preparationScheduled": framePrerollTimeout != nil || compositePrerollTimeout != nil
                || transitionPrerollTimeout != nil || transitionRetryWorkItem != nil,
        ]
    }

    override var hasConfigureSheet: Bool { true }

    override var configureSheet: NSWindow? {
        // The system requires a real sheet; it hands off to the companion's
        // shared settings window after the host presents it.
        if SnoopyCompanionBridge.isCompanion || SnoopyCompanionBridge.isDisabled {
            return configurationController.window
        }
        return settingsHandoffController.window
    }

    override func draw(_ rect: NSRect) {
        (layer?.backgroundColor.map(NSColor.init(cgColor:)) ?? NSColor.black)?.setFill()
        rect.fill()
    }

    override func animateOneFrame() {
        guard !isStopping, !stillMode, store != nil else { return }
        if !isStopping, Date().timeIntervalSince(lastCompanionHeartbeat) >= 60 { refreshWeatherIfNeeded() }
        refreshSoundOutput()
        if !isStopping, !isPlaying, advanceWorkItem == nil, !isDisplayFollower {
            scheduleNext(after: 0.05)
        }
    }

    /// Parsing and checking the index takes ~165 ms; every display of a host
    /// starting together used to repeat it on the main thread. The installed
    /// pack is replaced atomically, so an unchanged index and assets folder
    /// identify the same pack.
    private static var cachedPlaybackPack: (location: AssetPackLocation, signature: [Int64])?

    private static func packSignature(_ location: AssetPackLocation) -> [Int64]? {
        var signature: [Int64] = []
        for url in [location.indexURL, location.assetsRoot] {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            signature += [Int64(info.st_dev), Int64(bitPattern: UInt64(info.st_ino)), Int64(info.st_size),
                          Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec)]
        }
        return signature
    }

    private static func resolvePlaybackPack(resources: URL?, sourceRoot: URL) -> AssetPackLocation? {
        if let cached = cachedPlaybackPack, packSignature(cached.location) == cached.signature {
            return cached.location
        }
        cachedPlaybackPack = nil
        guard let location = AssetPackSupport.resolveForPlayback(bundleResourcesURL: resources, sourceRootURL: sourceRoot) else {
            return nil
        }
        // Only the installed pack outranks every other location; a fallback
        // must be resolved again in case a pack is installed meanwhile.
        if location.origin == .applicationSupport, let signature = packSignature(location) {
            cachedPlaybackPack = (location, signature)
        }
        return location
    }

    private func loadStore() {
        let resources = Bundle(for: Self.self).resourceURL
        let sourceRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        inactiveBundles = nil
        eligiblePlayable = []
        eligiblePalettes = []
        guard let location = Self.resolvePlaybackPack(resources: resources, sourceRoot: sourceRoot) else {
            store = nil; playbackGraph = nil; derivedMediaStore = nil
            spriteAudio = nil; ambientBeds = nil; spriteAudioByMediaURL.removeAll()
            mediaDurations.removeAll(); urlAssetCache.removeAll(); sceneTransitionPlayability.removeAll(); idleBackdropImage = nil
            if missingAssetsView == nil { NSLog("SnoopyTVScreenSaver: 素材包不可用") }
            showMissingAssets()
            return
        }
        store = location.assetStore
        mediaDurations.removeAll()
        urlAssetCache.removeAll()
        idleBackdropImage = nil
        refreshPlaybackAssets(location.assetStore, on: Date())
        derivedMediaStore = ProcessInfo.processInfo.environment["SNOOPY_DISABLE_DERIVED_MEDIA"] == "1"
            ? nil : (location.derivedMediaStore ?? location.derivedMediaRoot.flatMap(DerivedMediaStore.init(root:)))
    }

    /// A long-running desktop can cross a seasonal boundary. Resolve the
    /// graph, media pools and sound together using the leader's decision date.
    private func refreshPlaybackAssets(_ store: AssetStore, on date: Date) {
        let inactive = store.inactiveBundles(on: date)
        guard inactive != inactiveBundles else { return }
        inactiveBundles = inactive
        let assets = store.eligible(store.index.assets, excluding: inactive)
        eligiblePlayable = assets.filter(AssetStore.isPlayable)
        eligiblePalettes = assets.filter { $0.kind == "scenePalette" }
        playbackGraph = PlaybackGraph(assets: assets)
        spriteAudio = SpriteAudioCatalog(store: store, assets: assets)
        ambientBeds = AmbientBedResolver(store: store, assets: assets)
        spriteAudioByMediaURL.removeAll()
        sceneTransitionPlayability.removeAll()
    }

    private func halftoneImageURL() -> URL? {
        let bundled = Bundle(for: Self.self).url(forResource: "halftone_pattern", withExtension: "png")
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources/halftone_pattern.png")
        return [bundled, source].compactMap { $0 }.first {
            FileManager.default.fileExists(atPath: $0.path)
        }
    }

    private func scheduleNext(after delay: TimeInterval) {
        guard !isStopping, store != nil, !isDisplayFollower else { return }
        advanceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.advanceWorkItem = nil
            self.playNext()
        }
        advanceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelPendingAdvance() {
        advanceWorkItem?.cancel()
        advanceWorkItem = nil
    }

    private func finishCurrentPlayback(_ reason: String) {
        guard isPlaying, !isStopping else { return }
        NSLog("SnoopyTVScreenSaver: finish %@ (%@)", currentAssetID ?? "unknown", reason)
        if let pendingBasePoseID { sessionState.currentBasePoseID = pendingBasePoseID }
        pendingBasePoseID = nil
        let shouldHoldActiveFrame: Bool
        if playerLayer != nil, let next = pendingSceneStages.first,
           case .transition(.hide, _) = next {
            shouldHoldActiveFrame = true
        } else {
            shouldHoldActiveFrame = false
        }
        holdingActiveFrameForIdleEntry = shouldHoldActiveFrame
        // Keep the outgoing layer tree alive until playNext installs the
        // incoming tree in the same Core Animation transaction. The previous
        // 120 ms remove-then-wait sequence exposed the root black layer.
        isPlaying = false
        scheduleNext(after: 0)
    }

    private func cleanCurrentPlayback(
        preservingActiveVideo: Bool = false,
        preservingIdleComposite: Bool = false
    ) {
        isPlaying = false
        currentAssetID = nil
        alignedStartObservations.removeAll()
        watchdogWorkItem?.cancel()
        watchdogWorkItem = nil
        stopFrameDisplayLink()
        frameDrawablePoll = nil
        frameGeneration &+= 1
        frameDecodeQueue.cancelAllOperations()
        decodedFrameCache.invalidate(clearCache: isStopping)
        if let observer = playerEndObserver { NotificationCenter.default.removeObserver(observer) }
        if let observer = playerFailureObserver { NotificationCenter.default.removeObserver(observer) }
        if let observer = playerStallObserver { NotificationCenter.default.removeObserver(observer) }
        if !preservingIdleComposite || visitorStartDeferred {
            if let observer = visitorEndObserver { NotificationCenter.default.removeObserver(observer) }
            if let observer = visitorFailureObserver { NotificationCenter.default.removeObserver(observer) }
            visitorEndObserver = nil
            visitorFailureObserver = nil
            visitorItemStatusObservations.removeAll()
        }
        if let observer = transitionEndObserver { NotificationCenter.default.removeObserver(observer) }
        if let observer = transitionMaskEndObserver { NotificationCenter.default.removeObserver(observer) }
        playerEndObserver = nil
        playerFailureObserver = nil
        playerStallObserver = nil
        transitionEndObserver = nil
        transitionMaskEndObserver = nil
        transitionPrerollTimeout?.cancel()
        transitionPrerollTimeout = nil
        transitionStartWorkItem?.cancel()
        transitionStartWorkItem = nil
        transitionRetryWorkItem?.cancel()
        transitionRetryWorkItem = nil
        transitionPreparationRetryCount = 0
        transitionItemStatusObservations.removeAll()
        transitionDrawableObservations.removeAll()
        transitionDrawablePoll = nil
        transitionPlaybackGeneration &+= 1
        idleExitTransitionInProgress = false
        idleEntryTransitionInProgress = false
        idleEntryRequestedWhileExiting = false
        idleEntryStartScheduled = false
        if holdingCompletedIdleEntrySurface, transitionHostView != nil {
            retirePreviousTransitionSurface()
            transitionPlayers.forEach { $0.pause() }
            retiringTransitionPlayers = transitionPlayers
            retiringTransitionHostView = transitionHostView
            transitionPlayers.removeAll()
            transitionLayers.removeAll()
            transitionHostView = nil
            holdingCompletedIdleEntrySurface = false
        } else {
            teardownPlayerLayers(in: transitionHostView?.layer)
            transitionPlayers.forEach { teardownPlayer($0) }
            transitionPlayers.removeAll()
            transitionLayers.forEach {
                teardownPlayerLayers(in: $0)
                $0.mask = nil
                $0.removeFromSuperlayer()
            }
            transitionLayers.removeAll()
            transitionHostView?.removeFromSuperview()
            transitionHostView = nil
        }
        player?.pause()
        if let observer = playerBoundaryObserver { player?.removeTimeObserver(observer) }
        playerBoundaryObserver = nil
        if !preservingActiveVideo {
            playerReadyObservation = nil
            activeVideoPlaceholderLayer?.removeFromSuperlayer()
            activeVideoPlaceholderLayer = nil
            if !preservingIdleComposite {
                teardownPlayer(player)
                player = nil
            }
            teardownPlayerLayer(playerLayer)
            playerLayer = nil
            activeVideoAssetID = nil
            idleEntryMovieTime = nil
            holdingActiveFrameForIdleEntry = false
        }
        if preservingIdleComposite {
            // A failed incoming candidate may already have been discarded.
            // In that case the retiring surface is the only visible foreground
            // and must survive the retry instead of being collected here.
            let hasCurrentComposite = player != nil || compositeVideoHostView != nil || frameView != nil
            if hasCurrentComposite {
                retirePreviousCompositeSurface()
                retiringCompositePlayer = player
                retiringCompositeHostView = compositeVideoHostView
                retiringFrameView = frameView
            }
            player = nil
            compositeVideoLayer = nil
            compositeVideoHostView = nil
            frameView = nil
        } else {
            retirePreviousCompositeSurface()
            teardownPlayerLayer(compositeVideoLayer)
            compositeVideoLayer = nil
            teardownPlayerLayers(in: compositeVideoHostView?.layer)
            compositeVideoHostView?.removeFromSuperview()
            compositeVideoHostView = nil
            frameView?.removeFromSuperview()
            frameView = nil
        }
        compositeVideoReadyObservation = nil
        compositeBackdropReadyObservation = nil
        compositeItemStatusObservation = nil
        compositePrerollTimeout?.cancel()
        compositePrerollTimeout = nil
        compositeDrawablePoll = nil
        compositePlaybackGeneration &+= 1
        compositeVideoPlaceholderLayer?.removeFromSuperlayer()
        compositeVideoPlaceholderLayer = nil
        if visitorStartDeferred {
            removeVisitorPlayback()
        }
        if !preservingIdleComposite {
            compositeAbandonCount = 0
            removeVisitorPlayback()
            backgroundColorView?.removeFromSuperview()
            backgroundColorView = nil
            halftoneView?.removeFromSuperview()
            halftoneView = nil
            backgroundImageView?.removeFromSuperview()
            backgroundImageView = nil
            backgroundVideoReadyObservation = nil
            backgroundVideoPlaceholderLayer?.removeFromSuperlayer()
            backgroundVideoPlaceholderLayer = nil
            backgroundVideoLooper = nil
            teardownPlayerLayer(backgroundVideoLayer)
            teardownPlayer(backgroundVideoPlayer)
            backgroundVideoPlayer = nil
            backgroundVideoLayer = nil
            teardownPlayerLayers(in: backgroundVideoHostView?.layer)
            backgroundVideoHostView?.removeFromSuperview()
            backgroundVideoHostView = nil
            overlayView?.removeFromSuperview()
            overlayView = nil
            backgroundSprite = nil
        }
        foregroundSprite = nil
        if isStopping {
            retirePreviousTransitionSurface()
        }
    }

    private func installMemoryPressureHandler() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.frameDecodeQueue.cancelAllOperations()
            self.decodedFrameCache.invalidate(clearCache: true)
            self.idleBackdropImage = nil
            NSLog("SnoopyTVScreenSaver: cleared HEIC prefetch cache after memory pressure")
        }
        source.resume()
        memoryPressureSource = source
    }

    private func stopFrameDisplayLink() {
        frameTickGate.stop()
        if let frameDisplayLink { CVDisplayLinkStop(frameDisplayLink) }
        frameDisplayLink = nil
        teardownPlayer(frameAudioPlayer)
        frameAudioPlayer = nil
        frameDrawablePoll = nil
        frameBackdropReadyObservation = nil
        framePrerollTimeout?.cancel()
        framePrerollTimeout = nil
        frameSequenceURLs.removeAll(keepingCapacity: false)
        frameSequenceIndex = 0
        frameSequenceLastHostTime = 0
        frameSequenceMaxPixelSize = 0
        frameSequenceVisitorControlsCompletion = false
        frameSequenceDecodeMisses = 0
    }

    /// AVPlayer keeps its VideoToolbox session and decoded IOSurfaces alive
    /// after pause(). Explicitly sever the item/queue before releasing the last
    /// owner so a cached legacyScreenSaver host does not retain decoder memory.
    private func teardownPlayer(_ player: AVPlayer?) {
        guard let player else { return }
        player.pause()
        player.cancelPendingPrerolls()
        if let queue = player as? AVQueuePlayer {
            queue.removeAllItems()
        } else {
            player.replaceCurrentItem(with: nil)
        }
    }

    /// Transition hosts can contain several nested AVPlayerLayers, including a
    /// reparented ActiveScene layer. Walk the complete tree so no layer remains
    /// an implicit owner of a player after that host is retired.
    private func teardownPlayerLayers(in root: CALayer?) {
        guard let root else { return }
        if let mask = root.mask {
            root.mask = nil
            teardownPlayerLayers(in: mask)
        }
        root.sublayers?.forEach { teardownPlayerLayers(in: $0) }
        if let playerLayer = root as? AVPlayerLayer {
            teardownPlayer(playerLayer.player)
            playerLayer.player = nil
        }
    }

    private func teardownPlayerLayer(_ layer: AVPlayerLayer?) {
        guard let layer else { return }
        teardownPlayerLayers(in: layer)
        layer.removeFromSuperlayer()
    }

    private func retirePreviousCompositeSurface() {
        teardownPlayerLayers(in: retiringCompositeHostView?.layer)
        teardownPlayer(retiringCompositePlayer)
        retiringCompositePlayer = nil
        retiringCompositeHostView?.removeFromSuperview()
        retiringCompositeHostView = nil
        retiringFrameView?.removeFromSuperview()
        retiringFrameView = nil
    }

    private func retirePreviousTransitionSurface() {
        teardownPlayerLayers(in: retiringTransitionHostView?.layer)
        retiringTransitionPlayers.forEach { teardownPlayer($0) }
        retiringTransitionPlayers.removeAll()
        retiringTransitionHostView?.removeFromSuperview()
        retiringTransitionHostView = nil
    }

    private func retirePreviousPlaybackSurfaces() {
        retirePreviousCompositeSurface()
        retirePreviousTransitionSurface()
    }

    /// Once the duplicate transition scene is drawable it becomes the sole
    /// owner of the outgoing IdleScene. Leaving the normal character/backdrop
    /// mounted underneath defeats the reveal mask: it exposes that second
    /// IdleScene instead of the ActiveScene and can briefly show two Snoopys.
    private func retireOutgoingIdleSurfaceForTransition() {
        retirePreviousCompositeSurface()
        teardownPlayerLayer(compositeVideoLayer)
        compositeVideoLayer = nil
        teardownPlayerLayers(in: compositeVideoHostView?.layer)
        compositeVideoHostView?.removeFromSuperview()
        compositeVideoHostView = nil
        frameView?.removeFromSuperview()
        frameView = nil
        removeVisitorPlayback()
        backgroundColorView?.removeFromSuperview()
        backgroundColorView = nil
        halftoneView?.removeFromSuperview()
        halftoneView = nil
        backgroundImageView?.removeFromSuperview()
        backgroundImageView = nil
        backgroundVideoReadyObservation = nil
        backgroundVideoPlaceholderLayer?.removeFromSuperlayer()
        backgroundVideoPlaceholderLayer = nil
        backgroundVideoLooper = nil
        teardownPlayerLayer(backgroundVideoLayer)
        teardownPlayer(backgroundVideoPlayer)
        backgroundVideoPlayer = nil
        backgroundVideoLayer = nil
        teardownPlayerLayers(in: backgroundVideoHostView?.layer)
        backgroundVideoHostView?.removeFromSuperview()
        backgroundVideoHostView = nil
        overlayView?.removeFromSuperview()
        overlayView = nil
        backgroundSprite = nil
        foregroundSprite = nil
    }

    private var hasRetiringPlaybackSurface: Bool {
        retiringCompositeHostView != nil || retiringFrameView != nil || retiringTransitionHostView != nil
    }

    private var hasMountedNormalIdleSurface: Bool {
        retiringCompositeHostView != nil || retiringFrameView != nil
            || compositeVideoHostView != nil || frameView != nil
            || backgroundColorView != nil || halftoneView != nil
            || backgroundImageView != nil || backgroundVideoHostView != nil
            || overlayView != nil
    }

    private func keepRetiringPlaybackSurfaceAbove(_ incomingView: NSView) {
        if let host = retiringCompositeHostView, host.superview === self {
            addSubview(host, positioned: .above, relativeTo: incomingView)
        }
        if let view = retiringFrameView, view.superview === self {
            addSubview(view, positioned: .above, relativeTo: incomingView)
        }
        if let host = retiringTransitionHostView, host.superview === self {
            addSubview(host, positioned: .above, relativeTo: incomingView)
        }
    }

    private func cleanTransitionOverlay() {
        if let observer = transitionEndObserver { NotificationCenter.default.removeObserver(observer) }
        transitionEndObserver = nil
        if let observer = transitionMaskEndObserver { NotificationCenter.default.removeObserver(observer) }
        transitionMaskEndObserver = nil
        transitionPrerollTimeout?.cancel()
        transitionPrerollTimeout = nil
        transitionStartWorkItem?.cancel()
        transitionStartWorkItem = nil
        transitionRetryWorkItem?.cancel()
        transitionRetryWorkItem = nil
        transitionItemStatusObservations.removeAll()
        transitionDrawableObservations.removeAll()
        transitionDrawablePoll = nil
        transitionPlaybackGeneration &+= 1
        idleEntryTransitionInProgress = false
        teardownPlayerLayers(in: transitionHostView?.layer)
        transitionPlayers.forEach { teardownPlayer($0) }
        transitionPlayers.removeAll()
        transitionLayers.forEach {
            teardownPlayerLayers(in: $0)
            $0.mask = nil
            $0.removeFromSuperlayer()
        }
        transitionLayers.removeAll()
        transitionHostView?.removeFromSuperview()
        transitionHostView = nil
    }

    private func installWatchdog(defaultSeconds: TimeInterval) {
        watchdogWorkItem?.cancel()
        let testSeconds = ProcessInfo.processInfo.environment["SNOOPY_TEST_SEGMENT_SECONDS"].flatMap(Double.init)
        let seconds = max(0.5, testSeconds ?? defaultSeconds)
        let work = DispatchWorkItem { [weak self] in self?.finishCurrentPlayback("watchdog") }
        watchdogWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func installTransitionWatchdog(
        defaultSeconds: TimeInterval, generation: UInt64,
        stage: TransitionStage, selection: SceneTransitionSelection
    ) {
        watchdogWorkItem?.cancel()
        let testSeconds = ProcessInfo.processInfo.environment["SNOOPY_TEST_SEGMENT_SECONDS"].flatMap(Double.init)
        let seconds = max(0.5, testSeconds ?? defaultSeconds)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.transitionPlaybackGeneration == generation else { return }
            self.completeSceneTransitionStage(stage, selection: selection, reason: "watchdog")
        }
        watchdogWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func currentContext() -> SelectionContext {
        if let synchronizedContext { return synchronizedContext }
        let now = Date()
        let override = SnoopyPreferences.weatherOverride
        let snapshot = SnoopyPreferences.weatherEnabled
            ? SnoopyPreferences.weatherSnapshot().flatMap { snapshot in
                snapshot.matches(provider: SnoopyPreferences.weatherProvider, location: SnoopyPreferences.weatherLocation(),
                                 configurationIdentifier: SnoopyPreferences.weatherConfigurationIdentifier) && snapshot.isUsable ? snapshot : nil
            }
            : nil
        let weather = override.map { Set([$0]) } ?? Set(snapshot?.schedulingConditions(at: now) ?? [])
        return SelectionContext(
            date: now,
            timeOfDay: SnoopyCalendarResolver.timeOfDay(
                for: now, sunrise: snapshot?.sunrise, sunset: snapshot?.sunset
            ),
            routine: SnoopyCalendarResolver.routine(for: now),
            routineConditions: SnoopyCalendarResolver.routineConditions(for: now),
            weatherConditions: weather,
            calendarEvents: SnoopyCalendarResolver.events(
                for: now, southernHemisphere: SnoopyPreferences.southernHemisphere
            ).union(store?.customEvents(on: now) ?? []),
            hourlyEvents: SnoopyCalendarResolver.hourlyEvents(
                for: now, sunrise: snapshot?.sunrise, sunset: snapshot?.sunset
            ),
            moonPhases: [SnoopyCalendarResolver.moonCondition(for: now)]
        )
    }

    private func refreshWeatherIfNeeded() {
        guard store != nil else { return }
        lastCompanionHeartbeat = .now
        SnoopyCompanionBridge.setUsage(id: companionUsageID, active: true, kind: isPreview ? "preview" : "screensaver")
    }

    private func playNext() {
        guard !isStopping, !stillMode, !isDisplayFollower || applyingDisplaySnapshot, let store else {
            return
        }
        if !applyingDisplaySnapshot { publishDisplaySnapshot(.advance) }
        // AppKit commits the outgoing removal and incoming installation as a
        // single frame. AVPlayer playback remains time-driven; only implicit
        // layer property animations are disabled for this swap.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let nextStagePreservesIdle: Bool
        if let first = pendingSceneStages.first,
           case .activeSceneWithReveal = first {
            nextStagePreservesIdle = true
        } else {
            nextStagePreservesIdle = false
        }
        // Drain any queued IdleScene character segments (such as a retried
        // BP_To_RPH exit or AP Outro) before popping the next scene stage, so
        // an abandoned exit action is retried rather than skipped and left
        // stale in `pendingCharacterAssetIDs` when returning to the same room.
        let drainingIdleCharacterQueue = !pendingCharacterAssetIDs.isEmpty
            && sessionState.currentIdleSceneID != nil
            && playerLayer == nil
        let continuingIdleComposite = sessionState.currentIdleSceneID != nil
            && playerLayer == nil
            && (drainingIdleCharacterQueue || pendingSceneStages.isEmpty || nextStagePreservesIdle)
        // Keep the authored outgoing Idle surface for both character-to-
        // character swaps and Idle -> Hide -> ActiveScene. Previously the
        // rotation path cleared it before Hide was drawable, then exposed its
        // separately-retained last frame again when the Hide host was removed.
        cleanCurrentPlayback(
            preservingActiveVideo: holdingActiveFrameForIdleEntry,
            preservingIdleComposite: continuingIdleComposite
        )
        let context = currentContext()
        refreshPlaybackAssets(store, on: context.date)
        NSLog("SnoopyTVScreenSaver: context time=%@ routine=%@ weather=%@ calendar=%@ hourly=%@",
              context.timeOfDay ?? "none", context.routine ?? "none",
              context.weatherConditions.sorted().joined(separator: ","),
              context.calendarEvents.sorted().joined(separator: ","),
              context.hourlyEvents.sorted().joined(separator: ","))
        let kind: PlaybackKind
        let started: Bool
        if !drainingIdleCharacterQueue, !pendingSceneStages.isEmpty {
            let stage = pendingSceneStages.removeFirst()
            switch stage {
            case .activeScene(let asset):
                pendingCharacterAssetIDs.removeAll()
                pendingOutroAssetID = nil
                compositeAbandonCount = 0
                kind = .video
                started = startActiveVideo(asset, from: store, context: context)
            case .activeSceneWithReveal(let asset, let selection) where joinVideoAnchor != nil:
                // The Reveal is long over on the other displays. Clear the
                // previous room when the skipped Reveal changed rooms so a
                // follower promoted to leader before Hide does not reuse it.
                pendingCharacterAssetIDs.removeAll()
                pendingOutroAssetID = nil
                compositeAbandonCount = 0
                if !selection.preventsIdleSceneChange {
                    clearIdleSceneState()
                    idleSceneChangeRequested = false
                }
                kind = .video
                started = startActiveVideo(asset, from: store, context: context)
            case .activeSceneWithReveal(let asset, let selection):
                pendingCharacterAssetIDs.removeAll()
                pendingOutroAssetID = nil
                compositeAbandonCount = 0
                kind = .video
                if startActiveVideo(asset, from: store, context: context, deferredForReveal: true) {
                    // The outgoing RPH/Idle surface remains above this movie
                    // while Reveal is prepared. Start both on the same host
                    // clock only after every transition renderer is drawable.
                    started = playSceneTransitionStage(.reveal, selection: selection,
                                                       from: store, context: context)
                } else {
                    started = false
                }
            case .transition(let phase, let selection):
                kind = .composite
                started = playSceneTransitionStage(phase, selection: selection, from: store, context: context)
            }
        } else {
            // CharacterAnimationManager in tvOS drains pendingAnimationQueue
            // before asking the display coordinator for a different scene type.
            kind = pendingCharacterAssetIDs.isEmpty ? nextPlaybackKind() : .composite
            switch kind {
            case .video:
                started = playRandomVideo(from: store, context: context)
            case .composite:
                started = playRandomComposite(from: store, context: context)
            }
        }
        if !started {
            NSLog("SnoopyTVScreenSaver: unable to start requested %@; will retry same media class", String(describing: kind))
            if !requestDisplayRestart() { scheduleNext(after: 0.5) }
        } else {
            let visibleSurfaceCount = subviews.filter { !$0.isHidden && $0.alphaValue > 0 }.count
                + (layer?.sublayers?.filter { !$0.isHidden && $0.opacity > 0 }.count ?? 0)
            if visibleSurfaceCount == 0 {
                NSLog("SnoopyTVScreenSaver: ERROR committed playback with no visible surface")
            }
            saveSelectionMemory()
            stillResume = nil
        }
    }

    private func nextPlaybackKind() -> PlaybackKind {
        if ProcessInfo.processInfo.environment["SNOOPY_TEST_START_WITH_COMPOSITE"] == "1",
           sessionState.currentIdleSceneID == nil, !hasPlayedInitialActiveScene {
            return .composite
        }
        if ProcessInfo.processInfo.environment["SNOOPY_TEST_NATIVE_SEQUENCE"] == "1" {
            if sessionState.currentIdleSceneID != nil {
                return shouldRotateIdleScene ? .video : .composite
            }
            return hasPlayedInitialActiveScene ? .composite : .video
        }
        if ProcessInfo.processInfo.environment["SNOOPY_FORCE_PLAYBACK_KIND"] == "video" { return .video }
        if ProcessInfo.processInfo.environment["SNOOPY_FORCE_PLAYBACK_KIND"] == "composite" { return .composite }
        if sessionState.currentIdleSceneID != nil {
            if shouldRotateIdleScene {
                idleSceneChangeRequested = true
                NSLog("SnoopyTVScreenSaver: idle scene reached Apple 240s target; requesting active scene transition")
                return .video
            }
            return .composite
        }
        // IdleCharacterPoster starts with an ActiveScene, then enters a long
        // IdleScene residency. It does not use a 1:4 shuffled media bag.
        return hasPlayedInitialActiveScene ? .composite : .video
    }

    private var shouldRotateIdleScene: Bool {
        guard sessionState.currentIdleSceneID != nil,
              let startedAt = idleSceneStartedAt else { return false }
        return idleSceneAnimationCount >= idleSceneTargetAnimationCount
            || decisionUptime - startedAt >= idleSceneTargetDuration
    }

    private func beginIdleScene(_ id: String) {
        sessionState.currentIdleSceneID = id
        idleSceneStartedAt = decisionUptime
        idleSceneAnimationCount = 0
        idleSceneTargetAnimationCount = ProcessInfo.processInfo.environment["SNOOPY_TEST_IDLE_ROTATION_COUNT"]
            .flatMap(Int.init) ?? .max
        let residency = sessionState.beginIdleSceneResidency(seed: seed)
        seed &+= 1
        sessionState.resetCharacterMix()
        if let testSeconds = ProcessInfo.processInfo.environment["SNOOPY_TEST_IDLE_ROTATION_SECONDS"]
            .flatMap(Double.init) {
            idleSceneTargetDuration = testSeconds
            visitorScheduleTimes = PlaybackSessionState.visitorSchedule(
                idleSceneDuration: testSeconds, count: residency.visitorTimes.count
            ).times
        } else {
            idleSceneTargetDuration = residency.duration
            visitorScheduleTimes = residency.visitorTimes
        }
        nextVisitorScheduleIndex = 0
        idleSceneChangeRequested = false
        NSLog("SnoopyTVScreenSaver: begin idle scene %@ targetDuration=%.0f visitorSchedule=%@",
              id, idleSceneTargetDuration,
              visitorScheduleTimes.map { String(format: "%.1f", $0) }.joined(separator: ","))
    }

    private func clearIdleSceneState() {
        nextActionRequested = false
        sessionState.currentIdleSceneID = nil
        sessionState.currentBasePoseID = nil
        idleSceneStartedAt = nil
        idleSceneAnimationCount = 0
        consecutiveTransitionsPreventingIdleSceneChange = 0
        visitorScheduleTimes.removeAll()
        nextVisitorScheduleIndex = 0
        currentPaletteAssetID = nil
        currentSceneOffset = nil
        pendingCharacterAssetIDs.removeAll()
        pendingOutroAssetID = nil
    }

    /// "Next scene" from the companion. A scene only ever leaves through
    /// its authored animation: an IdleScene ends its residency at the
    /// character's next rest, an ActiveScene starts its Hide ahead of time,
    /// and a transition that is already running is the answer itself. With
    /// Unified Displays the leader decides and its snapshots carry the rest.
    @objc func advanceToNextScene() {
        if stillMode, !isStopping {
            stillNudges &+= 1
            if usesUnifiedDisplays { Self.unifiedStillNudges = max(Self.unifiedStillNudges, stillNudges) }
            showPlannedStill(fadeDuration: 1.5)
            return
        }
        guard isPlaying, !isStopping, !isDisplayFollower,
              transitionHostView == nil, transitionRetryWorkItem == nil else { return }
        if playerLayer != nil {
            guard hasPendingIdleEntryTransition else {
                finishCurrentPlayback("next scene requested")
                return
            }
            guard let player, player.rate > 0 else { return }
            beginPendingIdleEntryTransition(at: player.currentTime().seconds + Self.requestedIdleEntryLead)
        } else if sessionState.currentIdleSceneID != nil, pendingSceneStages.isEmpty,
                  !idleSceneChangeRequested, !nextActionRequested {
            // Something new follows on from where the character is, with no
            // cut: as often as not a new action in this room, otherwise a
            // movie through whichever wipe the chooser draws, a dream or
            // story included, as when the residency ends. Forcing a
            // room-changing wipe here left only the two RealWorld wipes.
            let toNewAction = PlaybackSessionState.mixedIndex(seed: seed, count: 2) == 1
            seed &+= 1
            if toNewAction {
                nextActionRequested = true
            } else {
                idleSceneChangeRequested = true
                idleSceneTargetDuration = 0
            }
            NSLog("SnoopyTVScreenSaver: next scene requested in idle scene %@ during %@; next=%@",
                  sessionState.currentIdleSceneID ?? "", currentAssetID ?? "",
                  toNewAction ? "new action" : "active scene")
            endIdleCompositeEarly()
        }
    }

    /// Stops the mounted character item at its next authored rest instead
    /// of playing its remaining repeats, once a visitor has left through
    /// its own end. The exit then continues from the pose it stopped in.
    private func endIdleCompositeEarly() {
        guard let player, let item = player.currentItem, compositeVideoLayer?.player === player,
              let timeline = compositeTimeline, playerBoundaryObserver == nil else { return }
        let visitorSeconds: TimeInterval = {
            guard let visitor = visitorPlayer else { return 0 }
            let items = visitor.items()
            guard !items.isEmpty else { return 0 }
            let rawCurrent = visitor.currentTime().seconds
            let current = rawCurrent.isFinite ? max(0, rawCurrent) : 0
            var total: TimeInterval = 0
            for visitorItem in items {
                let rawDuration = visitorItem.asset.duration.seconds
                if rawDuration.isFinite, rawDuration > 0 {
                    total += rawDuration
                } else if let url = (visitorItem.asset as? AVURLAsset)?.url {
                    let known = mediaDuration(of: url)
                    total += (known.isFinite && known > 0) ? known : 2
                } else {
                    return currentVisitorPlan.map {
                        max(0, estimatedDuration(of: $0.plan.media.urls) - current)
                    } ?? 0
                }
            }
            return max(0, total - current)
        }()
        let rawNow = item.currentTime().seconds
        let now = rawNow.isFinite ? max(0, rawNow) : 0
        guard let cut = PhasedTimeline.earlyEnd(
            roles: timeline.roles, ends: timeline.ends.map(\.seconds),
            notBefore: now + visitorSeconds + 0.25
        ) else { return }
        if let outro = cut.outroAssetID {
            pendingCharacterAssetIDs = [outro]
            pendingOutroAssetID = outro
        }
        // Half a frame early, so the piece's last frame stays up and the
        // pass behind it is neither seen nor heard.
        let end = timeline.ends[cut.pieceCount - 1] - CMTime(value: 1, timescale: 48)
        playerBoundaryObserver = player.addBoundaryTimeObserver(
            forTimes: [NSValue(time: end)], queue: .main
        ) { [weak self, weak player] in
            guard let self, let player, self.player === player, self.isPlaying else { return }
            player.pause()
            self.finishCurrentPlayback("next scene requested")
        }
        NSLog("SnoopyTVScreenSaver: composite ends early at %.3f of %.3f after piece %ld/%ld time=%.3f visitor=%.3f outro=%@",
              end.seconds, timeline.ends.last?.seconds ?? 0, cut.pieceCount, timeline.roles.count,
              now, visitorSeconds, cut.outroAssetID ?? "none")
    }

    /// tvOS's RelevancyEngine: the best-scored candidate, a tie by chance
    /// (see `RelevancyEngine`). `minimumScore` is for character animations.
    private func sessionChoice(
        from assets: [AssetRecord], pool: String, context: SelectionContext, minimumScore: Double = 0
    ) -> AssetRecord? {
        let yesterdaysWeather = recordAndRecallWeather(context)
        let history = memory
        let selected = RelevancyEngine.choose(
            from: assets, pool: pool, context: context, memory: history,
            yesterdaysWeather: yesterdaysWeather, minimumScore: minimumScore,
            randomIndex: { count in
                defer { self.seed &+= 1 }
                return PlaybackSessionState.mixedIndex(seed: self.seed, count: count)
            }
        )
        if let selected {
            let candidateCount = Set(assets.map(\.id)).count
            RelevancyEngine.record(
                selected, pool: pool, at: context.date, memory: &memory,
                recentLimit: SelectionPolicy().recentLimit(for: pool, candidateCount: candidateCount),
                context: context
            )
        }
        return selected
    }

    /// tvOS picks the next base pose, and a wipe's character pose, by chance.
    private func randomChoice(from assets: [AssetRecord], pool: String) -> AssetRecord? {
        var seen = Set<String>()
        let unique = assets.filter { seen.insert($0.id).inserted }.sorted { $0.id < $1.id }
        guard !unique.isEmpty else { return nil }
        defer { seed &+= 1 }
        let selected = unique[PlaybackSessionState.mixedIndex(seed: seed, count: unique.count)]
        memory.record(
            selected.id, in: pool,
            recentLimit: SelectionPolicy().recentLimit(for: pool, candidateCount: unique.count)
        )
        return selected
    }

    /// Remembers today's weather and returns yesterday's, for the
    /// WeatherBooster. The moon phase counts as a weather condition, as the
    /// packs author it, so a phase is new only on its first day.
    private func recordAndRecallWeather(_ context: SelectionContext) -> Set<String>? {
        memory.recordWeather(context.weatherConditions.union(context.moonPhases), onDay: Self.dayKey(for: context.date))
        return Calendar.current.date(byAdding: .day, value: -1, to: context.date)
            .map(Self.dayKey).flatMap { memory.weather(onDay: $0) }
    }

    private func playRandomVideo(from store: AssetStore, context: SelectionContext) -> Bool {
        var candidates = eligiblePlayable.filter { asset in
            guard asset.kind == "activeScene" else { return false }
            guard let directory = try? store.url(for: asset) else { return false }
            return asset.sprites.contains { sprite in
                guard sprite.spriteType == "video", let base = sprite.assetBaseName else { return false }
                let name = asset.media?.first(where: { $0.name == base + ".mov" })?.name ?? base + ".mov"
                return FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path)
            }
        }
        let forcedID = ProcessInfo.processInfo.environment["SNOOPY_FORCE_ASSET_ID"]
        if let forcedID {
            candidates = candidates.filter { $0.id == forcedID }
        }
        let hasOutgoingIdle = sessionState.currentIdleSceneID != nil
        // Only choose a movie that a wipe can reach right now. Otherwise
        // chooseSceneTransition finds nothing and the IdleScene cuts to it.
        if let graph = playbackGraph, forcedID == nil {
            candidates = graph.activeScenesWithTransition(candidates, context: context) {
                self.sceneTransitionIsPlayable($0, from: store)
            }
        }
        // `preventsIdleSceneChange` only means that an already-mounted room
        // must be retained. It does not forbid that transition from creating
        // the first IdleScene. As in tvOS, three dream / story transitions in
        // a row may keep the room; then a scene-changing RealWorld transition
        // must follow. "Next scene" asks for one right away (advanceToNextScene).
        var requiresNewIdle = hasOutgoingIdle
            && consecutiveTransitionsPreventingIdleSceneChange
                >= SceneTransitionChooser.maxConsecutiveTransitionsPreventingIdleSceneChange
        if requiresNewIdle, let graph = playbackGraph {
            let sceneChanging = candidates.filter { active in
                graph.transitionCandidates(for: active).contains {
                    !$0.preventsIdleSceneChange && sceneTransitionIsRelevant($0, context: context)
                        && sceneTransitionIsPlayable($0, from: store)
                }
            }
            // No wipe may change the room right now: return to it instead.
            requiresNewIdle = !sceneChanging.isEmpty
            if requiresNewIdle { candidates = sceneChanging }
        }
        guard let selected = sessionChoice(from: candidates, pool: "activeVideos", context: context) else { return false }
        if let selection = chooseSceneTransition(
            for: selected, context: context, from: store, requiresSceneChange: requiresNewIdle
        ) {
            let basePoses = eligiblePlayable.filter {
                $0.kind == "characterBasePose"
            }
            guard let targetPose = randomChoice(from: basePoses, pool: "basePoses"),
                  let entrySequence = playbackGraph?.idleEntrySequence(to: targetPose.id) else {
                return false
            }
            pendingIdleEntrySequence = entrySequence
            sessionState.recordTransitionPair(selection.pairID)
            if selection.preventsIdleSceneChange {
                consecutiveTransitionsPreventingIdleSceneChange += 1
            } else {
                consecutiveTransitionsPreventingIdleSceneChange = 0
            }
            // ActiveScene is the upper maskHost in tvOS. Hide makes it
            // transparent to enter the IdleScene below; Reveal makes it
            // opaque again to exit IdleScene. Keep one moving player through
            // the complete Hide -> Active -> Reveal cycle.
            if hasOutgoingIdle {
                guard let currentPoseID = sessionState.currentBasePoseID,
                      let exitSequence = playbackGraph?.idleExitSequence(from: currentPoseID) else {
                    pendingIdleEntrySequence = nil
                    return false
                }
                // First drain BP_To_RPH over the intact IdleScene. The next
                // stage starts ActiveScene+Reveal together; Hide later returns
                // through the already-selected RPH_To_BP target.
                pendingCharacterAssetIDs = exitSequence.assets.map(\.id)
                pendingSceneStages = [
                    .activeSceneWithReveal(selected, selection),
                    .transition(.hide, selection),
                ]
                return playIdleCharacterComposite(from: store, context: context)
            }
            pendingSceneStages = [.transition(.hide, selection)]
            guard startActiveVideo(selected, from: store, context: context) else {
                pendingSceneStages.removeAll()
                pendingIdleEntrySequence = nil
                return false
            }
            return true
        }
        if idleSceneChangeRequested {
            clearIdleSceneState()
            idleSceneChangeRequested = false
        }
        return startActiveVideo(selected, from: store, context: context)
    }

    private func startActiveVideo(
        _ selected: AssetRecord, from store: AssetStore, context: SelectionContext,
        deferredForReveal: Bool = false
    ) -> Bool {
        guard let sprite = selected.sprites.first(where: { $0.spriteType == "video" }),
           let base = sprite.assetBaseName,
           let directory = try? store.url(for: selected) else { return false }
        let media = selected.media?.first(where: { $0.name == base + ".mov" })
        let name = media?.name ?? base + ".mov"
        let url = directory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }

        registerSpriteAudio(for: url, asset: selected, sprite: sprite)
        if sessionState.currentIdleSceneID == nil { setAmbientScene(nil, context: nil) }
        let item = soundItem(for: url)
        let player = AVPlayer(playerItem: item)
        prepareForSound(player)
        player.actionAtItemEnd = .pause
        // Standalone ActiveScene movies cover the whole display: narrower
        // screens crop the sides of the authored 16:9 canvas, wider screens
        // its top and bottom. Palette and halftone belong only to layered
        // composites.
        if !deferredForReveal { layer?.backgroundColor = NSColor.black.cgColor }
        let videoLayer = AVPlayerLayer(player: player)
        videoLayer.videoGravity = .resizeAspect
        videoLayer.frame = activeVideoViewportFrame()
        layer?.masksToBounds = true
        if deferredForReveal {
            // Keep the unmasked movie behind the outgoing Idle/RPH surface and
            // practically transparent until Reveal starts synchronously with
            // its matte; adding it above subviews flashes frame 0 on top.
            videoLayer.opacity = 0.001
            layer?.insertSublayer(videoLayer, at: 0)
        } else {
            layer?.addSublayer(videoLayer)
        }
        // Ahead of a Reveal the mounted IdleScene covers this movie until the
        // wipe starts; a first-frame still would only delay that start.
        if !deferredForReveal, !hasMountedNormalIdleSurface, joinVideoAnchor == nil,
           let image = videoPlaceholderImage(at: url) {
            let placeholder = CALayer()
            placeholder.frame = videoLayer.frame
            placeholder.contents = image
            placeholder.contentsGravity = .resizeAspect
            placeholder.backgroundColor = NSColor.black.cgColor
            layer?.addSublayer(placeholder)
            activeVideoPlaceholderLayer = placeholder
        }
        playerReadyObservation = videoLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) {
            [weak self, weak videoLayer] _, _ in
            guard videoLayer?.isReadyForDisplay == true else { return }
            DispatchQueue.main.async {
                guard let self, self.playerLayer === videoLayer else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.activeVideoPlaceholderLayer?.removeFromSuperlayer()
                self.activeVideoPlaceholderLayer = nil
                CATransaction.commit()
                self.playerReadyObservation = nil
                if !deferredForReveal { self.revealStartupFadeIfNeeded() }
            }
        }
        self.player = player
        self.playerLayer = videoLayer
        activeVideoAssetID = selected.id
        foregroundSprite = sprite
        currentAssetID = selected.id
        isPlaying = true
        hasPlayedInitialActiveScene = true

        playerEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.player?.currentItem === item else { return }
                if self.hasPendingIdleEntryTransition {
                    self.beginPendingIdleEntryTransition()
                } else {
                    self.finishCurrentPlayback("video ended")
                }
            }
        }
        playerFailureObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self] notification in
            guard let self, self.player?.currentItem === item else { return }
            NSLog("SnoopyTVScreenSaver: video failure %@", String(describing: notification.userInfo))
            if !self.requestDisplayRestart() { self.finishCurrentPlayback("video failed") }
        }
        playerStallObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main
        ) { [weak self] _ in
            guard let self, self.player?.currentItem === item else { return }
            self.installWatchdog(defaultSeconds: 5)
        }
        let visualEnd = ProcessInfo.processInfo.environment["SNOOPY_TEST_ACTIVE_END_SECONDS"].flatMap(Double.init)
            ?? media?.effectiveEndSeconds ?? media?.durationSeconds
            ?? mediaDuration(of: url)
        idleEntryMovieTime = nil
        if visualEnd.isFinite, visualEnd > 0.5 {
            let entryOverlap = pendingIdleEntryTransitionDuration(from: store)
            let triggerTime = entryOverlap.map { max(0.25, visualEnd - $0) } ?? visualEnd
            var boundaryTimes = [triggerTime]
            if entryOverlap != nil {
                idleEntryMovieTime = triggerTime
                let prepareTime = max(0.25, triggerTime - Self.idleEntryPreparationLead)
                if prepareTime < triggerTime { boundaryTimes.insert(prepareTime, at: 0) }
            }
            let boundaries = boundaryTimes.map { NSValue(time: CMTime(seconds: $0, preferredTimescale: 600)) }
            playerBoundaryObserver = player.addBoundaryTimeObserver(forTimes: boundaries, queue: .main) { [weak self, weak player] in
                DispatchQueue.main.async {
                    guard let self, self.player?.currentItem === item else { return }
                    if self.hasPendingIdleEntryTransition {
                        self.beginPendingIdleEntryTransition()
                    } else if (player?.currentTime().seconds ?? triggerTime) >= triggerTime - 0.05 {
                        self.finishCurrentPlayback("visual content ended")
                    }
                }
            }
            if let entryOverlap {
                NSLog("SnoopyTVScreenSaver: active/idle-entry overlap asset=%@ start=%.3f overlap=%.3f end=%.3f",
                      selected.id, triggerTime, entryOverlap, visualEnd)
            }
        }
        let watchdogSeconds = (media?.durationSeconds ?? 117) + 3
        installWatchdog(defaultSeconds: watchdogSeconds)
        let effectiveDescription = media?.effectiveEndSeconds.map { String(format: "%.3f", $0) } ?? "container-end"
        let durationDescription = media?.durationSeconds.map { String(format: "%.3f", $0) } ?? "unknown"
        NSLog("SnoopyTVScreenSaver: video %@ effectiveEnd=%@ duration=%@ fillFrame=%@ bounds=%@",
              selected.id, effectiveDescription, durationDescription,
              NSStringFromRect(videoLayer.frame), NSStringFromRect(bounds))
        if let anchor = joinVideoAnchor {
            startJoinedVideo(player, anchor: anchor)
        } else if !deferredForReveal {
            player.play()
        }
        return true
    }

    /// Starts the leader's running movie at the frame the leader shows.
    private func startJoinedVideo(_ player: AVPlayer, anchor: ActiveVideoAnchor) {
        let showAt = ProcessInfo.processInfo.systemUptime + 0.5
        NSLog("SnoopyTVScreenSaver: joining running movie at %.3f", anchor.movieTime(at: showAt))
        startAligned(player, at: anchor.movieTime(at: showAt), showingAt: showAt)
    }

    /// Shows `time` of the player's current item at `uptime`, as the leader
    /// does; if that moment has passed, the frame the leader shows then.
    /// Synchronized playback needs a player that is ready to play.
    private func startAligned(_ player: AVPlayer, at time: TimeInterval, showingAt uptime: TimeInterval) {
        guard player.status == .readyToPlay else {
            var started = false
            let observation = player.observe(\.status, options: [.initial, .new]) { [weak self, weak player] _, _ in
                DispatchQueue.main.async {
                    guard let self, let player, !started, player.status != .unknown else { return }
                    started = true
                    if player.status == .readyToPlay { self.startAligned(player, at: time, showingAt: uptime) }
                }
            }
            alignedStartObservations.append(observation)
            return
        }
        let generation = animationGeneration
        let start = CMTime(seconds: max(0, time), preferredTimescale: 600)
        player.seek(to: start, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] finished in
            DispatchQueue.main.async {
                guard finished, let self, !self.isStopping, self.animationGeneration == generation,
                      let player, player.status == .readyToPlay, player.currentItem != nil else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let late = max(0, now + 0.15 - uptime)
                player.automaticallyWaitsToMinimizeStalling = false
                player.setRate(1, time: CMTime(seconds: max(0, time) + late, preferredTimescale: 600),
                               atHostTime: CMClockGetTime(CMClockGetHostTimeClock())
                                   + CMTime(seconds: max(0.15, uptime - now), preferredTimescale: 1_000_000))
            }
        }
    }

    private static func joinStartTime(_ anchor: ActiveVideoAnchor, lead: TimeInterval) -> CMTime {
        CMTime(seconds: max(0, anchor.movieTime(at: ProcessInfo.processInfo.systemUptime + lead)),
               preferredTimescale: 600)
    }

    /// Starts `player` at `start` when the leader's movie reaches it; false
    /// if the leader is already past it.
    private static func startJoined(_ player: AVPlayer, at start: CMTime, anchor: ActiveVideoAnchor) -> Bool {
        let wait = start.seconds - anchor.movieTime(at: ProcessInfo.processInfo.systemUptime)
        guard wait > 0.02, player.status == .readyToPlay else { return false }
        player.automaticallyWaitsToMinimizeStalling = false
        player.setRate(1, time: start, atHostTime: CMClockGetTime(CMClockGetHostTimeClock())
            + CMTime(seconds: wait, preferredTimescale: 1_000_000))
        return true
    }

    private var hasPendingIdleEntryTransition: Bool {
        guard let first = pendingSceneStages.first,
              case .transition(.hide, _) = first else { return false }
        return true
    }

    private var movingIdleEntryLead: TimeInterval? {
        guard let player, player.rate > 0, let entryTime = idleEntryMovieTime else { return nil }
        return entryTime - player.currentTime().seconds
    }

    private func pendingIdleEntryTransitionDuration(from store: AssetStore) -> TimeInterval? {
        guard let first = pendingSceneStages.first,
              case .transition(.hide, let selection) = first else { return nil }
        return transitionDuration(.hide, selection: selection, from: store)
    }

    private func transitionDuration(
        _ stage: TransitionStage, selection: SceneTransitionSelection, from store: AssetStore
    ) -> TimeInterval? {
        guard let graph = playbackGraph,
              let parameterID = stage == .hide ? selection.hideParametersID : selection.revealParametersID,
              let parameter = graph.assetsByID[parameterID],
              let mask = parameter.sprites.first(where: { $0.plane == "mask" }),
              let url = videoURL(for: parameter, sprite: mask, store: store) else { return nil }
        let seconds = mediaDuration(of: url)
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    /// `requestedMovieTime` is where "Next scene" starts the Hide; without
    /// it the Hide overlaps the authored end of the movie.
    private func beginPendingIdleEntryTransition(at requestedMovieTime: TimeInterval? = nil) {
        guard !isDisplayFollower || applyingDisplaySnapshot else { return }
        guard isPlaying, let store, let first = pendingSceneStages.first,
              case .transition(.hide, let selection) = first else { return }
        if idleExitTransitionInProgress {
            idleEntryRequestedWhileExiting = true
            NSLog("SnoopyTVScreenSaver: idle entry requested while idle exit is active; deferring pair=%@",
                  selection.pairID)
            return
        }
        if !applyingDisplaySnapshot {
            publishDisplaySnapshot(.idleEntry, requestedIdleEntryMovieTime: requestedMovieTime)
        }
        pendingSceneStages.removeFirst()
        if let observer = playerEndObserver { NotificationCenter.default.removeObserver(observer) }
        playerEndObserver = nil
        if let observer = playerBoundaryObserver, let player {
            player.removeTimeObserver(observer)
        }
        playerBoundaryObserver = nil
        watchdogWorkItem?.cancel()
        watchdogWorkItem = nil
        holdingActiveFrameForIdleEntry = true
        idleEntryStartScheduled = false
        let movingTime = player?.currentTime().seconds ?? 0
        // Clamp an explicit "Next scene" request so it never pushes the Hide
        // past the movie's authored valid visual end into an invalid tail.
        let effectiveRequestedTime = requestedMovieTime.map { requested in
            if let authoredEnd = idleEntryMovieTime { return min(requested, authoredEnd) }
            return requested
        }
        if let effectiveRequestedTime {
            // Update `idleEntryMovieTime` before installing the safety-pause
            // boundary so a slow preroll pauses at the requested cut point
            // instead of running past the audio fade.
            idleEntryMovieTime = effectiveRequestedTime
        }
        // Prepare mask/outline/ST ahead of the authored overlap window while
        // the ActiveScene keeps moving; they start on its clock. Only a
        // preroll slower than the lead freezes on the first overlap frame, so
        // the movie can never run into its invalid tail.
        if let player, let entryTime = idleEntryMovieTime, player.rate > 0, movingTime < entryTime - 0.1 {
            let boundary = NSValue(time: CMTime(seconds: entryTime, preferredTimescale: 600))
            playerBoundaryObserver = player.addBoundaryTimeObserver(forTimes: [boundary], queue: .main) { [weak self, weak player] in
                DispatchQueue.main.async {
                    guard let self, let player, self.player === player, !self.idleEntryStartScheduled else { return }
                    player.pause()
                }
            }
        } else if effectiveRequestedTime == nil {
            player?.pause()
        }
        if let requestedMovieTime = effectiveRequestedTime {
            // The movie has plenty left to play, so the wipe never waits on
            // a frozen frame: it starts on that movie time, or as soon as
            // it is drawable. The movie's sound leaves with its picture.
            applyHideAudioFade(
                startSeconds: requestedMovieTime,
                durationSeconds: transitionDuration(.hide, selection: selection, from: store) ?? 1
            )
        }
        NSLog("SnoopyTVScreenSaver: begin moving idle entry pair=%@ activeTime=%.3f rate=%.2f requested=%d",
              selection.pairID, movingTime, player?.rate ?? 0, requestedMovieTime == nil ? 0 : 1)
        let context = currentContext()
        refreshPlaybackAssets(store, on: context.date)
        if !playSceneTransitionStage(.hide, selection: selection, from: store, context: context) {
            finishCurrentPlayback("unable to start moving idle entry transition")
        }
    }

    private func applyHideAudioFade(startSeconds: TimeInterval, durationSeconds: TimeInterval) {
        guard startSeconds.isFinite, durationSeconds.isFinite, durationSeconds > 0,
              let item = player?.currentItem,
              let sound = item.asset.tracks(withMediaType: .audio).first else { return }
        let fade = AVMutableAudioMixInputParameters(track: sound)
        fade.setVolumeRamp(fromStartVolume: 1, toEndVolume: 0, timeRange: CMTimeRange(
            start: CMTime(seconds: max(0, startSeconds), preferredTimescale: 600),
            duration: CMTime(seconds: durationSeconds, preferredTimescale: 600)
        ))
        let mix = AVMutableAudioMix()
        mix.inputParameters = [fade]
        item.audioMix = mix
    }

    private func completeIdleExitTransitionAndContinueActiveVideo(selection: SceneTransitionSelection) {
        let id = activeVideoAssetID ?? "active video"
        idleExitTransitionInProgress = false
        // The moving ActiveScene (or its decoded placeholder) is already
        // underneath both surfaces. Move it out of the Reveal mask host and
        // remove the outgoing Idle surface in one display transaction.
        // in one display transaction so the old character/room cannot flash
        // back for a frame between them.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = NSColor.black.cgColor
        if let activeLayer = playerLayer {
            activeLayer.mask = nil
            activeLayer.opacity = 1
            layer?.addSublayer(activeLayer)
        }
        cleanTransitionOverlay()
        retireOutgoingIdleSurfaceForTransition()
        CATransaction.commit()
        revealStartupFadeIfNeeded()
        setAmbientScene(nil, context: nil)
        // When Reveal gives up after exhausting preparation retries, the
        // deferred movie player was never started on the synchronized clock.
        if let activePlayer = player, activePlayer.rate == 0 {
            activePlayer.automaticallyWaitsToMinimizeStalling = true
            activePlayer.play()
        }
        currentAssetID = id
        isPlaying = true
        let duration = player?.currentItem?.duration.seconds ?? 0
        let rawCurrent = player?.currentTime().seconds ?? 0
        let current = rawCurrent.isFinite ? max(0, rawCurrent) : 0
        let remaining = duration.isFinite ? max(1, duration - current) : 120
        installWatchdog(defaultSeconds: remaining + 3)
        if !selection.preventsIdleSceneChange {
            clearIdleSceneState()
            idleSceneChangeRequested = false
        }
        NSLog("SnoopyTVScreenSaver: idle exit completed over moving video %@ time=%.3f rate=%.2f",
              id, current, player?.rate ?? 0)
        if let (snapshot, revision) = deferredDisplaySnapshot {
            deferredDisplaySnapshot = nil
            applyDisplaySnapshot(snapshot, revision: revision)
        } else if idleEntryRequestedWhileExiting {
            idleEntryRequestedWhileExiting = false
            DispatchQueue.main.async { [weak self] in self?.beginPendingIdleEntryTransition() }
        }
    }

    private func completeSceneTransitionStage(
        _ stage: TransitionStage, selection: SceneTransitionSelection, reason: String
    ) {
        guard isPlaying else { return }
        watchdogWorkItem?.cancel()
        watchdogWorkItem = nil
        if stage == .reveal, playerLayer != nil {
            completeIdleExitTransitionAndContinueActiveVideo(selection: selection)
        } else {
            if stage == .hide {
                idleEntryTransitionInProgress = false
                holdingCompletedIdleEntrySurface = true
                if selection.preventsIdleSceneChange, idleSceneChangeRequested,
                   let currentIdleSceneID = sessionState.currentIdleSceneID {
                    // A dream/story transition intentionally returns to the
                    // same authored room. That return begins a fresh 240s
                    // residency; leaving the old timer expired would launch
                    // another ActiveScene immediately after one character
                    // action and make these families look like interstitials.
                    beginIdleScene(currentIdleSceneID)
                }
                if let (snapshot, revision) = deferredDisplaySnapshot {
                    deferredDisplaySnapshot = nil
                    applyDisplaySnapshot(snapshot, revision: revision)
                    return
                }
            }
            finishCurrentPlayback("\(stage.rawValue) scene transition \(reason)")
        }
    }

    /// The choice tvOS's TransitionCoordinator makes (SceneTransitionChooser).
    /// Pairs are scored by their relevancy factor and by frecency; the
    /// category, and with it the Reveal pose, is then a plain chance.
    private func chooseSceneTransition(
        for activeScene: AssetRecord, context: SelectionContext, from store: AssetStore,
        requiresSceneChange: Bool
    ) -> SceneTransitionSelection? {
        guard let graph = playbackGraph else { return nil }
        var candidates = graph.transitionCandidates(for: activeScene).filter {
            sceneTransitionIsRelevant($0, context: context) && sceneTransitionIsPlayable($0, from: store)
        }
        let forcedPairID = ProcessInfo.processInfo.environment["SNOOPY_FORCE_TRANSITION_PAIR_ID"]
        if let forcedPairID {
            candidates = candidates.filter { $0.pairID == forcedPairID }
        }
        // Honor an explicit fallback (no scene-changing wipe exists or a
        // dream-only asset/pair was forced) so SceneTransitionChooser does not
        // reject the only available room-keeping wipes and force a hard cut.
        let forcedRoomKeeping = forcedPairID != nil && !candidates.isEmpty
            && candidates.allSatisfy(\.preventsIdleSceneChange)
        let enforceSceneChange = requiresSceneChange && !forcedRoomKeeping
        let yesterdaysWeather = recordAndRecallWeather(context)
        let pool = Self.sceneTransitionPairPool
        let history = memory
        // Group contextual variants of the same wipe artwork (e.g. ClockWipe*
        // or HorizontalWipe*) by their Hide/Reveal parameter family so runtime
        // frecency avoids repeating visually identical wipes back to back.
        let familyByPairID = Dictionary(
            candidates.map { ($0.pairID, $0.parameterFamilyID) },
            uniquingKeysWith: { first, _ in first }
        )
        let selected = SceneTransitionChooser.choose(
            from: candidates,
            consecutiveTransitionsPreventingIdleSceneChange: enforceSceneChange
                ? consecutiveTransitionsPreventingIdleSceneChange : 0,
            requiresSceneChange: enforceSceneChange,
            lastRevealPoseID: lastRevealTransitionPoseID,
            pairScore: { pairID in
                guard let pair = graph.assetsByID[pairID],
                      let relevancy = SceneTransitionChooser.relevancyFactor(
                        of: pair, context: context, yesterdaysWeather: yesterdaysWeather
                      ) else { return 0 }
                let familyID = familyByPairID[pairID] ?? pairID
                return relevancy * Frecency.factor(for: familyID, in: pool, memory: history, now: context.date)
            },
            randomIndex: { count in
                defer { self.seed &+= 1 }
                return PlaybackSessionState.mixedIndex(seed: self.seed, count: count)
            }
        )
        guard let selected else { return nil }
        let familyID = selected.parameterFamilyID
        memory.record(familyID, in: pool)
        memory.recordPlayTime(familyID, in: pool, at: context.date)
        lastRevealTransitionPoseID = selected.revealCharacterPoseIDs.first
        NSLog("SnoopyTVScreenSaver: selected transition pair=%@ family=%@ category=%@ candidates=%d",
              selected.pairID, familyID, selected.categoryID, candidates.count)
        return selected
    }

    static let sceneTransitionPairPool = "sceneTransitionPairs"

    private static func dayKey(for date: Date) -> String {
        let components = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }

    private func sceneTransitionIsRelevant(
        _ selection: SceneTransitionSelection, context: SelectionContext
    ) -> Bool {
        playbackGraph?.assetsByID[selection.pairID]
            .flatMap { RelevancyScorer().relevanceScore($0, context: context) } != nil
    }

    private func sceneTransitionIsPlayable(
        _ selection: SceneTransitionSelection, from store: AssetStore
    ) -> Bool {
        let key = selection.categoryID + "|" + selection.pairID
        if let known = sceneTransitionPlayability[key] { return known }
        // Kept until the pack is loaded again (each start of the saver).
        let playable = sceneTransitionMediaExists(selection, from: store)
        sceneTransitionPlayability[key] = playable
        return playable
    }

    private func sceneTransitionMediaExists(
        _ selection: SceneTransitionSelection, from store: AssetStore
    ) -> Bool {
        guard let graph = playbackGraph else { return false }
        for parameterID in [selection.hideParametersID, selection.revealParametersID] {
            guard let parameterID, let parameter = graph.assetsByID[parameterID],
                  let mask = parameter.sprites.first(where: { $0.plane == "mask" }),
                  let outline = parameter.sprites.first(where: { $0.plane == "foregroundEffect" }),
                  videoURL(for: parameter, sprite: mask, store: store) != nil,
                  videoURL(for: parameter, sprite: outline, store: store) != nil else { return false }
        }
        for (phase, ids) in [("hide", selection.hideCharacterPoseIDs),
                             ("reveal", selection.revealCharacterPoseIDs)] where !ids.isEmpty {
            let hasPlayablePose = ids.compactMap { graph.assetsByID[$0] }.contains { asset in
                asset.transitionPhase == phase
                    && asset.sprites.contains { videoURL(for: asset, sprite: $0, store: store) != nil }
            }
            if !hasPlayablePose { return false }
        }
        return true
    }

    private func playSceneTransitionStage(
        _ stage: TransitionStage, selection: SceneTransitionSelection,
        from store: AssetStore, context: SelectionContext
    ) -> Bool {
        guard let graph = playbackGraph else { return false }
        // Do not clear the outgoing IdleScene at reveal start. Its final
        // Reveal pose remains underneath the ActiveScene mask until the upper
        // scene is fully opaque, then the coordinator unloads it.
        let idleAssets = eligiblePlayable.filter { $0.kind == "idleScene" }
        let idle: AssetRecord
        if let id = sessionState.currentIdleSceneID,
           let current = idleAssets.first(where: { $0.id == id }) {
            idle = current
        } else {
            guard let selected = sessionChoice(from: idleAssets, pool: "idleScenes", context: context) else { return false }
            idle = selected
            beginIdleScene(selected.id)
        }
        guard let directory = try? store.url(for: idle) else { return false }
        currentSceneOffset = idle.idleScene?.sceneOffset
        let backgroundSprite = idle.sprites.first
        let backgroundImage = firstHEICName(in: idle).map { directory.appendingPathComponent($0) }
        let backgroundVideo = idle.sprites.first(where: { $0.spriteType == "video" })
            .flatMap { videoURL(for: idle, sprite: $0, store: store) }
        guard backgroundImage != nil || backgroundVideo != nil else { return false }
        let palette = paletteColors(from: store, context: context, idleScene: idle)

        let parameterID = stage == .hide ? selection.hideParametersID : selection.revealParametersID
        let poseIDs = stage == .hide ? selection.hideCharacterPoseIDs : selection.revealCharacterPoseIDs
        guard let parameterID, let parameterAsset = graph.assetsByID[parameterID],
              let maskSprite = parameterAsset.sprites.first(where: { $0.plane == "mask" }),
              let outlineSprite = parameterAsset.sprites.first(where: { $0.plane == "foregroundEffect" }),
              let maskURL = videoURL(for: parameterAsset, sprite: maskSprite, store: store),
              let outlineURL = videoURL(for: parameterAsset, sprite: outlineSprite, store: store),
              let activeSurfaceLayer = playerLayer else { return false }

        let host = NSView(frame: bounds)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(host)
        transitionHostView = host
        guard let hostLayer = host.layer else { return false }
        // AVPlayer.preroll() may finish before an AVPlayerLayer renderer has a
        // drawable. Keep the complete transition tree barely visible so every
        // renderer participates in composition, then expose it only after all
        // layers report readyForDisplay.
        hostLayer.opacity = 0.001

        transitionPlayers = []
        transitionLayers = []
        var synchronizedVideoLayers: [AVPlayerLayer] = []

        // tvOS keeps IdleScene at the bottom of the stack and uses the upper
        // ActiveScene as maskHostView. This port mirrors that ownership with
        // the already-mounted ActiveScene player and one transition tree.

        let sceneLayer = CALayer()
        sceneLayer.frame = bounds
        sceneLayer.backgroundColor = palette.background.cgColor
        sceneLayer.masksToBounds = true

        // Palette overlay belongs to the palette base. Putting an opaque
        // late-night overlay above the idle scene erases the house/tent and
        // halftone completely, leaving only the subsequently-added MOV pose.
        if let overlay = palette.overlay {
            let overlayLayer = CALayer()
            overlayLayer.frame = bounds
            overlayLayer.backgroundColor = overlay.cgColor
            sceneLayer.addSublayer(overlayLayer)
            transitionLayers.append(overlayLayer)
        }

        if let image = stillHalftoneImage {
            let halftone = CALayer()
            halftone.frame = bounds
            halftone.contents = image
            halftone.contentsGravity = .resize
            halftone.opacity = 0.1
            sceneLayer.addSublayer(halftone)
            transitionLayers.append(halftone)
        }

        let eligiblePoses = poseIDs.compactMap { graph.assetsByID[$0] }.filter {
            $0.transitionPhase == stage.rawValue
        }
        let selectedPose = randomChoice(
            from: eligiblePoses, pool: "sceneTransitionPoses.\(stage.rawValue)"
        )
        // Some dream wipes have no replacement character animation. Their
        // existing RPH and IdleScene must remain visible beneath the mask
        // until the moving ActiveScene has covered them completely.
        let preservesOutgoingIdle = stage == .reveal && selectedPose == nil
            && hasMountedNormalIdleSurface
        sceneLayer.isHidden = preservesOutgoingIdle
        var poseLayer: AVPlayerLayer?
        var poseItem: AVPlayerItem?
        var poseMediaURL: URL?
        var poseIsBackgroundPlane = false
        if let poseAsset = selectedPose,
           let poseSprite = poseAsset.sprites.first,
           let poseURL = videoURL(for: poseAsset, sprite: poseSprite, store: store) {
            poseMediaURL = poseURL
            poseIsBackgroundPlane = poseSprite.plane?.hasPrefix("background") == true
            let item = soundItem(for: poseURL)
            let posePlayer = AVPlayer(playerItem: item)
            prepareForSound(posePlayer)
            let layer = AVPlayerLayer(player: posePlayer)
            layer.frame = compositeFrame(for: poseSprite)
            layer.videoGravity = .resizeAspect
            layer.backgroundColor = NSColor.clear.cgColor
            layer.opacity = 1
            poseLayer = layer
            poseItem = item
            transitionPlayers.append(posePlayer)
            transitionLayers.append(layer)
            synchronizedVideoLayers.append(layer)
        }

        // Apple places `backgroundCharacter` poses (e.g. 101_ST001_Hide_A /
        // 101_ST001_Reveal) behind the IdleScene centerpiece, and
        // `foregroundCharacter` poses in front of it.
        if poseIsBackgroundPlane, let poseLayer { sceneLayer.addSublayer(poseLayer) }
        if !preservesOutgoingIdle, let backgroundImage,
           let image = idleBackdropCGImage(at: backgroundImage, maxPixelSize: maximumPixelSize(for: backgroundSprite)) {
            let backgroundLayer = CALayer()
            backgroundLayer.frame = compositeFrame(for: backgroundSprite)
            backgroundLayer.contents = image
            backgroundLayer.contentsGravity = .resize
            sceneLayer.addSublayer(backgroundLayer)
            transitionLayers.append(backgroundLayer)
        } else if !preservesOutgoingIdle, let backgroundVideo, let backgroundSprite {
            let idlePlayer = AVPlayer(url: backgroundVideo)
            let idleLayer = AVPlayerLayer(player: idlePlayer)
            idleLayer.frame = compositeFrame(for: backgroundSprite)
            idleLayer.videoGravity = .resizeAspect
            idleLayer.opacity = 1
            sceneLayer.addSublayer(idleLayer)
            transitionPlayers.append(idlePlayer)
            transitionLayers.append(idleLayer)
            synchronizedVideoLayers.append(idleLayer)
        }
        if !poseIsBackgroundPlane, let poseLayer { sceneLayer.addSublayer(poseLayer) }

        // Transition masks describe the authored 16:9 ActiveScene canvas, not
        // an idle sprite. Match the movie's display-covering viewport so the
        // wipe and the movie are cropped by the same amount.
        let viewport = activeVideoViewportFrame()
        let maskItem = AVPlayerItem(url: maskURL)
        let maskPlayer = AVPlayer(playerItem: maskItem)
        let maskLayer = AVPlayerLayer(player: maskPlayer)
        // The tvOS maskHost is the upper ActiveScene, not the IdleScene.
        // Its local bounds remain 16:9 on every display, so the matte stays
        // aligned with the moving movie without a second scaling pass.
        maskLayer.frame = activeSurfaceLayer.bounds
        maskLayer.videoGravity = .resizeAspect
        hostLayer.addSublayer(sceneLayer)
        // A mask does not reliably receive a drawable while detached, but
        // assigning it to the live ActiveScene during preparation changes the
        // visible movie before the transition is ready. Warm it inside the
        // nearly-invisible host, then atomically reparent it as the mask.
        maskLayer.opacity = 0.001
        hostLayer.addSublayer(maskLayer)

        let outlinePlayer = AVPlayer(playerItem: soundItem(for: outlineURL))
        prepareForSound(outlinePlayer)
        let outlineLayer = AVPlayerLayer(player: outlinePlayer)
        outlineLayer.frame = viewport
        outlineLayer.videoGravity = .resizeAspect
        outlineLayer.backgroundColor = NSColor.clear.cgColor
        outlineLayer.opacity = 1
        hostLayer.addSublayer(outlineLayer)
        transitionPlayers.append(contentsOf: [maskPlayer, outlinePlayer])
        transitionLayers.append(contentsOf: [sceneLayer, maskLayer, outlineLayer])
        synchronizedVideoLayers.append(contentsOf: [maskLayer, outlineLayer])

        transitionPlaybackGeneration &+= 1
        let generation = transitionPlaybackGeneration
        let maskDuration = mediaDuration(of: maskURL)
        let poseDuration = poseMediaURL.map(mediaDuration(of:)) ?? 0
        // Hide enters IdleScene. Apple lets the initial SceneTransitionPose
        // finish after the short ActiveScene wipe; ending on the mask item
        // stopped many 4-8 second poses before Snoopy became visible.
        let completionItem = stage == .hide && poseDuration > maskDuration
            ? (poseItem ?? maskItem) : maskItem
        let completionDuration = max(maskDuration, poseDuration)
        let revealMaskLead = stage == .reveal ? max(0, poseDuration - maskDuration) : 0
        transitionEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: completionItem, queue: .main
        ) { [weak self] _ in
            guard let self, self.transitionPlaybackGeneration == generation else { return }
            self.completeSceneTransitionStage(stage, selection: selection, reason: "ended")
        }
        if stage == .hide, completionItem !== maskItem {
            // Once the Hide wipe finishes, the ActiveScene is fully masked out;
            // pause its player so any trailing tail audio/frames do not bleed
            // over the remaining SceneTransitionPose and ambient bed.
            transitionMaskEndObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: maskItem, queue: .main
            ) { [weak self] _ in
                guard let self, self.transitionPlaybackGeneration == generation else { return }
                self.player?.pause()
            }
        }
        let duration = completionDuration
        if stage == .reveal { idleExitTransitionInProgress = true }
        if stage == .hide { idleEntryTransitionInProgress = true }
        currentAssetID = "\(selection.pairID).\(stage.rawValue)"
        isPlaying = true

        let prerollStartedAt = ProcessInfo.processInfo.systemUptime
        let resultLock = NSLock()
        var allPrerollsSucceeded = true
        var didStart = false
        var didBeginPreroll = false
        var didScheduleRetry = false
        let retryPreparation: (String) -> Void = { [weak self] reason in
            guard let self, !didStart, !didScheduleRetry,
                  self.transitionPlaybackGeneration == generation else { return }
            didScheduleRetry = true
            // Retrying selection independently can choose a different pose.
            // Recover every screen together when one renderer cannot prepare.
            if self.requestDisplayRestart() { return }
            self.transitionPreparationRetryCount += 1
            if self.transitionPreparationRetryCount > Self.maxTransitionPreparationRetries {
                NSLog("SnoopyTVScreenSaver: giving up %@ transition after %ld retries (%@)",
                      stage.rawValue, self.transitionPreparationRetryCount - 1, reason)
                self.transitionPreparationRetryCount = 0
                self.idleEntryTransitionInProgress = false
                self.idleExitTransitionInProgress = false
                if stage == .reveal, self.playerLayer != nil {
                    self.completeIdleExitTransitionAndContinueActiveVideo(selection: selection)
                } else {
                    if stage == .hide, selection.preventsIdleSceneChange, self.idleSceneChangeRequested,
                       let currentIdleSceneID = self.sessionState.currentIdleSceneID {
                        self.beginIdleScene(currentIdleSceneID)
                    }
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    activeSurfaceLayer.mask = nil
                    self.cleanTransitionOverlay()
                    CATransaction.commit()
                    self.finishCurrentPlayback("\(stage.rawValue) transition preparation exhausted")
                }
                return
            }
            NSLog("SnoopyTVScreenSaver: retaining outgoing surface and retrying %@ transition (%@)",
                  stage.rawValue, reason)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            activeSurfaceLayer.mask = nil
            if stage == .reveal && self.hasMountedNormalIdleSurface {
                // Keep the unmasked movie behind the retained Idle surface
                // during retry backoff so it cannot flash on top.
                activeSurfaceLayer.opacity = 0.001
                if activeSurfaceLayer.superlayer !== self.layer
                    || self.layer?.sublayers?.first !== activeSurfaceLayer {
                    activeSurfaceLayer.removeFromSuperlayer()
                    self.layer?.insertSublayer(activeSurfaceLayer, at: 0)
                }
            } else if activeSurfaceLayer.superlayer == nil || activeSurfaceLayer.superlayer === hostLayer {
                activeSurfaceLayer.removeFromSuperlayer()
                activeSurfaceLayer.opacity = 1
                self.layer?.addSublayer(activeSurfaceLayer)
            }
            self.cleanTransitionOverlay()
            CATransaction.commit()
            self.idleExitTransitionInProgress = false
            self.idleEntryTransitionInProgress = false
            self.currentAssetID = self.activeVideoAssetID
            self.isPlaying = true
            let retryGeneration = self.transitionPlaybackGeneration
            let delay = min(4.0, 0.25 * pow(2.0, Double(min(4, self.transitionPreparationRetryCount - 1))))
            let retry = DispatchWorkItem { [weak self] in
                guard let self, self.isPlaying, !self.isStopping,
                      self.transitionPlaybackGeneration == retryGeneration else { return }
                self.transitionRetryWorkItem = nil
                _ = self.playSceneTransitionStage(stage, selection: selection,
                                                  from: store, context: context)
            }
            self.transitionRetryWorkItem = retry
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: retry)
        }
        let startSynchronizedPlayback: () -> Void = { [weak self] in
            guard let self, !didStart, self.isPlaying,
                  self.transitionPlaybackGeneration == generation else { return }
            resultLock.lock()
            let succeeded = allPrerollsSucceeded
            resultLock.unlock()
            guard succeeded else {
                retryPreparation("preroll failed")
                return
            }
            didStart = true
            // The ambience belongs to the IdleScene: it rises while Hide
            // uncovers the scene and leaves when the Reveal wipe covers it.
            if stage == .hide {
                self.setAmbientScene(idle, context: context)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + revealMaskLead) { [weak self] in
                    guard let self, self.transitionPlaybackGeneration == generation else { return }
                    self.setAmbientScene(nil, context: nil)
                }
            }
            self.transitionPreparationRetryCount = 0
            self.transitionDrawablePoll = nil
            self.transitionDrawableObservations.removeAll()
            self.transitionPrerollTimeout?.cancel()
            self.transitionPrerollTimeout = nil
            self.transitionStartWorkItem?.cancel()
            self.transitionStartWorkItem = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostLayer.opacity = 1
            if !preservesOutgoingIdle && self.hasMountedNormalIdleSurface {
                // The transition tree is now the sole maskHost-equivalent
                // owner. Remove any normal or retiring Idle tree in this same
                // display transaction. This also makes Reveal resilient to a
                // stale surface left by a failed prior stage.
                self.retireOutgoingIdleSurfaceForTransition()
            }
            // Reparent the same moving ActiveScene layer into the transition
            // host. It sits above the unmasked IdleScene and below the authored
            // outline; Hide/Reveal now affect only this upper scene.
            if activeSurfaceLayer.superlayer !== hostLayer {
                activeSurfaceLayer.removeFromSuperlayer()
                hostLayer.insertSublayer(activeSurfaceLayer, above: sceneLayer)
            }
            activeSurfaceLayer.opacity = 1
            maskLayer.removeFromSuperlayer()
            maskLayer.opacity = 1
            activeSurfaceLayer.mask = maskLayer
            CATransaction.commit()
            self.revealStartupFadeIfNeeded()
            let movingLead = stage == .hide ? self.movingIdleEntryLead : nil
            if stage == .hide {
                self.idleEntryStartScheduled = true
                // Fade out any trailing ActiveScene audio over the Hide wipe
                // if an explicit "Next scene" ramp was not already installed.
                if self.player?.currentItem?.audioMix == nil, let activePlayer = self.player {
                    let currentSec = activePlayer.currentTime().seconds
                    let fadeStart = (currentSec.isFinite ? currentSec : 0) + max(0.06, movingLead ?? 0)
                    self.applyHideAudioFade(
                        startSeconds: fadeStart,
                        durationSeconds: maskDuration.isFinite && maskDuration > 0 ? maskDuration : 1
                    )
                }
            }
            let hostTime = CMClockGetTime(CMClockGetHostTimeClock())
                + CMTime(seconds: max(0.06, movingLead ?? 0), preferredTimescale: 600)
            if movingLead == nil, let activePlayer = self.player {
                // The movie starts with the wipe that uncovers it. Starting it
                // with a longer Reveal pose played its opening seconds unseen
                // (and heard) beneath the matte.
                activePlayer.automaticallyWaitsToMinimizeStalling = false
                activePlayer.setRate(1, time: activePlayer.currentTime(), atHostTime: hostTime + CMTime(
                    seconds: stage == .reveal ? revealMaskLead : 0, preferredTimescale: 600
                ))
            }
            self.transitionPlayers.forEach { transitionPlayer in
                // Host-time synchronized playback is rejected by AVFoundation
                // while the player's automatic stall waiting is enabled.
                // Every transition surface has already been prerolled, so let
                // the shared clock (rather than per-player buffering) govern
                // when mask, outline, pose and idle motion become visible.
                transitionPlayer.automaticallyWaitsToMinimizeStalling = false
                let isWipePlayer = transitionPlayer === maskPlayer || transitionPlayer === outlinePlayer
                let startTime = hostTime + CMTime(
                    seconds: isWipePlayer ? revealMaskLead : 0,
                    preferredTimescale: 600
                )
                transitionPlayer.setRate(1, time: .zero, atHostTime: startTime)
            }
            self.installTransitionWatchdog(
                defaultSeconds: (duration.isFinite ? duration : 2) + 1,
                generation: generation, stage: stage, selection: selection
            )
            NSLog("SnoopyTVScreenSaver: transition synchronized stage=%@ preroll=%.3f players=%ld wipeLead=%.3f",
                  stage.rawValue, ProcessInfo.processInfo.systemUptime - prerollStartedAt,
                  self.transitionPlayers.count, revealMaskLead)
        }
        let beginPreroll: () -> Void = { [weak self] in
            guard let self, !didBeginPreroll, self.isPlaying,
                  self.transitionPlaybackGeneration == generation else { return }
            didBeginPreroll = true
            self.transitionItemStatusObservations.removeAll()
            let group = DispatchGroup()
            for player in self.transitionPlayers {
                player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                group.enter()
                player.preroll(atRate: 1) { succeeded in
                    if !succeeded {
                        resultLock.lock()
                        allPrerollsSucceeded = false
                        resultLock.unlock()
                    }
                    group.leave()
                }
            }
            group.notify(queue: .main) { [weak self] in
                guard let self, self.isPlaying,
                      self.transitionPlaybackGeneration == generation,
                      !didStart else { return }
                self.transitionDrawablePoll = { [weak self] in
                    guard let self else { return }
                    guard self.isPlaying,
                          self.transitionPlaybackGeneration == generation,
                          !didStart else {
                        if self.transitionPlaybackGeneration == generation {
                            self.transitionDrawablePoll = nil
                        }
                        return
                    }
                    if synchronizedVideoLayers.allSatisfy(\.isReadyForDisplay) {
                        self.transitionDrawablePoll = nil
                        self.transitionDrawableObservations.removeAll()
                        // Preroll and drawables are ready; cancel the preroll
                        // timeout before waiting for the authored Hide window
                        // so a normal lead delay cannot trigger a false retry.
                        self.transitionPrerollTimeout?.cancel()
                        self.transitionPrerollTimeout = nil
                        if stage == .hide, let lead = self.movingIdleEntryLead, lead > 0.08 {
                            let startWork = DispatchWorkItem { startSynchronizedPlayback() }
                            self.transitionStartWorkItem = startWork
                            DispatchQueue.main.asyncAfter(deadline: .now() + lead - 0.06,
                                                          execute: startWork)
                        } else {
                            startSynchronizedPlayback()
                        }
                    }
                }
                self.transitionDrawableObservations = synchronizedVideoLayers.map { layer in
                    layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] _, _ in
                        DispatchQueue.main.async {
                            guard let self, self.transitionPlaybackGeneration == generation else { return }
                            self.transitionDrawablePoll?()
                        }
                    }
                }
                self.transitionDrawablePoll?()
            }
        }
        var readyItems = Set<ObjectIdentifier>()
        let expectedReadyItems = transitionPlayers.compactMap(\.currentItem).count
        transitionItemStatusObservations = transitionPlayers.compactMap { player in
            guard let item = player.currentItem else { return nil }
            return item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                DispatchQueue.main.async {
                    guard let self, self.isPlaying,
                          self.transitionPlaybackGeneration == generation,
                          !didBeginPreroll else { return }
                    switch item.status {
                    case .readyToPlay:
                        readyItems.insert(ObjectIdentifier(item))
                        if readyItems.count == expectedReadyItems { beginPreroll() }
                    case .failed:
                        resultLock.lock()
                        allPrerollsSucceeded = false
                        resultLock.unlock()
                        retryPreparation("item failed to become ready")
                    default:
                        break
                    }
                }
            }
        }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, !didStart, self.isPlaying,
                  self.transitionPlaybackGeneration == generation else { return }
            NSLog("SnoopyTVScreenSaver: transition preroll timeout stage=%@", stage.rawValue)
            retryPreparation("drawable/preroll timeout")
        }
        transitionPrerollTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: timeout)
        NSLog("SnoopyTVScreenSaver: transition prepared stage=%@ category=%@ pair=%@ parameters=%@ retainIdle=%d matteFrame=%@ sceneBounds=%@ heldActive=%d",
              stage.rawValue, selection.categoryID, selection.pairID, parameterID,
              selection.preventsIdleSceneChange ? 1 : 0,
              NSStringFromRect(viewport), NSStringFromRect(sceneLayer.frame),
              holdingActiveFrameForIdleEntry ? 1 : 0)
        return true
    }

    private func playRandomComposite(from store: AssetStore, context: SelectionContext) -> Bool {
        // SS/switcher assets are intentionally excluded from runtime playback.
        return playIdleCharacterComposite(from: store, context: context)
    }

    private struct PhasedVideoPlan {
        let urls: [URL]
        let sprite: SpriteRecord
        let loopCount: Int
        /// What each URL is to a timeline that "Next scene" may end early.
        var roles: [PhasedPieceRole] = []
    }

    private struct VisitorPlaybackPlan {
        let assetID: String
        let media: PhasedVideoPlan
        let ignoresSceneOffset: Bool
        let isFullscreenEffect: Bool
        let isBackgroundPlane: Bool
    }

    private func phaseRank(_ sprite: SpriteRecord) -> Int {
        let phase = sprite.phase ?? sprite.contentPath ?? sprite.metadataPath ?? ""
        if phase.localizedCaseInsensitiveContains("intro") { return 0 }
        if phase.localizedCaseInsensitiveContains("loop") { return 1 }
        if phase.localizedCaseInsensitiveContains("outro") { return 2 }
        return 1
    }

    private func videoURL(for asset: AssetRecord, sprite: SpriteRecord, store: AssetStore) -> URL? {
        guard let base = sprite.assetBaseName else { return nil }
        if let directory = try? store.url(for: asset) {
            let name = asset.media?.first(where: { $0.name == base + ".mov" })?.name ?? base + ".mov"
            let original = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: original.path) {
                registerSpriteAudio(for: original, asset: asset, sprite: sprite)
                return original
            }
        }
        let proxy = derivedMediaStore?.url(assetID: asset.id, baseName: base)
        if let proxy { registerSpriteAudio(for: proxy, asset: asset, sprite: sprite) }
        return proxy
    }

    private func registerSpriteAudio(for mediaURL: URL, asset: AssetRecord, sprite: SpriteRecord) {
        guard let spriteAudio, let base = sprite.assetBaseName, spriteAudioByMediaURL[mediaURL] == nil else { return }
        let variants = spriteAudio.variants(assetID: asset.id, spriteBaseName: base)
        if !variants.isEmpty { spriteAudioByMediaURL[mediaURL] = variants }
    }

    /// Only one surface of a process is heard: previews in System Settings
    /// never are, and of several displays showing the same or different
    /// scenes the first to start owns the output until it stops.
    private var emitsSound: Bool {
        guard bounds.width >= 400, !isSilentPreview, !isStopping, !stillMode, !soundSuppressed,
              !hostSuppressesSound,
              spriteAudio?.isEmpty == false || ambientBeds?.isEmpty == false,
              ProcessInfo.processInfo.environment["SNOOPY_DISABLE_SOUND"] != "1" else {
            SnoopyAudioFocus.release(self)
            return false
        }
        let enabled = (showsDesktopOnly
            ? SnoopyPreferences.wallpaperSoundEnabled : SnoopyPreferences.soundEnabled)
            && SnoopyPreferences.soundAllowed(displayCount: NSScreen.screens.count)
        guard enabled else {
            SnoopyAudioFocus.release(self)
            return false
        }
        return SnoopyAudioFocus.claim(self)
    }

    /// Whether newly-created items should carry their paired sprite audio
    /// tracks so turning sound on mid-scene (or transitioning from a silent
    /// desktop wallpaper into the screen saver) unmutes immediately instead
    /// of staying silent for the remainder of the clip.
    private var canAttachSpriteAudio: Bool {
        bounds.width >= 400 && !isSilentPreview && !isStopping && !stillMode && !soundSuppressed
            && spriteAudio?.isEmpty == false
            && ProcessInfo.processInfo.environment["SNOOPY_DISABLE_SOUND"] != "1"
    }

    /// WallpaperAgent tells previews apart reliably. The legacy host has
    /// reported `isPreview` for a saver filling its display, so there a
    /// preview is also smaller than the display.
    private var isSilentPreview: Bool {
        guard isPreview else { return false }
        if Self.hostedByWallpaperExtension { return true }
        guard let screen = window?.screen else { return true }
        return bounds.width < screen.frame.width - 1 || bounds.height < screen.frame.height - 1
    }

    private var soundVolume: Float { emitsSound ? Float(SnoopyPreferences.soundVolume) : 0 }

    /// A movie that carries sound would otherwise hold the display awake
    /// for as long as it plays, which the silent movies never did.
    private func prepareForSound(_ player: AVPlayer) {
        applySoundOutput(to: player, volume: soundVolume)
        player.preventsDisplaySleepDuringVideoPlayback = false
    }

    private func applySoundOutput(to player: AVPlayer, volume: Float) {
        let audible = volume > 0
        player.volume = volume
        player.isMuted = !audible
        if let item = player.currentItem {
            for track in item.tracks where track.assetTrack?.mediaType == .audio {
                track.isEnabled = audible
            }
        }
        if let queue = player as? AVQueuePlayer {
            for item in queue.items() {
                for track in item.tracks where track.assetTrack?.mediaType == .audio {
                    track.isEnabled = audible
                }
            }
        }
    }

    /// Audio output keeps the Mac from idle sleeping, so nothing may sound
    /// once the displays are asleep even if the host keeps this view running.
    private func observeDisplaySleep() {
        guard displaySleepObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for (names, asleep) in [([NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification], true),
                                ([NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification], false)] {
            for name in names {
                displaySleepObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    self?.soundSuppressed = asleep
                    self?.refreshSoundOutput()
                })
            }
        }
        soundSettingsObserver = DistributedNotificationCenter.default().addObserver(
            forName: SnoopyCompanionBridge.soundSettingsNotification, object: nil, queue: .main
        ) { [weak self] _ in
            SnoopyPreferences.defaults.synchronize()
            self?.refreshSoundOutput()
        }
    }

    private func stopObservingDisplaySleep() {
        displaySleepObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        displaySleepObservers.removeAll()
        if let soundSettingsObserver { DistributedNotificationCenter.default().removeObserver(soundSettingsObserver) }
        soundSettingsObserver = nil
    }

    /// Follows the settings while media is already playing.
    private func refreshSoundOutput() {
        let volume = soundVolume
        ([player, retiringCompositePlayer, visitorPlayer, frameAudioPlayer].compactMap { $0 }
            + transitionPlayers + retiringTransitionPlayers)
            .forEach { applySoundOutput(to: $0, volume: volume) }
        ambientAudio.volume = volume
        if volume == 0, ambientPlanKey != nil, !emitsSound { setAmbientScene(nil, context: nil, fadeDuration: 0.3) }
        // Sound turned on during an IdleScene: its ambience starts now rather
        // than at the next scene. Movies and transitions keep their own rules.
        if volume > 0, ambientPlanKey == nil, playerLayer == nil, transitionHostView == nil,
           let idleID = sessionState.currentIdleSceneID, let idle = playbackGraph?.assetsByID[idleID] {
            setAmbientScene(idle, context: currentContext(), fadeDuration: 0.3)
        }
    }

    /// Movies carry no sound of their own. When the sprite has a clip, play
    /// both from one item so every pause, synchronized start and teardown of
    /// the picture also applies to its sound.
    private func soundItem(for url: URL) -> AVPlayerItem {
        guard canAttachSpriteAudio, spriteAudioByMediaURL[url] != nil,
              let item = seamlessVideoItem(for: [url]) else {
            return AVPlayerItem(url: url)
        }
        return item
    }

    private func setAmbientScene(_ idle: AssetRecord?, context: SelectionContext?, fadeDuration: TimeInterval = 2) {
        guard let idle, let context, let ambientBeds, emitsSound else {
            if ambientPlanKey != nil {
                NSLog("SnoopyTVScreenSaver: ambient bed stopped")
                ambientPlanKey = nil
                ambientAudio.stop(fadeDuration: fadeDuration)
            }
            return
        }
        // One bed per scene residency and day part; re-resolving on every
        // character animation would restart its one-shot layers.
        let seasons = context.calendarEvents.intersection(["spring", "summer", "fall", "winter"]).sorted()
        let key = ([idle.id, context.timeOfDay ?? ""] + seasons).joined(separator: "|")
        guard key != ambientPlanKey else { return }
        let plan = ambientBeds.plan(for: idle, context: context, seed: seed)
        ambientPlanKey = key
        ambientAudio.volume = soundVolume
        ambientAudio.play(plan, fadeDuration: fadeDuration)
        NSLog("SnoopyTVScreenSaver: ambient bed scene=%@ location=%@ base=%@ background=%ld foreground=%ld",
              idle.id, plan.sceneLocation, plan.base?.id ?? "none", plan.background.count, plan.foreground.count)
    }

    private func phasedVideoPlan(
        for asset: AssetRecord, store: AssetStore,
        repeatOneShot: Bool = false, visitorLoop: Bool = false
    ) -> PhasedVideoPlan? {
        let sprites = asset.sprites.sorted { phaseRank($0) < phaseRank($1) }
        guard !sprites.isEmpty else { return nil }
        var intro: [URL] = []
        var loop: [URL] = []
        var outro: [URL] = []
        var representative: SpriteRecord?
        for sprite in sprites {
            guard let url = videoURL(for: asset, sprite: sprite, store: store) else { continue }
            representative = representative ?? sprite
            switch phaseRank(sprite) {
            case 0: intro.append(url)
            case 2: outro.append(url)
            default: loop.append(url)
            }
        }
        guard let representative, !(intro.isEmpty && loop.isEmpty && outro.isEmpty) else { return nil }
        let hasExplicitPhases = sprites.contains { sprite in
            let value = sprite.phase ?? sprite.contentPath ?? ""
            return value.localizedCaseInsensitiveContains("intro")
                || value.localizedCaseInsensitiveContains("loop")
                || value.localizedCaseInsensitiveContains("outro")
        }
        let isFrameSequenceProxy = sprites.contains { $0.spriteType == "frameSequence" }
        // Apple stretches a base pose, an additional pose, a phased moment
        // and a visitor to a length drawn from its duration pool, repeating
        // the Loop between Intro and Outro.
        func filling(_ duration: TimeInterval) -> Int {
            PhasedTimeline.loopCount(
                toFill: duration, intro: estimatedDuration(of: intro),
                loop: estimatedDuration(of: loop), outro: estimatedDuration(of: outro)
            )
        }
        let loops: Int
        if let testLoops = ProcessInfo.processInfo.environment["SNOOPY_TEST_COMPOSITE_LOOPS"].flatMap(Int.init) {
            loops = max(1, testLoops)
        } else if asset.kind == "characterBasePose" {
            let remaining = idleSceneStartedAt.map { idleSceneTargetDuration - (decisionUptime - $0) }
            loops = filling(sessionState.basePoseDuration(remainingIdleSceneTime: remaining, seed: seed))
        } else if asset.kind == "characterAdditionalPose" {
            // The HEVC-alpha proxy preserves the authored Intro/Loop/Outro
            // split. Apple repeats AP Loop to meet its duration pool; treating
            // every converted HEIC phase as a one-shot produced 1–2s scenes.
            loops = filling(sessionState.additionalPoseDuration(seed: seed))
        } else if isFrameSequenceProxy {
            // HEIC sequences remain authored one-shots even when their
            // metadata happens to contain named phase folders. The HEVC-alpha
            // proxy is only a lower-CPU transport for that exact frame list.
            loops = 1
        } else if hasExplicitPhases, visitorLoop {
            loops = filling(sessionState.visitorDuration(
                isWeather: RelevancyScorer().isWeatherItem(asset), seed: seed
            ))
        } else if hasExplicitPhases, asset.kind == "characterMoment" {
            loops = filling(sessionState.characterMomentDuration(seed: seed))
        } else if hasExplicitPhases {
            // Native MOV animations repeat only their Loop phase; Intro and
            // Outro remain one-shot.
            loops = sessionState.loopCount(seed: seed)
        } else if repeatOneShot {
            let remaining = idleSceneStartedAt.map { idleSceneTargetDuration - (decisionUptime - $0) }
            loops = filling(sessionState.basePoseDuration(remainingIdleSceneTime: remaining, seed: seed))
        } else {
            loops = 1
        }
        seed &+= 1
        var urls = intro
        if !hasExplicitPhases && !repeatOneShot {
            urls.append(contentsOf: loop)
            urls.append(contentsOf: outro)
        } else if loop.isEmpty {
            urls.append(contentsOf: outro)
        } else {
            for _ in 0..<loops { urls.append(contentsOf: loop) }
            urls.append(contentsOf: outro)
        }
        var roles = [PhasedPieceRole](
            repeating: asset.kind == "characterBasePose" ? .rest : .authored, count: urls.count
        )
        if asset.kind == "characterAdditionalPose", loop.count == 1, !outro.isEmpty,
           urls.count == intro.count + loops + outro.count {
            if pendingOutroAssetID == asset.id {
                // Its Intro and a whole number of Loop passes are on screen.
                pendingOutroAssetID = nil
                return PhasedVideoPlan(urls: outro, sprite: representative, loopCount: 0,
                                       roles: outro.map { _ in .authored })
            }
            for pass in 1..<loops { roles[intro.count + pass] = .repeatedLoop(assetID: asset.id) }
        }
        return PhasedVideoPlan(urls: urls, sprite: representative, loopCount: loops, roles: roles)
    }

    private func startVideoComposition(
        assetID: String,
        backgroundImage: URL?,
        backgroundVideo: URL? = nil,
        backgroundSprite: SpriteRecord?,
        plan: PhasedVideoPlan,
        palette: (background: NSColor, overlay: NSColor?),
        pendingPoseID: String?,
        visitor: VisitorPlaybackPlan? = nil,
        characterAnimationKind: CharacterAnimationKind? = nil,
        recordedCharacterAnimations: [(CharacterAnimationKind, TimeInterval)] = [],
        onAbandon: (() -> Void)? = nil
    ) -> Bool {
        guard !plan.urls.isEmpty, let seamlessItem = seamlessVideoItem(for: plan.urls) else { return false }
        // A joining display starts the character where the leader has it.
        let joinAnchor = joinVideoAnchor
        var joinStart = joinAnchor.map { Self.joinStartTime($0, lead: 0.6) } ?? .zero
        // The leader holds the character's last frame while a longer visitor
        // finishes; show that frame instead of seeking past the end.
        let compositeDuration = seamlessItem.asset.duration.seconds
        let joinHoldsLastFrame = joinAnchor != nil && compositeDuration.isFinite
            && joinStart.seconds > compositeDuration - 0.1
        if joinHoldsLastFrame {
            joinStart = CMTime(seconds: max(0, compositeDuration - 1.0 / 24), preferredTimescale: 600)
        }
        // A joining display shows the visitor the leader has on screen,
        // wherever it came from; a decision's own visitor only starts when
        // none is (the leader cannot start one over another).
        let joinVisitor = joinLayerAnchor.flatMap { layers in layers.visitor.map { (layers, $0) } }
        let visitor = joinVisitor?.1.plan ?? (joinAnchor == nil ? visitor : nil)
        let estimatedSeconds = estimatedDuration(of: plan.urls)
        let visitorSeconds = visitor.map { estimatedDuration(of: $0.media.urls) } ?? 0
        let isReplacingRetainedSurface = hasRetiringPlaybackSurface
        let deferVisitorStart = joinVisitor == nil && isReplacingRetainedSurface
        var visitorInstalled = false
        installCompositeBackdrop(backgroundImage: backgroundImage, backgroundVideo: backgroundVideo,
                                 backgroundSprite: backgroundSprite, palette: palette)
        if let visitor, visitor.isBackgroundPlane {
            visitorInstalled = installVisitor(visitor,
                                              finishesPlayback: joinVisitor?.1.finishesPlayback
                                                  ?? (visitorSeconds > estimatedSeconds),
                                              joining: joinVisitor,
                                              deferStart: deferVisitorStart)
        }
        self.foregroundSprite = plan.sprite
        let frame = compositeFrame(for: plan.sprite)
        let host = NSView(frame: frame)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        // An opacity of zero can keep AVPlayerLayer out of the render tree and
        // prevent readyForDisplay from ever becoming true. Keep the incoming
        // tree participating in composition without making it perceptible.
        host.layer?.opacity = isReplacingRetainedSurface ? 0.001 : 1
        addSubview(host)
        compositeVideoHostView = host

        // A multi-item AVQueuePlayer briefly exposes the transparent backdrop
        // while VideoToolbox switches decoders between Intro/Loop/Outro or an
        // action and its returning BasePose. A single composition item lets
        // AVFoundation pre-roll the complete authored timeline without an
        // item-boundary drawable gap. Do not put that sole item back into an
        // advancing AVQueuePlayer: advancing the final item clears currentItem
        // before the end notification can retain its last drawable.
        let items = [seamlessItem]
        let queue = AVPlayer(playerItem: seamlessItem)
        prepareForSound(queue)
        queue.actionAtItemEnd = .pause
        let videoLayer = AVPlayerLayer(player: queue)
        videoLayer.frame = host.bounds
        videoLayer.videoGravity = .resize
        videoLayer.backgroundColor = NSColor.clear.cgColor
        host.layer?.addSublayer(videoLayer)
        // AVAssetImageGenerator does not reproduce every HEVC-alpha first
        // frame exactly. It is safe for a cold start, but must never replace a
        // retained authored surface during an internal composite handoff.
        if !isReplacingRetainedSurface, joinAnchor == nil, let image = videoPlaceholderImage(at: plan.urls[0]) {
            let placeholder = CALayer()
            placeholder.frame = host.bounds
            placeholder.contents = image
            placeholder.contentsGravity = .resize
            placeholder.backgroundColor = NSColor.clear.cgColor
            host.layer?.addSublayer(placeholder)
            compositeVideoPlaceholderLayer = placeholder
        }
        keepRetiringPlaybackSurfaceAbove(host)
        if let visitor, !visitor.isBackgroundPlane {
            visitorInstalled = installVisitor(visitor,
                                              finishesPlayback: joinVisitor?.1.finishesPlayback
                                                  ?? (visitorSeconds > estimatedSeconds),
                                              joining: joinVisitor,
                                              deferStart: deferVisitorStart)
        }
        let installedVisitorPlayer = visitorInstalled ? self.visitorPlayer : nil
        let visitorControlsCompletion = visitorInstalled
            && (joinVisitor?.1.finishesPlayback ?? (visitorSeconds > estimatedSeconds))
        // Foreground visitors are installed after the incoming character host.
        // Re-establish the retained character/reveal directly above the
        // incoming host while leaving foreground visitors above both.
        keepRetiringPlaybackSurfaceAbove(host)
        player = queue
        compositeVideoLayer = videoLayer
        currentAssetID = assetID
        self.pendingBasePoseID = pendingPoseID
        isPlaying = true
        NSLog("SnoopyTVScreenSaver: hardware composition %@ items=%ld loops=%d visitorDuration=%.3f frame=%@",
              assetID, plan.urls.count, plan.loopCount, visitorSeconds, NSStringFromRect(frame))
        let pieceEnds = (seamlessItem.asset as? AVComposition)?.tracks(withMediaType: .video).first?
            .segments.map(\.timeMapping.target.end) ?? []
        compositeTimeline = pieceEnds.count == plan.roles.count ? (pieceEnds, plan.roles) : nil
        if idleSceneChangeRequested || nextActionRequested, pendingSceneStages.isEmpty { endIdleCompositeEarly() }

        // Short BP_To_BP and reaction clips can finish almost completely
        // before an unprimed AVPlayerLayer presents its first drawable. Require
        // both a successful preroll and an actual layer drawable before the
        // old authored surface is atomically exchanged for the new one.
        compositePlaybackGeneration &+= 1
        let generation = compositePlaybackGeneration
        var didBeginPreroll = false
        var didFinishPreroll = false
        var didStart = false
        var abandonIncoming: ((String) -> Void)!

        abandonIncoming = { [weak self, weak queue, weak host, weak videoLayer] reason in
            guard let self, let queue, let host, !didStart,
                  self.compositePlaybackGeneration == generation,
                  self.player === queue else { return }
            didStart = true
            self.compositePrerollTimeout?.cancel()
            self.compositePrerollTimeout = nil
            self.compositeDrawablePoll = nil
            self.compositeVideoReadyObservation = nil
            self.compositeBackdropReadyObservation = nil
            self.compositeItemStatusObservation = nil
            if let observer = self.playerBoundaryObserver {
                queue.removeTimeObserver(observer)
                self.playerBoundaryObserver = nil
            }
            self.compositeTimeline = nil
            if let observer = self.playerEndObserver { NotificationCenter.default.removeObserver(observer) }
            if let observer = self.playerFailureObserver { NotificationCenter.default.removeObserver(observer) }
            self.playerEndObserver = nil
            self.playerFailureObserver = nil
            self.compositeVideoPlaceholderLayer?.removeFromSuperlayer()
            self.compositeVideoPlaceholderLayer = nil
            self.teardownPlayerLayer(videoLayer)
            self.teardownPlayer(queue)
            self.teardownPlayerLayers(in: host.layer)
            host.removeFromSuperview()
            if let installedVisitorPlayer, self.visitorPlayer === installedVisitorPlayer {
                self.removeVisitorPlayback()
            }
            if let onAbandon, self.compositeAbandonCount < Self.maxCompositeAbandonRollbacks {
                self.compositeAbandonCount += 1
                onAbandon()
            }
            self.player = nil
            self.compositeVideoLayer = nil
            self.compositeVideoHostView = nil
            self.currentAssetID = nil
            self.pendingBasePoseID = nil
            self.isPlaying = false
            self.compositePlaybackGeneration &+= 1
            NSLog("SnoopyTVScreenSaver: discarded unready composite %@ (%@); retaining outgoing surface",
                  assetID, reason)
            if !self.requestDisplayRestart() { self.scheduleNext(after: 0.1) }
        }

        compositeDrawablePoll = { [weak self, weak queue, weak videoLayer, weak host] in
            guard let self else { return }
            guard let queue, let videoLayer, let host else {
                if self.compositePlaybackGeneration == generation {
                    self.compositeDrawablePoll = nil
                }
                return
            }
            guard !didStart, self.isPlaying,
                  self.compositePlaybackGeneration == generation,
                  self.player === queue else {
                if self.compositePlaybackGeneration == generation {
                    self.compositeDrawablePoll = nil
                }
                return
            }
            guard didFinishPreroll, videoLayer.isReadyForDisplay else { return }
            if let backgroundLayer = self.backgroundVideoLayer,
               !backgroundLayer.isReadyForDisplay {
                return
            }
            didStart = true
            self.compositeAbandonCount = 0
            self.compositeDrawablePoll = nil
            self.compositePrerollTimeout?.cancel()
            self.compositePrerollTimeout = nil
            self.compositeVideoReadyObservation = nil
            self.compositeBackdropReadyObservation = nil
            self.compositeItemStatusObservation = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            host.layer?.opacity = 1
            if deferVisitorStart, let installedVisitorPlayer,
               self.visitorPlayer === installedVisitorPlayer {
                self.visitorHostView?.layer?.opacity = 1
            }
            self.backgroundVideoPlaceholderLayer?.removeFromSuperlayer()
            self.backgroundVideoPlaceholderLayer = nil
            self.backgroundVideoReadyObservation = nil
            self.compositeVideoPlaceholderLayer?.removeFromSuperlayer()
            self.compositeVideoPlaceholderLayer = nil
            self.retirePreviousPlaybackSurfaces()
            CATransaction.commit()
            if deferVisitorStart, let installedVisitorPlayer,
               self.visitorPlayer === installedVisitorPlayer {
                self.startDeferredVisitorPlayback(installedVisitorPlayer)
            }
            self.revealStartupFadeIfNeeded()
            if !recordedCharacterAnimations.isEmpty {
                for (kind, duration) in recordedCharacterAnimations {
                    self.sessionState.recordCharacterAnimation(kind, duration: duration)
                }
            } else if let characterAnimationKind {
                self.sessionState.recordCharacterAnimation(characterAnimationKind, duration: estimatedSeconds)
            }
            self.installWatchdog(defaultSeconds: max(estimatedSeconds, visitorSeconds) + 3)
            if joinHoldsLastFrame {
                NSLog("SnoopyTVScreenSaver: joined on the held last frame of %@", assetID)
            } else if let joinAnchor, !Self.startJoined(queue, at: joinStart, anchor: joinAnchor) {
                // Prepared too slowly: catch up with the leader.
                let showAt = ProcessInfo.processInfo.systemUptime + 0.3
                self.startAligned(queue, at: joinAnchor.movieTime(at: showAt), showingAt: showAt)
            } else if joinAnchor == nil {
                queue.play()
            }
            NSLog("SnoopyTVScreenSaver: composite surface committed %@ time=%.3f",
                  assetID, queue.currentTime().seconds)
        }

        compositeVideoReadyObservation = videoLayer.observe(
            \.isReadyForDisplay, options: [.initial, .new]
        ) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.compositePlaybackGeneration == generation else { return }
                self.compositeDrawablePoll?()
            }
        }
        compositeBackdropReadyObservation = backgroundVideoLayer?.observe(
            \.isReadyForDisplay, options: [.initial, .new]
        ) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, self.compositePlaybackGeneration == generation else { return }
                self.compositeDrawablePoll?()
            }
        }
        compositeItemStatusObservation = queue.observe(
            \.status, options: [.initial, .new]
        ) { [weak self, weak queue] player, _ in
            DispatchQueue.main.async {
                guard let self, let queue, !didBeginPreroll, !didStart,
                      self.isPlaying, self.compositePlaybackGeneration == generation,
                      self.player === queue else { return }
                switch player.status {
                case .readyToPlay:
                    didBeginPreroll = true
                    queue.seek(to: joinStart, toleranceBefore: .zero, toleranceAfter: .zero)
                    queue.preroll(atRate: 1) { succeeded in
                        DispatchQueue.main.async {
                            if succeeded {
                                didFinishPreroll = true
                                guard self.compositePlaybackGeneration == generation else { return }
                                self.compositeDrawablePoll?()
                            } else {
                                abandonIncoming("preroll failed")
                            }
                        }
                    }
                case .failed:
                    abandonIncoming("player failed to become ready")
                default:
                    break
                }
            }
        }
        if let last = items.last {
            playerEndObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: last, queue: .main
            ) { [weak self, weak queue] _ in
                // Keep currentItem and its final decoded frame attached until
                // the next MOV/HEIC surface has committed in one transaction.
                queue?.pause()
                NSLog("SnoopyTVScreenSaver: composite MOV ended currentItemRetained=%d",
                      queue?.currentItem === last ? 1 : 0)
                let visitorStillControlsCompletion = visitorControlsCompletion
                    && self?.visitorPlayer != nil
                    && self?.currentVisitorPlan?.finishesPlayback == true
                if !visitorStillControlsCompletion {
                    self?.finishCurrentPlayback("phased video ended")
                }
            }
        }
        playerFailureObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: nil, queue: .main
        ) { [weak self] note in
            guard let failedItem = note.object as? AVPlayerItem,
                  items.contains(where: { $0 === failedItem }) else { return }
            NSLog("SnoopyTVScreenSaver: phased video failed %@", String(describing: note.userInfo))
            if didStart {
                self?.finishCurrentPlayback("phased video failed")
            } else {
                abandonIncoming("video failed before first drawable")
            }
        }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, !didStart, self.isPlaying,
                  self.compositePlaybackGeneration == generation else { return }
            NSLog("SnoopyTVScreenSaver: composite preroll timeout %@", assetID)
            abandonIncoming("drawable/preroll timeout")
        }
        compositePrerollTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: timeout)
        return true
    }

    private func estimatedDuration(of urls: [URL]) -> TimeInterval {
        urls.reduce(0.0) { partial, url in
            let seconds = mediaDuration(of: url)
            return partial + (seconds.isFinite && seconds > 0 ? seconds : 2)
        }
    }

    private func cachedURLAsset(for url: URL) -> AVURLAsset {
        if let existing = urlAssetCache[url] { return existing }
        if urlAssetCache.count >= 256 { urlAssetCache.removeAll(keepingCapacity: true) }
        let asset = AVURLAsset(url: url)
        urlAssetCache[url] = asset
        return asset
    }

    private func mediaDuration(of url: URL) -> TimeInterval {
        if let known = mediaDurations[url] { return known }
        let seconds = cachedURLAsset(for: url).duration.seconds
        mediaDurations[url] = seconds
        return seconds
    }

    /// Hide, the composite that follows it and Reveal all mount the same
    /// IdleScene picture; decode it once per residency.
    private func idleBackdropCGImage(at url: URL, maxPixelSize: Int) -> CGImage? {
        if let known = idleBackdropImage, known.url == url, known.maxPixelSize == maxPixelSize { return known.image }
        guard let image = decodedCGImage(at: url, maxPixelSize: maxPixelSize) else { return nil }
        idleBackdropImage = (url, maxPixelSize, image)
        return image
    }

    private func seamlessVideoItem(for urls: [URL]) -> AVPlayerItem? {
        let composition = AVMutableComposition()
        guard let destination = composition.addMutableTrack(
            withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid
        ) else { return nil }
        var cursor = CMTime.zero
        var copiedTransform = false
        let attachAudio = canAttachSpriteAudio
        var soundTrack: AVMutableCompositionTrack?
        var soundClips: [String] = []
        do {
            for url in urls {
                let asset = cachedURLAsset(for: url)
                guard let source = asset.tracks(withMediaType: .video).first else { return nil }
                let duration = asset.duration
                guard duration.isValid, CMTimeCompare(duration, .zero) > 0 else { return nil }
                if !copiedTransform {
                    destination.preferredTransform = source.preferredTransform
                    copiedTransform = true
                }
                // Proxies contain exactly the authored frames, starting at
                // t=0. Decoder readiness is handled by preroll above; trimming
                // a frame here deletes it on every Intro/Loop/Outro occurrence.
                try destination.insertTimeRange(
                    CMTimeRange(start: .zero, duration: duration), of: source, at: cursor
                )
                // A clip is authored exactly as long as its sprite; each
                // pass of a loop draws another of its takes.
                if attachAudio, let variants = spriteAudioByMediaURL[url],
                   let clipURL = variants.filter({ variants.count == 1 || $0.lastPathComponent != soundClips.last })
                       .randomElement() {
                    let clip = cachedURLAsset(for: clipURL)
                    if let sound = clip.tracks(withMediaType: .audio).first,
                       let track = soundTrack ?? composition.addMutableTrack(
                           withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
                       ) {
                        soundTrack = track
                        let length = CMTimeMinimum(clip.duration, duration)
                        try? track.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: sound, at: cursor)
                        soundClips.append(clipURL.lastPathComponent)
                    }
                }
                cursor = CMTimeAdd(cursor, duration)
            }
        } catch {
            NSLog("SnoopyTVScreenSaver: unable to assemble seamless composite item %@",
                  String(describing: error))
            return nil
        }
        guard CMTimeCompare(cursor, .zero) > 0 else { return nil }
        if !soundClips.isEmpty {
            NSLog("SnoopyTVScreenSaver: sound %@%@", soundClips.joined(separator: ", "),
                  emitsSound ? "" : " (muted)")
        }
        return AVPlayerItem(asset: composition)
    }

    @discardableResult
    private func installVisitor(_ visitor: VisitorPlaybackPlan, finishesPlayback: Bool,
                                joining join: (layers: LayerAnchor, visitor: VisitorAnchor)? = nil,
                                deferStart: Bool = false) -> Bool {
        guard visitorPlayer == nil else { return false }
        // A joining display starts the leader's visitor at the piece and
        // time the leader shows when this one is ready.
        var firstIndex = 0
        var joinStart: (time: TimeInterval, uptime: TimeInterval)?
        if let join {
            let showAt = ProcessInfo.processInfo.systemUptime + 0.6
            var index = join.visitor.itemIndex
            var time = join.visitor.itemTime + showAt - join.layers.uptime
            while index < visitor.media.urls.count {
                let duration = mediaDuration(of: visitor.media.urls[index])
                guard duration.isFinite, duration > 0, time >= duration else { break }
                time -= duration
                index += 1
            }
            guard index < visitor.media.urls.count else { return false }
            firstIndex = index
            joinStart = (time, showAt)
        }
        let items = visitor.media.urls[firstIndex...].map(soundItem(for:))
        guard !items.isEmpty else { return false }
        let queue = AVQueuePlayer(items: items)
        queue.actionAtItemEnd = .advance
        prepareForSound(queue)
        let frame = visitor.isFullscreenEffect
            ? activeVideoViewportFrame()
            : compositeFrame(for: visitor.media.sprite, ignoresSceneOffset: visitor.ignoresSceneOffset)
        let host = NSView(frame: frame)
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        let shouldDeferStart = deferStart && joinStart == nil
        if shouldDeferStart { host.layer?.opacity = 0.001 }
        let videoLayer = AVPlayerLayer(player: queue)
        videoLayer.frame = host.bounds
        videoLayer.videoGravity = .resize
        videoLayer.backgroundColor = NSColor.clear.cgColor
        host.layer?.addSublayer(videoLayer)
        if joinStart == nil, let image = videoPlaceholderImage(at: visitor.media.urls[0]) {
            let placeholder = CALayer()
            placeholder.frame = host.bounds
            placeholder.contents = image
            placeholder.contentsGravity = .resize
            placeholder.backgroundColor = NSColor.clear.cgColor
            host.layer?.addSublayer(placeholder)
            visitorPlaceholderLayer = placeholder
            visitorReadyObservation = videoLayer.observe(
                \.isReadyForDisplay, options: [.initial, .new]
            ) { [weak self, weak videoLayer] _, _ in
                guard videoLayer?.isReadyForDisplay == true else { return }
                DispatchQueue.main.async {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    self?.visitorPlaceholderLayer?.removeFromSuperlayer()
                    self?.visitorPlaceholderLayer = nil
                    self?.visitorReadyObservation = nil
                    CATransaction.commit()
                }
            }
        }
        // Apple's planes run, back to front: background effect, background
        // visitor, background character, centerpiece (the idle scene), then
        // the foreground ones. A background visitor such as Charlie Brown
        // with his kite passes behind the doghouse, not between it and Snoopy.
        if visitor.isBackgroundPlane, let centerpiece = backgroundVideoHostView ?? backgroundImageView,
           centerpiece.superview === self {
            addSubview(host, positioned: .below, relativeTo: centerpiece)
        } else {
            addSubview(host)
        }
        visitorPlayer = queue
        visitorLayer = videoLayer
        visitorHostView = host
        visitorSprite = visitor.media.sprite
        visitorIgnoresSceneOffset = visitor.ignoresSceneOffset || visitor.isFullscreenEffect
        visitorIsFullscreenEffect = visitor.isFullscreenEffect
        visitorStartDeferred = shouldDeferStart
        currentVisitorPlan = (visitor, finishesPlayback)
        if let last = items.last {
            visitorEndObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: last, queue: .main
            ) { [weak self, weak queue] _ in
                guard let self, let queue, self.visitorPlayer === queue else { return }
                // Its queue is empty now; a player left behind would keep
                // every later visitor of this IdleScene from starting.
                self.removeVisitorPlayback()
                if finishesPlayback {
                    self.finishCurrentPlayback("visitor duration completed")
                }
            }
        }
        let handleVisitorFailure: (AVPlayerItem, String) -> Void = { [weak self, weak queue] failedItem, reason in
            guard let self, let queue, self.visitorPlayer === queue else { return }
            NSLog("SnoopyTVScreenSaver: visitor %@ item failed (%@)", visitor.assetID, reason)
            let isLastItem = failedItem === items.last || queue.items().count <= 1
            if !isLastItem {
                queue.remove(failedItem)
            }
            if isLastItem || queue.items().isEmpty {
                self.removeVisitorPlayback()
                // Only advance immediately when the visitor owned completion
                // and the character animation has already finished waiting.
                let characterFinished = (self.frameView != nil && self.frameDisplayLink == nil
                    && self.frameDrawablePoll == nil)
                    || (self.compositeVideoLayer != nil && self.compositeDrawablePoll == nil
                        && self.player?.rate == 0)
                if finishesPlayback && characterFinished {
                    self.finishCurrentPlayback("visitor failed")
                }
            }
        }
        visitorFailureObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: nil, queue: .main
        ) { note in
            guard let failedItem = note.object as? AVPlayerItem,
                  items.contains(where: { $0 === failedItem }) else { return }
            handleVisitorFailure(failedItem, String(describing: note.userInfo))
        }
        visitorItemStatusObservations = items.map { item in
            item.observe(\.status, options: [.initial, .new]) { item, _ in
                guard item.status == .failed else { return }
                DispatchQueue.main.async {
                    handleVisitorFailure(item, String(describing: item.error))
                }
            }
        }
        if let joinStart {
            startAligned(queue, at: joinStart.time, showingAt: joinStart.uptime)
        } else if !shouldDeferStart {
            queue.play()
            if ProcessInfo.processInfo.environment["SNOOPY_FORCE_VISITOR_ID"] == nil,
               nextVisitorScheduleIndex < visitorScheduleTimes.count {
                let elapsed = idleSceneStartedAt.map { decisionUptime - $0 } ?? 0
                NSLog("SnoopyTVScreenSaver: visitor schedule fired index=%d target=%.1f actual=%.1f",
                      nextVisitorScheduleIndex, visitorScheduleTimes[nextVisitorScheduleIndex], elapsed)
                nextVisitorScheduleIndex += 1
            }
        }
        let planeName = visitor.media.sprite.plane ?? "unknown"
        NSLog("SnoopyTVScreenSaver: visitor %@ items=%ld fullscreen=%d plane=%@ deferred=%d",
              visitor.assetID, items.count, visitor.isFullscreenEffect ? 1 : 0, planeName,
              shouldDeferStart ? 1 : 0)
        return true
    }

    private func startDeferredVisitorPlayback(_ queue: AVQueuePlayer) {
        guard visitorPlayer === queue, visitorStartDeferred else { return }
        visitorStartDeferred = false
        visitorHostView?.layer?.opacity = 1
        queue.play()
        if ProcessInfo.processInfo.environment["SNOOPY_FORCE_VISITOR_ID"] == nil,
           nextVisitorScheduleIndex < visitorScheduleTimes.count {
            let elapsed = idleSceneStartedAt.map { decisionUptime - $0 } ?? 0
            NSLog("SnoopyTVScreenSaver: visitor schedule fired index=%d target=%.1f actual=%.1f",
                  nextVisitorScheduleIndex, visitorScheduleTimes[nextVisitorScheduleIndex], elapsed)
            nextVisitorScheduleIndex += 1
        }
    }

    private func removeVisitorPlayback() {
        if let observer = visitorEndObserver { NotificationCenter.default.removeObserver(observer) }
        visitorEndObserver = nil
        if let observer = visitorFailureObserver { NotificationCenter.default.removeObserver(observer) }
        visitorFailureObserver = nil
        visitorItemStatusObservations.removeAll()
        visitorStartDeferred = false
        teardownPlayerLayer(visitorLayer)
        teardownPlayer(visitorPlayer)
        visitorPlayer = nil
        visitorReadyObservation = nil
        visitorPlaceholderLayer?.removeFromSuperlayer()
        visitorPlaceholderLayer = nil
        visitorLayer = nil
        teardownPlayerLayers(in: visitorHostView?.layer)
        visitorHostView?.removeFromSuperview()
        visitorHostView = nil
        visitorSprite = nil
        visitorIgnoresSceneOffset = false
        visitorIsFullscreenEffect = false
        currentVisitorPlan = nil
    }

    private func installCompositeBackdrop(
        backgroundImage: URL?, backgroundVideo: URL? = nil, backgroundSprite: SpriteRecord?,
        palette: (background: NSColor, overlay: NSColor?)
    ) {
        layer?.backgroundColor = palette.background.cgColor
        // CharacterAnimationManager keeps one IdleScene alive while BP/AP/CM
        // foreground animations change. Reuse that exact background tree so
        // a decoder/preroll boundary cannot expose the root black layer.
        if backgroundColorView != nil {
            backgroundColorView?.layer?.backgroundColor = palette.background.cgColor
            return
        }
        let colorView = NSView(frame: bounds)
        colorView.autoresizingMask = [.width, .height]
        colorView.wantsLayer = true
        colorView.layer?.backgroundColor = palette.background.cgColor
        addSubview(colorView)
        backgroundColorView = colorView
        if let overlay = palette.overlay {
            let view = NSView(frame: bounds)
            view.autoresizingMask = [.width, .height]
            view.wantsLayer = true
            view.layer?.backgroundColor = overlay.cgColor
            addSubview(view)
            overlayView = view
        }
        if let image = cachedHalftoneNSImage {
            let view = NSImageView(frame: bounds)
            view.autoresizingMask = [.width, .height]
            view.image = image
            view.imageScaling = .scaleAxesIndependently
            view.alphaValue = 0.1
            addSubview(view)
            halftoneView = view
        }
        self.backgroundSprite = backgroundSprite
        if let backgroundVideo {
            let frame = compositeFrame(for: backgroundSprite)
            let host = NSView(frame: frame)
            host.wantsLayer = true
            let queue = AVQueuePlayer()
            queue.isMuted = true
            let item = AVPlayerItem(url: backgroundVideo)
            let looper = AVPlayerLooper(player: queue, templateItem: item)
            let videoLayer = AVPlayerLayer(player: queue)
            videoLayer.frame = host.bounds
            videoLayer.videoGravity = .resize
            videoLayer.backgroundColor = NSColor.clear.cgColor
            host.layer?.addSublayer(videoLayer)
            if let image = videoPlaceholderImage(at: backgroundVideo) {
                let placeholder = CALayer()
                placeholder.frame = host.bounds
                placeholder.contents = image
                placeholder.contentsGravity = .resize
                placeholder.backgroundColor = NSColor.clear.cgColor
                host.layer?.addSublayer(placeholder)
                backgroundVideoPlaceholderLayer = placeholder
                backgroundVideoReadyObservation = videoLayer.observe(
                    \.isReadyForDisplay, options: [.initial, .new]
                ) { [weak self, weak videoLayer] _, _ in
                    guard videoLayer?.isReadyForDisplay == true else { return }
                    DispatchQueue.main.async {
                        self?.backgroundVideoPlaceholderLayer?.removeFromSuperlayer()
                        self?.backgroundVideoPlaceholderLayer = nil
                        self?.backgroundVideoReadyObservation = nil
                    }
                }
            }
            addSubview(host)
            backgroundVideoHostView = host
            backgroundVideoLayer = videoLayer
            backgroundVideoPlayer = queue
            backgroundVideoLooper = looper
            // Its length is read only for a joining display.
            if let anchor = joinLayerAnchor, anchor.backgroundPath == backgroundVideo.path,
               let time = anchor.backgroundTime, case let loop = mediaDuration(of: backgroundVideo),
               loop.isFinite, loop > 1 {
                // In the leader's phase of the loop.
                let showAt = ProcessInfo.processInfo.systemUptime + 0.6
                let phase = (time + showAt - anchor.uptime).truncatingRemainder(dividingBy: loop)
                if phase < loop - 0.8 {
                    startAligned(queue, at: phase, showingAt: showAt)
                } else {
                    startAligned(queue, at: 0, showingAt: showAt + loop - phase)
                }
            } else {
                queue.play()
            }
        }
        if let backgroundImage,
           let cgImage = idleBackdropCGImage(at: backgroundImage, maxPixelSize: maximumPixelSize(for: backgroundSprite)) {
            let view = NSImageView(frame: compositeFrame(for: backgroundSprite))
            view.image = NSImage(cgImage: cgImage, size: view.frame.size)
            view.imageScaling = .scaleAxesIndependently
            addSubview(view)
            backgroundImageView = view
        }
        NSLog("SnoopyTVScreenSaver: composite backdrop image=%d video=%d halftone=%d overlay=%d frame=%@",
              backgroundImage != nil ? 1 : 0, backgroundVideo != nil ? 1 : 0,
              halftoneView != nil ? 1 : 0, palette.overlay != nil ? 1 : 0,
              NSStringFromRect(compositeFrame(for: backgroundSprite)))
    }

    private func playIdleCharacterComposite(from store: AssetStore, context: SelectionContext) -> Bool {
        let eligible = eligiblePlayable
        var idleAssets = eligible.filter { $0.kind == "idleScene" }
        if let forcedID = ProcessInfo.processInfo.environment["SNOOPY_FORCE_IDLE_ID"] {
            idleAssets = idleAssets.filter { $0.id == forcedID }
        }
        let idle: AssetRecord
        if let currentID = sessionState.currentIdleSceneID,
           let current = idleAssets.first(where: { $0.id == currentID }) {
            idle = current
        } else {
            guard let selected = sessionChoice(from: idleAssets, pool: "idleScenes", context: context) else { return false }
            idle = selected
            beginIdleScene(selected.id)
            currentPaletteAssetID = nil
        }
        guard let idleDirectory = try? store.url(for: idle) else { return false }
        setAmbientScene(idle, context: context)
        currentSceneOffset = idle.idleScene?.sceneOffset
        let backgroundSprite = idle.sprites.first
        let backgroundImageURL = firstHEICName(in: idle).map { idleDirectory.appendingPathComponent($0) }
        let backgroundVideoURL = idle.sprites.first(where: { $0.spriteType == "video" })
            .flatMap { videoURL(for: idle, sprite: $0, store: store) }
        guard backgroundImageURL != nil || backgroundVideoURL != nil else { return false }
        idleSceneAnimationCount += 1
        let palette = paletteColors(from: store, context: context, idleScene: idle)
        if pendingCharacterAssetIDs.isEmpty, pendingSceneStages.isEmpty,
           let entrySequence = pendingIdleEntrySequence {
            let previousBasePoseID = sessionState.currentBasePoseID
            pendingIdleEntrySequence = nil
            sessionState.currentBasePoseID = entrySequence.endPoseID
            let restoreEntry: () -> Void = { [weak self] in
                guard let self else { return }
                self.pendingIdleEntrySequence = entrySequence
                self.sessionState.currentBasePoseID = previousBasePoseID
            }
            let started = playCharacterSequence(
                entrySequence, idle: idle,
                backgroundImageURL: backgroundImageURL, backgroundVideoURL: backgroundVideoURL,
                backgroundSprite: backgroundSprite, palette: palette, store: store, visitor: nil,
                onAbandon: restoreEntry
            )
            if !started, compositeAbandonCount < Self.maxCompositeAbandonRollbacks {
                compositeAbandonCount += 1
                restoreEntry()
            }
            return started
        }
        // The numeric prefix is an authoring wave, not a character family.
        // All four base poses are 101 assets while later 102/103/104 idle
        // scenes and actions deliberately reference those same 101_BP states.
        // Prefix-scoping here caused pose teleports on every later scene.
        var posePool = eligible.filter { $0.kind == "characterBasePose" }
        if let forcedID = ProcessInfo.processInfo.environment["SNOOPY_FORCE_POSE_ID"] {
            posePool = posePool.filter { $0.id == forcedID }
        }
        let pose: AssetRecord
        if let currentID = sessionState.currentBasePoseID,
           let current = posePool.first(where: { $0.id == currentID }) {
            pose = current
        } else {
            guard let selected = randomChoice(from: posePool, pool: "basePoses") else { return false }
            pose = selected
            sessionState.currentBasePoseID = selected.id
        }
        // A queued BP transition/reaction/action must finish against the same
        // idle scene and palette. This mirrors CharacterAnimationManager's
        // pendingAnimationQueue instead of re-randomizing every segment.
        if !pendingCharacterAssetIDs.isEmpty {
            let nextID = pendingCharacterAssetIDs.removeFirst()
            let savedOutroID = pendingOutroAssetID == nextID ? pendingOutroAssetID : nil
            let restoreSegment: () -> Void = { [weak self] in
                guard let self else { return }
                self.pendingCharacterAssetIDs.insert(nextID, at: 0)
                if let savedOutroID { self.pendingOutroAssetID = savedOutroID }
            }
            guard let segment = playbackGraph?.assetsByID[nextID] else { return false }
            let started = playCharacterSegment(
                segment, idle: idle, currentPose: pose.id,
                backgroundImageURL: backgroundImageURL, backgroundVideoURL: backgroundVideoURL,
                backgroundSprite: backgroundSprite,
                palette: palette, store: store, visitor: nil,
                onAbandon: restoreSegment
            )
            if !started, compositeAbandonCount < Self.maxCompositeAbandonRollbacks {
                compositeAbandonCount += 1
                restoreSegment()
            }
            return started
        }
        let elapsedInIdleScene = idleSceneStartedAt.map {
            decisionUptime - $0
        } ?? 0
        let forcedVisitor = ProcessInfo.processInfo.environment["SNOOPY_FORCE_VISITOR_ID"] != nil
        let visitorIsDue = nextVisitorScheduleIndex < visitorScheduleTimes.count
            && elapsedInIdleScene >= visitorScheduleTimes[nextVisitorScheduleIndex]
        let visitor = (forcedVisitor || visitorIsDue)
            ? visitorPlaybackPlan(for: idle, among: eligible, context: context, store: store)
            : nil
        var coupledContext = context
        if visitor?.isFullscreenEffect == true {
            coupledContext.activeCategories.insert("sceneFullscreenEffectVisitor")
        }

        let forcedCharacterKind = ProcessInfo.processInfo.environment["SNOOPY_FORCE_CHARACTER_KIND"]
        let additionalActions = playbackGraph?.characterActions(
            ofKind: "characterAdditionalPose", for: idle, among: eligible
        ) ?? []
        let moments = playbackGraph?.characterActions(
            ofKind: "characterMoment", for: idle, among: eligible
        ) ?? []
        let requestedActionKind: String?
        if ProcessInfo.processInfo.environment["SNOOPY_FORCE_BASE_POSE_ONLY"] == "1"
            || forcedCharacterKind == "base" {
            requestedActionKind = nil
        } else if forcedCharacterKind == "additional" {
            requestedActionKind = "characterAdditionalPose"
        } else if forcedCharacterKind == "moment" {
            requestedActionKind = "characterMoment"
        } else {
            var available: Set<CharacterAnimationKind> = nextActionRequested ? [] : [.basePose]
            if additionalActions.contains(where: {
                playbackGraph?.animationQueue(currentPoseID: pose.id, target: $0) != nil
            }) {
                available.insert(.additionalPose)
            }
            if moments.contains(where: {
                playbackGraph?.animationQueue(currentPoseID: pose.id, target: $0) != nil
            }) {
                available.insert(.moment)
            }
            if nextActionRequested, available.isEmpty { available = [.basePose] }
            switch sessionState.nextCharacterAnimationKind(available: available, seed: seed) {
            case .additionalPose: requestedActionKind = "characterAdditionalPose"
            case .moment: requestedActionKind = "characterMoment"
            default: requestedActionKind = nil
            }
            NSLog("SnoopyTVScreenSaver: character ratios base=%.3f additional=%.3f moment=%.3f next=%@",
                  sessionState.characterRatio(for: .basePose),
                  sessionState.characterRatio(for: .additionalPose),
                  sessionState.characterRatio(for: .moment),
                  requestedActionKind ?? "basePose")
        }
        var allActions: [AssetRecord]
        switch requestedActionKind {
        case "characterAdditionalPose": allActions = additionalActions
        case "characterMoment": allActions = moments
        default: allActions = []
        }
        if let forcedID = ProcessInfo.processInfo.environment["SNOOPY_FORCE_CHARACTER_ASSET_ID"] {
            allActions = allActions.filter { $0.id == forcedID }
        }
        let sequence = characterAnimationSequence(
            startingAt: pose.id, actions: allActions, context: coupledContext,
            minimumScore: nextActionRequested ? 0 : RelevancyEngine.minimumAnimationScore
        )
        nextActionRequested = false
        if let sequence {
            return playCharacterSequence(
                sequence, idle: idle,
                backgroundImageURL: backgroundImageURL, backgroundVideoURL: backgroundVideoURL,
                backgroundSprite: backgroundSprite, palette: palette, store: store, visitor: visitor
            )
        }
        if let plan = phasedVideoPlan(for: pose, store: store, repeatOneShot: true) {
            return startVideoComposition(
                assetID: "\(idle.id)+\(pose.id)", backgroundImage: backgroundImageURL,
                backgroundVideo: backgroundVideoURL,
                backgroundSprite: backgroundSprite, plan: plan, palette: palette,
                pendingPoseID: pose.id, visitor: visitor, characterAnimationKind: .basePose
            )
        }
        let frames = phasedFrameURLs(for: pose, store: store, minimumDuration: 0)
        guard !frames.isEmpty else { return false }
        return startFrameComposition(
            assetID: "\(idle.id)+\(pose.id)",
            backgroundImage: backgroundImageURL,
            backgroundVideo: backgroundVideoURL,
            backgroundSprite: backgroundSprite,
            frameURLs: frames,
            foregroundSprite: pose.sprites.first(where: { $0.spriteType == "frameSequence" }),
            palette: palette,
            pendingPoseID: pose.id, visitor: visitor, characterAnimationKind: .basePose
        )
    }

    /// Apple's CharacterAnimationManager chooses a relevant AP/Moment first,
    /// then resolves the current BP to that asset's authored From_BP through
    /// pendingAnimationQueue. Restricting selection to actions that already
    /// started at the current pose made every A node favor the same outgoing
    /// edge and left BP_A_To_BP_B/C assets unused.
    private func characterAnimationSequence(
        startingAt startPoseID: String, actions: [AssetRecord], context: SelectionContext,
        minimumScore: Double = RelevancyEngine.minimumAnimationScore
    ) -> CharacterPlaybackSequence? {
        guard let graph = playbackGraph else { return nil }
        let reachable = actions.filter {
            graph.actionSequence(currentPoseID: startPoseID, target: $0) != nil
        }
        guard let target = sessionChoice(
            from: reachable, pool: "characterActions", context: context,
            minimumScore: minimumScore
        ), let sequence = graph.actionSequence(currentPoseID: startPoseID, target: target) else {
            return nil
        }
        NSLog("SnoopyTVScreenSaver: character queue %@",
              sequence.assets.map { "\($0.id)[\($0.startCharacterBasePoseID ?? "?")->\($0.endCharacterBasePoseID ?? "?")]" }
                .joined(separator: " -> "))
        return sequence
    }

    private func playCharacterSequence(
        _ sequence: CharacterPlaybackSequence, idle: AssetRecord,
        backgroundImageURL: URL?, backgroundVideoURL: URL?, backgroundSprite: SpriteRecord?,
        palette: (background: NSColor, overlay: NSColor?), store: AssetStore,
        visitor: VisitorPlaybackPlan?,
        onAbandon: (() -> Void)? = nil
    ) -> Bool {
        var plans: [PhasedVideoPlan] = []
        for asset in sequence.assets {
            let repeatBase = asset.kind == "characterBasePose"
            guard let plan = phasedVideoPlan(for: asset, store: store, repeatOneShot: repeatBase) else {
                // Keep the graph intact on the HEIC fallback path. The legacy
                // segment player still retains the previous surface between
                // each node, and action/RPH nodes append their target BP.
                var fallback = sequence.assets
                if fallback.last?.kind == "characterBasePose" { fallback.removeLast() }
                guard let first = fallback.first else { return false }
                let previousQueue = pendingCharacterAssetIDs
                pendingCharacterAssetIDs = Array(fallback.dropFirst()).map(\.id)
                let started = playCharacterSegment(
                    first, idle: idle, currentPose: sequence.startPoseID,
                    backgroundImageURL: backgroundImageURL, backgroundVideoURL: backgroundVideoURL,
                    backgroundSprite: backgroundSprite, palette: palette, store: store, visitor: visitor,
                    onAbandon: { [weak self] in
                        guard let self else { return }
                        self.pendingCharacterAssetIDs = previousQueue
                        onAbandon?()
                    }
                )
                if !started { pendingCharacterAssetIDs = previousQueue }
                return started
            }
            plans.append(plan)
        }
        guard let firstPlan = plans.first else { return false }
        let combined = PhasedVideoPlan(
            urls: plans.flatMap(\.urls), sprite: firstPlan.sprite,
            loopCount: plans.reduce(0) { $0 + $1.loopCount }, roles: plans.flatMap(\.roles)
        )
        // Record the authored kind durations (AP/Moment + trailing BP) when the
        // surface commits so `sessionState.characterRatio` tracks Apple's
        // 71% / 20% / 9% mix instead of leaving AP/Moment at 0%.
        let recorded: [(CharacterAnimationKind, TimeInterval)] = zip(sequence.assets, plans).compactMap { asset, plan in
            let kind: CharacterAnimationKind?
            switch asset.kind {
            case "characterAdditionalPose": kind = .additionalPose
            case "characterMoment": kind = .moment
            case "characterBasePose": kind = .basePose
            default: kind = nil
            }
            return kind.map { ($0, estimatedDuration(of: plan.urls)) }
        }
        return startVideoComposition(
            assetID: "\(idle.id)+" + sequence.assets.map(\.id).joined(separator: "+"),
            backgroundImage: backgroundImageURL, backgroundVideo: backgroundVideoURL,
            backgroundSprite: backgroundSprite, plan: combined, palette: palette,
            pendingPoseID: sequence.endPoseID, visitor: visitor,
            recordedCharacterAnimations: recorded,
            onAbandon: onAbandon
        )
    }

    private func playCharacterSegment(
        _ asset: AssetRecord, idle: AssetRecord, currentPose: String,
        backgroundImageURL: URL?, backgroundVideoURL: URL?, backgroundSprite: SpriteRecord?,
        palette: (background: NSColor, overlay: NSColor?), store: AssetStore,
        visitor: VisitorPlaybackPlan?,
        onAbandon: (() -> Void)? = nil
    ) -> Bool {
        let endPose: String
        if asset.kind == "characterReactionTransitionPose", asset.phase?.kind == "exit" {
            endPose = asset.phase?.endCharacterPoseID ?? currentPose
        } else {
            endPose = normalizedEndPoseID(for: asset) ?? currentPose
        }
        let animationKind: CharacterAnimationKind?
        switch asset.kind {
        case "characterAdditionalPose": animationKind = .additionalPose
        case "characterMoment": animationKind = .moment
        case "characterBasePose": animationKind = .basePose
        default: animationKind = nil
        }
        if let plan = phasedVideoPlan(for: asset, store: store) {
            if asset.kind == "characterReactionTransitionPose",
               asset.phase?.kind == "exit",
               let basePose = playbackGraph?.assetsByID[endPose],
               basePose.kind == "characterBasePose",
               let basePlan = phasedVideoPlan(for: basePose, store: store, repeatOneShot: true) {
                // tvOS exits the Reveal reaction hold into the selected BP
                // loop. Keep RPH_To_BP and that loop in one AVPlayerItem so
                // the sequence is Reveal -> transition -> Loop, never
                // transition -> a separately-mounted Intro/first-frame host.
                let combined = PhasedVideoPlan(
                    urls: plan.urls + basePlan.urls,
                    sprite: plan.sprite,
                    loopCount: plan.loopCount + basePlan.loopCount,
                    roles: plan.roles + basePlan.roles
                )
                let started = startVideoComposition(
                    assetID: "\(idle.id)+\(asset.id)+\(basePose.id)",
                    backgroundImage: backgroundImageURL,
                    backgroundVideo: backgroundVideoURL,
                    backgroundSprite: backgroundSprite, plan: combined,
                    palette: palette, pendingPoseID: endPose, visitor: visitor,
                    onAbandon: onAbandon
                )
                if started {
                    sessionState.recordCharacterAnimation(
                        .basePose, duration: estimatedDuration(of: basePlan.urls)
                    )
                }
                return started
            }
            if let animationKind, animationKind != .basePose,
               let basePose = playbackGraph?.assetsByID[endPose],
               basePose.kind == "characterBasePose",
               let basePlan = phasedVideoPlan(for: basePose, store: store, repeatOneShot: true) {
                // Apple queues a BP immediately after every AP/Moment. Keep
                // both in one seamless player timeline so a short action never
                // becomes a standalone 1–2 second "scene" or teardown gap.
                let combined = PhasedVideoPlan(
                    urls: plan.urls + basePlan.urls,
                    sprite: plan.sprite,
                    loopCount: plan.loopCount + basePlan.loopCount,
                    roles: plan.roles + basePlan.roles
                )
                let started = startVideoComposition(
                    assetID: "\(idle.id)+\(asset.id)+\(basePose.id)",
                    backgroundImage: backgroundImageURL,
                    backgroundVideo: backgroundVideoURL,
                    backgroundSprite: backgroundSprite, plan: combined,
                    palette: palette, pendingPoseID: endPose, visitor: visitor,
                    onAbandon: onAbandon
                )
                if started {
                    sessionState.recordCharacterAnimation(
                        animationKind, duration: estimatedDuration(of: plan.urls)
                    )
                    sessionState.recordCharacterAnimation(
                        .basePose, duration: estimatedDuration(of: basePlan.urls)
                    )
                }
                return started
            }
            return startVideoComposition(
                assetID: "\(idle.id)+\(asset.id)", backgroundImage: backgroundImageURL,
                backgroundVideo: backgroundVideoURL,
                backgroundSprite: backgroundSprite, plan: plan, palette: palette,
                pendingPoseID: endPose, visitor: visitor,
                characterAnimationKind: animationKind,
                onAbandon: onAbandon
            )
        }
        var fallbackFrames = phasedFrameURLs(for: asset, store: store, minimumDuration: 0)
        guard !fallbackFrames.isEmpty else { return false }
        var appendedBaseFrameCount = 0
        if let animationKind, animationKind != .basePose,
           let basePose = playbackGraph?.assetsByID[endPose] {
            let baseFrames = phasedFrameURLs(for: basePose, store: store, minimumDuration: 0)
            if !baseFrames.isEmpty {
                let repeats = max(1, Int(ceil(8.0 / (Double(baseFrames.count) / 24.0))))
                for _ in 0..<repeats { fallbackFrames.append(contentsOf: baseFrames) }
                appendedBaseFrameCount = baseFrames.count * repeats
            }
        }
        NSLog("SnoopyTVScreenSaver: proxy missing for %@; falling back to HEIC (%ld frames)",
              asset.id, fallbackFrames.count)
        let started = startFrameComposition(
            assetID: "\(idle.id)+\(asset.id)", backgroundImage: backgroundImageURL,
            backgroundVideo: backgroundVideoURL, backgroundSprite: backgroundSprite,
            frameURLs: fallbackFrames,
            foregroundSprite: asset.sprites.first(where: { $0.spriteType == "frameSequence" }),
            palette: palette, pendingPoseID: endPose,
            visitor: visitor,
            characterAnimationKind: appendedBaseFrameCount == 0 ? animationKind : nil
        )
        if started, let animationKind, appendedBaseFrameCount > 0 {
            sessionState.recordCharacterAnimation(
                animationKind,
                duration: Double(fallbackFrames.count - appendedBaseFrameCount) / 24.0
            )
            sessionState.recordCharacterAnimation(
                .basePose, duration: Double(appendedBaseFrameCount) / 24.0
            )
        }
        return started
    }

    private func visitorPlaybackPlan(
        for idle: AssetRecord, among assets: [AssetRecord],
        context: SelectionContext, store: AssetStore
    ) -> VisitorPlaybackPlan? {
        // VI/WE prefixes are production waves. Cross-wave IDs appear in the
        // official idle-scene exclusion lists, proving the pool is global.
        var candidates = playbackGraph?.visitors(for: idle, among: assets) ?? []
        let forcedID = ProcessInfo.processInfo.environment["SNOOPY_FORCE_VISITOR_ID"]
        if let forcedID { candidates = candidates.filter { $0.id == forcedID } }
        let selected = forcedID == nil
            ? sessionChoice(from: candidates, pool: "visitors", context: context)
            : candidates.first
        guard let asset = selected,
              let media = phasedVideoPlan(for: asset, store: store, visitorLoop: true) else { return nil }
        let plane = media.sprite.plane ?? "foregroundVisitor"
        return VisitorPlaybackPlan(
            assetID: asset.id, media: media,
            ignoresSceneOffset: asset.visitor?.ignoresSceneOffset ?? false,
            isFullscreenEffect: asset.visitor?.isFullscreenEffect ?? false,
            isBackgroundPlane: plane.hasPrefix("background")
        )
    }

    private func normalizedStartPoseID(for asset: AssetRecord) -> String? {
        asset.startCharacterBasePoseID ?? poseID(in: asset, after: "From_")
    }

    private func normalizedEndPoseID(for asset: AssetRecord) -> String? {
        asset.endCharacterBasePoseID ?? poseID(in: asset, after: "To_")
    }

    private func poseID(in asset: AssetRecord, after marker: String) -> String? {
        let candidates = [asset.id] + asset.sprites.compactMap(\.assetBaseName)
        for candidate in candidates {
            guard let range = candidate.range(of: marker, options: .caseInsensitive) else { continue }
            let suffix = candidate[range.upperBound...]
            let token = suffix.split(separator: "_").first.map(String.init) ?? ""
            guard token.hasPrefix("BP") else { continue }
            return "\(asset.id.prefix(3))_\(token)"
        }
        return nil
    }

    private func phasedFrameURLs(for asset: AssetRecord, store: AssetStore, minimumDuration: TimeInterval) -> [URL] {
        guard let directory = try? store.url(for: asset) else { return [] }
        let phaseRank: (SpriteRecord) -> Int = { sprite in
            let path = sprite.contentPath ?? sprite.metadataPath ?? ""
            if path.localizedCaseInsensitiveContains("intro") { return 0 }
            if path.localizedCaseInsensitiveContains("loop") { return 1 }
            if path.localizedCaseInsensitiveContains("outro") { return 2 }
            return 1
        }
        var intro: [URL] = []
        var loop: [URL] = []
        var outro: [URL] = []
        for sprite in asset.sprites.filter({ $0.spriteType == "frameSequence" }).sorted(by: { phaseRank($0) < phaseRank($1) }) {
            guard let base = sprite.assetBaseName else { continue }
            let indexedNames = (asset.media ?? []).compactMap(\.name)
            let names = indexedNames.isEmpty ? (sprite.mediaFiles ?? []) : indexedNames
            let urls = names
                .filter { $0.hasPrefix(base) && ["heic", "png", "jpg"].contains(URL(fileURLWithPath: $0).pathExtension.lowercased()) }
                .sorted { naturalFrameNumber($0) < naturalFrameNumber($1) }
                .map { directory.appendingPathComponent($0) }
            if let first = urls.first { registerSpriteAudio(for: first, asset: asset, sprite: sprite) }
            switch phaseRank(sprite) {
            case 0: intro.append(contentsOf: urls)
            case 2: outro.append(contentsOf: urls)
            default: loop.append(contentsOf: urls)
            }
        }
        var result = intro
        result.append(contentsOf: loop)
        // `minimumDuration` is retained for source compatibility with older
        // callers, but OneShotSprites must preserve the authored frame list
        // exactly. Repeating frames here changes the metadata state machine.
        _ = minimumDuration
        result.append(contentsOf: outro)
        if let testSeconds = ProcessInfo.processInfo.environment["SNOOPY_TEST_SEGMENT_SECONDS"].flatMap(Double.init) {
            return Array(result.prefix(max(1, Int(testSeconds * 24))))
        }
        return result
    }

    private func firstHEICName(in asset: AssetRecord) -> String? {
        if let name = asset.media?.first(where: { $0.suffix == ".heic" })?.name { return name }
        return asset.sprites.lazy.flatMap { $0.mediaFiles ?? [] }.first {
            URL(fileURLWithPath: $0).pathExtension.lowercased() == "heic"
        }
    }

    private func startFrameComposition(
        assetID: String,
        backgroundImage: URL?,
        backgroundVideo: URL? = nil,
        backgroundSprite: SpriteRecord?,
        frameURLs: [URL],
        foregroundSprite: SpriteRecord?,
        palette: (background: NSColor, overlay: NSColor?),
        pendingPoseID: String? = nil,
        visitor: VisitorPlaybackPlan? = nil,
        characterAnimationKind: CharacterAnimationKind? = nil
    ) -> Bool {
        guard !frameURLs.isEmpty else { return false }
        let maxPixelSize = heicSequencePixelSize(for: foregroundSprite)
        // Decode the first two frames before mounting any backdrop, sequence
        // view, or visitor so an undecodable HEIC asset leaves the outgoing
        // surface and visitor state completely untouched.
        for url in Array(frameURLs.prefix(2)) {
            cacheDecodedImage(at: url, maxPixelSize: maxPixelSize)
        }
        guard let firstFrame = cachedImage(for: frameURLs[0], maxPixelSize: maxPixelSize)
            ?? decodedCGImage(at: frameURLs[0], maxPixelSize: maxPixelSize) else {
            NSLog("SnoopyTVScreenSaver: discarded undecodable HEIC composite %@; retaining outgoing surface",
                  assetID)
            return false
        }
        let estimatedSeconds = TimeInterval(frameURLs.count) / 24.0
        let visitorSeconds = visitor.map { estimatedDuration(of: $0.media.urls) } ?? 0
        let isReplacingRetainedSurface = hasRetiringPlaybackSurface
        let deferVisitorStart = isReplacingRetainedSurface
        var visitorInstalled = false
        installCompositeBackdrop(backgroundImage: backgroundImage, backgroundVideo: backgroundVideo,
                                 backgroundSprite: backgroundSprite, palette: palette)
        if let visitor, visitor.isBackgroundPlane {
            visitorInstalled = installVisitor(visitor, finishesPlayback: visitorSeconds > estimatedSeconds,
                                              deferStart: deferVisitorStart)
        }
        self.foregroundSprite = foregroundSprite
        let sequenceView = SnoopyFrameSequenceView(frame: compositeFrame(for: foregroundSprite))
        sequenceView.layer?.opacity = isReplacingRetainedSurface ? 0.001 : 1
        addSubview(sequenceView)
        keepRetiringPlaybackSurfaceAbove(sequenceView)
        if let visitor, !visitor.isBackgroundPlane {
            visitorInstalled = installVisitor(visitor, finishesPlayback: visitorSeconds > estimatedSeconds,
                                              deferStart: deferVisitorStart)
        }
        let installedVisitorPlayer = visitorInstalled ? self.visitorPlayer : nil
        let visitorControlsCompletion = visitorInstalled && visitorSeconds > estimatedSeconds
        keepRetiringPlaybackSurfaceAbove(sequenceView)
        frameView = sequenceView
        currentAssetID = assetID
        pendingBasePoseID = pendingPoseID
        isPlaying = true
        let backgroundFrame = compositeFrame(for: backgroundSprite)
        let foregroundFrame = compositeFrame(for: foregroundSprite)
        NSLog("SnoopyTVScreenSaver: composite %@ (%ld frames) background=%@ foreground=%@",
              assetID, frameURLs.count, NSStringFromRect(backgroundFrame), NSStringFromRect(foregroundFrame))
        NSLog("SnoopyTVScreenSaver: palette %@ overlay=%@", palette.background.description,
              palette.overlay?.description ?? "none")

        frameGeneration &+= 1
        let generation = frameGeneration
        sequenceView.imageLayer.contents = firstFrame
        preloadFrames(frameURLs, from: 1, count: framePrefetchCount, generation: generation, maxPixelSize: maxPixelSize)
        frameDrawablePoll = { [weak self, weak sequenceView] in
            guard let self else { return }
            guard let sequenceView, self.isPlaying,
                  self.frameGeneration == generation, self.frameView === sequenceView else {
                if self.frameGeneration == generation { self.frameDrawablePoll = nil }
                return
            }
            if let backgroundLayer = self.backgroundVideoLayer,
               !backgroundLayer.isReadyForDisplay {
                return
            }
            self.compositeAbandonCount = 0
            self.frameDrawablePoll = nil
            self.frameBackdropReadyObservation = nil
            self.framePrerollTimeout?.cancel()
            self.framePrerollTimeout = nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            sequenceView.layer?.opacity = 1
            if deferVisitorStart, let installedVisitorPlayer,
               self.visitorPlayer === installedVisitorPlayer {
                self.visitorHostView?.layer?.opacity = 1
            }
            self.backgroundVideoPlaceholderLayer?.removeFromSuperlayer()
            self.backgroundVideoPlaceholderLayer = nil
            self.backgroundVideoReadyObservation = nil
            self.retirePreviousPlaybackSurfaces()
            CATransaction.commit()
            if deferVisitorStart, let installedVisitorPlayer,
               self.visitorPlayer === installedVisitorPlayer {
                self.startDeferredVisitorPlayback(installedVisitorPlayer)
            }
            self.revealStartupFadeIfNeeded()
            if let characterAnimationKind {
                self.sessionState.recordCharacterAnimation(
                    characterAnimationKind, duration: TimeInterval(frameURLs.count) / 24.0
                )
            }
            if !self.startFrameDisplayLink(
                urls: frameURLs, generation: generation, maxPixelSize: maxPixelSize,
                visitorControlsCompletion: visitorControlsCompletion
            ) {
                // Keep the already-committed first frame mounted. The watchdog
                // can advance without exposing the palette or root layer.
                NSLog("SnoopyTVScreenSaver: unable to create HEIC display link for %@", assetID)
            } else if let sound = self.frameSequenceSoundItem(for: frameURLs) {
                let soundPlayer = AVPlayer(playerItem: sound)
                self.prepareForSound(soundPlayer)
                self.frameAudioPlayer = soundPlayer
                soundPlayer.play()
            }
            self.installWatchdog(defaultSeconds: max(15, estimatedSeconds, visitorSeconds) + 3)
        }
        frameBackdropReadyObservation = backgroundVideoLayer?.observe(
            \.isReadyForDisplay, options: [.initial, .new]
        ) { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, self.frameGeneration == generation else { return }
                self.frameDrawablePoll?()
            }
        }
        let timeout = DispatchWorkItem { [weak self, weak sequenceView] in
            guard let self, let sequenceView, self.frameGeneration == generation,
                  self.frameDrawablePoll != nil else { return }
            self.framePrerollTimeout = nil
            guard self.frameView === sequenceView else { return }
            if self.requestDisplayRestart() { return }
            // Keep the decoded backdrop still (or authored palette if the
            // media cannot decode at all) and let the character continue.
            // This prevents an unavailable background from freezing a session.
            self.backgroundVideoReadyObservation = nil
            self.backgroundVideoLooper = nil
            self.teardownPlayerLayer(self.backgroundVideoLayer)
            self.teardownPlayer(self.backgroundVideoPlayer)
            self.backgroundVideoLayer = nil
            self.backgroundVideoPlayer = nil
            // The host owns any static image until the scene is retired.
            self.backgroundVideoPlaceholderLayer = nil
            self.frameDrawablePoll?()
            NSLog("SnoopyTVScreenSaver: HEIC background preparation timed out")
        }
        framePrerollTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: timeout)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.frameGeneration == generation else { return }
            self.frameDrawablePoll?()
        }
        return true
    }

    /// HEIC sequences advance at 24 fps; lay each sprite's clip at the time
    /// of its first frame.
    private func frameSequenceSoundItem(for frameURLs: [URL]) -> AVPlayerItem? {
        guard canAttachSpriteAudio else { return nil }
        let composition = AVMutableComposition()
        var soundTrack: AVMutableCompositionTrack?
        var soundClips: [String] = []
        for (index, url) in frameURLs.enumerated() {
            guard let clipURL = spriteAudioByMediaURL[url]?.randomElement() else { continue }
            let clip = AVURLAsset(url: clipURL)
            guard let sound = clip.tracks(withMediaType: .audio).first,
                  let track = soundTrack ?? composition.addMutableTrack(
                      withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid
                  ) else { continue }
            soundTrack = track
            let start = CMTime(value: CMTimeValue(index), timescale: 24)
            let remaining = CMTime(value: CMTimeValue(frameURLs.count - index), timescale: 24)
            try? track.insertTimeRange(
                CMTimeRange(start: .zero, duration: CMTimeMinimum(clip.duration, remaining)), of: sound, at: start
            )
            soundClips.append(clipURL.lastPathComponent)
        }
        guard soundTrack != nil else { return nil }
        NSLog("SnoopyTVScreenSaver: sound %@", soundClips.joined(separator: ", "))
        return AVPlayerItem(asset: composition)
    }

    private func startFrameDisplayLink(
        urls: [URL], generation: UInt64, maxPixelSize: Int,
        visitorControlsCompletion: Bool
    ) -> Bool {
        stopFrameDisplayLink()
        frameSequenceURLs = urls
        frameSequenceGeneration = generation
        frameSequenceMaxPixelSize = maxPixelSize
        frameSequenceVisitorControlsCompletion = visitorControlsCompletion
        var link: CVDisplayLink?
        guard CVDisplayLinkCreateWithActiveCGDisplays(&link) == kCVReturnSuccess,
              let link else { return false }
        frameTickGate.start()
        let context = Unmanaged.passUnretained(self).toOpaque()
        CVDisplayLinkSetOutputCallback(link, { _, _, outputTime, _, _, context in
            guard let context else { return kCVReturnError }
            let view = Unmanaged<SnoopySaverView>.fromOpaque(context).takeUnretainedValue()
            let hostTime = outputTime.pointee.hostTime
            guard let token = view.frameTickGate.takeTick(
                at: Double(hostTime) / CVGetHostClockFrequency()
            ) else { return kCVReturnSuccess }
            DispatchQueue.main.async { [weak view] in
                guard let view else { return }
                defer { view.frameTickGate.complete(token) }
                guard view.frameTickGate.isCurrent(token) else { return }
                view.advanceFrameSequence(hostTime: hostTime)
            }
            return kCVReturnSuccess
        }, context)
        frameDisplayLink = link
        if CVDisplayLinkStart(link) == kCVReturnSuccess { return true }
        stopFrameDisplayLink()
        return false
    }

    private func advanceFrameSequence(hostTime: UInt64) {
        guard isPlaying, frameGeneration == frameSequenceGeneration,
              !frameSequenceURLs.isEmpty, frameView != nil else { return }
        if frameSequenceLastHostTime == 0 {
            frameSequenceLastHostTime = hostTime
            NSLog("SnoopyTVScreenSaver: HEIC display link started frames=%ld hostTime=%llu",
                  frameSequenceURLs.count, hostTime)
        }
        let nextIndex = frameSequenceIndex + 1
        guard nextIndex < frameSequenceURLs.count else {
            let misses = frameSequenceDecodeMisses
            let visitorControls = frameSequenceVisitorControlsCompletion
                && visitorPlayer != nil && currentVisitorPlan?.finishesPlayback == true
            stopFrameDisplayLink()
            if !visitorControls {
                finishCurrentPlayback("composite ended; decodeMisses=\(misses)")
            }
            return
        }
        let nextURL = frameSequenceURLs[nextIndex]
        guard let image = cachedImage(for: nextURL, maxPixelSize: frameSequenceMaxPixelSize) else {
            frameSequenceDecodeMisses += 1
            requestDecodedImage(at: nextURL, generation: frameSequenceGeneration,
                                maxPixelSize: frameSequenceMaxPixelSize)
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frameView?.imageLayer.contents = image
        CATransaction.commit()
        frameSequenceIndex = nextIndex
        if nextIndex == 1 {
            NSLog("SnoopyTVScreenSaver: HEIC sequence advancing at display refresh")
        }
        preloadFrames(frameSequenceURLs, from: nextIndex + 1, count: framePrefetchCount,
                      generation: frameSequenceGeneration, maxPixelSize: frameSequenceMaxPixelSize)
    }

    /// The decode size for a HEIC frame. Full screen decodes every source
    /// pixel (0 = native size): sprite assetSize is in 1920x1080 design
    /// coordinates, not the HEIC's real 2880x1620, so it must not cap the
    /// decode. Only the small System Settings preview decodes to its own size.
    private func maximumPixelSize(for sprite: SpriteRecord?) -> Int {
        guard isPreview else { return 0 }
        let frame = SpritePlacementResolver.frame(for: sprite, in: bounds)
        let scale = window?.backingScaleFactor ?? 2
        return max(1, Int(ceil(max(frame.width, frame.height) * scale)))
    }

    /// Live HEIC decoding at 24 fps is only the fallback when a sequence has no
    /// HEVC proxy. A native 2880 px frame costs about four times a 1440 px one
    /// on the CPU, so this path keeps the 1440 px cap and trades some
    /// sharpness for smooth playback; the proxy path stays native.
    private func heicSequencePixelSize(for sprite: SpriteRecord?) -> Int {
        let size = maximumPixelSize(for: sprite)
        return size > 0 ? min(size, 1440) : 1440
    }

    private func compositeFrame(for sprite: SpriteRecord?, ignoresSceneOffset: Bool = false) -> CGRect {
        SpritePlacementResolver.frame(
            for: sprite, in: bounds, sceneOffset: currentSceneOffset,
            ignoresSceneOffset: ignoresSceneOffset
        )
    }

    private func playbackViewportFrame() -> CGRect {
        SpritePlacementResolver.playbackViewport(in: bounds)
    }

    private func activeVideoViewportFrame() -> CGRect {
        SpritePlacementResolver.activeVideoViewport(in: bounds)
    }

    private func videoPlaceholderImage(at url: URL) -> CGImage? {
        autoreleasepool {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            // Full screen: the placeholder must match the video it stands in
            // for pixel for pixel, or the hand-over shows a softness jump.
            if isPreview { generator.maximumSize = CGSize(width: 640, height: 640) }
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.08, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 0.08, preferredTimescale: 600)
            return try? generator.copyCGImage(
                at: CMTime(seconds: 0.04, preferredTimescale: 600), actualTime: nil
            )
        }
    }

    private func cachedImage(for url: URL, maxPixelSize: Int) -> CGImage? {
        decodedFrameCache.value(for: DecodedFrameKey(path: url.path, maximumPixelSize: maxPixelSize))
    }

    private func cacheDecodedImage(at url: URL, maxPixelSize: Int) {
        let key = DecodedFrameKey(path: url.path, maximumPixelSize: maxPixelSize)
        guard let ticket = decodedFrameCache.request(key) else { return }
        let image = decodedCGImage(at: url, maxPixelSize: maxPixelSize)
        decodedFrameCache.finish(ticket, value: image, cost: image.map { $0.bytesPerRow * $0.height } ?? 0)
    }

    private func requestDecodedImage(at url: URL, generation: UInt64, maxPixelSize: Int) {
        guard frameGeneration == generation else { return }
        let cache = decodedFrameCache
        let key = DecodedFrameKey(path: url.path, maximumPixelSize: maxPixelSize)
        guard let ticket = cache.request(key) else { return }
        frameDecodeQueue.addOperation {
            guard cache.isCurrent(ticket) else { return }
            autoreleasepool {
                if let milliseconds = ProcessInfo.processInfo.environment["SNOOPY_TEST_HEIC_DECODE_DELAY_MS"]
                    .flatMap(Double.init), milliseconds > 0 {
                    Thread.sleep(forTimeInterval: milliseconds / 1_000.0)
                }
                guard cache.isCurrent(ticket) else { return }
                let image = Self.decodeFrame(at: url, maxPixelSize: maxPixelSize)
                cache.finish(ticket, value: image, cost: image.map { $0.bytesPerRow * $0.height } ?? 0)
            }
        }
    }

    private func preloadFrames(_ urls: [URL], from start: Int, count: Int, generation: UInt64, maxPixelSize: Int) {
        guard start < urls.count else { return }
        let end = min(urls.count, start + count)
        var seen = Set<String>()
        for url in urls[start..<end] where seen.insert(url.path).inserted {
            requestDecodedImage(at: url, generation: generation, maxPixelSize: maxPixelSize)
        }
    }

    private func decodedCGImage(at url: URL, maxPixelSize: Int) -> CGImage? {
        Self.decodeFrame(at: url, maxPixelSize: maxPixelSize)
    }

    /// `maxPixelSize` 0 decodes at the image's own size.
    private static func decodeFrame(at url: URL, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        if maxPixelSize <= 0 {
            let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
            return CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private func paletteColors(
        from store: AssetStore, context: SelectionContext, idleScene: AssetRecord? = nil
    ) -> (background: NSColor, overlay: NSColor?) {
        var palettes = eligiblePalettes
        if let idleScene {
            let related = palettes.filter { $0.scenePalette?.parentIdleSceneIDs?.contains(idleScene.id) == true }
            if !related.isEmpty { palettes = related }
            let excluded = Set(idleScene.idleScene?.exclusions?.excludedPalettes ?? [])
            palettes.removeAll { excluded.contains($0.id) }
        }
        let asset: AssetRecord?
        if idleScene != nil, let currentPaletteAssetID,
           let current = palettes.first(where: { $0.id == currentPaletteAssetID }) {
            asset = current
        } else {
            asset = sessionChoice(from: palettes, pool: "palettes", context: context)
            if idleScene != nil { currentPaletteAssetID = asset?.id }
        }
        return colors(ofPalette: asset, store: store)
    }

    private func colors(ofPalette asset: AssetRecord?, store: AssetStore) -> (background: NSColor, overlay: NSColor?) {
        guard let asset else {
            return (NSColor(calibratedRed: 0.98, green: 0.72, blue: 0.37, alpha: 1), nil)
        }
        if let palette = asset.scenePalette {
            return (
                palette.backgroundColor.map(color(from:))
                    ?? NSColor(calibratedRed: 0.98, green: 0.72, blue: 0.37, alpha: 1),
                palette.overlayColor.map(color(from:))
            )
        }
        guard let directory = try? store.url(for: asset),
              let data = try? Data(contentsOf: directory.appendingPathComponent("metadata.icmetadata")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let node = (plist["scenePalette"] as? [String: Any])?["_0"] as? [String: Any] else {
            return (NSColor(calibratedRed: 0.98, green: 0.72, blue: 0.37, alpha: 1), nil)
        }
        return (
            color(from: node["backgroundColor"] as? [String: Any], defaultAlpha: 1)
                ?? NSColor(calibratedRed: 0.98, green: 0.72, blue: 0.37, alpha: 1),
            color(from: node["overlayColor"] as? [String: Any], defaultAlpha: 0.25)
        )
    }

    private func color(from record: ColorRecord) -> NSColor {
        NSColor(calibratedRed: record.red / 255, green: record.green / 255,
                blue: record.blue / 255, alpha: record.alpha)
    }

    private func color(from dictionary: [String: Any]?, defaultAlpha: CGFloat) -> NSColor? {
        guard let dictionary,
              let red = (dictionary["red"] as? NSNumber)?.doubleValue,
              let green = (dictionary["green"] as? NSNumber)?.doubleValue,
              let blue = (dictionary["blue"] as? NSNumber)?.doubleValue else { return nil }
        let alpha = (dictionary["alpha"] as? NSNumber)?.doubleValue ?? Double(defaultAlpha)
        return NSColor(calibratedRed: red / 255, green: green / 255, blue: blue / 255, alpha: alpha)
    }

    private func naturalFrameNumber(_ name: String) -> Int {
        let stem = URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent
        let digits = stem.reversed().prefix { $0.isNumber }.reversed()
        return Int(String(digits)) ?? 0
    }

    private func loadSelectionMemory() {
        if let saved = SnoopyPreferences.selectionMemory() { memory = saved }
    }

    private func saveSelectionMemory() {
        guard !isDisplayFollower else { return }
        SnoopyPreferences.save(selectionMemory: memory)
    }

    override func layout() {
        super.layout()
        // A display that changes shape must not animate the movie into its
        // new frame and expose the black root layer while it does.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        missingAssetsView?.frame = bounds
        playerLayer?.frame = activeVideoViewportFrame()
        activeVideoPlaceholderLayer?.frame = activeVideoViewportFrame()
        backgroundColorView?.frame = bounds
        halftoneView?.frame = bounds
        backgroundImageView?.frame = compositeFrame(for: backgroundSprite)
        if let host = backgroundVideoHostView {
            host.frame = compositeFrame(for: backgroundSprite)
            backgroundVideoLayer?.frame = host.bounds
            backgroundVideoPlaceholderLayer?.frame = host.bounds
        }
        overlayView?.frame = bounds
        frameView?.frame = compositeFrame(for: foregroundSprite)
        if let host = compositeVideoHostView {
            host.frame = compositeFrame(for: foregroundSprite)
            compositeVideoLayer?.frame = host.bounds
            compositeVideoPlaceholderLayer?.frame = host.bounds
        }
        if let host = visitorHostView {
            host.frame = visitorIsFullscreenEffect
                ? activeVideoViewportFrame()
                : compositeFrame(for: visitorSprite, ignoresSceneOffset: visitorIgnoresSceneOffset)
            visitorLayer?.frame = host.bounds
            visitorPlaceholderLayer?.frame = host.bounds
        }
        transitionHostView?.frame = bounds
    }
}

/// Since macOS 26 WallpaperAgent draws the desktop picture, and a screen saver
/// chosen for the desktop slot of its store plays there, behind the lock
/// screen and as the screen saver, in one view. The store is private and
/// read only to tell that case apart.
enum SystemDesktopHosting {
    static let storeURL = AssetPackSupport.userHomeURL
        .appendingPathComponent("Library/Application Support/com.apple.wallpaper/Store/Index.plist")
    static let screenSaverProvider = "com.apple.wallpaper.choice.screen-saver"

    static var screenIsLocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    static func showsAsDesktop(module: URL, storeURL: URL = storeURL) -> Bool {
        guard let data = try? Data(contentsOf: storeURL),
              let store = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return false }
        let module = canonicalPath(module)
        // Only what the connected displays show now; a linked section uses
        // one choice for the desktop and the saver.
        return SystemWallpaperStore.activeSlots(store: store, displays: SnoopySystemWallpaper.connectedDisplayUUIDs)
            .desktop.contains { slot($0, shows: module) }
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func slot(_ slot: Any, shows module: String) -> Bool {
        guard let content = (slot as? [String: Any])?["Content"] as? [String: Any],
              let choices = content["Choices"] as? [[String: Any]] else { return false }
        return choices.contains { choice in
            guard choice["Provider"] as? String == screenSaverProvider,
                  let data = choice["Configuration"] as? Data,
                  let configuration = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let relative = (configuration["module"] as? [String: Any])?["relative"] as? String,
                  let url = URL(string: relative), url.isFileURL else { return false }
            return canonicalPath(url) == module
        }
    }
}
