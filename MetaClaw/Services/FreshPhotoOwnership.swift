#if !METACLAW_PHONE
import Foundation

/// DAT delivers JPEGs for a stream without a shutter identifier. Each stream
/// gets a new coordinator. An abandoned shutter still owns the next callback
/// until it drains or the stream is replaced.
@MainActor
final class FreshPhotoOwnership {
    enum Purpose { case preview, question }
    final class Request {
        let purpose: Purpose
        let deadline: ContinuousClock.Instant
        fileprivate var image: Data?
        fileprivate var abandoned = false

        fileprivate init(_ purpose: Purpose, timeout: Duration) {
            self.purpose = purpose
            deadline = ContinuousClock.now + timeout
        }
    }

    private var pending: Request?
    private(set) var retired = false
    var busy: Bool { pending != nil }

    func begin(_ purpose: Purpose, timeout: Duration, shutter: () -> Bool) -> Request? {
        guard !retired, !busy, !Task.isCancelled else { return nil }
        let request = Request(purpose, timeout: timeout)
        pending = request
        guard shutter() else {
            // A refusal has no matching receipt. Resume only on a fresh
            // stream, so even an unexpected callback cannot be reassigned.
            retire()
            return nil
        }
        return request
    }

    /// Only preview bytes can leave through this path. A question's result
    /// stays reserved until its original caller consumes or abandons it.
    func receive(_ data: Data) -> Data? {
        guard let request = pending, request.image == nil else { return nil }
        guard !request.abandoned, ContinuousClock.now < request.deadline, !data.isEmpty else {
            pending = nil
            return nil
        }
        if request.purpose == .preview {
            pending = nil
            return data
        }
        request.image = data
        return nil
    }

    func abandonPending() {
        guard let request = pending else { return }
        if request.image != nil { pending = nil }
        request.abandoned = true
        request.image = nil
    }

    func retire() {
        retired = true
        pending?.image = nil
        pending = nil
    }

    func result(for request: Request) async -> Data? {
        guard request.purpose == .question else { return nil }
        while pending === request, !request.abandoned {
            guard !Task.isCancelled, ContinuousClock.now < request.deadline else {
                abandonPending()
                return nil
            }
            if let image = request.image {
                pending = nil
                request.image = nil
                return image
            }
            try? await Task.sleep(until: min(request.deadline, ContinuousClock.now + .milliseconds(40)),
                                  clock: .continuous)
        }
        return nil
    }
}
#endif
