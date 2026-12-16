import Foundation
import Testing
@testable import ClawLens

// ============================================================================
// MARK: - What the active capture does with an error
// ============================================================================

/// The single decision that separates "this capture failed" from "the
/// recognizer cannot run at all". Everything downstream hangs off it: a
/// failure is scored against the three-strike cutoff that writes
/// `handsFreeModeEnabled = false` to UserDefaults, and the user has no way to
/// know that only re-enabling dictation would have helped.
@MainActor
struct ActiveCaptureErrorTests {

    private func af(_ code: Int) -> NSError {
        NSError(domain: "kAFAssistantErrorDomain", code: code)
    }

    /// The fix. These three codes are the recognizer refusing to run — 1101 is
    /// what an on-device request gets while the locale's assets are still
    /// downloading, 1107 and 203 are the switched-off and torn-down variants.
    @Test func theCodesThatMeanTheRecognizerCannotRunAreNotOrdinaryFailures() {
        #expect(SpeechRecognitionService.activeErrorDisposition(af(1101)) == .dictationUnavailable)
        #expect(SpeechRecognitionService.activeErrorDisposition(af(1107)) == .dictationUnavailable)
        #expect(SpeechRecognitionService.activeErrorDisposition(af(203)) == .dictationUnavailable)
    }

    /// The arm that already existed has to keep its meaning: 216 is the
    /// ORDINARY end of a capture (stopListening cancels the task), and it
    /// returns the transcript so far. Classified as a refusal it would throw
    /// away every command the user actually spoke.
    @Test func cancellationKeepsItsTranscriptReturningArm() {
        #expect(SpeechRecognitionService.activeErrorDisposition(af(216)) == .cancelled)
    }

    /// The constraint on the fix. Anything not named still reaches the caller
    /// unchanged — the same numbers in another domain being entirely different
    /// errors. 1110 ("no speech detected") is normal in the passive loop and,
    /// on the active path, now an empty transcript rather than a failure
    /// counted toward the hands-free cutoff (VoiceReview7PortTests) — still
    /// NOT a claim that dictation is off.
    @Test func everythingElseStillReachesTheCallerUnchanged() {
        #expect(SpeechRecognitionService.activeErrorDisposition(af(1110)) == .noSpeech)
        #expect(SpeechRecognitionService.activeErrorDisposition(af(4)) == .failure)
        #expect(SpeechRecognitionService.activeErrorDisposition(
            NSError(domain: "com.apple.coreaudio.avfaudio", code: 1101)) == .failure)
        #expect(SpeechRecognitionService.activeErrorDisposition(
            NSError(domain: NSURLErrorDomain, code: 203)) == .failure)
    }

    /// The other half of the same fix, at the manager's end: the refusal is
    /// REPORTED, never COUNTED. `isDictationUnavailable` is what the phase-3
    /// catch asks before it reaches `consecutiveErrors += 1`.
    @Test func aRecognizerThatCannotRunIsReportedRatherThanScored() {
        #expect(ConversationManager.isDictationUnavailable(DictationError.unavailable))
        // Nothing else may take that exit — each of these is a real failure
        // and has to keep counting.
        #expect(!ConversationManager.isDictationUnavailable(CancellationError()))
        #expect(!ConversationManager.isDictationUnavailable(SpeechError.recognizerUnavailable))
        #expect(!ConversationManager.isDictationUnavailable(SpeechError.notAuthorized))
        #expect(!ConversationManager.isDictationUnavailable(
            NSError(domain: "kAFAssistantErrorDomain", code: 1101)))
    }

    /// The point of raising a type of its own: the banner has to name the
    /// switch. `AppError.from` has no branch for `DictationError`, so it lands
    /// on `.unknown(localizedDescription)` and carries the sentence verbatim —
    /// where a `SpeechError` case would have become "Speech recognition is
    /// temporarily unavailable. Try again.", which is advice that never works.
    @Test func theBannerNamesTheSwitchTheUserHasToFlip() {
        let message = AppError.from(DictationError.unavailable).userMessage
        #expect(message.contains("Enable Dictation"))
        #expect(!message.contains("Try again."))
    }
}

// ============================================================================
// MARK: - The needle the wake matcher is armed with
// ============================================================================

/// An empty bot name is reachable (clearing the Bot Name field persists ""
/// per keystroke, and a stored "" is not nil) and its failure mode is silence:
/// no error, no banner, a hot mic and a status line reading `Say ""...`.
@MainActor
struct WakeWordNeedleTests {

    /// The fix: whatever comes in, what the matcher is armed with can match.
    @Test func anEmptyNameIsReplacedByOneThatCanActuallyFire() {
        #expect(SpeechRecognitionService.effectiveWakeWord("") == "Nova")
        #expect(SpeechRecognitionService.effectiveWakeWord("   ") == "Nova")
        #expect(SpeechRecognitionService.effectiveWakeWord("\n\t ") == "Nova")
    }

    /// The constraint. A name the user really typed is passed through
    /// UNCHANGED, spaces included — trimming it here would widen what the
    /// matcher accepts, which is a different decision than refusing a needle
    /// that cannot match at all.
    @Test func aNameTheUserTypedIsPassedThroughUntouched() {
        #expect(SpeechRecognitionService.effectiveWakeWord("Friday") == "Friday")
        #expect(SpeechRecognitionService.effectiveWakeWord("Nova Two") == "Nova Two")
        #expect(SpeechRecognitionService.effectiveWakeWord(" Friday ") == " Friday ")
    }

    /// Why the empty case is deafness rather than an oddity: Foundation's
    /// `range(of:)` answers nil for an empty search string, so the matcher in
    /// `runOnePassiveSession` is false for EVERY transcript. The second line
    /// is the one the fix has to make true.
    @Test func theMatcherAnEmptyNeedleWouldHaveArmedCouldNeverHaveFired() {
        let heard = "Hey Nova, what time is it"
        #expect(!heard.localizedCaseInsensitiveContains(""))
        #expect(heard.localizedCaseInsensitiveContains(
            SpeechRecognitionService.effectiveWakeWord("")))
    }
}

// ============================================================================
// MARK: - Stop phrases against a recognizer that adds punctuation
// ============================================================================

/// `startListening` sets `request.addsPunctuation = true`; every configured
/// stop phrase is an unpunctuated literal. Both ends of that mismatch are
/// pinned here: the suffix test that ends the capture, and the strip that
/// decides what is actually sent to the gateway.
@MainActor
struct StopPhrasePunctuationTests {

    private let phrases = ["send chat", "end chat", "message complete", "stop chat"]

    @Test func aPunctuatedStopPhraseStillEndsTheCapture() {
        #expect(SpeechRecognitionService.transcriptEndsWithStopPhrase(
            "Text Sarah I'll be late, send chat.", stopPhrases: phrases))
        #expect(SpeechRecognitionService.transcriptEndsWithStopPhrase(
            "that's everything, message complete?", stopPhrases: phrases))
        // And the unpunctuated case it always handled.
        #expect(SpeechRecognitionService.transcriptEndsWithStopPhrase(
            "remind me at five send chat", stopPhrases: phrases))
    }

    /// The constraint: trimming the tail must not turn a suffix test into
    /// `contains`, and the empty-phrases guard still has to hold the passive
    /// loop (which configures none) out of the early finish.
    @Test func aPhraseThatIsNotTheTailStillDoesNotEndAnything() {
        #expect(!SpeechRecognitionService.transcriptEndsWithStopPhrase(
            "send chat is what I say when I'm done talking", stopPhrases: phrases))
        #expect(!SpeechRecognitionService.transcriptEndsWithStopPhrase(
            "what time is it?", stopPhrases: phrases))
        #expect(!SpeechRecognitionService.transcriptEndsWithStopPhrase(
            "remind me at five send chat.", stopPhrases: []))
    }
}

/// The half the user actually sees. A stop phrase that is not matched is also
/// not stripped, so the control phrase spoken to END the message is sent to
/// the gateway INSIDE it.
@MainActor
struct TriggerWordStrippingTests {

    private func strip(_ s: String, botName: String = "Nova") -> String {
        ConversationManager.stripTriggerWords(s, botName: botName)
    }

    /// The behaviour the fix exists for.
    @Test func aPunctuatedStopPhraseComesOffTheCommand() {
        #expect(strip("Nova, text Sarah I'll be late, send chat.")
                == "text Sarah I'll be late,")
        #expect(strip("remind me at five, end chat!") == "remind me at five,")
    }

    /// The constraint that keeps the trim out of the user's own words: the
    /// punctuation-trimmed tail is what the SUFFIX TEST is measured against,
    /// and it is written back only when a phrase actually matched. A command
    /// with no stop phrase keeps its "?" exactly as dictated.
    @Test func theUsersOwnPunctuationSurvivesACommandWithNoStopPhrase() {
        #expect(strip("Nova, what time is it?") == "what time is it?")
        #expect(strip("Nova, remind me at five...") == "remind me at five...")
    }

    /// The remediation, pinned. The tail is trimmed to FIND the phrase, and
    /// the matched branch then slices `cleaned` out of it — so a two-sided
    /// trim deleted the opening quote of the user's own text on every command
    /// that ended in a stop phrase, while leaving the closing one.
    @Test func punctuationTheUserDictatedAtTheFrontIsNotEatenByTheStopPhrase() {
        #expect(strip("\"On my way\", send chat.") == "\"On my way\",")
    }

    /// The offset is measured on one string and the slice taken out of
    /// another only if those are the same string. They were not: a transcript
    /// with a trailing space matched on the trimmed copy and was cut on the
    /// untrimmed one, leaving half the stop phrase in the command.
    @Test func aTrailingSpaceDoesNotLeaveHalfTheStopPhraseBehind() {
        #expect(strip("remind me at five send chat  ") == "remind me at five")
        #expect(strip("  Nova, remind me at five send chat  ") == "remind me at five")
    }

    /// The pre-existing behaviour the rewrite must not disturb.
    @Test func theWakeWordStillComesOffTheFrontAndOnlyTheFront() {
        #expect(strip("Nova, what time is it") == "what time is it")
        #expect(strip("nova what time is it") == "what time is it")
        #expect(strip("ask Nova what time is it") == "ask Nova what time is it")
        #expect(strip("Friday, what time is it", botName: "Friday") == "what time is it")
        #expect(strip("Nova, send chat").isEmpty)
    }
}
