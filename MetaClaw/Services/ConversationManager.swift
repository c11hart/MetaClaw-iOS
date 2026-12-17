import Foundation
import UIKit
import AudioToolbox

@Observable
final class ConversationManager {
    var messages: [ChatMessage] = []
    var isProcessing: Bool = false
    var isSpeaking: Bool = false
    var isConversationActive: Bool = false
    var statusMessage: String = "Ready"
    var currentError: AppError?
    var isHandsFreeMode: Bool = false
    /// Tracks whether the user is currently viewing the chat tab.
    /// Hands-free only pauses when leaving the app, not when switching tabs.
    var isOnChatScreen: Bool = false

    private let openClawService: OpenClawService
    private let speechService: SpeechRecognitionService
    private let ttsService: TextToSpeechService
    private let glassesManager: GlassesConnectionManager
    private let displayService: GlassesDisplayService
    private let deviceActions: DeviceActionsService
    private let settings: AppSettings
    private var conversationTask: Task<Void, Never>?
    private var consecutiveErrors: Int = 0
    private static let maxRetries = 2
    private static let messagesFileURL: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("conversation.json")
    }()
    /// Where this manager's transcript lives: `messagesFileURL` unless the
    /// initialiser was handed somewhere else. Tests are hosted inside
    /// MetaClaw.app, where the Documents file is the USER'S transcript — merely
    /// constructing a manager read it, and one turn overwrote it.
    private let historyURL: URL
    private let history: ConversationHistory
    private(set) var historyUnavailable = false
    private(set) var historyNotice: String?

    /// The neutral row that closes a turn the user cancelled after the request
    /// may have reached the gateway. See `abandonCancelledTurn`.
    nonisolated static let cancelledTurnNotice = "Cancelled."
    static let uncertainNotice = "The gateway may have acted on this request. Check before sending it again."

    /// The hands-free loop that currently owns the wake word, if any.
    /// Replaced by every `startHandsFreeConversation` and cleared by every
    /// teardown, so a predecessor can always tell it has been superseded —
    /// which `isHandsFreeMode`, shared by every loop that ever ran, cannot.
    @ObservationIgnored private var handsFreeLoop: UUID?

    /// Tests only: stand in for the recogniser calls the voice loops make —
    /// the wake listen (given the wake word), and the command capture both
    /// the hands-free and the mic loop run — so a test can drive whole turns
    /// without a recogniser or the speech and microphone prompts a real one
    /// raises. A wake stand-in reports a detection the way the recogniser
    /// does: it sets the speech service's `listeningMode` to
    /// `.wakeWordDetected` before returning. Always nil in the app.
    @ObservationIgnored var wakeListenForTesting: (@MainActor (String) async throws -> Void)?
    @ObservationIgnored var commandListenForTesting: (@MainActor () async throws -> String)?

    /// Tests only: stands in for the wait for a glasses photo — Capture & Ask's
    /// and the voice turns' (`voiceTurnPhoto`) — so a test can hold that wait
    /// open, and change what happens during it, without a streaming camera.
    /// Always nil in the app.
    @ObservationIgnored var capturePhotoForTesting: (@MainActor () async -> Data?)?

    /// Simulate a connection failure before the transport accepts a request.
    @ObservationIgnored var beforeChatSendForTesting: (@MainActor () throws -> Void)?

    init(
        openClawService: OpenClawService,
        speechService: SpeechRecognitionService,
        ttsService: TextToSpeechService,
        glassesManager: GlassesConnectionManager,
        displayService: GlassesDisplayService,
        deviceActions: DeviceActionsService,
        settings: AppSettings,
        historyURL: URL? = nil,
        history: ConversationHistory = ConversationHistory()
    ) {
        self.openClawService = openClawService
        self.speechService = speechService
        self.ttsService = ttsService
        self.glassesManager = glassesManager
        self.displayService = displayService
        self.deviceActions = deviceActions
        self.settings = settings
        self.historyURL = historyURL ?? Self.messagesFileURL

        self.history = history
        restoreHistory()

        // A rename the speech service adopted into a wake loop that is already
        // listening, once the name has settled. The status line is written
        // once, at the top of the turn, so it went on naming the OLD word
        // while the matcher listened for the new one. The service calls this
        // only while the loop is in `.passiveListening`, which is when this
        // line is the "Say …" prompt. Last in init: it captures self.
        speechService.onWakeWordRenamed = { [weak self] name in
            self?.statusMessage = "Say \"\(name)\"..."
        }
    }

    /// Do not record an unsent question for later replay or start a
    /// capture for a configured gateway awaiting the user's decision.
    private func sharingIsReady() -> Bool {
        retryHistoryRead()
        guard !historyUnavailable else { return false }
        guard settings.sharingNeedsReview else { return true }
        currentError = .unknown(AppSettings.reviewSharingNotice)
        return false
    }

    // MARK: - Manual Text Input

    func sendTextMessage(_ text: String) async {
        guard sharingIsReady() else { return }
        // Gate BEFORE appending, because `getResponse` drops a re-entrant turn
        // silently: appending first persisted a question that was never
        // answered, showed it in the transcript as if it had been sent, and
        // then replayed it to the gateway as context on every later turn. The
        // view's `canSend` check is read synchronously in the button handler
        // while this runs in a spawned Task, and the voice loop can claim
        // `isProcessing` in the gap.
        guard !isProcessing else {
            statusMessage = "Busy — ask again in a moment"
            return
        }
        let userMessage = ChatMessage(role: .user, content: text, gatewaySessionID: settings.gatewaySessionID)
        messages.append(userMessage)
        playHaptic(.light) // Message sent
        await getResponse()
    }

    // MARK: - Voice Conversation Loop

    func startVoiceConversation() {
        guard sharingIsReady() else { return }
        guard !isConversationActive else { return }
        isConversationActive = true

        conversationTask = Task {
            while isConversationActive && !Task.isCancelled {
                await performOneVoiceTurn()
            }
        }
    }

    /// The mic button's stop: end the loop, and send what was being said.
    func stopVoiceConversation() {
        // Grab any in-progress transcript before stopping
        let pendingTranscript = speechService.currentTranscript
            .trimmingCharacters(in: .whitespaces)

        endVoiceLoop()

        // If there was speech in progress, send it as a message
        if !pendingTranscript.isEmpty {
            let session = settings.gatewaySessionID
            Task {
                guard session == settings.gatewaySessionID else { return }
                await sendTextMessage(pendingTranscript)
            }
        }
    }

    /// The teardown half of `stopVoiceConversation`, without the hand-off of
    /// the transcript in progress.
    ///
    /// The hand-off is right for the one caller it was written for — the user
    /// tapping the mic mid-sentence. The failure breakers called the same
    /// function, and there the transcript is not something being said: it is
    /// the question that just failed, or the partial of a capture that threw,
    /// and it went straight back to the gateway as a new message on the heels
    /// of "too many errors".
    private func endVoiceLoop() {
        isConversationActive = false
        conversationTask?.cancel()
        conversationTask = nil
        speechService.stopListening()
        ttsService.stopSpeaking()
        isSpeaking = false
        statusMessage = "Ready"
    }

    /// Tear down whichever voice loop is running after too many failed turns.
    ///
    /// `isConversationActive` is raised by BOTH loops, and `getResponse`'s
    /// breaker only ever called the mic loop's stop. In hands-free that left
    /// `isHandsFreeMode` set — so Settings said Hands-Free was on, nothing was
    /// listening, and `startHandsFreeConversation`'s own guard refused every
    /// restart (the foreground, the chat screen, the toggle's onChange) until
    /// relaunch. The shared counter makes it reachable: two audio hiccups at
    /// the wake word and one unreachable gateway are three.
    private func stopActiveVoiceLoop() {
        if isHandsFreeMode {
            stopHandsFreeConversation()
        } else {
            endVoiceLoop()
        }
    }

    // MARK: - Hands-Free Voice (Wake Word)

    func startHandsFreeConversation() {
        guard sharingIsReady() else { return }
        guard !isHandsFreeMode else { return }
        // One owner of the microphone. Switching Hands-Free on while the mic
        // loop was running overwrote `conversationTask` without cancelling it,
        // and the orphaned loop — still kept alive by `isConversationActive`,
        // which both loops raise — went on capturing against the same
        // recogniser as the wake word.
        if isConversationActive {
            endVoiceLoop()
        }
        isHandsFreeMode = true
        isConversationActive = true
        consecutiveErrors = 0

        // This loop's own identity. A torn-down loop stays parked in the
        // recogniser until its cancellation comes back, and by then a
        // successor — backgrounding and foregrounding in quick succession is
        // enough — may have set `isHandsFreeMode` again.
        let loop = UUID()
        handsFreeLoop = loop
        conversationTask = Task {
            while handsFreeLoop == loop && isHandsFreeMode && !Task.isCancelled {
                await performOneHandsFreeTurn(loop: loop)
            }
        }
    }

    /// Whether `listenForWakeWord` returning normally means the wake word was
    /// HEARD.
    ///
    /// It also returns normally when its loop ends without one: the task was
    /// cancelled, or `listeningMode` was moved off `.passiveListening` — which
    /// is exactly what a teardown's `stopPassiveListening` does, its recogniser
    /// cancel coming back as the ordinary end of a session. The turn read
    /// every normal return as a detection, guarded only by the shared flag, so
    /// a loop torn down and replaced ran a full wake turn nobody asked for: the
    /// chime, then a capture of whatever was said next near the phone, sent to
    /// the gateway — alongside the successor that owned the microphone.
    ///
    /// The detection branch sets `.wakeWordDetected` immediately before its
    /// return, and nothing suspends between that return and this check, so
    /// the mode is the recogniser's own verdict. `loopIsCurrent` and
    /// `isCancelled` keep a superseded loop from acting even on a real one:
    /// the wake belongs to the loop that is listening now. A pattern match,
    /// not `==`, so it stays callable off the main actor.
    nonisolated static func wakeListenEndedInDetection(
        loopIsCurrent: Bool, isCancelled: Bool, listeningMode: ListeningMode
    ) -> Bool {
        guard loopIsCurrent, !isCancelled else { return false }
        if case .wakeWordDetected = listeningMode { return true }
        return false
    }

    /// Fully stop hands-free and turn off the setting (user-initiated or error).
    func stopHandsFreeConversation() {
        settings.handsFreeModeEnabled = false
        tearDownHandsFree()
    }

    /// Pause hands-free without changing the setting (for backgrounding).
    func pauseHandsFreeConversation() {
        tearDownHandsFree()
    }

    private func tearDownHandsFree() {
        isHandsFreeMode = false
        isConversationActive = false
        // Before the cancel, so the old loop is already not-current by the
        // time anything it is parked in can resume it.
        handsFreeLoop = nil
        conversationTask?.cancel()
        conversationTask = nil
        speechService.stopPassiveListening()
        speechService.stopListening()
        ttsService.stopSpeaking()
        isSpeaking = false
        statusMessage = "Ready"
    }

    private func performOneHandsFreeTurn(loop: UUID) async {
        let listeningSession = settings.gatewaySessionID
        // NOTE: the banner is NOT cleared here.
        //
        // It used to be, at the top of every turn — and a failed turn returns
        // straight back into the loop, so that gave every hands-free failure a
        // lifetime of one sleep at most. A gateway that could not be reached
        // was on screen for no time at all: the turn ended, the loop came
        // round, the banner went. It is cleared below instead, once a wake
        // word proves the microphone works and the user is talking to us
        // again.

        // Phase 1: Passive listening for wake word
        statusMessage = "Say \"\(wakeWordName)\"..."
        do {
            if let listen = wakeListenForTesting {
                try await listen(wakeWordName)
            } else {
                try await speechService.listenForWakeWord(wakeWordName)
            }
        } catch {
            // A loop that was torn down or replaced while it listened reports
            // nothing: its failure belongs to a listen nobody is waiting on,
            // and the errors a teardown provokes are not faults.
            guard handsFreeLoop == loop, !Task.isCancelled else { return }
            if error is CancellationError {
                try? await Task.sleep(for: .milliseconds(300))
                return
            }
            // The microphone or speech recognition is denied. Nothing on this
            // side of iOS Settings can change that, so retrying is not
            // recovery: this fell to the non-audio branch below, which counts
            // nothing, and the loop asked again every two seconds for as long
            // as the app was in front — the status line back at "Say …" on
            // every pass and Hands-Free still showing on. Stopped instead, and
            // said once. Ahead of the audio branch on purpose: the listen
            // throws this before it resets `audioRouteDidChange`, and a stale
            // flag would count it as an audio error and end hands-free five
            // throws later under "too many errors" — the wrong fix named.
            if Self.wakeListenFailureIsPermanent(error) {
                stopForDeniedSpeechAccess()
                return
            }
            // Audio errors after route changes are transient — just retry the turn
            if speechService.audioRouteDidChange || isAudioEngineError(error) {
                consecutiveErrors += 1
                if consecutiveErrors >= 5 {
                    stopHandsFreeConversation()
                    currentError = .tooManyErrors
                    return
                }
                try? await Task.sleep(for: .seconds(1))
                return
            }
            let appError = AppError.from(error)
            currentError = appError
            try? await Task.sleep(for: .seconds(2))
            return
        }

        // A normal return is a detection only when the recogniser says so and
        // this loop still owns the wake word — see `wakeListenEndedInDetection`.
        guard isHandsFreeMode, Self.wakeListenEndedInDetection(
            loopIsCurrent: handsFreeLoop == loop,
            isCancelled: Task.isCancelled,
            listeningMode: speechService.listeningMode
        ) else {
            // A loop that is still current and simply lost the recogniser goes
            // round again — after a short pause, so a listen that keeps ending
            // at once cannot spin. A superseded or cancelled loop just leaves.
            if handsFreeLoop == loop, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(300))
            }
            return
        }
        // Proof the mic works and the user is talking to us again — the moment
        // a banner from an earlier turn has actually earned its dismissal.
        currentError = nil

        // Phase 2: Confirmation feedback
        await playWakeWordConfirmation()

        // The chime is a suspension. A teardown inside it must not be followed
        // by `startListening`, which would open the microphone for a loop that
        // no longer exists — in the user's pocket, if the teardown was the app
        // going to the background.
        guard isHandsFreeMode, handsFreeLoop == loop, !Task.isCancelled else { return }

        // Phase 3: Active listening for the command
        statusMessage = "Listening..."
        speechService.stopPhrases = Self.stopPhrases
        do {
            let transcript: String
            if let capture = commandListenForTesting {
                transcript = try await capture()
            } else {
                transcript = try await speechService.startListening()
            }
            // `startListening` answers recognizer error 216 (cancelled) with the
            // transcript so far, as a SUCCESS — that is what lets the mic
            // button's stop keep what was said. A hands-free teardown (pause,
            // backgrounding, the toggle) produces the same 216, so without this
            // the leftover fragment was sent as a command after the loop had
            // already stopped. The mic loop has had this guard; this one had
            // none.
            guard isHandsFreeMode, handsFreeLoop == loop, !Task.isCancelled else { return }
            let cleaned = stripTriggerWords(transcript)
            guard !cleaned.isEmpty else {
                statusMessage = "No command detected"
                try? await Task.sleep(for: .milliseconds(500))
                return
            }

            // Reserve before requesting this turn's fresh photo.
            guard !isProcessing else {
                statusMessage = "Busy — ask again in a moment"
                try? await Task.sleep(for: .seconds(1))
                return
            }

            isProcessing = true
            defer { isProcessing = false }
            guard listeningSession == settings.gatewaySessionID, sharingIsReady() else {
                stopActiveVoiceLoop()
                return
            }
            let session = settings.gatewaySessionID
            let photo = await voiceTurnPhoto()
            guard settings.gatewaySessionID == session else { statusMessage = "Ready"; return }

            // Checked again after the photo wait, which is a suspension: a
            // teardown inside it would otherwise still send the command.
            guard isHandsFreeMode, handsFreeLoop == loop, !Task.isCancelled else { return }
            let userMessage = ChatMessage(
                role: .user,
                content: cleaned,
                imageData: photo?.image,
                gatewaySessionID: session
            )
            messages.append(userMessage)

            await getResponse(
                turnAlreadyReserved: true,
                attachment: photo.map { .voicePhoto(messageID: userMessage.id, grant: $0.grant) } ?? .none
            )
            consecutiveErrors = 0

            // Wait for TTS to finish before going back to passive listening
            // (prevents self-triggering from bot saying its own name)

        } catch {
            // Torn down or replaced mid-capture: not this loop's to report.
            guard handsFreeLoop == loop, !Task.isCancelled else { return }
            if error is CancellationError { return }
            // Denied between the wake word and the command. The same terminal
            // failure the wake listen stops on, and for the same reason; left to
            // the counted branch below it ended hands-free three wake words
            // later under "too many errors", which names the wrong fix.
            if Self.wakeListenFailureIsPermanent(error) {
                stopForDeniedSpeechAccess()
                return
            }
            // Recognition cannot run at all (kAFAssistantErrorDomain
            // 1101/1107/203, and kLSRErrorDomain 102/201/300, the on-device
            // recognizer's own codes for the same thing — classified by
            // SpeechRecognitionService.activeErrorDisposition). REPORTED, not
            // COUNTED: the banner names the switch the user has to go and flip,
            // and counting it turns hands-free off as a PERSISTED setting three
            // wake words later — for the one failure in this area the user can
            // actually fix. `AppError.from` falls through to
            // `.unknown(localizedDescription)`, which is what puts the
            // Settings > General > Keyboard sentence on the banner verbatim.
            if Self.isDictationUnavailable(error) {
                currentError = AppError.from(error)
                statusMessage = "Ready"
                try? await Task.sleep(for: .seconds(2))
                return
            }
            // Audio errors after route changes are transient — just retry
            if speechService.audioRouteDidChange || isAudioEngineError(error) {
                try? await Task.sleep(for: .seconds(1))
                return
            }
            let appError = AppError.from(error)
            currentError = appError
            statusMessage = "Ready"
            consecutiveErrors += 1

            if consecutiveErrors >= 3 {
                stopHandsFreeConversation()
                currentError = .tooManyErrors
            } else {
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Whether a listen failed in a way no retry can cure: the microphone or
    /// speech recognition is denied (or restricted). Everything else the loops
    /// see — a route change, a recogniser hiccup — clears by itself and is
    /// retried as before.
    nonisolated static func wakeListenFailureIsPermanent(_ error: Error) -> Bool {
        if case SpeechError.notAuthorized = error { return true }
        return false
    }

    /// Hands-free cannot hear anything until the user changes iOS Settings.
    /// Turned off as a SETTING, not paused: a paused loop is restarted by
    /// every foreground and every visit to the chat screen, and the toggle
    /// would go on claiming a loop that cannot run. The banner names the
    /// switch to flip; once access is granted the user turns Hands-Free back
    /// on, which is the same thing the three-strike cutoff asks of them.
    private func stopForDeniedSpeechAccess() {
        stopHandsFreeConversation()
        currentError = .speechNotAuthorized
    }

    /// Returns true if the error is a CoreAudio/AVFAudio engine error (transient after route changes).
    private func isAudioEngineError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == "com.apple.coreaudio.avfaudio"
            || nsError.domain == "NSOSStatusErrorDomain"
    }

    private func playWakeWordConfirmation() async {
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.impactOccurred()
        AudioServicesPlaySystemSound(1113) // Short tock sound
        try? await Task.sleep(for: .milliseconds(300))
    }

    private static let stopPhrases: [String] = [
        "send chat", "transcript complete", "chat complete", "end chat", "end message", "message complete", "stop chat", "stop message"
    ]

    private func stripTriggerWords(_ transcript: String) -> String {
        // The SAME name the wake matcher was armed with — a prefix stripper
        // looking for a different one leaves the spoken name in the command.
        Self.stripTriggerWords(transcript, botName: wakeWordName)
    }

    /// The instance method reads one thing off `settings`, so the transform
    /// itself is pure — taken as a static it can be pinned by a test, which the
    /// instance version could not be.
    static func stripTriggerWords(_ transcript: String, botName: String) -> String {
        var cleaned = transcript

        // Strip wake word from the beginning (e.g., "Nova, what time is it" → "what time is it")
        if let range = cleaned.range(
            of: "^\\s*\(NSRegularExpression.escapedPattern(for: botName))[,.:!?]?\\s*",
            options: [.regularExpression, .caseInsensitive]
        ) {
            cleaned = String(cleaned[range.upperBound...])
        }

        // Strip stop phrases from the end.
        //
        // The tail the suffix test is measured against. `startListening` sets
        // `request.addsPunctuation = true` and the phrases below carry none, so
        // "…send chat." never matched and the control phrase was sent to the
        // gateway inside the message. Sliced from THIS string, the same one
        // the match is measured on — measuring the offset on a trimmed string
        // and cutting it out of an untrimmed one left a stop-phrase remnant
        // ("…send") in the command whenever the transcript had a trailing
        // space.
        //
        // TRAILING only, and `cleaned` is replaced only inside the matched
        // branch. `trimmingCharacters` cuts both ends, and this string is what
        // the branch assigns back — so a two-sided trim would silently eat the
        // leading punctuation of the user's own dictated text (`addsPunctuation`
        // is on, and the wake-word regex above can leave a mark of its own)
        // every time a stop phrase came off. Assigning it back unconditionally
        // would eat the user's own "?" off every ordinary command.
        let trimmable = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        var tail = Substring(cleaned)
        while let last = tail.last, last.unicodeScalars.allSatisfy({ trimmable.contains($0) }) {
            tail = tail.dropLast()
        }
        // Whole words only, by the same rule the capture's own finish uses, so
        // the two cannot disagree: a bare `hasSuffix` found "end message"
        // inside "Send message" and cut the command down to "S". See
        // `SpeechRecognitionService.stopPhrase(endingTail:stopPhrases:)`.
        if let phrase = SpeechRecognitionService.stopPhrase(endingTail: tail, stopPhrases: Self.stopPhrases) {
            let endIndex = tail.index(tail.endIndex, offsetBy: -phrase.count)
            cleaned = String(tail[..<endIndex])
        }

        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether `error` is the recognizer saying it cannot run AT ALL, rather
    /// than a capture that failed.
    ///
    /// Raised by `SpeechRecognitionService` for kAFAssistantErrorDomain
    /// 1101/1107/203 (kLSRErrorDomain 102/201/300 from the on-device
    /// recognizer) and by nothing else, so the phase-3 catch can report it
    /// without scoring it. Deliberately NOT a test on the raw NSError: the
    /// service is where the codes are classified, and a second copy of the
    /// list here would be one to drift.
    nonisolated static func isDictationUnavailable(_ error: Error) -> Bool {
        if case DictationError.unavailable = error { return true }
        return false
    }

    /// The assistant's name as the voice path must use it: never blank.
    ///
    /// The root fix landed where the blank was stored: `AppSettings.botName` is
    /// now computed over `botNameRaw` and resolves "" or "   " to "Nova", so
    /// in production this accessor is a pass-through. It stays because the
    /// three sites it feeds — the `Say "..."` status line, the matcher, and the
    /// prefix stripper — must agree on ONE name, and a blank needle arms a
    /// matcher that can never fire (see
    /// `SpeechRecognitionService.effectiveWakeWord`) with no error anywhere:
    /// the wake word simply stops working, across relaunches. A direct caller
    /// passing a raw name is still answered here.
    private var wakeWordName: String {
        SpeechRecognitionService.effectiveWakeWord(settings.botName)
    }

    // MARK: - Photo + Voice

    func captureAndAsk() async {
        guard sharingIsReady() else { return }
        // Same gate as the Send path: this appended AND persisted the question
        // before `getResponse`'s re-entrancy guard silently dropped it, so a
        // capture during a hands-free turn left a photo question in the
        // transcript that was never answered and was replayed as context
        // forever. Reserve the turn before the photo wait so other input
        // cannot claim it while a fresh frame is arriving.
        guard !Task.isCancelled else { return }
        guard !isProcessing else {
            statusMessage = "Busy — ask again in a moment"
            return
        }

        isProcessing = true
        statusMessage = "Capturing..."
        defer { isProcessing = false }

        let session = settings.gatewaySessionID
        let photo: Data?
        if let request = capturePhotoForTesting {
            photo = await request()
        } else {
            photo = await requestFreshPhoto(timeout: Self.capturePhotoTimeout)
        }

        guard !Task.isCancelled, settings.gatewaySessionID == session else { statusMessage = "Ready"; return }

        // No frame, no turn. The question here is the fixed "What do you
        // see?", which means nothing without the picture — unlike the voice
        // paths, where the words are the user's own and still worth answering
        // without one. It used to be sent anyway after a flat half-second
        // wait, well inside the time a glasses JPEG takes to arrive: the model,
        // handed no image, said it could see nothing or described the scene
        // from earlier turns. Said on the banner instead — the button is on
        // this screen, under the user's thumb — and nothing is written to the
        // transcript, because nothing was asked.
        guard let photo else {
            currentError = .unknown(Self.captureFailedNotice)
            statusMessage = "Ready"
            return
        }
        let userMessage = ChatMessage(
            role: .user,
            content: "What do you see?",
            imageData: photo,
            gatewaySessionID: session
        )
        messages.append(userMessage)

        await getResponse(turnAlreadyReserved: true, attachment: .manualPhoto(messageID: userMessage.id))
    }

    /// Said when Capture & Ask comes back without a photo. Also the key
    /// `ErrorBanner.errorIsRetryable` uses to keep its Retry pill off this
    /// banner: Retry re-sends the chat history, which is not what failed here.
    static let captureFailedNotice =
        "Couldn't get a photo from the glasses. Check that the camera stream is running on the Glasses tab, then try again."

    /// How long Capture & Ask waits for the glasses to deliver its photo — the
    /// glasses' own transfer budget. The user pressed a button and is
    /// watching; a JPEG still arriving at three seconds is better waited for
    /// than reported as a failure.
    static let capturePhotoTimeout: Duration = .seconds(4)

    /// Preview and question shutters share the camera's single request slot.
    private func requestFreshPhoto(timeout: Duration) async -> Data? {
        guard glassesManager.isStreaming else { return nil }
        return await glassesManager.requestFreshPhoto(timeout: timeout)
    }

    /// How long a voice turn waits for its own photo. Shorter than Capture &
    /// Ask's: the words are the question here, and still worth answering
    /// without a picture.
    static let voicePhotoTimeout: Duration = .seconds(3)

    /// The photo a spoken turn carries: this turn's own frame while the
    /// glasses stream, or none.
    ///
    /// Recheck the grant after waiting, including an off/on change while
    /// the shutter was in flight.
    private func voiceTurnPhoto() async -> (image: Data, grant: UUID)? {
        guard let grant = settings.voicePhotoGrant else { return nil }
        let image: Data?
        if let request = capturePhotoForTesting {
            image = await request()
        } else {
            image = await requestFreshPhoto(timeout: Self.voicePhotoTimeout)
        }
        guard let image, settings.voicePhotoGrant == grant else { return nil }
        return (image, grant)
    }

    private var initialMessages: [ChatMessage] {
        [ChatMessage(role: .system, content: settings.fullSystemPrompt)]
    }

    private func restoreHistory() {
        switch history.load(historyURL) {
        case .available(let rows):
            messages = rows.isEmpty ? initialMessages : rows
            historyNotice = nil
        case .recovered:
            messages = initialMessages
            historyNotice = "The chat file was damaged. A recovery copy was kept on this phone. Clear Chat also removes that copy."
        case .unavailable:
            historyUnavailable = true
            historyNotice = "Chat history is unavailable. Unlock this phone and try again. Chat is paused to protect your history."
            return
        }
        historyUnavailable = false
    }

    func retryHistoryRead() {
        if historyUnavailable { restoreHistory() }
    }

    func clearConversation() {
        guard !isProcessing, !historyUnavailable else { return }
        do {
            try history.clear(historyURL)
            messages = initialMessages
            historyNotice = nil
            currentError = nil
        } catch {
            historyNotice = "Clear Chat failed. Your chat or its recovery copy may still be on this phone. Try Clear Chat again."
        }
    }

    func deleteMessage(_ message: ChatMessage) {
        guard !isProcessing, !historyUnavailable else { return }
        let original = messages
        messages.removeAll { $0.id == message.id }
        if !saveMessages() { messages = original }
    }

    // MARK: - Private

    private func performOneVoiceTurn() async {
        let listeningSession = settings.gatewaySessionID
        statusMessage = "Listening..."
        playHaptic(.light)
        do {
            let transcript: String
            if let capture = commandListenForTesting {
                transcript = try await capture()
            } else {
                transcript = try await speechService.startListening()
            }
            // stopVoiceConversation() takes ownership of the in-flight
            // transcript and submits it itself — but its stopListening() calls
            // endAudio(), which makes the recognizer FINALIZE and resume this
            // continuation *successfully* with the same text. Without this
            // guard the turn carried on and submitted it a second time,
            // executing any device action twice.
            guard isConversationActive, !Task.isCancelled else { return }
            guard !transcript.isEmpty else {
                // Nothing was said. A capture now ends on its own after a spell
                // of silence — the speech service's nothing-heard deadline —
                // where it used to hang, or fail and be counted. Going round
                // again would reopen the microphone, with a haptic, every few
                // seconds for as long as nobody spoke, the phone in a pocket
                // included. Silence ends the conversation; the mic button
                // starts another.
                endVoiceLoop()
                statusMessage = "No speech detected"
                return
            }

            playHaptic(.medium) // Message captured

            // Reserve before the fresh-photo wait; a competing turn keeps
            // ownership of its own photo mailbox.
            guard !isProcessing else {
                statusMessage = "Busy — ask again in a moment"
                try? await Task.sleep(for: .seconds(1))
                return
            }

            isProcessing = true
            defer { isProcessing = false }
            guard listeningSession == settings.gatewaySessionID, sharingIsReady() else {
                stopActiveVoiceLoop()
                return
            }
            let session = settings.gatewaySessionID
            let photo = await voiceTurnPhoto()
            guard settings.gatewaySessionID == session else { statusMessage = "Ready"; return }
            guard isConversationActive, !Task.isCancelled else { return }

            let userMessage = ChatMessage(
                role: .user,
                content: transcript,
                imageData: photo?.image,
                gatewaySessionID: session
            )
            messages.append(userMessage)

            await getResponse(
                turnAlreadyReserved: true,
                attachment: photo.map { .voicePhoto(messageID: userMessage.id, grant: $0.grant) } ?? .none
            )

        } catch {
            // Stopped under us — the mic tapped off — is not a failure.
            guard isConversationActive, !Task.isCancelled else { return }
            // Denied access, or dictation switched off: every capture will fail
            // the same way until the user changes a setting. Counting them
            // replaced the banner that names that setting with "too many
            // errors… check your connection" three captures later. The loop
            // stops now, under the reason.
            if Self.wakeListenFailureIsPermanent(error) || Self.isDictationUnavailable(error) {
                endVoiceLoop()
                currentError = AppError.from(error)
                return
            }
            let appError = AppError.from(error)
            currentError = appError
            statusMessage = "Ready"
            consecutiveErrors += 1

            if consecutiveErrors >= 3 {
                // Not `stopVoiceConversation()`: that hands the transcript in
                // progress to `sendTextMessage`, and here it is the partial of
                // the capture that just failed. See `endVoiceLoop`.
                endVoiceLoop()
                currentError = .tooManyErrors
            } else {
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func dismissError() {
        currentError = nil
    }

    var retryNeedsConfirmation: UUID? {
        guard ConversationView.retryWouldReaskLastTurn(messages),
              let question = messages.last(where: { $0.role == .user }) else { return nil }
        if question.delivery == .notSent, messages.last?.content != Self.cancelledTurnNotice { return nil }
        return question.id
    }

    func retryLastMessage(confirmedID: UUID? = nil) async {
        guard sharingIsReady() else { return }
        // Refuse BEFORE touching the transcript. `getResponse` drops a
        // re-entrant turn silently, so a retry tapped while another turn was
        // already in flight deleted the record of the failure and was then
        // dropped on the floor: no retry ran, and nothing was left to show there
        // had ever been anything to retry. Both Retry affordances — the banner
        // button and the per-message context menu — are reachable while a
        // hands-free turn is running.
        guard !isProcessing else {
            statusMessage = "Busy — ask again in a moment"
            return
        }
        // A photo needs a new capture. A device reading was authorized for
        // one follow-up and cannot be requested again by replaying history.
        guard ConversationView.retryWouldReaskLastTurn(messages),
              retryNeedsConfirmation == confirmedID else { return }
        if let previous = messages.last(where: { $0.role == .user }),
           previous.gatewaySessionID != settings.gatewaySessionID {
            currentError = .unknown("The gateway changed. Ask a new question to start a fresh conversation.")
            return
        }
        // Drop the failure notice so the request ends on the user's question
        // rather than on an assistant turn, which reads as something to continue
        // rather than something to answer. Histories written before failures
        // were recorded as assistant messages still carry the older `.system`
        // "Error:" shape, so both are recognised.
        if messages.last?.isLocalFailure == true { messages.removeLast() }
        guard messages.last?.role == .user else { return }
        if confirmedID != nil { markQuestion(.uncertain) }
        await getResponse()
    }

    private func ensureConnected() async -> Bool {
        if openClawService.isConnected { return true }
        statusMessage = "Reconnecting..."
        await openClawService.checkConnection()
        return openClawService.isConnected
    }

    private func refreshSystemPrompt() {
        let currentPrompt = settings.fullSystemPrompt
        let personaRows = messages.indices.filter {
            messages[$0].role == .system && !messages[$0].content.hasPrefix("Error:")
        }
        if personaRows.count == 1, let index = personaRows.first,
           messages[index].content == currentPrompt { return }
        messages.removeAll { $0.role == .system && !$0.content.hasPrefix("Error:") }
        messages.insert(ChatMessage(role: .system, content: currentPrompt), at: 0)
        saveMessages()
    }

    static let blockedActionNotice = "No device actions ran. Check Automatic device actions in Settings › Assistant."

    /// A model can emit tags even without receiving the action instructions.
    /// Suppress the model's success claim as well as the unapproved actions.
    func permittedReply(_ text: String, grant: UUID?) -> (String, [DeviceAction]) {
        let reply = deviceActions.parseActions(from: text)
        guard !reply.1.isEmpty else { return reply }
        guard let grant, grant == settings.deviceActionGrant else { return (Self.blockedActionNotice, []) }
        // The model cannot report an action as completed before the user
        // has even reviewed it. Speak and record the actual iOS outcome.
        if reply.1.contains(where: \.needsReview) {
            return ("The model requested a device action.", reply.1)
        }
        return reply
    }

    /// A permission prompt or a lookup may suspend. Stop the batch if
    /// permission changed and never forward results under another approval.
    func runActions(
        _ actions: [DeviceAction], grant: UUID,
        execute: @MainActor (DeviceAction) async -> String?
    ) async -> [String]? {
        var results: [String] = []
        for action in actions {
            guard !Task.isCancelled, settings.deviceActionGrant == grant else { return nil }
            guard let result = await execute(action) else { return nil }
            results.append(result)
        }
        guard !Task.isCancelled, settings.deviceActionGrant == grant else { return nil }
        return results
    }

    func runReviewedActions(_ actions: [DeviceAction], grant: UUID, session: UUID) async -> [String]? {
        // A later prompt, lookup or handoff can outlive an earlier read's
        // approval. Recheck the whole set before releasing any private data.
        var readGrants: [DeviceActionAuthorization] = []
        let results = await runActions(actions, grant: grant) { action in
            guard readGrants.allSatisfy({ $0() }) else { return nil }
            return await deviceActions.review.run(
                action, settings: settings, session: session, grant: grant
            ) { reviewed, authorized in
                if reviewed.isPrivateRead { readGrants.append(authorized) }
                return await deviceActions.executeAction(reviewed, authorized: authorized)
            }
        }
        guard readGrants.allSatisfy({ $0() }) else { return nil }
        return results
    }

    private func getResponse(
        turnAlreadyReserved: Bool = false, attachment: OpenClawService.Attachment = .none
    ) async {
        // Re-entrancy guard: without it a second turn could start while one was
        // in flight, and both would append in completion order — an ordering
        // corruption that is then persisted and replayed as context forever.
        guard turnAlreadyReserved || !isProcessing else { return }
        isProcessing = true
        statusMessage = "Thinking..."
        currentError = nil
        // Cleared by defer, not by hand: the success path returns only after
        // device actions, the follow-up request and speech, any of which can
        // exit early or throw.
        defer { isProcessing = false }

        guard let turn = messages.last, turn.role == .user else { return }
        let session = settings.gatewaySessionID
        // A failed resend cannot prove that the original attempt was safe.
        let alreadyUncertain = turn.delivery == .uncertain
        markQuestion(.uncertain)
        guard saveMessages() else {
            // Never dispatch with an older, retryable state still on disk.
            markQuestion(alreadyUncertain ? .uncertain : .notSent)
            currentError = .unknown("Question not sent. Check storage and try again.")
            statusMessage = "Ready"
            return
        }
        refreshSystemPrompt()

        // Auto-reconnect if WebSocket dropped
        guard await ensureConnected() else {
            // Torn down while reconnecting: not an outage. See the declaration.
            if Task.isCancelled { abandonCancelledTurn(mayHaveReachedGateway: alreadyUncertain); return }
            // What the dial actually found, where it found something the user
            // can act on — see `chatConnectFailure`. Still retryable when it
            // is an outage: nothing was sent.
            let failure = Self.chatConnectFailure(
                given: openClawService.connectionState,
                gatewayAddress: settings.gatewayAddress
            )
            markQuestion(alreadyUncertain ? .uncertain : .notSent)
            currentError = failure
            statusMessage = "Ready"
            // Recorded as an ASSISTANT message rather than a `.system` one. The
            // transcript filters `.system` out, so the old "Error: …" row was
            // written, persisted, sent to nobody and shown to no one: a turn
            // that failed looked exactly like a turn that was never answered.
            // The banner is transient and dismissible, and once it is gone the
            // user's question sits there alone with nothing to say what became
            // of it — including after a relaunch. The ⚠️ prefix is what
            // `retryLastMessage` keys off to strip this again before resending.
            let errorMessage = ChatMessage(
                role: .assistant,
                content: "⚠️ \(failure.userMessage)"
            )
            messages.append(errorMessage)
            saveMessages()
            consecutiveErrors += 1
            if isConversationActive && consecutiveErrors >= 3 {
                stopActiveVoiceLoop()
                currentError = .tooManyErrors
            }
            return
        }

        var lastError: Error?
        for attempt in 0...Self.maxRetries {
            if attempt > 0 {
                statusMessage = "Retrying (\(attempt)/\(Self.maxRetries))..."
                try? await Task.sleep(for: .seconds(Double(attempt)))
            }
            let attemptStart = Date()

            do {
                refreshSystemPrompt()
                try Task.checkCancellation()
                guard settings.gatewaySessionID == session else { throw CancellationError() }
                let actionGrant = settings.deviceActionGrant
                guard messages.last?.id == turn.id else { throw CancellationError() }
                // Keep the on-disk and live rows excluded until we get a reply.
                var outgoing = messages
                outgoing[outgoing.count - 1].delivery = nil
                try beforeChatSendForTesting?()
                let responseText = try await openClawService.sendMessage(
                    messages: outgoing, attachment: attachment
                )
                try Task.checkCancellation()
                guard settings.gatewaySessionID == session else { throw CancellationError() }
                markQuestion(nil)
                let (cleanedText, actions) = permittedReply(responseText, grant: actionGrant)

                // A reply with no words and no actions rendered as an empty
                // bubble, spoke nothing, and went back to "Ready" — which is
                // indistinguishable from the app ignoring you. Say what
                // happened instead. Not a ⚠️ row, so Retry is not offered: the
                // gateway did run the turn, and may have acted inside it.
                if cleanedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && actions.isEmpty {
                    messages.append(ChatMessage(role: .assistant, content: Self.emptyReplyNotice))
                    saveMessages()
                    consecutiveErrors = 0
                    await deliver(Self.emptyReplyNotice)
                    statusMessage = "Ready"
                    return
                }

                let assistantMessage = ChatMessage(role: .assistant, content: cleanedText, gatewaySessionID: session)
                messages.append(assistantMessage)
                saveMessages()
                consecutiveErrors = 0
                // NOTE: isProcessing stays TRUE until the whole turn is done —
                // actions, the follow-up request and speech all still lie
                // ahead. Clearing here re-enabled Send mid-turn, so a second
                // turn could interleave with this one.
                playHaptic(.soft) // Response received

                // Execute any device actions
                if !actions.isEmpty, let actionGrant {
                    statusMessage = "Executing..."
                    guard let actionResults = await runReviewedActions(
                        actions, grant: actionGrant, session: session
                    ) else {
                        let notice = "Device actions stopped. Check for changes before trying again."
                        messages.append(ChatMessage(role: .assistant, content: notice))
                        saveMessages()
                        if !Task.isCancelled { await deliver(notice) }
                        statusMessage = "Ready"
                        return
                    }

                    let resultText = actionResults.joined(separator: "\n")
                    if actions.contains(where: \.needsReview) {
                        // Only approved reads go to the gateway. Keep handoff
                        // receipts and iOS refusals local even in a mixed batch.
                        var readings: [String] = []
                        var receipts: [String] = []
                        for (action, result) in zip(actions, actionResults) {
                            if !action.isPrivateRead {
                                receipts.append(result)
                            } else if DeviceActionsService.resultIsFailure(result) {
                                // Contact names can start with a failure prefix.
                                // Never persist a raw private reading as a receipt.
                                receipts.append("Could not complete the lookup. Check the request and your iOS permissions.")
                            } else {
                                readings.append(result)
                            }
                        }
                        if !readings.isEmpty {
                            let data = readings.joined(separator: "\n")
                            await finishDataTurn(resultText: data, grant: actionGrant) {
                                self.refreshSystemPrompt()
                                return try? await self.openClawService.sendMessage(
                                    messages: self.messages,
                                    attachment: .actionResult(text: data, grant: actionGrant)
                                )
                            }
                        }
                        if !receipts.isEmpty, !Task.isCancelled, settings.deviceActionGrant == actionGrant {
                            let notice = receipts.joined(separator: "\n")
                            messages.append(ChatMessage(role: .assistant, content: notice))
                            saveMessages()
                            await deliver(notice)
                        }
                    } else {
                        // For action-only commands (create event, set timer,
                        // etc.) the model's own sentence is the whole of what the
                        // user gets — and the model writes that sentence BEFORE
                        // the action runs, so it says "I've set that timer"
                        // whether or not one was set. `resultText` was then
                        // dropped on the floor here, which made every refusal in
                        // DeviceActionsService invisible AND inaudible: a denied
                        // permission, a date it couldn't read, a save that threw,
                        // all confirmed to the user as done.
                        //
                        // Only failures are added on. A successful "Created event
                        // …" would just restate what was already said, which is
                        // presumably why the result was being discarded — but
                        // that reasoning does not extend to the cases where the
                        // model's claim is false.
                        let failures = actionResults.filter {
                            DeviceActionsService.resultIsFailure($0)
                        }
                        var speakText = cleanedText.isEmpty ? resultText : cleanedText
                        if !failures.isEmpty {
                            let notice = failures.joined(separator: "\n")
                            // In the transcript as well, and permanently: spoken
                            // words are gone the moment they are said, and the
                            // bubble above this one claims the opposite.
                            messages.append(ChatMessage(
                                role: .assistant,
                                content: "⚠️ \(notice)"
                            ))
                            saveMessages()
                            // When `cleanedText` is empty, `resultText` already
                            // carries these lines verbatim.
                            if !cleanedText.isEmpty {
                                speakText = "\(cleanedText)\n\(notice)"
                            }
                        }
                        await deliver(speakText)
                    }
                } else {
                    await deliver(cleanedText)
                }

                statusMessage = "Ready"
                return

            } catch {
                // The turn was ended under us, not by the gateway. Out before
                // the retry loop goes round again: it cannot tell this from an
                // outage, and under cancellation every attempt fails in
                // microseconds — the `try? await Task.sleep` above returns at
                // once — so the exhausted path below was reached instantly.
                if Task.isCancelled || Self.isCancellation(error) {
                    abandonCancelledTurn(mayHaveReachedGateway: true)
                    return
                }
                lastError = error
                // Retries are for fast transient failures, and only for a
                // request the gateway cannot have run. See `sendFailureIsRetryable`.
                guard Self.sendFailureIsRetryable(
                    error, attemptDuration: Date().timeIntervalSince(attemptStart)
                ) else { break }
            }
        }

        // All retries exhausted
        if Task.isCancelled { abandonCancelledTurn(mayHaveReachedGateway: true); return }
        consecutiveErrors += 1

        let undelivered = !alreadyUncertain && Self.failedBeforeDelivery(lastError!)
        markQuestion(undelivered ? .notSent : .uncertain)
        let appError = undelivered ? AppError.from(lastError!) : .unknown(Self.uncertainNotice)
        currentError = appError
        statusMessage = "Ready"

        // Visible and permanent, for the reason given at the reconnect exit
        // above. `appError.userMessage` rather than `currentError`'s: the
        // consecutive-error check below can overwrite that with `.tooManyErrors`,
        // and the transcript should record what actually failed here.
        let errorMessage = ChatMessage(
            role: .assistant,
            content: "⚠️ \(appError.userMessage)"
        )
        messages.append(errorMessage)
        saveMessages()

        // If too many consecutive errors in voice mode, stop the loop
        if isConversationActive && consecutiveErrors >= 3 {
            stopActiveVoiceLoop()
            currentError = .tooManyErrors
        }
    }

    /// What a turn reports when `ensureConnected` could not bring the link up.
    ///
    /// It was the constant `.networkUnreachable` — "Check that your Mac is on
    /// and the IP is correct" — whatever the dial had found. Two findings say
    /// something else, and the banner, the ⚠️ row and a Retry pill pointed
    /// past both:
    ///
    /// - No address at all. `.gatewayNotConfigured` already says so and names
    ///   where to fix it, and is not retryable: re-sending cannot help until
    ///   an address exists. Read from Settings, not from the state's wording.
    /// - A handshake the gateway REFUSED. The Mac is on and the address is
    ///   right; the reason — a device that needs approving, with the command to
    ///   run — is the one line that says what to do, and `checkConnection`
    ///   has already written it into the state as "Handshake failed: …".
    ///
    /// Everything else is the outage the old sentence describes, and keeps it.
    static func chatConnectFailure(
        given state: OpenClawConnectionState, gatewayAddress: String
    ) -> AppError {
        if gatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .gatewayNotConfigured
        }
        if case .error(let reason) = state, reason.hasPrefix(handshakeRefusalPrefix) {
            return .unknown(reason)
        }
        return .networkUnreachable
    }

    /// How `OpenClawService.checkConnection` opens the reason it records for
    /// a refused handshake.
    static let handshakeRefusalPrefix = "Handshake failed"

    private func markQuestion(_ delivery: ChatMessage.Delivery?) {
        guard messages.last?.role == .user else { return }
        messages[messages.count - 1].delivery = delivery
    }

    /// A fast timeout, reset or HTTP error says nothing about whether
    /// the gateway already acted. Only connection setup failures qualify.
    nonisolated static func failedBeforeDelivery(_ error: Error) -> Bool {
        guard let failure = error as? URLError else { return false }
        switch failure.code {
        case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet:
            return true
        default: return false
        }
    }

    nonisolated static func sendFailureIsRetryable(_ error: Error, attemptDuration: TimeInterval) -> Bool {
        attemptDuration < longAttemptCutoff && failedBeforeDelivery(error)
    }

    nonisolated static let longAttemptCutoff: TimeInterval = 30

    /// Said, and recorded, when the gateway answers with nothing at all.
    static let emptyReplyNotice = "The gateway answered, but the reply was empty."

    /// The end of a turn whose reply fetched device data: mark the private reply,
    /// ask the gateway to put it into words, and deliver that — or the raw
    /// reading when no summary comes back. Internal, with the round trip
    /// injected, so the rule below can be driven without a gateway.
    ///
    /// A turn the user ended while the summary was in flight is the one
    /// exception to that fallback. `followUp` is a `try?`, so the cancel came
    /// back as nil — "no summary" — and the raw reading (a street address, a
    /// contact card, the day's calendar) was put on the lens and read aloud
    /// after the user had stopped the conversation. A cancelled turn is not
    /// delivered: the rule `abandonCancelledTurn` applies to the first request.
    /// The follow-up may have reached the gateway, so its record is closed with
    /// the same neutral row.
    func finishDataTurn(
        resultText: String, grant: UUID, followUp: @MainActor () async -> String?
    ) async {
        guard settings.deviceActionGrant == grant, !Task.isCancelled else { return }
        // A marker prevents Retry on a failed summary. Both the marker
        // and the summary are local only, with no gateway session ID.
        messages.append(ChatMessage(role: .actionResult, content: "Private device result"))
        saveMessages()

        let summary = await followUp()
        if Task.isCancelled || settings.deviceActionGrant != grant {
            messages.excludeCancelledFollowUp()
            messages.append(ChatMessage(role: .assistant, content: Self.cancelledTurnNotice))
            saveMessages()
            statusMessage = "Ready"
        } else if let summary {
            let (cleanFollowUp, _) = deviceActions.parseActions(from: summary)
            let followUpMessage = ChatMessage(role: .assistant, content: cleanFollowUp)
            messages.append(followUpMessage)
            saveMessages()

            await deliver(cleanFollowUp)
        } else {
            // Fallback: the raw result is the reply
            await deliver(resultText)
        }
    }

    /// The exit for a turn the USER ended — the orb tapped off, the app
    /// backgrounded — which is not a failure and must not be scored, recorded
    /// or painted as one. `getResponse` did all three: `tearDownHandsFree`
    /// cancels the task this runs in, URLSession then throws
    /// `URLError(.cancelled)`, and the exhausted path counted it, mapped it
    /// through `AppError.from` to "Can't reach the gateway server", put that on
    /// the banner and in the transcript as a ⚠️ row, and fed the
    /// too-many-errors breaker — with the gateway up the whole time.
    ///
    /// The callers appended and saved the user's row before `getResponse`, so
    /// leaving now would persist a question with nothing after it — the state
    /// the entry points say must never be written, because `buildAPIMessages`
    /// replays it to the gateway as context on every later turn and the model
    /// answers, or re-emits actions for, something the user cancelled. A turn
    /// the gateway never saw is removed as if it had not happened; one it may
    /// have accepted keeps its record, closed by a neutral row rather than the
    /// ⚠️ a failure earns. `mayHaveReachedGateway` is false only from the
    /// reconnect exit, where nothing was sent. From the send loop it is true:
    /// the request is a single non-streaming POST, so there is no way to tell a
    /// cancel that beat it out the door from one that landed mid-generation,
    /// and a record is kept rather than guessed away.
    private func abandonCancelledTurn(mayHaveReachedGateway: Bool) {
        statusMessage = "Ready"
        if messages.last?.role == .user {
            if mayHaveReachedGateway {
                messages.append(ChatMessage(role: .assistant, content: Self.cancelledTurnNotice))
            } else {
                messages.removeLast()
            }
            saveMessages()
        }
    }

    /// Whether `error` says the turn was torn down rather than that it failed.
    ///
    /// URLSession surfaces a cancelled request as `URLError(.cancelled)`, not
    /// `CancellationError` — and `AppError.from` reads any NSURLErrorDomain
    /// code as "can't reach the gateway".
    nonisolated static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        return (error as? URLError)?.code == .cancelled
    }

    // MARK: - Delivering a Reply

    /// The one place a finished reply reaches the user.
    ///
    /// Every branch of `getResponse` funnels through here — the model's answer,
    /// a summarised action result, the raw result when the summary request
    /// fails — so the lens has exactly one call site and cannot drift out of
    /// step with what is spoken.
    private func deliver(_ text: String) async {
        showOnLens(text)
        isSpeaking = true
        statusMessage = "Speaking..."
        await ttsService.speak(text)
        isSpeaking = false
    }

    /// Put the reply on the glasses lens, if there is one and the user wants it.
    ///
    /// Deliberately NOT awaited, and that is the whole point. Attaching the
    /// display capability is a device handshake that can take several seconds on
    /// the first card after the app foregrounds, and speech must not wait on it:
    /// the spoken reply has to begin exactly when it does today, whether the
    /// glasses answer quickly, slowly, or never. Nothing downstream reads the
    /// result — a lens that fails is a lens that shows nothing, and the user
    /// still hears the whole reply.
    ///
    /// Fire-and-forget means two replies can be attaching at once, so the
    /// display service decides at the last instant before claiming the lens
    /// whether its card is still the newest; an overtaken one abandons itself.
    private func showOnLens(_ text: String) {
        guard settings.showRepliesOnLens else { return }
        // A pair bound before its device handle resolved has no lens answer
        // yet, and nothing else within a foreground run asks again — so the
        // reply about to be refused is what asks. See
        // `GlassesConnectionManager.resolveDisplaySupport`.
        glassesManager.resolveDisplaySupport()
        guard displayService.isAvailable else { return }
        // The question this answers, shown small above the text. It is what
        // makes a card legible when you look up half a minute later.
        let prompt = messages.last(where: { $0.role == .user })?.content
        displayService.enqueueAnswer(text, title: prompt)
    }

    // MARK: - Haptics

    private func playHaptic(_ style: UIImpactFeedbackGenerator.FeedbackStyle) {
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.impactOccurred()
    }

    // MARK: - Persistence

    @discardableResult
    private func saveMessages() -> Bool {
        guard !historyUnavailable else { return false }
        // Keep only the last 200 messages to avoid unbounded growth — but
        // always retain the system prompt: if it falls off the window, every
        // post-relaunch gateway turn silently runs with no persona at all.
        var toSave = Array(messages.suffix(200))
        if !toSave.contains(where: { $0.role == .system && !$0.content.hasPrefix("Error:") }),
           let system = messages.first(where: { $0.role == .system && !$0.content.hasPrefix("Error:") }) {
            toSave.insert(system, at: 0)
        }
        // The LIVE array needs the same cap, not just the file. Nothing else
        // trimmed `messages` during a session, and user messages hold the
        // `imageData` that `ChatMessage.CodingKeys` deliberately never persists
        // — so every glasses photo taken since launch stayed resident, tens of
        // megabytes at a time, until a relaunch where the 200-message file
        // quietly reasserted the same cap and the excess vanished anyway.
        // Guarded so an unchanged array is not reassigned on every save.
        if messages.count > toSave.count {
            messages = toSave
        }
        do {
            let data = try JSONEncoder().encode(toSave)
            // This history can hold contact details, calendar data, locations
            // and transcripts. Encrypt it at rest and keep it out of iCloud
            // backups. `untilFirstUserAuthentication` (not `complete`): the app
            // can background-launch while locked, and `complete` would make the
            // file unreadable then — load would start empty and the next save
            // would clobber the real history.
            try data.write(to: historyURL,
                           options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            excludeFromBackup(historyURL)
            if historyNotice == Self.writeFailure { historyNotice = nil }
            return true
        } catch {
            historyNotice = Self.writeFailure
            return false
        }
    }

    private func excludeFromBackup(_ url: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try? mutableURL.setResourceValues(values)
    }

    private static let writeFailure = "Couldn’t save your chat changes. Check storage and try again."

    /// Scratch transcripts use the same decoding and recovery path as the app.
    static func loadMessages(at url: URL) -> [ChatMessage]? {
        guard case .available(let rows) = ConversationHistory().load(url), !rows.isEmpty else { return nil }
        return rows
    }
}
