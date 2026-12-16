import Foundation
import Testing
@testable import MetaClaw

/// An `AppSettings` on a defaults suite of its own, so these tests neither
/// touch the real settings of whoever runs them nor read each other's writes.
@MainActor
private func review7Settings() -> AppSettings {
    AppSettings(store: UserDefaults(suiteName: "MetaClawTests.gatewayReview7.\(UUID().uuidString)")!)
}

// MARK: - Pairing recovery matches the gateway's codes

struct GatewayPairingRefusalPortTests {

    @Test func theGatewaysUppercasePairingCodesAreRecognised() {
        // The old `code.contains("pairing")` matched none of the first three.
        #expect(OpenClawService.isPairingRefusal(code: "PAIRING_REQUIRED", message: ""))
        #expect(OpenClawService.isPairingRefusal(code: "NOT_PAIRED", message: ""))
        #expect(OpenClawService.isPairingRefusal(code: "NOT_PAIRED", message: "device not paired"))
        #expect(OpenClawService.isPairingRefusal(code: " not_paired ", message: ""))
        #expect(OpenClawService.isPairingRefusal(code: "", message: "Pairing required"))
        // The loopback fixture's invented lowercase code still matches.
        #expect(OpenClawService.isPairingRefusal(code: "pairing_required", message: "pairing required"))
    }

    /// Anything else keeps the device token: erasing it on a wrong bearer
    /// would unpair a healthy install.
    @Test func otherRefusalsNeverEraseTheDeviceToken() {
        #expect(!OpenClawService.isPairingRefusal(code: "", message: "unauthorized: gateway token mismatch"))
        #expect(!OpenClawService.isPairingRefusal(code: "UNAUTHORIZED", message: "unauthorized: device token mismatch"))
        #expect(!OpenClawService.isPairingRefusal(code: "UNAVAILABLE", message: "gateway starting"))
        #expect(!OpenClawService.isPairingRefusal(code: "INVALID_REQUEST", message: "bad connect params"))
        // The bare word is not enough: a scope refusal can name it too.
        #expect(!OpenClawService.isPairingRefusal(code: "FORBIDDEN", message: "missing scope operator.pairing"))
    }
}

// MARK: - A gateway's 4xx says what it refused

@MainActor
struct GatewayRefusalCopyPortTests {

    private static let pointer = "Check the address, token and model in Settings."

    @Test func aGateway4xxShowsItsOwnReason() {
        let json = #"{"error":{"message":"Unknown model gpt-x","type":"invalid_request_error"}}"#
        #expect(AppError.serverError(400, json).userMessage
            == "The gateway refused the request (400): Unknown model gpt-x")
        #expect(AppError.serverError(400, "Unknown model gpt-x\n").userMessage
            == "The gateway refused the request (400): Unknown model gpt-x")
        #expect(AppError.serverError(401, #"{"error":"unauthorized"}"#).userMessage
            == "The gateway refused the request (401): unauthorized")
        #expect(AppError.serverError(403, #"{"message":"forbidden"}"#).userMessage
            == "The gateway refused the request (403): forbidden")
    }

    /// The chat path's own route: `sendMessage` throws the status and the
    /// body, and `AppError.from` is what the banner and the ⚠️ row read.
    @Test func theChatPathCarriesTheRefusalThrough() {
        let thrown = OpenClawError.serverError(
            statusCode: 404, message: #"{"error":{"message":"model 'x' not found"}}"#)
        #expect(AppError.from(thrown).userMessage
            == "The gateway refused the request (404): model 'x' not found")
    }

    @Test func aBodyWithNothingReadableFallsBackToAPointer() {
        #expect(AppError.serverError(404, "<!DOCTYPE html><html><body>Not Found</body></html>").userMessage
            == "The gateway refused the request (404). \(Self.pointer)")
        #expect(AppError.serverError(404, "").userMessage
            == "The gateway refused the request (404). \(Self.pointer)")
        #expect(AppError.serverError(422, #"{"detail":[1,2]}"#).userMessage
            == "The gateway refused the request (422). \(Self.pointer)")
        #expect(AppError.serverError(400, #"{"error":"#).userMessage
            == "The gateway refused the request (400). \(Self.pointer)")
    }

    /// Only 4xx is the gateway refusing. A server fault, and the handshake's
    /// own codes (0, and 1008 for an unpaired device — a WebSocket close code,
    /// not HTTP), keep the copy they had.
    @Test func serverFaultsAndHandshakeCodesKeepTheirCopy() {
        #expect(AppError.serverError(502, "bad gateway").userMessage
            == "Server returned an error (502). Check that OpenClaw is running.")
        #expect(AppError.serverError(500, #"{"error":{"message":"boom"}}"#).userMessage
            == "Server returned an error (500). Check that OpenClaw is running.")
        #expect(AppError.serverError(0, "handshake").userMessage
            == "Server returned an error (0). Check that OpenClaw is running.")
        #expect(AppError.serverError(1008, "Device not paired").userMessage
            == "Server returned an error (1008). Check that OpenClaw is running.")
    }

    @Test func theExcerptIsCleanedMaskedAndBounded() {
        #expect(AppError.gatewayRefusalExcerpt("line one\nline\u{2028}two\u{0}\tend") == "line one line two end")
        #expect(AppError.gatewayRefusalExcerpt("rejected Authorization: Bearer sk-live-123 for agent")
            == "rejected Authorization: Bearer [redacted] for agent")
        let long = String(repeating: "word ", count: 80)
        let excerpt = AppError.gatewayRefusalExcerpt(long)
        #expect((excerpt?.count ?? 0) <= 96)
        #expect(excerpt?.hasSuffix("…") == true)
        #expect(AppError.gatewayRefusalExcerpt("   \n ") == nil)
    }
}

// MARK: - The reconnect loop keeps its own gateway, and its own failures

@MainActor
struct GatewayReconnectLoopPortTests {

    /// A service whose Settings point at the fake gateway on `port`.
    private func makeService(port: UInt16) -> (service: OpenClawService, settings: AppSettings) {
        let settings = review7Settings()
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
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// The loop's first wait is 2s. Connects, drops the gateway, and returns
    /// once the loop that drop started is waiting to redial.
    private func connectThenDrop(_ service: OpenClawService, _ gateway: FakeGateway) async throws {
        await service.checkConnection()
        try #require(service.connectionState == .connected)
        gateway.dropConnections()
        await waitForState(of: service, upTo: 10) { !($0 == .connected) }
        try #require(service.connectionState == .connecting)
    }

    /// The user types another gateway's address while the loop sleeps. There
    /// is no socket for Settings to release, so nothing else happens. The loop
    /// used to wake, read the field and dial it — and gateway B, which answers
    /// any handshake, showed `.connected` with A's bearer presented to it.
    @Test(.timeLimit(.minutes(1)))
    func aLoopNeverRedialsAnAddressTypedWhileItSlept() async throws {
        let gatewayA = try FakeGateway(.handshake(ok: true, gated: false))
        let portA = try await gatewayA.start()
        defer { gatewayA.stop() }
        let gatewayB = try FakeGateway(.handshake(ok: true, gated: false))
        let portB = try await gatewayB.start()
        defer { gatewayB.stop() }
        let (service, settings) = makeService(port: portA)
        defer { service.disconnect() }

        try await connectThenDrop(service, gatewayA)
        settings.gatewayAddress = "http://127.0.0.1:\(portB)"

        await waitForState(of: service, upTo: 10) { !($0 == .connecting) }
        #expect(service.connectionState == .disconnected)
        #expect(!service.isConnected)
    }

    /// Emptying the field while the loop slept returned with `.connecting`
    /// still showing, and nothing was left to replace it: the spinner stayed
    /// up over an address nothing was dialling.
    @Test(.timeLimit(.minutes(1)))
    func anAddressEmptiedWhileTheLoopSleptEndsItDisconnected() async throws {
        let gateway = try FakeGateway(.handshake(ok: true, gated: false))
        let port = try await gateway.start()
        defer { gateway.stop() }
        let (service, settings) = makeService(port: port)
        defer { service.disconnect() }

        try await connectThenDrop(service, gateway)
        settings.gatewayAddress = ""

        await waitForState(of: service, upTo: 10) { !($0 == .connecting) }
        #expect(service.connectionState == .disconnected)
    }

    /// Retry Connection while the loop is mid-handshake: `checkConnection()`
    /// cancels it and kills its socket, and the loop's handshake then fails.
    /// That failure is the cancellation's, and it used to be recorded AFTER
    /// the takeover had cleared the field, so it outlived the takeover's
    /// success and the next outage opened on "Handshake failed: …".
    @Test(.timeLimit(.minutes(1)))
    func aSupersededLoopLeavesNoHandshakeFailureBehind() async throws {
        let gateway = try FakeGateway(
            .handshake(ok: true, gated: false),  // the first connection
            .handshake(ok: true, gated: true),   // the loop's redial, held at hello-ok
            .handshake(ok: true, gated: false))  // the takeover, and anything after
        let port = try await gateway.start()
        defer { gateway.stop() }
        let (service, _) = makeService(port: port)
        defer { service.disconnect() }

        await service.checkConnection()
        try #require(service.connectionState == .connected)
        gateway.dropConnections()
        await gateway.wait(for: .connectFrameReceived, count: 2) // the loop is mid-handshake

        await service.checkConnection() // cancels the loop and dials its own socket
        #expect(service.connectionState == .connected)
        try await Task.sleep(for: .milliseconds(500)) // let the cancelled loop unwind

        // The next outage. The loop it starts writes its wait state first and
        // then sleeps 2s before redialling, so this is read inside that wait.
        gateway.dropConnections()
        await waitForState(of: service, upTo: 10) { !($0 == .connected) }
        try await Task.sleep(for: .milliseconds(300))
        #expect(service.connectionState == .connecting)
    }
}
