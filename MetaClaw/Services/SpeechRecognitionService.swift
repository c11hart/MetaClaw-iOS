import Foundation
import Speech
import AVFoundation
import os

@Observable
final class SpeechRecognitionService {
    var isListening: Bool = false
    var currentTranscript: String = ""
    var authorizationStatus: SFSpeechRecognizerAuthorizationStatus = .notDetermined
    var listeningMode: ListeningMode = .idle

    private let speechRecognizer = SFSpeechRecognizer()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()
    /// The active capture's one end-of-capture timer: the nothing-heard
    /// deadline until the first partial, the trailing silence after it.
    /// Readable so a test can see the deadline armed before the recognizer
    /// starts (`awaitCapture`).
    private(set) var silenceTimer: Task<Void, Never>?
    private var recognitionRestartTimer: Task<Void, Never>?
    /// How long to wait after the last transcript change before auto-stopping
    nonisolated static let trailingSilenceTimeout: Duration = .seconds(1.5)
    /// How long an active capture may stay open with NOTHING heard. See
    /// `captureDeadline(heardAnything:)`.
    nonisolated static let nothingHeardTimeout: Duration = .seconds(8)
    /// How long `armNothingHeardDeadline` waits. Production is
    /// `captureDeadline(heardAnything: false)`; settable only as a seam, so a
    /// test need not wait out eight seconds.
    @ObservationIgnored var nothingHeardDeadline: Duration =
        SpeechRecognitionService.captureDeadline(heardAnything: false)
    /// Stop phrases that immediately end active listening when detected at the end of speech
    var stopPhrases: [String] = []

    /// The needle the passive matcher is armed with right now — read on every
    /// recognizer result rather than captured once per listen.
    ///
    /// It was captured once, in `listenForWakeWord`, and the loop only returns
    /// on a wake, a cancel or an error: renaming the assistant while hands-free
    /// listened left the OLD name armed indefinitely while the listening bar
    /// told the user to say the new one. Lock-backed because the recognizer's
    /// callback reads it, and that callback is not the main actor whatever the
    /// compiler believes. Seeded by `listenForWakeWord` from its argument;
    /// changed mid-listen only by `renameWakeWord(to:)`.
    nonisolated private(set) var armedWakeWord: ArmedWakeWord {
        get { armedWakeWordStorage.withLock { $0 } }
        set { armedWakeWordStorage.withLock { $0 = newValue } }
    }
    private let armedWakeWordStorage = OSAllocatedUnfairLock(
        initialState: ArmedWakeWord(name: SpeechRecognitionService.defaultWakeWord, wholeWordsOnly: false))

    /// The armed name alone.
    nonisolated var activeWakeWord: String { armedWakeWord.name }

    /// The needle, and how it is matched.
    nonisolated struct ArmedWakeWord: Equatable, Sendable {
        let name: String
        /// True for a name `renameWakeWord(to:)` adopted while a listen was
        /// already running, false for the one `listenForWakeWord` was handed.
        /// A live-adopted name came off a field that writes on every
        /// keystroke, and the settle only proves the typing paused — "Fri" on
        /// the way to "Friday" can be armed. As a substring, which is how the
        /// matcher takes a name, "Fri" fires on "friend", "fries" and
        /// "Africa". So it is matched as whole words (`containsWholeWords`),
        /// where a prefix nobody says on its own is inert. The name a listen
        /// starts with is the committed one, and keeps the matching it always
        /// had.
        let wholeWordsOnly: Bool
    }

    /// Told when a rename has actually been adopted by a running wake loop, so
    /// whatever shows "Say …" can show the name that is really armed. Wiring,
    /// not state — hence `@ObservationIgnored`.
    @ObservationIgnored var onWakeWordRenamed: ((String) -> Void)?

    /// How long a new name must sit unchanged before a running wake loop
    /// adopts it. The name field writes on every keystroke, and each mid-edit
    /// value is a needle: "F" would fire on nearly any sentence. Settable only
    /// as a seam, so a test need not wait out the real pause.
    @ObservationIgnored var wakeWordRenameSettle: Duration = .seconds(1.5)
    @ObservationIgnored private var wakeWordRenameTask: Task<Void, Never>?
    /// Set to true when an audio route change is detected while the engine is running.
    /// Callers can observe this to know they should retry.
    private(set) var audioRouteDidChange: Bool = false
    /// Format the running microphone tap was installed against. Output-only
    /// routing changes need not interrupt recognition when this is unchanged.
    private var tapInputFormat: AVAudioFormat?
    private var routeChangeObserver: NSObjectProtocol?

    init() {
        // Observe audio route changes (e.g., switching Bluetooth devices in Settings).
        // When a route changes while the engine is running, the existing tap/format can
        // become invalid. We tear down the engine so callers get an error and can retry cleanly.
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self, self.audioEngine.isRunning else { return }
            let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let routeReason = AVAudioSession.RouteChangeReason(rawValue: reason ?? 0)
            guard let routeReason,
                  Self.shouldRestartAfterRouteChange(
                    routeReason,
                    installedInputFormat: self.tapInputFormat,
                    currentInputFormat: self.audioEngine.inputNode.inputFormat(forBus: 0)
                  ) else { return }
            self.audioRouteDidChange = true
            // Tear down the running engine so the recognition task gets an error/cancellation
            self.recognitionRequest?.endAudio()
            self.cleanupAudioEngine()
        }
    }

    deinit {
        if let routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
        }
    }

    // MARK: - Authorization

    func requestAuthorization() async {
        authorizationStatus = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    private func authorizeCapture() async throws {
        try Task.checkCancellation()
        authorizationStatus = SFSpeechRecognizer.authorizationStatus()
        if authorizationStatus == .notDetermined { await requestAuthorization() }
        try Task.checkCancellation()
        guard authorizationStatus == .authorized,
              await AVAudioApplication.requestRecordPermission() else {
            throw SpeechError.notAuthorized
        }
        try Task.checkCancellation()
    }

    // MARK: - Start/Stop Listening

    /// Start listening and return the final transcript when the user stops speaking.
    /// Automatically stops after `trailingSilenceTimeout` of no new speech, or
    /// after `nothingHeardTimeout` if nothing is said at all.
    func startListening() async throws -> String {
        try await authorizeCapture()

        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            throw SpeechError.recognizerUnavailable
        }

        stopListening()
        audioRouteDidChange = false

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        // Match the passive wake-word loop, which already prefers on-device.
        // Without this, interactive dictation streamed the user's speech to
        // Apple's servers while the always-listening path did not — the
        // inconsistent half being the one that carries deliberate speech.
        //
        // Under the SAME capability check the passive loop applies, though
        // (`runOnePassiveSession` below). Forced unconditionally, this asks a
        // recognizer that cannot run locally — no on-device asset for the
        // locale, or Dictation switched off — for the one thing it cannot do,
        // and it answers kAFAssistantErrorDomain instead of transcribing. The
        // asymmetry is exactly the wrong way round: the wake word still fires,
        // because passive only *prefers* on-device, so the user is chimed at
        // and told "Listening..." and then every command capture fails.
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        self.recognitionRequest = request

        try await installTapAndStartEngine { buffer in
            request.append(buffer)
        }
        isListening = true
        listeningMode = .activeListening
        currentTranscript = ""

        // The resume, the nothing-heard deadline and the task's start are
        // `awaitCapture`'s, in the order a test can check there. This says only
        // how the task starts and what each of its results does.
        return try await awaitCapture { resumeOnce in
            recognizer.recognitionTask(with: request) { [weak self] result, error in
                guard let self else { return }

                if let result {
                    let transcript = result.bestTranscription.formattedString
                    Task { @MainActor in
                        self.currentTranscript = transcript

                        // Check if transcript ends with a stop phrase — finish immediately
                        if self.transcriptEndsWithStopPhrase(transcript) {
                            self.silenceTimer?.cancel()
                            self.finishListening()
                            resumeOnce(.success(self.currentTranscript))
                            return
                        }

                        // Reset silence timer on every new partial result —
                        // which is also what retires the nothing-heard
                        // deadline armed when the capture opened.
                        self.resetSilenceTimer(after: Self.captureDeadline(heardAnything: true)) {
                            self.finishListening()
                            resumeOnce(.success(self.currentTranscript))
                        }
                    }

                    if result.isFinal {
                        Task { @MainActor in
                            self.silenceTimer?.cancel()
                            self.cleanupAudioEngine()
                            self.isListening = false
                        }
                        resumeOnce(.success(transcript))
                    }
                }

                if let error {
                    Task { @MainActor in
                        self.silenceTimer?.cancel()
                        self.cleanupAudioEngine()
                        self.isListening = false
                    }
                    // If we have a transcript and the error is just cancellation, return the transcript
                    let nsError = error as NSError
                    switch Self.activeErrorDisposition(nsError) {
                    case .cancelled:
                        // The task was cancelled (kAF 216, or kLSR 301 from the
                        // on-device recognizer) — return what we have
                        let transcript = self.currentTranscript
                        if !transcript.trimmingCharacters(in: .whitespaces).isEmpty {
                            resumeOnce(.success(transcript))
                        } else {
                            resumeOnce(.success(""))
                        }
                    case .noSpeech:
                        // Nothing was said — the same verdict the nothing-heard
                        // deadline reaches, and answered the same way: an empty
                        // transcript, which the caller reports as "No command
                        // detected" without counting it. As a failure, every
                        // false wake counted toward the three-strike cutoff
                        // that turns hands-free off as a PERSISTED setting.
                        resumeOnce(.success(""))
                    case .dictationUnavailable:
                        // Answered with an error whose message names the switch
                        // the user can actually go and flip, so the caller can
                        // REPORT it instead of counting it towards the
                        // three-strike cutoff that turns hands-free off as a
                        // persisted setting. No off-device retry for this
                        // capture: the tap feeds THIS request and the teardown
                        // queued just above has already stopped the engine.
                        resumeOnce(.failure(DictationError.unavailable))
                    case .failure:
                        resumeOnce(.failure(error))
                    }
                }
            }
        }
    }

    /// The rest of an active capture once the mic is open: one resume shared by
    /// every way the capture can end, the nothing-heard deadline, and then the
    /// recognition task, which `startRecognition` starts with that resume.
    ///
    /// Its own method, with the start handed in, because the ORDER is the fix
    /// and inline nothing could see it: the deadline has to be in
    /// `silenceTimer` before the recognizer can deliver anything, or the first
    /// partial's trailing-silence timer is the one it replaces and an
    /// unanswered capture is back to having no end. `startListening()` is the
    /// one caller that starts a real task; a test hands in a start that only
    /// looks.
    func awaitCapture(
        startRecognition: (_ resumeOnce: @escaping (Result<String, Error>) -> Void) -> SFSpeechRecognitionTask?
    ) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            // hasResumed is read AND written from two contexts: the main actor
            // (the stop-phrase, silence-timer and deadline paths) and the
            // recognizer's own callback queue (isFinal and error).
            // Unsynchronized, both can see false and both resume — and
            // double-resuming a CheckedContinuation is a hard trap, not a
            // warning. This is the ORDINARY end of a listen, not a rare race:
            // the silence timer's finishListening() calls endAudio(), which is
            // exactly what makes the recognizer deliver its final result. The
            // lock makes claiming the resume a single atomic step.
            let resumeLock = NSLock()
            var hasResumed = false

            let resumeOnce: (Result<String, Error>) -> Void = { result in
                resumeLock.lock()
                let alreadyResumed = hasResumed
                hasResumed = true
                resumeLock.unlock()
                guard !alreadyResumed else { return }
                continuation.resume(with: result)
            }

            // A deadline from the moment the mic opens, not only from the first
            // word — see `armNothingHeardDeadline`. Before the recognition task
            // starts, so no partial can arrive ahead of it and be replaced by
            // it.
            self.armNothingHeardDeadline(resume: resumeOnce)

            self.recognitionTask = startRecognition(resumeOnce)
        }
    }

    /// Arm the active capture's deadline for when NOTHING has been heard.
    ///
    /// The trailing-silence timer is armed by a partial result and by nothing
    /// else, so a capture nobody spoke into — a false wake off the TV, or a
    /// user who simply said nothing — had no end at all: with the on-device
    /// recognizer nothing else closes it, so the mic stayed hot with the wake
    /// loop down, and whatever was said near the phone minutes later went out
    /// as a command. This lives in the SAME slot (`silenceTimer`), so the
    /// first partial replaces it through `resetSilenceTimer` and
    /// `stopListening()` cancels it with everything else. Expiry is "nothing
    /// heard": `resume` gets an empty transcript, which the caller reports as
    /// "No command detected" without counting it. The endAudio-driven final or
    /// 1110 that follows loses the resume claim.
    ///
    /// Its own method, rather than a closure inside `startListening()`,
    /// because that is the only way anything can watch it end a capture
    /// without a microphone and a recognizer.
    func armNothingHeardDeadline(resume: @escaping (Result<String, Error>) -> Void) {
        resetSilenceTimer(after: nothingHeardDeadline) { [weak self] in
            guard let self else { return }
            self.finishListening()
            resume(.success(""))
        }
    }

    /// Stop listening and return the current transcript (does not discard it).
    func stopListening() {
        silenceTimer?.cancel()
        silenceTimer = nil
        recognitionRestartTimer?.cancel()
        recognitionRestartTimer = nil
        // End audio first so the recognizer can finalize
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        cleanupAudioEngine()
        isListening = false
        listeningMode = .idle
        audioRouteDidChange = false
    }

    /// Gracefully end listening — lets the recognizer finalize the current transcript.
    func finishListening() {
        silenceTimer?.cancel()
        silenceTimer = nil
        recognitionRequest?.endAudio()
        cleanupAudioEngine()
    }

    // MARK: - Wake Word (Passive Listening)

    /// Passively listen for the wake word. Returns when the wake word is detected.
    /// Uses on-device recognition when available to save battery.
    ///
    /// It also returns, without a detection, when its loop ends because the
    /// task was cancelled or `listeningMode` moved off `.passiveListening` —
    /// and only a detection leaves the mode at `.wakeWordDetected`. That, with
    /// the calling task's own cancellation, is what a caller has to check
    /// before treating a return as a wake.
    func listenForWakeWord(_ wakeWord: String) async throws {
        try await authorizeCapture()
        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            throw SpeechError.recognizerUnavailable
        }

        // Never arm the matcher with a needle that cannot match — see
        // `effectiveWakeWord`.
        let matchWord = Self.effectiveWakeWord(wakeWord)

        stopListening()
        audioRouteDidChange = false
        // The name this listen starts with — the committed one, matched as it
        // always has been. Read back on every result, so a rename adopted
        // mid-listen (`renameWakeWord`) reaches the matcher without
        // restarting the loop.
        armedWakeWord = ArmedWakeWord(name: matchWord, wholeWordsOnly: false)

        listeningMode = .passiveListening
        currentTranscript = ""

        try await installTapAndStartEngine { [weak self] buffer in
            self?.recognitionRequest?.append(buffer)
        }

        // Loop: start a recognition session, check partials for wake word,
        // restart before Apple's 60s limit
        while !Task.isCancelled && listeningMode == .passiveListening {
            // If a route change tore down the engine, restart it
            if audioRouteDidChange {
                audioRouteDidChange = false
                cleanupAudioEngine()
                // Brief pause to let the new route settle
                try await Task.sleep(for: .milliseconds(300))
                try await installTapAndStartEngine { [weak self] buffer in
                    self?.recognitionRequest?.append(buffer)
                }
            }

            let detected = try await runOnePassiveSession(recognizer: recognizer)
            // A loop cancelled while it was parked in its session — a
            // teardown, or the listen or capture that replaced it — must not
            // act on what came back, a late partial carrying the wake word
            // included. Everything below writes state a successor may already
            // own (the mode, the request, the engine): tearing its session
            // down and marking `.wakeWordDetected` would hand the NEW loop a
            // "wake" nobody said. Only one hands-free task runs at a time and
            // every way of replacing it cancels it first, so cancellation is
            // the ownership test here.
            guard !Task.isCancelled else { break }
            if detected {
                listeningMode = .wakeWordDetected
                // Tear down the passive session but keep audio engine running
                recognitionRequest?.endAudio()
                recognitionRequest = nil
                recognitionTask?.cancel()
                recognitionTask = nil
                cleanupAudioEngine()
                return
            }
            // Session expired at ~50s — restart seamlessly
            // The audio engine tap stays running; just cycle the recognition task
        }
    }

    /// Stop passive wake word listening.
    func stopPassiveListening() {
        recognitionRestartTimer?.cancel()
        recognitionRestartTimer = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        cleanupAudioEngine()
        listeningMode = .idle
        currentTranscript = ""
        audioRouteDidChange = false
    }

    /// Run one ~50-second passive recognition session. Returns true if wake word detected.
    private func runOnePassiveSession(
        recognizer: SFSpeechRecognizer
    ) async throws -> Bool {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        self.recognitionRequest = request

        return try await withCheckedThrowingContinuation { continuation in
            var hasResumed = false
            let resumeOnce: (Result<Bool, Error>) -> Void = { result in
                guard !hasResumed else { return }
                hasResumed = true
                continuation.resume(with: result)
            }

            // Auto-restart after ~50 seconds (before Apple's 60s limit)
            self.recognitionRestartTimer = Task { @MainActor in
                try? await Task.sleep(for: .seconds(50))
                guard !Task.isCancelled else { return }
                request.endAudio()
            }

            self.recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                guard let self else { return }

                if let result {
                    let transcript = result.bestTranscription.formattedString
                    // Read per result, never captured: Settings can rename the
                    // assistant mid-session.
                    let armed = self.armedWakeWord
                    if Self.matchesWakeWord(
                        transcript, wakeWord: armed.name, wholeWordsOnly: armed.wholeWordsOnly
                    ) {
                        self.recognitionRestartTimer?.cancel()
                        resumeOnce(.success(true))
                        return
                    }
                    if result.isFinal {
                        resumeOnce(.success(false))
                    }
                }

                if let error {
                    let nsError = error as NSError
                    if Self.passiveSessionEndedNormally(nsError) {
                        // Cancelled (kAF 216, kLSR 301 on-device) or no speech
                        // detected (kAF 1110) — all normal for passive mode.
                        resumeOnce(.success(false))
                    } else if Self.isDictationUnavailable(nsError) {
                        // The recognizer cannot run at all. The same error the
                        // active capture raises for it, so the banner names the
                        // switch the user can flip rather than a domain and a
                        // number.
                        resumeOnce(.failure(DictationError.unavailable))
                    } else {
                        resumeOnce(.failure(error))
                    }
                }
            }
        }
    }

    // MARK: - Classification

    /// The name an empty bot name stands for — the same one AppSettings and
    /// onboarding fall back to. Duplicated here rather than reached for across
    /// layers: this file takes the wake word as an argument and has no opinion
    /// about where it came from.
    nonisolated static let defaultWakeWord = "Nova"

    /// The needle the wake matcher is armed with — never empty.
    ///
    /// An empty wake word does not fail loudly, it goes silently deaf:
    /// `localizedCaseInsensitiveContains("")` is false for EVERY transcript
    /// (Foundation's `range(of:)` answers nil for an empty search string), so
    /// the branch in `runOnePassiveSession` never fires, every session ends on
    /// its 50s restart, and `listenForWakeWord` cycles recognizers over a hot
    /// mic forever with no error and nothing on screen to explain it. The empty
    /// value is reachable and sticky: clearing the Bot Name field persists ""
    /// per keystroke and a stored "" is not nil, so it survives every relaunch.
    ///
    /// A guard, not a second validation system: a non-empty bot name is
    /// AppSettings' job. This only makes it impossible to arm the matcher with
    /// a needle that cannot match, whoever calls in. The original is returned
    /// unchanged when it has content — trimming a name the user really typed
    /// with spaces would widen what matches, which is a different decision.
    nonisolated static func effectiveWakeWord(_ wakeWord: String) -> String {
        wakeWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? defaultWakeWord
            : wakeWord
    }

    /// The two domains the recognizer reports in. Apple's own error table
    /// (SFSpeechRecognitionTask.h) splits them: kAFAssistantErrorDomain for the
    /// assistant service, kLSRErrorDomain for the ON-DEVICE recognizer — which
    /// is the one both capture paths ask for whenever it is supported. Every
    /// classifier here used to know only the first, so the on-device cancel,
    /// Dictation-off and assets-missing codes all fell through as generic
    /// failures.
    nonisolated static let assistantErrorDomain = "kAFAssistantErrorDomain"
    nonisolated static let localRecognizerErrorDomain = "kLSRErrorDomain"

    /// The recognition task was cancelled — kAF 216, or kLSR 301 ("Request was
    /// canceled") from the on-device recognizer. Every teardown cancels its
    /// task, and on-device that arrives as 301: unclassified, tapping the mic
    /// or backgrounding while the wake loop listened put a raw "Recognition
    /// request was canceled" banner on screen, and a teardown mid-command
    /// counted toward the hands-free cutoff.
    nonisolated static func isRecognitionCancelled(_ nsError: NSError) -> Bool {
        (nsError.domain == assistantErrorDomain && nsError.code == 216)
            || (nsError.domain == localRecognizerErrorDomain && nsError.code == 301)
    }

    /// kAF 1110 — "Failed to recognize any speech". Nothing was said.
    nonisolated static func isNoSpeech(_ nsError: NSError) -> Bool {
        nsError.domain == assistantErrorDomain && nsError.code == 1110
    }

    /// How a passive session's error ends it without being a fault: the
    /// session was cancelled, or heard nothing. Go round again.
    nonisolated static func passiveSessionEndedNormally(_ nsError: NSError) -> Bool {
        isRecognitionCancelled(nsError) || isNoSpeech(nsError)
    }

    /// Whether a recognition failure means the system cannot do speech
    /// recognition at all right now, rather than this one attempt going wrong:
    /// kAFAssistantErrorDomain 1101 (the recognizer couldn't be brought up),
    /// 1107 (the recognition service dropped) or 203 ("Retry") — or, from the
    /// on-device recognizer, kLSRErrorDomain 102 (assets are not installed),
    /// 201 (Siri or Dictation is disabled) or 300 (failed to initialize).
    ///
    /// Domain-scoped, both ways round: the numbers mean this only inside their
    /// own domain. kAF 102/201/300 are not in Apple's table and are given no
    /// meaning here, and NSOSStatusErrorDomain 1101 stays an ordinary failure.
    nonisolated static func isDictationUnavailable(_ nsError: NSError) -> Bool {
        switch nsError.domain {
        case assistantErrorDomain: [1101, 1107, 203].contains(nsError.code)
        case localRecognizerErrorDomain: [102, 201, 300].contains(nsError.code)
        default: false
        }
    }

    /// What the ACTIVE capture does with an error the recognizer hands it.
    ///
    /// The active path named only 216 and sent everything else to its caller
    /// raw. kAFAssistantErrorDomain is not a cancellation and not one of the
    /// audio domains `ConversationManager.isAudioEngineError` knows, so the
    /// manager counted it — and three wake words later hands-free turned itself
    /// off as a PERSISTED setting, with a banner naming nothing the user could
    /// go and fix. The dictation codes are the recognizer saying it cannot run
    /// at all, which is the one failure in this area the user CAN fix.
    nonisolated enum ActiveErrorDisposition: Equatable, Sendable {
        /// kAF 216 / kLSR 301 — recognition was cancelled; the transcript so
        /// far is the answer.
        case cancelled
        /// kAF 1110 — nothing was said. Answered as an empty transcript ("No
        /// command detected"), never as a failure: a wake nobody followed up
        /// is not a fault, and counting it walked a run of false wakes into
        /// the cutoff that turns hands-free off for good.
        case noSpeech
        /// The recognizer cannot run at all — see `isDictationUnavailable`.
        /// Reported as `DictationError.unavailable`, whose message names
        /// Settings > General > Keyboard > Enable Dictation.
        case dictationUnavailable
        /// Anything else: the caller sees the original error, unchanged.
        case failure
    }

    nonisolated static func activeErrorDisposition(_ nsError: NSError) -> ActiveErrorDisposition {
        // Cancellation first: it is the ordinary end of a capture and must
        // keep its transcript-returning arm whatever else is added below it.
        if isRecognitionCancelled(nsError) { return .cancelled }
        if isNoSpeech(nsError) { return .noSpeech }
        if isDictationUnavailable(nsError) { return .dictationUnavailable }
        return .failure
    }

    // MARK: - Wake word matching and renames

    /// Whether `transcript` carries the wake word. A substring, case-blind, as
    /// the matcher always took a name — unless `wholeWordsOnly`, which a name
    /// adopted mid-listen gets (see `ArmedWakeWord.wholeWordsOnly`): then the
    /// wake word has to appear as whole words, not merely as letters inside
    /// one.
    nonisolated static func matchesWakeWord(
        _ transcript: String, wakeWord: String, wholeWordsOnly: Bool = false
    ) -> Bool {
        guard wholeWordsOnly else { return transcript.localizedCaseInsensitiveContains(wakeWord) }
        return containsWholeWords(transcript, phrase: effectiveWakeWord(wakeWord))
    }

    /// Lowercased runs of letters and digits — how the whole-word matcher sees
    /// words.
    private nonisolated static func wakeWords(_ value: String) -> [String] {
        value.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
    }

    /// Whether `phrase`'s words appear in `transcript` as consecutive whole
    /// words: "Fri" is in "hey Fri," and not in "my friend".
    nonisolated static func containsWholeWords(_ transcript: String, phrase: String) -> Bool {
        let needle = wakeWords(phrase)
        let heard = wakeWords(transcript)
        guard !needle.isEmpty, heard.count >= needle.count else { return false }
        for start in 0...(heard.count - needle.count)
        where Array(heard[start..<(start + needle.count)]) == needle {
            return true
        }
        return false
    }

    /// Adopt a new assistant name in a wake loop that is already listening.
    ///
    /// The loop captured the name once and ran until a wake, a cancel or an
    /// error, so a rename made in Settings left the old name armed while the
    /// listening bar showed the new one. Not applied per keystroke: the name
    /// field writes on each one, and "F" or "Fr" as a needle would fire a
    /// false wake on almost any sentence spoken while the user types. So a new
    /// name is adopted once it has sat unchanged for a settle —
    /// `wakeWordRenameSettle`, or three times that for a name shorter than a
    /// typical one (`renameSettle`) — and only if it is long enough to be a
    /// name (`adoptsRenamedWakeWord`). A shorter one takes effect the next
    /// time the loop starts, from the name it is handed.
    ///
    /// A pause in typing is still not a commit: "Fri", left for a moment on
    /// the way to "Friday", can be adopted. So a name adopted here is matched
    /// as whole words (`ArmedWakeWord.wholeWordsOnly`), which is what keeps a
    /// prefix like that from firing on "friend" or "fries". The finished name
    /// replaces it once it settles in turn.
    ///
    /// Never restarts the listen, because nothing needs restarting: the matcher
    /// reads the name on every result. A stop from here would only end the
    /// caller's listen, leaving a gap in which a wake word is missed.
    func renameWakeWord(to name: String) {
        wakeWordRenameTask?.cancel()
        wakeWordRenameTask = nil
        let candidate = Self.effectiveWakeWord(name)
        guard candidate != activeWakeWord else { return }
        let settle = Self.renameSettle(for: candidate, base: wakeWordRenameSettle)
        wakeWordRenameTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: settle)
            guard !Task.isCancelled, let self else { return }
            self.wakeWordRenameTask = nil
            // Too short to be a name: the next listen picks it up from its
            // own argument instead.
            guard Self.adoptsRenamedWakeWord(candidate) else { return }
            guard candidate != self.activeWakeWord else { return }
            self.armedWakeWord = ArmedWakeWord(name: candidate, wholeWordsOnly: true)
            // Only a loop that is listening has a "Say …" line to correct. An
            // idle service just holds the name; the next listen re-seeds it
            // from its own argument anyway.
            guard self.listeningMode == .passiveListening else { return }
            self.onWakeWordRenamed?(candidate)
        }
    }

    /// Letters and digits a name needs before a running loop adopts it live.
    nonisolated static let minimumLiveWakeWordLength = 3

    /// Whether a renamed wake word is safe to arm without a restart: long
    /// enough that it is a name, not the first keystroke or two of one.
    nonisolated static func adoptsRenamedWakeWord(_ candidate: String) -> Bool {
        candidate.filter { $0.isLetter || $0.isNumber }.count >= minimumLiveWakeWordLength
    }

    /// Letters and digits below which a name is short enough to be the start
    /// of a longer one — "Fri", "Frid" — and waits a longer settle.
    nonisolated static let settledWakeWordLength = 5

    /// How long `candidate` must sit unchanged before a running loop adopts
    /// it: `base`, or three times that for a name under
    /// `settledWakeWordLength`. The ordinary pause in typing a long name is
    /// short; a user who means a three-letter name has stopped typing for
    /// good.
    nonisolated static func renameSettle(for candidate: String, base: Duration) -> Duration {
        let length = candidate.filter { $0.isLetter || $0.isNumber }.count
        return length < settledWakeWordLength ? base * 3 : base
    }

    // MARK: - Private

    /// Maximum number of attempts to start the audio engine.
    private static let maxEngineStartAttempts = 3

    /// Configures the audio session, installs a tap on the input node, and starts the engine.
    /// Always resets the engine first to force it to re-query hardware after route changes.
    private func installTapAndStartEngine(handler: @escaping (AVAudioPCMBuffer) -> Void) async throws {
        let session = AVAudioSession.sharedInstance()

        for attempt in 1...Self.maxEngineStartAttempts {
            // Always fully reset the engine before each attempt. This forces AVAudioEngine to
            // rebuild its internal graph and re-query the current hardware format, which
            // prevents stale-format crashes after the user switches audio devices.
            cleanupAudioEngine()

            // Re-activate the audio session with the existing category.
            // AudioRoutingManager sets .playAndRecord — we don't change it.
            do {
                try session.setActive(true)
            } catch {
                if attempt == Self.maxEngineStartAttempts { throw error }
                try? await Task.sleep(for: .milliseconds(Int(Double(attempt) * 300)))
                continue
            }

            let inputNode = audioEngine.inputNode
            let hwFormat = inputNode.outputFormat(forBus: 0)
            // If hardware reports 0 channels / 0 Hz, there is no usable microphone.
            guard hwFormat.channelCount > 0, hwFormat.sampleRate > 0 else {
                throw SpeechError.recognizerUnavailable
            }
            tapInputFormat = inputNode.inputFormat(forBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, _ in
                handler(buffer)
            }
            audioEngine.prepare()

            do {
                try audioEngine.start()
                return // Success
            } catch {
                cleanupAudioEngine()
                if attempt == Self.maxEngineStartAttempts { throw error }
                // Wait longer on each retry to let the audio route settle
                try? await Task.sleep(for: .milliseconds(Int(Double(attempt) * 300)))
            }
        }
    }

    /// Returns true if the transcript ends with one of the configured stop
    /// phrases, as whole words.
    private func transcriptEndsWithStopPhrase(_ transcript: String) -> Bool {
        Self.transcriptEndsWithStopPhrase(transcript, stopPhrases: stopPhrases)
    }

    /// The same judgement posed as a rule a test can ask, since the instance
    /// form needs a live capture to reach.
    ///
    /// The trailing punctuation is the point. `startListening` asks the
    /// recognizer for punctuation (`addsPunctuation = true`) while every
    /// configured stop phrase is an unpunctuated literal — so "…send chat."
    /// failed the suffix test and the immediate finish was lost, leaving the
    /// capture to end 1.5s later on the silence timer.
    nonisolated static func transcriptEndsWithStopPhrase(
        _ transcript: String,
        stopPhrases: [String]
    ) -> Bool {
        guard !stopPhrases.isEmpty else { return false }
        let tail = transcript
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        return stopPhrase(endingTail: tail, stopPhrases: stopPhrases) != nil
    }

    /// The configured stop phrase that ends `tail` as whole words, lowercased,
    /// or nil. `tail` must already have its trailing whitespace and punctuation
    /// trimmed; case does not matter.
    ///
    /// "As whole words" is the point. A bare `hasSuffix` matched "end message"
    /// inside "Send message", and "end chat" inside "the weekend chat". The
    /// capture checks every PARTIAL result, so "Send message to Sarah saying
    /// I'm late" finished after two words, and the strip then cut
    /// `phrase.count` characters off the end and sent the command "S". So the
    /// phrase has to be the whole tail, or begin right after whitespace or
    /// punctuation.
    ///
    /// Shared on purpose. The capture's finish (above) and the command's strip
    /// (`ConversationManager.stripTriggerWords`) must agree on what a stop
    /// phrase is. If they disagree, either the capture ends and the phrase
    /// stays in the command, or the strip cuts into a command that never
    /// stopped. When two phrases both match, the longer one wins, so the strip
    /// takes all of it.
    nonisolated static func stopPhrase(
        endingTail tail: some StringProtocol,
        stopPhrases: [String]
    ) -> String? {
        let lowered = tail.lowercased()
        return stopPhrases
            .map { $0.lowercased() }
            .filter { phrase in
                guard !phrase.isEmpty, lowered.hasSuffix(phrase) else { return false }
                // The character just before the phrase, if there is one.
                guard let before = lowered.dropLast(phrase.count).last else { return true }
                return before.isWhitespace || before.isPunctuation
            }
            .max { $0.count < $1.count }
    }

    /// Resets the silence timer. If no new speech arrives within `timeout`,
    /// calls the completion handler to finalize recognition.
    private func resetSilenceTimer(after timeout: Duration, onSilence: @escaping @MainActor () -> Void) {
        silenceTimer?.cancel()
        silenceTimer = Task { @MainActor in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            onSilence()
        }
    }

    /// How long the active capture's one timer runs before it ends the
    /// capture.
    ///
    /// Before anything is heard, generously long: a user who has just said the
    /// wake word may take a moment to start, and a partial can trail the first
    /// word by a beat, so a deadline that clips the command is worse than a
    /// mic that stays open a few seconds too long. Once speech has arrived,
    /// the short trailing silence that has always ended a command. The long
    /// one used not to exist — an unanswered capture had no end at all.
    nonisolated static func captureDeadline(heardAnything: Bool) -> Duration {
        heardAnything ? trailingSilenceTimeout : nothingHeardTimeout
    }

    /// Output routing and category adjustments can leave the microphone tap
    /// untouched. Device/topology changes retain the existing restart behavior,
    /// even when the replacement device happens to report the same format.
    nonisolated static func shouldRestartAfterRouteChange(
        _ reason: AVAudioSession.RouteChangeReason,
        installedInputFormat: AVAudioFormat?,
        currentInputFormat: AVAudioFormat
    ) -> Bool {
        switch reason {
        case .override, .categoryChange:
            // A vanished microphone can report an empty format; never treat
            // that as an output-only change, even if the snapshot was empty.
            guard currentInputFormat.sampleRate > 0,
                  currentInputFormat.channelCount > 0 else { return true }
            guard let installedInputFormat else { return true }
            return inputFormatChanged(from: installedInputFormat, to: currentInputFormat)
        case .newDeviceAvailable, .oldDeviceUnavailable, .routeConfigurationChange:
            return true
        default:
            return false
        }
    }

    nonisolated static func inputFormatChanged(
        from installed: AVAudioFormat, to current: AVAudioFormat
    ) -> Bool {
        installed.sampleRate != current.sampleRate
            || installed.channelCount != current.channelCount
    }

    private func cleanupAudioEngine() {
        tapInputFormat = nil
        // Stop the engine BEFORE removing the tap. Removing a tap while the engine is
        // still running can free the tap's dispatch context while the render thread is
        // mid-callback, producing -[OS_dispatch_mach_msg _setContext:] unrecognized selector.
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.reset()
    }
}

/// The recognizer refusing to run at all, as opposed to failing a capture.
///
/// A type of its own rather than a `SpeechError` case: `AppError.from` switches
/// exhaustively over `SpeechError` (ConnectionState.swift), and this wants to
/// land on `.unknown(localizedDescription)` so the banner carries the sentence
/// below verbatim — the switch the user has to go and flip.
enum DictationError: LocalizedError {
    case unavailable

    var errorDescription: String? {
        switch self {
        case .unavailable:
            // The switch first — it is the one thing the user can go and flip.
            // The second clause is for the on-device recognizer's "assets are
            // not installed" (kLSR 102), where Dictation is already on and the
            // only remedy is the download finishing.
            "Speech recognition won't start. Check Settings > General > Keyboard > Enable Dictation — if it's already on, the speech download may still be finishing. The wake word can't hear you until then."
        }
    }
}

enum SpeechError: LocalizedError {
    case notAuthorized
    case recognizerUnavailable

    var errorDescription: String? {
        switch self {
        case .notAuthorized: "Speech recognition not authorized."
        case .recognizerUnavailable: "Speech recognizer is unavailable."
        }
    }
}
