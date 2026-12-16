import Foundation
import AVFoundation

@Observable
final class ElevenLabsService: NSObject, AVAudioPlayerDelegate {
    var isSpeaking: Bool = false

    private let settings: AppSettings
    private var audioPlayer: AVAudioPlayer?
    private var speakingContinuation: CheckedContinuation<PlaybackOutcome, Never>?
    private let urlSession: URLSession
    private var interruptionObserver: NSObjectProtocol?
    private let notificationCenter: NotificationCenter
    private var speechGeneration = 0
    private var inFlightFetch: Task<(Data, URLResponse), Error>?
    private var playbackStartedAt: Date?
    /// An interruption began after this utterance did. Reset per utterance, so
    /// it cannot see a call that was ALREADY in progress when the utterance
    /// began: iOS posts `.began` once per interruption. That case is
    /// `interruptionBeganAt`'s.
    private var interruptedSinceUtteranceBegan = false

    /// When an interruption began that has shown no sign of being over — no
    /// `.ended`, and no player has started since. Nil otherwise.
    ///
    /// The other half of `interruptedSinceUtteranceBegan`, and deliberately NOT
    /// reset per utterance. A reply that starts while a call is already up
    /// gets no `.began` of its own, so it reached `play()`, which cannot
    /// activate the session inside a call and returns false. That read as
    /// `.silent`, TextToSpeechService took it for an ElevenLabs failure and
    /// fell back to the system voice — which then said the stale reply once
    /// the call had ended.
    ///
    /// Cleared by `.ended` AND by any player that does start. iOS does not
    /// promise the `.ended`, and a record only `.ended` could clear would drop
    /// every later reply whose player failed for an ordinary reason. With the
    /// successful start as the other way down, a lost `.ended` costs at most
    /// the replies spoken before the next one that plays.
    ///
    /// And it ages out. Those two ways down both need something to happen, and
    /// when `.ended` is lost and every later player fails for an ordinary
    /// reason, nothing ever starts to clear it: every reply would be dropped
    /// as a "call", silently and without the system voice, for the life of the
    /// process. So a record older than `interruptionRecordLifetime` is no
    /// longer trusted to explain a failed start (`interruptionRecordHolds`).
    /// The price is a call longer than that: a reply started deep into it is
    /// treated as the ordinary failure it was before this record existed.
    /// A timestamp rather than a flag for exactly that reason. Readable as a
    /// seam.
    private(set) var interruptionBeganAt: Date?

    /// How long an unmatched `.began` is trusted to be the reason a player
    /// will not start. Longer than Siri, an alarm, or most calls; short enough
    /// that a lost `.ended` cannot mute the voice for the rest of the run.
    /// Settable only as a seam.
    @ObservationIgnored var interruptionRecordLifetime: TimeInterval =
        ElevenLabsService.defaultInterruptionRecordLifetime

    nonisolated static let defaultInterruptionRecordLifetime: TimeInterval = 10 * 60

    /// Whether an interruption record from `beganAt` still explains a player
    /// that would not start at `now`.
    nonisolated static func interruptionRecordHolds(
        beganAt: Date, now: Date, lifetime: TimeInterval
    ) -> Bool {
        now.timeIntervalSince(beganAt) < lifetime
    }

    /// Starts the player. Nil in production, which calls `play()`. A test sets
    /// it to answer false — the one thing a player does inside a phone call
    /// that the simulator cannot be made to do.
    @ObservationIgnored var playerStarter: ((AVAudioPlayer) -> Bool)?

    nonisolated enum PlaybackOutcome: Equatable, Sendable {
        case played
        case silent(reason: String)
        case stopped
    }

    init(
        settings: AppSettings,
        urlSession: URLSession? = nil,
        notificationCenter: NotificationCenter = .default
    ) {
        self.settings = settings
        self.notificationCenter = notificationCenter
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 120
        self.urlSession = urlSession ?? URLSession(configuration: config)
        super.init()

        // Siri, an alarm, or a phone call the user declines stops AVAudioPlayer
        // without ever calling `audioPlayerDidFinishPlaying` — the delegate is
        // documented as not firing for an interruption — and nothing restarts
        // the player when the interruption ends. So the waiter inside `speak`
        // sat on a continuation nobody would ever resume: the reply stopped
        // mid-word, `speak` never returned, and because ConversationManager
        // awaits it inside the turn, `isProcessing` stayed true for the life of
        // the process. Send stayed disabled and the hands-free loop never came
        // back round to listening. One declined call and the app was deaf until
        // it was force-quit.
        //
        // This deliberately touches no AVAudioSession configuration. It only
        // abandons audio the interruption has already made unhearable.
        interruptionObserver = notificationCenter.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let typeValue =
                    notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue)
            else { return }
            switch type {
            case .began:
                // Remembered whether or not anything is playing yet — see
                // `interruptedSinceUtteranceBegan` and `interruptionBeganAt`.
                self.interruptedSinceUtteranceBegan = true
                self.interruptionBeganAt = Date()
            case .ended:
                self.interruptedSinceUtteranceBegan = false
                self.interruptionBeganAt = nil
                return
            @unknown default: return
            }
            // A pending fetch is allowed to finish, but the interruption flag
            // prevents its result from being played into an ongoing call.
            guard self.isSpeaking else { return }
            // No `.ended` / `.shouldResume` arm on purpose: by the time an
            // interruption ends, `speak` has returned and the turn has moved on,
            // so restarting the player would be a second voice talking over
            // whatever came next.
            self.stopSpeaking()
        }
    }

    /// Block-based observers are not unregistered for us, and the token
    /// outlives the closure's weak capture.
    deinit {
        if let interruptionObserver {
            notificationCenter.removeObserver(interruptionObserver)
        }
    }

    /// Synthesize speech via ElevenLabs and play through current audio route.
    func speak(_ text: String) async throws {
        try Task.checkCancellation()
        guard !text.isEmpty else { return }
        guard let approval = settings.elevenLabsApprovedAt else { throw ElevenLabsError.sharingNotApproved }
        // Flush any in-flight playback + its waiter before starting anew.
        stopSpeaking()
        let generation = speechGeneration
        interruptedSinceUtteranceBegan = false

        let voiceID = settings.elevenLabsVoiceID
        guard !voiceID.isEmpty else { throw ElevenLabsError.noVoiceID }
        guard !settings.elevenLabsAPIKey.isEmpty else { throw ElevenLabsError.noAPIKey }

        guard let encodedID = voiceID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(encodedID)") else {
            throw ElevenLabsError.invalidVoiceID
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(settings.elevenLabsAPIKey, forHTTPHeaderField: "xi-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")

        let body: [String: Any] = [
            "text": text,
            "model_id": "eleven_v3",
            "voice_settings": [
                "stability": 0.5,
                "similarity_boost": 0.75,
                "style": 0.0,
                "speed": 1.0,
                "use_speaker_boost": true
            ]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let fetch = Task { @MainActor [settings, urlSession] in
            try Task.checkCancellation()
            guard settings.elevenLabsApprovedAt == approval else { throw CancellationError() }
            return try await urlSession.data(for: request)
        }
        inFlightFetch = fetch
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await withTaskCancellationHandler {
                try await fetch.value
            } onCancel: {
                fetch.cancel()
            }
        } catch {
            if generation == speechGeneration { inFlightFetch = nil }
            if Self.isCancellation(error) || generation != speechGeneration || Task.isCancelled {
                throw CancellationError()
            }
            throw error
        }
        if generation == speechGeneration { inFlightFetch = nil }
        guard generation == speechGeneration, settings.elevenLabsApprovedAt == approval else { throw CancellationError() }
        try Task.checkCancellation()

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ElevenLabsError.invalidResponse
        }

        switch httpResponse.statusCode {
        case 200...299:
            break
        case 401:
            throw ElevenLabsError.unauthorized
        case 422:
            throw ElevenLabsError.invalidVoiceID
        default:
            let msg = String(data: data.prefix(200), encoding: .utf8) ?? "Unknown"
            throw ElevenLabsError.serverError(httpResponse.statusCode, msg)
        }

        // An interruption while synthesis was pending is deliberate silence,
        // not a playback failure that should restart in the system voice.
        guard !interruptedSinceUtteranceBegan else { throw CancellationError() }

        // Play the audio
        isSpeaking = true
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<PlaybackOutcome, Never>) in
                self.speakingContinuation = continuation
                guard !Task.isCancelled else {
                    self.completePlayback(.stopped)
                    return
                }
                do {
                    let player = try AVAudioPlayer(data: data)
                    self.audioPlayer = player
                    player.delegate = self
                    let started = self.playerStarter?(player) ?? player.play()
                    if started {
                        self.playbackStartedAt = Date()
                        // The session is ours, so whatever interruption was on
                        // record is over, whether or not its `.ended` arrived.
                        self.interruptionBeganAt = nil
                    } else if let since = self.interruptionBeganAt,
                              Self.interruptionRecordHolds(
                                beganAt: since, now: Date(), lifetime: self.interruptionRecordLifetime) {
                        // Started during a call (or Siri) that began before
                        // this utterance did. The failed start is the evidence,
                        // and nothing about ElevenLabs was wrong: `.stopped`,
                        // the same verdict an interruption mid-playback gets,
                        // so nobody falls back to the system voice to blurt the
                        // reply out after the call. The record stays up until
                        // `.ended`, a player that starts, or its lifetime runs
                        // out.
                        self.completePlayback(.stopped)
                    } else {
                        // A record too old to trust is dropped here, where it
                        // was last asked: whatever `.began` it was, its
                        // `.ended` is not coming, and it must not excuse the
                        // next failure either.
                        self.interruptionBeganAt = nil
                        self.completePlayback(.silent(reason: "the player wouldn't start"))
                    }
                } catch {
                    self.completePlayback(.silent(reason: "the response wasn't playable audio"))
                }
            }
        } onCancel: {
            Task { @MainActor in
                guard generation == self.speechGeneration else { return }
                self.stopSpeaking()
            }
        }
        guard generation == speechGeneration, !Task.isCancelled else { throw CancellationError() }
        switch outcome {
        case .played: return
        case .silent(let reason): throw ElevenLabsError.playbackFailed(reason)
        case .stopped: throw CancellationError()
        }
    }

    func stopSpeaking() {
        speechGeneration &+= 1
        inFlightFetch?.cancel()
        inFlightFetch = nil
        audioPlayer?.stop()
        completePlayback(.stopped)
    }

    private func completePlayback(_ outcome: PlaybackOutcome) {
        audioPlayer = nil
        playbackStartedAt = nil
        isSpeaking = false
        let continuation = speakingContinuation
        speakingContinuation = nil
        continuation?.resume(returning: outcome)
    }

    nonisolated static func isCancellation(_ error: any Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    /// The callback timestamp, not main-actor scheduling delay, determines
    /// whether a decode failure happened before any speech could be heard.
    nonisolated static func playbackOutcome(
        decoded: Bool, startedAt: Date?, firedAt: Date
    ) -> PlaybackOutcome {
        let heardSomething = startedAt.map { firedAt.timeIntervalSince($0) >= 0.3 } ?? false
        return decoded || heardSomething
            ? .played : .silent(reason: "decoding failed before a word came out")
    }

    // MARK: - AVAudioPlayerDelegate

    /// Only the CURRENT player may resume the stored continuation — a stale
    /// callback from a replaced player must not resume the new caller.
    private func finish(_ player: AVAudioPlayer, decoded: Bool, firedAt: Date) {
        guard player === audioPlayer else { return }
        completePlayback(Self.playbackOutcome(
            decoded: decoded, startedAt: playbackStartedAt, firedAt: firedAt
        ))
    }

    nonisolated func audioPlayerDidFinishPlaying(
        _ player: AVAudioPlayer,
        successfully flag: Bool
    ) {
        let firedAt = Date()
        Task { @MainActor in self.finish(player, decoded: flag, firedAt: firedAt) }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(
        _ player: AVAudioPlayer,
        error: (any Error)?
    ) {
        let firedAt = Date()
        Task { @MainActor in self.finish(player, decoded: false, firedAt: firedAt) }
    }
}

// MARK: - Errors

enum ElevenLabsError: LocalizedError {
    case sharingNotApproved
    case noAPIKey
    case noVoiceID
    case unauthorized
    case invalidVoiceID
    case invalidResponse
    case serverError(Int, String)
    case playbackFailed(String)

    var errorDescription: String? {
        switch self {
        case .sharingNotApproved: "Allow sharing text with ElevenLabs in Voice settings first."
        case .noAPIKey: "ElevenLabs API key not configured."
        case .noVoiceID: "ElevenLabs voice ID not configured."
        case .unauthorized: "Invalid ElevenLabs API key."
        case .invalidVoiceID: "Invalid voice ID. Check your ElevenLabs settings."
        case .invalidResponse: "Invalid response from ElevenLabs."
        case .serverError(let code, let msg): "ElevenLabs error (\(code)): \(msg)"
        case .playbackFailed(let reason): "ElevenLabs playback failed: \(reason)."
        }
    }
}
