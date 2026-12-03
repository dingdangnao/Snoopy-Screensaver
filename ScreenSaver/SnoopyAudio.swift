import AVFoundation
import Foundation

/// A process shows one surface per display, but only one may be heard.
enum SnoopyAudioFocus {
    private static weak var owner: AnyObject?

    static func claim(_ candidate: AnyObject) -> Bool {
        if owner == nil { owner = candidate }
        return owner === candidate
    }

    static func release(_ candidate: AnyObject) {
        if owner === candidate { owner = nil }
    }
}

/// Plays the ambience of the mounted IdleScene: the looping base bed and two
/// independent chains of one-shots. The authored silences are ordinary
/// members of those chains, so their number sets how often a bird, owl or
/// distant train is heard.
final class SnoopyAmbientAudio {
    private final class Voice {
        let player: AVQueuePlayer
        var looper: AVPlayerLooper?
        var clips: [AmbientBedPlan.Clip] = []
        var lastClipID: String?
        var queued: [AVPlayerItem] = []
        var endObserver: NSObjectProtocol?
        var gain: Float
        var targetGain: Float = 1
        var gainPerSecond: Float = 0

        init(player: AVQueuePlayer, gain: Float) {
            self.player = player
            self.gain = gain
        }
    }

    private static let fadeInterval: TimeInterval = 0.05

    var volume: Float = 1 { didSet { if volume != oldValue { applyGains() } } }
    private var voices: [Voice] = []
    private var retiring: [Voice] = []
    private var fadeTimer: Timer?
    private var planDescription = ""

    var diagnostics: String { voices.isEmpty ? "" : planDescription }

    func play(_ plan: AmbientBedPlan, fadeDuration: TimeInterval) {
        stop(fadeDuration: fadeDuration)
        guard !plan.isSilent else { return }
        planDescription = "\(plan.sceneLocation):\(plan.base?.id ?? "none")"
        if let base = plan.base {
            let player = AVQueuePlayer()
            let voice = Voice(player: player, gain: base.fadesIn && fadeDuration > 0 ? 0 : 1)
            voice.clips = [base]
            voice.looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: base.url))
            voice.gainPerSecond = fadeDuration > 0 ? Float(1 / fadeDuration) : 0
            voices.append(voice)
        }
        for clips in [plan.background, plan.foreground] where !clips.isEmpty {
            let player = AVQueuePlayer()
            player.actionAtItemEnd = .advance
            let voice = Voice(player: player, gain: 1)
            voice.clips = clips
            // Let the bed establish itself before the first one-shot.
            let spacers = clips.filter { $0.id.localizedCaseInsensitiveContains("Silence") }
            enqueue(on: voice, from: spacers.isEmpty ? clips : spacers)
            enqueue(on: voice, from: clips)
            voice.endObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main
            ) { [weak self, weak voice] note in
                guard let self, let voice, let item = note.object as? AVPlayerItem,
                      let index = voice.queued.firstIndex(where: { $0 === item }) else { return }
                voice.queued.remove(at: index)
                self.enqueue(on: voice, from: voice.clips)
            }
            voices.append(voice)
        }
        applyGains()
        voices.forEach { $0.player.play() }
        updateFadeTimer()
    }

    func stop(fadeDuration: TimeInterval) {
        for voice in voices {
            if let observer = voice.endObserver { NotificationCenter.default.removeObserver(observer) }
            voice.endObserver = nil
            if fadeDuration > 0, voice.gain > 0, volume > 0 {
                voice.targetGain = 0
                voice.gainPerSecond = Float(1 / fadeDuration)
                retiring.append(voice)
            } else {
                teardown(voice)
            }
        }
        voices.removeAll()
        if fadeDuration <= 0 {
            retiring.forEach(teardown)
            retiring.removeAll()
        }
        updateFadeTimer()
    }

    /// Keeps one item queued behind the playing one so the chain is gapless,
    /// and never repeats a clip back to back.
    private func enqueue(on voice: Voice, from clips: [AmbientBedPlan.Clip]) {
        let candidates = clips.count > 1 ? clips.filter { $0.id != voice.lastClipID } : clips
        guard let clip = candidates.randomElement() else { return }
        voice.lastClipID = clip.id
        let item = AVPlayerItem(url: clip.url)
        voice.queued.append(item)
        voice.player.insert(item, after: nil)
    }

    private func teardown(_ voice: Voice) {
        if let observer = voice.endObserver { NotificationCenter.default.removeObserver(observer) }
        voice.endObserver = nil
        voice.looper?.disableLooping()
        voice.looper = nil
        voice.player.pause()
        voice.player.removeAllItems()
        voice.queued.removeAll()
    }

    private func applyGains() {
        (voices + retiring).forEach { $0.player.volume = volume * $0.gain }
    }

    private func updateFadeTimer() {
        let fading = (voices + retiring).contains { $0.gain != $0.targetGain }
        if fading, fadeTimer == nil {
            let timer = Timer(timeInterval: Self.fadeInterval, repeats: true) { [weak self] _ in self?.stepFades() }
            fadeTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        } else if !fading {
            fadeTimer?.invalidate()
            fadeTimer = nil
        }
    }

    private func stepFades() {
        for voice in voices + retiring where voice.gain != voice.targetGain {
            let step = voice.gainPerSecond > 0 ? voice.gainPerSecond * Float(Self.fadeInterval) : 1
            voice.gain = voice.gain < voice.targetGain
                ? min(voice.targetGain, voice.gain + step) : max(voice.targetGain, voice.gain - step)
        }
        retiring.filter { $0.gain <= 0 }.forEach(teardown)
        retiring.removeAll { $0.gain <= 0 }
        applyGains()
        updateFadeTimer()
    }

    deinit {
        fadeTimer?.invalidate()
        (voices + retiring).forEach(teardown)
    }
}
