import CryptoKit
import Foundation
import Testing
@testable import MetaClaw

@MainActor
struct GatewayCredentialTests {
    private let suite = "MetaClawTests.credentials.\(UUID())"
    private var store: UserDefaults { UserDefaults(suiteName: suite)! }

    private func approvedSettings() throws -> AppSettings {
        let settings = AppSettings(store: store)
        settings.gatewayAddress = "https://\(UUID()).example"
        settings.gatewayToken = "account-a"
        let scope = try #require(settings.sharingScope)
        try #require(settings.approveSharing(for: scope))
        settings.voicePhotosEnabled = true
        settings.deviceActionsEnabled = true
        return settings
    }

    private func cleanup(_ key: String) {
        AppSettings.keychainRefusals.remove(key)
        AppSettings.keychainReadRefusals.remove(key)
        AppSettings.keychainRefusals.remove("approval." + key)
        AppSettings.keychainOverride?[key] = nil
        AppSettings.keychainOverride?["approval." + key] = nil
        store.removePersistentDomain(forName: suite)
    }

    private func expectIsolated(_ settings: AppSettings, from old: UUID) {
        #expect(!settings.hasGatewayConsent)
        #expect(settings.sharingReceipt == nil)
        #expect(!settings.deviceActionsEnabled)
        #expect(!settings.voicePhotosEnabled)
        #expect(settings.gatewaySessionID != old)
        let chat = OpenClawService(settings: settings)
        let row = ChatMessage(role: .user, content: "old question", gatewaySessionID: old)
        #expect(chat.buildAPIMessages(from: [row], attachment: .none).count == 1)
    }

    @Test(arguments: ["account-b", ""])
    func failedEditCannotGrantTheOldAccountAccessAfterRestart(draft: String) throws {
        let settings = try approvedSettings()
        let old = settings.gatewaySessionID
        let key = AppSettings.tokenKey(for: settings.gatewayAddress)
        defer { cleanup(key) }
        AppSettings.keychainRefusals.insert(key)
        settings.gatewayToken = draft
        let failed = try #require(settings.sharingScope)
        #expect(settings.gatewayStorageIssue == (draft.isEmpty ? .deletion : .unsaved))
        #expect(!settings.approveSharing(for: failed))
        #expect(AppSettings.keychainOverride?[key] == "account-a")
        #expect(store.object(forKey: "gatewayToken") == nil)
        #expect(store.object(forKey: "gatewaySharingReceipt") == nil)
        expectIsolated(settings, from: old)

        AppSettings.keychainRefusals.remove(key)
        let restarted = AppSettings(store: store)
        expectIsolated(restarted, from: old)
        #expect(restarted.gatewaySessionID != failed.id)
        #expect(restarted.gatewayToken.isEmpty)
        let blocked = try #require(restarted.sharingScope)
        #expect(!restarted.approveSharing(for: blocked))
        if draft.isEmpty {
            restarted.retryGatewayStorage()
            #expect(AppSettings.keychainOverride?[key] == nil)
        } else {
            #expect(restarted.gatewayStorageIssue == .reenter)
            restarted.gatewayToken = draft
        }
        #expect(restarted.gatewayStorageIssue == nil)
        #expect(!restarted.approveSharing(for: blocked))
        let new = try #require(restarted.sharingScope)
        try #require(restarted.approveSharing(for: new))
        let restored = AppSettings(store: store)
        #expect(restored.gatewayToken == draft)
        #expect(restored.hasGatewayConsent)
        #expect(restored.gatewaySessionID != failed.id)
        #expect(!restored.voicePhotosEnabled && !restored.deviceActionsEnabled)
    }

    @Test func failedShortcutReadOrWriteStopsSwitchAndKeepsTheCurrentToken() throws {
        let settings = try approvedSettings()
        let address = settings.gatewayAddress
        let key = AppSettings.tokenKey(for: address)
        defer { cleanup(key) }
        settings.saveCurrentConnection()
        let old = try #require(settings.savedConnections.first)
        let other = SavedConnection(label: "Other", address: "https://\(UUID()).example")
        let source = "conn-token-\(old.id.uuidString)"
        let target = "conn-token-\(other.id.uuidString)"
        defer {
            AppSettings.keychainReadRefusals.remove(target)
            AppSettings.keychainRefusals.remove(source)
            AppSettings.keychainOverride?[source] = nil
            AppSettings.keychainOverride?[target] = nil
        }
        AppSettings.keychainOverride?[target] = "other"
        AppSettings.keychainReadRefusals.insert(target)
        #expect(!settings.loadConnection(other))
        #expect(settings.savedConnectionNotice != nil)
        #expect(settings.gatewayAddress == address)
        #expect(settings.gatewayToken == "account-a")
        AppSettings.keychainReadRefusals.remove(target)
        settings.gatewayToken = "updated"
        AppSettings.keychainRefusals.insert(source)
        settings.saveCurrentConnection()
        #expect(settings.savedConnectionNotice != nil)
        #expect(!settings.loadConnection(other))
        #expect(settings.gatewayAddress == address)
        #expect(settings.gatewayToken == "updated")
        #expect(AppSettings.keychainOverride?[key] == "updated")
        AppSettings.keychainRefusals.remove(source)
        settings.saveCurrentConnection()
        #expect(settings.savedConnectionNotice == nil)
        #expect(AppSettings.keychainOverride?[source] == "updated")
    }

    @Test func refusedRemovalCannotDisappearByEditingAnAddressOrRemovingAChip() throws {
        let settings = try approvedSettings()
        let address = settings.gatewayAddress
        let key = AppSettings.tokenKey(for: address)
        defer { cleanup(key) }
        settings.saveCurrentConnection()
        let saved = try #require(settings.savedConnections.first)
        let copy = "conn-token-\(saved.id.uuidString)"
        defer {
            AppSettings.keychainRefusals.remove(copy)
            AppSettings.keychainOverride?[copy] = nil
        }
        AppSettings.keychainRefusals.insert(copy)
        #expect(!settings.removeConnection(saved))
        #expect(settings.savedConnections == [saved])
        AppSettings.keychainRefusals.remove(copy)
        #expect(settings.removeConnection(saved))
        #expect(AppSettings.keychainOverride?[copy] == nil)

        AppSettings.keychainRefusals.insert(key)
        settings.gatewayAddress = "https://\(UUID()).example"
        #expect(settings.gatewayStorageIssue == nil)
        settings.gatewayAddress = address
        #expect(settings.gatewayStorageIssue == .deletion)
        let restored = AppSettings(store: store)
        #expect(restored.gatewayStorageIssue == .deletion)
        #expect(restored.gatewayToken.isEmpty)
        #expect(!restored.hasGatewayConsent)
        AppSettings.keychainRefusals.remove(key)
        restored.retryGatewayStorage()
        #expect(AppSettings.keychainOverride?[key] == nil)
    }

    @Test func lockedLaunchRefusesApprovalUntilReadAndFreshReview() throws {
        let settings = try approvedSettings()
        let key = AppSettings.tokenKey(for: settings.gatewayAddress)
        defer { cleanup(key) }
        AppSettings.keychainReadRefusals.insert(key)
        let locked = AppSettings(store: store)
        let scope = try #require(locked.sharingScope)
        expectIsolated(locked, from: settings.gatewaySessionID)
        #expect(locked.gatewayStorageIssue == .unreadable)
        #expect(!locked.approveSharing(for: scope))
        locked.retryGatewayStorage()
        #expect(locked.gatewayStorageIssue == .unreadable)
        AppSettings.keychainReadRefusals.remove(key)
        locked.retryGatewayStorage()
        #expect(locked.gatewayToken == "account-a")
        #expect(!locked.approveSharing(for: scope))
        expectIsolated(locked, from: settings.gatewaySessionID)
        let reviewed = try #require(locked.sharingScope)
        try #require(locked.approveSharing(for: reviewed))
        #expect(AppSettings(store: store).hasGatewayConsent)
    }

    @Test func refusedApprovalBindingCannotRestoreASessionAndRetryRequiresReview() throws {
        let settings = try approvedSettings()
        let key = AppSettings.tokenKey(for: settings.gatewayAddress)
        defer { cleanup(key) }
        AppSettings.keychainRefusals.insert(key)
        settings.gatewayToken = "account-b"
        AppSettings.keychainRefusals.remove(key)
        settings.retryGatewayStorage()
        #expect(AppSettings.keychainOverride?[key] == "account-b")
        AppSettings.keychainRefusals.insert("approval." + key)
        let reviewed = try #require(settings.sharingScope)
        #expect(!settings.approveSharing(for: reviewed))
        #expect(settings.gatewayStorageIssue == .approval)
        #expect(!AppSettings(store: store).hasGatewayConsent)
        AppSettings.keychainRefusals.remove("approval." + key)
        #expect(!settings.approveSharing(for: reviewed))
        let fresh = try #require(settings.sharingScope)
        #expect(settings.approveSharing(for: fresh))
        #expect(AppSettings(store: store).hasGatewayConsent)
    }

    @Test(arguments: ["account-b", ""])
    func missingOrReplacedKeychainValueInvalidatesAnOtherwiseIntactReceipt(other: String) throws {
        let settings = try approvedSettings()
        let key = AppSettings.tokenKey(for: settings.gatewayAddress)
        defer { cleanup(key) }
        AppSettings.keychainOverride?[key] = other.isEmpty ? nil : other
        expectIsolated(AppSettings(store: store), from: settings.gatewaySessionID)
        #expect(store.object(forKey: "gatewaySharingReceipt") == nil)
    }
}

@MainActor
struct GatewayPairingIdentityTests {
    private let suite = "MetaClawTests.pairing.\(UUID())"

    private func makeGateway() throws -> OpenClawService {
        let settings = AppSettings(store: UserDefaults(suiteName: suite)!)
        settings.gatewayAddress = address
        settings.gatewayToken = "synthetic"
        let scope = try #require(settings.sharingScope)
        try #require(settings.approveSharing(for: scope))
        let gateway = OpenClawService(settings: settings)
        gateway.signingKeyAccount = suite
        gateway.openSocketForTesting = { _ in true }
        gateway.startListeningForTesting = {}
        return gateway
    }

    private var address: String { "wss://\(suite).example" }
    private var pairingKey: String { OpenClawService.deviceTokenKey(for: address) }

    private func cleanup(_ gateway: OpenClawService) {
        gateway.disconnect()
        for key in [suite, "legacy." + suite, pairingKey] {
            KeychainHelper.testStorage?[key] = nil
            KeychainHelper.readRefusals.remove(key)
            KeychainHelper.writeRefusals.remove(key)
        }
        let tokenKey = AppSettings.tokenKey(for: address)
        AppSettings.keychainOverride?[tokenKey] = nil
        AppSettings.keychainOverride?["approval." + tokenKey] = nil
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    private func handshake(_ gateway: OpenClawService, response: String? = nil) async -> [String: Any]? {
        var frame: [String: Any]?
        var challenge = true
        gateway.receiveHandshakeForTesting = { _ in
            if challenge {
                challenge = false
                return #"{"event":"connect.challenge","payload":{"nonce":"test"}}"#
            }
            guard let response else { throw URLError(.networkConnectionLost) }
            return response
        }
        gateway.sendHandshakeForTesting = { _, message in
            let json = try JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any]
            frame = json?["params"] as? [String: Any]
        }
        await gateway.checkConnection()
        return frame
    }

    @Test(arguments: ["locked", "locked-legacy", "malformed", "refused-insert", "locked-pairing"])
    func unavailableCredentialsNeverSendAConnectFrame(scenario: String) async throws {
        let gateway = try makeGateway()
        defer { cleanup(gateway) }
        let saved = Curve25519.Signing.PrivateKey().rawRepresentation
        switch scenario {
        case "locked":
            KeychainHelper.testStorage?[suite] = saved
            KeychainHelper.readRefusals.insert(suite)
        case "locked-legacy":
            KeychainHelper.testStorage?["legacy." + suite] = saved
            KeychainHelper.readRefusals.insert("legacy." + suite)
        case "malformed":
            KeychainHelper.testStorage?[suite] = Data([0, 1, 2])
        case "refused-insert":
            KeychainHelper.writeRefusals.insert(suite)
        default:
            KeychainHelper.testStorage?[suite] = saved
            KeychainHelper.readRefusals.insert(pairingKey)
        }
        let before = KeychainHelper.testStorage?[suite]
        let frame = await handshake(gateway, response: #"{"ok":true}"#)
        #expect(frame == nil)
        #expect(!gateway.isConnected)
        #expect(KeychainHelper.testStorage?[suite] == before)
        if case .error(let reason) = gateway.connectionState {
            #expect(reason.lowercased().contains("pairing"))
        } else { Issue.record("Pairing should have stopped with a storage error") }
    }

    @Test func signingIdentitySurvivesNetworkLossTokenRotationAndRepairing() async throws {
        let gateway = try makeGateway()
        defer { cleanup(gateway) }
        let success = #"{"ok":true,"payload":{"auth":{"deviceToken":"first"}}}"#
        let initial = await handshake(gateway, response: success)
        let device = try #require(initial?["device"] as? [String: Any])
        let id = try #require(device["id"] as? String)
        let signedAt = try #require(device["signedAt"] as? Int)
        let pub = try #require(device["publicKey"] as? String)
        let signature = try #require(device["signature"] as? String)
        let keyData = try #require(KeychainHelper.testStorage?[suite])
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: keyData)
        let publicKey = key.publicKey.rawRepresentation
        #expect(publicKey.base64EncodedString() == pub)
        #expect(SHA256.hash(data: publicKey).map { String(format: "%02x", $0) }.joined() == id)
        let payload = "v2|\(id)|openclaw-ios|node|node||\(signedAt)|synthetic|test"
        let bytes = try #require(Data(base64Encoded: signature))
        #expect(key.publicKey.isValidSignature(bytes, for: Data(payload.utf8)))
        #expect(gateway.isConnected)
        let lost = await handshake(gateway)
        #expect(!gateway.isConnected)
        #expect((lost?["auth"] as? [String: Any])?["deviceToken"] as? String == "first")
        #expect(try gateway.deviceToken(for: address) == "first")
        let rotated = #"{"ok":true,"payload":{"auth":{"deviceToken":"second"}}}"#
        KeychainHelper.writeRefusals.insert(pairingKey)
        _ = await handshake(gateway, response: rotated)
        #expect(!gateway.isConnected)
        #expect(try gateway.deviceToken(for: address) == "first")
        KeychainHelper.writeRefusals.remove(pairingKey)
        _ = await handshake(gateway, response: rotated)
        #expect(try gateway.deviceToken(for: address) == "second")
        let revoked = #"{"ok":false,"error":{"code":"NOT_PAIRED"}}"#
        _ = await handshake(gateway, response: revoked)
        #expect(try gateway.deviceToken(for: address) == nil)
        let paired = await handshake(gateway, response: success)
        #expect(gateway.isConnected)
        #expect((paired?["auth"] as? [String: Any])?["deviceToken"] == nil)
        #expect((paired?["device"] as? [String: Any])?["id"] as? String == id)
        #expect(KeychainHelper.testStorage?[suite] == keyData)
    }
}
