import AVFoundation
import Foundation
import Speech
import Testing
@testable import ClawLens

// MARK: - Helpers

/// Bounded poll for something a main-queue observer or a `Task` will do.
/// Nothing asserts how quickly it happened; the bound only turns a regression
/// into a failure rather than a hung suite.
@MainActor
@discardableResult
private func voicePortWait(
    timeout: TimeInterval = 3, _ condition: () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline {
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

/// An interruption posted on a PRIVATE centre, never `.default`, so it cannot
/// reach the live services the test host's app built.
private func voicePortPostInterruption(
    _ type: AVAudioSession.InterruptionType, on centre: NotificationCenter
) {
    centre.post(
        name: AVAudioSession.interruptionNotification,
        object: nil,
        userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue]
    )
}

/// ElevenLabs' REST endpoint answering with six tenths of a second of
/// decodable silence, every time — enough for `AVAudioPlayer(data:)` to build a
/// player, which is all these tests need: whether it starts is the seam's
/// answer, never the host's audio hardware. No mutable static state, so it
/// cannot answer another suite's request with the wrong thing.
private nonisolated final class VoicePortSilentAudioProtocol: URLProtocol, @unchecked Sendable {
    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [VoicePortSilentAudioProtocol.self]
        config.timeoutIntervalForRequest = 2
        return URLSession(configuration: config)
    }

    /// A PCM WAV of silence.
    static func silentWAV(seconds: Double) -> Data {
        let sampleRate: UInt32 = 8000
        let frames = Int(Double(sampleRate) * seconds)
        let dataSize = UInt32(frames * 2)
        var wav = Data()
        func append(_ text: String) { wav.append(contentsOf: Array(text.utf8)) }
        func append(_ value: UInt32) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
        func append(_ value: UInt16) { withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) } }
        append("RIFF"); append(UInt32(36) + dataSize); append("WAVE")
        append("fmt "); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(sampleRate); append(sampleRate * 2); append(UInt16(2)); append(UInt16(16))
        append("data"); append(dataSize)
        wav.append(Data(count: Int(dataSize)))
        return wav
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "audio/wav"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.silentWAV(seconds: 0.6))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Set by a `Task` the test is waiting on, read by the bounded poll.
@MainActor private final class VoicePortFlag {
    var value = false
}

// MARK: - A call already in progress is not an ElevenLabs failure

/// The reply that starts during a call never sees a `.began` of its own:
/// `interruptedSinceUtteranceBegan` is reset as each utterance begins. Its
/// player could not start, which read as `.silent`, and TextToSpeechService
/// fell back to the system voice — which said the stale reply after the call.
@MainActor
@Suite(.serialized) struct ElevenLabsCallInProgressTests {

    private func cloneSettings() throws -> AppSettings {
        // Snapshot and restore synchronously on the main actor: no other test
        // can observe these temporary secret-store writes at an await boundary.
        let oldSecrets = try #require(AppSettings.keychainOverride)
        defer { AppSettings.keychainOverride = oldSecrets }
        let store = UserDefaults(suiteName: "ClawLensTests.voiceReview7.\(UUID().uuidString)")!
        let settings = AppSettings(store: store)
        settings.elevenLabsAPIKey = "sk-test"
        settings.elevenLabsVoiceID = "test-voice"
        settings.useElevenLabs = true
        return settings
    }

    private func voice(_ settings: AppSettings, centre: NotificationCenter) -> ElevenLabsService {
        ElevenLabsService(
            settings: settings,
            urlSession: VoicePortSilentAudioProtocol.session(),
            notificationCenter: centre
        )
    }

    /// The fix: a record of an interruption that began before this utterance
    /// turns a failed start into the deliberate `.stopped` a call mid-playback
    /// already gets — CancellationError, which nothing falls back from.
    @Test func aPlayerThatCannotStartDuringACallIsStoppedNotFailed() async throws {
        let centre = NotificationCenter()
        let settings = try cloneSettings()
        let service = voice(settings, centre: centre)
        service.playerStarter = { _ in false }

        // The call began before this utterance did.
        voicePortPostInterruption(.began, on: centre)
        #expect(await voicePortWait { service.interruptionBeganAt != nil })

        var verdict: (any Error)?
        do { try await service.speak("Your three o'clock is here.") } catch { verdict = error }
        #expect(verdict is CancellationError, "got \(String(describing: verdict))")
        #expect(!service.isSpeaking)
        // Still on record: only `.ended`, a player that starts, or age lowers it.
        #expect(service.interruptionBeganAt != nil)
    }

    /// The constraint: with nothing on record, a player that will not start is
    /// the ordinary playback failure it always was, and still falls back.
    @Test func withNoInterruptionAPlayerThatWillNotStartStillFails() async throws {
        let settings = try cloneSettings()
        let service = voice(settings, centre: NotificationCenter())
        service.playerStarter = { _ in false }

        var verdict: (any Error)?
        do { try await service.speak("Your three o'clock is here.") } catch { verdict = error }
        guard case .playbackFailed? = verdict as? ElevenLabsError else {
            Issue.record("expected playbackFailed, got \(String(describing: verdict))")
            return
        }
    }

    @Test func theEndOfTheInterruptionLowersTheRecord() async throws {
        let centre = NotificationCenter()
        let settings = try cloneSettings()
        let service = voice(settings, centre: centre)
        voicePortPostInterruption(.began, on: centre)
        #expect(await voicePortWait { service.interruptionBeganAt != nil })
        voicePortPostInterruption(.ended, on: centre)
        #expect(await voicePortWait { service.interruptionBeganAt == nil })
    }

    /// iOS does not promise `.ended`. A player that starts proves the session
    /// is ours again, so a later player that fails for an ordinary reason is an
    /// ordinary failure, not a call.
    @Test func aPlayerThatStartsForgetsALostEnded() async throws {
        let centre = NotificationCenter()
        let settings = try cloneSettings()
        let service = voice(settings, centre: centre)
        voicePortPostInterruption(.began, on: centre)
        #expect(await voicePortWait { service.interruptionBeganAt != nil })

        // "Starts" without touching the host's audio: no delegate callback will
        // come, so the utterance is ended by a stop once the start is seen.
        service.playerStarter = { _ in true }
        let first = Task { @MainActor in try await service.speak("The call has ended.") }
        #expect(await voicePortWait { service.isSpeaking && service.interruptionBeganAt == nil })
        service.stopSpeaking()
        _ = await first.result

        service.playerStarter = { _ in false }
        var second: (any Error)?
        do { try await service.speak("One more thing.") } catch { second = error }
        guard case .playbackFailed? = second as? ElevenLabsError else {
            Issue.record("expected playbackFailed, got \(String(describing: second))")
            return
        }
    }

    /// With the `.ended` lost and every later player failing for an ordinary
    /// reason, nothing would ever lower the record, and every reply would be
    /// dropped silently for the life of the process. A record older than its
    /// lifetime no longer excuses anything, and is dropped where it was asked.
    @Test func aStaleRecordNoLongerExcusesAPlayerThatWillNotStart() async throws {
        let centre = NotificationCenter()
        let settings = try cloneSettings()
        let service = voice(settings, centre: centre)
        service.playerStarter = { _ in false }
        voicePortPostInterruption(.began, on: centre)
        #expect(await voicePortWait { service.interruptionBeganAt != nil })
        service.interruptionRecordLifetime = 0

        var verdict: (any Error)?
        do { try await service.speak("Your three o'clock is here.") } catch { verdict = error }
        guard case .playbackFailed? = verdict as? ElevenLabsError else {
            Issue.record("expected playbackFailed, got \(String(describing: verdict))")
            return
        }
        #expect(service.interruptionBeganAt == nil)
    }

    @Test func theLifetime() {
        let now = Date()
        let lifetime = ElevenLabsService.defaultInterruptionRecordLifetime
        #expect(ElevenLabsService.interruptionRecordHolds(
            beganAt: now.addingTimeInterval(-30), now: now, lifetime: lifetime))
        #expect(!ElevenLabsService.interruptionRecordHolds(
            beganAt: now.addingTimeInterval(-(lifetime + 1)), now: now, lifetime: lifetime))
        // Longer than Siri or an alarm; bounded, so a lost `.ended` cannot
        // mute the voice for the rest of the run.
        #expect(lifetime >= 5 * 60)
        #expect(lifetime <= 30 * 60)
    }

    /// The half the user hears: through TextToSpeechService nothing falls back,
    /// so the system voice is never queued to say the reply after the call.
    @Test func throughTheVoiceNothingFallsBackToTheSystemVoice() async throws {
        let centre = NotificationCenter()
        let settings = try cloneSettings()
        let service = voice(settings, centre: centre)
        service.playerStarter = { _ in false }
        let tts = TextToSpeechService()
        tts.settings = settings
        tts.elevenLabsService = service

        voicePortPostInterruption(.began, on: centre)
        #expect(await voicePortWait { service.interruptionBeganAt != nil })

        let done = VoicePortFlag()
        let reply = Task { @MainActor in
            await tts.speak("Your three o'clock is here.")
            done.value = true
        }
        // The system voice is the only thing that raises `tts.isSpeaking`.
        await voicePortWait { done.value || tts.isSpeaking }
        #expect(!tts.isSpeaking, "the reply fell back to the system voice")
        #expect(done.value)
        // Bounded either way: a regression is stopped rather than left speaking.
        tts.stopSpeaking()
        await reply.value
        #expect(!service.isSpeaking)
    }
}

// MARK: - The on-device recognizer's own error domain

/// Both capture paths ask for on-device recognition whenever it is supported,
/// and that recognizer reports in kLSRErrorDomain.
@MainActor
struct RecognizerErrorDomainTests {

    private func lsr(_ code: Int) -> NSError { NSError(domain: "kLSRErrorDomain", code: code) }
    private func af(_ code: Int) -> NSError { NSError(domain: "kAFAssistantErrorDomain", code: code) }

    /// Every teardown cancels its task, and on-device that arrives as 301.
    @Test func theOnDeviceCancelIsACancelNotAFault() {
        #expect(SpeechRecognitionService.activeErrorDisposition(lsr(301)) == .cancelled)
        #expect(SpeechRecognitionService.passiveSessionEndedNormally(lsr(301)))
        #expect(SpeechRecognitionService.isRecognitionCancelled(lsr(301)))
    }

    /// Assets not installed, Siri/Dictation off, failed to initialize: the
    /// recognizer cannot run, which the banner says in words the user can act
    /// on — on the passive loop as on the capture.
    @Test func theOnDeviceRefusalsAreReportedAsDictationUnavailable() {
        for code in [102, 201, 300] {
            #expect(SpeechRecognitionService.activeErrorDisposition(lsr(code)) == .dictationUnavailable, "\(code)")
            #expect(SpeechRecognitionService.isDictationUnavailable(lsr(code)), "\(code)")
            #expect(!SpeechRecognitionService.passiveSessionEndedNormally(lsr(code)), "\(code)")
        }
    }

    /// The numbers mean something only inside their own domain.
    @Test func theCodesMeanNothingOutsideTheirOwnDomain() {
        for code in [102, 201, 300, 301] {
            #expect(SpeechRecognitionService.activeErrorDisposition(af(code)) == .failure, "kAF \(code)")
        }
        for code in [216, 1101, 1107, 203, 1110] {
            #expect(SpeechRecognitionService.activeErrorDisposition(lsr(code)) == .failure, "kLSR \(code)")
        }
        #expect(SpeechRecognitionService.activeErrorDisposition(
            NSError(domain: NSOSStatusErrorDomain, code: 301)) == .failure)
        #expect(!SpeechRecognitionService.isDictationUnavailable(
            NSError(domain: NSOSStatusErrorDomain, code: 1101)))
        #expect(!SpeechRecognitionService.passiveSessionEndedNormally(lsr(216)))
    }

    /// What the assistant domain already meant, unchanged.
    @Test func theAssistantDomainKeepsItsMeaning() {
        #expect(SpeechRecognitionService.activeErrorDisposition(af(216)) == .cancelled)
        for code in [1101, 1107, 203] {
            #expect(SpeechRecognitionService.activeErrorDisposition(af(code)) == .dictationUnavailable)
            #expect(SpeechRecognitionService.isDictationUnavailable(af(code)))
        }
        #expect(SpeechRecognitionService.passiveSessionEndedNormally(af(216)))
        #expect(SpeechRecognitionService.passiveSessionEndedNormally(af(1110)))
        #expect(SpeechRecognitionService.activeErrorDisposition(
            NSError(domain: "com.apple.coreaudio.avfaudio", code: -10868)) == .failure)
    }

    /// kLSR 102 arrives with Dictation already on, so the switch alone would
    /// be advice that cannot help: the banner names the switch first and the
    /// download second.
    @Test func theBannerNamesTheSwitchAndThenTheDownload() {
        let message = AppError.from(DictationError.unavailable).userMessage
        #expect(message.contains("Enable Dictation"))
        #expect(message.contains("download"))
    }
}

// MARK: - A capture nobody speaks into still ends

/// The active capture's only timer was armed by a partial result, so a false
/// wake with nobody speaking left the mic hot with no end — and a recognizer
/// that gave up with 1110 counted toward the cutoff that turns hands-free off.
@MainActor
struct CaptureDeadlineTests {

    /// What a capture's `resume` was handed.
    @MainActor private final class Answers {
        var transcripts: [String] = []
        var failures = 0
        func record(_ result: Result<String, Error>) {
            switch result {
            case .success(let transcript): transcripts.append(transcript)
            case .failure: failures += 1
            }
        }
    }

    /// What the start saw, and how the capture ended.
    @MainActor private final class Probe {
        var armedWhenStarted: Bool?
        var resumeOnce: ((Result<String, Error>) -> Void)?
        var answer: Result<String, Error>?
    }

    @Test func aCaptureHasADeadlineBeforeAnythingIsHeard() {
        let nothingHeard = SpeechRecognitionService.captureDeadline(heardAnything: false)
        let trailing = SpeechRecognitionService.captureDeadline(heardAnything: true)
        // Generous — a late start, a partial that trails the first word…
        #expect(nothingHeard >= .seconds(6))
        // …but an end, and a short one.
        #expect(nothingHeard <= .seconds(15))
        // Once speech has arrived, the trailing silence that always ended a
        // command, unchanged.
        #expect(trailing == .milliseconds(1500))
        #expect(nothingHeard > trailing)
    }

    @Test func productionWaitsTheGenerousDeadline() {
        let service = SpeechRecognitionService()
        #expect(service.nothingHeardDeadline == SpeechRecognitionService.captureDeadline(heardAnything: false))
    }

    /// 1110 is the recognizer's own "nothing heard": an empty transcript, the
    /// same answer the deadline gives, and only in its own domain.
    @Test func noSpeechIsAnEmptyTranscriptNotAFailure() {
        let noSpeech = NSError(domain: "kAFAssistantErrorDomain", code: 1110)
        #expect(SpeechRecognitionService.activeErrorDisposition(noSpeech) == .noSpeech)
        #expect(SpeechRecognitionService.isNoSpeech(noSpeech))
        // The passive loop's handling of the same code is untouched.
        #expect(SpeechRecognitionService.passiveSessionEndedNormally(noSpeech))
        #expect(SpeechRecognitionService.activeErrorDisposition(
            NSError(domain: NSOSStatusErrorDomain, code: 1110)) == .failure)
    }

    @Test func anUnansweredCaptureEndsEmptyAtItsDeadline() async {
        let service = SpeechRecognitionService()
        service.nothingHeardDeadline = .milliseconds(20)
        let answers = Answers()
        service.armNothingHeardDeadline { answers.record($0) }

        #expect(await voicePortWait { !answers.transcripts.isEmpty || answers.failures > 0 })
        // "Nothing heard": an empty transcript, which the caller reports as
        // "No command detected" without counting it.
        #expect(answers.transcripts == [""])
        #expect(answers.failures == 0)
    }

    @Test func aStopBeforeTheDeadlineAnswersNothing() async throws {
        let service = SpeechRecognitionService()
        service.nothingHeardDeadline = .milliseconds(100)
        let answers = Answers()
        service.armNothingHeardDeadline { answers.record($0) }

        service.stopListening()
        try await Task.sleep(for: .milliseconds(500))
        #expect(answers.transcripts.isEmpty)
        #expect(answers.failures == 0)
    }

    private func beginCapture(
        _ service: SpeechRecognitionService, probe: Probe
    ) -> Task<Void, Never> {
        Task { @MainActor in
            do {
                let transcript = try await service.awaitCapture { resumeOnce in
                    // The moment the recognizer would start: the deadline has
                    // to be in the slot every stop path cancels already.
                    probe.armedWhenStarted = service.silenceTimer != nil
                    probe.resumeOnce = resumeOnce
                    return nil
                }
                probe.answer = .success(transcript)
            } catch {
                probe.answer = .failure(error)
            }
        }
    }

    /// The wiring. Armed AFTER the task starts, the long deadline could replace
    /// the trailing-silence timer a first partial had already armed; not armed
    /// at all, and the capture has no end. `awaitCapture` is the capture's own
    /// continuation, and `startListening()` hands it the real recognizer's
    /// start.
    @Test func theDeadlineIsArmedBeforeTheRecognizerStarts() async {
        let service = SpeechRecognitionService()
        service.nothingHeardDeadline = .milliseconds(50)
        let probe = Probe()

        let capture = beginCapture(service, probe: probe)
        let answered = await voicePortWait { probe.answer != nil }
        // Never leave the capture suspended, whatever the code under test did.
        if !answered { probe.resumeOnce?(.failure(CancellationError())) }
        await capture.value

        #expect(probe.armedWhenStarted == true)
        #expect(answered)
        guard case .success(let transcript)? = probe.answer else {
            Issue.record("expected an empty transcript, got \(String(describing: probe.answer))")
            return
        }
        #expect(transcript == "")

        // The final that the deadline's endAudio() draws from the recognizer
        // arrives afterwards, through the same resume, and loses the claim — a
        // second resume of the continuation would trap here.
        probe.resumeOnce?(.success("turn on the lights"))
    }

    @Test func aStopCancelsTheDeadlineTheCaptureArmed() async throws {
        let service = SpeechRecognitionService()
        service.nothingHeardDeadline = .milliseconds(50)
        let probe = Probe()

        let capture = beginCapture(service, probe: probe)
        #expect(await voicePortWait { probe.resumeOnce != nil })
        // A teardown — the mic button, a pause, the app backgrounding.
        service.stopListening()
        #expect(service.silenceTimer == nil)
        try await Task.sleep(for: .milliseconds(400))
        // The deadline did not answer a capture that had been torn down…
        #expect(probe.answer == nil)
        // …the recognizer's cancellation does.
        probe.resumeOnce?(.failure(CancellationError()))
        await capture.value
        guard case .failure(let error)? = probe.answer else {
            Issue.record("expected the cancellation, got \(String(describing: probe.answer))")
            return
        }
        #expect(error is CancellationError)
    }
}

// MARK: - A stop phrase is whole words

/// A bare suffix test matched "end message" inside "Send message" and "end
/// chat" inside "weekend chat". The capture checks every partial, so "Send
/// message to Sarah…" finished after two words.
struct StopPhraseBoundaryTests {

    /// ConversationManager's list, as configured.
    private let phrases = [
        "send chat", "transcript complete", "chat complete", "end chat",
        "end message", "message complete", "stop chat", "stop message",
    ]

    @Test func aPhraseInsideALongerWordIsNotAStopPhrase() {
        // The partial the recognizer hands over two words into the command.
        #expect(!SpeechRecognitionService.transcriptEndsWithStopPhrase(
            "Send message", stopPhrases: phrases))
        #expect(!SpeechRecognitionService.transcriptEndsWithStopPhrase(
            "Remind me to post the weekend message", stopPhrases: phrases))
        #expect(!SpeechRecognitionService.transcriptEndsWithStopPhrase(
            "Tell Ben about the weekend chat", stopPhrases: phrases))
        #expect(!SpeechRecognitionService.transcriptEndsWithStopPhrase(
            "resend chat", stopPhrases: phrases))
        #expect(SpeechRecognitionService.stopPhrase(endingTail: "Send message", stopPhrases: phrases) == nil)
        #expect(SpeechRecognitionService.stopPhrase(endingTail: "resend chat", stopPhrases: phrases) == nil)
    }

    @Test func aPhraseAfterASpaceOrPunctuationStillEndsTheCapture() {
        #expect(SpeechRecognitionService.transcriptEndsWithStopPhrase(
            "Text Sarah I'll be late, send chat.", stopPhrases: phrases))
        #expect(SpeechRecognitionService.transcriptEndsWithStopPhrase(
            "Remind me at five SEND CHAT   ", stopPhrases: phrases))
        #expect(SpeechRecognitionService.transcriptEndsWithStopPhrase(
            "Are we still on for six?message complete", stopPhrases: phrases))
        // The whole transcript being the phrase — what strips to nothing and
        // becomes "No command detected".
        #expect(SpeechRecognitionService.transcriptEndsWithStopPhrase(
            "Send chat.", stopPhrases: phrases))
        #expect(SpeechRecognitionService.stopPhrase(endingTail: "send chat", stopPhrases: phrases) == "send chat")
    }

    /// What a strip cuts is `phrase.count` characters off the trimmed tail, so
    /// the helper has to hand back the phrase that actually ends it — the
    /// longest, and lowercased.
    @Test func theHelperHandsBackThePhraseAStripWouldCut() {
        let tail = "Remind me at five, SEND CHAT"
        let phrase = SpeechRecognitionService.stopPhrase(endingTail: tail, stopPhrases: phrases)
        #expect(phrase == "send chat")
        if let phrase {
            let kept = tail[..<tail.index(tail.endIndex, offsetBy: -phrase.count)]
            #expect(kept == "Remind me at five, ")
        }
        #expect(SpeechRecognitionService.stopPhrase(
            endingTail: "okay, send chat", stopPhrases: ["chat", "send chat"]) == "send chat")
        #expect(SpeechRecognitionService.stopPhrase(
            endingTail: "okay send chat", stopPhrases: [""]) == nil)
    }
}

// MARK: - A rename reaches a running wake loop

/// The loop captured the name once, so a rename left the old one armed while
/// the listening bar — which reads the setting live — showed the new one.
@MainActor
struct WakeWordRenameTests {

    @Test func aSettledRenameIsArmedAndAnnouncedToARunningLoop() async {
        let service = SpeechRecognitionService()
        service.wakeWordRenameSettle = .milliseconds(20)
        #expect(service.activeWakeWord == SpeechRecognitionService.defaultWakeWord)
        var announced: [String] = []
        service.onWakeWordRenamed = { announced.append($0) }
        service.listeningMode = .passiveListening

        service.renameWakeWord(to: "Friday")
        #expect(await voicePortWait { service.activeWakeWord == "Friday" })
        #expect(announced == ["Friday"])
        service.listeningMode = .idle
    }

    /// The name field writes on every keystroke; no mid-edit value may become
    /// the needle.
    @Test func midEditKeystrokesNeverBecomeTheNeedle() async {
        let service = SpeechRecognitionService()
        service.wakeWordRenameSettle = .milliseconds(200)
        var announced: [String] = []
        service.onWakeWordRenamed = { announced.append($0) }
        service.listeningMode = .passiveListening

        for prefix in ["F", "Fr", "Fri", "Frid", "Frida", "Friday"] {
            service.renameWakeWord(to: prefix)
        }
        #expect(await voicePortWait { service.activeWakeWord == "Friday" })
        #expect(announced == ["Friday"])
        service.listeningMode = .idle
    }

    @Test func aNameTooShortToBeANameWaitsForTheNextListen() async {
        #expect(!SpeechRecognitionService.adoptsRenamedWakeWord("F"))
        #expect(!SpeechRecognitionService.adoptsRenamedWakeWord("Fr"))
        #expect(!SpeechRecognitionService.adoptsRenamedWakeWord(" J. "))
        #expect(SpeechRecognitionService.adoptsRenamedWakeWord("Fri"))
        #expect(SpeechRecognitionService.adoptsRenamedWakeWord("Friday"))

        let service = SpeechRecognitionService()
        service.wakeWordRenameSettle = .milliseconds(10)
        service.listeningMode = .passiveListening
        service.renameWakeWord(to: "Al")
        try? await Task.sleep(for: .milliseconds(300))
        #expect(service.activeWakeWord == SpeechRecognitionService.defaultWakeWord)
        service.listeningMode = .idle
    }

    @Test func anIdleServiceHoldsTheNameWithoutAnnouncingIt() async {
        let service = SpeechRecognitionService()
        service.wakeWordRenameSettle = .milliseconds(10)
        var announced: [String] = []
        service.onWakeWordRenamed = { announced.append($0) }
        service.renameWakeWord(to: "Friday")
        #expect(await voicePortWait { service.activeWakeWord == "Friday" })
        #expect(announced.isEmpty)
        // A blank name is the default name, never an empty needle.
        service.renameWakeWord(to: "   ")
        #expect(await voicePortWait { service.activeWakeWord == SpeechRecognitionService.defaultWakeWord })
    }

    /// A 1.5 s pause mid-edit can adopt "Fri" on the way to "Friday", and as a
    /// substring it fires on "friend", "fries", "Africa".
    @Test func aLiveAdoptedNameIsMatchedAsWholeWords() {
        func wakes(_ transcript: String, _ name: String) -> Bool {
            SpeechRecognitionService.matchesWakeWord(transcript, wakeWord: name, wholeWordsOnly: true)
        }
        #expect(!wakes("my friend said hi", "Fri"))
        #expect(!wakes("more fries please", "Fri"))
        #expect(!wakes("flights to Africa", "Fri"))
        #expect(wakes("Hey Fri, what's up", "Fri"))
        #expect(wakes("Friday, lights on", "Friday"))
        #expect(wakes("FRIDAY", "Friday"))
        #expect(!wakes("Fridays are long", "Friday"))
        // A name of more than one word has to appear whole, and in order.
        #expect(wakes("okay doctor lee are you there", "Doctor Lee"))
        #expect(!wakes("lee doctor", "Doctor Lee"))
        // A blank name is still the default name, never an empty needle.
        #expect(wakes("hey \(SpeechRecognitionService.defaultWakeWord.lowercased())", "  "))
    }

    /// The committed name — what `listenForWakeWord` is handed — is matched as
    /// it always was.
    @Test func theNameAListenStartsWithKeepsItsMatching() {
        #expect(SpeechRecognitionService.matchesWakeWord("my friend said hi", wakeWord: "Fri"))
        #expect(SpeechRecognitionService.matchesWakeWord("hey friday", wakeWord: "Friday"))
        #expect(!SpeechRecognitionService.matchesWakeWord("what time is it", wakeWord: "Friday"))
    }

    @Test func aShortNameWaitsLongerToSettle() {
        let base = Duration.milliseconds(1500)
        #expect(SpeechRecognitionService.renameSettle(for: "Fri", base: base) == base * 3)
        #expect(SpeechRecognitionService.renameSettle(for: "Frid", base: base) == base * 3)
        #expect(SpeechRecognitionService.renameSettle(for: "Frida", base: base) == base)
        #expect(SpeechRecognitionService.renameSettle(for: "Friday", base: base) == base)
    }

    @Test func aRenameIsArmedAsWholeWords() async {
        let service = SpeechRecognitionService()
        service.wakeWordRenameSettle = .milliseconds(10)
        #expect(service.armedWakeWord.wholeWordsOnly == false)
        service.listeningMode = .passiveListening

        service.renameWakeWord(to: "Fri")
        #expect(await voicePortWait { service.activeWakeWord == "Fri" })
        #expect(service.armedWakeWord == .init(name: "Fri", wholeWordsOnly: true))

        service.renameWakeWord(to: "Friday")
        #expect(await voicePortWait { service.activeWakeWord == "Friday" })
        #expect(service.armedWakeWord == .init(name: "Friday", wholeWordsOnly: true))
        service.listeningMode = .idle
    }
}
