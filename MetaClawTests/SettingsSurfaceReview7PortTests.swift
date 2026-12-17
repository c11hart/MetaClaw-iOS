import Foundation
import Testing
@testable import MetaClaw

@MainActor
private struct SurfaceKeychainSandbox {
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

/// Configured for gateway A with its token live and saved on A's chip;
/// gateway B is saved too, with its own copy.
@MainActor
private struct SurfaceGatewayFixture {
    let suite = "MetaClawTests.review7port.surface.\(UUID().uuidString)"
    let a = SavedConnection(label: "A", address: "192.168.1.50:18789")
    let b = SavedConnection(label: "B", address: "gateway-b.example.com:18789")
    let defaults: UserDefaults
    let settings: AppSettings
    let sandbox: SurfaceKeychainSandbox

    var keyA: String { "conn-token-\(a.id.uuidString)" }
    var keyB: String { "conn-token-\(b.id.uuidString)" }

    init() {
        // First: the settings below must start from an empty keychain.
        sandbox = SurfaceKeychainSandbox()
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

    /// The Token field as it appears: in step with the stored token.
    func tokenEditor() -> SecretFieldEditor {
        let editor = SecretFieldEditor(\.gatewayToken)
        editor.storedValueChanged(to: settings.gatewayToken)
        return editor
    }

    /// Nothing about A's credential has moved.
    func expectAIntact(_ comment: Comment? = nil) {
        #expect(settings.gatewayToken == "tok-a", comment)
        #expect(AppSettings.keychainOverride?[AppSettings.tokenKey(for: settings.gatewayAddress)] == "tok-a", comment)
        #expect(AppSettings.keychainOverride?[keyA] == "tok-a", comment)
        #expect(AppSettings.keychainOverride?[keyB] == "tok-b", comment)
    }
}

// MARK: - The Settings hub

@MainActor
struct SettingsHubNavigationTests {

    @Test func categoriesAreUniqueAndCoverSettingsCards() {
        #expect(SettingsCategory.allCases.map(\.rawValue) == ["connections", "voice", "assistant", "about"])
        #expect(Set(SettingsCategory.allCases.map(\.title)).count == SettingsCategory.allCases.count)
        #expect(SettingsCategory.allCases.allSatisfy { !$0.subtitle.isEmpty && !$0.systemImage.isEmpty })
        #expect(SettingsCategory.allCases.allSatisfy { $0.id == $0.rawValue })
    }

    @Test func anEmptySearchShowsEveryCategoryInHubOrder() {
        #expect(SettingsCategory.matching("") == SettingsCategory.allCases)
        #expect(SettingsCategory.matching(" \n\t ") == SettingsCategory.allCases)
    }

    /// Every control in Settings is reachable from the words a user would
    /// type for it.
    @Test func everyControlIsDiscoverable() {
        let searches: [(String, SettingsCategory)] = [
            ("address", .connections), ("token", .connections), ("bearer", .connections),
            ("model", .connections), ("saved connections", .connections), ("check connection", .connections),
            ("ElevenLabs key", .voice), ("voice ID", .voice), ("preview voice", .voice),
            ("hands-free", .voice), ("hands free", .voice), ("wake word", .voice),
            ("AirPods", .voice), ("microphone", .voice),
            ("bot name", .assistant), ("personality", .assistant), ("system prompt", .assistant),
            ("wake word", .assistant), ("version", .about),
            ("AI sharing", .connections), ("Privacy Policy", .about),
            ("Terms of Use", .about), ("support", .about),
            ("photos", .assistant), ("camera", .assistant), ("privacy", .assistant), ("device actions", .assistant)
        ]
        for (query, category) in searches {
            #expect(SettingsCategory.matching(query).contains(category), "No search route for “\(query)”")
        }
    }

    /// An index of words: nothing typed into a field can be found by
    /// searching for it.
    @Test func aSecretValueIsNeverSearchable() {
        #expect(SettingsCategory.matching("fake-private-bearer-58bdc34").isEmpty)
        #expect(SettingsCategory.matching("xi-0123456789abcdef").isEmpty)
    }

    @Test func searchIsCaseInsensitiveAndRequiresEveryTerm() {
        #expect(SettingsCategory.matching("  ELEVENLABS   voice ") == [.voice])
        #expect(SettingsCategory.matching("ElevenLabs version").isEmpty)
    }

    @Test func unavailableFeaturesAreExcludedFromSearch() {
        for term in ["export", "diagnostics", "history", "readiness",
                     "report", "developer", "debug", "realtime", "live", "thinking",
                     "offline", "workspace", "calendar", "erase", "mint", "crowd"] {
            #expect(SettingsCategory.matching(term).isEmpty, "“\(term)” found a page")
        }
    }
}

// MARK: - Secure fields edit a draft

@MainActor
struct SecretFieldDraftTests {

    @Test func aDraftCannotFollowAnAddressEditToAnotherGateway() {
        let f = SurfaceGatewayFixture()
        defer { f.close() }
        let editor = f.tokenEditor()
        editor.observeGateway(in: f.settings)
        editor.text = "draft-for-a"
        f.settings.gatewayAddress = f.b.address
        #expect(editor.commit(to: f.settings) == .unchanged)
        #expect(editor.text.isEmpty)
        #expect(f.settings.gatewayToken.isEmpty)
        #expect(AppSettings.keychainOverride?[f.keyB] == "tok-b")
    }

    @Test func aStrayBackspaceInAPopulatedTokenFieldErasesNothing() {
        let f = SurfaceGatewayFixture()
        defer { f.close() }
        let editor = f.tokenEditor()
        #expect(editor.text == "tok-a")

        // iOS empties a secure field on the first edit after it regains focus:
        // one Backspace is the whole field. Bound to `gatewayToken`, this one
        // keystroke deleted the stored bearer.
        editor.text = ""
        f.expectAIntact("a keystroke is not a commit")

        // Leaving the field asks rather than erasing.
        #expect(editor.commit(to: f.settings) == .awaitingRemovalConfirmation)
        #expect(editor.isConfirmingRemoval)
        f.expectAIntact("an emptied field asks before it erases")

        editor.cancelRemoval(in: f.settings)
        #expect(!editor.isConfirmingRemoval)
        #expect(editor.text == "tok-a", "Keep puts the token back in the field")
        f.expectAIntact()
    }

    @Test func leavingTheScreenWithAnEmptiedFieldKeepsTheToken() {
        let f = SurfaceGatewayFixture()
        defer { f.close() }
        let editor = f.tokenEditor()
        editor.text = ""
        // A question already asked is withdrawn too — the editor outlives the
        // field, and the dialog must not reappear about a gone edit.
        #expect(editor.commit(to: f.settings) == .awaitingRemovalConfirmation)
        #expect(editor.commit(to: f.settings, askBeforeRemoving: false) == .unchanged)
        #expect(!editor.isConfirmingRemoval)
        #expect(editor.text == "tok-a")
        f.expectAIntact()
    }

    @Test func aTypedTokenIsStoredOnCommitAndNotBefore() {
        let f = SurfaceGatewayFixture()
        defer { f.close() }
        let editor = f.tokenEditor()
        // Select-all, then paste: the field passes through "" on the way.
        editor.text = ""
        editor.text = "tok-a-rotated"
        f.expectAIntact("typing writes nothing")

        #expect(editor.commit(to: f.settings) == .replaced)
        #expect(f.settings.gatewayToken == "tok-a-rotated")
        #expect(AppSettings.keychainOverride?[AppSettings.tokenKey(for: f.settings.gatewayAddress)] == "tok-a-rotated")
        #expect(!editor.isEdited)
        #expect(!editor.isConfirmingRemoval)
    }

    @Test func aConfirmedRemovalErasesTheStoredToken() {
        let f = SurfaceGatewayFixture()
        defer { f.close() }
        let editor = f.tokenEditor()
        editor.text = ""
        #expect(editor.commit(to: f.settings) == .awaitingRemovalConfirmation)
        editor.confirmRemoval(in: f.settings)

        #expect(!editor.isConfirmingRemoval)
        #expect(editor.text.isEmpty)
        #expect(f.settings.gatewayToken.isEmpty)
        #expect(AppSettings.keychainOverride?[AppSettings.tokenKey(for: f.settings.gatewayAddress)] == nil)
    }

    @Test func focusingAndLeavingAnUneditedFieldIsNotAnEdit() {
        let f = SurfaceGatewayFixture()
        defer { f.close() }
        let editor = f.tokenEditor()
        #expect(editor.commit(to: f.settings) == .unchanged)
        #expect(editor.commit(to: f.settings, askBeforeRemoving: false) == .unchanged)
        f.expectAIntact()
    }

    @Test func anUneditedFieldFollowsTheStoredSecretAndAnEditInProgressDoesNot() {
        let editor = SecretFieldEditor(\.gatewayToken)
        editor.storedValueChanged(to: "one")
        #expect(editor.text == "one")
        editor.storedValueChanged(to: "two")
        #expect(editor.text == "two", "a chip switch shows the new gateway's token")
        editor.text = "typed"
        editor.storedValueChanged(to: "three")
        #expect(editor.text == "typed", "an edit in progress is the user's")
        #expect(editor.isEdited)
    }

    /// What a chip tap does before it switches: a pasted token is filed
    /// under the gateway being left, exactly as it was when every keystroke
    /// landed; an emptied field reverts rather than erasing.
    @Test func aChipTapFilesATypedTokenAndRevertsAnEmptiedField() {
        let f = SurfaceGatewayFixture()
        defer { f.close() }
        let editor = f.tokenEditor()
        editor.text = "tok-a-rotated"
        #expect(editor.commit(to: f.settings, askBeforeRemoving: false) == .replaced)
        f.settings.loadConnection(f.b)
        #expect(AppSettings.keychainOverride?[f.keyA] == "tok-a-rotated", "the outgoing token is filed under A")
        #expect(f.settings.gatewayToken == "tok-b")
        editor.storedValueChanged(to: f.settings.gatewayToken)
        #expect(editor.text == "tok-b", "the field follows the switch")

        editor.text = ""
        #expect(editor.commit(to: f.settings, askBeforeRemoving: false) == .unchanged)
        #expect(!editor.isConfirmingRemoval, "a chip tap has no moment to ask")
        #expect(f.settings.gatewayToken == "tok-b")
        #expect(AppSettings.keychainOverride?[AppSettings.tokenKey(for: f.settings.gatewayAddress)] == "tok-b")
    }

    @Test func theElevenLabsKeyAsksBeforeErasingToo() {
        let sandbox = SurfaceKeychainSandbox()
        defer { sandbox.restore() }
        let suite = "MetaClawTests.review7port.surface.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(store: defaults)
        settings.elevenLabsAPIKey = "xi-key"

        let editor = SecretFieldEditor(\.elevenLabsAPIKey)
        editor.storedValueChanged(to: settings.elevenLabsAPIKey)
        editor.text = ""
        #expect(editor.commit(to: settings) == .awaitingRemovalConfirmation)
        #expect(AppSettings.keychainOverride?["elevenLabsAPIKey"] == "xi-key")
        editor.cancelRemoval(in: settings)
        #expect(settings.elevenLabsAPIKey == "xi-key")

        // Leaving the screen with a typed replacement saves it.
        editor.text = "xi-new"
        #expect(editor.commit(to: settings, askBeforeRemoving: false) == .replaced)
        #expect(AppSettings.keychainOverride?["elevenLabsAPIKey"] == "xi-new")
        withExtendedLifetime(settings) {}
    }
}

// MARK: - Start opens the gateway link

@MainActor
struct OnboardingFinishTests {

    private func scratch() -> (AppSettings, UserDefaults, String) {
        let name = "MetaClawTests.review7port.onboarding.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        return (AppSettings(store: store), store, name)
    }

    @Test func startDialsAConfiguredGatewayThatNothingHasConnected() throws {
        // A different test may have saved another account at this address.
        let sandbox = SurfaceKeychainSandbox()
        defer { sandbox.restore() }
        // The user has approved sharing, but there is no live socket yet.
        let (settings, store, name) = scratch()
        defer { store.removePersistentDomain(forName: name) }
        settings.gatewayAddress = "192.168.1.50:18789"
        let scope = try #require(settings.sharingScope)
        try #require(settings.approveSharing(for: scope))
        var dials = 0
        OnboardingView.finish(settings, gatewayConnected: false) { dials += 1 }
        #expect(settings.hasCompletedOnboarding)
        #expect(dials == 1)
    }

    @Test func startNeverDialsWithoutAnAddress() {
        let (settings, store, name) = scratch()
        defer { store.removePersistentDomain(forName: name) }
        for address in ["", "   ", "\n"] {
            settings.hasCompletedOnboarding = false
            settings.gatewayAddress = address
            var dials = 0
            OnboardingView.finish(settings, gatewayConnected: false) { dials += 1 }
            #expect(settings.hasCompletedOnboarding, "onboarding still finishes with no gateway")
            #expect(dials == 0, "dialled \(address.debugDescription)")
        }
    }

    @Test func startLeavesALiveLinkAlone() throws {
        // A different test may have saved another account at this address.
        let sandbox = SurfaceKeychainSandbox()
        defer { sandbox.restore() }
        // Test Connection already connected: a second dial would open with
        // disconnect() and tear the fresh socket down.
        let (settings, store, name) = scratch()
        defer { store.removePersistentDomain(forName: name) }
        settings.gatewayAddress = "https://gateway.example.com"
        let scope = try #require(settings.sharingScope)
        try #require(settings.approveSharing(for: scope))
        var dials = 0
        OnboardingView.finish(settings, gatewayConnected: true) { dials += 1 }
        #expect(settings.hasCompletedOnboarding)
        #expect(dials == 0)
    }
}

// MARK: - An address edit releases the socket

@MainActor
struct AddressEditReleaseTests {

    private func makeService(state: OpenClawConnectionState) -> (OpenClawService, UserDefaults, String) {
        let name = "MetaClawTests.review7port.release.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        let settings = AppSettings(store: store)
        settings.gatewayAddress = "192.168.1.50:18789"
        let service = OpenClawService(settings: settings)
        service.connectionState = state
        // What `onChange` sees: the field already holds the new address.
        settings.gatewayAddress = "gateway-b.example.com:18789"
        return (service, store, name)
    }

    @Test func retargetingALiveLinkReleasesIt() {
        let (service, store, name) = makeService(state: .connected)
        defer { store.removePersistentDomain(forName: name) }
        #expect(SettingsView.addressEditReleasesSocket(
            service, from: "192.168.1.50:18789", to: "gateway-b.example.com:18789"))
    }

    /// Typing before or during a check has no socket to release, and an
    /// attempt in flight already fails itself when the address moves.
    @Test func withNoLiveLinkAnEditReleasesNothing() {
        for state in [OpenClawConnectionState.disconnected, .connecting, .error("Connection lost")] {
            let (service, store, name) = makeService(state: state)
            defer { store.removePersistentDomain(forName: name) }
            #expect(!SettingsView.addressEditReleasesSocket(
                service, from: "192.168.1.50:18789", to: "gateway-b.example.com:18789"), "\(state)")
        }
    }

    @Test func aPastesStraySpacingIsNotANewGateway() {
        let (service, store, name) = makeService(state: .connected)
        defer { store.removePersistentDomain(forName: name) }
        #expect(!SettingsView.addressEditReleasesSocket(
            service, from: "192.168.1.50:18789", to: " 192.168.1.50:18789 "))
    }
}
