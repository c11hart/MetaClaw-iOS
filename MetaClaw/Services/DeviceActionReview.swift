import Foundation

/// Rechecked by each handler after a suspension and at the point of access.
typealias DeviceActionAuthorization = @MainActor @Sendable () -> Bool

extension DeviceAction {
    enum Policy {
        case read(String, String)
        case handoff(String, String)
        case localWrite
        case unsupported
    }

    var policy: Policy {
        switch name {
        case "calendar_today", "calendar_upcoming":
            let days = DeviceActionsService.scheduleDays(params)
            let range = days == 1 ? "the rest of today" : "the next \(days) days from now"
            return .read("Read calendar?", "Read events overlapping \(range). Share titles, times and locations for up to 10 events and the count of any others.")
        case "contact_lookup":
            return .read("Look up contacts?", "Share names, phone numbers, email addresses and birthdays for up to 3 matches.")
        case "location_current":
            return .read("Share your location?", "Use your location to find an address and share the result, which may include coordinates.")
        case "location_search":
            return .read("Search nearby?", "Search Maps using your location if available and share matching places.")
        case "location_navigate":
            return .handoff("Open Maps?", "Search using your location if available and open directions to the first match.")
        case "phone_call":
            return .handoff("Open Phone?", "Hand this number to Phone to start a call.")
        case "send_text":
            return .handoff("Open Messages?", "Open a text draft for this number. You decide whether to send it in Messages.")
        case "send_email":
            return .handoff("Open Mail?", "Open an email draft. You decide whether to send it in Mail.")
        case "open_url":
            return .handoff("Open this link?", "This address could open a website or another app.")
        case "calendar_create", "reminder_create", "timer_set", "reminder_notify":
            return .localWrite
        default:
            return .unsupported
        }
    }

    var isPrivateRead: Bool {
        if case .read = policy { return true }
        return false
    }

    var needsReview: Bool {
        switch policy {
        case .read, .handoff: return true
        case .localWrite, .unsupported: return false
        }
    }
}

/// One question at a time. Only a tap for the current ID can release its
/// suspended call. No text from the model or microphone answers a question.
@MainActor
@Observable
final class DeviceActionReview {
    struct Request: Identifiable {
        let id = UUID()
        let name: String
        let title: String
        let explanation: String
        let parameters: String
        let deadline: ContinuousClock.Instant
    }

    private(set) var pending: Request?
    @ObservationIgnored private var answer: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var foreground = false
    @ObservationIgnored private var generation = UUID()
    private let lifetime: Duration

    init(lifetime: Duration = .seconds(60)) {
        self.lifetime = lifetime
    }

    func setForeground(_ active: Bool, temporarilyInactive: Bool = false) {
        foreground = active
        // Permission alerts can briefly make the scene inactive. An actual
        // trip to the background invalidates even an already approved lookup.
        if !active && (!temporarilyInactive || pending != nil) { cancel() }
    }

    func cancel() {
        generation = UUID()
        if let pending { resolve(pending.id, allow: false) }
    }

    func resolve(_ id: UUID, allow: Bool) {
        guard let request = pending, request.id == id, let answer else { return }
        self.answer = nil
        pending = nil
        answer.resume(returning: allow && foreground && .now < request.deadline)
    }

    /// The same parsed action supplies both the preview and the handler.
    /// A missing approval stops the batch, including any result upload.
    func run(
        _ action: DeviceAction, settings: AppSettings, session: UUID, grant: UUID,
        execute: @MainActor (DeviceAction, @escaping DeviceActionAuthorization) async -> String
    ) async -> String? {
        let generation = self.generation
        let deadline = ContinuousClock.now.advanced(by: lifetime)
        let needsReview = action.needsReview
        let authorized: DeviceActionAuthorization = {
            !Task.isCancelled && settings.gatewaySessionID == session && settings.hasGatewayConsent
                && settings.deviceActionGrant == grant
                && (!needsReview || (self.generation == generation && .now < deadline))
        }
        guard authorized(), pending == nil else { return nil }
        let title: String
        let explanation: String
        switch action.policy {
        case .unsupported:
            return nil
        case .localWrite:
            return await execute(action, authorized)
        case .read(let question, let detail):
            title = question
            explanation = "\(detail) Results go to your gateway (\(settings.gatewayAddress)) and its model."
        case .handoff(let question, let detail):
            title = question
            explanation = detail
        }

        // Never truncate a destination or render model-provided Markdown.
        // Refuse data that cannot be reviewed verbatim, including bidi controls.
        guard foreground, JSONSerialization.isValidJSONObject(action.params),
              let data = try? JSONSerialization.data(
                withJSONObject: action.params, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ), data.count <= 4096, let parameters = String(data: data, encoding: .utf8),
              !parameters.unicodeScalars.contains(where: { $0.properties.isBidiControl })
        else { return nil }
        let request = Request(
            name: action.name, title: title, explanation: explanation,
            parameters: parameters, deadline: deadline
        )
        guard await ask(request), authorized() else { return nil }
        let result = await execute(action, authorized)
        // A handoff can send our scene into the background. Private data,
        // however, must stay here if permission has lapsed during the read.
        guard !action.isPrivateRead || authorized() else { return nil }
        return result
    }

    private func ask(_ request: Request) async -> Bool {
        let id = request.id
        let expiry = Task {
            do { try await Task.sleep(until: request.deadline, clock: .continuous) }
            catch { return }
            resolve(id, allow: false)
        }
        defer { expiry.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, foreground, pending == nil, .now < request.deadline else {
                    continuation.resume(returning: false)
                    return
                }
                answer = continuation
                pending = request
            }
        } onCancel: {
            Task { @MainActor in self.resolve(id, allow: false) }
        }
    }
}
