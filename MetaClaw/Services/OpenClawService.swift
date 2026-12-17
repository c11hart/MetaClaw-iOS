import Foundation
import UIKit
import CryptoKit
import Security

// MARK: - Keychain Helper

enum KeychainHelper {
    private static let service = Bundle.main.bundleIdentifier ?? "org.example.MetaClaw"
    // Hosted tests never access a user's pairing credentials.
    static var testStorage: [String: Data]? = AppSettings.isRunningUnderTests ? [:] : nil
    static var readRefusals: Set<String> = []
    static var writeRefusals: Set<String> = []

    enum Failure: LocalizedError {
        case read, write, malformed

        var errorDescription: String? {
            switch self {
            case .read: "Pairing credentials are unavailable. Unlock this iPhone and try again."
            case .write: "Could not save the pairing change. Unlock this iPhone and try again."
            case .malformed: "The saved pairing credential is invalid. Pairing has stopped."
            }
        }
    }

    private static func query(key: String, legacy: Bool = false) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: legacy ? "" : service
        ]
    }

    static func save(key: String, data: Data, insertOnly: Bool = false) throws {
        if testStorage != nil {
            guard !writeRefusals.contains(key), !insertOnly || testStorage?[key] == nil else {
                throw Failure.write
            }
            testStorage?[key] = data.isEmpty ? nil : data
            return
        }
        let item = query(key: key)
        if data.isEmpty {
            let status = SecItemDelete(item as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.write }
            return
        }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        // Never erase a working token before its replacement is safely stored.
        // A newly generated identity may only fill a genuinely empty slot.
        if !insertOnly {
            let status = SecItemUpdate(item as CFDictionary, attributes as CFDictionary)
            if status == errSecSuccess { return }
            guard status == errSecItemNotFound else { throw Failure.write }
        }
        let add = item.merging(attributes) { _, new in new }
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw Failure.write }
    }

    static func load(key: String, legacy: Bool = false) throws -> Data? {
        if let testStorage {
            let account = legacy ? "legacy." + key : key
            guard !readRefusals.contains(account) else { throw Failure.read }
            return testStorage[account]
        }
        var item = query(key: key, legacy: legacy)
        item[kSecReturnData as String] = true
        item[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(item as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw Failure.read }
        return data
    }
}

// MARK: - OpenClaw Service

@Observable
final class OpenClawService: NSObject, URLSessionWebSocketDelegate {
    var connectionState: OpenClawConnectionState = .disconnected

    private let settings: AppSettings
    private var webSocketTask: URLSessionWebSocketTask?
    // Keep attempt ownership after a handshake deadline, while suppressing
    // the delegate callbacks produced by cancelling that socket.
    private weak var abandonedHandshakeSocket: URLSessionWebSocketTask?
    private var urlSession: URLSession!
    // Deterministic transport seams for holding challenge/hello waits in tests.
    @ObservationIgnored var startListeningForTesting: (() -> Void)?
    @ObservationIgnored var openSocketForTesting: ((URLSessionWebSocketTask) async -> Bool)?
    @ObservationIgnored var receiveHandshakeForTesting: ((URLSessionWebSocketTask) async throws -> String)?
    @ObservationIgnored var sendHandshakeForTesting: ((URLSessionWebSocketTask, String) async throws -> Void)?
    private var messageContinuation: CheckedContinuation<String, any Error>?
    private var connectContinuation: CheckedContinuation<Bool, Never>?
    private var isListening = false
    private var reconnectTask: Task<Void, Never>?
    private var shouldAutoReconnect = false
    /// The trimmed gateway address the live socket was dialled for, or nil when
    /// there is no live socket.
    ///
    /// `stillTargets` compares against a local the dialling code read once, so
    /// it can only guard the attempt that is still on the stack. Everything
    /// AFTER the attempt returns — `isConnected`, and every frame the gateway
    /// pushes — had no address of its own to check, and `settings.gatewayAddress`
    /// has several writers (both address fields, a saved-connection chip). A
    /// socket that outlived its address answered `isConnected == true` for a
    /// gateway the user is no longer pointed at, which is the state that lets a
    /// bearer token be saved under the wrong host.
    private var connectedEndpoint: String?
    private var socketSessionID: UUID?
    private static let maxReconnectAttempts = 5
    private static let reconnectBaseDelay: Duration = .seconds(2)
    /// Why the most recent handshake was refused, phrased for the user. The
    /// reconnect loop discarded every handshake error and reported only that
    /// its attempts were spent, so a revoked pairing — whose message is the
    /// user's only pointer to `openclaw devices approve` — was never shown
    /// while a loop was alive. nil when the last attempt failed at the dial.
    private var lastHandshakeFailure: String?

    // MARK: - Device Identity (Ed25519)

    @ObservationIgnored var signingKeyAccount = "ai.metaclaw.ed25519"

    @MainActor
    private func loadSigningKey() throws -> Curve25519.Signing.PrivateKey {
        let account = signingKeyAccount
        func decode(_ data: Data) throws -> Curve25519.Signing.PrivateKey {
            guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) else {
                throw KeychainHelper.Failure.malformed
            }
            return key
        }
        if let saved = try KeychainHelper.load(key: account) { return try decode(saved) }

        // Only an explicit item-not-found allows migration or key generation.
        let key: Curve25519.Signing.PrivateKey
        if let legacy = try KeychainHelper.load(key: account, legacy: true) {
            key = try decode(legacy)
        } else {
            key = Curve25519.Signing.PrivateKey()
        }
        try KeychainHelper.save(key: account, data: key.rawRepresentation, insertOnly: true)
        return key
    }

    /// Normalize scheme aliases and a trailing root slash without conflating
    /// distinct ports, paths or secure/insecure gateways.
    static func deviceTokenKey(for endpoint: String) -> String {
        let address = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        var base = gatewayEndpoint(address, chat: false)?.absoluteString ?? address
        if var components = URLComponents(string: base) {
            components.host = components.host?.lowercased()
            if components.path == "/" { components.path = "" }
            if (components.scheme == "wss" && components.port == 443)
                || (components.scheme == "ws" && components.port == 80) { components.port = nil }
            base = components.string ?? base
        }
        let digest = SHA256.hash(data: Data(base.utf8)).map { String(format: "%02x", $0) }.joined()
        return "ai.metaclaw.deviceToken.\(digest)"
    }

    @MainActor
    func deviceToken(for endpoint: String) throws -> String? {
        guard let data = try KeychainHelper.load(key: Self.deviceTokenKey(for: endpoint)) else { return nil }
        guard let token = String(data: data, encoding: .utf8), !token.isEmpty else {
            throw KeychainHelper.Failure.malformed
        }
        return token
    }

    @MainActor
    func setDeviceToken(_ token: String?, for endpoint: String) throws {
        try KeychainHelper.save(key: Self.deviceTokenKey(for: endpoint), data: Data((token ?? "").utf8))
    }

    init(settings: AppSettings) {
        self.settings = settings
        super.init()
        self.urlSession = URLSession(
            configuration: .ephemeral,
            delegate: self,
            delegateQueue: nil
        )
        // Legacy global tokens have no trustworthy endpoint owner. Do not
        // present or migrate them to the currently selected gateway. Its next
        // successful pairing stores an endpoint-bound replacement.
    }

    // MARK: - Connection

    @MainActor
    func checkConnection() async {
        // Remembered before we take it down, because we may owe it back.
        // This method opens by cancelling the retry loop and then dials through
        // `disconnect()`, which clears `shouldAutoReconnect` — so a check that
        // runs DURING an outage (the pre-turn `ensureConnected`, the Test
        // button, picking a saved connection) killed the one thing that was
        // going to recover. One failed dial later there was no loop and no
        // flag: nothing retrying at all, and silently, because chat goes over
        // HTTP and keeps working while only the socket stays down.
        let hadLiveReconnect = reconnectTask != nil
        reconnectTask?.cancel()
        reconnectTask = nil

        let address = settings.gatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = settings.gatewayToken
        guard !address.isEmpty else {
            connectionState = .error("No gateway address configured")
            return
        }

        guard let wsURL = webSocketURL(address: address) else {
            connectionState = .error("Use HTTPS for a remote gateway and enter its token separately.")
            return
        }


        disconnect()
        guard settings.hasGatewayConsent else {
            connectionState = .error(AppSettings.reviewSharingNotice)
            return
        }
        socketSessionID = settings.gatewaySessionID
        connectionState = .connecting
        // This attempt's outcome, not the last one's.
        lastHandshakeFailure = nil

        var request = URLRequest(url: wsURL)
        request.timeoutInterval = 15
        let socket = urlSession.webSocketTask(with: request)
        webSocketTask = socket

        #if DEBUG
        print("[MetaClaw] WebSocket task resumed, waiting for delegate callback...")
        #endif

        let opened = await openSocket(socket)

        #if DEBUG
        print("[MetaClaw] WebSocket opened: \(opened)")
        #endif

        guard socket === webSocketTask else { return }
        if Task.isCancelled { disconnect(); return }
        guard opened else {
            connectionState = .error("WebSocket failed to connect")
            rearmReconnect(ifWasLive: hadLiveReconnect, address: address)
            return
        }

        // `address` was read once, above, and Settings can be edited while a
        // slow dial is in flight. Finishing this attempt showed "Connected" for
        // an address the socket was not on, and SettingsView's Test button then
        // saved THIS gateway's bearer under the new address. Checked before the
        // handshake presents the token, and again after it.
        guard handshakeStillCurrent(endpoint: address, bearer: token, socket: socket) else {
            failRetargetedAttempt()
            return
        }

        do {
            try await performHandshake(endpoint: address, bearer: token, socket: socket)
            guard socket === webSocketTask else { return }
            if Task.isCancelled { disconnect(); return }
            guard handshakeStillCurrent(endpoint: address, bearer: token, socket: socket) else {
                failRetargetedAttempt()
                return
            }
            connectedEndpoint = address
            startListening()
            connectionState = .connected
            shouldAutoReconnect = true
            #if DEBUG
            print("[MetaClaw] Connected and handshake complete!")
            #endif
        } catch {
            guard socket === webSocketTask else { return }
            if Task.isCancelled { disconnect(); return }
            guard handshakeStillCurrent(endpoint: address, bearer: token, socket: socket) else {
                failRetargetedAttempt()
                return
            }
            // Remembered as well as shown: `rearmReconnect` below re-arms a
            // loop whose first act is to write over this state.
            let reason = "Handshake failed: \(error.localizedDescription)"
            lastHandshakeFailure = reason
            connectionState = .error(reason)
            disconnect()
            rearmReconnect(ifWasLive: hadLiveReconnect, address: address)
        }
    }

    /// Whether Settings still names the gateway an attempt dialled.
    @MainActor
    private func stillTargets(_ address: String) -> Bool {
        settings.gatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines) == address
    }

    /// The address changed under a dial or handshake. Not an outcome for the
    /// gateway the user is now pointed at, so `.connected` may not follow from
    /// it: SettingsView saves the in-hand token under the FIELD address the
    /// moment it sees that state.
    @MainActor
    private func failRetargetedAttempt() {
        disconnect()
        connectionState = .error("Address changed during the connection test")
    }

    /// Hands the retry job back after our own dial failed, but only if we took
    /// a running retry loop down to make room for it.
    ///
    /// Gating on there having BEEN a live loop is what keeps
    /// `shouldAutoReconnect`'s meaning intact. A check that found nothing
    /// running — first launch, or after a deliberate `disconnect()`, which
    /// clears the slot as well as the flag — is left exactly as it was, so this
    /// cannot start background dialling that the user never had. The address is
    /// re-read because Settings can be edited while the dial is in flight, and
    /// a resumed loop must not go back to retrying the previous gateway.
    @MainActor
    private func rearmReconnect(ifWasLive hadLiveReconnect: Bool, address: String) {
        guard hadLiveReconnect, stillTargets(address) else { return }
        shouldAutoReconnect = true
        scheduleReconnect(endpoint: address)
    }

    @MainActor
    private func openSocket(_ socket: URLSessionWebSocketTask) async -> Bool {
        await withTaskCancellationHandler {
            if let openSocketForTesting { return await openSocketForTesting(socket) }
            return await withCheckedContinuation { continuation in
                connectContinuation = continuation
                socket.resume()
            }
        } onCancel: {
            Task { @MainActor in
                guard socket === self.webSocketTask else { return }
                self.disconnect()
            }
        }
    }

    @MainActor
    private func receiveHandshakeFrame(from socket: URLSessionWebSocketTask) async throws -> String {
        if let receiveHandshakeForTesting { return try await receiveHandshakeForTesting(socket) }
        return try await Self.receiveOne(from: socket)
    }

    @MainActor
    private func handshakeStillCurrent(endpoint: String, bearer: String, socket: URLSessionWebSocketTask) -> Bool {
        settings.hasGatewayConsent && socketSessionID == settings.gatewaySessionID
            && Self.handshakeMayProceed(socket: socket, current: webSocketTask,
            endpoint: endpoint, currentEndpoint: settings.gatewayAddress,
            bearer: bearer, currentBearer: settings.gatewayToken) && !Task.isCancelled
    }

    static func handshakeMayProceed(socket: URLSessionWebSocketTask, current: URLSessionWebSocketTask?,
                                    endpoint: String, currentEndpoint: String,
                                    bearer: String, currentBearer: String) -> Bool {
        socket === current && endpoint == currentEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            && bearer == currentBearer
    }

    @MainActor
    private func performHandshake(endpoint: String, bearer: String, socket: URLSessionWebSocketTask) async throws {
        try await withTaskCancellationHandler {
            try await finishHandshake(endpoint: endpoint, bearer: bearer, socket: socket)
        } onCancel: {
            // URLSession receive does not observe Swift task cancellation.
            // Cancel only this attempt's socket to release the pending receive.
            Task { @MainActor in self.abandonSocket(socket) }
        }
    }

    @MainActor
    private func finishHandshake(endpoint: String, bearer: String, socket: URLSessionWebSocketTask) async throws {
        // Step 1: Receive connect.challenge
        let challengeRaw = try await Self.withThrowingTimeout(seconds: 10, onTimeout: { self.abandonSocket(socket) }) {
            try await self.receiveHandshakeFrame(from: socket)
        }

        guard handshakeStillCurrent(endpoint: endpoint, bearer: bearer, socket: socket) else { throw CancellationError() }
        guard let challengeData = challengeRaw.data(using: .utf8),
              let challengeJSON = try? JSONSerialization.jsonObject(with: challengeData) as? [String: Any],
              let event = challengeJSON["event"] as? String,
              event == "connect.challenge",
              let payload = challengeJSON["payload"] as? [String: Any],
              let nonce = payload["nonce"] as? String else {
            throw OpenClawError.invalidResponse
        }

        // Step 2: Build connect frame with signed device identity
        let requestID = UUID().uuidString
        let now = Int(Date().timeIntervalSince1970 * 1000)
        let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"

        let clientId = "openclaw-ios"
        let clientMode = "node"
        let role = "node"
        let scopes = ""  // empty for node role
        let token = bearer

        // One persisted Ed25519 key owns every identity field in this frame.
        let signingKey = try loadSigningKey()
        let publicKey = signingKey.publicKey.rawRepresentation
        let deviceID = SHA256.hash(data: publicKey).map { String(format: "%02x", $0) }.joined()

        // v2 signature payload: v2|deviceId|clientId|clientMode|role|scopes|signedAtMs|token|nonce
        let signPayload = "v2|\(deviceID)|\(clientId)|\(clientMode)|\(role)|\(scopes)|\(now)|\(token)|\(nonce)"

        let pubKeyBase64 = publicKey.base64EncodedString()
        let signatureData = try signingKey.signature(for: Data(signPayload.utf8))
        let signatureBase64 = signatureData.base64EncodedString()

        var authDict: [String: Any] = [
            "token": token
        ]
        if let dt = try deviceToken(for: endpoint) {
            authDict["deviceToken"] = dt
        }

        let connectFrame: [String: Any] = [
            "type": "req",
            "id": requestID,
            "method": "connect",
            "params": [
                "minProtocol": 4,
                "maxProtocol": 4,
                "client": [
                    "id": clientId,
                    "version": appVersion,
                    "platform": "ios",
                    "mode": clientMode
                ],
                "role": role,
                "scopes": [String](),
                "caps": AppEdition.includesGlasses ? ["camera", "voice"] : ["voice"],
                "commands": [] as [String],
                "permissions": [String: Any](),
                "auth": authDict,
                "locale": Locale.current.identifier,
                "userAgent": "openclaw-ios/\(appVersion)",
                "device": [
                    "id": deviceID,
                    "publicKey": pubKeyBase64,
                    "signature": signatureBase64,
                    "signedAt": now,
                    "nonce": nonce
                ] as [String: Any]
            ] as [String: Any]
        ]

        let frameData = try JSONSerialization.data(withJSONObject: connectFrame)
        guard let frameString = String(data: frameData, encoding: .utf8) else {
            throw OpenClawError.invalidResponse
        }
        try Task.checkCancellation()
        if let sendHandshakeForTesting { try await sendHandshakeForTesting(socket, frameString) }
        else { try await socket.send(.string(frameString)) }

        // Step 3: Wait for hello-ok
        let responseRaw = try await Self.withThrowingTimeout(seconds: 15, onTimeout: { self.abandonSocket(socket) }) {
            try await self.receiveHandshakeFrame(from: socket)
        }

        guard handshakeStillCurrent(endpoint: endpoint, bearer: bearer, socket: socket) else { throw CancellationError() }
        guard let responseData = responseRaw.data(using: .utf8),
              let responseJSON = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            throw OpenClawError.invalidResponse
        }

        if let ok = responseJSON["ok"] as? Bool, ok {
            if let resPayload = responseJSON["payload"] as? [String: Any],
               let auth = resPayload["auth"] as? [String: Any],
               let dt = auth["deviceToken"] as? String {
                try setDeviceToken(dt, for: endpoint)
            }
            return
        }

        if let error = responseJSON["error"] as? [String: Any] {
            let code = error["code"] as? String ?? ""
            let message = error["message"] as? String ?? ""
            if Self.isPairingRefusal(code: code, message: message) {
                // Clear stale device token so re-pairing can succeed
                try setDeviceToken(nil, for: endpoint)
                throw OpenClawError.serverError(
                    statusCode: 1008,
                    message: "Device not paired. On your Mac, run: openclaw devices approve"
                )
            }
            let msg = error["message"] as? String ?? "Unknown handshake error"
            throw OpenClawError.serverError(statusCode: 0, message: msg)
        }

        throw OpenClawError.invalidResponse
    }

    /// Whether a refused connect means this device's pairing is gone — the one
    /// refusal that erases the stored deviceToken and says how to re-pair.
    ///
    /// The gateway's codes are UPPERCASE — the node host logs `close 1008,
    /// PAIRING_REQUIRED`, and the refusal frame may carry `NOT_PAIRED` — and
    /// the check this replaces was `code.contains("pairing")`, case-sensitive,
    /// which matched neither. A revoked pairing therefore kept the dead token,
    /// re-presented it on every reconnect, and never showed the
    /// `openclaw devices approve` guidance; the loopback fixture passed only
    /// because it invented a lowercase code.
    ///
    /// Narrow on purpose. Erasing on anything else unpairs a healthy install:
    /// a wrong or rotated bearer (`unauthorized: gateway token mismatch`),
    /// `UNAVAILABLE`, `INVALID_REQUEST`. So the codes are named, and the
    /// message fallback is the exact phrase "pairing required" (what
    /// `NOT_PAIRED` says) — never the bare word, which a scope refusal naming
    /// `operator.pairing` would also contain. Erasing costs a genuine match
    /// nothing: the Ed25519 identity stays, and hello-ok reissues the token
    /// once the Mac approves it.
    nonisolated static func isPairingRefusal(code: String, message: String) -> Bool {
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if normalized == "PAIRING_REQUIRED" || normalized == "NOT_PAIRED" { return true }
        return message.lowercased().contains("pairing required")
    }

    func disconnect() {
        shouldAutoReconnect = false
        reconnectTask?.cancel()
        reconnectTask = nil
        // Cancel any pending continuation so stale delegate callbacks
        // don't consume a continuation meant for a new connection.
        if let cont = connectContinuation {
            connectContinuation = nil
            cont.resume(returning: false)
        }
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        connectedEndpoint = nil
        socketSessionID = nil
        isListening = false
        if case .error = connectionState {
        } else {
            connectionState = .disconnected
        }
    }

    /// A timeout only cancels the socket its receive was waiting on. The
    /// owning attempt retains its identity long enough to report that failure.
    @MainActor
    func abandonSocket(_ socket: URLSessionWebSocketTask) {
        if socket === webSocketTask { abandonedHandshakeSocket = socket }
        socket.cancel(with: .goingAway, reason: nil)
    }

    /// A live socket to the gateway Settings NAMES — not merely a live socket.
    /// `ensureConnected` and SettingsView's Test button both branch on this, and
    /// a socket held open to the previous address answered both of them yes.
    @MainActor var isConnected: Bool {
        connectionState == .connected && webSocketTask != nil && socketStillTargetsItsEndpoint
    }

    /// Whether the address the live socket was opened for is still the one
    /// Settings names. False when there is no pinned endpoint, which is the
    /// same answer as "no live socket".
    @MainActor private var socketStillTargetsItsEndpoint: Bool {
        guard let connectedEndpoint else { return false }
        return settings.hasGatewayConsent && settings.gatewaySessionID == socketSessionID
            && stillTargets(connectedEndpoint)
    }

    /// What the reconnect loop reports while it waits to dial again, and once
    /// its attempts are spent (`attempt > maxReconnectAttempts`). A refused
    /// handshake is not an outage, so its reason wins: no amount of redialing
    /// fixes a revoked pairing, and the message says what does. Pure so the
    /// loop's one decision about its state can be pinned.
    static func reconnectWaitState(
        attempt: Int,
        lastHandshakeFailure: String?
    ) -> OpenClawConnectionState {
        if let lastHandshakeFailure { return .error(lastHandshakeFailure) }
        return attempt <= maxReconnectAttempts
            ? .connecting
            : .error("Reconnect failed after \(maxReconnectAttempts) attempts")
    }

    /// Attempts to reconnect with exponential backoff.
    ///
    /// - endpoint: the gateway this loop is for. A loop started by a drop
    ///   takes the dropped socket's `connectedEndpoint`; a caller with no
    ///   connected socket — `rearmReconnect`'s handback — passes the address
    ///   it checked. Either way the loop never takes its target from the
    ///   Address field once it is running.
    @MainActor
    private func scheduleReconnect(endpoint pinned: String? = nil) {
        guard shouldAutoReconnect else { return }
        // Don't stack multiple reconnect tasks
        guard reconnectTask == nil else { return }

        // The gateway this loop belongs to, fixed now. The loop used to
        // re-read the address before every attempt, so an address typed while
        // it slept — Settings releases a socket only while one is connected,
        // and a retrying loop has none — was dialled next, and presented the
        // bearer of the gateway the user had just left. A partly typed host
        // was dialled the same way.
        let endpoint = pinned ?? connectedEndpoint
            ?? settings.gatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines)

        let sessionID = settings.gatewaySessionID
        reconnectTask = Task { @MainActor in
            for attempt in 1...Self.maxReconnectAttempts {
                guard !Task.isCancelled, shouldAutoReconnect else { return }

                let delay = Self.reconnectBaseDelay * Double(attempt)
                // A handshake the gateway refused is reported as itself while
                // waiting to dial again — see `reconnectWaitState`.
                connectionState = Self.reconnectWaitState(
                    attempt: attempt,
                    lastHandshakeFailure: lastHandshakeFailure
                )
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, shouldAutoReconnect else { return }

                let address = settings.gatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                guard settings.hasGatewayConsent, settings.gatewaySessionID == sessionID,
                      !address.isEmpty, address == endpoint,
                      let wsURL = webSocketURL(address: address) else {
                    // This loop's gateway is no longer the configured one —
                    // retargeted, emptied or mistyped while it slept — so it
                    // stops retrying it. Through `disconnect()`, which also
                    // clears the slot: `reconnectTask == nil` above is the
                    // entire anti-stacking mechanism, so a return that parks a
                    // FINISHED task in it blocks every later reconnect for the
                    // life of the process. And it replaces the `.connecting`
                    // written above, which used to be left up for good: nothing
                    // else writes the state while no socket is connected, so
                    // Settings showed a spinner over an address nothing was
                    // dialling. An `.error` the loop reported keeps its reason.
                    // Safe here: the cancellation check above ran with no
                    // suspension in between, so the slot is still ours.
                    disconnect()
                    return
                }

                webSocketTask?.cancel(with: .goingAway, reason: nil)
                webSocketTask = nil
                // This attempt's outcome, not the last one's.
                lastHandshakeFailure = nil

                // The socket and bearer this attempt owns. Everything after an
                // await below checks it still owns the slot before writing
                // shared state.
                let bearer = settings.gatewayToken
                var request = URLRequest(url: wsURL)
                request.timeoutInterval = 15
                let socket = urlSession.webSocketTask(with: request)
                webSocketTask = socket
                socketSessionID = sessionID
                let opened = await openSocket(socket)

                guard socket === webSocketTask else { return }
                if Task.isCancelled { disconnect(); return }
                guard opened else { continue }
                // Superseded while dialling: `checkConnection()` cancels this
                // task and installs its own socket, and cancelling the task
                // stops nothing by itself — without this the loop went on to
                // handshake, and commit, over the replacement.
                guard socket === webSocketTask else { return }
                if Task.isCancelled { disconnect(); return }
                // Retargeted during the dial, as `checkConnection()` checks:
                // this socket is on the gateway the user left, and the
                // handshake would present a bearer to it.
                guard handshakeStillCurrent(endpoint: endpoint, bearer: bearer, socket: socket) else {
                    disconnect()
                    return
                }

                do {
                    try await performHandshake(endpoint: endpoint, bearer: bearer, socket: socket)
                    // Superseded during the handshake. First, before the
                    // retarget guard, whose `disconnect()` would otherwise tear
                    // down the socket that superseded us. `receive()` ignores
                    // task cancellation, so a hello-ok already in hand still
                    // returns here.
                    guard socket === webSocketTask else { return }
                    if Task.isCancelled { disconnect(); return }
                    // The address is checked before the dial, but a dial plus
                    // handshake is up to ~40s, and a retarget inside that
                    // window used to end here in `.connected` for the gateway
                    // the user had left.
                    guard handshakeStillCurrent(endpoint: endpoint, bearer: bearer, socket: socket) else {
                        disconnect()
                        return
                    }
                    connectedEndpoint = endpoint
                    startListening()
                    connectionState = .connected
                    reconnectTask = nil
                    return // Success
                } catch {
                    // Cancelled means superseded, and the failure is the
                    // cancellation's, not the gateway's. Written anyway, it
                    // landed after the takeover had cleared the field and
                    // survived the takeover's success, so the next outage
                    // opened on "Handshake failed: …" instead of connecting.
                    guard socket === webSocketTask else { return }
                    if Task.isCancelled { disconnect(); return }
                    guard handshakeStillCurrent(endpoint: endpoint, bearer: bearer, socket: socket) else {
                        disconnect()
                        return
                    }
                    // Try again on next iteration, and say why this one failed
                    // while waiting to: the empty catch here is what turned a
                    // revoked pairing into a spent-attempts message.
                    lastHandshakeFailure = "Handshake failed: \(error.localizedDescription)"
                }
            }

            // A loop superseded during its last attempt falls out of the `for`
            // rather than meeting the check at its top, and its replacement
            // owns the state and the slot now.
            guard !Task.isCancelled else { return }
            // All attempts exhausted. A refused handshake is the reason, not
            // the count.
            connectionState = Self.reconnectWaitState(
                attempt: Self.maxReconnectAttempts + 1,
                lastHandshakeFailure: lastHandshakeFailure
            )
            reconnectTask = nil
        }
    }

    // MARK: - Send Message (HTTP — OpenAI-compatible)

    /// Only the caller creating a new photo or a fresh read can attach
    /// it. Retry, history and a follow-up do not inherit attachments.
    enum Attachment: Sendable {
        case none
        case manualPhoto(messageID: UUID)
        case voicePhoto(messageID: UUID, grant: UUID)
        case actionResult(text: String, grant: UUID)
    }

    @MainActor
    func sendMessage(messages: [ChatMessage], attachment: Attachment) async throws -> String {
        // All chat transports, including follow-up reads, require the active
        // grant independently of what the settings and chat screens display.
        guard settings.hasGatewayConsent else { throw OpenClawError.notConnected }
        let sessionID = settings.gatewaySessionID
        let address = settings.gatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = settings.gatewayToken
        guard let httpURL = chatCompletionsURL(address: address) else {
            throw OpenClawError.invalidURL
        }

        let apiMessages = buildAPIMessages(from: messages, attachment: attachment)
        let model = settings.chatModelRef

        let body: [String: Any] = [
            "model": model,
            "messages": apiMessages,
            "max_tokens": 1024
        ]

        var request = URLRequest(url: httpURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 60
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        try Task.checkCancellation()
        let (data, response) = try await urlSession.data(for: request)
        guard settings.hasGatewayConsent, settings.gatewaySessionID == sessionID else {
            throw CancellationError()
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw OpenClawError.invalidResponse
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            let errorBody = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw OpenClawError.serverError(
                statusCode: httpResponse.statusCode,
                message: errorBody
            )
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let firstChoice = choices.first,
              let message = firstChoice["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw OpenClawError.parseError
        }

        return content
    }

    // MARK: - WebSocket Delegate

    nonisolated func urlSession(
        _ session: URLSession,
        webSocketTask task: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        #if DEBUG
        print("[MetaClaw] WS delegate: didOpen")
        #endif
        Task { @MainActor in
            // Only handle if this is still the current task
            guard task === self.webSocketTask, task !== self.abandonedHandshakeSocket else {
                print("[MetaClaw] WS delegate: didOpen — stale task, ignoring")
                return
            }
            self.connectContinuation?.resume(returning: true)
            self.connectContinuation = nil
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        webSocketTask task: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        #if DEBUG
        print("[MetaClaw] WS delegate: didClose code=\(closeCode)")
        #endif
        Task { @MainActor in
            guard task === self.webSocketTask, task !== self.abandonedHandshakeSocket else { return }
            self.isListening = false
            self.messageContinuation?.resume(throwing: OpenClawError.disconnected)
            self.messageContinuation = nil
            if self.shouldAutoReconnect {
                self.connectionState = .connecting
                self.scheduleReconnect()
            } else {
                self.connectionState = .disconnected
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        guard let error else { return }
        Task { @MainActor in
            // Ignore callbacks from stale/cancelled tasks
            guard task === self.webSocketTask, task !== self.abandonedHandshakeSocket else {
                print("[MetaClaw] WS delegate: didCompleteWithError — stale task, ignoring")
                return
            }
            self.connectContinuation?.resume(returning: false)
            self.connectContinuation = nil
            self.messageContinuation?.resume(throwing: error)
            self.messageContinuation = nil
            self.isListening = false
            if self.shouldAutoReconnect && self.reconnectTask == nil {
                self.connectionState = .connecting
                self.scheduleReconnect()
            } else if self.reconnectTask == nil {
                self.connectionState = .error("Connection lost")
            }
        }
    }

    // TLS: system default validation. The old accept-any-certificate override
    // was removed — it let an active MITM on any network read the gateway
    // token and all traffic. Remote gateways should use real TLS (e.g.
    // Tailscale Serve). Local cleartext is an explicit opt-in.

    // MARK: - URL Builders

    // Resolve both transports from the same parsed host. Never send a token to
    // a public cleartext endpoint or accept credentials embedded in a URL.
    static func gatewayEndpoint(_ address: String, chat: Bool) -> URL? {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !raw.contains(where: { $0.isWhitespace }) else { return nil }
        let explicit = raw.contains("://")
        guard var parts = URLComponents(string: explicit ? raw : "https://" + raw),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, !raw.contains("\\"),
              let scheme = parts.scheme?.lowercased(),
              ["https", "wss", "http", "ws"].contains(scheme)
        else { return nil }
        let locality = classifyHost(host)
        let plain = explicit ? (scheme == "http" || scheme == "ws") : locality == .loopback
        guard !plain || locality != .remote else { return nil }
        parts.scheme = chat ? (plain ? "http" : "https") : (plain ? "ws" : "wss")
        if chat {
            var path = parts.percentEncodedPath
            if path.hasSuffix("/") { path.removeLast() }
            parts.percentEncodedPath = path + "/v1/chat/completions"
        }
        return parts.url
    }

    // Requiring the final address avoids replaying a private request at a
    // redirect destination, including one on another host.
    nonisolated func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    private func webSocketURL(address: String) -> URL? {
        Self.gatewayEndpoint(address, chat: false)
    }

    private enum Locality { case loopback, lan, remote }

    /// Classify only a parsed host. Reject ambiguous octal, shortened or
    /// suffix-bearing IPv4 spellings from the local cleartext exception.
    private static func classifyHost(_ host: String) -> Locality {
        let h = host.lowercased()
        if h == "localhost" || h == "[::1]" || h == "::1" { return .loopback }
        if h.hasSuffix(".local") { return .lan }
        let parts = h.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { UInt8($0) }
        guard parts.count == 4, octets.count == 4,
              octets.map({ String($0) }).joined(separator: ".") == h else { return .remote }
        if octets[0] == 127 { return .loopback }
        if octets[0] == 10
            || (octets[0] == 192 && octets[1] == 168)
            || (octets[0] == 172 && (16...31).contains(octets[1]))
            || (octets[0] == 169 && octets[1] == 254) { return .lan }
        return .remote
    }

    /// Warn on explicit cleartext even for remote addresses we refuse to dial.
    static func usesCleartextTransport(_ address: String) -> Bool {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return raw.hasPrefix("ws://") || raw.hasPrefix("http://")
            || gatewayEndpoint(raw, chat: false)?.scheme == "ws"
    }

    private func chatCompletionsURL(address: String) -> URL? {
        Self.gatewayEndpoint(address, chat: true)
    }

    // MARK: - WebSocket Receive & Listen

    private static func receiveOne(from socket: URLSessionWebSocketTask) async throws -> String {
        let message = try await socket.receive()
        switch message {
        case .string(let text): return text
        case .data(let data): return String(data: data, encoding: .utf8) ?? ""
        @unknown default: return ""
        }
    }

    private func startListening() {
        if let startListeningForTesting { startListeningForTesting(); return }
        guard !isListening else { return }
        isListening = true
        listenLoop()
    }

    private func listenLoop() {
        guard let ws = webSocketTask, isListening else { return }
        ws.receive { [weak self] result in
            guard let self else { return }
            Task { @MainActor in
                // Endpoint equality cannot distinguish two successive sockets
                // to the same gateway. Late frames/errors belong to the old one.
                guard Self.receiveBelongsToCurrentSocket(ws, current: self.webSocketTask) else { return }
                switch result {
                case .success(let message):
                    // The frame was already in flight when Settings moved the
                    // gateway. Handling it would attribute one gateway's events
                    // — and one gateway's chat response — to the host the user
                    // now names, so the socket is released instead and the loop
                    // is not re-armed.
                    guard self.socketStillTargetsItsEndpoint else {
                        self.releaseRetargetedSocket()
                        return
                    }
                    let text: String
                    switch message {
                    case .string(let s): text = s
                    case .data(let d): text = String(data: d, encoding: .utf8) ?? ""
                    @unknown default: text = ""
                    }

                    if let continuation = self.messageContinuation {
                        self.messageContinuation = nil
                        continuation.resume(returning: text)
                    }

                    self.listenLoop()

                case .failure(let error):
                    self.isListening = false
                    self.messageContinuation?.resume(throwing: error)
                    self.messageContinuation = nil
                    if self.shouldAutoReconnect {
                        self.connectionState = .connecting
                        self.scheduleReconnect()
                    } else {
                        self.connectionState = .error("Connection lost")
                    }
                }
            }
        }
    }

    nonisolated static func receiveBelongsToCurrentSocket(
        _ received: URLSessionWebSocketTask, current: URLSessionWebSocketTask?
    ) -> Bool {
        received === current
    }

    /// Lets go of a socket whose address moved under it.
    ///
    /// The waiter is failed rather than left parked: `waitForChatResponse` is
    /// awaiting a reply from a gateway this app has stopped listening to, and
    /// `.disconnected` is the same error `urlSession(_:webSocketTask:didCloseWith:)`
    /// reports when the socket goes for any other reason.
    @MainActor
    private func releaseRetargetedSocket() {
        isListening = false
        let waiter = messageContinuation
        messageContinuation = nil
        waiter?.resume(throwing: OpenClawError.disconnected)
        disconnect()
    }

    private func waitForChatResponse() async throws -> String {
        return try await withCheckedThrowingContinuation { continuation in
            self.messageContinuation = continuation
        }
    }

    /// Maximum number of recent messages to include in API requests.
    /// Keeps the system prompt + up to this many recent user/assistant messages.
    private static let contextWindowSize = 40

    @MainActor
    func buildAPIMessages(from messages: [ChatMessage], attachment: Attachment) -> [[String: Any]] {
        var photoID: UUID?
        var result: String?
        switch attachment {
        case .none: break
        case let .manualPhoto(id): photoID = id
        case let .voicePhoto(id, grant):
            if settings.voicePhotoGrant == grant { photoID = id }
        case let .actionResult(text, grant):
            if settings.deviceActionGrant == grant { result = text }
        }

        // Photos never come from history. Old sessions, device readings
        // and their local-only summaries are never part of the chat context.
        let history = messages.indices.filter { index in
            let message = messages[index]
            guard message.delivery == nil else { return false }
            if message.role == .user {
                // Older transcripts only had a trailing local cancellation.
                if index + 1 < messages.count, messages[index + 1].isLocalFailure { return false }
            }
            return message.gatewaySessionID == settings.gatewaySessionID
                && (message.role == .user || message.role == .assistant)
        }

        var apiMessages: [[String: Any]] = [
            ["role": "system", "content": settings.fullSystemPrompt]
        ]
        for index in history.suffix(Self.contextWindowSize) {
            let message = messages[index]
            var content: Any = message.content
            if index == messages.indices.last, message.role == .user,
               message.id == photoID, let image = message.imageData {
                content = [
                    ["type": "text", "text": message.content],
                    ["type": "image_url", "image_url": [
                        "url": "data:image/jpeg;base64,\(image.base64EncodedString())"
                    ]]
                ] as [[String: Any]]
            }
            apiMessages.append(["role": message.role.rawValue, "content": content])
        }

        if let result {
            apiMessages.append(["role": "user", "content": "Device action result:\n\(result)"])
        }
        return apiMessages
    }

    /// Races `operation` against a deadline. When the deadline wins,
    /// `onTimeout` runs BEFORE the group is left, and the caller's job there is
    /// to kill the socket: `URLSessionWebSocketTask.receive()` ignores task
    /// cancellation, and a throwing task group awaits its children — so the
    /// handshake's 10s and 15s deadlines bounded nothing, and a socket that
    /// opened but never spoke held `checkConnection()` until URLSession's own
    /// request timeout failed it. Killing the socket is what makes the receive
    /// child return. Static and internal so the shape can be tested without a
    /// socket.
    static func withThrowingTimeout<T: Sendable>(
        seconds: Double,
        onTimeout: () -> Void,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw OpenClawError.timeout
            }
            do {
                guard let result = try await group.next() else {
                    throw OpenClawError.timeout
                }
                group.cancelAll()
                return result
            } catch let error as OpenClawError {
                // The deadline's own throw, and only that: an operation that
                // failed on its own is reported as itself, socket intact.
                if case .timeout = error { onTimeout() }
                throw error
            }
        }
    }
}

// MARK: - Errors

enum OpenClawError: LocalizedError {
    case invalidURL
    case invalidResponse
    case notConnected
    case disconnected
    case timeout
    case serverError(statusCode: Int, message: String)
    case parseError

    var errorDescription: String? {
        switch self {
        case .invalidURL: "Invalid gateway URL. Check settings."
        case .invalidResponse: "Invalid response from server."
        case .notConnected: "Not connected to gateway. Check connection in Settings."
        case .disconnected: "Disconnected from gateway."
        case .timeout: "Request timed out."
        case .serverError(let code, let msg): "Server error (\(code)): \(msg)"
        case .parseError: "Could not parse server response."
        }
    }
}
