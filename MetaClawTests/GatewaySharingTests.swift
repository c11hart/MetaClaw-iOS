import Foundation
import Testing
@testable import MetaClaw

@MainActor
struct GatewaySharingTests {
    private let suite = "MetaClawTests.sharing.\(UUID().uuidString)"
    private var store: UserDefaults { UserDefaults(suiteName: suite)! }

    @Test func legacyVoicePreferenceCannotShareTextAndWithdrawalSurvivesRelaunch() async throws {
        defer { store.removePersistentDomain(forName: suite) }
        store.set(true, forKey: "useElevenLabs")
        let settings = AppSettings(store: store)
        #expect(!settings.useElevenLabs)
        do {
            try await ElevenLabsService(settings: settings).speak("Test preview")
            Issue.record("Voice preview attempted without sharing permission")
        } catch ElevenLabsError.sharingNotApproved {
            // Refused even before checking credentials.
        }
        settings.useElevenLabs = true
        let approvedAt = try #require(settings.elevenLabsApprovedAt)
        let restored = AppSettings(store: store)
        #expect(restored.elevenLabsApprovedAt == approvedAt)
        #expect(!restored.hasGatewayConsent)
        store.set(0, forKey: "elevenLabsConsentVersion")
        #expect(!AppSettings(store: store).useElevenLabs)
        restored.useElevenLabs = false
        #expect(store.object(forKey: "elevenLabsApprovedAt") == nil)
        #expect(!AppSettings(store: store).useElevenLabs)
    }

    @Test func legacyAndVersionMismatchedSettingsCannotGrantPermission() throws {
        defer { store.removePersistentDomain(forName: suite) }
        store.set("https://gateway.example", forKey: "gatewayAddress")
        store.set(true, forKey: "hasCompletedOnboarding")
        store.set(true, forKey: "deviceActionsEnabled")
        store.set(UUID().uuidString, forKey: "gatewaySessionID")
        let settings = AppSettings(store: store)
        #expect(!settings.hasGatewayConsent)
        #expect(settings.sharingNeedsReview)
        let reviewed = try #require(settings.sharingScope)
        let obsolete = AppSettings.SharingReceipt(scope: reviewed, version: 0, approvedAt: Date())
        store.set(try JSONEncoder().encode(obsolete), forKey: "gatewaySharingReceipt")
        #expect(!AppSettings(store: store).hasGatewayConsent)
        store.set(Data([0, 1]), forKey: "gatewaySharingReceipt")
        #expect(!AppSettings(store: store).hasGatewayConsent)
    }

    @Test func receiptSurvivesRelaunchButDoesNotAuthorizeAnotherSession() throws {
        defer { store.removePersistentDomain(forName: suite) }
        let settings = AppSettings(store: store)
        #expect(settings.sharingScope == nil)
        settings.gatewayAddress = "https://\(UUID()).example"
        settings.gatewayToken = "synthetic-test-only"
        let reviewed = try #require(settings.sharingScope)
        try #require(settings.approveSharing(for: reviewed))
        let restored = AppSettings(store: store)
        defer { restored.gatewayToken = "" }
        let receipt = try #require(restored.sharingReceipt)
        #expect(receipt.version == AppSettings.sharingVersion)
        #expect(receipt.scope.id == settings.gatewaySessionID)
        #expect(receipt.scope.id != reviewed.id)
        #expect(restored.hasGatewayConsent)
        #expect(!restored.approveSharing(for: reviewed))
        restored.deviceActionsEnabled = true
        restored.voicePhotosEnabled = true
        restored.revokeSharing()
        #expect(!restored.hasGatewayConsent)
        #expect(restored.sharingReceipt == nil)
        #expect(!restored.deviceActionsEnabled)
        #expect(!restored.voicePhotosEnabled)
        #expect(!AppSettings(store: store).hasGatewayConsent)
        #expect(!restored.approveSharing(for: receipt.scope))
    }

    @Test func changingAddressBearerOrModelRequiresFreshReview() throws {
        defer { store.removePersistentDomain(forName: suite) }
        let settings = AppSettings(store: store)
        settings.gatewayAddress = "https://\(UUID()).example"
        for edit in 0...2 {
            let reviewed = try #require(settings.sharingScope)
            try #require(settings.approveSharing(for: reviewed))
            let previous = try #require(settings.sharingScope)
            switch edit {
            case 0: settings.gatewayToken = "new-account"
            case 1: settings.modelName = "different-agent"
            default: settings.gatewayAddress = "https://another.example"
            }
            #expect(!settings.hasGatewayConsent)
            #expect(!settings.approveSharing(for: previous))
            #expect(!AppSettings(store: store).hasGatewayConsent)
        }
    }

    @Test func skippingSharingDoesNotDialAndBothTransportEntryPointsRefuse() async {
        defer { store.removePersistentDomain(forName: suite) }
        let settings = AppSettings(store: store)
        settings.gatewayAddress = "https://gateway.example"
        OnboardingView.finish(settings, gatewayConnected: false) {
            Issue.record("A configured gateway is not a sharing grant")
        }
        #expect(settings.hasCompletedOnboarding)
        let gateway = OpenClawService(settings: settings)
        defer { gateway.disconnect() }
        gateway.openSocketForTesting = { _ in
            Issue.record("Must not open a WebSocket without approval")
            return false
        }
        await gateway.checkConnection()
        #expect(gateway.connectionState == .error(AppSettings.reviewSharingNotice))
        do {
            _ = try await gateway.sendMessage(messages: [], attachment: .none)
            Issue.record("HTTP chat ran without permission")
        } catch OpenClawError.notConnected {
            // Refused before creating the request.
        } catch {
            Issue.record("Unexpected refusal")
        }
    }

    @Test func withdrawalDuringAChallengeFencesTheHandshakeEvenAfterNewApproval() async throws {
        defer { store.removePersistentDomain(forName: suite) }
        let settings = AppSettings(store: store)
        settings.gatewayAddress = "https://\(UUID()).example"
        let first = try #require(settings.sharingScope)
        try #require(settings.approveSharing(for: first))
        let gateway = OpenClawService(settings: settings)
        defer { gateway.disconnect() }
        gateway.openSocketForTesting = { _ in true }
        gateway.sendHandshakeForTesting = { _, _ in
            Issue.record("The old socket attempted to send credentials under new approval")
        }
        gateway.receiveHandshakeForTesting = { _ in
            settings.revokeSharing()
            let next = try #require(settings.sharingScope)
            try #require(settings.approveSharing(for: next))
            return #"{"event":"connect.challenge","payload":{"nonce":"test-nonce"}}"#
        }
        await gateway.checkConnection()
        #expect(!gateway.isConnected)
    }
}
