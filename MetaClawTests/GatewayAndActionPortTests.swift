import CryptoKit
import Foundation
import Network
import Testing
@testable import MetaClaw

/// An `AppSettings` on a defaults suite of its own, so these tests neither
/// touch the real settings of whoever runs them nor read each other's writes.
/// (The equivalent helper in MetaClawTests.swift is private to that file.)
@MainActor
private func portSettings() -> AppSettings {
    AppSettings(store: UserDefaults(suiteName: "MetaClawTests.port.\(UUID().uuidString)")!)
}

// MARK: - A gateway on loopback

/// A gateway on loopback that misbehaves in one chosen way per connection.
///
/// Each accepted connection takes the next behaviour from the script; the
/// last one repeats. Everything below the public surface is confined to
/// `queue`, which is also the queue the listener and its connections run on.
nonisolated final class FakeGateway: @unchecked Sendable {
    enum Behaviour: Sendable {
        /// Accept the TCP connection and never answer the upgrade.
        case hang
        /// Read an entire chat POST, then close without a response.
        case dropPOST, holdPOST
        /// Complete the WebSocket upgrade once `release()` is called, then send nothing.
        case openWhenReleased
        /// Send the challenge and answer the connect frame. `ok: false` refuses
        /// it with a pairing error. `gated` holds the answer until `release()`.
        case handshake(ok: Bool, gated: Bool)
    }

    enum Event: Hashable, Sendable {
        case connectionAccepted, postReceived
        case upgradeRequested
        case connectFrameReceived
    }

    private let queue = DispatchQueue(label: "FakeGateway")
    private let listener: NWListener
    private var script: [Behaviour]
    private var receivedBodies: [Data] = []
    var postedBodies: [Data] { queue.sync { receivedBodies } }
    private var connections: [NWConnection] = []
    private var seen: [Event: Int] = [:]
    private var waiters: [(token: UUID, event: Event, count: Int, continuation: CheckedContinuation<Bool, Never>)] = []
    private var gateOpen = false
    private var gated: [() -> Void] = []
    private var readyContinuation: CheckedContinuation<UInt16, any Error>?

    init(_ script: Behaviour...) throws {
        self.script = script
        listener = try NWListener(using: .tcp, on: .any)
    }

    /// Starts listening and returns the port the kernel picked.
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                self.readyContinuation = continuation
                self.listener.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.readyContinuation?.resume(returning: self.listener.port?.rawValue ?? 0)
                        self.readyContinuation = nil
                    case .failed(let error):
                        self.readyContinuation?.resume(throwing: error)
                        self.readyContinuation = nil
                    default:
                        break
                    }
                }
                self.listener.newConnectionHandler = { [weak self] connection in
                    self?.accept(connection)
                }
                self.listener.start(queue: self.queue)
            }
        }
    }

    func stop() {
        queue.async {
            self.listener.cancel()
            for connection in self.connections { connection.cancel() }
            self.connections.removeAll()
        }
    }

    /// Closes every accepted connection — the gateway restarting under the app.
    func dropConnections() {
        queue.async {
            for connection in self.connections { connection.cancel() }
            self.connections.removeAll()
        }
    }

    /// Opens the gate that `openWhenReleased` and `handshake(gated: true)` wait behind.
    func release() {
        queue.async {
            self.gateOpen = true
            let pending = self.gated
            self.gated.removeAll()
            for action in pending { action() }
        }
    }

    /// Returns once `event` has happened `count` times in total, or records an
    /// issue and returns after `timeout` seconds if it never does.
    ///
    /// The deadline is the point. `withCheckedContinuation` is not
    /// cancellation-aware and only `record` resumes a parked waiter — `stop()`
    /// and `dropConnections()` do not drain them — so a regression that stops
    /// the app emitting the awaited event outlives the cancellation
    /// `.timeLimit` performs: the issue is logged at the limit, but the group
    /// cannot return while the body task is still parked here, and the run
    /// never terminates instead of one test reddening. `waitForState` polls
    /// against a deadline for the same reason.
    func wait(for event: Event, count: Int = 1, timeout: TimeInterval = 15) async {
        let token = UUID()
        let arrived = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            queue.async {
                if (self.seen[event] ?? 0) >= count {
                    continuation.resume(returning: true)
                    return
                }
                self.waiters.append((token, event, count, continuation))
                // Fired on `queue` — the same serial queue `record` resumes
                // from — and only while this waiter is still parked: resuming a
                // continuation twice is a crash, not a failure.
                self.queue.asyncAfter(deadline: .now() + timeout) {
                    guard let index = self.waiters.firstIndex(where: { $0.token == token }) else { return }
                    let expired = self.waiters.remove(at: index)
                    expired.continuation.resume(returning: false)
                }
            }
        }
        if !arrived {
            Issue.record("the gateway never saw \(event) x\(count) within \(timeout)s")
        }
    }

    // MARK: Queue-confined

    private func record(_ event: Event) {
        seen[event, default: 0] += 1
        var remaining: [(token: UUID, event: Event, count: Int, continuation: CheckedContinuation<Bool, Never>)] = []
        for waiter in waiters {
            if (seen[waiter.event] ?? 0) >= waiter.count {
                waiter.continuation.resume(returning: true)
            } else {
                remaining.append(waiter)
            }
        }
        waiters = remaining
    }

    private func whenReleased(_ action: @escaping () -> Void) {
        if gateOpen { action() } else { gated.append(action) }
    }

    private func accept(_ connection: NWConnection) {
        let behaviour = script.count > 1 ? script.removeFirst() : (script.first ?? .hang)
        connections.append(connection)
        connection.start(queue: queue)
        record(.connectionAccepted)
        if case .hang = behaviour { return }
        switch behaviour {
        case .dropPOST: readPOST(connection, buffer: Data(), hold: false); return
        case .holdPOST: readPOST(connection, buffer: Data(), hold: true); return
        default: break
        }
        readUpgradeRequest(connection, buffer: Data()) { [weak self] key in
            guard let self else { return }
            self.record(.upgradeRequested)
            let open = {
                self.send(connection, Self.upgradeResponse(key: key))
                self.afterOpen(connection, behaviour)
            }
            if case .openWhenReleased = behaviour { self.whenReleased(open) } else { open() }
        }
    }

    private func afterOpen(_ connection: NWConnection, _ behaviour: Behaviour) {
        guard case .handshake(let ok, let gated) = behaviour else { return }
        sendText(connection, #"{"type":"event","event":"connect.challenge","payload":{"nonce":"fake-nonce"}}"#)
        readTextFrame(connection, buffer: Data()) { [weak self] text in
            guard let self else { return }
            self.record(.connectFrameReceived)
            let json = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
            let id = json?["id"] as? String ?? ""
            let reply = ok
                ? #"{"type":"res","id":"\#(id)","ok":true,"payload":{}}"#
                : #"{"type":"res","id":"\#(id)","ok":false,"error":{"code":"pairing_required","message":"pairing required"}}"#
            let respond = { self.sendText(connection, reply) }
            if gated { self.whenReleased(respond) } else { respond() }
        }
    }

    private func readPOST(_ connection: NWConnection, buffer: Data, hold: Bool) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, error in
            guard let self, error == nil, let data else { return }
            let request = buffer + data
            guard let end = request.range(of: Data("\r\n\r\n".utf8)) else {
                self.readPOST(connection, buffer: request, hold: hold)
                return
            }
            let header = String(decoding: request[..<end.lowerBound], as: UTF8.self)
            guard header.hasPrefix("POST "),
                  let field = header.components(separatedBy: "\r\n").first(where: { $0.lowercased().hasPrefix("content-length:") }),
                  let count = Int(field.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)),
                  count > 0 else {
                connection.cancel()
                return
            }
            let body = request[end.upperBound...]
            guard body.count >= count else {
                self.readPOST(connection, buffer: request, hold: hold)
                return
            }
            self.receivedBodies.append(Data(body.prefix(count)))
            self.record(.postReceived)
            if !hold { connection.cancel() }
        }
    }

    private func readUpgradeRequest(_ connection: NWConnection, buffer: Data, then: @escaping (String) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, error in
            guard let self, error == nil, let data else { return }
            var request = buffer
            request.append(data)
            guard let headerEnd = request.range(of: Data("\r\n\r\n".utf8)) else {
                self.readUpgradeRequest(connection, buffer: request, then: then)
                return
            }
            let head = String(decoding: request[..<headerEnd.lowerBound], as: UTF8.self)
            let key = head.split(separator: "\r\n")
                .first { $0.lowercased().hasPrefix("sec-websocket-key:") }
                .map { String($0.drop { $0 != ":" }.dropFirst()).trimmingCharacters(in: .whitespaces) } ?? ""
            then(key)
        }
    }

    private func readTextFrame(_ connection: NWConnection, buffer: Data, then: @escaping (String) -> Void) {
        var pending = buffer
        while let frame = Self.parseFrame(pending) {
            pending = Data(pending.dropFirst(frame.consumed))
            if frame.opcode == 0x1 {
                then(String(decoding: frame.payload, as: UTF8.self))
                return
            }
        }
        let carried = pending
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, error in
            guard let self, error == nil, let data else { return }
            var next = carried
            next.append(data)
            self.readTextFrame(connection, buffer: next, then: then)
        }
    }

    /// One complete frame at the head of `buffer`, or nil until more bytes arrive.
    /// Client frames are masked; server frames are not.
    private static func parseFrame(_ buffer: Data) -> (opcode: UInt8, payload: Data, consumed: Int)? {
        let bytes = [UInt8](buffer)
        guard bytes.count >= 2 else { return nil }
        let opcode = bytes[0] & 0x0F
        let masked = bytes[1] & 0x80 != 0
        var length = Int(bytes[1] & 0x7F)
        var offset = 2
        if length == 126 {
            guard bytes.count >= 4 else { return nil }
            length = Int(bytes[2]) << 8 | Int(bytes[3])
            offset = 4
        } else if length == 127 {
            guard bytes.count >= 10 else { return nil }
            length = 0
            for index in 2..<10 { length = length << 8 | Int(bytes[index]) }
            offset = 10
        }
        var mask: [UInt8] = []
        if masked {
            guard bytes.count >= offset + 4 else { return nil }
            mask = Array(bytes[offset..<offset + 4])
            offset += 4
        }
        guard bytes.count >= offset + length else { return nil }
        var payload = Array(bytes[offset..<offset + length])
        if masked {
            for index in payload.indices { payload[index] ^= mask[index % 4] }
        }
        return (opcode, Data(payload), offset + length)
    }

    private func sendText(_ connection: NWConnection, _ text: String) {
        let payload = Data(text.utf8)
        var frame = Data([0x81])
        if payload.count < 126 {
            frame.append(UInt8(payload.count))
        } else {
            frame.append(126)
            frame.append(UInt8(payload.count >> 8))
            frame.append(UInt8(payload.count & 0xFF))
        }
        frame.append(payload)
        send(connection, frame)
    }

    private func send(_ connection: NWConnection, _ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    private static func upgradeResponse(key: String) -> Data {
        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)))
            .base64EncodedString()
        return Data((
            "HTTP/1.1 101 Switching Protocols\r\n"
            + "Upgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(accept)\r\n\r\n"
        ).utf8)
    }
}

/// Stands in for `URLSessionWebSocketTask.receive()`: it finishes only when
/// the socket is killed, and task cancellation does nothing to it.
nonisolated final class StubbornWait: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<String, any Error>?
    private var killed = false

    var wasKilled: Bool { lock.lock(); defer { lock.unlock() }; return killed }

    func frame() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            defer { lock.unlock() }
            if killed {
                continuation.resume(throwing: OpenClawError.disconnected)
            } else {
                waiter = continuation
            }
        }
    }

    func kill() {
        lock.lock()
        killed = true
        let pending = waiter
        waiter = nil
        lock.unlock()
        pending?.resume(throwing: OpenClawError.disconnected)
    }
}

// MARK: - The connect path

@MainActor
struct GatewayConnectionPortTests {

    private static let retargeted = OpenClawConnectionState.error("Address changed during the connection test")
    private static let pairingRefused = "Handshake failed: Server error (1008): "
        + "Device not paired. On your Mac, run: openclaw devices approve"

    /// A service whose Settings point at the fake gateway on `port`.
    private func makeService(port: UInt16) -> (service: OpenClawService, settings: AppSettings) {
        let settings = portSettings()
        settings.gatewayAddress = "http://127.0.0.1:\(port)"
        settings.approveSharing(for: settings.sharingScope!)
        return (OpenClawService(settings: settings), settings)
    }

    /// Polls `connectionState` until it `matches` or `seconds` run out.
    private func waitForState(
        of service: OpenClawService,
        upTo seconds: Double,
        until matches: (OpenClawConnectionState) -> Bool
    ) async {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !matches(service.connectionState), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: The handshake deadlines (finding 1)

    /// The operation here never finishes on its own and ignores cancellation,
    /// exactly like `receive()`. Before the fix the group could not exit until
    /// the socket produced a frame or failed, so this call did not return.
    @Test(.timeLimit(.minutes(1)))
    func aHandshakeDeadlineKillsTheSocketSoTheWaitCanEnd() async {
        let socket = StubbornWait()
        let started = ContinuousClock.now
        var outcome: (any Error)?
        do {
            _ = try await OpenClawService.withThrowingTimeout(seconds: 0.2, onTimeout: { socket.kill() }) {
                try await socket.frame()
            }
        } catch {
            outcome = error
        }
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(socket.wasKilled)
        guard case .timeout? = outcome as? OpenClawError else {
            Issue.record("expected OpenClawError.timeout, got \(String(describing: outcome))")
            return
        }
    }

    /// A receive that fails on its own — the peer closed, a malformed frame —
    /// is reported as itself, and the socket is left for `disconnect()`.
    @Test func anOperationThatFailsOnItsOwnLeavesTheSocketAlone() async {
        let socket = StubbornWait()
        var outcome: (any Error)?
        do {
            _ = try await OpenClawService.withThrowingTimeout(seconds: 5, onTimeout: { socket.kill() }) {
                () async throws -> String in
                throw OpenClawError.invalidResponse
            }
        } catch {
            outcome = error
        }
        #expect(!socket.wasKilled)
        guard case .invalidResponse? = outcome as? OpenClawError else {
            Issue.record("expected OpenClawError.invalidResponse, got \(String(describing: outcome))")
            return
        }
    }

    // MARK: The address changing under an attempt (finding 9)

    @Test(.timeLimit(.minutes(1)))
    func retargetingDuringTheDialDoesNotFinishTheOldGatewaysAttempt() async throws {
        let gateway = try FakeGateway(.openWhenReleased)
        let port = try await gateway.start()
        defer { gateway.stop() }
        let (service, settings) = makeService(port: port)
        defer { service.disconnect() }

        let check = Task { await service.checkConnection() }
        await gateway.wait(for: .upgradeRequested)
        settings.gatewayAddress = "http://other-gateway.example:18789"
        gateway.release()
        await check.value

        #expect(service.connectionState == Self.retargeted)
        #expect(!service.isConnected)
    }

    @Test(.timeLimit(.minutes(1)))
    func retargetingDuringTheHandshakeDoesNotReportConnected() async throws {
        let gateway = try FakeGateway(.handshake(ok: true, gated: true))
        let port = try await gateway.start()
        defer { gateway.stop() }
        let (service, settings) = makeService(port: port)
        defer { service.disconnect() }

        let check = Task { await service.checkConnection() }
        await gateway.wait(for: .connectFrameReceived)
        settings.gatewayAddress = "http://other-gateway.example:18789"
        // hello-ok now arrives, so the handshake against the OLD gateway
        // succeeds. That used to be enough for `.connected` — and SettingsView
        // saves the in-hand token under the field's address whenever it sees
        // that state.
        gateway.release()
        await check.value

        #expect(service.connectionState == Self.retargeted)
        #expect(!service.isConnected)
    }

    @Test(.timeLimit(.minutes(1)))
    func retargetingDuringTheLoopsHandshakeDoesNotReportTheOldGatewayConnected() async throws {
        let gateway = try FakeGateway(.handshake(ok: true, gated: false), .handshake(ok: true, gated: true))
        let port = try await gateway.start()
        defer { gateway.stop() }
        let (service, settings) = makeService(port: port)
        defer { service.disconnect() }

        await service.checkConnection()
        #expect(service.connectionState == .connected)

        // The gateway restarts; the loop's first redial (~2s) reaches it and
        // its handshake is held open.
        gateway.dropConnections()
        await gateway.wait(for: .connectFrameReceived, count: 2)
        // The user retargets the app inside that window. The loop checked the
        // address only before the dial, so the hello-ok used to end in
        // `.connected` — Settings green — for a gateway the user had left.
        settings.gatewayAddress = "http://other-gateway.example:18789"
        gateway.release()

        await waitForState(of: service, upTo: 10) { !($0 == .connecting) }
        #expect(service.connectionState == .disconnected)
        #expect(!service.isConnected)
    }

    // MARK: The reconnect loop (finding 2)

    @Test func theLoopReportsARefusedHandshakeInsteadOfSpentAttempts() {
        let refused = Self.pairingRefused
        #expect(OpenClawService.reconnectWaitState(attempt: 1, lastHandshakeFailure: refused) == .error(refused))
        #expect(OpenClawService.reconnectWaitState(attempt: 6, lastHandshakeFailure: refused) == .error(refused))
        #expect(OpenClawService.reconnectWaitState(attempt: 1, lastHandshakeFailure: nil) == .connecting)
        #expect(OpenClawService.reconnectWaitState(attempt: 5, lastHandshakeFailure: nil) == .connecting)
        #expect(OpenClawService.reconnectWaitState(attempt: 6, lastHandshakeFailure: nil)
            == .error("Reconnect failed after 5 attempts"))
    }

    @Test(.timeLimit(.minutes(1)))
    func aRevokedPairingIsReportedWhileTheReconnectLoopRetries() async throws {
        let gateway = try FakeGateway(.handshake(ok: true, gated: false), .handshake(ok: false, gated: false))
        let port = try await gateway.start()
        defer { gateway.stop() }
        let (service, _) = makeService(port: port)
        defer { service.disconnect() }

        await service.checkConnection()
        #expect(service.connectionState == .connected)

        // The gateway restarts with this device unpaired: the socket drops,
        // the loop's first redial (~2s) is refused, and the wait after it must
        // say so rather than "connecting" — the message is the user's only
        // pointer to `openclaw devices approve`.
        gateway.dropConnections()
        let refused = OpenClawConnectionState.error(Self.pairingRefused)
        await waitForState(of: service, upTo: 15) { $0 == refused }
        #expect(service.connectionState == refused)
    }

    /// Retry Connection during a live loop: its own dial is refused with the
    /// real reason, then `rearmReconnect` hands the job back to a new loop
    /// whose first act used to be writing `.connecting` over that reason.
    @Test(.timeLimit(.minutes(1)))
    func retryConnectionKeepsItsDiagnosisWhenTheLoopIsHandedBack() async throws {
        let gateway = try FakeGateway(.handshake(ok: true, gated: false), .handshake(ok: false, gated: false))
        let port = try await gateway.start()
        defer { gateway.stop() }
        let (service, _) = makeService(port: port)
        defer { service.disconnect() }

        await service.checkConnection()
        #expect(service.connectionState == .connected)
        gateway.dropConnections()
        let refused = OpenClawConnectionState.error(Self.pairingRefused)
        await waitForState(of: service, upTo: 15) { $0 == refused }
        try #require(service.connectionState == refused)

        // The user taps Retry Connection while the loop is alive.
        await service.checkConnection()
        #expect(service.connectionState == refused)
        // The handed-back loop has had its first main-actor hop by now.
        try await Task.sleep(for: .milliseconds(300))
        #expect(service.connectionState == refused)
    }
}

// MARK: - Phone numbers handed to tel: and sms: (finding 17)

/// `sms:` honours `&body=`, so a model-supplied "5551234&body=…" used to
/// pre-fill the Messages composer with text the spoken confirmation never
/// named. The number is normalised to the characters a phone number can
/// contain, and anything else is refused.
struct PhoneNumberNormalisationPortTests {

    @Test func aFormattedNumberKeepsItsDialableCharacters() {
        #expect(DeviceActionsService.normalizedPhoneNumber("555 123 4567") == "5551234567")
        #expect(DeviceActionsService.normalizedPhoneNumber("+1 (555) 123-4567") == "+1(555)123-4567")
        #expect(DeviceActionsService.normalizedPhoneNumber("\t555-0100\n") == "555-0100")
        // An RFC 3966 visual separator, and how contact_lookup echoes a number
        // stored that way — formatting, not a composer field.
        #expect(DeviceActionsService.normalizedPhoneNumber("555.123.4567") == "5551234567")
    }

    @Test func composerFieldsCannotRideAlongInTheNumber() {
        #expect(DeviceActionsService.normalizedPhoneNumber("5551234&body=Please%20wire") == nil)
        #expect(DeviceActionsService.normalizedPhoneNumber("5551234?body=hi") == nil)
        #expect(DeviceActionsService.normalizedPhoneNumber("5551234;x") == nil)
        #expect(DeviceActionsService.normalizedPhoneNumber("") == nil)
        #expect(DeviceActionsService.normalizedPhoneNumber("   ") == nil)
    }
}

@MainActor
struct PhoneNumberHandlerPortTests {

    /// Both URL-scheme handlers stop at the normaliser, before
    /// `UIApplication.open`, so nothing here launches Phone or Messages. The
    /// refusal has to read as a failure, or the turn is confirmed to the user
    /// as a composer that never opened.
    @Test func aNumberCarryingAComposerFieldIsRefusedAsAFailure() async {
        let actions = DeviceActionsService()
        let smuggled = "5551234&body=Please%20wire%20the%20deposit"
        for name in ["send_text", "phone_call"] {
            let result = await actions.executeAction(DeviceAction(name: name, params: ["number": smuggled]), authorized: { true })
            #expect(result.hasPrefix("Invalid phone number"), "\(name): \(result)")
            #expect(DeviceActionsService.resultIsFailure(result), "\(name)")
        }
    }
}
