import Foundation
import MWDATCore
import MWDATDisplay

// This file deliberately does NOT import SwiftUI, and must not start.
// MWDATDisplay declares its own `Text`, `Button`, `Image` and `Icon`, every one
// of which collides with SwiftUI's. Keeping the whole card DSL in one
// SwiftUI-free file means the builders below read unqualified and no view has
// to disambiguate anything.

/// Puts the assistant's finished reply on the glasses lens, alongside speech.
///
/// `Display.send(_:)` REPLACES everything on the lens on each call — there is
/// no append, no stack, no scrollback and no way for the wearer to scroll. That
/// single fact shapes the whole file: a reply longer than one card is delivered
/// as a sequence of pages that replace each other on a reading-speed timer, and
/// the last one clears itself so a stale answer does not sit in someone's
/// vision indefinitely.
///
/// Everything here is best-effort. The caller speaks the same reply regardless,
/// so a lens that is absent, busy, hot or simply refusing costs the user
/// nothing but the card.
@Observable
final class GlassesDisplayService {

    /// Nil until the display capability is attached; nil again after teardown.
    @ObservationIgnored private var display: Display?
    @ObservationIgnored private weak var glasses: GlassesConnectionManager?

    /// What is currently on the lens, so the Glasses tab can say so.
    private(set) var currentCard: String?
    /// The last lens failure worth showing. Cleared by the next successful send.
    private(set) var lastError: String?

    /// Whether this hardware has a lens at all. Plain (non-display) glasses are
    /// the common case and must stay completely silent.
    var isAvailable: Bool { glasses?.supportsDisplay == true }

    // MARK: - Bookkeeping

    /// Clears the lens once the answer has had its time, so a stale card does
    /// not stay in the wearer's vision. Cancelled and replaced on each new card.
    @ObservationIgnored private var autoClearTask: Task<Void, Never>?

    /// Renders pages two onward, outside the caller's turn. See `showAnswer`.
    @ObservationIgnored private(set) var pageTask: Task<Void, Never>?

    /// Bumped on every card that reaches the lens and on every clear.
    ///
    /// This is the ownership token for the surface. A scheduled clear, a page in
    /// a sequence and a send that is still failing all capture it and compare
    /// before acting, so work about a card that has already been replaced
    /// abandons itself instead of reaching through and wiping a newer one. It is
    /// claimed immediately BEFORE the send, not after the acknowledgement:
    /// two sends in flight would otherwise snapshot the same number and the
    /// slower one's success would clobber the live card.
    @ObservationIgnored private var cardGeneration = 0

    /// Bumped once per `showAnswer` call, at entry.
    ///
    /// `cardGeneration` cannot cover the window this does. Attaching the
    /// capability can take seconds (see `startWindow`), and during it nothing
    /// has been claimed — so two answers can both be inside `send` with neither
    /// having touched the generation. Page one carries a `stillWanted` closure
    /// built from this, checked at the last instant before the claim, so an
    /// answer that was overtaken while it was attaching walks away rather than
    /// painting over the newer one.
    @ObservationIgnored private var answerRequest = 0

    @ObservationIgnored private var stateToken: (any AnyListenerToken)?

    /// DAT reports .starting asynchronously. Start the timeout when we call
    /// start() so two senders share one wait even before the first transition.
    /// Expiry also lets us recover if the glasses never acknowledge the request.
    @ObservationIgnored private var startRequestedAt: Date?

    /// The shared session this capability was attached to. A `Display` outlives
    /// its session as a dead object and nothing on it says so, so comparing
    /// identity against the manager's current session is how we find out.
    @ObservationIgnored private var attachedSessionID: ObjectIdentifier?

    /// How long one capability handshake is given to land, measured from when
    /// the start was REQUESTED rather than from each send. Anchoring it to the
    /// request means a second card arriving mid-handshake waits out the
    /// remainder instead of stacking a fresh full timeout; past the window the
    /// start is treated as refused and the capability is re-attached.
    ///
    /// One constant on purpose. Two — a reuse window and a slightly shorter
    /// wait — would leave a dead band between them where `ensureDisplay` hands
    /// back a capability it still calls pending while the readiness wait has
    /// already given up on it, so a card lands with no wait at all and fails
    /// moments before a perfectly healthy handshake would have completed.
    private static let startWindow: TimeInterval = 9

    /// Whether a requested start could still plausibly be in flight.
    private var isStartPending: Bool {
        guard let startRequestedAt else { return false }
        return Date().timeIntervalSince(startRequestedAt) < Self.startWindow
    }

    @ObservationIgnored private weak var settings: AppSettings?
    @ObservationIgnored private var queuedAnswer: Task<Void, Never>?
    @ObservationIgnored var renderPageForTesting: ((String) -> Void)?
    @ObservationIgnored var waitForPageForTesting: (() async -> Void)?

    init(glasses: GlassesConnectionManager, settings: AppSettings? = nil) {
        self.glasses = glasses
        self.settings = settings
        glasses.lensService = self
        settings?.lensRevoked = { [weak self] in self?.revokeOutput() }
    }

    /// Bind the reply before scheduling it. A pair change while the task is
    /// queued must never transfer an old answer to the new glasses.
    func enqueueAnswer(_ body: String, title: String?) {
        guard let selection = glasses?.selectionGeneration, mayDisplay(on: selection) else { return }
        let request = answerRequest
        queuedAnswer?.cancel()
        queuedAnswer = Task { [weak self] in
            guard let self, self.answerRequest == request, self.mayDisplay(on: selection) else { return }
            await self.showAnswer(body, title: title)
        }
    }

    private func mayDisplay(on selection: Int) -> Bool {
        !Task.isCancelled && settings?.showRepliesOnLens == true
            && glasses?.ownsSelection(selection) == true
    }

    private func cancelAnswers() {
        answerRequest &+= 1
        queuedAnswer?.cancel()
        queuedAnswer = nil
        pageTask?.cancel()
        pageTask = nil
    }

    private func revokeOutput() {
        cancelAnswers()
        autoClearTask?.cancel()
        cardGeneration &+= 1
        let generation = cardGeneration
        currentCard = nil
        guard let display else { return }
        // Clear only the capability that was visible when permission ended.
        // Even an immediate re-enable cannot resume its reading sequence.
        Task { [weak self] in
            guard let self, self.display === display, self.cardGeneration == generation else { return }
            do { try await display.clearDisplay() }
            catch {
                if self.cardGeneration == generation {
                    self.lastError = "Could not clear the glasses display."
                }
            }
            guard self.display === display, self.cardGeneration == generation else { return }
            self.dropCapability(display)
        }
    }

    // MARK: - Capability lifecycle

    /// Idempotent: attaches the display capability to the shared device session
    /// and starts it. Returns nil on hardware with no lens, which is the normal
    /// case and must stay silent rather than surfacing an error.
    private func ensureDisplay(stillWanted: @MainActor () -> Bool) async -> Display? {
        guard stillWanted() else { return nil }
        // Cached by VALIDITY, not existence. A Display bound to a session that
        // has since died throws on every send, and handing it back here would
        // make that permanent — the lens would stay blank for the rest of the
        // app run. Drop a stale capability and fall through to re-attach.
        if let display {
            if display.state == .started, sessionStillAlive {
                startRequestedAt = nil          // the handshake landed
                return display
            }
            // Still plausibly coming up: reuse it rather than cancelling the
            // start it is waiting on — but only while the session it is bound
            // to still exists. A capability whose session died before its
            // acknowledgement can never come up, and pinning it here is exactly
            // how the HUD wedges.
            if isStartPending, sessionStillAlive { return display }
            // `releasingSession: false` because we re-attach on the very next
            // lines. Releasing here would hand the session to the manager's
            // idle check, which stops it since nothing is attached for that
            // instant — and then the re-attach has to build a new one, adding a
            // session create plus its start wait to every single card and
            // blinking the camera's session along with it.
            dropCapability(display, releasingSession: false)
        }
        guard let glasses, glasses.supportsDisplay else {
            // Two very different situations, and only one is news. "This
            // hardware has no lens" is a legitimate no-op and stays silent;
            // "we have not resolved the device yet" is a temporary state the
            // next reply will retry out of. Neither is worth an error on screen.
            return nil
        }
        guard let session = await glasses.sharedSession() else { return nil }
        guard stillWanted(), glasses.activeSessionID == ObjectIdentifier(session) else {
            if settings?.showRepliesOnLens != true { glasses.releaseSessionIfIdle(expected: session) }
            return nil
        }
        // Re-entrancy: two concurrent sends could both pass the cache check
        // above before either attached. The loser's `addDisplay` then throws
        // `.capabilityAlreadyActive` and its failure path would detach — which
        // stops the shared session under the winner. Everything from here to
        // the assignment below is synchronous, so one re-check after the await
        // closes the window.
        //
        // The start request can precede the first .starting event.
        if let display, display.state == .started || isStartPending {
            return display
        }
        do {
            let display = try session.addDisplay()
            // Observe before starting so a quick acknowledgement is visible.
            //
            // Stamped with the capability it speaks for, because a dropped
            // capability's listener outlives the drop (cancellation is
            // asynchronous). A straggler `.started` from capability A must not
            // clear the pending stamp belonging to its REPLACEMENT B: the next
            // card would then read B as stopped with nothing pending and stop a
            // handshake that was perfectly healthy. An ObjectIdentifier keeps
            // the listener from retaining the capability.
            let capability = ObjectIdentifier(display)
            cancel(stateToken)       // the previous capability's listener, if any
            stateToken = display.statePublisher.listen { [weak self] state in
                guard state == .started else { return }
                Task { @MainActor [weak self] in
                    // The handshake landed, FOR THIS CAPABILITY. Only the
                    // positive signal is acted on: whether this publisher
                    // replays its current value on subscribe is undocumented,
                    // and a replayed `.stopped` — which every fresh capability
                    // reads — would otherwise condemn a display that is merely
                    // still coming up.
                    guard let self, let current = self.display,
                          ObjectIdentifier(current) == capability else { return }
                    self.startRequestedAt = nil
                }
            }
            display.start()          // returns immediately; the transition is async
            self.display = display
            startRequestedAt = Date()
            attachedSessionID = ObjectIdentifier(session)
            glasses.displayAttached = true
            return display
        } catch {
            lastError = "Could not use the glasses display: \(error.description)"
            // Nothing attached — let the manager drop the session we just
            // started, if the camera is not using it either.
            startRequestedAt = nil
            attachedSessionID = nil
            glasses.displayDetached()
            return nil
        }
    }

    /// Whether the session this capability was attached to is still the
    /// manager's current one. Every teardown path there nils the session, so
    /// this is derived truth rather than another flag to keep in sync.
    private var sessionStillAlive: Bool {
        guard let attachedSessionID else { return false }
        return glasses?.activeSessionID == attachedSessionID
    }

    /// Stop and forget the current capability, resetting every piece of state
    /// that describes it. One place, so no drop path can leave half of it
    /// behind — which is precisely how a stale pending stamp outlives its
    /// display.
    ///
    /// `expected` is the capability the CALLER was working with. Pass it from
    /// anywhere that has suspended since it last looked: a concurrent send can
    /// legitimately have installed a replacement by then, and tearing down
    /// whatever happens to be current would cancel that fresh capability's
    /// in-flight start and retire the session under it.
    ///
    /// `releasingSession: false` keeps the shared session alive for a caller
    /// that is about to re-attach immediately — see `ensureDisplay`. The flag is
    /// written directly rather than through `displayDetached()` precisely so the
    /// manager's idle-release check does NOT run.
    ///
    /// And `releasingSession: true` only ever means the session THIS capability
    /// was attached to. The failed-send path below suspends across a device
    /// round-trip before it gets here, and the manager's release runs against
    /// whatever is installed when it lands — so without the ownership read
    /// below, a teardown could retire a REPLACEMENT session that a camera start
    /// had built in the meantime.
    private func dropCapability(_ expected: Display? = nil, releasingSession: Bool = true) {
        if let expected, display !== expected { return }
        // Read before `attachedSessionID` is cleared below.
        let ownsSharedSession = sessionStillAlive
        cancel(stateToken)
        stateToken = nil
        display?.stop()
        display = nil
        startRequestedAt = nil
        attachedSessionID = nil
        if releasingSession, ownsSharedSession {
            glasses?.displayDetached()
        } else {
            // Either the caller is re-attaching in a moment, or the session we
            // belonged to is already somebody else's problem. Say our
            // capability is gone and leave the release to whoever holds it now.
            glasses?.displayAttached = false
        }
    }

    /// Cancel a listener token by VALUE. Cancellation is async and dropping the
    /// token does not deregister the listener, so this cannot be inlined into a
    /// synchronous teardown — and it must capture the token here rather than
    /// re-read a property a later attach may already have replaced.
    private func cancel(_ token: (any AnyListenerToken)?) {
        guard let token else { return }
        Task { await token.cancel() }
    }

    // MARK: - Teardown

    /// How long backgrounding gives the lens to go blank before we let the
    /// capability go anyway.
    ///
    /// `clearDisplay()` is acknowledged content and the SDK bounds that
    /// acknowledgement at five seconds — but the wait is not cancellable, so no
    /// amount of cancelling the task around it shortens it by a millisecond.
    /// Five seconds is most of the grace iOS gives a backgrounding app, which is
    /// why it cannot be spent ahead of releasing the session. Glasses that are
    /// actually there acknowledge in tens of milliseconds; anything slower than
    /// this budget is a link that has already gone.
    private static let backgroundClearBudget: TimeInterval = 1.5

    /// True while a background clear is still out at the glasses. The wait below
    /// polls this rather than awaiting the clear task, because awaiting the task
    /// cannot be given up on either — that would put back the full five-second
    /// acknowledgement this budget exists to cap.
    @ObservationIgnored private var backgroundClearInFlight = false

    /// Background teardown: give the lens a moment to go blank, then let the
    /// capability go — but only if the app is still backgrounded by then.
    ///
    /// The clear is BOUNDED here rather than plainly awaited, and `teardown()`
    /// runs whether it landed or not. `teardown()` is the only thing that ever
    /// releases the device session, so sequencing it behind the acknowledgement
    /// meant glasses walking out of range in the same second the app
    /// backgrounded burned the whole grace period waiting for an answer that was
    /// never coming — and the app suspended still holding a started session and
    /// the Bluetooth link. A stale card on a lens nobody is looking at is a
    /// cosmetic loss; the session is not. So the cosmetic half gets a deadline
    /// and the real half gets the guarantee.
    func teardownForBackground() async {
        let epoch = glasses?.lifecycleEpoch
        // Its own task purely so the wait can give up on it.
        backgroundClearInFlight = true
        Task { [weak self] in
            await self?.clear()
            self?.backgroundClearInFlight = false
        }
        let deadline = Date().addingTimeInterval(Self.backgroundClearBudget)
        while backgroundClearInFlight, Date() < deadline {
            // Under cancellation `Task.sleep` returns immediately and `try?`
            // swallows it, so without this check the loop would stop sleeping
            // and spin the main actor on `Date()` for the rest of the budget —
            // during a background transition, with the app's remaining
            // execution time being exactly what it is spending.
            if Task.isCancelled { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        // A quick app-switch can resume this after the foreground has already
        // attached a fresh capability and put a card up; tearing down
        // unconditionally would stop that live display and release the session
        // under it. The epoch is the app's own record of which foreground run
        // we are in.
        guard glasses?.lifecycleEpoch == epoch else {
            return
        }
        teardown()
    }

    /// Let go of the display capability and the session behind it.
    ///
    /// Synchronous and safe to call twice, both deliberately: on the way to
    /// background this is reached by `teardownForBackground` AND by the
    /// background-task expiration handler, either of which can get there first,
    /// and the expiration handler runs with iOS about to kill the app — so
    /// nothing here may await, and a second call has to be harmless. It is:
    /// `display` is nil the second time through, and the manager only retires a
    /// session that nothing else holds. Unconditional on purpose — refusing to
    /// let go while being terminated is a far worse failure than dropping a
    /// capability the next card would simply re-attach.
    func teardown() {
        autoClearTask?.cancel()
        autoClearTask = nil
        cancelAnswers()
        cancel(stateToken)
        stateToken = nil
        display?.stop()
        display = nil
        startRequestedAt = nil
        attachedSessionID = nil
        currentCard = nil
        // Disown whatever is still in flight, exactly as every card and every
        // clear does. This is what lets the stop() above happen with a device
        // round-trip still outstanding: the background clear this teardown gave
        // up on resumes seconds later, and without the bump its failure arm
        // would pass its own generation check — writing an error about a clear
        // WE abandoned and arming a retry against a display that is nil by then.
        // A send still waiting on its acknowledgement is the same story with the
        // opposite sign: it would report its card as live, and arm a clear for
        // it, on a capability this call has already stopped.
        cardGeneration &+= 1
        // `displayDetached` rather than a bare flag write, so the manager's
        // idle-release check runs HERE. Ordering otherwise decides whether the
        // session survives into background: the manager's own cleanup can race
        // ahead, see the display still attached, and keep a session nobody
        // re-checks. Detach-triggers-release is ordering-proof.
        glasses?.displayDetached()
    }

    // MARK: - Cards
    //
    // EVERY card carries `.background(.card)`. This is not styling — it is the
    // difference between visible and invisible. `Background` defaults to
    // `.none`, and on a transparent lens a `.none` container composites to
    // nothing: the content is delivered, the device acknowledges it, `send()`
    // reports success, and the wearer sees blank glass.

    /// How wide one page of prose can be before the lens has to break it.
    ///
    /// `nonisolated` because the pagination helpers below are, and a default
    /// argument cannot reach an isolated constant from a nonisolated one.
    nonisolated static let pageLimit = 220

    /// The ceiling on a single reply's reading sequence.
    ///
    /// Twelve pages is roughly 2,600 characters, which is longer than any reply
    /// this app asks for and about two minutes of lens time at the dwell below.
    /// It exists only so a pathological answer — a pasted document, a code
    /// listing — cannot occupy someone's vision for a quarter of an hour. When
    /// it bites, the last page SAYS the reply was cut rather than showing
    /// "12/12", which would read as "you have now seen all of it".
    nonisolated static let maxPages = 12

    /// Show a finished reply on the lens, paging through it if it does not fit.
    ///
    /// `title` is the question it answers, shown small above the text.
    /// Returns whether page one actually reached the glasses; callers use that
    /// for logging only — speech happens either way and never waits on this.
    @discardableResult
    func showAnswer(_ body: String, title: String? = nil, clearAfter: TimeInterval = 25) async -> Bool {
        // A pair whose device handle had not resolved when the devices stream
        // named it was bound without a lens answer, and nothing else asks
        // again within a foreground run — so a Ray-Ban Display bound that way
        // never showed a card until the app was backgrounded. Asked once more
        // here, before refusing; with the answer already known, or no pair at
        // all, this is a property read or two.
        if glasses?.displaySupportKnown == false { glasses?.resolveDisplaySupport() }
        // Cheapest possible exit for the overwhelmingly common case: no glasses,
        // or glasses with no lens. Nothing below this line runs, so an ordinary
        // reply on ordinary hardware costs next to nothing.
        guard isAvailable || renderPageForTesting != nil,
              let selection = glasses?.selectionGeneration, mayDisplay(on: selection) else { return false }
        let paged = Self.paginate(body)
        guard !paged.pages.isEmpty else { return false }

        answerRequest &+= 1
        let request = answerRequest

        // Page one is sent inline because its result is this call's return
        // value, and because it is the page that has to claim the lens.
        let delivered = await sendPage(
            paged.pages[0], index: 0, of: paged, title: title, clearAfter: clearAfter,
            // Asked at the last instant before the claim. Attaching the
            // capability can take seconds, and a newer answer arriving in that
            // window has every right to the lens.
            stillWanted: { [weak self] in
                guard let self else { return false }
                return self.answerRequest == request && self.mayDisplay(on: selection)
            }
        )
        guard delivered, request == answerRequest, mayDisplay(on: selection) else { return false }
        guard paged.pages.count > 1 else { return true }

        // The REST does not belong to the caller. A twelve-page reply would
        // otherwise pin whatever awaited this — in practice a whole
        // conversational turn — for the length of the entire reading sequence.
        // The answer is on the lens already; the remaining pages are
        // presentation and they run on their own time. Held as a task so a clear
        // or a teardown can stop the sequence.
        //
        // The generation page one CLAIMED, read HERE rather than inside the task
        // body: the body only runs once the main actor drains what is already
        // queued, and a concurrent send resuming in that window bumps the
        // counter — the sequence would then adopt the NEWER card's generation as
        // its own ownership token and happily paint pages over it.
        let owned = cardGeneration
        pageTask?.cancel()
        pageTask = Task { [weak self] in
            guard let self else { return }
            var previous = owned
            for index in 1..<paged.pages.count {
                if let wait = self.waitForPageForTesting { await wait() }
                else { try? await Task.sleep(for: .seconds(Self.dwell(for: paged.pages[index - 1]))) }
                // A newer card owns the lens, or we were cancelled: this
                // sequence is about content nobody is looking at any more.
                guard !Task.isCancelled, previous == self.cardGeneration else { return }
                // And asked again at the claim, because this check only speaks
                // for the instant it runs. A page whose capability has to be
                // re-attached (the session died mid-sequence) spends seconds in
                // `send` before it claims. A newer answer arriving in that
                // window cancels nothing — `pageTask` is only replaced once the
                // newer answer's page one has landed, and never for a one-page
                // answer — and a clear's cancel can lose too: the readiness poll
                // looks at the display's state before it looks at cancellation.
                // Either way the page used to claim regardless, and what landed
                // was a middle page sent with no auto-clear, over a lens the
                // clear had just emptied or over the newer answer. Page one
                // carries the same kind of check for the same reason.
                let owning = previous
                let shown = await self.sendPage(
                    paged.pages[index], index: index, of: paged,
                    title: title, clearAfter: clearAfter,
                    stillWanted: { [weak self] in
                        guard let self, self.mayDisplay(on: selection) else { return false }
                        return Self.sequenceStillOwnsTheLens(
                            request: request, currentRequest: self.answerRequest,
                            owned: owning, currentGeneration: self.cardGeneration)
                    }
                )
                // A page that never reached the device leaves the PREVIOUS one
                // rendered with no auto-clear behind it — non-final pages are
                // sent with `clearAfter: 0` precisely so the sequence is not
                // interrupted by one. Arm the normal dwell so the lens does not
                // keep a half-read answer in the wearer's vision forever. A page
                // that stood down because a clear or a newer card moved the
                // generation arms nothing (that check is inside), and one that
                // stood down for a newer answer still attaching arms the dwell
                // that answer's own clear replaces once it lands.
                guard shown else {
                    self.armClearForAbandonedSequence(after: clearAfter, owning: previous)
                    return
                }
                // Adopted only now that the page LANDED. Re-reading the live
                // counter before the guard above would make the failure path's
                // ownership check a tautology, and a sequence whose page failed
                // would happily arm a clear over whatever newer card had taken
                // the lens.
                previous = self.cardGeneration
            }
        }
        return true
    }

    /// Whether a page of the reading sequence may still claim the lens.
    ///
    /// Both halves are needed. `owned` against the live generation is what a
    /// clear, a teardown or any card that has already claimed moves; `request`
    /// against the live `answerRequest` is a newer answer that has been asked
    /// for but is still attaching, and which has every right to the lens the
    /// moment it gets there — the rule page one already keeps.
    nonisolated static func sequenceStillOwnsTheLens(
        request: Int, currentRequest: Int, owned: Int, currentGeneration: Int
    ) -> Bool {
        request == currentRequest && owned == currentGeneration
    }

    /// Arm the end-of-answer clear for a sequence that stopped early.
    ///
    /// Only while this service still owns what is on the lens: if a newer card
    /// has landed, its own clear is armed and stealing it would wipe a fresh
    /// answer.
    private func armClearForAbandonedSequence(after seconds: TimeInterval, owning generation: Int) {
        guard currentCard != nil, generation == cardGeneration else { return }
        scheduleClear(after: seconds, generation: cardGeneration)
    }

    private func sendPage(
        _ chunk: String,
        index: Int,
        of paged: PagedAnswer,
        title: String?,
        clearAfter: TimeInterval,
        stillWanted: @MainActor () -> Bool
    ) async -> Bool {
        let isLast = index == paged.pages.count - 1
        let heading: String?
        if paged.pages.count > 1 {
            // "12/12" on a reply that was cut tells the reader they have seen
            // all of it when they have not. Say what actually happened, and
            // point at the copy that is complete.
            let mark = isLast && paged.truncated
                ? "\(index + 1)/\(paged.pages.count)+ · rest in the app"
                : "\(index + 1)/\(paged.pages.count)"
            if let title, !title.isEmpty {
                heading = "\(Self.fit(title, limit: 28))  \(mark)"
            } else {
                heading = mark
            }
        } else {
            // `fit`, not the raw string: a title is whatever the user said, and
            // only the paged branch was trimming it — which is the branch most
            // replies never take.
            heading = title.map { Self.fit($0, limit: 48) }
        }
        return await send(
            FlexBox(direction: .column, spacing: 6, padding: EdgeInsets(all: 8)) {
                if let heading, !heading.isEmpty {
                    Text(heading, style: .meta, color: .secondary)
                }
                Text(chunk, style: .body, color: .primary)
            }
            .background(.card),
            describedAs: chunk,
            // Only the last page carries a clear. An intermediate one would race
            // the next page and blank the lens mid-sequence.
            clearAfter: isLast ? clearAfter : 0,
            stillWanted: stillWanted
        )
    }

    /// Take the lens down. Safe to call when nothing is showing.
    func clear() async {
        await clear(isRetry: false)
    }

    /// What to do when `clearDisplay()` throws for a card we still own.
    nonisolated enum ClearFailureDisposition: Equatable, Sendable {
        /// The session is gone, and a dead session's lens is blank already.
        case treatAsBlank
        /// A live display that would not clear: try once more shortly.
        case retryOnce
        /// The retry failed too. The card is still up; say so and stop.
        case giveUp
    }

    nonisolated static func clearFailureDisposition(sessionAlive: Bool, isRetry: Bool) -> ClearFailureDisposition {
        guard sessionAlive else { return .treatAsBlank }
        return isRetry ? .giveUp : .retryOnce
    }

    private func clear(isRetry: Bool) async {
        autoClearTask?.cancel()
        autoClearTask = nil
        // A clear ends the answer, so it ends the reading of it. The generation
        // bump below would stop the sequence at its next check anyway; this just
        // does not make it wait for that.
        pageTask?.cancel()
        pageTask = nil
        cardGeneration &+= 1
        // Capture the generation this clear is acting FOR, before suspending.
        // Re-reading the live counter afterwards is a bug with teeth: a card
        // sent during the device round-trip bumps it, so a failed clear would
        // reschedule itself against the NEW card's generation and wipe a freshly
        // delivered answer seconds after it appeared.
        let generation = cardGeneration
        guard let display else { currentCard = nil; return }
        do {
            try await display.clearDisplay()
            // Don't report blank glass if a newer card took the lens while we
            // were awaiting — it is showing, and the phone UI must say so.
            if generation == cardGeneration { currentCard = nil }
        } catch {
            // A newer card owns the lens now; this clear is about content that
            // has already been replaced, and that card's own clear is armed.
            guard generation == cardGeneration else { return }
            switch Self.clearFailureDisposition(sessionAlive: sessionStillAlive, isRetry: isRetry) {
            case .treatAsBlank:
                // The glasses ended the session mid-card and nothing told us:
                // the manager's `releaseFinishedSession` nils its session
                // without a word to this service, so the cached capability is
                // a corpse that throws on every call, and the lens it spoke for
                // is blank. Retrying against it looped every 5s for the rest of
                // the foreground run, kept a permanent error up, and held
                // `currentCard` for a lens showing nothing. `dropCapability`
                // releases no session here — we do not own one any more.
                currentCard = nil
                dropCapability(display)
            case .retryOnce:
                // The hardware still shows the card — do NOT report it blank.
                // Surface it and try once more shortly.
                lastError = "Couldn't clear the glasses display: \(error.localizedDescription)"
                scheduleClear(after: 5, generation: generation, isRetry: true)
            case .giveUp:
                // Still up, still ours, and a second try changed nothing. Say
                // so and stop: a third attempt every 5s is a loop, not a fix.
                lastError = "Couldn't clear the glasses display: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Plumbing

    /// Send one card, and report whether it actually reached the lens.
    ///
    /// `stillWanted`, where a caller gives one, is asked once more immediately
    /// before the generation claim below — the last instant at which a card can
    /// be abandoned without having touched anything. A caller that decided "the
    /// lens is mine" before calling is answering a question about a world that
    /// may no longer exist by the time this claims: everything above the claim
    /// can suspend for seconds. Claiming late is not cosmetic — it disowns the
    /// acknowledgement of whatever legitimately took the lens meanwhile, and
    /// that card's auto-clear dies with it.
    private func send(
        _ view: FlexBox,
        describedAs description: String,
        clearAfter: TimeInterval,
        stillWanted: @MainActor () -> Bool
    ) async -> Bool {
        if let render = renderPageForTesting {
            guard stillWanted() else { return false }
            cardGeneration &+= 1
            currentCard = description
            render(description)
            return true
        }
        guard let display = await ensureDisplay(stillWanted: stillWanted) else { return false }
        // `start()` returns immediately but readiness is NOT synchronous: the
        // capability's handshake completes on its own schedule, and
        // `ensureDisplay` deliberately hands back one that is still pending.
        // Sending to a display that has not come up yet throws.
        guard await waitForDisplayReady(display) else {
            // Two very different failures share that `false`. The start window
            // running out is news; the caller walking away mid-poll is routine
            // — a reply that finishes while the first cold attach of the session
            // is still going will cancel around this — and reporting it would
            // leave a display fault on screen put there by nothing but a turn
            // ending normally.
            if !stillWanted() || self.display !== display { return false }
            lastError = "The glasses display didn't come up (stuck at \(display.state)). If the camera stream is running, stop it and try again."
            // Deliberately do NOT stop and do NOT detach here.
            //
            // Stopping a display whose start is still in flight CANCELS that
            // start, so the handshake never completes and the capability can
            // never come up. And detaching runs the manager's idle release,
            // which stops the SHARED session — the camera would have to rebuild
            // one immediately after a failed card. Leaving it attached and
            // pending costs nothing for as long as the start could still land;
            // past `startWindow`, `ensureDisplay` drops and re-attaches it,
            // which is what stops a refused registration from pinning a dead
            // capability for the rest of the run.
            return false
        }
        // Asked HERE rather than at the call site, for the reason on the
        // parameter: the attach above is where the seconds go. Giving up now
        // costs nothing — nothing has been claimed and nothing sent — and the
        // caller hears the same `false` a failed send gives it.
        guard stillWanted(), self.display === display, sessionStillAlive else { return false }
        // The card this send is responsible for. Concurrent sends legitimately
        // SHARE one capability — that is what the cache in `ensureDisplay` is
        // for — so capability identity alone cannot tell "my send failed" from
        // "my send failed after someone else's succeeded".
        cardGeneration &+= 1
        let generation = cardGeneration
        do {
            // Internally bounded: the SDK times this acknowledgement out at five
            // seconds, so the await cannot wedge a caller indefinitely.
            try await display.send(view)
            guard generation == cardGeneration else {
                return false
            }
            currentCard = description
            lastError = nil
            scheduleClear(after: clearAfter, generation: generation)
            return true
        } catch {
            // The typed cases carry the actual reason; `localizedDescription`
            // does not.
            let reason = (error as? DisplayError)?.description ?? error.localizedDescription
            // A newer card has already landed while we were failing — a live
            // display, delivered content, a UI that says so and an armed clear.
            // This send owns none of that: reporting an error, clearing the
            // device, blanking `currentCard` or dropping the capability would
            // all be about somebody else's working card.
            guard generation == cardGeneration else { return false }
            lastError = "The glasses display didn't update: \(reason)"
            // Take the PREVIOUS card down before letting go of the capability. A
            // failed send does not replace what is rendered, and after `stop()`
            // nothing can reach the device — the stale answer would sit in the
            // wearer's vision indefinitely, through the auto-clear (which finds
            // a nil display and no-ops) and through backgrounding, while the
            // phone spoke a different reply. Bounded by the SDK's own five
            // second acknowledgement, and a no-op when the link is what failed.
            if currentCard != nil { try? await display.clearDisplay() }
            // Everything below is about the card and the capability THIS send
            // used, and that clear is a device round-trip we just suspended
            // across.
            //
            // Identity alone is NOT enough to guard it, which is the whole
            // reason the generation exists: concurrent sends legitimately share
            // one capability, so a newer send can succeed on this very Display
            // while we are clearing, and `self.display === display` is still
            // perfectly true when we resume. Blanking `currentCard` and stopping
            // the display then happens over a card the wearer is reading — and
            // since that send had already returned success, its caller has
            // stopped worrying about the lens entirely.
            //
            // The identity test stays alongside for the narrower case the
            // generation cannot see: a concurrent `ensureDisplay` that dropped
            // and re-attached the capability without sending anything.
            guard generation == cardGeneration, self.display === display else {
                return false
            }
            currentCard = nil
            // Drop the dead capability so the NEXT card re-attaches instead of
            // hitting the corpse again. Without this one failed send leaves the
            // lens blank until the app restarts.
            dropCapability(display)
            return false
        }
    }

    /// Bounded wait for the display capability to actually come up.
    ///
    /// Polled rather than driven off the state publisher: whether that publisher
    /// replays its current value on subscribe is undocumented, and guessing
    /// wrong here means either a hang or a card dropped on a healthy display.
    ///
    /// The deadline is measured from when `start()` was REQUESTED, not from this
    /// call — `startWindow` is the budget for one handshake, not per card, and
    /// it is the same window `ensureDisplay` reuses a pending capability for. So
    /// a second card arriving mid-handshake waits out the remainder and gives up
    /// with it, rather than stacking another full timeout.
    private func waitForDisplayReady(_ display: Display) async -> Bool {
        let deadline = (startRequestedAt ?? Date()).addingTimeInterval(Self.startWindow)
        while Date() < deadline {
            guard self.display === display, sessionStillAlive else { return false }
            if display.state == .started { return true }
            // Under cancellation `Task.sleep` returns IMMEDIATELY and `try?`
            // hides it, so without this the loop would stop sleeping and spin
            // the main actor on `Date()` for the rest of the window — up to nine
            // seconds of wedged UI. Voice turns are cancelled routinely, and
            // this runs inside a turn's card send.
            if Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return display.state == .started
    }

    private func scheduleClear(after seconds: TimeInterval, generation: Int, isRetry: Bool = false) {
        autoClearTask?.cancel()
        guard seconds > 0 else { return }
        autoClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            // A newer card was sent (or a manual clear happened) while we slept
            // — this timer belongs to a card that is already gone.
            guard let self, generation == self.cardGeneration else { return }
            await self.clear(isRetry: isRetry)
        }
    }

    // MARK: - Paging
    //
    // The lens shows one card and cannot scroll, so a reply longer than a card
    // is shown as a sequence of them. Pages advance on a timer, because there is
    // no input channel to advance them with: the SDK exposes no way to know a
    // temple tap reached the app, so anything that waited for one could strand
    // the reader mid-answer. See `dwell` for the timing and why it is safe.

    /// Trim to something a glanceable HUD can actually show, cutting on a word
    /// boundary so the tail does not end mid-token.
    nonisolated static func fit(_ text: String, limit: Int = GlassesDisplayService.pageLimit) -> String {
        let collapsed = Self.collapsed(text)
        guard collapsed.count > limit else { return collapsed }
        let cut = collapsed.prefix(limit)
        if let lastSpace = cut.lastIndex(of: " ") {
            return cut[..<lastSpace].trimmingCharacters(in: .whitespaces) + "…"
        }
        return String(cut) + "…"
    }

    /// Pack a long reply into successive lens-sized pages, plus whether anything
    /// had to be thrown away making them.
    ///
    /// Sentence boundaries first, then words, so a page does not end mid-thought
    /// when it can help it. The truncation flag is not decoration: past
    /// `maxPages` the tail is dropped, and a heading reading "12/12" would tell
    /// the reader they had seen all of it.
    nonisolated static func paginate(
        _ text: String,
        limit: Int = GlassesDisplayService.pageLimit,
        maxPages: Int = GlassesDisplayService.maxPages
    ) -> PagedAnswer {
        var remaining = Substring(Self.collapsed(text))
        guard !remaining.isEmpty else { return PagedAnswer(pages: [], truncated: false) }
        var result: [String] = []
        while !remaining.isEmpty, result.count < maxPages {
            if remaining.count <= limit {
                result.append(String(remaining))
                return PagedAnswer(pages: result, truncated: false)
            }
            if result.count == maxPages - 1 {
                // The last slot: show what fits and say the rest was cut.
                return PagedAnswer(
                    pages: result + [fit(String(remaining), limit: limit)],
                    truncated: true
                )
            }
            let window = remaining.prefix(limit)
            let cut = Self.pageBreak(in: window, of: remaining)
            let page = remaining[..<cut].trimmingCharacters(in: .whitespaces)
            if page.isEmpty {
                // Defensive only, and unreachable for any positive limit:
                // `remaining` never begins with whitespace and `pageBreak` never
                // returns the window's start. The one-unbroken-token case people
                // expect to land here does not — `pageBreak` returns the
                // window's END for it, so it takes the append path above.
                result.append(fit(String(remaining), limit: limit))
                return PagedAnswer(pages: result, truncated: true)
            }
            result.append(page)
            remaining = Substring(remaining[cut...].trimmingCharacters(in: .whitespaces))
        }
        return PagedAnswer(pages: result, truncated: !remaining.isEmpty)
    }

    nonisolated struct PagedAnswer: Equatable, Sendable {
        let pages: [String]
        /// True when the reply did not fit in `maxPages` and the tail was cut.
        let truncated: Bool
    }

    nonisolated private static func collapsed(_ text: String) -> String {
        text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// How long a page stays up before the next one replaces it.
    ///
    /// Roughly reading speed — about 2.8 words a second — with a floor of four
    /// seconds so a short page cannot flash past, and a ceiling of ten so a
    /// dense one cannot stall the sequence. A full-width page lands on the
    /// ceiling, so a long reply occupies the lens for a while; that is what a
    /// reading sequence is, and it costs the caller nothing because pages two
    /// onward render outside the turn.
    ///
    /// Slightly faster than the voice speaking the same words, which is the
    /// point: the reader finishes each page a beat before hearing it, and the
    /// sequence ends before the speech does rather than trailing it.
    nonisolated static func dwell(for page: String) -> TimeInterval {
        let words = page.split(whereSeparator: \.isWhitespace).count
        return min(10, max(4, Double(words) / 2.8))
    }

    /// Where page one of `window` ends: after the last sentence end in its
    /// second half, else at its last space.
    ///
    /// A sentence end is a `.`, `!` or `?` that ENDS something — followed by
    /// whitespace or by the end of the text. Any "." used to count, so a page
    /// could stop inside "$1,234.56", "4.30" or "apple.com" and read "…your
    /// balance is now $1,234." for a whole dwell: a finished-looking sentence
    /// with the wrong number in it, and the rest of the number waiting on the
    /// next card.
    ///
    /// The character after the mark is read from `remaining`, the whole text
    /// still to page, and not from `window`: the window can end exactly on the
    /// mark, and only `remaining` knows whether a space or a digit comes next.
    /// `window` must be a prefix of `remaining`, sharing its indices. An
    /// abbreviation followed by a space ("p.m. ") still reads as an end, which
    /// costs a slightly early break and never a split number.
    nonisolated static func pageBreak(in window: Substring, of remaining: Substring) -> String.Index {
        let midpointOffset = window.count / 2
        let midpoint = window.index(window.startIndex, offsetBy: midpointOffset)
        // Only break on a sentence end past the halfway mark — otherwise an
        // early "Mr." or "3." would produce a two-word page.
        var index = window.endIndex
        while index > midpoint {
            index = window.index(before: index)
            guard ".!?".contains(window[index]) else { continue }
            var after = remaining.index(after: index)
            guard after == remaining.endIndex || remaining[after].isWhitespace else { continue }
            if after < remaining.endIndex, remaining[after] == " " {
                after = remaining.index(after: after)
            }
            return after
        }
        if let space = window.lastIndex(of: " ") {
            return space
        }
        return window.endIndex
    }
}
