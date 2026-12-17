import Foundation
import EventKit
import Contacts
import CoreLocation
import MapKit
import UserNotifications
import UIKit

/// Parses structured action commands from bot responses and executes them
/// using native iOS frameworks (Calendar, Contacts, Maps, Notifications, URL schemes).
///
/// Action format in bot responses:
/// ```
/// [ACTION:action_name:{"key":"value"}]
/// ```
@Observable
final class DeviceActionsService: NSObject, CLLocationManagerDelegate {

    // MARK: - Public State

    let review = DeviceActionReview()
    var lastActionResult: String?
    var lastActionError: String?

    // MARK: - Permission State

    var calendarAccessGranted: Bool = false
    var contactsAccessGranted: Bool = false
    var locationAccessGranted: Bool = false
    var notificationsAccessGranted: Bool = false

    // MARK: - Private

    private let eventStore = EKEventStore()
    private let contactStore = CNContactStore()
    private let locationManager = CLLocationManager()
    private var locationContinuation: CheckedContinuation<CLLocation, any Error>?
    private var locationTimeout: Task<Void, Never>?
    private var locationRequestID: UUID?
    /// Whether the one-shot request that is out still has an owner. See
    /// `LocationRequestGate`.
    private var locationRequest = LocationRequestGate()
    /// How long a one-shot location request may hold up an action turn in
    /// the foreground.
    private static let locationWaitLimit: TimeInterval = 12
    /// The limit instead, with the app in the background under When-In-Use.
    /// See `locationWait`.
    private static let backgroundLocationWaitLimit: TimeInterval = 6
    private var currentLocation: CLLocation?

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBest

        // Check current permission states
        refreshPermissionStates()
    }

    // MARK: - Permission Requests

    @ObservationIgnored var calendarAccessForTesting: (() async -> Bool)?

    func requestCalendarAccess() async {
        if let calendarAccessForTesting {
            calendarAccessGranted = await calendarAccessForTesting()
            return
        }
        do {
            let granted = try await eventStore.requestFullAccessToEvents()
            await MainActor.run { calendarAccessGranted = granted }
        } catch {
            await MainActor.run { calendarAccessGranted = false }
        }
    }

    func requestContactsAccess() async {
        let granted = (try? await contactStore.requestAccess(for: .contacts)) ?? false
        // Limited access is access, whatever the request reports for it — see
        // `contactsReadable`. Read after the request, so an answer given just
        // now counts.
        let readable = granted
            || Self.contactsReadable(CNContactStore.authorizationStatus(for: .contacts))
        await MainActor.run { contactsAccessGranted = readable }
    }

    func requestLocationAccess() {
        locationManager.requestWhenInUseAuthorization()
    }

    func requestNotificationAccess() async {
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
            await MainActor.run { notificationsAccessGranted = granted }
        } catch {
            await MainActor.run { notificationsAccessGranted = false }
        }
    }

    func refreshPermissionStates() {
        calendarAccessGranted = EKEventStore.authorizationStatus(for: .event) == .fullAccess
        contactsAccessGranted = Self.contactsReadable(CNContactStore.authorizationStatus(for: .contacts))

        let locStatus = locationManager.authorizationStatus
        locationAccessGranted = locStatus == .authorizedWhenInUse || locStatus == .authorizedAlways

        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            await MainActor.run {
                notificationsAccessGranted = settings.authorizationStatus == .authorized
            }
        }
    }

    /// Whether a Contacts status lets a search run at all.
    ///
    /// `.limited` is iOS 18's "Select Contacts": the user shared some people
    /// and not others. It IS access — the search runs, over the shared subset
    /// — and it was read as none, so every lookup went back through
    /// `requestContactsAccess`, which in that state shows no prompt. What
    /// limited access changes is what a miss means; see `contactMissText`.
    nonisolated static func contactsReadable(_ status: CNAuthorizationStatus) -> Bool {
        status == .authorized || status == .limited
    }

    /// Whether the app is in the background — the phone locked or pocketed
    /// during a hands-free turn, which the `audio` background mode keeps
    /// running. iOS puts up no permission prompt there, and CoreLocation will
    /// not start a fix for a When-In-Use app.
    ///
    /// `.inactive` is deliberately not background: the app is inactive while
    /// a permission alert is on screen, and while Control Center or a banner
    /// is pulled over it.
    private var isInBackground: Bool {
        UIApplication.shared.applicationState == .background
    }

    // MARK: - CLLocationManagerDelegate

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        Task { @MainActor in
            // The cache is written either way: a fix that arrives after its own
            // request was abandoned is still a fix, and the freshness check in
            // `requestSingleLocation` already decides whether it is usable.
            self.currentLocation = location
            // The wait is not. A callback that no longer owns the request it
            // came from would otherwise answer whichever wait is armed NOW —
            // and cancel that wait's deadline on the way past.
            guard self.locationRequest.callbackArrived() else { return }
            let continuation = self.locationContinuation
            self.locationContinuation = nil
            self.locationRequestID = nil
            self.locationTimeout?.cancel()
            self.locationTimeout = nil
            continuation?.resume(returning: location)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in
            // This is the callback that matters most. `requestLocation()` is
            // documented to report `kCLErrorLocationUnknown` here when it
            // cannot get a fix quickly, so a failure landing after the
            // twelve-second deadline is the ordinary case indoors — and
            // unguarded it threw that error at whichever wait is armed now,
            // failing a map search that had a fix of its own coming.
            guard self.locationRequest.callbackArrived() else { return }
            let continuation = self.locationContinuation
            self.locationContinuation = nil
            self.locationRequestID = nil
            self.locationTimeout?.cancel()
            self.locationTimeout = nil
            continuation?.resume(throwing: error)
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            let status = manager.authorizationStatus
            self.locationAccessGranted = status == .authorizedWhenInUse || status == .authorizedAlways
        }
    }

    // MARK: - Action Parsing

    /// Extracts action commands from a bot response string.
    /// Returns (cleanedText, actions) where cleanedText has action tags removed.
    func parseActions(from response: String) -> (String, [DeviceAction]) {
        var cleanedText = response
        var actions: [DeviceAction] = []

        // `[^]]` excluded ']' from the payload, so any tag whose JSON contained
        // one — a title like "Sync [Q3]" — matched nothing: the action never
        // ran AND the raw tag survived in cleanedText, so it was spoken aloud
        // and persisted. A tempered lazy token instead: `[\s\S]` also spans
        // newlines (`.` would not, and no dotMatchesLineSeparators is set here,
        // so a pretty-printed payload would silently parse to nothing), while
        // `(?!\[ACTION:)` stops a match with an unbalanced brace from running
        // past the tag and swallowing the next valid one.
        let pattern = #"\[ACTION:(\w+):(\{(?:(?!\[ACTION:)[\s\S])*?\})\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return (response, [])
        }

        let matches = regex.matches(in: response, range: NSRange(response.startIndex..., in: response))

        for match in matches.reversed() {
            guard let fullRange = Range(match.range, in: response),
                  let nameRange = Range(match.range(at: 1), in: response),
                  let jsonRange = Range(match.range(at: 2), in: response) else { continue }

            let actionName = String(response[nameRange])
            let jsonString = String(response[jsonRange])

            if let data = jsonString.data(using: .utf8),
               let params = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                actions.append(DeviceAction(name: actionName, params: params))
            }

            cleanedText.removeSubrange(fullRange)
        }

        // Matches are walked in reverse so tag removal doesn't invalidate the
        // remaining string ranges — but that leaves `actions` in reverse
        // document order, so "create the event, then remind me" executed the
        // reminder first. Restore source order.
        return (cleanedText.trimmingCharacters(in: .whitespacesAndNewlines), Array(actions.reversed()))
    }

    // MARK: - Result Classification

    /// The phrases every failure and refusal below begins with.
    ///
    /// The handlers report their outcome only as prose — `executeAction` hands
    /// back a bare String — so the phrase a result STARTS with is the only thing
    /// that separates "created it" from "couldn't". That makes this list a
    /// CONTRACT with the handlers rather than a description of them: a handler
    /// that invents a failure sentence outside these prefixes is confirmed to
    /// the user as work that happened. Any new refusal must begin with one of
    /// them.
    ///
    /// Prefix, not `contains`: event titles, contact names and search queries
    /// are interpolated further into these strings, and matching anywhere would
    /// let a user's own words classify their turn.
    static let failurePrefixes: [String] = [
        "failed", "missing", "unknown", "invalid",
        // All four spellings of the same refusal, since the handlers use the
        // contraction as readily as the two words.
        "could not", "couldn't", "cannot", "can't",
        // Two failures that lead with their subject rather than the verb.
        "search failed", "navigation failed", "navigation cancelled",
        // Denied permissions, which are refusals however politely worded.
        "calendar access", "contacts access", "location access",
        "notification access",
        "timer duration", "only http",
    ]

    /// Whether a result from `executeAction` reads as a failure or a refusal.
    ///
    /// Case and apostrophe are folded before matching, because the likeliest way
    /// this list gets defeated is not a new sentence but a new spelling of one
    /// already here: a handler starting "Couldn't" against a prefix that reads
    /// "could not", or one typed with the curly U+2019 that pasted-in prose
    /// carries while the prefix holds the ASCII one.
    static func resultIsFailure(_ result: String) -> Bool {
        let text = result
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .lowercased()
        return failurePrefixes.contains { text.hasPrefix($0) }
    }

    nonisolated static let stopped = "Could not continue. Device action approval ended."

    /// Run synchronous store operations off the main actor in a child task.
    /// A detached task would lose cancellation while waiting for authorization.
    nonisolated private static func storeOperation(
        _ operation: @escaping @Sendable () async -> String
    ) async -> String {
        await withTaskGroup(of: String.self) { group in
            group.addTask { await operation() }
            return await group.next() ?? stopped
        }
    }

    /// Execute a single action and return a result string for context.
    @MainActor
    func executeAction(
        _ action: DeviceAction, authorized: @escaping DeviceActionAuthorization
    ) async -> String {
        guard authorized() else { return Self.stopped }
        lastActionError = nil

        switch action.name {

        // MARK: Calendar Actions
        case "calendar_today", "calendar_upcoming":
            return await fetchUpcomingEvents(params: action.params, authorized: authorized)

        case "calendar_create":
            return await createCalendarEvent(params: action.params, authorized: authorized)

        case "reminder_create":
            return await createReminder(params: action.params, authorized: authorized)

        // MARK: Contact Actions
        case "contact_lookup":
            return await lookupContact(params: action.params, authorized: authorized)

        // MARK: Location Actions
        case "location_current":
            return await getCurrentLocation(authorized: authorized)

        case "location_search":
            return await searchNearby(params: action.params, authorized: authorized)

        case "location_navigate":
            return await openNavigation(params: action.params, authorized: authorized)

        // MARK: Notification Actions
        case "timer_set":
            return await setTimer(params: action.params, authorized: authorized)

        case "reminder_notify":
            return await scheduleNotification(params: action.params, authorized: authorized)

        // MARK: URL Scheme Actions
        case "phone_call":
            return await openURLScheme(scheme: "tel", params: action.params, authorized: authorized)

        case "send_text":
            return await openURLScheme(scheme: "sms", params: action.params, authorized: authorized)

        case "send_email":
            return await openURLScheme(scheme: "mailto", params: action.params, authorized: authorized)

        case "open_url":
            return await openURL(params: action.params, authorized: authorized)

        default:
            return "Unknown action: \(action.name)"
        }
    }

    // MARK: - Calendar Implementation

    static func scheduleDays(_ params: [String: Any]) -> Int {
        min(max(params["days"] as? Int ?? 1, 1), 14)
    }

    private func fetchUpcomingEvents(params: [String: Any], authorized: @escaping DeviceActionAuthorization) async -> String {
        if !calendarAccessGranted {
            await requestCalendarAccess()
            guard authorized() else { return Self.stopped }
            if !calendarAccessGranted { return "Calendar access not granted." }
        }

        // Clamped at both ends. `days` arrives verbatim from whatever the model
        // put in the action tag, and neither `calendar_today` nor
        // `calendar_upcoming` promises an unbounded horizon: `{"days": 3650}`
        // read a ten-year window under an action the system prompt describes as
        // "today's events (days=1) or upcoming (days=7)". Both documented
        // values survive the clamp untouched.
        //
        // The low end was the sillier half — a negative value built an inverted
        // predicate range and then reported "No events in the next -30 days."
        // Fourteen days is as far ahead as "upcoming" means here, and the
        // ten-event cap below still applies either way.
        let daysAhead = Self.scheduleDays(params)
        let start = Date()
        guard let end = Self.scheduleWindowEnd(daysAhead: daysAhead, from: start) else {
            return "Could not calculate date range."
        }
        // `events(matching:)` is a SYNCHRONOUS query against the calendar
        // database, and this service is MainActor-isolated — so a large store, a
        // sync in flight, or plain contention froze the whole app in the middle
        // of a voice turn: nothing redrew, and a hands-free turn stalled with the
        // mic open.
        //
        // A fresh store is built on the far side rather than capturing the shared
        // `eventStore`, which belongs to this actor. EventKit authorization is
        // app-wide rather than per-instance, so the permission behaviour is
        // unchanged. The formatting goes with it and only the finished String
        // comes back, so no EKEvent — none of which are Sendable — escapes.
        return await Self.storeOperation {
            guard await authorized() else { return DeviceActionsService.stopped }
            let store = EKEventStore()
            let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
            // Lifted out of EventKit before anything is formatted: EKEvent is
            // not Sendable and must not escape this task, and the two
            // decisions below are otherwise only reachable with a real store
            // and real events in it.
            guard await authorized() else { return DeviceActionsService.stopped }
            let entries = store.events(matching: predicate)
                .sorted { $0.startDate < $1.startDate }
                .map {
                    DeviceActionsService.ScheduleEntry(
                        title: $0.title ?? "Untitled",
                        start: $0.startDate,
                        isAllDay: $0.isAllDay,
                        location: $0.location
                    )
                }

            if entries.isEmpty {
                return daysAhead == 1
                    ? "No events scheduled for today."
                    : "No events in the next \(daysAhead) days."
            }

            let lines = DeviceActionsService.scheduleLines(
                from: entries,
                formatter: DeviceActionsService.scheduleFormatter(daysAhead: daysAhead)
            )

            let header = daysAhead == 1 ? "Today's schedule:" : "Next \(daysAhead) days:"
            return "\(header)\n\(lines.joined(separator: "\n"))"
        }
    }

    /// Where the window a schedule answer covers ENDS.
    ///
    /// For one day that is the end of today, not now + 24 hours. The rolling
    /// window put tomorrow's events under the heading "Today's schedule:" for
    /// every question asked after midday — at 22:10 "what's on my calendar
    /// today" answered with tomorrow's 07:00 flight, and the time-only line
    /// carried no date to correct the impression — while today's own remaining
    /// evening fell outside a window that no longer reached it.
    ///
    /// `start` stays `Date()` either way, and it is a window BOUND rather than
    /// a filter: `predicateForEvents` matches every event OVERLAPPING the
    /// window, so the meeting the wearer is sitting in still comes back and
    /// still prints under its own start time. Only events that have wholly
    /// ended fall out.
    ///
    /// Longer windows keep meaning "the next N days from now" — only the
    /// single-day case claims to be a calendar day, so only it is clamped.
    nonisolated static func scheduleWindowEnd(
        daysAhead: Int, from start: Date, calendar: Calendar = .current
    ) -> Date? {
        guard daysAhead == 1 else {
            return calendar.date(byAdding: .day, value: daysAhead, to: start)
        }
        return calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: start))
    }

    /// Time only for today, day AND time for anything longer.
    ///
    /// One formatter served every window, configured `dateStyle = .none`, so a
    /// `calendar_upcoming` answer spanning up to fourteen days was a flat list
    /// of clock times with no day attached: a week with a daily standup read as
    /// five byte-identical lines, and "Next 7 days:" gave the listener no way
    /// to place any of them.
    nonisolated static func scheduleFormatter(daysAhead: Int) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateStyle = daysAhead == 1 ? .none : .short
        formatter.timeStyle = .short
        return formatter
    }

    /// How one row names its time.
    ///
    /// All-day rows short-circuited the formatter entirely, so the date style a
    /// multi-day window asks for never reached them — the one kind of entry
    /// most likely to repeat across a fourteen-day answer. "Next 7 days:" came
    /// back as "• All day: Company holiday" twice over, undated. A one-day
    /// window still says just "All day", because there the date is the heading.
    nonisolated static func scheduleTimeLabel(
        for entry: ScheduleEntry, formatter: DateFormatter
    ) -> String {
        guard entry.isAllDay else { return formatter.string(from: entry.start) }
        guard formatter.dateStyle != .none else { return "All day" }
        let day = DateFormatter.localizedString(
            from: entry.start, dateStyle: .short, timeStyle: .none)
        return "\(day) all day"
    }

    /// The body of a schedule answer, and what it is leaving out.
    ///
    /// The ten-line cap stays — this is spoken aloud and paged across the lens
    /// — but it now says so, the way `lookupContact` does. Dropping the
    /// remainder silently let a busy week answer with ten times and no hint
    /// that eleven more existed. The tail is appended, never prefixed, so
    /// `resultIsFailure` still reads the header it always did.
    nonisolated static func scheduleLines(
        from entries: [ScheduleEntry], formatter: DateFormatter
    ) -> [String] {
        let shown = entries.prefix(10)
        var lines = shown.map { entry -> String in
            let time = Self.scheduleTimeLabel(for: entry, formatter: formatter)
            let location = entry.location.map { " (\($0))" } ?? ""
            return "• \(time): \(entry.title)\(location)"
        }
        let rest = entries.count - shown.count
        if rest > 0 {
            lines.append("…and \(rest) more.")
        }
        return lines
    }

    /// The four facts a schedule line needs, lifted out of EventKit.
    ///
    /// `EKEvent` is not Sendable and must not leave the child task that read
    /// it, and the formatting decisions above are otherwise only reachable with
    /// a real calendar store and real events in it.
    nonisolated struct ScheduleEntry: Sendable, Equatable {
        let title: String
        let start: Date
        let isAllDay: Bool
        let location: String?
    }

    private func createCalendarEvent(params: [String: Any], authorized: @escaping DeviceActionAuthorization) async -> String {
        if !calendarAccessGranted {
            await requestCalendarAccess()
            guard authorized() else { return Self.stopped }
            if !calendarAccessGranted { return "Calendar access not granted." }
        }

        guard let title = params["title"] as? String else {
            return "Missing event title."
        }

        // Parse date/time
        let startDate: Date
        if let dateStr = params["date"] as? String {
            let dateFormatter = DateFormatter()
            dateFormatter.locale = Locale(identifier: "en_US_POSIX")

            // Try multiple formats
            var parsed: Date?
            for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
                dateFormatter.dateFormat = format
                if let date = dateFormatter.date(from: dateStr) {
                    parsed = date
                    break
                }
            }
            // A date was asked for and we could not read it. Falling through to
            // the tomorrow-9am default filed a real event at a time nobody
            // requested and reported success for it — the same failure
            // `scheduleNotification` refuses below, and worth refusing here for
            // the same reason: a wrong entry in the calendar is harder to notice,
            // and harder to undo, than being told no.
            guard let date = parsed else {
                return "Invalid date \"\(dateStr)\" — I couldn't read it. "
                    + "Try e.g. 2026-03-18 15:00."
            }
            startDate = date
        } else {
            // No date supplied at all — default to tomorrow at 9am.
            var components = Calendar.current.dateComponents([.year, .month, .day], from: Date())
            components.day = (components.day ?? 1) + 1
            components.hour = 9
            components.minute = 0
            startDate = Calendar.current.date(from: components) ?? Date()
        }

        // Duration in minutes, default 60, clamped to 1 minute … 24 hours.
        // `duration * 60` is Int arithmetic, and Int multiplication traps on
        // overflow rather than wrapping — so a large enough number in an action
        // tag crashed the app instead of creating a silly event, exactly as an
        // unclamped timer length did. The low end matters too: a negative
        // duration built an event whose end precedes its start.
        let duration = min(max(params["duration"] as? Int ?? 60, 1), 24 * 60)
        let endDate = startDate.addingTimeInterval(TimeInterval(duration * 60))
        let location = params["location"] as? String
        let notes = params["notes"] as? String

        // The parsing above stays on this actor; the store work below does not.
        // `save` is a synchronous write to the calendar database, so a slow one
        // freezes the app mid-turn for the same reason the query in
        // `fetchUpcomingEvents` did. Only Sendable values cross, and the store is
        // built on the far side — EventKit authorization is app-wide, which is
        // what that fix relies on too.
        return await Self.storeOperation {
            guard await authorized() else { return DeviceActionsService.stopped }
            let store = EKEventStore()
            let event = EKEvent(eventStore: store)
            event.title = title
            event.calendar = store.defaultCalendarForNewEvents
            event.startDate = startDate
            event.endDate = endDate
            if let location { event.location = location }
            if let notes { event.notes = notes }

            do {
                guard await authorized() else { return DeviceActionsService.stopped }
                try store.save(event, span: .thisEvent)
                let formatter = DateFormatter()
                formatter.dateStyle = .medium
                formatter.timeStyle = .short
                return "Created event \"\(title)\" on \(formatter.string(from: startDate))."
            } catch {
                return "Failed to create event: \(error.localizedDescription)"
            }
        }
    }

    private func createReminder(params: [String: Any], authorized: @escaping DeviceActionAuthorization) async -> String {
        if EKEventStore.authorizationStatus(for: .reminder) != .fullAccess {
            let granted = (try? await eventStore.requestFullAccessToReminders()) ?? false
            guard authorized() else { return Self.stopped }
            // The answer IS the gate. It used to be thrown away, on the theory
            // that a refused grant makes the save fail and that failure gets
            // reported — but with no access there is no default list, so the
            // user heard "Failed to create reminder:" and EventKit's complaint
            // about a missing calendar, and went looking for a list instead of
            // a switch in Settings.
            if let refusal = Self.remindersAccessRefusal(
                granted: granted, status: EKEventStore.authorizationStatus(for: .reminder)
            ) {
                return refusal
            }
        }

        guard let title = params["title"] as? String else {
            return "Missing reminder title."
        }

        var dueDate: Date?
        if let dateStr = params["date"] as? String {
            let dateFormatter = DateFormatter()
            dateFormatter.locale = Locale(identifier: "en_US_POSIX")
            var parsed: Date?
            for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
                dateFormatter.dateFormat = format
                if let date = dateFormatter.date(from: dateStr) {
                    parsed = date
                    break
                }
            }
            // An unreadable date used to fall out of this loop having set no due
            // date and no alarm at all — the reminder was filed as a bare list
            // item, "Created reminder" was reported, and nothing ever went off.
            // The user only finds out by missing the thing they asked to be
            // reminded about. Refuse instead, the way `scheduleNotification`
            // already does.
            guard let date = parsed else {
                return "Invalid date \"\(dateStr)\" — I couldn't read it. "
                    + "Try e.g. 2026-03-18 15:00."
            }
            dueDate = date
        }
        let notes = params["notes"] as? String

        // Off the main actor for the same reason as the event save above, and if
        // anything more so: a reminder save syncs, so it has one more thing to
        // contend with. Parsing and its refusals stay on this side; only Sendable
        // values cross.
        return await Self.storeOperation { [dueDate] in
            guard await authorized() else { return DeviceActionsService.stopped }
            let store = EKEventStore()
            let reminder = EKReminder(eventStore: store)
            reminder.title = title
            reminder.calendar = store.defaultCalendarForNewReminders()
            if let dueDate {
                reminder.dueDateComponents = Calendar.current.dateComponents(
                    [.year, .month, .day, .hour, .minute],
                    from: dueDate
                )
                // Add an alarm at the due date
                reminder.addAlarm(EKAlarm(absoluteDate: dueDate))
            }
            if let notes { reminder.notes = notes }

            do {
                guard await authorized() else { return DeviceActionsService.stopped }
                try store.save(reminder, commit: true)
                return "Created reminder: \"\(title)\"."
            } catch {
                return "Failed to create reminder: \(error.localizedDescription)"
            }
        }
    }

    /// Why `reminder_create` cannot run once the Reminders request has
    /// answered, or nil when it can.
    ///
    /// Access is the request's grant OR a full-access status read afterwards,
    /// so a request that threw while access was in fact held does not refuse
    /// a save that would work. Both sentences open with "Can't", which is in
    /// `failurePrefixes` — "Reminders access…" is not, and would have been
    /// confirmed to the user as a reminder filed.
    nonisolated static func remindersAccessRefusal(
        granted: Bool, status: EKAuthorizationStatus
    ) -> String? {
        if granted || status == .fullAccess { return nil }
        if status == .restricted {
            return "Can't create the reminder — Reminders access is restricted on this phone."
        }
        return "Can't create the reminder — Reminders access is off for MetaClaw. "
            + "Turn it on in Settings > Privacy & Security > Reminders."
    }

    // MARK: - Contacts Implementation

    private func lookupContact(params: [String: Any], authorized: @escaping DeviceActionAuthorization) async -> String {
        if !contactsAccessGranted {
            await requestContactsAccess()
            guard authorized() else { return Self.stopped }
            if !contactsAccessGranted { return "Contacts access not granted." }
        }

        guard let name = params["name"] as? String else {
            return "Missing contact name."
        }
        // Read per lookup, not cached: the user can widen or narrow the shared
        // set in Settings at any time, and a miss means something different
        // under each.
        let limitedAccess = CNContactStore.authorizationStatus(for: .contacts) == .limited

        // `unifiedContacts(matching:)` is synchronous and walks the contacts
        // database; on this MainActor-isolated service a large address book
        // froze the UI mid-turn, exactly as `events(matching:)` did in
        // `fetchUpcomingEvents`. Same remedy: a fresh store off-main — Contacts
        // authorization is app-wide — with the formatting done there too, so
        // only the finished String crosses back and no CNContact escapes the
        // background task. The key descriptors and the predicate are built on
        // that side for the same reason: neither is Sendable.
        return await Self.storeOperation {
            let keysToFetch: [CNKeyDescriptor] = [
                CNContactGivenNameKey as CNKeyDescriptor,
                CNContactFamilyNameKey as CNKeyDescriptor,
                CNContactPhoneNumbersKey as CNKeyDescriptor,
                CNContactEmailAddressesKey as CNKeyDescriptor,
                CNContactBirthdayKey as CNKeyDescriptor,
                CNContactFormatter.descriptorForRequiredKeys(for: .fullName)
            ]

            let predicate = CNContact.predicateForContacts(matchingName: name)

            do {
                guard await authorized() else { return DeviceActionsService.stopped }
                let contacts = try CNContactStore()
                    .unifiedContacts(matching: predicate, keysToFetch: keysToFetch)

                if contacts.isEmpty {
                    return DeviceActionsService.contactMissText(
                        matching: name, limitedAccess: limitedAccess)
                }

                let results = contacts.prefix(3).map { contact -> String in
                    let fullName = CNContactFormatter.string(from: contact, style: .fullName) ?? "\(contact.givenName) \(contact.familyName)"
                    var info = [fullName]

                    for phone in contact.phoneNumbers {
                        let label = CNLabeledValue<CNPhoneNumber>.localizedString(forLabel: phone.label ?? "")
                        info.append("  Phone (\(label)): \(phone.value.stringValue)")
                    }

                    for email in contact.emailAddresses {
                        let label = CNLabeledValue<NSString>.localizedString(forLabel: email.label ?? "")
                        info.append("  Email (\(label)): \(email.value as String)")
                    }

                    if let birthday = contact.birthday,
                       let text = DeviceActionsService.birthdayText(birthday) {
                        info.append("  Birthday: \(text)")
                    }

                    return info.joined(separator: "\n")
                }

                return results.joined(separator: "\n\n")
            } catch {
                return "Failed to search contacts: \(error.localizedDescription)"
            }
        }
    }

    /// What a lookup that matched nobody says.
    ///
    /// Under full access that is the whole answer. Under limited access the
    /// search covered only the people the user chose to share, so "no such
    /// person" is a claim about the whole address book that this read cannot
    /// make: "call Sarah" became "you don't have a Sarah" for a Sarah who was
    /// never shared. It says what it searched instead, and how to widen it.
    /// Neither sentence opens with a `failurePrefixes` entry — the search ran.
    nonisolated static func contactMissText(matching name: String, limitedAccess: Bool) -> String {
        guard limitedAccess else { return "No contacts found matching \"\(name)\"." }
        return "No match for \"\(name)\" among the contacts you've shared with MetaClaw — "
            + "it can only see the ones you picked. "
            + "Share more in Settings > Privacy & Security > Contacts."
    }

    /// A contact's birthday as the lookup prints it, or nil when it has no
    /// month and day.
    ///
    /// Contacts lets a birthday be saved without a year (imported ones often
    /// are), and `Calendar.date(from:)` fills a missing year with year 1 — so
    /// "when is Mum's birthday?" answered "March 14, 1", and a 29 February
    /// came out as 1 March, because year 1 is no leap year. A year-less
    /// birthday is printed as month and day only, resolved in 2000, a leap
    /// year.
    ///
    /// `CNContact.birthday` is Gregorian by definition (the other calendars
    /// are `nonGregorianBirthday`), so it is read and printed in the Gregorian
    /// calendar, in UTC on both sides, rather than in `Calendar.current`,
    /// which on a device set to another calendar misdated even a birthday
    /// with a year.
    nonisolated static func birthdayText(
        _ birthday: DateComponents, locale: Locale = .current
    ) -> String? {
        guard let month = birthday.month, let day = birthday.day,
              let utc = TimeZone(identifier: "UTC") else { return nil }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = utc
        let formatter = DateFormatter()
        formatter.calendar = gregorian
        formatter.timeZone = utc
        formatter.locale = locale
        let resolved = DateComponents(year: birthday.year ?? 2000, month: month, day: day)
        guard let date = gregorian.date(from: resolved) else { return nil }
        if birthday.year == nil {
            formatter.setLocalizedDateFormatFromTemplate("MMMMd")
        } else {
            formatter.dateStyle = .long
            formatter.timeStyle = .none
        }
        return formatter.string(from: date)
    }

    // MARK: - Location Implementation

    /// Why `location_current` cannot run on this authorization, and whether
    /// to put up the system prompt — or nil when it is authorized.
    ///
    /// It used to answer "Please allow location access in the popup" for every
    /// not-granted state. For denied and restricted
    /// `requestWhenInUseAuthorization` is a no-op — there never was a popup,
    /// and the only way back is Settings — so the user looked, found nothing,
    /// asked again and heard the same thing. And with the app in the
    /// background iOS shows no prompt either, so an undecided status is only
    /// asked about while MetaClaw is on screen.
    ///
    /// Every sentence opens with "Location access", a `failurePrefixes` entry.
    nonisolated static func locationAccessRefusal(
        _ status: CLAuthorizationStatus, inBackground: Bool
    ) -> (text: String, raisesPrompt: Bool)? {
        switch status {
        case .authorizedWhenInUse, .authorizedAlways:
            return nil
        case .denied, .restricted:
            return (locationOffText, false)
        case .notDetermined:
            if inBackground {
                return ("Location access not granted yet — the permission prompt can only appear "
                        + "with MetaClaw open on your phone. Open it and ask again.", false)
            }
            return ("Location access not granted yet — allow it in the prompt on your phone, "
                    + "then ask again.", true)
        @unknown default:
            return ("Location access not granted.", false)
        }
    }

    /// Said whenever location is switched off for MetaClaw in Settings — up
    /// front by `locationAccessRefusal`, and after a failed fix by
    /// `locationFailureText`.
    nonisolated static let locationOffText =
        "Location access is off for MetaClaw — turn it on in Settings > Privacy & Security > Location Services."

    private func getCurrentLocation(authorized: @escaping DeviceActionAuthorization) async -> String {
        if !locationAccessGranted {
            // The status, read now, rather than the delegate-updated flag
            // alone: the flag can lag a change, and the answer depends on
            // WHICH not-granted state this is.
            let status = locationManager.authorizationStatus
            if let refusal = Self.locationAccessRefusal(
                status, inBackground: status == .notDetermined && isInBackground
            ) {
                if refusal.raisesPrompt { requestLocationAccess() }
                return refusal.text
            }
            // Authorized; the flag had not caught up.
            locationAccessGranted = true
        }

        do {
            let location = try await requestSingleLocation(authorized: authorized)
            guard authorized() else { return Self.stopped }
            // Judged on the fix actually returned — a fresh one or the 30s
            // cache alike — and on the authorization as it is now.
            let precision = Self.fixPrecision(
                horizontalAccuracy: location.horizontalAccuracy,
                accuracyAuthorization: locationManager.accuracyAuthorization
            )

            var place: GeocodedPlace?
            // `try?` on the geocode ONLY. A reverse-geocode failure — offline,
            // which is exactly when "where am I" matters — used to throw out
            // of the whole action and report the location as undeterminable,
            // discarding a perfectly good fix. It now falls through to the
            // coordinate `currentLocationText` prints when there is no place.
            if let geocodeRequest = MKReverseGeocodingRequest(location: location) {
                let mapItems: [MKMapItem] = (try? await withCheckedThrowingContinuation { continuation in
                    geocodeRequest.getMapItems { items, error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume(returning: items ?? [])
                        }
                    }
                }) ?? []
                guard authorized() else { return Self.stopped }
                if let item = mapItems.first {
                    let representations = item.addressRepresentations
                    place = GeocodedPlace(
                        name: item.name,
                        city: representations?.cityName,
                        region: representations?.regionName,
                        shortAddress: representations == nil ? item.address?.shortAddress : nil
                    )
                }
            }

            return Self.currentLocationText(
                place: place,
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude,
                precision: precision
            )
        } catch {
            // Read AFTER the failure, never before the attempt: a cached fix,
            // or the grace period just after locking, can each let a
            // background read succeed, so refusing up front would break reads
            // that work.
            return Self.locationFailureText(
                error,
                authorization: locationManager.authorizationStatus,
                inBackground: isInBackground
            )
        }
    }

    /// How far a fix can be taken at its word.
    nonisolated enum FixPrecision: Equatable, Sendable {
        case precise
        /// Precise Location is off for MetaClaw. CoreLocation then displaces
        /// every fix on purpose, by kilometres, and reports that accuracy.
        case preciseLocationOff
        /// Full accuracy is allowed, but this fix is poor — no GPS indoors, a
        /// cell-only position. nil metres: the fix reported no valid accuracy.
        case coarse(metres: Double?)
    }

    /// Above this a fix names no street and no place. A street is tens of
    /// metres wide; a fix good to a kilometre can honestly name a town and
    /// nothing smaller.
    nonisolated static let approximateFixThreshold: CLLocationAccuracy = 500

    /// Nothing here read `accuracyAuthorization` or `horizontalAccuracy`, so
    /// with Precise Location off `location_current` reverse-geocoded the
    /// deliberately displaced point and stated the street at it as where the
    /// user was — "Current location: 1204 Oak Street" for a street they were
    /// not on, handed to the model as fact.
    nonisolated static func fixPrecision(
        horizontalAccuracy: CLLocationAccuracy, accuracyAuthorization: CLAccuracyAuthorization
    ) -> FixPrecision {
        if accuracyAuthorization == .reducedAccuracy { return .preciseLocationOff }
        if horizontalAccuracy < 0 { return .coarse(metres: nil) }
        if horizontalAccuracy > approximateFixThreshold { return .coarse(metres: horizontalAccuracy) }
        return .precise
    }

    /// What the reverse geocode found at a fix, as far as the answer uses it.
    /// `shortAddress` is set only when the item had no address
    /// representations, which is when the answer has always fallen back to it.
    nonisolated struct GeocodedPlace: Equatable, Sendable {
        var name: String?
        var city: String?
        var region: String?
        var shortAddress: String?
    }

    /// The `location_current` answer. Never a failure prefix: an approximate
    /// answer is still an answer, and a real failure never reaches here.
    ///
    /// A precise fix reads exactly as it always has. An approximate one names
    /// the town and region only — never the place name or street address the
    /// geocoder found at the point, which is where the point happens to be,
    /// not where the user is — says it is approximate and why, and falls back
    /// to a coordinate rounded to two places (about a kilometre) instead of
    /// four (about ten metres).
    nonisolated static func currentLocationText(
        place: GeocodedPlace?, latitude: Double, longitude: Double, precision: FixPrecision
    ) -> String {
        guard precision != .precise else {
            let parts = [place?.name, place?.city, place?.region, place?.shortAddress].compactMap { $0 }
            let address = parts.isEmpty
                ? "(\(String(format: "%.4f", latitude)), \(String(format: "%.4f", longitude)))"
                : parts.joined(separator: ", ")
            return "Current location: \(address)"
        }
        let town = [place?.city, place?.region].compactMap { $0 }
        let area = town.isEmpty
            ? "(\(String(format: "%.2f", latitude)), \(String(format: "%.2f", longitude)))"
            : town.joined(separator: ", ")
        let why: String
        switch precision {
        case .preciseLocationOff:
            why = "Precise Location is off for MetaClaw, so I only know the general area, not the street."
        case .coarse(let metres?):
            why = "the fix is only good to about \(distanceText(metres: metres)) right now, "
                + "so I only know the general area, not the street."
        case .coarse(nil), .precise:
            why = "the fix is too rough to place the street right now, so I only know the general area."
        }
        return "Current location: approximately \(area) — \(why)"
    }

    /// A distance as the answers here say it: whole metres under a
    /// kilometre, one decimal of a kilometre above.
    nonisolated static func distanceText(metres: Double) -> String {
        metres < 1000
            ? "\(Int(metres.rounded())) m"
            : String(format: "%.1f km", metres / 1000)
    }

    /// What a failed `location_current` says.
    ///
    /// The app holds When-In-Use only, with no `location` background mode,
    /// and it keeps running with the phone locked through a hands-free turn.
    /// CoreLocation will not start a fix for a When-In-Use app in the
    /// background, so there the request is refused (`kCLErrorDenied`) or runs
    /// out the wait (`kCLErrorLocationUnknown`) — and the user heard "Could
    /// not determine location: The operation couldn't be completed.
    /// (kCLErrorDomain error 1.)", which the model regularly retold as
    /// "location permission is denied", with Settings showing it allowed. Say
    /// what actually happened, and what fixes it.
    ///
    /// `authorization` is re-read by the caller, so a real revocation that
    /// `locationAccessGranted` has not caught up with still says permission is
    /// off. Every sentence opens with a `failurePrefixes` entry.
    nonisolated static func locationFailureText(
        _ error: any Error, authorization: CLAuthorizationStatus, inBackground: Bool
    ) -> String {
        if authorization == .denied || authorization == .restricted {
            return locationOffText
        }
        if inBackground, authorization == .authorizedWhenInUse,
           let code = (error as? CLError)?.code, code == .denied || code == .locationUnknown {
            return "Could not get your location while MetaClaw isn't on screen — location is "
                + "allowed only while the app is in use. Open MetaClaw on your phone and ask again."
        }
        return "Could not determine location: \(error.localizedDescription)"
    }

    /// How long the one-shot wait lasts.
    ///
    /// The standard limit is for a cold fix in the foreground. With MetaClaw
    /// in the background under When-In-Use — the pocketed hands-free turn —
    /// CoreLocation will usually not start a fix at all, and the wait was that
    /// many seconds of dead air before the failure above. Shorter there, not
    /// zero: a fix CAN still come (the grace period just after locking), and
    /// when it does it comes in a few seconds. Always-authorization is not
    /// this case, and neither is the foreground.
    nonisolated static func locationWait(
        standard: TimeInterval, background: TimeInterval,
        inBackground: Bool, authorization: CLAuthorizationStatus
    ) -> TimeInterval {
        guard inBackground, authorization == .authorizedWhenInUse else { return standard }
        return min(standard, background)
    }

    private func requestSingleLocation(authorized: DeviceActionAuthorization) async throws -> CLLocation {
        try Task.checkCancellation()
        if let cached = currentLocation, abs(cached.timestamp.timeIntervalSinceNow) < 30 { return cached }

        let stale = locationContinuation
        locationContinuation = nil
        locationRequestID = nil
        stale?.resume(throwing: CancellationError())
        locationTimeout?.cancel()
        if locationRequest.abandoned() { locationManager.stopUpdatingLocation() }

        let limit = Self.locationWait(
            standard: Self.locationWaitLimit,
            background: Self.backgroundLocationWaitLimit,
            inBackground: isInBackground,
            authorization: locationManager.authorizationStatus
        )
        let requestID = UUID()
        let location: CLLocation = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled, authorized() else { continuation.resume(throwing: CancellationError()); return }
                self.locationRequestID = requestID
                self.locationContinuation = continuation
                self.locationTimeout = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(limit))
                    guard let self, !Task.isCancelled, self.locationRequestID == requestID,
                          let waiting = self.locationContinuation else { return }
                    self.locationContinuation = nil
                    self.locationRequestID = nil
                    self.locationTimeout = nil
                    if self.locationRequest.abandoned() { self.locationManager.stopUpdatingLocation() }
                    waiting.resume(throwing: CLError(.locationUnknown))
                }
                self.locationRequest.requestSent()
                self.locationManager.requestLocation()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.locationRequestID == requestID,
                      let waiting = self.locationContinuation else { return }
                self.locationContinuation = nil
                self.locationRequestID = nil
                self.locationTimeout?.cancel()
                self.locationTimeout = nil
                if self.locationRequest.abandoned() { self.locationManager.stopUpdatingLocation() }
                waiting.resume(throwing: CancellationError())
            }
        }
        try Task.checkCancellation()
        return location
    }

    /// Whether the one-shot CoreLocation request that is out is still owned by
    /// anybody.
    ///
    /// `CLLocationManagerDelegate` is handed no request identity, so a callback
    /// cannot say which `requestLocation()` it is answering and the two
    /// delegate methods above resumed whatever wait they found. What CAN be
    /// tracked is whether the request out there still has a waiter, and that is
    /// all this covers: a callback landing while the gate is closed — after the
    /// deadline gave up and BEFORE the next caller arms its own wait — answers
    /// nothing, instead of resuming a continuation it does not belong to and
    /// cancelling that wait's deadline as it goes.
    ///
    /// It deliberately does NOT claim more. The gate is one Bool that
    /// `requestSent()` re-arms, so once the next caller has armed, request 1's
    /// late `kCLErrorLocationUnknown` is indistinguishable from request 2's own
    /// callback and is accepted. What keeps that straggler from existing at all
    /// is the `stopUpdatingLocation()` both `abandoned()` sites issue. Neither
    /// half is redundant, and neither half is sufficient on its own.
    ///
    /// A value type because the sequencing is the whole of the fix and a
    /// `CLLocationManager` cannot be driven from a test.
    nonisolated struct LocationRequestGate: Equatable {

        /// True from `requestLocation()` until whichever of the delegate, the
        /// deadline or a superseding request ends that request.
        private(set) var isOutstanding = false

        mutating func requestSent() {
            isOutstanding = true
        }

        /// The deadline giving up, or a fresh request superseding this one.
        /// True means there really is a live request, and this caller is the
        /// one to cancel it; false means it was already answered and there is
        /// nothing out there to stop.
        mutating func abandoned() -> Bool {
            release()
        }

        /// A delegate callback landing. True means it may answer the wait;
        /// false means it belongs to a request already abandoned, and answering
        /// would hand that request's outcome to whoever is waiting now.
        mutating func callbackArrived() -> Bool {
            release()
        }

        private mutating func release() -> Bool {
            guard isOutstanding else { return false }
            isOutstanding = false
            return true
        }
    }

    private func searchNearby(params: [String: Any], authorized: @escaping DeviceActionAuthorization) async -> String {
        guard let query = params["query"] as? String else {
            return "Missing search query."
        }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query

        // Bias by a FRESH fix, not the raw `currentLocation` cache. Nothing
        // else writes that property — it holds whatever the last one-shot
        // request returned, which may be nil on the first search (no bias at
        // all) or hours old (biasing around a city you have since left).
        // `requestSingleLocation` already handles the 30s cache, the one-shot
        // fetch and its deadline; the authorization check keeps an
        // unauthorized `requestLocation()` from riding that deadline out.
        var located = false
        if locationAccessGranted, let location = try? await requestSingleLocation(authorized: authorized) {
            guard authorized() else { return Self.stopped }
            request.region = MKCoordinateRegion(
                center: location.coordinate,
                latitudinalMeters: 5000,
                longitudinalMeters: 5000
            )
            located = true
        }

        do {
            let search = MKLocalSearch(request: request)
            guard authorized() else { return Self.stopped }
            let response = try await search.start()
            guard authorized() else { return Self.stopped }

            let results = response.mapItems.prefix(5).map { item -> String in
                var parts = [item.name ?? "Unknown"]
                if let phone = item.phoneNumber { parts.append("Phone: \(phone)") }
                if let addr = item.address?.shortAddress ?? item.address?.fullAddress {
                    parts.append(addr)
                }
                return "• \(parts.joined(separator: " — "))"
            }

            if results.isEmpty {
                return "No results found for \"\(query)\"."
            }

            let lead = Self.placeSearchLead(query: query, located: located)
            return "\(lead)\n\(results.joined(separator: "\n"))"
        } catch {
            return "Search failed: \(error.localizedDescription)"
        }
    }

    /// The line a place search is presented under, which depends on one
    /// fact: whether the search was centred on the user.
    ///
    /// Without a fix — location denied, or none to be had from a pocketed
    /// phone — the search runs with no region, biased to wherever MapKit
    /// defaults rather than to where the user stands. It was still headed
    /// "Nearby results", and the model passed that on as "near you". Neither
    /// line opens with a `failurePrefixes` entry: the search ran.
    nonisolated static func placeSearchLead(query: String, located: Bool) -> String {
        located
            ? "Nearby results for \"\(query)\":"
            : "Results for \"\(query)\" — not searched around you, because I couldn't get your location:"
    }

    @ObservationIgnored var navigationSearchForTesting: ((MKLocalSearch.Request) async throws -> [MKMapItem])?
    @ObservationIgnored var navigationHandoffForTesting: ((MKMapItem, [String: Any]) -> Bool)?

    private func openNavigation(params: [String: Any], authorized: @escaping DeviceActionAuthorization) async -> String {
        guard !Task.isCancelled else { return "Navigation cancelled." }
        guard let destination = params["destination"] as? String else {
            return "Missing destination."
        }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = destination

        // A fresh fix, for the same reason as `searchNearby` above, and it
        // matters more here: this 50km bias decides WHICH branch of a chain the
        // user is routed to. Ask for a store by name after travelling and a
        // stale cache biased the region around this morning's fix, took
        // `mapItems.first`, and launched Maps navigating back to the branch in
        // the city just left — after a confirmation that named only the store.
        if locationAccessGranted, let location = try? await requestSingleLocation(authorized: authorized) {
            guard authorized() else { return Self.stopped }
            request.region = MKCoordinateRegion(
                center: location.coordinate,
                latitudinalMeters: 50000,
                longitudinalMeters: 50000
            )
        }

        do {
            try Task.checkCancellation()
            guard authorized() else { return Self.stopped }
            let items: [MKMapItem]
            if let navigationSearchForTesting {
                items = try await navigationSearchForTesting(request)
            } else {
                let search = MKLocalSearch(request: request)
                items = try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    guard authorized() else { throw CancellationError() }
                    return try await search.start().mapItems
                } onCancel: {
                    Task { @MainActor in search.cancel() }
                }
            }
            try Task.checkCancellation()
            guard authorized() else { return Self.stopped }
            guard let item = items.first else {
                return "Could not find \"\(destination)\" on the map."
            }

            let mode = params["mode"] as? String ?? "driving"
            let launchMode: String
            switch mode.lowercased() {
            case "walking", "walk": launchMode = MKLaunchOptionsDirectionsModeWalking
            case "transit", "public": launchMode = MKLaunchOptionsDirectionsModeTransit
            default: launchMode = MKLaunchOptionsDirectionsModeDriving
            }

            // The search/location waits may complete after the turn is cancelled.
            // Check immediately before this irreversible external handoff.
            try Task.checkCancellation()
            let options = [MKLaunchOptionsDirectionsModeKey: launchMode]
            guard authorized() else { return Self.stopped }
            let opened = navigationHandoffForTesting?(item, options)
                ?? item.openInMaps(launchOptions: options)

            return Self.handoffResult(
                opened: opened,
                success: "Opening Maps with directions to \(item.name ?? destination).",
                subject: "Maps")
        } catch where Task.isCancelled || error is CancellationError {
            return "Navigation cancelled."
        } catch {
            return "Navigation failed: \(error.localizedDescription)"
        }
    }

    // MARK: - Notifications/Timers Implementation

    private func setTimer(params: [String: Any], authorized: @escaping DeviceActionAuthorization) async -> String {
        if !notificationsAccessGranted {
            await requestNotificationAccess()
            guard authorized() else { return Self.stopped }
            if !notificationsAccessGranted { return "Notification access not granted." }
        }

        guard let rawMinutes = params["minutes"] as? Int ?? (params["minutes"] as? String).flatMap(Int.init),
              rawMinutes > 0 else {
            // UNTimeIntervalNotificationTrigger crashes on a non-positive interval.
            return "Timer duration must be at least 1 minute."
        }
        // Cap at 7 days. `minutes * 60` below is Int arithmetic, and Int
        // multiplication traps on overflow rather than wrapping — so a large
        // enough number in an action tag crashed the app instead of setting a
        // silly timer. Nothing near the cap was ever a real request.
        let minutes = min(rawMinutes, 7 * 24 * 60)

        let content = UNMutableNotificationContent()
        content.title = params["title"] as? String ?? "Timer"
        content.body = params["message"] as? String ?? "Your \(minutes)-minute timer is up!"
        content.sound = .default

        let trigger = UNTimeIntervalNotificationTrigger(
            timeInterval: TimeInterval(minutes * 60),
            repeats: false
        )

        let request = UNNotificationRequest(
            identifier: "timer-\(UUID().uuidString)",
            content: content,
            trigger: trigger
        )

        do {
            guard authorized() else { return Self.stopped }
            try await UNUserNotificationCenter.current().add(request)
            return "Timer set for \(minutes) minute\(minutes == 1 ? "" : "s")."
        } catch {
            return "Failed to set timer: \(error.localizedDescription)"
        }
    }

    private func scheduleNotification(params: [String: Any], authorized: @escaping DeviceActionAuthorization) async -> String {
        if !notificationsAccessGranted {
            await requestNotificationAccess()
            guard authorized() else { return Self.stopped }
            if !notificationsAccessGranted { return "Notification access not granted." }
        }

        let content = UNMutableNotificationContent()
        content.title = params["title"] as? String ?? "Reminder"
        content.body = params["message"] as? String ?? "You have a reminder."
        content.sound = .default

        var trigger: UNNotificationTrigger?

        if let dateStr = params["date"] as? String {
            let dateFormatter = DateFormatter()
            dateFormatter.locale = Locale(identifier: "en_US_POSIX")
            var parsed: Date?
            for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
                dateFormatter.dateFormat = format
                if let date = dateFormatter.date(from: dateStr) {
                    parsed = date
                    break
                }
            }

            // An asked-for time that we cannot honour has to be reported, not
            // quietly replaced. Both halves of this used to end in
            // "Notification scheduled" — the caller was told yes, and the
            // reminder either arrived at the wrong time or never arrived at
            // all, which is the failure mode nobody goes looking for.
            guard let date = parsed else {
                // Falling through to the hour-from-now default below would
                // schedule an unrelated time under the user's words.
                return "Invalid date \"\(dateStr)\" — I couldn't read it. "
                    + "Try e.g. 2026-08-06 15:00."
            }
            // Readable and already gone is the quieter of the two. A
            // non-repeating UNCalendarNotificationTrigger pinned to a fully
            // specified past instant has no next match, so `add` accepts it and
            // it can never deliver. It is reachable on an ordinary turn: at
            // 15:00, "remind me at nine" resolves to today 09:00.
            //
            // The guard has to be asked of the instant the TRIGGER resolves to,
            // not of the parsed date. The components dropped `.second` while
            // pinning `.year`, so "remind me in thirty seconds" at 15:30:12
            // passed a check against 15:30:42 and then built a trigger matching
            // 15:30:00 — twelve seconds gone, no later match, `add` accepting
            // the well-formed request and nothing ever firing.
            // `notificationFire` keeps the two in step by deriving one from the
            // other.
            guard let fire = Self.notificationFire(at: date), fire.fireDate > Date() else {
                return "Invalid date \"\(dateStr)\" — that time has already passed."
            }

            trigger = UNCalendarNotificationTrigger(
                dateMatching: fire.components,
                repeats: false
            )
        }

        if trigger == nil {
            // Default: 1 hour from now
            trigger = UNTimeIntervalNotificationTrigger(timeInterval: 3600, repeats: false)
        }

        let request = UNNotificationRequest(
            identifier: "notify-\(UUID().uuidString)",
            content: content,
            trigger: trigger
        )

        do {
            guard authorized() else { return Self.stopped }
            try await UNUserNotificationCenter.current().add(request)
            return "Notification scheduled: \"\(content.title)\"."
        } catch {
            return "Failed to schedule notification: \(error.localizedDescription)"
        }
    }

    /// The components a `reminder_notify` calendar trigger is built from, and
    /// the instant they actually resolve to.
    ///
    /// Returned together on purpose: the pair is what stops the guard and the
    /// trigger drifting apart. `.second` is in the set because dropping it
    /// floored the fire time to the top of the minute, which for any request
    /// inside the current minute is already past — and with `.year` pinned
    /// there is no later match at all, so `add` succeeded and "Notification
    /// scheduled" was returned for something that could never fire.
    ///
    /// Still a calendar trigger rather than a time interval: a wall-clock time
    /// asked for on the far side of a DST change should keep its wall-clock
    /// meaning.
    nonisolated static func notificationFire(
        at date: Date, calendar: Calendar = .current
    ) -> (components: DateComponents, fireDate: Date)? {
        let components = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: date)
        guard let fireDate = calendar.date(from: components) else { return nil }
        return (components, fireDate)
    }

    // MARK: - URL Scheme Actions

    /// The one shape a number may take on its way into `tel:` or `sms:`:
    /// whitespace and '.' dropped, then nothing but `+`, digits, `-`, `(` and
    /// `)`. Anything else is refused rather than passed through. The sms
    /// branch used to interpolate the number raw, and iOS honours
    /// `sms:<n>&body=…`, so a model-supplied "5551234&body=…" pre-filled the
    /// composer with text the spoken confirmation never named. Nil means "not
    /// a phone number".
    nonisolated static func normalizedPhoneNumber(_ raw: String) -> String? {
        let allowed = "+-()0123456789"
        // '.' is an RFC 3966 visual separator, and a number stored as
        // "555.123.4567" is echoed raw by contact_lookup — formatting, like
        // whitespace, not a composer field.
        let stripped = raw.filter { !$0.isWhitespace && $0 != "." }
        guard !stripped.isEmpty, stripped.allSatisfy({ allowed.contains($0) }) else { return nil }
        return stripped
    }

    /// What a handoff to another app reports, given whether iOS actually opened
    /// anything.
    ///
    /// `UIApplication.open` is fire-and-forget unless its result is read, and
    /// `openInMaps` returns a `@discardableResult` Bool that was discarded — so
    /// a handoff iOS refused returned the unconditional "Opening…" that
    /// `resultIsFailure` reads as success. That is this app's ordinary posture:
    /// it declares background audio and runs whole hands-free turns with the
    /// screen locked, and iOS refuses `open` from an app that is not active. It
    /// also fails in the foreground when nothing handles the scheme — `mailto:`
    /// with Mail deleted, `tel:` on hardware that cannot call. The user heard
    /// "Opening phone to call Mum", the transcript kept the claim, and no call
    /// was placed.
    ///
    /// The refusal leads with "Failed", already in `failurePrefixes`, so the
    /// turn is classified as the failure it is. The success string is handed in
    /// untouched — nothing here invents an ack.
    nonisolated static func handoffResult(opened: Bool, success: String, subject: String) -> String {
        opened
            ? success
            : "Failed to open \(subject) — iOS refused the handoff. "
                + "The app may need to be on screen."
    }

    nonisolated static func mailtoURL(address: String, subject: String?) -> URL? {
        guard !address.isEmpty, !address.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = address
        if let subject, !subject.isEmpty {
            components.queryItems = [URLQueryItem(name: "subject", value: subject)]
        }
        return components.url
    }

    @ObservationIgnored var urlHandoffForTesting: ((URL) async -> Bool)?

    @MainActor
    private func openExternal(_ url: URL, authorized: DeviceActionAuthorization) async -> Bool {
        guard authorized() else { return false }
        if let urlHandoffForTesting { return await urlHandoffForTesting(url) }
        return await UIApplication.shared.open(url)
    }

    @MainActor
    private func openURLScheme(scheme: String, params: [String: Any], authorized: @escaping DeviceActionAuthorization) async -> String {
        let target: String
        switch scheme {
        case "tel":
            guard let raw = params["number"] as? String else { return "Missing phone number." }
            guard let number = Self.normalizedPhoneNumber(raw) else { return "Invalid phone number: \(raw)" }
            target = "tel://\(number)"
        case "sms":
            guard let raw = params["number"] as? String else { return "Missing phone number." }
            guard let number = Self.normalizedPhoneNumber(raw) else { return "Invalid phone number: \(raw)" }
            target = "sms:\(number)"
        case "mailto":
            guard let address = params["address"] as? String else { return "Missing email address." }
            guard let mailto = Self.mailtoURL(address: address, subject: params["subject"] as? String) else {
                return "Invalid email address: \(address)"
            }
            target = mailto.absoluteString
        default:
            return "Unknown scheme: \(scheme)"
        }

        guard let url = URL(string: target) else {
            return "Invalid URL: \(target)"
        }

        let opened = await openExternal(url, authorized: authorized)

        switch scheme {
        case "tel":
            return Self.handoffResult(
                opened: opened,
                success: "Opening phone to call \(params["number"] as? String ?? "").",
                subject: "the phone")
        case "sms":
            return Self.handoffResult(
                opened: opened,
                success: "Opened a draft in Messages. Review and send it there.",
                subject: "Messages")
        case "mailto":
            return Self.handoffResult(
                opened: opened,
                success: "Opened a draft in Mail. Review and send it there.",
                subject: "Mail")
        default:
            return Self.handoffResult(
                opened: opened, success: "Opened \(scheme).", subject: scheme)
        }
    }

    @MainActor
    private func openURL(params: [String: Any], authorized: @escaping DeviceActionAuthorization) async -> String {
        guard let urlString = params["url"] as? String,
              let url = URL(string: urlString) else {
            return "Missing or invalid URL."
        }

        // Only allow http and https URLs for safety
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return "Only http and https URLs are supported."
        }

        let opened = await openExternal(url, authorized: authorized)
        let target = url.host ?? urlString
        return Self.handoffResult(
            opened: opened, success: "Opening \(target).", subject: target)
    }
}

// MARK: - Action Model

struct DeviceAction {
    let name: String
    let params: [String: Any]
}
