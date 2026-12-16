import Foundation
import Testing
@testable import MetaClaw

@MainActor
private struct SettingsReview7Sandbox {
    let previousKeychain: [String: String]?
    let previousRefusals: Set<String>

    init() {
        previousKeychain = AppSettings.keychainOverride
        previousRefusals = AppSettings.keychainRefusals
        AppSettings.keychainOverride = [:]
        AppSettings.keychainRefusals = []
    }

    func restore() {
        AppSettings.keychainOverride = previousKeychain
        AppSettings.keychainRefusals = previousRefusals
    }
}

/// Configured for gateway A, whose chip was saved by an earlier successful
/// test; gateway B is saved too. A's token is live, and each chip holds its
/// own copy.
@MainActor
private struct SettingsReview7ChipFixture {
    let suite = "MetaClawTests.review7port.settings.\(UUID().uuidString)"
    let a = SavedConnection(label: "A", address: "192.168.1.50:18789")
    let b = SavedConnection(label: "B", address: "gateway-b.example.com:18789")
    let defaults: UserDefaults
    let settings: AppSettings
    let sandbox: SettingsReview7Sandbox

    var keyA: String { "conn-token-\(a.id.uuidString)" }
    var keyB: String { "conn-token-\(b.id.uuidString)" }

    init() {
        // First: the settings below must start from an empty keychain.
        sandbox = SettingsReview7Sandbox()
        defaults = UserDefaults(suiteName: suite)!
        settings = AppSettings(store: defaults)
        settings.savedConnections = [a, b]
        settings.gatewayAddress = a.address
        settings.gatewayToken = "tok-a"
        AppSettings.keychainOverride?[keyA] = "tok-a"
        AppSettings.keychainOverride?[keyB] = "tok-b"
    }

    func close() {
        defaults.removePersistentDomain(forName: suite)
        sandbox.restore()
    }
}

// MARK: - The checkmarked chip keeps the live token

@MainActor
struct Review7PortActiveChipTests {

    @Test func tappingTheCheckmarkedChipKeepsATokenJustPasted() {
        // A's token rotated at the gateway and pasted in, then the checkmarked
        // chip tapped to reconnect. The chip used to put its old copy back.
        let f = SettingsReview7ChipFixture()
        defer { f.close() }
        f.settings.gatewayToken = "tok-a-rotated"

        f.settings.loadConnection(f.a)
        #expect(f.settings.gatewayToken == "tok-a-rotated")
        #expect(AppSettings.keychainOverride?[AppSettings.tokenKey(for: f.settings.gatewayAddress)] == "tok-a-rotated")
        #expect(f.settings.gatewayAddress == f.a.address)
        // Nothing has accepted it yet, so it does not replace the chip's copy.
        #expect(AppSettings.keychainOverride?[f.keyA] == "tok-a")
        #expect(AppSettings.keychainOverride?[f.keyB] == "tok-b")
    }

    @Test func aChipWithNoSavedCopyNoLongerDeletesTheLiveBearer() {
        // Saved before a token was entered, or its copy was never written:
        // the tap assigned "" and the didSet erased the only bearer.
        let f = SettingsReview7ChipFixture()
        defer { f.close() }
        AppSettings.keychainOverride?[f.keyA] = nil

        f.settings.loadConnection(f.a)
        #expect(f.settings.gatewayToken == "tok-a")
        #expect(AppSettings.keychainOverride?[AppSettings.tokenKey(for: f.settings.gatewayAddress)] == "tok-a")
        #expect(AppSettings(store: f.defaults).gatewayToken == "tok-a",
                "the next launch still has it")
    }

    @Test func aPaddedAddressFieldStillNamesTheCheckmarkedChip() {
        // Compared trimmed, as the outgoing-token filing always compared it;
        // the tap normalises the field to the chip's address.
        let f = SettingsReview7ChipFixture()
        defer { f.close() }
        f.settings.gatewayAddress = "  \(f.a.address) "
        f.settings.gatewayToken = "tok-a-rotated"

        f.settings.loadConnection(f.a)
        #expect(f.settings.gatewayToken == "tok-a-rotated")
        #expect(f.settings.gatewayAddress == f.a.address)
    }

    @Test func anEmptyFieldStillLoadsTheChipsCopy() {
        // Nothing live to keep: the chip is how the token comes back.
        let f = SettingsReview7ChipFixture()
        defer { f.close() }
        f.settings.gatewayToken = ""
        #expect(!f.settings.chipTapNeedsTokenChoice(f.a))

        f.settings.loadConnection(f.a)
        #expect(f.settings.gatewayToken == "tok-a")
        #expect(AppSettings.keychainOverride?[AppSettings.tokenKey(for: f.settings.gatewayAddress)] == "tok-a")
    }

    @Test func tappingAnotherChipStillSwitchesAndFilesTheOutgoingToken() {
        let f = SettingsReview7ChipFixture()
        defer { f.close() }
        f.settings.gatewayToken = "tok-a-rotated"

        f.settings.loadConnection(f.b)
        #expect(f.settings.gatewayAddress == f.b.address)
        #expect(f.settings.gatewayToken == "tok-b")
        #expect(AppSettings.keychainOverride?[f.keyA] == "tok-a-rotated", "filed on the way out")

        f.settings.loadConnection(f.a)
        #expect(f.settings.gatewayAddress == f.a.address)
        #expect(f.settings.gatewayToken == "tok-a-rotated")
    }
}

// MARK: - The tap asks when the answer is not known

@MainActor
struct Review7PortChipTokenChoiceTests {

    @Test func aDifferentCopyBehindTheCheckmarkedChipIsARealQuestion() {
        let f = SettingsReview7ChipFixture()
        defer { f.close() }
        f.settings.gatewayToken = "tok-a-typo"
        #expect(f.settings.chipTapNeedsTokenChoice(f.a))
        #expect(!f.settings.chipTapNeedsTokenChoice(f.b), "another chip is an ordinary switch")
    }

    @Test func noQuestionWhereTheAnswerIsAlreadyKnown() {
        let f = SettingsReview7ChipFixture()
        defer { f.close() }
        // The copy equals the live token: either answer is the same token.
        #expect(!f.settings.chipTapNeedsTokenChoice(f.a))

        // No copy: there is nothing to restore.
        f.settings.gatewayToken = "tok-a-rotated"
        AppSettings.keychainOverride?[f.keyA] = nil
        #expect(!f.settings.chipTapNeedsTokenChoice(f.a))
    }

    @Test func useTheSavedTokenIsTheChipsUndo() {
        let f = SettingsReview7ChipFixture()
        defer { f.close() }
        f.settings.gatewayToken = "tok-a-typo"

        f.settings.loadConnection(f.a, unboundTokenChoice: .useSaved)
        #expect(f.settings.gatewayToken == "tok-a")
        #expect(AppSettings.keychainOverride?[AppSettings.tokenKey(for: f.settings.gatewayAddress)] == "tok-a")
        #expect(f.settings.gatewayAddress == f.a.address)
        // The typo is dropped, not filed under any chip.
        #expect(AppSettings.keychainOverride?[f.keyA] == "tok-a")
        #expect(AppSettings.keychainOverride?[f.keyB] == "tok-b")
    }

    @Test func keepTheTypedTokenLeavesTheSavedCopyAlone() {
        let f = SettingsReview7ChipFixture()
        defer { f.close() }
        f.settings.gatewayToken = "tok-a-rotated"
        #expect(f.settings.chipTapNeedsTokenChoice(f.a))

        f.settings.loadConnection(f.a, unboundTokenChoice: .keepTyped)
        #expect(f.settings.gatewayToken == "tok-a-rotated")
        #expect(AppSettings.keychainOverride?[AppSettings.tokenKey(for: f.settings.gatewayAddress)] == "tok-a-rotated")
        #expect(AppSettings.keychainOverride?[f.keyA] == "tok-a")
    }

    @Test func editingTheAddressDropsThePreviousGatewaysTokenBeforeAnyChipTap() {
        let f = SettingsReview7ChipFixture()
        defer { f.close() }
        f.settings.gatewayToken = "tok-typed-at-a"
        f.settings.gatewayAddress = f.b.address
        #expect(f.settings.gatewayToken.isEmpty)
        #expect(AppSettings(store: f.defaults).gatewayToken.isEmpty)
        #expect(!f.settings.chipTapNeedsTokenChoice(f.b))
        #expect(!f.settings.chipTapNeedsTokenChoice(f.a))

        f.settings.loadConnection(f.b, unboundTokenChoice: .useSaved)
        #expect(f.settings.gatewayToken == "tok-b")
        #expect(AppSettings.keychainOverride?[AppSettings.tokenKey(for: f.settings.gatewayAddress)] == "tok-b")
        #expect(AppSettings.keychainOverride?[f.keyA] == "tok-a")
        #expect(AppSettings.keychainOverride?[f.keyB] == "tok-b")
    }

    @Test func useTheSavedTokenWithNoCopyStillKeepsTheLiveBearer() {
        // The answer only means something when there is a copy to restore; it
        // can never be the way "" reaches the live token.
        let f = SettingsReview7ChipFixture()
        defer { f.close() }
        AppSettings.keychainOverride?[f.keyA] = nil

        f.settings.loadConnection(f.a, unboundTokenChoice: .useSaved)
        #expect(f.settings.gatewayToken == "tok-a")
        #expect(AppSettings.keychainOverride?[AppSettings.tokenKey(for: f.settings.gatewayAddress)] == "tok-a")
    }
}

// MARK: - A successful test refreshes the saved copy

@MainActor
struct Review7PortSavedCopyRefreshTests {

    @Test func aSuccessfulTestAtASavedGatewayRefreshesItsCopy() {
        let f = SettingsReview7ChipFixture()
        defer { f.close() }
        f.settings.gatewayToken = "tok-a-rotated"

        // What Settings and onboarding call once Test Connection reads Connected.
        f.settings.saveCurrentConnection()
        #expect(f.settings.savedConnections.map(\.id) == [f.a.id, f.b.id], "still one chip per gateway")
        #expect(AppSettings.keychainOverride?[f.keyA] == "tok-a-rotated")
        #expect(AppSettings.keychainOverride?[f.keyB] == "tok-b")
        #expect(!f.settings.chipTapNeedsTokenChoice(f.a),
                "the token the test just proved is not questioned")
    }

    @Test func aTokenlessSuccessDoesNotEraseTheCopy() {
        let f = SettingsReview7ChipFixture()
        defer { f.close() }
        f.settings.gatewayToken = ""

        f.settings.saveCurrentConnection()
        #expect(AppSettings.keychainOverride?[f.keyA] == "tok-a")
        #expect(f.settings.savedConnections.count == 2)
    }

    @Test func aPaddedFieldRefreshesTheChipItNamesAndKeepsItsLabel() {
        let f = SettingsReview7ChipFixture()
        defer { f.close() }
        f.settings.gatewayAddress = " \(f.a.address)  "
        f.settings.gatewayToken = "tok-a-rotated"

        f.settings.saveCurrentConnection(label: "Renamed")
        #expect(f.settings.savedConnections.map(\.label) == ["A", "B"])
        #expect(AppSettings.keychainOverride?[f.keyA] == "tok-a-rotated")
    }
}

// MARK: - The model ref is sent trimmed

@MainActor
struct Review7PortChatModelRefTests {

    private func withScratchSettings(_ body: (AppSettings, UserDefaults) -> Void) {
        let name = "MetaClawTests.review7port.model.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        defer { store.removePersistentDomain(forName: name) }
        body(AppSettings(store: store), store)
    }

    @Test func aPaddedRefIsSentTrimmed() {
        withScratchSettings { settings, store in
            settings.modelName = "  openclaw/my-agent \n"
            #expect(settings.chatModelRef == "openclaw/my-agent")
            // The field keeps what was typed; only what is sent is cleaned.
            #expect(settings.modelName == "  openclaw/my-agent \n")
            #expect(store.string(forKey: "modelName") == "  openclaw/my-agent \n")
        }
    }

    @Test func aBlankFieldMeansTheDefault() {
        withScratchSettings { settings, _ in
            for typed in ["", "   ", "\n", " \t "] {
                settings.modelName = typed
                #expect(settings.chatModelRef == "openclaw", "'\(typed)'")
            }
        }
    }

    @Test func aRefTypedCleanlyIsSentAsTyped() {
        withScratchSettings { settings, _ in
            settings.modelName = "openclaw/research"
            #expect(settings.chatModelRef == "openclaw/research")
            settings.modelName = "openclaw"
            #expect(settings.chatModelRef == "openclaw")
        }
    }
}
