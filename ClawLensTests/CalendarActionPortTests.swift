import Foundation
import Testing
import UserNotifications
@testable import ClawLens

// MARK: - Fixtures

/// One calendar for the whole file, in the machine's own time zone, so the
/// dates below mean the same thing to the code under test as they do here.
private nonisolated enum CalendarPortFixture {

    static let calendar = Calendar(identifier: .gregorian)

    static func date(
        _ year: Int, _ month: Int, _ day: Int,
        _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0
    ) -> Date {
        calendar.date(
            from: DateComponents(
                year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        )!
    }
}

// MARK: - What "today's schedule" covers (finding 27)

/// `start = Date()`, `end = start + 1 day` is a rolling twenty-four hours, not
/// a day. At 22:10 "what's on my calendar today" answered with tomorrow's 07:00
/// flight under the heading "Today's schedule:", and the time-only line carried
/// no date to correct the impression.
struct ScheduleWindowPortTests {

    private let lateEvening = CalendarPortFixture.date(2026, 9, 2, 22, 10)

    @Test func oneDayMeansTheRestOfTodayAndNoFurther() {
        let end = DeviceActionsService.scheduleWindowEnd(
            daysAhead: 1, from: lateEvening, calendar: CalendarPortFixture.calendar)
        #expect(end == CalendarPortFixture.date(2026, 9, 3))
    }

    @Test func tomorrowsEarlyFlightFallsOutsideTodaysWindow() {
        let end = DeviceActionsService.scheduleWindowEnd(
            daysAhead: 1, from: lateEvening, calendar: CalendarPortFixture.calendar)!
        let flight = CalendarPortFixture.date(2026, 9, 3, 7, 0)
        #expect(flight > end)
        // …and was inside the rolling window this replaces, which is how it
        // came to be read out as today's schedule.
        #expect(flight < lateEvening.addingTimeInterval(24 * 3600))
    }

    @Test func aQuestionAskedAtBreakfastStillReachesTheWholeDay() {
        let breakfast = CalendarPortFixture.date(2026, 9, 2, 7, 30)
        let end = DeviceActionsService.scheduleWindowEnd(
            daysAhead: 1, from: breakfast, calendar: CalendarPortFixture.calendar)!
        #expect(CalendarPortFixture.date(2026, 9, 2, 19, 0) < end)
    }

    @Test func longerWindowsStillMeanNDaysFromNow() {
        // Only the single-day case claims to be a calendar day, so only it is
        // clamped. "Next 3 days:" means what it always did.
        let end = DeviceActionsService.scheduleWindowEnd(
            daysAhead: 3, from: lateEvening, calendar: CalendarPortFixture.calendar)
        #expect(end == CalendarPortFixture.calendar.date(
            byAdding: .day, value: 3, to: lateEvening))
    }
}

// MARK: - What a schedule line says (finding 28)

/// One time-only formatter served every window, so a `calendar_upcoming` answer
/// spanning up to fourteen days was a flat list of clock times: a week with a
/// daily standup read as five byte-identical lines. The ten-line cap then
/// dropped the remainder with nothing saying it had.
struct ScheduleLinePortTests {

    private let mondayStandup = CalendarPortFixture.date(2026, 9, 7, 9, 0)
    private let tuesdayStandup = CalendarPortFixture.date(2026, 9, 8, 9, 0)

    private func entries(_ count: Int) -> [DeviceActionsService.ScheduleEntry] {
        (0..<count).map { index in
            DeviceActionsService.ScheduleEntry(
                title: "Event \(index)",
                start: mondayStandup.addingTimeInterval(Double(index) * 3600),
                isAllDay: false,
                location: nil
            )
        }
    }

    private func allDay(_ title: String, _ start: Date) -> DeviceActionsService.ScheduleEntry {
        DeviceActionsService.ScheduleEntry(
            title: title, start: start, isAllDay: true, location: nil)
    }

    @Test func aMultiDayListingDistinguishesTheSameTimeOnDifferentDays() {
        let week = DeviceActionsService.scheduleFormatter(daysAhead: 7)
        #expect(week.string(from: mondayStandup) != week.string(from: tuesdayStandup))
    }

    @Test func todaysListingStaysTerse() {
        // Everything in a one-day answer is today, so the date would be noise
        // in something read aloud and paged across the lens.
        let today = DeviceActionsService.scheduleFormatter(daysAhead: 1)
        #expect(today.dateStyle == .none)
        #expect(today.string(from: mondayStandup) == today.string(from: tuesdayStandup))
    }

    @Test func truncationIsStatedRatherThanSilent() {
        let formatter = DeviceActionsService.scheduleFormatter(daysAhead: 7)
        let lines = DeviceActionsService.scheduleLines(from: entries(12), formatter: formatter)
        #expect(lines.count == 11)
        #expect(lines.last == "…and 2 more.")
    }

    @Test func aListThatFitsGetsNoTail() {
        let formatter = DeviceActionsService.scheduleFormatter(daysAhead: 7)
        let lines = DeviceActionsService.scheduleLines(from: entries(10), formatter: formatter)
        #expect(lines.count == 10)
        #expect(lines.allSatisfy { $0.hasPrefix("• ") })
        #expect(DeviceActionsService.scheduleLines(from: [], formatter: formatter).isEmpty)
    }

    /// The tail is appended, never prefixed, so the answer still begins with
    /// the header `resultIsFailure` has always read.
    @Test func theOverflowTailDoesNotReclassifyTheAnswer() {
        let formatter = DeviceActionsService.scheduleFormatter(daysAhead: 7)
        let lines = DeviceActionsService.scheduleLines(from: entries(12), formatter: formatter)
        let answer = "Next 7 days:\n" + lines.joined(separator: "\n")
        #expect(!DeviceActionsService.resultIsFailure(answer))
    }

    @Test func theAllDayAndLocationShapeIsUnchangedForToday() {
        let formatter = DeviceActionsService.scheduleFormatter(daysAhead: 1)
        let entry = DeviceActionsService.ScheduleEntry(
            title: "Holiday", start: mondayStandup, isAllDay: true, location: "Austin")
        let lines = DeviceActionsService.scheduleLines(from: [entry], formatter: formatter)
        #expect(lines == ["• All day: Holiday (Austin)"])
    }

    @Test func aMultiDayListingDatesItsAllDayRowsToo() {
        // The rows most likely to repeat across a fourteen-day window were the
        // ones that skipped the formatter entirely. One title on two days — a
        // daily all-day entry is the case that produced byte-identical lines,
        // and the date is the only thing that can tell them apart. Two
        // DIFFERENT titles would differ with the fix reverted and prove
        // nothing.
        let week = DeviceActionsService.scheduleFormatter(daysAhead: 7)
        let lines = DeviceActionsService.scheduleLines(
            from: [allDay("Company holiday", mondayStandup),
                   allDay("Company holiday", tuesdayStandup)],
            formatter: week)
        #expect(lines.count == 2)
        #expect(lines[0] != lines[1])
        // The date is added, not substituted: it still says it is all day.
        #expect(lines.allSatisfy { $0.contains("all day") })
    }

    @Test func aTimedRowIsUntouchedByTheAllDayBranch() {
        let week = DeviceActionsService.scheduleFormatter(daysAhead: 7)
        let timed = DeviceActionsService.ScheduleEntry(
            title: "Standup", start: mondayStandup, isAllDay: false, location: nil)
        #expect(DeviceActionsService.scheduleTimeLabel(for: timed, formatter: week)
                == week.string(from: mondayStandup))
    }
}

// MARK: - The instant a reminder actually fires (finding 30)

/// The guard compared a full-precision date while the trigger was built from
/// minute-granularity components, so a target inside the current minute passed
/// the check and then resolved to an instant already gone. With `.year` pinned
/// there is no later match at all, `add` accepts the well-formed request, and
/// "Notification scheduled" is returned for something that can never deliver.
struct NotificationFirePortTests {

    @Test func theSecondsAreKept() {
        let target = CalendarPortFixture.date(2026, 9, 2, 15, 30, 42)
        let fire = DeviceActionsService.notificationFire(
            at: target, calendar: CalendarPortFixture.calendar)
        #expect(fire?.fireDate == target)
        #expect(fire?.components.second == 42)
    }

    @Test func theFireDateIsWhatTheGuardHasToJudge() {
        // 15:30:42, asked for at 15:30:12: half a minute ahead, and floored to
        // the minute it is twelve seconds in the past. The fire date is the one
        // that tells the truth about it — the parsed date passed the old guard
        // and the trigger built from it had already gone.
        let asked = CalendarPortFixture.date(2026, 9, 2, 15, 30, 42)
        let now = CalendarPortFixture.date(2026, 9, 2, 15, 30, 12)
        let fire = DeviceActionsService.notificationFire(
            at: asked, calendar: CalendarPortFixture.calendar)!
        #expect(fire.fireDate > now)
        let flooredToTheMinute = CalendarPortFixture.calendar.date(
            from: CalendarPortFixture.calendar.dateComponents(
                [.year, .month, .day, .hour, .minute], from: asked))!
        #expect(flooredToTheMinute < now)
    }

    /// The components are the ones the handler hands to
    /// `UNCalendarNotificationTrigger`, so the seconds asked for have to survive
    /// all the way into the fire date the trigger resolves.
    @Test func theTriggerFiresAtTheSecondThatWasAskedFor() {
        // Far enough out that the next match is unambiguous, with a seconds
        // field that is not zero — the field the old component set dropped.
        let calendar = Calendar.current
        let base = calendar.date(byAdding: .day, value: 400, to: Date())!
        var parts = calendar.dateComponents([.year, .month, .day], from: base)
        parts.hour = 9
        parts.minute = 7
        parts.second = 53
        let target = calendar.date(from: parts)!

        let fire = DeviceActionsService.notificationFire(at: target, calendar: calendar)!
        let trigger = UNCalendarNotificationTrigger(
            dateMatching: fire.components, repeats: false)
        let fires = trigger.nextTriggerDate()
        #expect(fires != nil)
        #expect(calendar.component(.second, from: fires ?? Date()) == 53)
    }
}

// MARK: - Handing off to another app (finding 25)

/// `UIApplication.open` is fire-and-forget unless its result is read, and
/// `openInMaps` returns a `@discardableResult` Bool that was discarded — so a
/// handoff iOS refused (the app backgrounded, which is its ordinary posture with
/// the glasses on) returned "Opening…", which `resultIsFailure` reads as a
/// completed action. The wearer heard the call being placed and no call was
/// placed.
struct HandoffResultPortTests {

    @Test func aRefusedHandoffReadsAsAFailure() {
        let refused = DeviceActionsService.handoffResult(
            opened: false, success: "Opening phone to call 5551234567.", subject: "the phone")
        #expect(DeviceActionsService.resultIsFailure(refused))
        #expect(!refused.contains("Opening phone"))
    }

    @Test func everyHandoffSubjectStaysInsideTheFailurePrefixContract() {
        for subject in ["the phone", "Messages", "Mail", "Maps", "www.example.com"] {
            let refused = DeviceActionsService.handoffResult(
                opened: false, success: "Opening \(subject).", subject: subject)
            #expect(DeviceActionsService.resultIsFailure(refused), "\(subject)")
        }
    }

    @Test func anAcceptedHandoffIsUnchangedAndStillReadsAsSuccess() {
        // The success sentences are the ones that shipped, byte for byte, and
        // they are only returned on iOS's own true.
        let success = "Opening Mail to someone@example.com."
        let reported = DeviceActionsService.handoffResult(
            opened: true, success: success, subject: "Mail")
        #expect(reported == success)
        #expect(!DeviceActionsService.resultIsFailure(reported))
    }
}

// MARK: - Whose answer the GPS wait is accepting (finding 29)

/// CoreLocation hands its delegate no request identity, so a callback cannot say
/// which `requestLocation()` it is answering and the two delegate methods
/// resumed whatever wait they found. What can be tracked is whether the request
/// out there still has a waiter — which stops a callback from an abandoned
/// request answering a wait armed after it, and nothing more. Once the next
/// caller has armed its own wait the gate cannot tell that straggler from the
/// callback it is waiting for; the `stopUpdatingLocation()` the `abandoned()`
/// sites issue is what keeps the straggler from existing.
///
/// Results are bound to a `let` before they are asserted: `#expect` takes its
/// argument as an autoclosure, and a `mutating` call cannot be made on the
/// immutable capture.
struct LocationRequestGatePortTests {

    @Test func aCallbackFromAnAbandonedRequestAnswersNothing() {
        var gate = DeviceActionsService.LocationRequestGate()
        gate.requestSent()
        let deadlineOwnsIt = gate.abandoned()       // the 12s deadline gives up
        let straggler = gate.callbackArrived()      // request 1's error, later
        #expect(deadlineOwnsIt)
        #expect(!straggler)
    }

    @Test func theGateAloneCannotTellTheNextWaitsCallbackFromTheStraggler() {
        // The real indoor ordering, not the convenient one: the deadline gives
        // up at twelve seconds, the next search arms its own wait at thirteen,
        // and request 1's late `kCLErrorLocationUnknown` lands at thirteen and
        // a half — BEFORE the new request's own callback, which is the whole
        // point, since the case being defended against is cold indoors where no
        // fix is coming soon.
        //
        // The gate is a single Bool that `requestSent()` re-arms and carries no
        // request identity, so it accepts the straggler. The line that closes
        // THAT case is `stopUpdatingLocation()` in the supersede and deadline
        // paths, which ends the abandoned request so no straggler is coming.
        // This records the gate's real boundary so nobody deletes that call
        // believing the gate covers it.
        var gate = DeviceActionsService.LocationRequestGate()
        gate.requestSent()
        let deadlineGaveUp = gate.abandoned()
        gate.requestSent()                          // the next search arms
        let stragglerAccepted = gate.callbackArrived()
        #expect(deadlineGaveUp)
        #expect(stragglerAccepted)
    }

    @Test func theOrdinaryFixStillAnswersAndClosesTheRequest() {
        var gate = DeviceActionsService.LocationRequestGate()
        gate.requestSent()
        #expect(gate.isOutstanding)
        let answered = gate.callbackArrived()
        let deadlineHasNothingLeft = gate.abandoned()
        #expect(answered)
        #expect(!deadlineHasNothingLeft)
        #expect(!gate.isOutstanding)
    }

    /// The first search of a session, and the reason `stopUpdatingLocation()`
    /// is not called unconditionally: there is nothing out there to stop.
    @Test func anUnarmedGateAcceptsNothing() {
        var gate = DeviceActionsService.LocationRequestGate()
        let callback = gate.callbackArrived()
        let supersede = gate.abandoned()
        #expect(!callback)
        #expect(!supersede)
        #expect(!gate.isOutstanding)
    }
}
