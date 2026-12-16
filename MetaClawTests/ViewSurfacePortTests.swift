import Testing
import Foundation
@testable import MetaClaw

/// Storage that belongs to these tests alone. An `AppSettings` without a store
/// of its own writes the real settings of whoever runs them — these tests are
/// hosted inside MetaClaw.app.
private enum ViewSurfaceScratch {

    @MainActor
    static func settings() -> AppSettings {
        AppSettings(store: UserDefaults(suiteName: "MetaClawTests.viewsurface.\(UUID().uuidString)")!)
    }

    static func user(_ text: String = "what's on my calendar tomorrow") -> ChatMessage {
        ChatMessage(role: .user, content: text)
    }

    static func assistant(_ text: String) -> ChatMessage {
        ChatMessage(role: .assistant, content: text)
    }
}

// MARK: - Which turns Retry is honestly offered on

/// `retryLastMessage()` strips ONE trailing failure marker and re-sends the
/// history as it stands. Unless what remains goes out as a user turn, the
/// request ends on an assistant reply, and the answer that comes back is a
/// continuation appended to the transcript, spoken, and scanned for action
/// tags. Both Retry affordances now ask this before offering themselves.
@MainActor
struct RetryOfferTests {

    /// The defect, at its plainest: a turn that WORKED. Nothing is stripped, so
    /// the re-sent history ends on the assistant's reply.
    @Test func aTurnThatSucceededIsNotOfferedARetry() {
        #expect(!ConversationView.retryWouldReaskLastTurn([
            ViewSurfaceScratch.user(),
            ViewSurfaceScratch.assistant("You have two meetings."),
        ]))
    }

    /// The turn Retry exists for. The `⚠️` row is what `getResponse` records on
    /// a failure, and stripping it leaves the question last.
    @Test func aTurnThatFailedIsOfferedARetry() {
        #expect(ConversationView.retryWouldReaskLastTurn([
            ViewSurfaceScratch.user(),
            ViewSurfaceScratch.assistant("⚠️ Can't reach the gateway server."),
        ]))
    }

    /// The older shape, still in histories written before failures moved to
    /// assistant rows — and the reason this reads the FULL message list rather
    /// than `visibleMessages`, which filters `.system` out.
    @Test func theOlderSystemErrorTrailerCountsToo() {
        #expect(ConversationView.retryWouldReaskLastTurn([
            ViewSurfaceScratch.user(),
            ChatMessage(role: .system, content: "Error: request timed out"),
        ]))
    }

    /// Main strips the cancelled-turn notice too, so cancelling and retrying
    /// must still ask the question again. Pinned here because the predicate is
    /// a copy of `retryLastMessage()`'s and has to stay in step with it.
    @Test func aCancelledTurnIsStillReaskable() {
        #expect(ConversationView.retryWouldReaskLastTurn([
            ViewSurfaceScratch.user(),
            ViewSurfaceScratch.assistant(ConversationManager.cancelledTurnNotice),
        ]))
    }

    @Test func aDeviceReadingIsNeverReplayedByRetry() {
        #expect(!ConversationView.retryWouldReaskLastTurn([
            ViewSurfaceScratch.user("what's the weather"),
            ChatMessage(role: .actionResult, content: "[device output] 18°C"),
        ]))
    }

    @Test func aPhotoRequiresANewCapture() {
        #expect(!ConversationView.retryWouldReaskLastTurn([
            ChatMessage(role: .user, content: "What do you see?", imageData: Data([1])),
            ViewSurfaceScratch.assistant("⚠️ Server unreachable"),
        ]))
    }

    /// Nothing to re-ask, in the two shapes that produce it.
    @Test func anEmptyOrMarkerOnlyHistoryOffersNothing() {
        #expect(!ConversationView.retryWouldReaskLastTurn([]))
        #expect(!ConversationView.retryWouldReaskLastTurn([
            ViewSurfaceScratch.assistant("⚠️ Can't reach the gateway server."),
        ]))
    }

    /// Exactly one marker is stripped, because exactly one is what
    /// `retryLastMessage()` removes. Two failures in a row still leave an
    /// assistant turn last after the strip.
    @Test func onlyTheOneMarkerRetryItselfWouldStripIsStripped() {
        #expect(!ConversationView.retryWouldReaskLastTurn([
            ViewSurfaceScratch.user(),
            ViewSurfaceScratch.assistant("⚠️ Can't reach the gateway server."),
            ViewSurfaceScratch.assistant("⚠️ Can't reach the gateway server."),
        ]))
    }

    /// A history whose newest rows are two assistant replies is never a retry
    /// target, marker or no marker.
    @Test func aSecondAssistantReplyIsNotAQuestion() {
        #expect(!ConversationView.retryWouldReaskLastTurn([
            ViewSurfaceScratch.user(),
            ViewSurfaceScratch.assistant("You have two meetings."),
            ViewSurfaceScratch.assistant("Shall I read them out?"),
        ]))
    }
}

// MARK: - Which failures a chat retry could address

/// The banner's Retry re-sends the chat history and nothing else. The other
/// half of its gate is `RetryOfferTests` above: the pill appears only when both
/// answer yes.
@MainActor
struct BannerRetryEligibilityTests {

    /// The fix. `.speechUnavailable` is the speech RECOGNIZER being
    /// unavailable — its message's own "Try again" means say it again, and the
    /// pill sent a gateway chat turn instead.
    @Test func aRecogniserOutageIsNotSomethingResendingTheHistoryCanFix() {
        #expect(!ErrorBanner.errorIsRetryable(.speechUnavailable))
    }

    /// The constraint on the fix: `.unknown` also carries every gateway-side
    /// failure worth retrying — a timeout, a parse error — so it must stay.
    @Test func gatewaySideFailuresStayRetryable() {
        #expect(ErrorBanner.errorIsRetryable(.networkUnreachable))
        #expect(ErrorBanner.errorIsRetryable(.serverError(502, "bad gateway")))
        #expect(ErrorBanner.errorIsRetryable(.unknown("Request timed out. Check your connection.")))
    }

    /// Unchanged, and listed so a rewrite of the switch cannot quietly widen it.
    @Test func theFailuresThatWereNeverRetryableStillAreNot() {
        #expect(!ErrorBanner.errorIsRetryable(.gatewayNotConfigured))
        #expect(!ErrorBanner.errorIsRetryable(.speechNotAuthorized))
        #expect(!ErrorBanner.errorIsRetryable(.glassesDisconnected))
        #expect(!ErrorBanner.errorIsRetryable(.tooManyErrors))
    }
}

// MARK: - The status dots say their state

/// Green / orange / tertiaryLabel / red was the whole of the encoding: same
/// glyph, same size, same text. VoiceOver announced "Glasses" and the bot name
/// and stopped, and green-vs-orange-vs-red is the classic deuteranope
/// collision.
@MainActor
struct StatusDotAccessibilityTests {

    @Test func everyStateHasWordsOfItsOwn() {
        #expect(StatusDot.stateDescription(for: .connected) == "Connected")
        #expect(StatusDot.stateDescription(for: .connecting) == "Connecting")
        #expect(StatusDot.stateDescription(for: .disconnected) == "Not connected")
        #expect(StatusDot.stateDescription(for: .error) == "Error")
    }

    /// The point of the value is to tell the four apart, so no two may collapse
    /// onto the same string — including `.connecting`, which only the gateway
    /// dot can reach.
    @Test func noTwoStatesAnnounceTheSameThing() {
        let spoken: [String] = [
            StatusDot.stateDescription(for: .connected),
            StatusDot.stateDescription(for: .connecting),
            StatusDot.stateDescription(for: .disconnected),
            StatusDot.stateDescription(for: .error),
        ]
        #expect(Set(spoken).count == spoken.count)
        #expect(spoken.allSatisfy { !$0.isEmpty })
    }
}

// MARK: - The glasses card keeps a way out

/// `.error` is written over whatever the state was, `.connected` included. The
/// card gated its recovery controls on `connectionState.isConnected`, so the
/// state that needed them most was the state that had none: Forget These
/// Glasses disappeared and the single remaining button ran
/// `startRegistration()`, which a registered device answers with
/// `alreadyRegistered` — latched as `.error("Registration failed")` behind an
/// install-the-Meta-AI-app message that misdiagnoses a pairing which is fine.
@MainActor
struct GlassesRecoveryOptionTests {

    /// The dead end, closed. A paired device in `.error` keeps Forget These
    /// Glasses and is offered a reconnect, not a second registration.
    @Test func aPairedDeviceInErrorKeepsItsWayOut() {
        #expect(GlassesStatusView.recoveryOption(
            sdkReady: true,
            connectionState: .error("Callback failed"),
            hasKnownDevice: true
        ) == .paired(linkIsUp: false))
    }

    /// The same dead end by its other route: the SDK's own word that
    /// registration has happened, with the devices stream not yet consulted.
    @Test func theSDKSayingRegisteredIsAlreadyAPairing() {
        #expect(GlassesStatusView.recoveryOption(
            sdkReady: true,
            connectionState: .registered,
            hasKnownDevice: false
        ) == .paired(linkIsUp: false))
        #expect(GlassesStatusView.recoveryOption(
            sdkReady: true,
            connectionState: .deviceFound(deviceName: "Ray-Ban"),
            hasKnownDevice: false
        ) == .paired(linkIsUp: false))
    }

    /// The constraint on the fix: with no pairing, registration is still the
    /// only thing that can make one, so the offer must survive — in `.error`
    /// too, where a registration that genuinely failed lands.
    @Test func unpairedStatesStillOfferRegistration() {
        #expect(GlassesStatusView.recoveryOption(
            sdkReady: true,
            connectionState: .disconnected,
            hasKnownDevice: false
        ) == .register)
        #expect(GlassesStatusView.recoveryOption(
            sdkReady: true,
            connectionState: .error("Registration failed"),
            hasKnownDevice: false
        ) == .register)
    }

    /// Unchanged and load-bearing: `startRegistration()` reaches an accessor
    /// that traps until `configure()` has succeeded, so a card that never got
    /// its SDK up must offer Retry Setup and nothing else — whatever the
    /// connection state says, and whether or not a device was once known.
    @Test func aCardWithNoSDKStillOffersOnlyRetrySetup() {
        #expect(GlassesStatusView.recoveryOption(
            sdkReady: false,
            connectionState: .error("Couldn't start the Meta SDK"),
            hasKnownDevice: true
        ) == .retrySetup)
        #expect(GlassesStatusView.recoveryOption(
            sdkReady: false,
            connectionState: .disconnected,
            hasKnownDevice: false
        ) == .retrySetup)
    }

    /// A live link is still the connected card, checked before the SDK gate
    /// exactly as the view checked it.
    @Test func aLiveLinkIsStillTheConnectedCard() {
        #expect(GlassesStatusView.recoveryOption(
            sdkReady: true,
            connectionState: .connected(deviceName: "Ray-Ban"),
            hasKnownDevice: true
        ) == .paired(linkIsUp: true))
    }
}

// MARK: - The shutter flash means a shutter fired

/// The Capture button played its white confirmation flash unconditionally, at
/// tap time, before the capture could resolve — and the "Last Photo" card below
/// went on showing the previous photo, so a refused capture actively read as a
/// successful one. `capturePhoto()` is synchronous and reports a refusal only
/// by writing `lastError`, so reading it straight after the call is how the
/// button knows.
@MainActor
struct CaptureFlashTests {

    /// The prefixes are matched against sentences the manager writes, so the
    /// manager writes one here rather than the test asserting against a copy.
    /// This fails if `capturePhoto()`'s refusal is reworded past the prefix.
    @Test func aRefusedCaptureIsRecognisedFromTheManagersOwnSentence() {
        let manager = GlassesConnectionManager()
        #expect(manager.lastError == nil)
        // No stream and not streaming: the guard refuses before the SDK is
        // touched, which is the commonest refusal the button can produce.
        manager.capturePhoto()
        #expect(manager.lastError != nil)
        #expect(GlassesStatusView.isCaptureFailure(manager.lastError))
    }

    @Test func bothRefusalsSuppressTheFlash() {
        #expect(GlassesStatusView.isCaptureFailure(
            "Start the camera stream before taking a photo."
        ))
        #expect(GlassesStatusView.isCaptureFailure(
            "Photo capture failed. Make sure the stream is active and glasses are connected."
        ))
    }

    /// The constraint on the fix: a shutter that fired must still flash. An
    /// unrelated message left on the banner — a permission denial, a stream
    /// error — is not this button's refusal and must not be read as one, or the
    /// fix would trade a false success for a permanent false failure.
    @Test func anUnrelatedFailureIsNotThisButtonsRefusal() {
        #expect(!GlassesStatusView.isCaptureFailure(nil))
        #expect(!GlassesStatusView.isCaptureFailure(
            "Camera permission denied. Enable it in the Meta AI app."
        ))
        #expect(!GlassesStatusView.isCaptureFailure(
            "Glasses hinges are closed. Open them to use the camera."
        ))
        #expect(!GlassesStatusView.isCaptureFailure(
            "Glasses disconnected during streaming."
        ))
    }
}

// MARK: - The name the chat tab is labelled with

/// `ContentView` labels the first tab `settings.botName`, and clearing the Bot
/// Name field in Settings is reachable. The guarantee that the read is never
/// blank lives in `AppSettings` — every consumer of the name depends on it, the
/// wake-word needle most of all — so this pins the property the tab label
/// consumes rather than adding a second rule at the view.
@MainActor
struct BotNameConsumerTests {

    @Test func clearingTheFieldStillLeavesTheChatTabALabel() {
        let settings = ViewSurfaceScratch.settings()
        settings.botName = "Vision"
        #expect(settings.botName == "Vision")

        // The field being selected-all and deleted, mid-edit.
        settings.botName = ""
        #expect(!settings.botName.isEmpty)
        #expect(settings.botName == "Nova")

        settings.botName = "   "
        #expect(settings.botName == "Nova")
    }

    /// The other half of the guarantee, and the reason it is a resolved READ
    /// rather than a normalising write: the field must keep what the user
    /// typed, so deleting the last character does not snap "Nova" back into
    /// the box under their cursor.
    @Test func theFieldItselfKeepsWhatWasTyped() {
        let settings = ViewSurfaceScratch.settings()
        settings.botName = ""
        #expect(settings.botNameRaw.isEmpty)
        #expect(settings.botName == "Nova")
    }
}
