import Foundation
import Testing
@testable import MetaClaw

// MARK: - A discarded session takes its camera with it

/// `ensureStartedSession` retires a session and clears `deviceSession` on
/// several paths, and none of them touched the camera. Nothing else would:
/// `releaseFinishedSession` opens with an identity guard the cleared property
/// fails. So the stream stayed installed on dead hardware and
/// `releaseSessionIfIdle`, which requires `stream == nil`, never passed again.
@MainActor
struct OrphanedStreamTests {

    @Test("Discarding the session the camera was added to orphans its stream")
    func discardingTheCamerasSessionOrphansItsStream() {
        let discarded = StubReview7Session()
        #expect(GlassesConnectionManager.streamOrphanedByDiscard(
            cameraSession: discarded, discarded: discarded))
    }

    /// The constraint on the fix: the removal must never reach a stream some
    /// other session carries — a replacement installed while the discard was
    /// in flight is live hardware with a live camera on it.
    @Test("A stream on a replacement session, or no camera at all, is left alone")
    func aStreamOnAnotherSessionIsLeftAlone() {
        let discarded = StubReview7Session()
        let replacement = StubReview7Session()
        #expect(!GlassesConnectionManager.streamOrphanedByDiscard(
            cameraSession: replacement, discarded: discarded))
        #expect(!GlassesConnectionManager.streamOrphanedByDiscard(
            cameraSession: nil, discarded: discarded))
    }
}

// MARK: - What a still-stopping session says, and when it says nothing

/// The settle wait returned a bare `false` for a refusal AND for its own
/// cancellation, and the caller wrote "still shutting down" for either. A
/// reading sequence that a clear or a newer answer cancels mid-attach is the
/// caller going away, not the glasses refusing — the same rule
/// `startFailureMessage` already keeps.
@MainActor
struct SettleOutcomeTests {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("A cancelled settle writes nothing")
    func aCancelledSettleWritesNothing() {
        #expect(GlassesConnectionManager.settleFailureMessage(.cancelled) == nil)
        #expect(GlassesConnectionManager.settleFailureMessage(.settled) == nil)
    }

    /// The refusal is bounded — the debt expires at thirty seconds and the next
    /// attempt goes through — and a bounded refusal that does not name its
    /// bound reads as a dead lens.
    @Test("A refusal says how long it has left, and the caller writes exactly that")
    func aRefusalSaysHowLongItHasLeft() {
        let refusal = GlassesConnectionManager.settleRefusal(
            retiredAt: now.addingTimeInterval(-8), now: now, giveUp: 30)
        #expect(refusal.contains("about 22 seconds"))
        #expect(!refusal.contains("Give it a moment"))
        #expect(GlassesConnectionManager.settleFailureMessage(.refused(refusal)) == refusal)
    }

    @Test("The count never reads zero, and the generic line is only for an unknown start")
    func theCountNeverReadsZero() {
        let late = GlassesConnectionManager.settleRefusal(
            retiredAt: now.addingTimeInterval(-45), now: now, giveUp: 30)
        #expect(late.contains("about 1 second."))
        #expect(!late.contains("1 seconds"))
        let unknown = GlassesConnectionManager.settleRefusal(retiredAt: nil, now: now, giveUp: 30)
        #expect(unknown.contains("still shutting down"))
    }
}

// MARK: - A page breaks only at a real sentence end

/// Any "." past the halfway mark used to count as a sentence end, so a page
/// could stop inside "$1,234.56" or "4.30" and hold a finished-looking
/// sentence with the wrong number in it for a whole dwell.
@MainActor
struct LensPageBreakTests {

    private func collapsed(_ text: String) -> String {
        text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    @Test("A page never ends inside a decimal")
    func aPageNeverEndsInsideADecimal() {
        let text = "I checked your accounts just now. After the transfer from savings went through this morning without any trouble at all, your checking balance is now $1,234.56 after the rent payment cleared on Monday morning and the gym membership came out on Tuesday afternoon as usual."
        let paged = GlassesDisplayService.paginate(text)
        #expect(paged.pages.count == 2)
        #expect(paged.pages.first?.contains("$1,234.56") == true)
        #expect(!paged.pages.contains { $0.hasSuffix("$1,234.") || $0.hasPrefix("56") })
        // Nothing lost or repeated at the boundary.
        #expect(paged.pages.joined(separator: " ") == collapsed(text))
    }

    @Test("An earlier sentence end wins over a decimal point")
    func anEarlierSentenceEndWinsOverADecimalPoint() {
        let text = "Priya wanted you to know that the design review with the whole product team was moved to a different room earlier today. It now starts at 4.30 in the large conference room on the third floor, and she asked everyone to bring the latest mockups."
        let pages = GlassesDisplayService.paginate(text).pages
        #expect(pages.count == 2)
        #expect(pages.first?.hasSuffix("earlier today.") == true)
        #expect(pages.last?.hasPrefix("It now starts at 4.30") == true)
    }

    /// The window can end exactly on the mark; only the text beyond it says
    /// whether a space or a digit comes next.
    @Test("The character after the mark is read past the window")
    func theCharacterAfterTheMarkIsReadPastTheWindow() {
        let decimal: Substring = "one two three four five 1.5 is the value"
        let cut = GlassesDisplayService.pageBreak(in: decimal.prefix(26), of: decimal)
        #expect(decimal[..<cut] == "one two three four five")

        let sentence: Substring = "one two three four five six. Seven eight"
        let end = GlassesDisplayService.pageBreak(in: sentence.prefix(28), of: sentence)
        #expect(sentence[end...] == "Seven eight")
    }

    @Test("Questions and exclamations still end a page")
    func questionsAndExclamationsStillBreak() {
        for mark in ["Is that right?", "That is great!"] {
            let text = String(repeating: "word ", count: 25) + mark + " "
                + String(repeating: "more ", count: 30)
            let pages = GlassesDisplayService.paginate(text).pages
            #expect(pages.first?.hasSuffix(mark) == true, "\(mark)")
        }
    }
}

// MARK: - A page stands down at the claim

/// The reading sequence checked the generation before it began sending a
/// page, but a page whose display had to be re-attached spent seconds in
/// `send` before it claimed. A clear in that window, or a newer answer that
/// was still attaching, was never consulted again.
@MainActor
struct ReadingSequenceClaimTests {

    @Test("A page still owns the lens while nothing has moved")
    func aPageStillOwnsTheLensWhileNothingHasMoved() {
        #expect(GlassesDisplayService.sequenceStillOwnsTheLens(
            request: 3, currentRequest: 3, owned: 10, currentGeneration: 10))
    }

    /// A clear, a teardown, or a card that has already claimed all move the
    /// generation.
    @Test("A clear or a newer card ends the sequence at the claim")
    func aClearOrANewerCardEndsTheSequenceAtTheClaim() {
        #expect(!GlassesDisplayService.sequenceStillOwnsTheLens(
            request: 3, currentRequest: 3, owned: 10, currentGeneration: 11))
    }

    /// A newer answer that has been asked for but has not claimed yet has
    /// every right to the lens — the rule page one already keeps.
    @Test("A newer answer still attaching ends it too")
    func aNewerAnswerStillAttachingEndsItToo() {
        #expect(!GlassesDisplayService.sequenceStillOwnsTheLens(
            request: 3, currentRequest: 4, owned: 10, currentGeneration: 10))
    }
}

// MARK: - A pair bound before its handle resolved is asked again

/// The re-ask is new code on paths that run for everyone — every reply, every
/// visit to the Glasses tab — and `Wearables.shared` traps until `configure()`
/// has succeeded, which is exactly the state a phone without the Meta AI app
/// is left in. The binding half needs a real device; the half that has to hold
/// on every phone is that it touches nothing when there is nothing to ask.
@MainActor
struct DisplaySupportReReadTests {

    @Test("Asking again with no SDK touches nothing")
    func askingAgainWithNoSDKTouchesNothing() {
        let manager = GlassesConnectionManager()
        #expect(!manager.resolveDisplaySupport())
        #expect(!manager.displaySupportKnown)
        #expect(!manager.supportsDisplay)
        #expect(manager.lastError == nil)
        #expect(manager.connectionState == .disconnected)
    }

    /// `showAnswer` now asks before refusing, so the ordinary reply on a phone
    /// with no glasses goes through the re-ask first. It must still be the
    /// quiet no-op it was: no card, no error on either surface.
    @Test("A reply with no glasses is still refused quietly")
    func aReplyWithNoGlassesIsStillRefusedQuietly() async {
        let manager = GlassesConnectionManager()
        let display = GlassesDisplayService(glasses: manager)
        let shown = await display.showAnswer("The meeting moved to three.", title: "Calendar")
        #expect(!shown)
        #expect(display.currentCard == nil)
        #expect(display.lastError == nil)
        #expect(manager.lastError == nil)
    }
}

/// Stand-in for the SDK session type, compared only by identity.
/// `DeviceSession` is a final class with no public initialiser.
private final class StubReview7Session {}
