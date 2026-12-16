import Foundation
import AVFoundation

@MainActor
@Observable
final class TextToSpeechService: NSObject, AVSpeechSynthesizerDelegate {
    var isSpeaking: Bool = false

    private let synthesizer = AVSpeechSynthesizer()
    private var speakingContinuation: CheckedContinuation<Void, Never>?
    /// Identity of the utterance the stored continuation belongs to — a stale
    /// didCancel/didFinish from a superseded utterance must not resume the
    /// new caller's continuation.
    private var currentUtterance: AVSpeechUtterance?
    private var interruptionObserver: NSObjectProtocol?

    var settings: AppSettings?
    var elevenLabsService: ElevenLabsService?
    /// Hands the audio session back after an utterance. See `speak`.
    weak var audioRouter: AudioRoutingManager?
    /// Consulted only to see whether a recognition loop is live — the session
    /// must not be released out from under a running or about-to-restart tap.
    weak var speechService: SpeechRecognitionService?
    /// How many `speak` calls are inside their bodies right now. A superseding
    /// utterance's `stopSpeaking()` resumes the superseded caller, whose exit
    /// then runs while the new one is still playing; the depth is what tells
    /// that exit not to release the session under it.
    private var speakDepth = 0
    private var speechGeneration = 0

    override init() {
        super.init()
        synthesizer.delegate = self

        // The system voice strands a continuation on an interruption exactly the
        // way the ElevenLabs player does, and this is the engine that matters
        // most: `useElevenLabs` is read with `defaults.bool(forKey:)`, so it is
        // false out of the box and the system voice is what a fresh install
        // speaks with. Siri, an alarm or a declined call stops the synthesizer,
        // and neither `didFinish` nor `didCancel` is documented to fire for it —
        // so `speakWithSystemVoice` was left awaiting a continuation nobody would
        // resume. `speak` never returned, and since a turn awaits it,
        // `isProcessing` stayed true for the rest of the process: Send disabled,
        // and the hands-free loop parked forever.
        //
        // Like the ElevenLabs observer, this touches no AVAudioSession
        // configuration and has no `.ended` / `.shouldResume` arm — it abandons
        // audio the interruption has already taken, and nothing more.
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: typeValue) == .began
            else { return }
            // NotificationCenter delivers on the main queue. Finish the current
            // system utterance synchronously before a later one can start.
            MainActor.assumeIsolated {
                guard let self, self.currentUtterance != nil else { return }
                self.stopSpeaking()
            }
        }
    }

    /// Block-based observers are not unregistered for us, and the token
    /// outlives the closure's weak capture.
    isolated deinit {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
    }

    /// Whether ElevenLabs should be used for the next speak call.
    private var shouldUseElevenLabs: Bool {
        guard let settings else { return false }
        return settings.useElevenLabs && settings.elevenLabsIsConfigured
    }

    /// Speak using the configured engine (ElevenLabs or iOS).
    ///
    /// A new call synchronously flushes any in-flight utterance's continuation
    /// first, so an earlier caller resumes instead of leaking (a leaked
    /// continuation permanently hangs the voice loop awaiting it).
    func speak(_ text: String) async {
        guard !Task.isCancelled else { return }
        stopSpeaking()
        let generation = speechGeneration
        speakDepth += 1
        // Registered BEFORE the decrement so it runs AFTER it (defers unwind
        // in reverse). The depth it reads is therefore what THIS utterance's
        // exit left: a superseding utterance is already inside its own depth
        // when the superseded one gets here. See the decision for the rest.
        defer {
            if Self.shouldReleaseSessionAfterSpeaking(
                speakDepth: speakDepth,
                listeningMode: speechService?.listeningMode
            ) {
                audioRouter?.deactivateSession()
            }
        }
        defer { speakDepth -= 1 }
        await withTaskCancellationHandler {
            let useEL = shouldUseElevenLabs
            if useEL, let elevenLabs = elevenLabsService {
                do {
                    try await elevenLabs.speak(text)
                    return
                } catch {
                    // A stop, replacement or task cancellation must not start
                    // speaking again through the system-voice fallback.
                    guard !ElevenLabsService.isCancellation(error) else { return }
                }
            }
            guard generation == speechGeneration, !Task.isCancelled else { return }
            await speakWithSystemVoice(text)
        } onCancel: {
            Task { @MainActor in
                guard generation == self.speechGeneration else { return }
                self.stopSpeaking()
            }
        }
    }

    /// Whether an utterance's exit should hand the audio session back.
    ///
    /// Every utterance activates the non-mixable session implicitly, which
    /// pauses whatever else was playing, and only `setActive(false,
    /// .notifyOthersOnDeactivation)` tells that app it may resume. Nothing
    /// called it, so a chat answer read with music on left the music dead for
    /// as long as the app stayed in front.
    ///
    /// Not while a newer utterance is inside its own `speak` (depth above
    /// zero), and not while a recognition loop is live: `.passiveListening`
    /// and `.activeListening` can have the tap running, and any non-idle mode
    /// means the voice loop is about to reclaim the session itself —
    /// releasing first would resume the music only to cut it again a moment
    /// later. A stopped or paused loop reads `.idle`, so the orb tapped off
    /// and backgrounding both release; nil is a service with no recogniser
    /// wired at all.
    nonisolated static func shouldReleaseSessionAfterSpeaking(
        speakDepth: Int, listeningMode: ListeningMode?
    ) -> Bool {
        guard speakDepth == 0 else { return false }
        switch listeningMode {
        case nil, .idle?: return true
        default: return false
        }
    }

    func stopSpeaking() {
        speechGeneration &+= 1
        elevenLabsService?.stopSpeaking()
        currentUtterance = nil
        synthesizer.stopSpeaking(at: .immediate)
        isSpeaking = false
        let continuation = speakingContinuation
        speakingContinuation = nil
        continuation?.resume()
    }

    // MARK: - iOS System TTS

    private func speakWithSystemVoice(_ text: String) async {
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }

        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        utterance.pitchMultiplier = 1.0
        utterance.volume = 1.0

        isSpeaking = true
        currentUtterance = utterance

        await withCheckedContinuation { continuation in
            self.speakingContinuation = continuation
            self.synthesizer.speak(utterance)
        }

        // The delegate/stop owns the flag. A superseded caller resuming here
        // must not clear a newer utterance's speaking state.
    }

    // MARK: - AVSpeechSynthesizerDelegate

    /// Delegate callbacks arrive async — only the CURRENT utterance may resume
    /// the stored continuation (a superseded utterance's didCancel would
    /// otherwise resume the new caller prematurely).
    // Retain the utterance across the actor hop so a reused address cannot
    // match a different utterance. This wrapper only compares identity.
    private nonisolated struct UtteranceIdentity: @unchecked Sendable {
        private let utterance: AVSpeechUtterance
        init(_ utterance: AVSpeechUtterance) { self.utterance = utterance }
        func matches(_ other: AVSpeechUtterance?) -> Bool { utterance === other }
    }

    private func finish(_ identity: UtteranceIdentity) {
        guard identity.matches(currentUtterance) else { return }
        currentUtterance = nil
        isSpeaking = false
        let continuation = speakingContinuation
        speakingContinuation = nil
        continuation?.resume()
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didFinish utterance: AVSpeechUtterance
    ) {
        let identity = UtteranceIdentity(utterance)
        Task { @MainActor in self.finish(identity) }
    }

    nonisolated func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        didCancel utterance: AVSpeechUtterance
    ) {
        let identity = UtteranceIdentity(utterance)
        Task { @MainActor in self.finish(identity) }
    }
}
