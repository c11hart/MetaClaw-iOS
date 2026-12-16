import Foundation
import Testing
@testable import MetaClaw

@MainActor
struct MainSecretPersistenceTests {
    @Test func refusedLegacyMigrationPreservesPlaintextForRetryAndStoredSecrets() {
        AppSettings.keychainOverride = ["gatewayToken": "old-token", "elevenLabsAPIKey": "old-key"]
        AppSettings.keychainRefusals = ["gatewayToken", "elevenLabsAPIKey"]
        defer { AppSettings.keychainRefusals = []; AppSettings.keychainOverride = [:] }
        let store = UserDefaults(suiteName: "MetaClawTests.legacyMain.\(UUID().uuidString)")!
        store.set("new-token", forKey: "gatewayToken")
        store.set("new-key", forKey: "elevenLabsAPIKey")
        let settings = AppSettings(store: store)
        #expect(settings.gatewayToken == "new-token")
        #expect(settings.elevenLabsAPIKey == "new-key")
        #expect(store.string(forKey: "gatewayToken") == "new-token")
        #expect(store.string(forKey: "elevenLabsAPIKey") == "new-key")
        #expect(AppSettings.keychainOverride?["gatewayToken"] == "old-token")
        #expect(AppSettings.keychainOverride?["elevenLabsAPIKey"] == "old-key")
        AppSettings.keychainRefusals = []
        let reloaded = AppSettings(store: store)
        #expect(reloaded.gatewayToken == "new-token")
        #expect(AppSettings.keychainOverride?["gatewayToken"] == "new-token")
        #expect(AppSettings.keychainOverride?["elevenLabsAPIKey"] == "new-key")
        #expect(store.string(forKey: "gatewayToken") == nil)
        #expect(store.string(forKey: "elevenLabsAPIKey") == nil)
    }

    @Test func refusedReplacementKeepsTheLastPersistedValue() {
        AppSettings.keychainOverride = ["gatewayToken": "old-token"]
        AppSettings.keychainRefusals = ["gatewayToken"]
        defer { AppSettings.keychainRefusals = []; AppSettings.keychainOverride = [:] }
        let settings = AppSettings(store: UserDefaults(suiteName: "MetaClawTests.refusedMain.\(UUID().uuidString)")!)
        settings.gatewayToken = "new-token"
        #expect(settings.gatewayToken == "new-token")
        #expect(AppSettings.keychainOverride?["gatewayToken"] == "old-token")
    }
}

struct MainSocketIdentityTests {
    @Test func aReplacedSocketToTheSameEndpointCannotDeliverIntoTheNewConnection() {
        let url = URL(string: "wss://gateway.example/socket")!
        let old = URLSession.shared.webSocketTask(with: url)
        let current = URLSession.shared.webSocketTask(with: url)
        #expect(!OpenClawService.receiveBelongsToCurrentSocket(old, current: current))
        #expect(OpenClawService.receiveBelongsToCurrentSocket(current, current: current))
        #expect(!OpenClawService.receiveBelongsToCurrentSocket(old, current: nil))
    }
}
