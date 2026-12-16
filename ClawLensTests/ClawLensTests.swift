import Testing
@testable import ClawLens

// MARK: - The lens HUD: paging, the page cap, and page timing
//
// `GlassesDisplayService` is mostly a device conversation — attaching the
// display capability, waiting for a handshake, sending a card and owning the
// surface afterwards — and none of that runs without real glasses. What DOES
// run here is the part the HUD exists for: turning one reply into a sequence of
// lens-sized pages and deciding how long each one stays up. `paginate`, `fit`
// and `dwell` are `nonisolated static` and pure, so they are tested directly.
//
// These tests touch no settings, no keychain and no defaults: the functions
// under test read nothing but their arguments.

import Foundation

/// Inputs whose page boundaries are arithmetic rather than guesswork.
///
/// The point of building them this way is that the expected page counts below
/// are derived from the budget rather than copied out of a debugger — a test
/// that only records what the code happened to do cannot tell a fix from a
/// regression.
private enum HudLensFixtures {

    static func padded(_ value: Int, width: Int) -> String {
        var text = "\(value)"
        while text.count < width { text = "0" + text }
        return text
    }

    /// A sentence of exactly 69 characters: a three-character tag, thirteen
    /// four-letter words, and a full stop.
    ///
    /// Three of them plus the two spaces joining them is 209 characters, which
    /// fits the 220-character page budget; four is 279, which does not. So a
    /// reply built out of these pages exactly three sentences at a time, and a
    /// reply of `3 * n` sentences is `n` pages.
    static func sentence(_ index: Int) -> String {
        "s" + padded(index, width: 2) + String(repeating: " word", count: 13) + "."
    }

    static func sentenceReply(_ count: Int) -> String {
        (1...count).map(sentence).joined(separator: " ")
    }

    /// 120 distinct four-character words and no punctuation at all — the input
    /// that forces the word-boundary break, because there is no sentence end
    /// anywhere for the splitter to prefer.
    static let wordsOnly = (1...120)
        .map { "w" + padded($0, width: 3) }
        .joined(separator: " ")

    /// Exactly 220 characters of ordinary prose: 43 copies of "word " and a
    /// final "words", with no leading or trailing whitespace, so the collapsed
    /// form is the string itself.
    static let exactlyOnePage = String(repeating: "word ", count: 43) + "words"

    /// The same string plus one character, so it is one over the budget.
    static let oneCharacterOver = String(repeating: "word ", count: 43) + "wordsx"
}

/// Splitting a reply into lens pages.
///
/// The lens shows one card, cannot scroll, and has no input channel to advance
/// with — so whatever these functions decide is the entire reading experience.
/// A page dropped here is text the wearer never sees and has no way to ask for.
struct HudLensPagingTests {

    /// A reply that fits must be shown as it was written.
    ///
    /// The budget check is `remaining.count <= limit`. Written as `<` — the
    /// ordinary off-by-one — a reply of exactly the budget length would split
    /// into two pages, the second one a few words long, for no reason the
    /// wearer could see. This also pins that the single-page path does not run
    /// the text through `fit`: a reply that fits is not decorated with an
    /// ellipsis suggesting something was cut.
    @Test func aReplyThatFillsExactlyOnePageIsShownWholeAndUncut() {
        let body = HudLensFixtures.exactlyOnePage
        #expect(body.count == GlassesDisplayService.pageLimit)   // fixture is still calibrated
        let paged = GlassesDisplayService.paginate(body)
        #expect(paged.pages == [body])
        #expect(!paged.truncated)
        #expect(paged.pages.first?.hasSuffix("…") == false)
    }

    /// One character over the budget costs a page, not a word.
    ///
    /// The over-budget path is where text can quietly disappear: it takes a
    /// window, finds a break, keeps the head and re-slices the tail. Getting
    /// the tail's start index wrong by one swallows a character on every page
    /// boundary of every long reply, which no one notices until a word is
    /// mangled. A 221-character reply is the smallest input that exercises it.
    @Test func aReplyOneCharacterOverTheBudgetSplitsWithoutLosingAnything() {
        let body = HudLensFixtures.oneCharacterOver
        #expect(body.count == GlassesDisplayService.pageLimit + 1)
        let paged = GlassesDisplayService.paginate(body)
        #expect(paged.pages.count == 2)
        #expect(paged.pages.joined(separator: " ") == body)
        // Two pages of a short reply is a layout decision, not a loss: nothing
        // was thrown away, so nothing may claim it was.
        #expect(!paged.truncated)
        #expect(paged.pages.allSatisfy { !$0.hasSuffix("…") })
    }

    /// No page may be wider than the lens can render.
    ///
    /// This is the invariant the whole splitter exists to hold. A page over the
    /// budget is not a test failure on the phone — it is text clipped off the
    /// edge of someone's vision, with the card still reporting success.
    /// Deliberately written against the constant, so moving the budget moves
    /// the assertion with it.
    @Test func noPageIsEverWiderThanTheBudget() {
        let replies = [
            HudLensFixtures.sentenceReply(1),
            HudLensFixtures.sentenceReply(4),
            HudLensFixtures.sentenceReply(12),
            HudLensFixtures.sentenceReply(37),
            HudLensFixtures.wordsOnly,
            HudLensFixtures.oneCharacterOver,
        ]
        for reply in replies {
            let paged = GlassesDisplayService.paginate(reply)
            let widest = paged.pages.map(\.count).max() ?? 0
            #expect(widest <= GlassesDisplayService.pageLimit,
                    "a page of \(widest) characters cannot be rendered whole")
        }
    }

    /// Paging is a view of the reply, not an edit of it.
    ///
    /// Reassembling the pages must reproduce the input exactly, modulo the one
    /// normalisation paging documents: runs of whitespace collapse to a single
    /// space and the ends are trimmed. Both fixtures below are already in that
    /// form, so the comparison is against the input itself. This is the
    /// assertion that catches a dropped word at a boundary AND a word repeated
    /// on two consecutive pages, which are the two ways a re-slicing loop goes
    /// wrong and the two the wearer cannot detect from the lens.
    @Test func rejoiningThePagesReproducesTheReply() {
        for reply in [HudLensFixtures.wordsOnly,
                      HudLensFixtures.sentenceReply(12),
                      HudLensFixtures.sentenceReply(36)] {
            let paged = GlassesDisplayService.paginate(reply)
            #expect(!paged.truncated)
            #expect(paged.pages.joined(separator: " ") == reply)
        }
    }

    /// A page never ends in the middle of a word.
    ///
    /// With no sentence punctuation anywhere, the splitter has to fall back to
    /// the last space in the window; if that fallback is lost it hard-cuts at
    /// the budget instead and every page boundary lands mid-word. Rejoining
    /// would still look lossless — "w042" cut into "w0" and "42" rejoins to
    /// "w0 42" — so this checks the stronger thing: every token on every page
    /// is a whole word of the input.
    @Test func aPageNeverEndsInTheMiddleOfAWord() {
        let paged = GlassesDisplayService.paginate(HudLensFixtures.wordsOnly)
        let vocabulary = Set(HudLensFixtures.wordsOnly.split(separator: " ").map(String.init))
        #expect(paged.pages.count > 1)
        for page in paged.pages {
            let tokens = page.split(separator: " ").map(String.init)
            let strays = tokens.filter { !vocabulary.contains($0) }
            #expect(strays.isEmpty, "page contains partial words: \(strays)")
        }
    }

    /// Given the choice, a page ends where a thought does.
    ///
    /// The splitter prefers a sentence end over a word break, so a page does
    /// not stop mid-clause and leave the wearer holding half an idea for the
    /// dwell. The fixture puts a full stop every 69 characters, so a correct
    /// break yields pages of exactly three whole sentences; a word-boundary
    /// break would fill each page to ~219 characters and end them mid-sentence.
    @Test func aPageEndsAtASentenceWhenOneIsWithinReach() {
        let paged = GlassesDisplayService.paginate(HudLensFixtures.sentenceReply(12))
        #expect(paged.pages.count == 4)
        for page in paged.pages {
            #expect(page.hasSuffix("."))
            #expect(page.filter { $0 == "." }.count == 3)
        }
    }

    /// An abbreviation near the start of a page does not end it there.
    ///
    /// The sentence-boundary rule only accepts a full stop past the halfway
    /// mark of the window. Without that guard, a reply opening "Mr." or "3."
    /// breaks on that full stop and page one is two words long — a card that
    /// costs a dwell and shows nothing, on a reply that then needs an extra
    /// page for the rest.
    @Test func anAbbreviationNearTheStartDoesNotProduceATwoWordPage() {
        let reply = "Mr. " + HudLensFixtures.wordsOnly
        let paged = GlassesDisplayService.paginate(reply)
        let first = paged.pages.first ?? ""
        #expect(first.hasPrefix("Mr. w001"))
        // A full page, not the abbreviation on its own.
        #expect(first.count > GlassesDisplayService.pageLimit / 2)
        #expect(paged.pages.joined(separator: " ") == reply)
    }

    /// A reply with nothing in it puts nothing on the lens.
    ///
    /// `showAnswer` only guards on `pages.isEmpty`, so an empty or
    /// whitespace-only reply that produced one empty page would claim the lens,
    /// paint a blank card over whatever was there, and arm a clear for it.
    @Test func aReplyWithNoTextProducesNoPages() {
        for blank in ["", " ", "\n\n", " \t \r\n "] {
            let paged = GlassesDisplayService.paginate(blank)
            #expect(paged.pages.isEmpty)
            #expect(!paged.truncated)
        }
    }

    /// Line breaks and runs of spaces do not survive onto the lens.
    ///
    /// The card is a single wrapped text run, so a reply formatted for a chat
    /// bubble — blank lines between paragraphs, an indented list — would
    /// otherwise spend its budget on whitespace and push real text off the
    /// page. This is also the normalisation the rejoin test above relies on.
    @Test func paragraphWhitespaceIsFlattenedBeforePaging() {
        let paged = GlassesDisplayService.paginate("\n  Line one.\n\n\tLine   two.  ")
        #expect(paged.pages == ["Line one. Line two."])
    }

    /// A reply with no break in it anywhere still terminates.
    ///
    /// A pasted URL or a base64 blob offers neither a sentence end nor a space.
    /// The splitter has to cut at the budget and move on; a fallback that
    /// returned the start of the window instead would consume nothing and loop
    /// forever, wedging whatever awaited the card. The cuts are exact, so the
    /// pages concatenate — with no separator — back into the token, and none of
    /// them wears an ellipsis, because nothing was dropped between them.
    @Test func oneUnbrokenTokenIsCutAtTheBudgetAndStillFinishes() {
        let token = String(repeating: "x", count: 500)
        let paged = GlassesDisplayService.paginate(token)
        #expect(paged.pages.count == 3)
        #expect(paged.pages.map(\.count) == [220, 220, 60])
        #expect(paged.pages.joined() == token)
        #expect(!paged.truncated)
        #expect(paged.pages.allSatisfy { !$0.hasSuffix("…") })
    }
}

/// The twelve-page cap, and telling the truth about it.
///
/// The cap exists so a pasted document cannot occupy someone's vision for a
/// quarter of an hour. What matters just as much is what the last page claims:
/// a card headed "12/12" says "you have now read all of it", and on a reply
/// that was cut that is simply false. The heading is built from
/// `PagedAnswer.truncated`, so these pin the flag that decides it.
struct HudLensPageCapTests {

    /// A reply that ends exactly on the last page is not marked as cut.
    ///
    /// 36 of the 69-character sentences is 12 pages of three sentences each,
    /// with nothing left over. The fits-on-this-page check runs before the
    /// last-slot check, so this reply is complete and its final card reads
    /// "12/12" honestly. Get that ordering backwards and every reply that
    /// happens to fill the cap exactly is labelled as truncated and sends the
    /// reader to the app for a tail that does not exist.
    @Test func aReplyThatExactlyFillsTheCapIsNotReportedAsCut() {
        let reply = HudLensFixtures.sentenceReply(36)
        let paged = GlassesDisplayService.paginate(reply)
        #expect(paged.pages.count == GlassesDisplayService.maxPages)
        #expect(!paged.truncated)
        #expect(paged.pages.last?.hasSuffix("…") == false)
        #expect(paged.pages.joined(separator: " ") == reply)
    }

    /// One sentence more than the cap holds is reported as cut.
    ///
    /// 37 sentences needs a thirteenth page and cannot have one. The reply must
    /// stop at twelve, and `truncated` must be true so the last card says the
    /// rest is in the app instead of showing "12/12". This is the pair to the
    /// test above: together they pin the boundary between an honest last page
    /// and a dishonest one, which is a difference of one sentence in the input.
    @Test func oneSentenceMoreThanTheCapHoldsIsReportedAsCut() {
        let paged = GlassesDisplayService.paginate(HudLensFixtures.sentenceReply(37))
        #expect(paged.pages.count == GlassesDisplayService.maxPages)
        #expect(paged.truncated)
        // The ellipsis is the visible half of the same claim.
        #expect(paged.pages.last?.hasSuffix("…") == true)
        #expect(paged.pages.dropLast().allSatisfy { !$0.hasSuffix("…") })
    }

    /// The final page shows what came next, not whatever was left at the end.
    ///
    /// The last slot is filled by trimming the REMAINDER to one page, so the
    /// wearer reads straight on from page eleven and the answer stops in a
    /// sensible place. Filling it from the tail of the reply instead would skip
    /// the middle silently — twelve pages that read continuously and are not.
    @Test func theCappedLastPageContinuesWhereThePreviousOneStopped() {
        let reply = HudLensFixtures.sentenceReply(37)
        let paged = GlassesDisplayService.paginate(reply)
        guard paged.truncated, let last = paged.pages.last, last.hasSuffix("…") else {
            Issue.record("expected a truncated reply whose last page is marked")
            return
        }
        let readSoFar = paged.pages.dropLast().joined(separator: " ") + " " + last.dropLast()
        #expect(reply.hasPrefix(readSoFar))
    }

    /// A pathological reply stops at the cap instead of running the lens dry.
    ///
    /// Both shapes reach the cap by a different route — one runs out of pages
    /// with text left, the other has no break in it at all — and neither may
    /// return more than twelve pages or fail to terminate.
    @Test func aPathologicallyLongReplyStopsAtTheCap() {
        for reply in [HudLensFixtures.sentenceReply(60),
                      String(repeating: "x", count: 5_000)] {
            let paged = GlassesDisplayService.paginate(reply)
            #expect(paged.pages.count == GlassesDisplayService.maxPages)
            #expect(paged.truncated)
        }
    }
}

/// How long each page stays on the lens.
///
/// Pages advance on a timer because there is no way to know a temple tap
/// reached the app, so the dwell is the wearer's only control over reading
/// pace — too short and the page is gone before it is read, too long and the
/// answer outlasts the interest in it.
struct HudLensDwellTests {

    /// A short page is held long enough to be read.
    ///
    /// Dwell is derived from word count, so without the floor a one-word page
    /// gets a fraction of a second: the card appears and is replaced inside a
    /// blink, and the wearer sees a flicker rather than an answer. The floor is
    /// what makes "Yes." legible.
    @Test func aOneWordPageDoesNotFlashPast() {
        #expect(GlassesDisplayService.dwell(for: "Yes.") == 4)
        #expect(GlassesDisplayService.dwell(for: "one two three four five") == 4)
        // Degenerate but reachable: no words at all must not mean no time.
        #expect(GlassesDisplayService.dwell(for: "") == 4)
    }

    /// A dense page does not stall the sequence.
    ///
    /// Without the ceiling, a full page at reading speed would hold the lens
    /// for thirteen seconds, and twelve of them would be well over two minutes
    /// of someone's vision spent on one answer.
    @Test func aFullPageIsCappedAtTheCeiling() {
        let fullPage = GlassesDisplayService.paginate(HudLensFixtures.sentenceReply(12)).pages.first ?? ""
        #expect(fullPage.split(separator: " ").count > 28)
        #expect(GlassesDisplayService.dwell(for: fullPage) == 10)
    }

    /// Between the floor and the ceiling, longer pages get more time.
    ///
    /// The clamps are only sane if something varies between them. A dwell that
    /// collapsed to a constant — floor swallowing the band, or the rate
    /// misplaced by an order of magnitude — would still pass the two tests
    /// above while giving a twenty-word page the same beat as a two-word one.
    @Test func pagesBetweenTheClampsAreTimedToReadingSpeed() {
        let shortPage = String(repeating: "word ", count: 12)
        let longPage = String(repeating: "word ", count: 27)
        let brief = GlassesDisplayService.dwell(for: shortPage)
        let lengthy = GlassesDisplayService.dwell(for: longPage)
        #expect(brief > 4)
        #expect(lengthy < 10)
        #expect(lengthy > brief)
    }

    /// Every page of a real reply gets a readable, bounded slice of time.
    @Test func everyPageOfALongReplyStaysInsideTheClamps() {
        let paged = GlassesDisplayService.paginate(HudLensFixtures.sentenceReply(37))
        for page in paged.pages {
            let seconds = GlassesDisplayService.dwell(for: page)
            #expect(seconds >= 4)
            #expect(seconds <= 10)
        }
    }

    /// The longest possible reading sequence is about two minutes.
    ///
    /// The cap and the dwell ceiling are chosen together — twelve pages at ten
    /// seconds — and only their product matters to the person wearing the
    /// glasses. Raising either one alone is the change this catches: it is not
    /// visible in the diff of either constant, and the symptom is an answer
    /// that will not leave someone's vision.
    @Test func theLongestReadingSequenceIsAboutTwoMinutes() {
        let paged = GlassesDisplayService.paginate(HudLensFixtures.sentenceReply(37))
        let total = paged.pages.map(GlassesDisplayService.dwell(for:)).reduce(0, +)
        #expect(total <= 120)
    }
}

/// Trimming the question shown above the answer.
///
/// The heading is the user's own words, so it is arbitrary length, and it
/// shares the card with the reply. These pin `fit` at the two widths the
/// heading uses: 28 characters when a page counter sits beside it, 48 when the
/// answer is a single page and the title has the line to itself.
struct HudLensHeadingFitTests {

    /// A heading that already fits is left exactly as it is.
    ///
    /// Including one of exactly the limit: an off-by-one here decorates a title
    /// that fits with an ellipsis claiming it was shortened.
    @Test func aHeadingThatFitsIsNotDecorated() {
        #expect(GlassesDisplayService.fit("Timer set", limit: 48) == "Timer set")
        let exact = String(repeating: "a", count: 48)
        #expect(GlassesDisplayService.fit(exact, limit: 48) == exact)
    }

    /// A long heading is cut on a word boundary and says it was cut.
    ///
    /// Single-page cards used to show the raw title — only the paged branch
    /// trimmed it — so a long question pushed the answer off the card on
    /// exactly the replies that were short enough to fit. The trimmed result
    /// must stay inside the budget, end in an ellipsis, and stop at a word.
    @Test func aLongHeadingIsCutAtAWordAndMarked() {
        let title = "What is the weather going to do this afternoon and should I take a coat"
        for limit in [28, 48] {
            let fitted = GlassesDisplayService.fit(title, limit: limit)
            #expect(fitted.count <= limit)
            #expect(fitted.hasSuffix("…"))
            // Cut at a word: what is shown is a prefix of what was said.
            #expect(title.hasPrefix(String(fitted.dropLast())))
        }
    }

    /// A heading is flattened onto one line before it is measured.
    ///
    /// A dictated question can arrive with newlines in it; the heading is one
    /// small line on a card and a raw newline in it costs the answer a row.
    @Test func aHeadingWithLineBreaksIsFlattenedFirst() {
        #expect(GlassesDisplayService.fit("  what   is\n\nthe  time ", limit: 48) == "what is the time")
    }
}

// ============================================================================
// MARK: - Regressions that already shipped
// ============================================================================
//
// Everything below pins a defect that reached a build and cost something: an
// app that terminated on a button tap, a glasses stack that never came back
// after an app switch, an overwritten system prompt with no undo, a spoken
// reply with raw markup read out in it, and a date range that ran backwards.
//
// Each test's doc comment names the defect rather than the method, because the
// only thing that makes a test here worth its line count is that it goes red
// when that specific defect comes back.
//
// `import Foundation` sits here rather than at the top of the file so this
// block can be appended without touching what is above it; imports are
// file-scoped wherever they appear.

import Foundation

/// Fixtures shared by the suites below.
private enum ShippedRegressionFixture {

    /// An `AppSettings` on a defaults suite of its very own.
    ///
    /// `AppSettings.defaultStore` is a single shared scratch domain: it keeps a
    /// forgetful test away from the user's real settings, but it does not keep
    /// tests running in parallel away from each other. A per-instance suite
    /// does.
    @MainActor
    static func settings() -> AppSettings {
        let suite = UserDefaults(suiteName: "ClawLensTests.shipped.\(UUID().uuidString)")!
        return AppSettings(store: suite)
    }

    /// Reading a parameter off an optional `DeviceAction`.
    ///
    /// Written out rather than chained at the call sites because
    /// `action?.params[key]` optional-chains through a subscript that already
    /// returns `Any?`, so the result arrives double-wrapped and the `as?` binds
    /// to the wrong layer.
    @MainActor
    static func value<T>(_ key: String, in action: DeviceAction?) -> T? {
        action.flatMap { $0.params[key] as? T }
    }
}

// MARK: - The glasses SDK gate

@MainActor
struct ShippedGlassesSDKGateRegressions {

    /// Pins the crash. `Wearables.shared` is not an Optional and does not
    /// throw — it traps if `configure()` never succeeded, which is the state a
    /// phone without Meta's software installed stays in permanently. The
    /// readiness flag is the only thing between that state and a terminated
    /// process, so it has to start closed: if it ever defaults to true, every
    /// guard in the rest of this suite silently becomes a no-op while still
    /// looking like one.
    @Test("A glasses manager that has never configured the SDK starts with the gate shut")
    func gateStartsShut() {
        let manager = GlassesConnectionManager()
        #expect(manager.sdkReady == false)
    }

    /// Pins the crash itself: this is the exact tap that killed the app. The
    /// Glasses tab offered a registration button while the card was showing a
    /// configuration failure, so the one thing a stuck user was invited to do
    /// went straight to the trapping getter. The refusal has to happen before
    /// any state moves — if this test only checked for an error message it
    /// would still pass while the card lied about registering.
    ///
    /// It is also a crash test by construction: remove the guard and the
    /// process dies here rather than failing an expectation.
    @Test("Starting registration before the SDK is configured refuses instead of killing the app")
    func startRegistrationRefusesWhenTheGateIsShut() async {
        let manager = GlassesConnectionManager()

        await manager.startRegistration()

        #expect(manager.connectionState == .disconnected)
        #expect(manager.lastError != nil)
    }

    /// Same trap, the disconnect path. The state assertion is what makes this
    /// worth writing: the success path of this method also ends in
    /// `.disconnected`, so a test that only looked for that value would pass
    /// whether the call refused or actually ran. Starting from a connected
    /// device makes "refused" and "succeeded" distinguishable.
    @Test("Disconnecting before the SDK is configured leaves the device alone and says why")
    func unregisterRefusesWhenTheGateIsShut() async {
        let manager = GlassesConnectionManager()
        manager.connectionState = .connected(deviceName: "Test Glasses")
        manager.currentDeviceName = "Test Glasses"

        await manager.unregister()

        #expect(manager.connectionState == .connected(deviceName: "Test Glasses"))
        #expect(manager.currentDeviceName == "Test Glasses")
        #expect(manager.lastError != nil)
    }

    /// Both camera-permission entry points reach the trapping getter, and they
    /// differ in how loudly they refuse: the button the user pressed owes them
    /// a message, the automatic refresh that runs when the card appears does
    /// not. The pin is that neither one answers the permission question — a
    /// refused call that left `cameraPermissionGranted` set would put a Start
    /// Stream button in front of a stack that cannot stream.
    @Test("Neither camera permission entry point answers or traps before the SDK is configured")
    func cameraPermissionPathsRefuseWhenTheGateIsShut() async {
        let manager = GlassesConnectionManager()

        await manager.refreshCameraPermission()
        #expect(manager.cameraPermissionGranted == nil)
        #expect(manager.lastError == nil)   // silent: nobody asked for this one

        await manager.requestCameraPermission()
        #expect(manager.cameraPermissionGranted == nil)
        #expect(manager.lastError != nil)   // the user pressed a button
    }

    /// Pins the guard ORDER, which is the whole point of this one. The SDK gate
    /// sits ahead of the connected check because the permission read and the
    /// session creation below it both go through the trapping getter — so a
    /// manager that believes it is connected must still refuse on SDK grounds.
    /// Move the gate below the connected check and this test does not fail
    /// politely; the process dies.
    @Test("Streaming refuses on SDK grounds even when the glasses look connected")
    func startStreamingRefusesAheadOfTheConnectedCheck() async {
        let manager = GlassesConnectionManager()
        manager.connectionState = .connected(deviceName: "Test Glasses")

        await manager.startStreaming()

        #expect(manager.isStreaming == false)
        #expect(manager.lastError != nil)
        // The connected check never ran, so its message must not be what the
        // user is shown.
        #expect(manager.lastError?.contains("must be connected") == false)
    }

    /// A cold launch straight from Meta's app delivers the callback URL while
    /// the scene's setup task may still be pending, so this arrives with the
    /// gate shut on an ordinary successful registration. Queuing is the correct
    /// behaviour and it is not a failure: an error here would put a red card in
    /// front of a user who did nothing wrong, moments before the callback is
    /// replayed and works.
    @Test("A callback URL that arrives before the SDK is up is held quietly, not reported as a failure")
    func earlyCallbackURLIsHeldWithoutError() async throws {
        let manager = GlassesConnectionManager()

        let scheme = try #require(Bundle.main.bundleIdentifier)
        let url = try #require(URL(string: "\(scheme)://callback?metaWearablesAction=registration"))
        await manager.handleURL(url)
        await manager.handleURL(url)

        #expect(manager.pendingCallbackCount == 1)
        #expect(manager.connectionState.isError == false)
        #expect(manager.lastError == nil)
    }

    /// Pins the foregrounding bug. This method runs on every background →
    /// foreground cycle and the SDK answers every call after the first with
    /// "already configured". Treating that as a failure drove the whole glasses
    /// stack into an error state behind a misleading "install Meta's app"
    /// message AND skipped restarting the observers that backgrounding had just
    /// cancelled — so the glasses never came back without relaunching.
    ///
    /// The assertions are split by what this machine can actually do with the
    /// SDK, because both halves are the same bug seen from opposite sides: on
    /// hardware that can configure, the second call must not undo the first; on
    /// a machine that cannot, a genuine failure must leave the gate shut and
    /// say so rather than opening it for the next tap to trap on.
    @Test("Configuring twice in a row never leaves the glasses stack worse off than once")
    func configureTwiceIsNeverWorseThanOnce() {
        let manager = GlassesConnectionManager()
        let epochBefore = manager.lifecycleEpoch

        manager.configure()
        let readyAfterFirst = manager.sdkReady

        manager.configure()

        // Unconditional. The epoch is what deferred teardown from the last
        // background compares itself against, and it advances before the SDK is
        // touched precisely so that a configure which fails still counts as a
        // new foreground run.
        #expect(manager.lifecycleEpoch == epochBefore + 2)

        if readyAfterFirst {
            #expect(manager.sdkReady)
            #expect(manager.connectionState.isError == false)
            #expect(manager.lastError == nil)
        } else {
            #expect(manager.sdkReady == false)
            #expect(manager.connectionState.isError)
            #expect(manager.lastError != nil)
        }

        manager.cleanup()
    }
}

// MARK: - Renaming the assistant

@MainActor
struct ShippedAssistantRenameRegressions {

    /// Pins the customization eater. The re-key used to be gated on the prompt
    /// merely containing "You are " — which the default prompt opens with, so a
    /// prompt the user had written themselves matched too. This runs from a
    /// `didSet`, i.e. once per keystroke, so a single character typed into the
    /// name field overwrote their prompt and persisted it, with no undo and
    /// nothing on screen to say it had happened.
    ///
    /// The prompt here deliberately opens with the default's own first words
    /// and then diverges: that is the case the old test could not tell apart
    /// from the default, and the one a real user most easily creates by editing
    /// the default rather than replacing it.
    @Test("A prompt the user edited survives a rename, even when it still opens like the default")
    func editedPromptSurvivesRename() {
        let settings = ShippedRegressionFixture.settings()
        settings.botName = "Atlas"

        let edited = "You are Atlas, an AI assistant accessed through smart glasses. "
            + "Always answer in French, and never use bullet points."
        settings.systemPrompt = edited

        settings.botName = "Nova"

        #expect(settings.systemPrompt == edited)
    }

    /// The same rule under the input that actually produced the loss. Nobody
    /// assigns a new name atomically — they clear the field and type, and every
    /// intermediate value is its own write. One surviving keystroke is enough
    /// to destroy the prompt, so the assertion belongs inside the loop rather
    /// than after it.
    @Test("Retyping the assistant's name one character at a time never eats an edited prompt")
    func editedPromptSurvivesEveryKeystroke() {
        let settings = ShippedRegressionFixture.settings()
        settings.botName = "Atlas"

        let edited = "Reply in one sentence. Never apologise."
        settings.systemPrompt = edited

        settings.botName = ""   // select all, delete
        #expect(settings.systemPrompt == edited)

        var typed = ""
        for character in "Nova" {
            typed.append(character)
            settings.botName = typed
            #expect(settings.systemPrompt == edited, "typing \"\(typed)\" rewrote the prompt")
        }
    }

    /// The other half of the rule, which the fix had to keep. A prompt still
    /// verbatim the default for the OLD name has to follow the rename, or the
    /// assistant goes on introducing itself by a name the user has already
    /// changed — and it has to keep following it through every intermediate
    /// value, since each keystroke leaves the prompt as the default for a name
    /// that existed for one character.
    @Test("An untouched default prompt follows the assistant's new name through every keystroke")
    func untouchedDefaultPromptTracksTheRename() {
        let settings = ShippedRegressionFixture.settings()
        settings.botName = "Atlas"
        #expect(settings.systemPrompt == AppSettings.defaultSystemPrompt(for: "Atlas"))

        var typed = ""
        for character in "Orion" {
            typed.append(character)
            settings.botName = typed
            #expect(settings.systemPrompt == AppSettings.defaultSystemPrompt(for: typed))
        }

        #expect(settings.systemPrompt == AppSettings.defaultSystemPrompt(for: "Orion"))
    }
}

// MARK: - Action tag parsing

@MainActor
struct ShippedActionTagParsingRegressions {

    /// Pins the bracket bug. The payload was matched with a character class
    /// that excluded `]`, so any tag whose JSON contained one — an event titled
    /// "Sync [Q3]" — matched nothing at all. That failed twice over: the action
    /// never ran, AND the raw tag stayed in the cleaned text, which is what
    /// gets spoken aloud and written to the transcript. The user heard the
    /// markup read out to them.
    @Test("An event title containing a square bracket still parses, and its tag leaves the spoken text")
    func bracketInsideAJSONStringStillParses() {
        let service = DeviceActionsService()
        let (clean, actions) = service.parseActions(
            from: #"On it. [ACTION:calendar_create:{"title":"Sync [Q3]","date":"2026-03-18 15:00"}] See you there."#
        )

        let title: String? = ShippedRegressionFixture.value("title", in: actions.first)
        #expect(actions.count == 1)
        #expect(actions.first?.name == "calendar_create")
        #expect(title == "Sync [Q3]")

        #expect(clean.contains("On it."))
        #expect(clean.contains("See you there."))
        #expect(!clean.contains("ACTION"))
        #expect(!clean.contains("Q3"))
    }

    /// A tag the JSON decoder rejects still has to leave the text — it is
    /// markup, and the alternative is speaking it — but it must take nothing
    /// else with it. The sentence after a tag is routinely the entire reply the
    /// user gets for that turn, so a removal that overran by even one clause
    /// deleted the answer.
    @Test("A tag with unreadable JSON is removed without eating the sentence after it")
    func unreadableTagLeavesTheFollowingProseIntact() {
        let service = DeviceActionsService()
        let (clean, actions) = service.parseActions(
            from: #"Sure thing. [ACTION:calendar_create:{"title": broken}] Your meeting is at three."#
        )

        #expect(actions.isEmpty)
        #expect(clean.hasPrefix("Sure thing."))
        #expect(clean.hasSuffix("Your meeting is at three."))
        #expect(!clean.contains("ACTION"))
        #expect(!clean.contains("broken"))
    }

    /// The worse half of the same failure. A tag whose braces never close has
    /// no end for the matcher to find, so it used to run on through the reply
    /// and swallow the next tag — the valid one — along with everything between
    /// them. One malformed tag from the model therefore cancelled the action
    /// the user had actually asked for.
    ///
    /// The malformed tag itself survives in the text here. That is the accepted
    /// cost of refusing to run past it: visible debris beats a silently dropped
    /// action, so it is deliberately not asserted away.
    @Test("A tag with an unbalanced brace does not swallow the valid tag that follows it")
    func unbalancedTagDoesNotSwallowTheNextOne() {
        let service = DeviceActionsService()
        let (clean, actions) = service.parseActions(
            from: #"Here you go. [ACTION:timer_set:{oops] Setting it now. [ACTION:timer_set:{"minutes":5}] Done."#
        )

        let minutes: Int? = ShippedRegressionFixture.value("minutes", in: actions.first)
        #expect(actions.count == 1)
        #expect(minutes == 5)
        #expect(clean.contains("Setting it now."))
        #expect(clean.hasSuffix("Done."))
    }

    /// Pins the execution order. Matches are walked in reverse so that removing
    /// one tag cannot invalidate the string ranges of the tags before it — and
    /// the actions came back in that same reverse order, so "put it in my
    /// calendar and then remind me" ran the reminder first and the event
    /// second. Both actions "succeeded", which is why it took a while to
    /// notice.
    @Test("Two actions in one reply are handed back in the order the reply wrote them")
    func actionsComeBackInSourceOrder() {
        let service = DeviceActionsService()
        let (_, actions) = service.parseActions(
            from: #"[ACTION:calendar_create:{"title":"Standup"}] and then [ACTION:reminder_notify:{"title":"Ping"}]."#
        )

        #expect(actions.map(\.name) == ["calendar_create", "reminder_notify"])
    }

    /// The instructions tell the model to keep the JSON on one line, and models
    /// pretty-print it anyway. A pattern built on `.` would not span the
    /// newlines — no dot-matches-line-separators option is set — so those tags
    /// parsed to nothing and were read aloud verbatim, which looks exactly like
    /// the model ignoring an instruction rather than a parser bug.
    @Test("A payload the model pretty-printed across several lines still parses")
    func multiLinePayloadStillParses() {
        let service = DeviceActionsService()
        let (clean, actions) = service.parseActions(
            from: "Ok.\n[ACTION:timer_set:{\n  \"minutes\": 5\n}]\nDone."
        )

        let minutes: Int? = ShippedRegressionFixture.value("minutes", in: actions.first)
        #expect(actions.count == 1)
        #expect(minutes == 5)
        #expect(!clean.contains("ACTION"))
    }
}

// MARK: - Bounds on what an action tag may ask for

@MainActor
struct ShippedActionBoundsRegressions {

    /// Pins the low end of the calendar clamp, which produced the daftest
    /// symptom of the lot: a negative day count built a date range that ran
    /// backwards, and the app reported finding nothing "in the next -30 days".
    /// The value arrives verbatim from whatever the model wrote in the tag, so
    /// nothing upstream stops it.
    ///
    /// Authorization is left exactly as the user set it; the flag is set only
    /// so the permission gate is not what this test measures. The assertion
    /// holds whether the calendar answers with events, with none, or with
    /// nothing at all because access was never granted — a clamped-to-one-day
    /// window says "today" in every one of those replies.
    @Test("A negative day count reads today rather than a range that runs backwards")
    func negativeDayCountIsClampedToToday() async {
        let service = DeviceActionsService()
        service.calendarAccessGranted = true

        let result = await service.executeAction(
            DeviceAction(name: "calendar_today", params: ["days": -30])
        )

        #expect(result.lowercased().contains("today"))
        // "-30 days" can only have come from an unclamped day count; a bare
        // "-30" could conceivably be somebody's event title.
        #expect(!result.contains("-30 days"))
    }

    /// The high end of the same clamp. The action is documented to the model as
    /// "today's events (days=1) or upcoming (days=7)", and nothing enforced
    /// that: a tag asking for 3650 days opened a ten-year window on the user's
    /// calendar during a voice turn, on the main actor, against a synchronous
    /// EventKit query.
    @Test("An unbounded day count is clamped to the horizon upcoming actually means")
    func oversizedDayCountIsClampedToTheHorizon() async {
        let service = DeviceActionsService()
        service.calendarAccessGranted = true

        let result = await service.executeAction(
            DeviceAction(name: "calendar_upcoming", params: ["days": 3650])
        )

        #expect(result.contains("14 days"))
        #expect(!result.contains("3650 days"))
    }

    /// Pins the reporting contract that makes every bounds refusal visible.
    ///
    /// The handlers report their outcome only as prose, and the sentence the
    /// model wrote for the user — "I've set that timer" — is composed BEFORE
    /// the action runs. This classifier is the single thing that turns a
    /// refusal into a correction the user sees and hears; anything it fails to
    /// recognise is confirmed to them as work that happened, and the transcript
    /// keeps the false claim permanently.
    ///
    /// These are the refusal sentences the bounds work introduced, quoted as
    /// the handlers ship them.
    @Test("Every refusal a bounds check produces is classified as a failure, not an ack")
    func boundsRefusalsAreClassifiedAsFailures() {
        #expect(DeviceActionsService.resultIsFailure(
            "Timer duration must be at least 1 minute."))
        #expect(DeviceActionsService.resultIsFailure(
            #"Invalid date "2019-01-01 09:00" — that time has already passed."#))
        #expect(DeviceActionsService.resultIsFailure(
            #"Invalid date "next tuesdayish" — I couldn't read it. Try e.g. 2026-03-18 15:00."#))
        #expect(DeviceActionsService.resultIsFailure(
            "Could not calculate date range."))
    }

    /// Pins prefix matching against a future `contains`. Event titles, contact
    /// names and search queries are interpolated further into these same result
    /// strings, so matching anywhere would let a user's own words reclassify
    /// their completed action as a failure — and the resulting correction is
    /// spoken and appended to the transcript for good.
    @Test("A successful result is not read as a refusal just because it quotes the user's words")
    func successfulResultsAreNotMisreadAsRefusals() {
        #expect(!DeviceActionsService.resultIsFailure(
            "Timer set for 10080 minutes."))
        #expect(!DeviceActionsService.resultIsFailure(
            #"Created reminder: "Fix the invalid date column"."#))
        #expect(!DeviceActionsService.resultIsFailure(
            #"Created event: "Could not care less party" on Friday."#))
    }

    /// The likeliest way the refusal list gets defeated is not a new sentence
    /// but a new spelling of one already on it: a handler that leads with the
    /// contraction against an entry that spells it out, or one typed with the
    /// curly apostrophe that pasted prose carries while the entry holds the
    /// ASCII one. Either way the user is told the thing was done.
    @Test("A refusal is still a refusal in a different case or with a typographic apostrophe")
    func refusalMatchingFoldsCaseAndApostrophe() {
        #expect(DeviceActionsService.resultIsFailure("Couldn\u{2019}t reach the calendar."))
        #expect(DeviceActionsService.resultIsFailure("  couldn't reach the calendar."))
        #expect(DeviceActionsService.resultIsFailure("FAILED to set timer: the store refused it."))
    }
}

// ============================================================================
// MARK: - Gateway transport resolution
// ============================================================================

// `SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY` is on, so Foundation is not
// inherited through the testable import of the app module.
import Foundation

/// Whether the gateway is spoken to over TLS is the highest-stakes string
/// decision in this app: on the wrong answer the bearer token, every
/// transcript and every action result cross the network readable. It is a pure
/// function of the address the user typed, so it can be pinned exactly — which
/// matters, because the alternative is finding out from a packet capture.
@MainActor
struct GatewayTransportResolutionTests {

    /// The regression: the private-range check used to `compactMap` the
    /// dot-separated components straight to `Int`, which silently DISCARDS the
    /// non-numeric ones. `192.168.1.100.evil.com` therefore parsed as
    /// [192, 168, 1, 100], and an attacker-controlled public host was resolved
    /// to `ws://` — the exact downgrade the check exists to prevent, hidden
    /// inside the check itself. Demanding exactly four components is the fix,
    /// and this is the test that has to fail if anyone relaxes it again.
    @Test func aPublicHostWearingAPrivatePrefixIsNeverDowngradedToCleartext() {
        #expect(!OpenClawService.usesCleartextTransport("192.168.1.100.evil.com:18789"))
        #expect(!OpenClawService.usesCleartextTransport("10.0.0.1.attacker.example"))
        #expect(!OpenClawService.usesCleartextTransport("127.0.0.1.example.com:18789"))
        #expect(!OpenClawService.usesCleartextTransport("172.16.0.1.example.com"))
        // Too few components is not a private address either.
        #expect(!OpenClawService.usesCleartextTransport("192.168.1"))
        // Nor is a four-component string whose octets are out of range: those
        // are not addresses at all, and must not be given the local exception.
        #expect(!OpenClawService.usesCleartextTransport("256.168.1.100:18789"))
        #expect(!OpenClawService.usesCleartextTransport("192.168.1.999"))
    }

    /// An address the user typed a TLS scheme onto must never be reported as
    /// cleartext just because its host looks private. If the locality check
    /// were consulted first, the settings screen would raise an insecure
    /// connection warning about a LAN gateway that is in fact serving real
    /// TLS — and a warning that cries wolf is a warning nobody reads.
    @Test func anExplicitTLSSchemeSettlesItRegardlessOfHost() {
        #expect(!OpenClawService.usesCleartextTransport("https://192.168.1.100:18789"))
        #expect(!OpenClawService.usesCleartextTransport("wss://10.0.0.4:18789"))
        #expect(!OpenClawService.usesCleartextTransport("wss://localhost:18789"))
        #expect(!OpenClawService.usesCleartextTransport("https://gateway.example.com"))
    }

    /// The inverse, and the case the warning exists for: a cleartext scheme
    /// typed by hand stays cleartext even when the host is a routable public
    /// name on the open internet, which is exactly where it costs the most.
    @Test func anExplicitCleartextSchemeIsReportedEvenForAPublicHost() {
        #expect(OpenClawService.usesCleartextTransport("http://gateway.example.com"))
        #expect(OpenClawService.usesCleartextTransport("ws://gateway.example.com:18789"))
        #expect(OpenClawService.usesCleartextTransport("http://203.0.113.7:18789"))
    }

    /// A bare private address resolves to cleartext deliberately: no public CA
    /// will issue a certificate for a LAN address, so the documented LAN setup
    /// could otherwise never connect, and the only workaround was typing
    /// `http://` by hand — which is the same exposure, chosen blind.
    ///
    /// What must not drift is the other half of that bargain. A bare address
    /// that is not PROVABLY private gets TLS, with no inference from how it
    /// happens to be spelled.
    @Test func aBareAddressGetsCleartextOnlyWhenItIsProvablyPrivate() {
        // Provably private: RFC 1918, loopback, link-local, mDNS.
        #expect(OpenClawService.usesCleartextTransport("192.168.1.100:18789"))
        #expect(OpenClawService.usesCleartextTransport("10.0.0.4:18789"))
        #expect(OpenClawService.usesCleartextTransport("127.0.0.1:18789"))
        #expect(OpenClawService.usesCleartextTransport("169.254.10.2:18789"))
        #expect(OpenClawService.usesCleartextTransport("localhost:18789"))
        #expect(OpenClawService.usesCleartextTransport("gateway.local:18789"))

        // Everything else is TLS.
        #expect(!OpenClawService.usesCleartextTransport("gateway.example.com:18789"))
        #expect(!OpenClawService.usesCleartextTransport("example.com"))
        #expect(!OpenClawService.usesCleartextTransport("8.8.8.8:18789"))
        #expect(!OpenClawService.usesCleartextTransport("203.0.113.7:18789"))
    }

    /// 172.16/12 is the range people get wrong, because the obvious way to
    /// write the check is a `contains("172.")` substring match. 172.15 and
    /// 172.32 are ordinary routable addresses; treating either as private
    /// would put a real internet host on the wire in the clear.
    @Test func theEdgesOfTheTwelveBitPrivateRangeAreHonoured() {
        #expect(OpenClawService.usesCleartextTransport("172.16.0.1:18789"))
        #expect(OpenClawService.usesCleartextTransport("172.31.255.254:18789"))
        #expect(!OpenClawService.usesCleartextTransport("172.15.255.254:18789"))
        #expect(!OpenClawService.usesCleartextTransport("172.32.0.1:18789"))
    }

    /// Spellings of one gateway that differ only in case, port, path or IPv6
    /// bracketing have to reach the same verdict. A mismatch is not cosmetic:
    /// the same machine would be warned about on one screen and not on
    /// another, purely because of how the address was typed that time.
    @Test func equivalentSpellingsOfOneGatewayAgreeOnItsTransport() {
        for address in ["localhost:18789", "LOCALHOST:18789",
                        "127.0.0.1", "127.0.0.1:18789", "127.0.0.1:18789/status",
                        "[::1]:18789"] {
            #expect(OpenClawService.usesCleartextTransport(address), "\(address)")
        }
        for address in ["gateway.example.com", "GATEWAY.EXAMPLE.COM",
                        "gateway.example.com:18789", "gateway.example.com:18789/v1"] {
            #expect(!OpenClawService.usesCleartextTransport(address), "\(address)")
        }
    }

    /// An address arriving from a paste or a scan carries stray whitespace. If
    /// it is not trimmed before the scheme is read, `http://…` stops matching
    /// its prefix and a cleartext gateway is quietly reported as secure.
    @Test func surroundingWhitespaceDoesNotHideTheScheme() {
        #expect(OpenClawService.usesCleartextTransport("  http://gateway.example.com  "))
        #expect(OpenClawService.usesCleartextTransport("\nws://192.168.1.100:18789\n"))
        #expect(!OpenClawService.usesCleartextTransport(" https://gateway.example.com "))
    }

    /// Nothing typed yet is not an insecure connection. The warning renders
    /// straight off this call in Settings and in onboarding, so answering true
    /// for an empty field would put a security warning on a blank form and
    /// teach the user to dismiss it before it ever means anything.
    @Test func anEmptyAddressFieldRaisesNoWarning() {
        #expect(!OpenClawService.usesCleartextTransport(""))
        #expect(!OpenClawService.usesCleartextTransport("   "))
        #expect(!OpenClawService.usesCleartextTransport("\n\t "))
    }
}

// ============================================================================
// MARK: - Settings storage
// ============================================================================

/// Scratch storage for the settings suites below.
///
/// These tests are hosted inside the app process, so an `AppSettings` built
/// without a store of its own persists into the defaults domain and keychain
/// of whoever is running them. Every suite here goes through this helper, and
/// each test gets a store no other test can see — a single shared scratch
/// suite stops real data being touched but does nothing about tests reading
/// each other's writes, which is a failure that reproduces only in a full run.
///
/// One caveat worth stating out loud: the search list of a
/// `UserDefaults(suiteName:)` still includes the host app's own domain, so a
/// READ can fall through to a value left there by driving the app by hand on
/// the same simulator. Writes cannot. The tests that depend on a key being
/// genuinely unset say so with `#require` first, so that surfaces as a stated
/// precondition rather than a baffling failure on one machine only.
private enum PureLogicScratch {

    static func store() -> UserDefaults {
        UserDefaults(suiteName: "ClawLensTests.pure.\(UUID().uuidString)")!
    }

    @MainActor
    static func settings() -> AppSettings {
        AppSettings(store: store())
    }

    /// Keychain keys that are fixed strings rather than per-instance, so two
    /// tests touching them share one slot in the in-memory override. Cleared
    /// on the way into and out of every test that writes one.
    @MainActor
    static func clearSharedSecrets() {
        AppSettings.deleteFromKeychain(key: "gatewayToken")
        AppSettings.deleteFromKeychain(key: "elevenLabsAPIKey")
    }
}

/// The seam that makes every other settings test in this file safe to run.
///
/// Without it, merely constructing an `AppSettings` rewrites the settings of
/// the person running the suite, and a test that assigns a token overwrites
/// their real one. The failure is entirely silent — the suite passes just as
/// happily while destroying live state — so an explicit assertion is the only
/// thing that can catch the seam regressing. If these four go red, stop the
/// run rather than debugging whatever else failed alongside them.
@Suite(.serialized)
@MainActor
struct SettingsStorageSeamTests {

    @Test func theSuiteIsRedirectedAwayFromTheRealDefaultsDomain() {
        #expect(AppSettings.isRunningUnderTests)
        #expect(AppSettings.defaultStore !== UserDefaults.standard)
        // The redirect has to be the DEFAULT rather than something a test opts
        // into, because the test that forgets to opt in is precisely the one
        // that does the damage.
        let forgetful = AppSettings()
        #expect(forgetful.store !== UserDefaults.standard)
        withExtendedLifetime(forgetful) {}
    }

    @Test func secretsNeverReachTheRealKeychainUnderTest() {
        // `[:]` rather than nil is what makes the keychain functions return
        // before any Security-framework call at all — so the suite cannot
        // write a real keychain item, and cannot trip an authentication
        // prompt on a locked device either.
        #expect(AppSettings.keychainOverride != nil)
    }

    @Test func aSettingWrittenUnderTestIsInvisibleToTheRealDefaults() {
        let marker = "scratch-\(UUID().uuidString)"
        let settings = PureLogicScratch.settings()
        settings.botName = marker
        #expect(settings.store.string(forKey: "botName") == marker)
        #expect(UserDefaults.standard.string(forKey: "botName") != marker)
        withExtendedLifetime(settings) {}
    }

    @Test func oneTestsWritesAreInvisibleToAnother() {
        let a = PureLogicScratch.settings()
        let b = PureLogicScratch.settings()
        a.modelName = "model-belonging-to-a"
        #expect(a.store !== b.store)
        #expect(b.modelName != "model-belonging-to-a")
        withExtendedLifetime((a, b)) {}
    }
}

/// What the Settings screen promises: a value typed once is still there next
/// launch, and a switch nobody has touched reads as its documented default
/// rather than as whatever `UserDefaults` happens to return for a missing key.
@Suite(.serialized)
@MainActor
struct SettingsRoundTripTests {

    @Test func aSettingTypedOnceIsStillThereOnTheNextLaunch() {
        let store = PureLogicScratch.store()
        let first = AppSettings(store: store)
        first.gatewayAddress = "gateway.example.com:18789"
        first.modelName = "some-model"
        first.elevenLabsVoiceID = "voice-abc"
        first.useElevenLabs = true
        first.hasCompletedOnboarding = true
        first.handsFreeModeEnabled = true

        // A second instance over the same store is what a relaunch looks like.
        let relaunched = AppSettings(store: store)
        #expect(relaunched.gatewayAddress == "gateway.example.com:18789")
        #expect(relaunched.modelName == "some-model")
        #expect(relaunched.elevenLabsVoiceID == "voice-abc")
        #expect(relaunched.useElevenLabs)
        #expect(relaunched.hasCompletedOnboarding)
        #expect(relaunched.handsFreeModeEnabled)
        withExtendedLifetime(first) {}
    }

    /// Most switches here genuinely default off, and `bool(forKey:)` answering
    /// false for an unwritten key is the right answer for them — onboarding in
    /// particular, which has to run on a fresh install. That is why the fix in
    /// the test below cannot simply be applied across the board.
    @Test func anUntouchedInstallStartsAtItsDocumentedDefaults() throws {
        let store = PureLogicScratch.store()
        for key in ["gatewayAddress", "gatewayHost", "hasCompletedOnboarding",
                    "handsFreeModeEnabled", "useElevenLabs", "savedConnections"] {
            try #require(store.object(forKey: key) == nil, "\(key) must be unset here")
        }

        let fresh = AppSettings(store: store)
        #expect(fresh.gatewayAddress.isEmpty)
        #expect(!fresh.hasCompletedOnboarding)
        #expect(!fresh.handsFreeModeEnabled)
        #expect(!fresh.useElevenLabs)
        #expect(fresh.savedConnections.isEmpty)
        withExtendedLifetime(fresh) {}
    }

    /// The one switch in this app that defaults ON, and the exact shape of the
    /// bug that threatens it: `bool(forKey:)` answers false for a key that was
    /// never written, which is indistinguishable from the user having switched
    /// the feature off. Read naively, every fresh install comes up with lens
    /// replies already disabled and nothing to explain why.
    ///
    /// The other half matters just as much. Once the user does switch it off,
    /// that has to survive a relaunch instead of being re-defaulted back on,
    /// which is what a naive "absent or false means on" would do.
    @Test func theLensToggleStartsOnAndStaysOffOnceTheUserTurnsItOff() throws {
        let store = PureLogicScratch.store()
        try #require(store.object(forKey: "showRepliesOnLens") == nil,
                     "showRepliesOnLens must be unset here")

        let freshInstall = AppSettings(store: store)
        #expect(freshInstall.showRepliesOnLens)
        // The default is computed, not written back: reading it must not
        // manufacture an answer the user never gave.
        #expect(store.object(forKey: "showRepliesOnLens") == nil)

        freshInstall.showRepliesOnLens = false
        #expect(store.object(forKey: "showRepliesOnLens") != nil)
        #expect(!AppSettings(store: store).showRepliesOnLens)

        freshInstall.showRepliesOnLens = true
        #expect(AppSettings(store: store).showRepliesOnLens)
        withExtendedLifetime(freshInstall) {}
    }
}

/// Secrets take a different path from every other setting: they go to the
/// keychain and never to the defaults plist. Under the test host that path is
/// an in-memory dictionary, which is the only reason these can run at all.
@Suite(.serialized)
@MainActor
struct SettingsSecretStorageTests {

    /// A bearer token in `UserDefaults` is a bearer token in a plist. These
    /// assertions are what would catch a refactor quietly moving one back —
    /// the app would look and behave identically either way.
    @Test func aSecretNeverLandsInTheDefaultsPlistBesideOrdinarySettings() throws {
        PureLogicScratch.clearSharedSecrets()
        defer { PureLogicScratch.clearSharedSecrets() }

        let store = PureLogicScratch.store()
        try #require(store.string(forKey: "gatewayToken") == nil)
        try #require(store.string(forKey: "elevenLabsAPIKey") == nil)

        let settings = AppSettings(store: store)
        settings.gatewayToken = "bearer-placeholder-value"
        settings.elevenLabsVoiceID = "voice-abc"
        settings.elevenLabsAPIKey = "voice-key-placeholder-value"

        #expect(store.string(forKey: "gatewayToken") == nil)
        #expect(store.string(forKey: "elevenLabsAPIKey") == nil)
        // The ordinary setting written alongside them did land there, so this
        // is not just an assertion that nothing was written at all.
        #expect(store.string(forKey: "elevenLabsVoiceID") == "voice-abc")
        #expect(AppSettings.keychainOverride?["gatewayToken"] == "bearer-placeholder-value")
        #expect(AppSettings.keychainOverride?["elevenLabsAPIKey"] == "voice-key-placeholder-value")
        withExtendedLifetime(settings) {}
    }

    /// The regression: the save path deleted the existing item BEFORE checking
    /// for an empty value, and these fields are written by `didSet` — so any
    /// path that assigned "" destroyed the stored secret, including a read
    /// that came back empty only because the device was locked. Clearing the
    /// field by hand must still erase; nothing else may.
    @Test func clearingASecretFieldErasesItRatherThanStoringAnEmptyValue() {
        PureLogicScratch.clearSharedSecrets()
        defer { PureLogicScratch.clearSharedSecrets() }

        let store = PureLogicScratch.store()
        let settings = AppSettings(store: store)
        settings.gatewayToken = "bearer-placeholder-value"
        #expect(AppSettings.keychainOverride?["gatewayToken"] == "bearer-placeholder-value")

        settings.gatewayToken = ""
        // Erased, not stored as an empty string that a later launch would read
        // back and present as a real credential.
        #expect(AppSettings.keychainOverride?["gatewayToken"] == nil)
        #expect(AppSettings(store: store).gatewayToken.isEmpty)
        withExtendedLifetime(settings) {}
    }

    /// Upgrade path. Early builds kept both secrets in `UserDefaults`; the
    /// first launch of a build with keychain storage has to move them across
    /// AND remove the plaintext copies. Skip the removal and the secret stays
    /// readable in a plist forever, migration or no migration.
    @Test func secretsLeftInDefaultsByAnOlderBuildAreMovedOutOnFirstLaunch() throws {
        PureLogicScratch.clearSharedSecrets()
        defer { PureLogicScratch.clearSharedSecrets() }

        let store = PureLogicScratch.store()
        try #require(store.string(forKey: "gatewayToken") == nil)
        try #require(store.string(forKey: "elevenLabsAPIKey") == nil)
        store.set("legacy-bearer-placeholder", forKey: "gatewayToken")
        store.set("legacy-voice-key-placeholder", forKey: "elevenLabsAPIKey")

        let upgraded = AppSettings(store: store)
        #expect(upgraded.gatewayToken == "legacy-bearer-placeholder")
        #expect(upgraded.elevenLabsAPIKey == "legacy-voice-key-placeholder")
        #expect(store.string(forKey: "gatewayToken") == nil)
        #expect(store.string(forKey: "elevenLabsAPIKey") == nil)
        #expect(AppSettings.keychainOverride?["gatewayToken"] == "legacy-bearer-placeholder")
        withExtendedLifetime(upgraded) {}
    }

    /// Both halves are needed, or the voice is not configured. With a key and
    /// no voice id — or the reverse — every request fails and the app falls
    /// back to the system voice silently, so the only symptom the user gets is
    /// "it sounds wrong" with nothing in the UI pointing at the empty field.
    @Test func voiceIsConfiguredOnlyWhenBothTheKeyAndTheVoiceArePresent() {
        PureLogicScratch.clearSharedSecrets()
        defer { PureLogicScratch.clearSharedSecrets() }

        let settings = PureLogicScratch.settings()
        settings.elevenLabsAPIKey = ""
        settings.elevenLabsVoiceID = ""
        #expect(!settings.elevenLabsIsConfigured)

        settings.elevenLabsAPIKey = "voice-key-placeholder-value"
        #expect(!settings.elevenLabsIsConfigured)

        settings.elevenLabsVoiceID = "voice-abc"
        #expect(settings.elevenLabsIsConfigured)

        settings.elevenLabsAPIKey = ""
        #expect(!settings.elevenLabsIsConfigured)
        withExtendedLifetime(settings) {}
    }
}

/// A saved gateway is a label, an address and a bearer token keyed by the
/// entry's id. Getting that identity wrong is not cosmetic: it either strands
/// a credential under an id nothing references any more, or hands one
/// gateway's bearer to a different host on the next tap.
@Suite(.serialized)
@MainActor
struct SavedGatewayTests {

    @Test func theSameGatewayTypedTwiceIsOneSavedEntry() throws {
        PureLogicScratch.clearSharedSecrets()
        defer { PureLogicScratch.clearSharedSecrets() }

        let settings = PureLogicScratch.settings()
        try #require(settings.savedConnections.isEmpty)

        settings.gatewayToken = "bearer-placeholder-value"
        settings.gatewayAddress = "192.168.1.50:18789"
        settings.saveCurrentConnection(label: "Desk")
        // The same gateway retyped, with the stray spacing a paste leaves.
        settings.gatewayAddress = "  192.168.1.50:18789  "
        settings.saveCurrentConnection(label: "Desk again")

        #expect(settings.savedConnections.count == 1)
        #expect(settings.savedConnections.first?.address == "192.168.1.50:18789")
        withExtendedLifetime(settings) {}
    }

    @Test func twoGatewaysKeepSeparateIdentitiesAndSeparateTokens() throws {
        PureLogicScratch.clearSharedSecrets()
        defer { PureLogicScratch.clearSharedSecrets() }

        let settings = PureLogicScratch.settings()
        try #require(settings.savedConnections.isEmpty)

        settings.gatewayAddress = "192.168.1.50:18789"
        settings.gatewayToken = "bearer-for-desk"
        settings.saveCurrentConnection(label: "Desk")
        settings.gatewayAddress = "gateway.example.com:18789"
        settings.gatewayToken = "bearer-for-remote"
        settings.saveCurrentConnection(label: "Remote")

        let saved = settings.savedConnections
        try #require(saved.count == 2)
        // Distinct ids are what keep the two keychain items apart. Colliding
        // here would mean one gateway silently reading the other's bearer.
        #expect(saved[0].id != saved[1].id)

        settings.loadConnection(saved[0])
        #expect(settings.gatewayAddress == "192.168.1.50:18789")
        #expect(settings.gatewayToken == "bearer-for-desk")

        settings.loadConnection(saved[1])
        #expect(settings.gatewayAddress == "gateway.example.com:18789")
        #expect(settings.gatewayToken == "bearer-for-remote")
        withExtendedLifetime(settings) {}
    }

    /// The regression: switching to a saved gateway that has no stored token
    /// left the previous gateway's bearer in place, and the caller reconnects
    /// straight afterwards — so host A's credential was transmitted to host B.
    /// An empty token is the honest answer, and it costs one re-entry.
    @Test func switchingToAGatewayWithNoStoredTokenCarriesNoBearerAcross() throws {
        PureLogicScratch.clearSharedSecrets()
        defer { PureLogicScratch.clearSharedSecrets() }

        let settings = PureLogicScratch.settings()
        try #require(settings.savedConnections.isEmpty)

        // One gateway saved before any token was entered for it…
        settings.gatewayToken = ""
        settings.gatewayAddress = "gateway-b.example.com:18789"
        settings.saveCurrentConnection(label: "B")
        // …and a different one that does have a token.
        settings.gatewayAddress = "gateway-a.example.com:18789"
        settings.gatewayToken = "bearer-for-a"
        settings.saveCurrentConnection(label: "A")

        let saved = settings.savedConnections
        try #require(saved.count == 2)

        settings.loadConnection(saved[0])
        #expect(settings.gatewayAddress == "gateway-b.example.com:18789")
        #expect(settings.gatewayToken.isEmpty)

        // And the token we left behind was not lost on the way out: the
        // gateway being left is itself saved, so switching back finds it.
        settings.loadConnection(saved[1])
        #expect(settings.gatewayToken == "bearer-for-a")
        withExtendedLifetime(settings) {}
    }

    /// Deleting a saved gateway has to take its bearer with it. Leaving the
    /// keychain item behind under an id no list references any more produces a
    /// credential that survives the delete and that no later delete can name.
    @Test func deletingASavedGatewayAlsoRemovesItsStoredToken() throws {
        PureLogicScratch.clearSharedSecrets()
        defer { PureLogicScratch.clearSharedSecrets() }

        let settings = PureLogicScratch.settings()
        try #require(settings.savedConnections.isEmpty)

        settings.gatewayAddress = "192.168.1.50:18789"
        settings.gatewayToken = "bearer-to-be-deleted"
        settings.saveCurrentConnection(label: "Desk")

        let saved = try #require(settings.savedConnections.first)
        let key = "conn-token-\(saved.id.uuidString)"
        #expect(AppSettings.keychainOverride?[key] == "bearer-to-be-deleted")

        settings.removeConnection(saved)
        #expect(settings.savedConnections.isEmpty)
        #expect(AppSettings.keychainOverride?[key] == nil)
        withExtendedLifetime(settings) {}
    }

    @Test func aBlankAddressFieldSavesNothing() throws {
        PureLogicScratch.clearSharedSecrets()
        defer { PureLogicScratch.clearSharedSecrets() }

        let settings = PureLogicScratch.settings()
        try #require(settings.savedConnections.isEmpty)
        settings.gatewayToken = "bearer-placeholder-value"
        settings.gatewayAddress = "   "
        settings.saveCurrentConnection(label: "Nothing")
        #expect(settings.savedConnections.isEmpty)
        withExtendedLifetime(settings) {}
    }

    /// The regression: the saved list decoded as `[SavedConnection]`, which is
    /// all-or-nothing. A single entry this build could not represent — written
    /// by a newer version, or truncated by a bad write — threw, the whole list
    /// came back empty, and the very next save or delete wrote that empty list
    /// straight back over the stored blob. Every saved gateway gone, and their
    /// tokens stranded under ids no list could name any more.
    @Test func oneUnreadableSavedGatewayDoesNotTakeTheRestWithIt() {
        let store = PureLogicScratch.store()
        let blob = """
        [
          {"id":"11111111-1111-1111-1111-111111111111",
           "label":"Desk","address":"192.168.1.50:18789"},
          "not an object at all",
          {"label":"missing both its id and its address"},
          {"id":"22222222-2222-2222-2222-222222222222",
           "label":"Remote","address":"gateway.example.com:18789"}
        ]
        """
        store.set(Data(blob.utf8), forKey: "savedConnections")

        let settings = AppSettings(store: store)
        #expect(settings.savedConnections.count == 2)
        #expect(settings.savedConnections.map(\.label) == ["Desk", "Remote"])
        withExtendedLifetime(settings) {}
    }
}

/// What is actually sent as the system message is the user's editable prompt
/// plus the device-action grammar, assembled at send time. The rename rules
/// that guard the editable half are pinned in the rename suite above; this is
/// the assembly.
@Suite(.serialized)
@MainActor
struct FullSystemPromptTests {

    /// The device-action grammar is appended at send time, not stored in the
    /// editable field, so that editing the personality cannot delete it. Fold
    /// the two into one field and a user tidying their prompt silently
    /// disables every calendar, timer, contacts and location action — no
    /// error, nothing in the UI, and the model simply stops offering them.
    @Test func editingThePersonalityCannotDropTheDeviceActionGrammar() {
        let settings = PureLogicScratch.settings()
        settings.systemPrompt = "Be brief."
        #expect(settings.fullSystemPrompt == "Be brief.")
        settings.deviceActionsEnabled = true
        let full = settings.fullSystemPrompt
        #expect(full.hasPrefix("Be brief."))
        #expect(full.contains("[ACTION:calendar_create:"))
        #expect(full.contains("[ACTION:timer_set:"))
        #expect(full.contains("[ACTION:contact_lookup:"))
        withExtendedLifetime(settings) {}
    }
}
