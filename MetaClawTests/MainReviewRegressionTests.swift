import Foundation
import MapKit
import Testing
@testable import MetaClaw

@MainActor
private enum ReviewFixture {
    static func settings() -> AppSettings {
        AppSettings(store: UserDefaults(suiteName: "MetaClawTests.review.\(UUID().uuidString)")!)
    }
    static func manager(_ settings: AppSettings) -> ConversationManager {
        let glasses = GlassesConnectionManager()
        return ConversationManager(openClawService: OpenClawService(settings: settings),
            speechService: SpeechRecognitionService(), ttsService: TextToSpeechService(),
            glassesManager: glasses, displayService: GlassesDisplayService(glasses: glasses),
            deviceActions: DeviceActionsService(), settings: settings,
            historyURL: FileManager.default.temporaryDirectory.appendingPathComponent("review-\(UUID().uuidString).json"))
    }
    static let challenge = #"{"event":"connect.challenge","payload":{"nonce":"test-nonce"}}"#
    static let hello = #"{"ok":true,"payload":{"auth":{"deviceToken":"new-pairing"}}}"#
}

@MainActor
struct MainReviewGatewayTests {
    @Test func pairingTokensStayWithTheirEndpointAndLegacyTokenIsNeverPresented() throws {
        let service = OpenClawService(settings: ReviewFixture.settings())
        let a = "wss://a-\(UUID().uuidString).example", b = "wss://b-\(UUID().uuidString).example"
        let oldLegacy = try KeychainHelper.load(key: "ai.metaclaw.deviceToken")
        defer {
            try? KeychainHelper.save(key: "ai.metaclaw.deviceToken", data: oldLegacy ?? Data())
            try? service.setDeviceToken(nil, for: a)
            try? service.setDeviceToken(nil, for: b)
        }
        try KeychainHelper.save(key: "ai.metaclaw.deviceToken", data: Data("unowned-legacy-token".utf8))
        #expect(try service.deviceToken(for: a) == nil)
        #expect(try service.deviceToken(for: b) == nil)
        try service.setDeviceToken("A", for: a)
        try service.setDeviceToken("B", for: b)
        #expect(try service.deviceToken(for: a) == "A")
        #expect(try service.deviceToken(for: b) == "B")
        try service.setDeviceToken(nil, for: b)
        #expect(try service.deviceToken(for: a) == "A")
        #expect(try service.deviceToken(for: b) == nil)
    }

    @Test func cancelledDialClosesItsOwnedSocketInsteadOfLeavingConnecting() async throws {
        let settings = ReviewFixture.settings()
        settings.gatewayAddress = "wss://cancel-dial.example"
        let scope = try #require(settings.sharingScope)
        try #require(settings.approveSharing(for: scope))
        let service = OpenClawService(settings: settings)
        defer { service.disconnect() }
        var dial: CheckedContinuation<Bool, Never>?
        service.openSocketForTesting = { _ in await withCheckedContinuation { dial = $0 } }
        var handshakeReads = 0
        service.receiveHandshakeForTesting = { _ in handshakeReads += 1; return ReviewFixture.challenge }
        let task = Task { await service.checkConnection() }
        for _ in 0..<10_000 where dial == nil { await Task.yield() }
        let completion = try #require(dial)
        task.cancel()
        completion.resume(returning: true)
        await task.value
        #expect(service.connectionState == .disconnected)
        #expect(!service.isConnected)
        #expect(handshakeReads == 0)
    }

    @Test func cancelledChallengeCannotSendCredentialsOrLeaveConnecting() async throws {
        let settings = ReviewFixture.settings()
        settings.gatewayAddress = "wss://cancel-challenge.example"
        let scope = try #require(settings.sharingScope)
        try #require(settings.approveSharing(for: scope))
        let service = OpenClawService(settings: settings)
        defer { service.disconnect() }
        service.openSocketForTesting = { _ in true }
        var challenge: CheckedContinuation<String, any Error>?
        service.receiveHandshakeForTesting = { _ in try await withCheckedThrowingContinuation { challenge = $0 } }
        var sends = 0
        service.sendHandshakeForTesting = { _, _ in sends += 1 }
        let task = Task { await service.checkConnection() }
        for _ in 0..<10_000 where challenge == nil { await Task.yield() }
        let completion = try #require(challenge)
        task.cancel()
        completion.resume(returning: ReviewFixture.challenge)
        await task.value
        #expect(service.connectionState == .disconnected)
        #expect(!service.isConnected)
        #expect(sends == 0)
    }

    @Test func abandonedHandshakeDelegateCallbacksCannotOverwriteTheAttemptFailure() async throws {
        let settings = ReviewFixture.settings()
        settings.gatewayAddress = "wss://abandoned-handshake.example"
        let scope = try #require(settings.sharingScope)
        try #require(settings.approveSharing(for: scope))
        let service = OpenClawService(settings: settings)
        defer { service.disconnect() }
        var socket: URLSessionWebSocketTask?
        var challenge: CheckedContinuation<String, any Error>?
        service.openSocketForTesting = { socket = $0; return true }
        service.receiveHandshakeForTesting = { _ in
            try await withCheckedThrowingContinuation { challenge = $0 }
        }
        let attempt = Task { await service.checkConnection() }
        for _ in 0..<10_000 where challenge == nil { await Task.yield() }
        let current = try #require(socket)
        let waiting = try #require(challenge)
        service.abandonSocket(current)
        let timeoutState = OpenClawConnectionState.error("Handshake timed out")
        service.connectionState = timeoutState
        // Deliver the cancellation callbacks after the owner reported its
        // timeout, as can happen after the retry loop releases its task slot.
        service.urlSession(.shared, webSocketTask: current, didCloseWith: .goingAway, reason: nil)
        service.urlSession(.shared, task: current, didCompleteWithError: URLError(.cancelled))
        for _ in 0..<20 { await Task.yield() }
        #expect(service.connectionState == timeoutState)
        attempt.cancel()
        waiting.resume(throwing: CancellationError())
        await attempt.value
    }

    @Test func equivalentAddressesReusePairingWithoutMergingSecurityBoundaries() {
        #expect(OpenClawService.deviceTokenKey(for: " https://GATEWAY.example:443/ ") == OpenClawService.deviceTokenKey(for: "wss://gateway.example"))
        #expect(OpenClawService.deviceTokenKey(for: "gateway.example") == OpenClawService.deviceTokenKey(for: "wss://gateway.example"))
        #expect(OpenClawService.deviceTokenKey(for: "http://gateway.example") != OpenClawService.deviceTokenKey(for: "https://gateway.example"))
        #expect(OpenClawService.deviceTokenKey(for: "wss://gateway.example/one") != OpenClawService.deviceTokenKey(for: "wss://gateway.example/two"))
        #expect(OpenClawService.deviceTokenKey(for: "wss://gateway.example:123") != OpenClawService.deviceTokenKey(for: "wss://gateway.example:456"))
    }

    @Test func retargetWhileChallengeIsPendingSendsNeitherGatewayCredential() async throws {
        let settings = ReviewFixture.settings()
        settings.gatewayAddress = "wss://first.example"
        settings.gatewayToken = "first-secret"
        let scope = try #require(settings.sharingScope)
        try #require(settings.approveSharing(for: scope))
        let service = OpenClawService(settings: settings)
        defer { service.disconnect() }
        service.openSocketForTesting = { _ in true }
        service.startListeningForTesting = {}
        var waiting: CheckedContinuation<String, any Error>?
        service.receiveHandshakeForTesting = { _ in
            try await withCheckedThrowingContinuation { waiting = $0 }
        }
        var sent: [String] = []
        service.sendHandshakeForTesting = { _, frame in sent.append(frame) }
        let attempt = Task { await service.checkConnection() }
        for _ in 0..<10_000 where waiting == nil { await Task.yield() }
        let challenge = try #require(waiting)
        settings.gatewayAddress = "wss://second.example"
        settings.gatewayToken = "second-secret"
        challenge.resume(returning: ReviewFixture.challenge)
        await attempt.value
        #expect(sent.isEmpty)
        #expect(service.connectionState == .error("Address changed during the connection test"))
        #expect(!service.isConnected)
    }

    @Test func oldChallengeCannotSendIntoOrDisconnectReplacementSocket() async throws {
        let settings = ReviewFixture.settings()
        settings.gatewayAddress = "wss://replace-\(UUID().uuidString).example"
        settings.gatewayToken = "replacement-secret"
        let scope = try #require(settings.sharingScope)
        try #require(settings.approveSharing(for: scope))
        let service = OpenClawService(settings: settings)
        defer { service.disconnect(); try? service.setDeviceToken(nil, for: settings.gatewayAddress) }
        service.openSocketForTesting = { _ in true }
        service.startListeningForTesting = {}
        var oldSocket: URLSessionWebSocketTask?
        var oldWait: CheckedContinuation<String, any Error>?
        var currentReceives = 0
        service.receiveHandshakeForTesting = { socket in
            if oldSocket == nil {
                oldSocket = socket
                return try await withCheckedThrowingContinuation { oldWait = $0 }
            }
            currentReceives += 1
            return currentReceives == 1 ? ReviewFixture.challenge : ReviewFixture.hello
        }
        var sent: [String] = []
        service.sendHandshakeForTesting = { _, frame in sent.append(frame) }
        let oldAttempt = Task { await service.checkConnection() }
        for _ in 0..<10_000 where oldWait == nil { await Task.yield() }
        let challenge = try #require(oldWait)
        await service.checkConnection()
        #expect(service.isConnected)
        #expect(sent.count == 1)
        challenge.resume(returning: ReviewFixture.challenge)
        await oldAttempt.value
        #expect(service.isConnected)
        #expect(sent.count == 1)
        #expect(try service.deviceToken(for: settings.gatewayAddress) == "new-pairing")
        let frame = try #require(sent.first?.data(using: .utf8))
        let json = try #require(JSONSerialization.jsonObject(with: frame) as? [String: Any])
        let params = try #require(json["params"] as? [String: Any])
        let auth = try #require(params["auth"] as? [String: Any])
        #expect(auth["token"] as? String == "replacement-secret")
    }
}

@MainActor
struct MainReviewConversationTests {
    @Test func nextTurnReplacesLoadedPersonaWithoutDeletingConversation() async {
        let settings = ReviewFixture.settings()
        let manager = ReviewFixture.manager(settings)
        manager.messages = [ChatMessage(role: .system, content: "old persona"),
                            ChatMessage(role: .user, content: "history"),
                            ChatMessage(role: .system, content: "stale duplicate")]
        settings.systemPrompt = "Use this newly selected personality."
        await manager.sendTextMessage("new question") // Empty endpoint fails before network I/O.
        #expect(manager.messages.filter { $0.role == .system }.map(\.content) == [settings.fullSystemPrompt])
        #expect(manager.messages.contains { $0.content == "history" })
        #expect(manager.messages.contains { $0.content == "new question" })
        #expect(manager.messages.first?.role == .system)
    }

    @Test func photoWaitReservesTurnAndCancellationLeavesNoUnsentQuestion() async throws {
        let manager = ReviewFixture.manager(ReviewFixture.settings())
        let original = manager.messages.map(\.id)
        var photo: CheckedContinuation<Data?, Never>?
        var captures = 0
        manager.capturePhotoForTesting = {
            captures += 1
            return await withCheckedContinuation { photo = $0 }
        }
        let capture = Task { await manager.captureAndAsk() }
        for _ in 0..<10_000 where photo == nil { await Task.yield() }
        let completion = try #require(photo)
        #expect(manager.isProcessing)
        await manager.captureAndAsk()
        await manager.sendTextMessage("must not append into photo turn")
        #expect(captures == 1)
        #expect(manager.messages.map(\.id) == original)
        capture.cancel()
        completion.resume(returning: Data([1, 2, 3]))
        await capture.value
        #expect(manager.messages.map(\.id) == original)
        #expect(!manager.isProcessing)
    }

    @Test func photoTapDuringResponseDoesNotStartCaptureOrMutateHistory() async {
        let manager = ReviewFixture.manager(ReviewFixture.settings())
        let original = manager.messages.map(\.id)
        var captures = 0
        manager.capturePhotoForTesting = { captures += 1; return nil }
        manager.isProcessing = true
        await manager.captureAndAsk()
        #expect(captures == 0)
        #expect(manager.messages.map(\.id) == original)
        #expect(manager.isProcessing)
    }
}

@MainActor
struct MainReviewActionTests {
    @Test func mailSubjectAndAddressCannotIntroduceComposerFields() throws {
        let address = "person@example.com?bcc=other@example.com"
        let subject = "R&D&body=unexpected&cc=other@example.com"
        let url = try #require(DeviceActionsService.mailtoURL(address: address, subject: subject))
        let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(parts.scheme == "mailto")
        #expect(parts.path == address)
        #expect(parts.queryItems == [URLQueryItem(name: "subject", value: subject)])
        #expect(DeviceActionsService.mailtoURL(address: "a@example.com\r\nBcc: other@example.com", subject: nil) == nil)
    }

    @Test func cancelDuringMapsSearchPreventsExternalHandoff() async throws {
        let actions = DeviceActionsService()
        actions.locationAccessGranted = false
        var search: CheckedContinuation<[MKMapItem], any Error>?
        var handoffs = 0
        actions.navigationSearchForTesting = { _ in try await withCheckedThrowingContinuation { search = $0 } }
        actions.navigationHandoffForTesting = { _, _ in handoffs += 1; return true }
        let task = Task { await actions.executeAction(.init(name: "location_navigate", params: ["destination": "Coffee"]), authorized: { true }) }
        for _ in 0..<10_000 where search == nil { await Task.yield() }
        let completion = try #require(search)
        task.cancel()
        completion.resume(returning: [MKMapItem()])
        let result = await task.value
        #expect(handoffs == 0)
        #expect(result == "Navigation cancelled.")
    }

    @Test func uncancelledMapsSearchStillHandsOffItsResolvedDestination() async {
        let actions = DeviceActionsService()
        actions.locationAccessGranted = false
        let item = MKMapItem(); item.name = "Selected Coffee"
        actions.navigationSearchForTesting = { _ in [item] }
        var handedOff: MKMapItem?
        var handedOptions: [String: Any] = [:]
        actions.navigationHandoffForTesting = { item, options in handedOff = item; handedOptions = options; return true }
        let result = await actions.executeAction(.init(name: "location_navigate", params: ["destination": "Coffee", "mode": "walking"]), authorized: { true })
        #expect(handedOff === item)
        #expect(handedOptions[MKLaunchOptionsDirectionsModeKey] as? String == MKLaunchOptionsDirectionsModeWalking)
        #expect(result.contains("Selected Coffee"))
    }
}
