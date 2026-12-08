import AVFoundation
import Foundation
import os

/// A process shows one surface per display, but only one may be heard.
enum SnoopyAudioFocus {
    private final class WeakBox {
        weak var owner: AnyObject?
    }
    private static let state = OSAllocatedUnfairLock(initialState: WeakBox())

    static func claim(_ candidate: AnyObject) -> Bool {
        state.withLock { box in
            if box.owner == nil { box.owner = candidate }
            return box.owner === candidate
        }
    }

    static func release(_ candidate: AnyObject) {
        state.withLock { box in
            if box.owner === candidate { box.owner = nil }
        }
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
        var consecutiveFailures = 0
        var fadesOut = true
        var gain: Float
        var targetGain: Float = 1
        var gainPerSecond: Float = 0

        init(player: AVQueuePlayer, gain: Float) {
            self.player = player
            self.gain = gain
        }
    }

    private static let fadeInterval: TimeInterval = 0.05
    /// Cap concurrent retiring voices so rapid "Next Scene" presses cannot
    /// stack unbounded AVQueuePlayers in the background.
    private static let maxRetiringVoices = 6

    var volume: Float = 1 { didSet { if volume != oldValue { applyGains() } } }
    private var voices: [Voice] = []
    private var retiring: [Voice] = []
    private var fadeTimer: Timer?
    private var lastFadeStepTime: TimeInterval?
    private var itemObservers: [NSObjectProtocol] = []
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
            voice.fadesOut = base.fadesOut
            voice.looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: base.url))
            voice.gainPerSecond = fadeDuration > 0 ? Float(1 / fadeDuration) : 0
            voices.append(voice)
        }
        var hasOneShotChain = false
        for clips in [plan.background, plan.foreground] where !clips.isEmpty {
            hasOneShotChain = true
            let player = AVQueuePlayer()
            player.actionAtItemEnd = .advance
            let voice = Voice(player: player, gain: 1)
            voice.clips = clips
            // Let the bed establish itself before the first one-shot.
            let spacers = clips.filter { $0.id.localizedCaseInsensitiveContains("Silence") }
            enqueue(on: voice, from: spacers.isEmpty ? clips : spacers)
            enqueue(on: voice, from: clips)
            voices.append(voice)
        }
        if hasOneShotChain { installItemObservers() }
        applyGains()
        voices.forEach { $0.player.play() }
        updateFadeTimer()
    }

    func stop(fadeDuration: TimeInterval) {
        removeItemObservers()
        let immediate = fadeDuration <= 0 || volume <= 0
        for voice in voices {
            if !immediate, voice.fadesOut, voice.gain > 0 {
                voice.targetGain = 0
                voice.gainPerSecond = Float(1 / fadeDuration)
                retiring.append(voice)
            } else {
                teardown(voice)
            }
        }
        voices.removeAll()
        if immediate {
            retiring.forEach(teardown)
            retiring.removeAll()
        } else {
            let minRate = Float(1 / fadeDuration)
            for voice in retiring {
                voice.targetGain = 0
                voice.gainPerSecond = max(voice.gainPerSecond, minRate)
            }
            if retiring.count > Self.maxRetiringVoices {
                let overflow = retiring.count - Self.maxRetiringVoices
                retiring.prefix(overflow).forEach(teardown)
                retiring.removeFirst(overflow)
            }
        }
        updateFadeTimer()
    }

    private func installItemObservers() {
        guard itemObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let handleCompletion: (Notification, Bool) -> Void = { [weak self] note, failed in
            guard let self, let item = note.object as? AVPlayerItem else { return }
            for voice in self.voices {
                guard let index = voice.queued.firstIndex(where: { $0 === item }) else { continue }
                voice.queued.remove(at: index)
                if failed {
                    voice.consecutiveFailures += 1
                    voice.player.remove(item)
                    if voice.consecutiveFailures <= max(3, voice.clips.count) {
                        self.enqueue(on: voice, from: voice.clips)
                    }
                } else {
                    voice.consecutiveFailures = 0
                    self.enqueue(on: voice, from: voice.clips)
                }
                break
            }
        }
        itemObservers = [
            center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: nil, queue: .main) { note in
                handleCompletion(note, false)
            },
            center.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: nil, queue: .main) { note in
                handleCompletion(note, true)
            },
        ]
    }

    private func removeItemObservers() {
        itemObservers.forEach(NotificationCenter.default.removeObserver)
        itemObservers.removeAll()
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
            lastFadeStepTime = ProcessInfo.processInfo.systemUptime
            let timer = Timer(timeInterval: Self.fadeInterval, repeats: true) { [weak self] _ in self?.stepFades() }
            timer.tolerance = 0.015
            fadeTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        } else if !fading {
            fadeTimer?.invalidate()
            fadeTimer = nil
            lastFadeStepTime = nil
        }
    }

    private func stepFades() {
        let now = ProcessInfo.processInfo.systemUptime
        let dt = Float(min(0.25, max(0.005, now - (lastFadeStepTime ?? now - Self.fadeInterval))))
        lastFadeStepTime = now
        for voice in voices + retiring where voice.gain != voice.targetGain {
            let step = voice.gainPerSecond > 0 ? voice.gainPerSecond * dt : 1
            voice.gain = voice.gain < voice.targetGain
                ? min(voice.targetGain, voice.gain + step) : max(voice.targetGain, voice.gain - step)
            voice.player.volume = volume * voice.gain
        }
        retiring.filter { $0.gain <= 0 }.forEach(teardown)
        retiring.removeAll { $0.gain <= 0 }
        updateFadeTimer()
    }

    deinit {
        fadeTimer?.invalidate()
        removeItemObservers()
        (voices + retiring).forEach(teardown)
    }
}
