import Foundation
import SwiftUI
import Testing
import UIKit
@testable import MetaClaw

// MARK: - Shared helpers

/// A manager on real services, none of which is asked to reach anything: the
/// settings carry no gateway address, so the pre-turn reconnect returns at
/// once without touching the network, and each test gets settings and a
/// transcript no other test can see — this suite is hosted inside
/// MetaClaw.app, where the defaults would be the user's own.
@MainActor
private struct ConversationPortRig {
    let settings: AppSettings
    let speech: SpeechRecognitionService
    let glasses: GlassesConnectionManager
    let manager: ConversationManager
    let historyURL: URL

    init() {
        let settings = AppSettings(store: UserDefaults(suiteName: "MetaClawTests.review7.\(UUID().uuidString)")!)
        let speech = SpeechRecognitionService()
        let glasses = GlassesConnectionManager()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MetaClawTests.review7.\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let historyURL = dir.appendingPathComponent("conversation.json")
        self.manager = ConversationManager(
            openClawService: OpenClawService(settings: settings),
            speechService: speech,
            ttsService: TextToSpeechService(),
            glassesManager: glasses,
            displayService: GlassesDisplayService(glasses: glasses),
            deviceActions: DeviceActionsService(),
            settings: settings,
            historyURL: historyURL
        )
        self.settings = settings
        self.speech = speech
        self.glasses = glasses
        self.historyURL = historyURL
    }
}

/// A count or a flag a stand-in closure can write from inside the loop's task
/// without capturing a mutable local.
@MainActor
private final class Counter {
    var value = 0
}

@MainActor
private final class Flag {
    var value = false
}

/// A listen parked the way the recogniser parks one: cancellation does not
/// reach it, only `open()` does.
@MainActor
private final class Gate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var isOpen = false

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        isOpen = true
        continuation?.resume()
        continuation = nil
    }
}

/// Polls `condition` until it holds or `timeout` passes. Bounded, so a
/// regression fails its expectations rather than hanging the suite, and
/// generous, because the suite shares one main actor with everything else.
@MainActor
private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while !condition(), clock.now < deadline {
        try? await Task.sleep(for: .milliseconds(20))
    }
}

// MARK: - A wake listen that ended is not a wake

/// `listenForWakeWord` returns normally on a detection AND when its loop ends
/// without one — a teardown's recogniser cancel comes back as the ordinary end
/// of a session. The turn treated every normal return as a wake, guarded only
/// by the shared hands-free flag a successor loop sets again.
@MainActor
struct ConversationPortWakeLoopOwnershipTests {

    @Test func onlyTheRecognisersOwnDetectionCountsAsAWake() {
        #expect(ConversationManager.wakeListenEndedInDetection(
            loopIsCurrent: true, isCancelled: false, listeningMode: .wakeWordDetected))
        for mode in [ListeningMode.passiveListening, .idle, .activeListening] {
            #expect(!ConversationManager.wakeListenEndedInDetection(
                loopIsCurrent: true, isCancelled: false, listeningMode: mode))
        }
    }

    @Test func aSupersededOrCancelledLoopNeverActsEvenOnARealDetection() {
        #expect(!ConversationManager.wakeListenEndedInDetection(
            loopIsCurrent: false, isCancelled: false, listeningMode: .wakeWordDetected))
        #expect(!ConversationManager.wakeListenEndedInDetection(
            loopIsCurrent: true, isCancelled: true, listeningMode: .wakeWordDetected))
    }

    /// A listen that comes back without the recogniser's verdict is not a
    /// wake: no chime, no capture — and the banner it would have cleared stays
    /// up, because the top-of-turn clear that gave every hands-free failure a
    /// lifetime of one loop pass is gone too.
    @Test func aListenThatEndsWithoutADetectionRunsNoWakeTurn() async {
        let rig = ConversationPortRig()
        let wakes = Counter()
        let captures = Counter()
        rig.manager.currentError = .speechUnavailable
        rig.manager.wakeListenForTesting = { _ in wakes.value += 1 }
        rig.manager.commandListenForTesting = {
            captures.value += 1
            return ""
        }

        rig.manager.startHandsFreeConversation()
        await waitUntil { wakes.value >= 3 }
        rig.manager.stopHandsFreeConversation()

        #expect(wakes.value >= 3, "a loop that lost the recogniser stopped listening again")
        #expect(captures.value == 0)
        #expect(rig.manager.currentError?.id == AppError.speechUnavailable.id)
    }

    /// T1 is torn down while parked in its listen, T2 starts and sets the
    /// shared flag again, and only then does T1's listen come back — with the
    /// wake word, in the worst case.
    @Test func aSupersededLoopThatWakesLateDoesNotAct() async {
        let rig = ConversationPortRig()
        let gate = Gate()
        let wakes = Counter()
        let captures = Counter()
        let firstReturned = Flag()
        let speech = rig.speech
        rig.manager.wakeListenForTesting = { _ in
            wakes.value += 1
            if wakes.value == 1 {
                await gate.wait()
                speech.listeningMode = .wakeWordDetected
                firstReturned.value = true
                return
            }
            // T2 listens until it is torn down.
            try await Task.sleep(for: .seconds(3_600))
        }
        rig.manager.commandListenForTesting = {
            captures.value += 1
            return ""
        }

        rig.manager.startHandsFreeConversation()
        await waitUntil { wakes.value == 1 }
        rig.manager.pauseHandsFreeConversation()
        rig.manager.startHandsFreeConversation()
        await waitUntil { wakes.value == 2 }
        #expect(rig.manager.isHandsFreeMode, "premise: the successor has set the shared flag again")
        rig.manager.currentError = .speechUnavailable

        gate.open()
        // T1 runs straight from its listen's return to the detection check,
        // with no suspension between, so once the flag is up the check has
        // been made. Guarded by the shared flag alone, T1 took this as a
        // wake: the banner cleared here, then the chime and a capture.
        await waitUntil { firstReturned.value }
        #expect(rig.manager.currentError?.id == AppError.speechUnavailable.id)
        #expect(captures.value == 0)
        #expect(rig.manager.isHandsFreeMode)

        rig.manager.stopHandsFreeConversation()
    }
}

// MARK: - A denied microphone stops, once, under its own reason

@MainActor
struct ConversationPortDeniedSpeechTests {

    @Test func onlyADeniedPermissionIsPermanent() {
        #expect(ConversationManager.wakeListenFailureIsPermanent(SpeechError.notAuthorized))
        #expect(!ConversationManager.wakeListenFailureIsPermanent(SpeechError.recognizerUnavailable))
        #expect(!ConversationManager.wakeListenFailureIsPermanent(CancellationError()))
        #expect(!ConversationManager.wakeListenFailureIsPermanent(
            NSError(domain: "com.apple.coreaudio.avfaudio", code: -10868)))
    }

    /// Before: the non-audio branch, a two-second sleep, and round again for
    /// as long as the app was in front, with the toggle still on.
    @Test func aDeniedWakeListenStopsHandsFreeOnce() async {
        let rig = ConversationPortRig()
        rig.settings.handsFreeModeEnabled = true
        let wakes = Counter()
        rig.manager.wakeListenForTesting = { _ in
            wakes.value += 1
            throw SpeechError.notAuthorized
        }

        rig.manager.startHandsFreeConversation()
        await waitUntil { !rig.manager.isHandsFreeMode }

        #expect(!rig.manager.isHandsFreeMode)
        #expect(!rig.settings.handsFreeModeEnabled)
        #expect(rig.manager.currentError?.id == AppError.speechNotAuthorized.id)
        #expect(wakes.value == 1)
        rig.manager.pauseHandsFreeConversation()
    }

    /// The mic loop's version. Before: counted, retried every second, and
    /// ended three captures later under "too many errors… check your
    /// connection" — the banner that named the switch to flip, replaced.
    @Test func aDeniedCaptureEndsTheMicLoopUnderItsOwnReason() async {
        let rig = ConversationPortRig()
        let captures = Counter()
        rig.manager.commandListenForTesting = {
            captures.value += 1
            throw SpeechError.notAuthorized
        }

        rig.manager.startVoiceConversation()
        await waitUntil { !rig.manager.isConversationActive }

        #expect(!rig.manager.isConversationActive)
        #expect(captures.value == 1)
        #expect(rig.manager.currentError?.id == AppError.speechNotAuthorized.id)
        rig.manager.stopVoiceConversation()
    }

    /// A capture nobody spoke into now comes back empty after the speech
    /// service's nothing-heard deadline. Going round again reopened the
    /// microphone, haptic and all, for as long as nobody spoke.
    @Test func silenceEndsTheMicLoop() async {
        let rig = ConversationPortRig()
        let captures = Counter()
        rig.manager.commandListenForTesting = {
            captures.value += 1
            // A real suspension, so a loop that goes round again cannot
            // starve the wait below.
            try await Task.sleep(for: .milliseconds(10))
            return ""
        }

        rig.manager.startVoiceConversation()
        await waitUntil { !rig.manager.isConversationActive }

        #expect(!rig.manager.isConversationActive)
        #expect(captures.value == 1)
        #expect(rig.manager.statusMessage == "No speech detected")
        rig.manager.stopVoiceConversation()
    }
}

// MARK: - One turn at a time

@MainActor
struct ConversationPortHandsFreeTurnSerializationTests {

    /// A typed turn claims the pipeline while the command is being said.
    /// `getResponse` drops a re-entrant turn silently, so appending first
    /// persisted a question nothing ever answered and replayed it as context
    /// on every later turn.
    @Test func aHandsFreeCommandDuringAnotherTurnIsNotAppended() async {
        let rig = ConversationPortRig()
        let manager = rig.manager
        let speech = rig.speech
        let wakes = Counter()
        manager.wakeListenForTesting = { _ in
            wakes.value += 1
            if wakes.value == 1 {
                speech.listeningMode = .wakeWordDetected
                return
            }
            try await Task.sleep(for: .seconds(3_600))
        }
        manager.commandListenForTesting = {
            manager.isProcessing = true
            return "what's on my calendar"
        }
        let before = manager.messages.count

        manager.startHandsFreeConversation()
        await waitUntil { wakes.value >= 2 }
        manager.stopHandsFreeConversation()
        manager.isProcessing = false

        #expect(wakes.value >= 2, "premise: the turn ran to its end and the loop listened again")
        #expect(manager.messages.count == before)
        #expect(!manager.messages.contains { $0.content == "what's on my calendar" })
    }

    /// Two audio hiccups at the wake word and one unreachable gateway are
    /// three, and `getResponse`'s breaker called the MIC loop's stop: hands-
    /// free stayed flagged on with nothing listening, and its own guard
    /// refused every restart until relaunch.
    @Test func theBreakerTurnsHandsFreeOffRatherThanWedgingIt() async {
        let rig = ConversationPortRig()
        let manager = rig.manager
        let speech = rig.speech
        rig.settings.handsFreeModeEnabled = true
        let wakes = Counter()
        manager.wakeListenForTesting = { _ in
            wakes.value += 1
            switch wakes.value {
            case 1, 2:
                throw NSError(domain: "com.apple.coreaudio.avfaudio", code: -10868)
            case 3:
                speech.listeningMode = .wakeWordDetected
            default:
                try await Task.sleep(for: .seconds(3_600))
            }
        }
        manager.commandListenForTesting = { "what time is it" }

        manager.startHandsFreeConversation()
        await waitUntil(timeout: .seconds(10)) { !manager.isHandsFreeMode }

        #expect(!manager.isHandsFreeMode)
        #expect(!manager.isConversationActive)
        #expect(!rig.settings.handsFreeModeEnabled)
        #expect(manager.currentError?.id == AppError.tooManyErrors.id)
        #expect(wakes.value == 3)
        manager.pauseHandsFreeConversation()
    }
}

// MARK: - A stop phrase is whole words

@MainActor
struct ConversationPortWholeWordStopPhraseTests {

    private func strip(_ s: String) -> String {
        ConversationManager.stripTriggerWords(s, botName: "Nova")
    }

    /// A bare `hasSuffix` found "end message" inside "Send message" and cut
    /// the command to "S"; "end chat" inside "weekend chat" and "resend chat".
    @Test func aStopPhraseInsideAWordIsPartOfTheCommand() {
        #expect(strip("Send message") == "Send message")
        #expect(strip("Send message to Sarah") == "Send message to Sarah")
        #expect(strip("Tell Ben about the weekend chat") == "Tell Ben about the weekend chat")
        #expect(strip("resend chat") == "resend chat")
    }

    @Test func aWholeWordStopPhraseStillComesOff() {
        #expect(strip("Nova, send chat").isEmpty)
        #expect(strip("Tell Ben about the weekend, end chat") == "Tell Ben about the weekend,")
        #expect(strip("remind me at five send chat  ") == "remind me at five")
        // "end chat" also ends this, inside "send chat": all of the longer
        // phrase comes off, not a leftover "s".
        #expect(strip("remind me at five, send chat.") == "remind me at five,")
    }
}

// MARK: - What the send loop retries

@MainActor
struct ConversationPortSendRetryTests {

    /// A 200 whose body could not be read: the gateway ran the turn. The loop
    /// sent it twice more.
    @Test func aReplyTheGatewaySentButWeCouldNotReadIsNeverResent() {
        #expect(!ConversationManager.sendFailureIsRetryable(OpenClawError.parseError, attemptDuration: 0.2))
    }

    /// An attempt that ran for half a minute had its request sitting at the
    /// gateway; two more of them froze chat for three minutes.
    @Test func aLongAttemptEndsTheRetries() {
        #expect(!ConversationManager.sendFailureIsRetryable(URLError(.timedOut), attemptDuration: 60.02))
        #expect(!ConversationManager.sendFailureIsRetryable(
            URLError(.networkConnectionLost), attemptDuration: ConversationManager.longAttemptCutoff))
    }

    /// A quick failure can still happen after the gateway acted.
    @Test func onlyKnownPreDeliveryFailuresAreRetried() {
        #expect(ConversationManager.sendFailureIsRetryable(URLError(.cannotConnectToHost), attemptDuration: 0.05))
        for code in [URLError.Code.cannotFindHost, .dnsLookupFailed, .notConnectedToInternet] {
            #expect(ConversationManager.sendFailureIsRetryable(URLError(code), attemptDuration: 0.1))
        }
        for code in [URLError.Code.timedOut, .networkConnectionLost, .cancelled] {
            #expect(!ConversationManager.sendFailureIsRetryable(URLError(code), attemptDuration: 0.1))
        }
        #expect(!ConversationManager.sendFailureIsRetryable(
            OpenClawError.serverError(statusCode: 502, message: "bad gateway"), attemptDuration: 1))
        #expect(!ConversationManager.sendFailureIsRetryable(OpenClawError.invalidResponse, attemptDuration: 1))
    }
}

// MARK: - A failed connect says what the dial found

@MainActor
struct ConversationPortChatConnectFailureTests {

    @Test func aRefusedHandshakeSaysWhatTheGatewaySaid() {
        let refusal = "Handshake failed: Server error (1008): Device not paired. On your Mac, run: openclaw devices approve"
        #expect(refusal.hasPrefix(ConversationManager.handshakeRefusalPrefix))
        let failure = ConversationManager.chatConnectFailure(
            given: .error(refusal), gatewayAddress: "192.168.1.50:18789")
        // Before: "Can't reach the gateway server. Check that your Mac is on…"
        // for a Mac that was on and had answered.
        #expect(failure.userMessage == refusal)
        #expect(ErrorBanner.errorIsRetryable(failure))
    }

    @Test func noAddressIsNotConfiguredRatherThanUnreachable() {
        let states: [OpenClawConnectionState] = [.error("No gateway address configured"), .disconnected, .connecting]
        for state in states {
            let failure = ConversationManager.chatConnectFailure(given: state, gatewayAddress: "   ")
            #expect(failure.id == AppError.gatewayNotConfigured.id)
            #expect(!ErrorBanner.errorIsRetryable(failure))
        }
    }

    @Test func anOutageKeepsTheOldSentence() {
        let states: [OpenClawConnectionState] = [
            .error("WebSocket failed to connect"), .error("Connection lost"), .connecting, .disconnected,
        ]
        for state in states {
            let failure = ConversationManager.chatConnectFailure(given: state, gatewayAddress: "192.168.1.50:18789")
            #expect(failure.id == AppError.networkUnreachable.id)
            #expect(ErrorBanner.errorIsRetryable(failure))
        }
    }

    /// Through the turn: the banner and the record say the same thing, and
    /// the record is still the ⚠️ row Retry strips.
    @Test func theTurnThatCouldNotConnectReportsTheMissingAddress() async {
        let rig = ConversationPortRig()

        await rig.manager.sendTextMessage("what time is it")

        #expect(rig.manager.currentError?.id == AppError.gatewayNotConfigured.id)
        #expect(rig.manager.messages.last?.content == "⚠️ \(AppError.gatewayNotConfigured.userMessage)")
        #expect(ConversationView.retryWouldReaskLastTurn(rig.manager.messages))
    }
}

// MARK: - An edited persona reaches the next turn

@MainActor
struct ConversationPortPersonaRestampTests {

    /// The prompt lives in the persisted `.system` row, which was written once
    /// and then sent verbatim until Clear Chat.
    @Test func anEditedPersonaReachesTheNextTurn() async throws {
        let rig = ConversationPortRig()
        #expect(rig.manager.messages.first?.content == rig.settings.fullSystemPrompt)

        rig.settings.systemPrompt = "You are Friday. Answer in one sentence."
        await rig.manager.sendTextMessage("what time is it")

        let persona = rig.manager.messages.filter { $0.role == .system }
        #expect(persona.count == 1)
        #expect(persona.first?.content == rig.settings.fullSystemPrompt)
        #expect(persona.first?.content.hasPrefix("You are Friday.") == true)
        // And on disk, which is what the next launch sends.
        let saved = try #require(ConversationManager.loadMessages(at: rig.historyURL))
        #expect(saved.first { $0.role == .system }?.content == rig.settings.fullSystemPrompt)
    }

    @Test func aHistoryWithNoPersonaGetsOneBackAtTheFront() async {
        let rig = ConversationPortRig()
        rig.manager.messages = []

        await rig.manager.sendTextMessage("what time is it")

        #expect(rig.manager.messages.first?.role == .system)
        #expect(rig.manager.messages.first?.content == rig.settings.fullSystemPrompt)
        #expect(rig.manager.messages.filter { $0.role == .system }.count == 1)
    }
}

// MARK: - Capture & Ask

@MainActor
struct ConversationPortCaptureAndAskTests {

    private static let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0])

    /// Before: "What do you see?" went to the gateway after a flat half-second
    /// wait, with whatever photo had — or had not — arrived.
    @Test func noPhotoMeansNoTurnAndABannerThatSaysWhy() async {
        let rig = ConversationPortRig()
        let rows = rig.manager.messages.count

        // The rig's glasses are not streaming, so the real request comes back
        // empty at once — the same nil a photo that never arrives gives.
        await rig.manager.captureAndAsk()

        #expect(rig.manager.messages.count == rows)
        #expect(!rig.manager.messages.contains { $0.content == "What do you see?" })
        #expect(rig.manager.currentError?.userMessage == ConversationManager.captureFailedNotice)
        // Retry re-sends the chat history, which is not what failed here.
        if let error = rig.manager.currentError {
            #expect(!ErrorBanner.errorIsRetryable(error))
        }
    }

    @Test func aCaptureDuringAnotherTurnIsRefusedBeforeItTakesAPhoto() async {
        let rig = ConversationPortRig()
        let requests = Counter()
        rig.manager.capturePhotoForTesting = {
            requests.value += 1
            return Self.jpeg
        }
        rig.manager.isProcessing = true

        await rig.manager.captureAndAsk()
        rig.manager.isProcessing = false

        #expect(requests.value == 0)
        #expect(!rig.manager.messages.contains { $0.content == "What do you see?" })
        #expect(rig.manager.statusMessage == "Busy — ask again in a moment")
    }

    /// Capture reserves before waiting, so a real competing send cannot steal
    /// the pipeline or append an unanswered question into the photo turn.
    @Test func aPhotoWaitKeepsItsReservationAgainstACompetingSend() async {
        let rig = ConversationPortRig()
        let manager = rig.manager
        manager.capturePhotoForTesting = {
            #expect(manager.isProcessing)
            await manager.sendTextMessage("competing text")
            return Self.jpeg
        }

        await manager.captureAndAsk()

        #expect(!manager.messages.contains { $0.content == "competing text" })
        let photos = manager.messages.filter { $0.role == .user && $0.content == "What do you see?" }
        #expect(photos.count == 1)
        #expect(photos.first?.imageData == Self.jpeg)
        #expect(!manager.isProcessing)
    }

    /// A failed photo still gets its banner and releases the reservation.
    @Test func aFailedReservedCaptureStillGetsItsBanner() async {
        let rig = ConversationPortRig()
        let manager = rig.manager
        manager.capturePhotoForTesting = {
            #expect(manager.isProcessing)
            await manager.sendTextMessage("competing text")
            return nil
        }

        await manager.captureAndAsk()

        #expect(manager.currentError?.userMessage == ConversationManager.captureFailedNotice)
        #expect(!manager.messages.contains { $0.role == .user })
        #expect(!manager.isProcessing)
    }

    @Test func thePhotoThatArrivedIsTheOneAskedAbout() async {
        let rig = ConversationPortRig()
        rig.manager.capturePhotoForTesting = { Self.jpeg }

        await rig.manager.captureAndAsk()

        let asked = rig.manager.messages.last { $0.role == .user }
        #expect(asked?.content == "What do you see?")
        #expect(asked?.imageData == Self.jpeg)
    }
}

// MARK: - A follow-up the user cancelled

@MainActor
struct ConversationPortCancelledFollowUpTests {

    /// `followUp` is a `try?`, so a cancel came back as "no summary", and the
    /// raw reading was put on the lens and read aloud after the user had
    /// stopped the conversation.
    @Test func aCancelledFollowUpDeliversNoRawReading() async throws {
        let rig = ConversationPortRig()
        rig.settings.deviceActionsEnabled = true
        let grant = try #require(rig.settings.deviceActionGrant)
        let manager = rig.manager
        let calls = Counter()

        let turn = Task { @MainActor in
            await manager.finishDataTurn(resultText: "Current location: 1 Infinite Loop", grant: grant) {
                calls.value += 1
                // The mic tapped off while the summary was in flight: the
                // teardown cancels the turn's task, and `try?` answers nil.
                withUnsafeCurrentTask { $0?.cancel() }
                return nil
            }
        }
        await turn.value

        #expect(calls.value == 1)
        #expect(manager.statusMessage == "Ready")
        #expect(!manager.isSpeaking)
        // The raw reading stays out of history and cannot be retried.
        #expect(!manager.messages.contains { $0.content.contains("Infinite Loop") })
        #expect(manager.messages.last?.role == .assistant)
        #expect(manager.messages.last?.content == ConversationManager.cancelledTurnNotice)
        #expect(!ConversationView.retryWouldReaskLastTurn(manager.messages))
    }
}

// MARK: - The chat screen's decisions

@MainActor
struct ConversationPortChatScreenDecisionTests {

    /// A starter chip is a draft: it fills an empty composer and nothing else,
    /// and sends nothing.
    @Test func aStarterOnlyFillsAnEmptyComposer() {
        for draft in ConversationView.starterDrafts {
            #expect(ConversationView.composerText(afterStarter: draft, current: "") == draft)
            #expect(ConversationView.composerText(afterStarter: draft, current: "Remind me") == nil)
        }
    }

    /// The mic button is disabled while hands-free is on, and the wake word
    /// listens only while it is — so each hint names only what works.
    @Test func theEmptyStateHintMatchesWhatIsListening() {
        let on = ConversationView.emptyStateHint(handsFree: true, botName: "Friday")
        #expect(on.contains("\"Friday\""))
        #expect(!on.localizedCaseInsensitiveContains("mic"))

        let off = ConversationView.emptyStateHint(handsFree: false, botName: "Friday")
        #expect(!off.contains("\"Friday\""))
        #expect(off.contains("Hands-Free"))
    }

    @Test func theDelayedStartNeverOpensTheMicOutOfTheForeground() {
        #expect(ConversationView.shouldStartDelayedHandsFree(
            handsFreeEnabled: true, isHandsFreeMode: false, isAppActive: true))
        // The case the fix exists for: backgrounded inside the two seconds.
        #expect(!ConversationView.shouldStartDelayedHandsFree(
            handsFreeEnabled: true, isHandsFreeMode: false, isAppActive: false))
        #expect(!ConversationView.shouldStartDelayedHandsFree(
            handsFreeEnabled: false, isHandsFreeMode: false, isAppActive: true))
        #expect(!ConversationView.shouldStartDelayedHandsFree(
            handsFreeEnabled: true, isHandsFreeMode: true, isAppActive: true))
    }

    /// The user bubble carries white text, so its fill is the pairing that has
    /// to hold AA — including in dark mode, where the plain coral does not.
    @Test func theUserBubbleKeepsItsWhiteTextReadable() {
        for scheme in [ColorScheme.light, .dark] {
            #expect(contrast(MessageBubble.userBubbleFill(for: scheme), .white) >= 4.5)
        }
    }

    private func contrast(_ a: Color, _ b: Color) -> Double {
        let first = luminance(a), second = luminance(b)
        return (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }

    private func luminance(_ color: Color) -> Double {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        func linear(_ value: CGFloat) -> Double {
            let channel = Double(value)
            return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return linear(red) * 0.2126 + linear(green) * 0.7152 + linear(blue) * 0.0722
    }
}
