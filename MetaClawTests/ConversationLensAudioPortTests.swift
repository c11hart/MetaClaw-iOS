import Testing
import Foundation
@testable import MetaClaw

/// Scratch storage for the suites below.
///
/// These tests are hosted inside MetaClaw.app, so an `AppSettings` without a
/// store of its own writes the developer's real settings, and a
/// `ConversationManager` without a `historyURL` reads — and on its first save
/// overwrites — the real `conversation.json` in Documents. Everything here goes
/// through this helper, and each test gets files no other test can see.
private enum PortScratch {

    @MainActor
    static func settings() -> AppSettings {
        AppSettings(store: UserDefaults(suiteName: "MetaClawTests.port.\(UUID().uuidString)")!)
    }

    /// A transcript path of its own, in a directory that did not exist a moment
    /// ago, so a `.corrupt` sidecar left by one test cannot be found by another.
    static func historyURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MetaClawTests.port.\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("conversation.json")
    }

    /// One persisted row in the shape `ChatMessage`'s `CodingKeys` write. A
    /// role this build does not know is exactly what a newer build's transcript
    /// looks like after a rollback.
    static func row(role: String, content: String = "hello") -> [String: Any] {
        ["id": UUID().uuidString, "role": role, "content": content, "timestamp": 0]
    }

    static func write(_ rows: [[String: Any]], to url: URL) throws {
        try JSONSerialization.data(withJSONObject: rows).write(to: url)
    }

    /// A manager on real services, none of which is asked to do anything: the
    /// settings carry no gateway address, so the pre-turn reconnect returns at
    /// once without touching the network, and no turn gets as far as speech.
    @MainActor
    static func manager(historyURL: URL) -> ConversationManager {
        let settings = settings()
        let glasses = GlassesConnectionManager()
        return ConversationManager(
            openClawService: OpenClawService(settings: settings),
            speechService: SpeechRecognitionService(),
            ttsService: TextToSpeechService(),
            glassesManager: glasses,
            displayService: GlassesDisplayService(glasses: glasses),
            deviceActions: DeviceActionsService(),
            settings: settings,
            historyURL: historyURL
        )
    }
}

// MARK: - The transcript quarantine

/// `loadMessages` decodes each row leniently so one unreadable entry costs only
/// itself. The hole was the all-rows case: a file with N rows none of which this
/// build can read compact-mapped to `[]`, which was indistinguishable from an
/// empty file — reported as "nothing to load", so `init` seeded a persona and
/// the first save overwrote months of history that a later build could have
/// migrated. Only a decode that THREW was set aside as `.corrupt`.
@MainActor
struct TranscriptQuarantineTests {

    /// Pins the fix. Every row carries a role this build has never heard of, so
    /// every `ChatMessage(from:)` fails and nothing loads — and the file must
    /// then be moved aside byte-for-byte, not left in place for the next save.
    @Test func aHistoryNoRowOfWhichThisBuildCanReadIsSetAsideNotLeftToBeOverwritten() throws {
        let url = PortScratch.historyURL()
        try PortScratch.write([PortScratch.row(role: "oracle"), PortScratch.row(role: "seer")], to: url)
        let original = try Data(contentsOf: url)

        let loaded = ConversationManager.loadMessages(at: url)

        #expect(loaded == nil)
        let sidecar = url.appendingPathExtension("corrupt")
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(FileManager.default.fileExists(atPath: sidecar.path))
        let survivor = try Data(contentsOf: sidecar)
        #expect(survivor == original)
    }

    /// The constraint on the fix: an empty array is a legitimately empty
    /// history, not corruption. It must still load as nothing AND leave the
    /// file where it is, with no sidecar — quarantining it would move a
    /// harmless file aside on every launch of a fresh install that cleared its
    /// chat.
    @Test func anEmptyHistoryLoadsAsNothingAndSetsNothingAside() throws {
        let url = PortScratch.historyURL()
        try PortScratch.write([], to: url)

        #expect(ConversationManager.loadMessages(at: url) == nil)
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: url.appendingPathExtension("corrupt").path))
    }

    /// The lenient single-row case the fix must not disturb: one row a newer
    /// build wrote is dropped, the rest of the history loads, and nothing is
    /// moved.
    @Test func oneUnreadableRowStillCostsOnlyThatRow() throws {
        let url = PortScratch.historyURL()
        try PortScratch.write([
            PortScratch.row(role: "user", content: "keep me"),
            PortScratch.row(role: "oracle", content: "drop me"),
        ], to: url)

        let loaded = ConversationManager.loadMessages(at: url)

        #expect(loaded?.count == 1)
        #expect(loaded?.first?.content == "keep me")
        #expect(FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: url.appendingPathExtension("corrupt").path))
    }

    /// The sidecar is the most recent unreadable copy, not the first. A stale
    /// `.corrupt` from an earlier incident is replaced rather than blocking the
    /// move — the same remove-then-move order the throwing path already had.
    @Test func theNewestUnreadableCopyReplacesAStaleSidecar() throws {
        let url = PortScratch.historyURL()
        let sidecar = url.appendingPathExtension("corrupt")
        try Data("stale".utf8).write(to: sidecar)
        try PortScratch.write([PortScratch.row(role: "oracle")], to: url)
        let newest = try Data(contentsOf: url)

        #expect(ConversationManager.loadMessages(at: url) == nil)
        let survivor = try Data(contentsOf: sidecar)
        #expect(survivor == newest)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}

// MARK: - A turn the user cancelled

/// Stopping hands-free (the orb, backgrounding) cancels the task a turn runs
/// in. `getResponse` had no idea: under cancellation the pre-turn reconnect and
/// every retry failed instantly, and the exhausted path counted the turn as a
/// gateway failure, mapped it to "Can't reach the gateway server", set the
/// banner, wrote a ⚠️ row into the persisted transcript and fed the
/// too-many-errors breaker — with the gateway up throughout.
@MainActor
struct CancelledTurnTests {

    /// Pins the fix at the reconnect exit, the one path a test can drive
    /// without a gateway: the settings have no address, so `checkConnection`
    /// returns at once and the guard sees a task that was cancelled before it
    /// ran. Nothing may be scored or recorded, and the user's row — appended
    /// and saved before the turn — must not be left dangling for
    /// `buildAPIMessages` to replay as context on every later turn.
    @Test func aTurnCancelledBeforeItWasSentLeavesNoFailureAndNoDanglingQuestion() async {
        let url = PortScratch.historyURL()
        let manager = PortScratch.manager(historyURL: url)
        #expect(manager.messages.count == 1)   // the seeded persona, nothing else

        let turn = Task { await manager.sendTextMessage("what time is it") }
        turn.cancel()
        await turn.value

        #expect(manager.currentError == nil)
        #expect(manager.statusMessage == "Ready")
        #expect(!manager.isProcessing)
        #expect(!manager.messages.contains { $0.content.hasPrefix("⚠️") })
        #expect(manager.messages.count == 1)
        #expect(manager.messages.last?.role == .system)
        // And the same on disk, which is what the next launch replays.
        let persisted = ConversationManager.loadMessages(at: url)
        #expect(persisted?.count == 1)
        #expect(persisted?.contains { $0.role == .user } == false)
    }

    /// The classification the send loop's catch relies on. URLSession reports
    /// a cancelled request as `URLError(.cancelled)`, not `CancellationError`,
    /// and `AppError.from` reads every NSURLErrorDomain code as an outage — so
    /// the cancelled code has to be recognised before the error is scored.
    @Test func aCancelledRequestIsATeardownNotAnOutage() {
        #expect(ConversationManager.isCancellation(URLError(.cancelled)))
        #expect(ConversationManager.isCancellation(CancellationError()))
        #expect(!ConversationManager.isCancellation(URLError(.notConnectedToInternet)))
        #expect(!ConversationManager.isCancellation(URLError(.timedOut)))
        #expect(!ConversationManager.isCancellation(OpenClawError.parseError))
    }

    /// A turn cancelled after its request may have reached the gateway keeps
    /// its record, closed by a neutral "Cancelled." row. Retry sits on every
    /// user bubble's menu, and it must ask the question again rather than send
    /// a transcript that ENDS on that row — which the providers behind the
    /// gateway read as an answer to continue, not a question to answer.
    @Test func retryingACancelledTurnAsksTheQuestionAgainRatherThanContinuingTheCancelledRow() async {
        let url = PortScratch.historyURL()
        let manager = PortScratch.manager(historyURL: url)
        await manager.sendTextMessage("what time is it")
        manager.messages.removeLast() // Replace the no-gateway answer with a cancellation.
        manager.messages.append(ChatMessage(role: .assistant, content: ConversationManager.cancelledTurnNotice))

        // No gateway address, so this retry fails at the reconnect exit and
        // records that failure — which is fine: what is under test is what the
        // request would have ended on, and that is the row before the ⚠️.
        await manager.retryLastMessage()
        #expect(manager.messages.last?.content == ConversationManager.cancelledTurnNotice)
        await manager.retryLastMessage(confirmedID: manager.messages[1].id)

        let roles = manager.messages.map(\.role)
        #expect(roles == [.system, .user, .assistant])
        #expect(manager.messages[1].content == "what time is it")
        #expect(manager.messages[2].content.hasPrefix("⚠️"))
        #expect(!manager.messages.contains { $0.content == ConversationManager.cancelledTurnNotice })
    }
}

// MARK: - Clearing a card whose session has already gone

/// When the glasses end the device session mid-card, nothing tells the display
/// service; its cached capability is a corpse that throws on every call. The
/// card's auto-clear called `clearDisplay()` on it, and the catch — which
/// checked only the card generation — wrote "Couldn't clear the glasses
/// display", rescheduled itself for five seconds later, and repeated for the
/// rest of the foreground run, with `currentCard` still set for a lens that
/// was showing nothing. The decision below is what the catch now consults;
/// `clear()` itself needs real glasses to run.
struct LensClearFailureTests {

    /// Pins the loop-breaker: a dead session's lens is blank already, so the
    /// failure is treated as success — on the first failure and on a retry
    /// alike, since the retry timer may be what discovers the session went.
    @Test func aClearThatFailsOnADeadSessionTreatsTheLensAsBlank() {
        #expect(GlassesDisplayService.clearFailureDisposition(sessionAlive: false, isRetry: false) == .treatAsBlank)
        #expect(GlassesDisplayService.clearFailureDisposition(sessionAlive: false, isRetry: true) == .treatAsBlank)
    }

    /// A live display that refuses to clear still shows the card, so it is
    /// retried exactly once and then reported — never a third time. Two
    /// attempts every five seconds until something else replaces the card is
    /// the loop; a bound is the fix.
    @Test func aClearThatFailsOnALiveSessionIsRetriedOnceAndThenGivenUp() {
        #expect(GlassesDisplayService.clearFailureDisposition(sessionAlive: true, isRetry: false) == .retryOnce)
        #expect(GlassesDisplayService.clearFailureDisposition(sessionAlive: true, isRetry: true) == .giveUp)
    }
}

// MARK: - Handing the audio session back after an utterance

/// Every utterance activates the non-mixable `.playAndRecord` session
/// implicitly, which pauses whatever else is playing, and only
/// `setActive(false, .notifyOthersOnDeactivation)` tells that app it may
/// resume. Nothing in the app called it: a chat answer read with music on left
/// the music paused for as long as the app stayed in front, and backgrounding
/// did not hand it back either. `speak`'s exit now consults this decision;
/// the deactivation itself is an `AVAudioSession` call a test cannot observe.
@MainActor
struct SpeechSessionReleaseTests {

    /// The case the fix exists for: the utterance is over, nothing else of ours
    /// is inside `speak`, and no recognition loop is running — with or without
    /// a recogniser wired at all.
    @Test func anUtteranceThatEndsWithNothingElseListeningReleasesTheSession() {
        #expect(TextToSpeechService.shouldReleaseSessionAfterSpeaking(speakDepth: 0, listeningMode: .idle))
        #expect(TextToSpeechService.shouldReleaseSessionAfterSpeaking(speakDepth: 0, listeningMode: nil))
    }

    /// A superseding utterance's `stopSpeaking()` resumes the superseded
    /// caller, whose exit runs while the new one is still playing. The depth
    /// it reads is above zero, so it must not pull the session out from under
    /// the voice that replaced it.
    @Test func anUtteranceSupersededByAnotherLeavesTheSessionToTheNewOne() {
        #expect(!TextToSpeechService.shouldReleaseSessionAfterSpeaking(speakDepth: 1, listeningMode: .idle))
        #expect(!TextToSpeechService.shouldReleaseSessionAfterSpeaking(speakDepth: 2, listeningMode: nil))
    }

    /// While a recognition loop is live the tap may be running, and in any
    /// case the loop reclaims the session itself a moment later — releasing
    /// first would resume the music only to cut it again. Every non-idle mode
    /// holds the session; `.idle` is what a stopped or paused loop reads.
    @Test func aLiveRecognitionLoopKeepsTheSession() {
        for mode in [ListeningMode.passiveListening, .wakeWordDetected, .activeListening] {
            #expect(!TextToSpeechService.shouldReleaseSessionAfterSpeaking(speakDepth: 0, listeningMode: mode),
                    "\(mode) released the session under a live loop")
        }
    }
}
