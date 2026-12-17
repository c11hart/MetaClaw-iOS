//
//  MainLeftoverStateTests.swift
//  MetaClawTests
//
//  Three defects with one shape: state from an earlier moment outliving the
//  moment it described, and being used as if it were current.
//
//  - A plaintext secret an old install kept in defaults. `init` keeps it when
//    the Keychain refuses the migration, so the next launch can try again.
//    But nothing deleted it once a later write DID reach the Keychain, so that
//    next launch migrated it over the newer token, or brought back one the
//    user had cleared.
//  - A route-change observer. `configureAudioSession` assigned a fresh one
//    over the last, and a block observer stays registered until removed, so
//    each extra configure doubled every route-change reaction.
//  - A glasses photo. Both voice paths attached whatever the mailbox held, so
//    a photo taken on the Glasses tab minutes earlier illustrated the next
//    thing said.
//

import AVFoundation
import Foundation
import Testing
@testable import MetaClaw

// MARK: - The plaintext copy of a migrated secret

@MainActor
struct LegacySecretCopyTests {

    /// An old install's defaults, with both secrets still in plaintext, and a
    /// Keychain that refuses to take them: the launch that keeps the copies
    /// for next time.
    private func refusedMigration() -> (UserDefaults, AppSettings) {
        let store = UserDefaults(suiteName: "MetaClawTests.legacyCopy.\(UUID().uuidString)")!
        store.set("old-token", forKey: "gatewayToken")
        store.set("old-key", forKey: "elevenLabsAPIKey")
        AppSettings.keychainOverride = [:]
        AppSettings.keychainRefusals = ["gatewayToken", "elevenLabsAPIKey"]
        let settings = AppSettings(store: store)
        return (store, settings)
    }

    @Test func aRefusedMigrationKeepsTheCopyForTheNextLaunch() {
        let saved = AppSettings.keychainOverride
        defer { AppSettings.keychainRefusals = []; AppSettings.keychainOverride = saved }
        let (store, settings) = refusedMigration()

        #expect(settings.gatewayToken == "old-token")
        #expect(store.string(forKey: "gatewayToken") == "old-token")
        #expect(store.string(forKey: "elevenLabsAPIKey") == "old-key")
    }

    /// The bug: the new token reached the Keychain, the old copy stayed in
    /// defaults, and the next launch migrated the old one over it.
    @Test func aNewerTokenSurvivesTheNextLaunch() {
        let saved = AppSettings.keychainOverride
        defer { AppSettings.keychainRefusals = []; AppSettings.keychainOverride = saved }
        let (store, settings) = refusedMigration()

        AppSettings.keychainRefusals = []
        settings.gatewayToken = "new-token"
        settings.elevenLabsAPIKey = "new-key"

        #expect(store.string(forKey: "gatewayToken") == nil)
        #expect(store.string(forKey: "elevenLabsAPIKey") == nil)
        let relaunched = AppSettings(store: store)
        #expect(relaunched.gatewayToken == "new-token")
        #expect(relaunched.elevenLabsAPIKey == "new-key")
        withExtendedLifetime(settings) {}
    }

    /// The same hole from the other side: a token the user cleared came back.
    @Test func aClearedTokenStaysClearedAcrossTheNextLaunch() {
        let saved = AppSettings.keychainOverride
        defer { AppSettings.keychainRefusals = []; AppSettings.keychainOverride = saved }
        let (store, settings) = refusedMigration()

        AppSettings.keychainRefusals = []
        settings.gatewayToken = ""
        settings.elevenLabsAPIKey = ""

        #expect(store.string(forKey: "gatewayToken") == nil)
        #expect(store.string(forKey: "elevenLabsAPIKey") == nil)
        let relaunched = AppSettings(store: store)
        #expect(relaunched.gatewayToken.isEmpty)
        #expect(relaunched.elevenLabsAPIKey.isEmpty)
        withExtendedLifetime(settings) {}
    }

    /// The constraint on the fix: a write the Keychain also refused changes
    /// nothing that is stored, so the copy is still the last value that was,
    /// and it stays for the next launch to migrate.
    @Test func aRefusedWriteKeepsTheCopy() {
        let saved = AppSettings.keychainOverride
        defer { AppSettings.keychainRefusals = []; AppSettings.keychainOverride = saved }
        let (store, settings) = refusedMigration()

        settings.gatewayToken = "new-token"
        settings.elevenLabsAPIKey = "new-key"

        #expect(store.string(forKey: "gatewayToken") == "old-token")
        #expect(store.string(forKey: "elevenLabsAPIKey") == "old-key")
        withExtendedLifetime(settings) {}
    }
}

// MARK: - One route-change observer

@MainActor
struct RouteChangeObserverTests {

    /// Posted with a reason the observer ignores, so nothing reaches for the
    /// real audio session.
    private func postRouteChange(to center: NotificationCenter) {
        center.post(
            name: AVAudioSession.routeChangeNotification, object: nil,
            userInfo: [AVAudioSessionRouteChangeReasonKey:
                        AVAudioSession.RouteChangeReason.categoryChange.rawValue])
    }

    @Test func configuringAgainDoesNotDoubleTheObserver() async {
        let center = NotificationCenter()
        let router = AudioRoutingManager(notificationCenter: center)
        router.installRouteChangeObserver()
        router.installRouteChangeObserver()
        router.installRouteChangeObserver()

        postRouteChange(to: center)
        await waitUntil { router.routeChangeNotificationsReceived >= 1 }
        // Room for a leaked second observer to deliver too, if there were one.
        try? await Task.sleep(for: .milliseconds(100))

        #expect(router.routeChangeNotificationsReceived == 1)
    }

    @Test func anInstalledObserverHearsEveryRouteChange() async {
        let center = NotificationCenter()
        let router = AudioRoutingManager(notificationCenter: center)
        router.installRouteChangeObserver()

        postRouteChange(to: center)
        postRouteChange(to: center)
        await waitUntil { router.routeChangeNotificationsReceived >= 2 }

        #expect(router.routeChangeNotificationsReceived == 2)
    }
}

// MARK: - A voice turn's own photo

@MainActor
struct VoiceTurnPhotoTests {

    private static let stale = Data([0xFF, 0xD8, 0x01])
    private static let fresh = Data([0xFF, 0xD8, 0x02])

    /// A manager on real services that reach nothing: no gateway address, so
    /// the turn fails before the network, and a transcript and settings no
    /// other test can see.
    private func makeManager(
        allowPhotos: Bool = true, settings supplied: AppSettings? = nil
    ) -> (ConversationManager, SpeechRecognitionService, GlassesConnectionManager) {
        let settings = supplied ?? AppSettings(store: UserDefaults(suiteName: "MetaClawTests.voicePhoto.\(UUID().uuidString)")!)
        if allowPhotos { settings.voicePhotosEnabled = true }
        let speech = SpeechRecognitionService()
        let glasses = GlassesConnectionManager()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MetaClawTests.voicePhoto.\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let manager = ConversationManager(
            openClawService: OpenClawService(settings: settings),
            speechService: speech,
            ttsService: TextToSpeechService(),
            glassesManager: glasses,
            displayService: GlassesDisplayService(glasses: glasses),
            deviceActions: DeviceActionsService(),
            settings: settings,
            historyURL: dir.appendingPathComponent("conversation.json")
        )
        return (manager, speech, glasses)
    }

    /// One hands-free turn that asks `question`, then a loop parked at the
    /// wake word until the test stops it.
    private func runOneHandsFreeTurn(
        _ manager: ConversationManager, _ speech: SpeechRecognitionService, asking question: String
    ) async {
        let wakes = Tally()
        manager.wakeListenForTesting = { _ in
            wakes.value += 1
            if wakes.value == 1 {
                speech.listeningMode = .wakeWordDetected
                return
            }
            try await Task.sleep(for: .seconds(3_600))
        }
        manager.commandListenForTesting = { question }
        manager.startHandsFreeConversation()
        await waitUntil { wakes.value >= 2 }
        manager.stopHandsFreeConversation()
    }

    @Test func neitherVoicePathOpensTheCameraByDefault() async {
        let (manager, speech, _) = makeManager(allowPhotos: false)
        let requests = Tally()
        manager.capturePhotoForTesting = {
            requests.value += 1
            return Self.fresh
        }
        await runOneHandsFreeTurn(manager, speech, asking: "first question")

        let captures = Tally()
        manager.commandListenForTesting = {
            captures.value += 1
            return captures.value == 1 ? "second question" : ""
        }
        manager.startVoiceConversation()
        await waitUntil { !manager.isConversationActive }
        manager.stopVoiceConversation()

        let asked = manager.messages.filter { $0.role == .user }
        #expect(asked.count == 2)
        #expect(asked.allSatisfy { $0.imageData == nil })
        #expect(requests.value == 0)
    }

    @Test func restoringPhotoConsentDoesNotReviveACaptureInProgress() async throws {
        let suite = "MetaClawTests.voicePhoto.grant.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let settings = AppSettings(store: store)
        let (manager, speech, glasses) = makeManager(settings: settings)
        glasses.latestPhotoData = Self.stale
        let requests = Tally()
        manager.capturePhotoForTesting = {
            requests.value += 1
            settings.voicePhotosEnabled = false
            settings.voicePhotosEnabled = true
            return Self.fresh
        }

        await runOneHandsFreeTurn(manager, speech, asking: "what is this")

        let asked = try #require(manager.messages.last { $0.role == .user })
        #expect(requests.value == 1)
        #expect(asked.imageData == nil)
        #expect(glasses.latestPhotoData == Self.stale)
    }

    /// Before: hands-free attached the mailbox's photo whenever it held one.
    @Test func aHandsFreeTurnDoesNotCarryALeftoverPhoto() async {
        let (manager, speech, glasses) = makeManager()
        glasses.latestPhotoData = Self.stale

        await runOneHandsFreeTurn(manager, speech, asking: "what is this")

        let asked = manager.messages.last { $0.role == .user }
        #expect(asked?.content.localizedCaseInsensitiveContains("what is this") == true)
        #expect(asked?.imageData == nil)
    }

    @Test func aHandsFreeTurnCarriesItsOwnPhoto() async {
        let (manager, speech, glasses) = makeManager()
        glasses.latestPhotoData = Self.stale
        manager.capturePhotoForTesting = { Self.fresh }

        await runOneHandsFreeTurn(manager, speech, asking: "what is this")

        let asked = manager.messages.last { $0.role == .user }
        #expect(asked?.imageData == Self.fresh)
    }

    /// Before: the mic loop never fired the shutter at all, and attached
    /// whatever the mailbox held.
    @Test func aMicTurnDoesNotCarryALeftoverPhoto() async {
        let (manager, _, glasses) = makeManager()
        glasses.latestPhotoData = Self.stale
        let captures = Tally()
        manager.commandListenForTesting = {
            captures.value += 1
            // Then silence, which ends the loop.
            return captures.value == 1 ? "what is this" : ""
        }

        manager.startVoiceConversation()
        await waitUntil { !manager.isConversationActive }
        manager.stopVoiceConversation()

        let asked = manager.messages.last { $0.role == .user }
        #expect(asked?.content == "what is this")
        #expect(asked?.imageData == nil)
    }

    @Test func aMicTurnCarriesItsOwnPhoto() async {
        let (manager, _, glasses) = makeManager()
        glasses.latestPhotoData = Self.stale
        manager.capturePhotoForTesting = { Self.fresh }
        let captures = Tally()
        manager.commandListenForTesting = {
            captures.value += 1
            return captures.value == 1 ? "what is this" : ""
        }

        manager.startVoiceConversation()
        await waitUntil { !manager.isConversationActive }
        manager.stopVoiceConversation()

        let asked = manager.messages.last { $0.role == .user }
        #expect(asked?.imageData == Self.fresh)
    }
}

// MARK: - Helpers

/// A count a stand-in closure can write from inside the loop's task without
/// capturing a mutable local.
@MainActor
private final class Tally {
    var value = 0
}

/// Polls `condition` until it holds or `timeout` passes. Bounded, so a
/// regression fails its expectations rather than hanging the suite.
@MainActor
private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while !condition(), clock.now < deadline {
        try? await Task.sleep(for: .milliseconds(20))
    }
}
