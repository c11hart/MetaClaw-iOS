import Foundation
import Testing
@testable import MetaClaw

// MARK: - What the SDK reads out of our own bundle

/// The DAT SDK runs inside this process, so every network-policy decision it
/// makes is made against MetaClaw's Info.plist. These are the two halves of
/// one requirement, and the checker fails the LAN/Wi-Fi link if either is
/// missing — before an `NWBrowser` is ever reached, on mock devices as well as
/// real ones.
///
/// The test bundle is hosted by the app, so `Bundle.main` here is the app
/// bundle whose plist the SDK will read at runtime.
@MainActor
struct GlassesBundleRequirementTests {

    /// DAT 1.1.1 uses the same Bonjour declaration as Meta's CameraAccess
    /// sample. Camera frames travel over Wi-Fi, independently of the BLE link.
    @Test("The app declares the Bonjour service the glasses SDK browses for")
    func bonjourServiceIsDeclaredWithTheSDKsOwnSpelling() {
        let declared = Bundle.main.object(forInfoDictionaryKey: "NSBonjourServices") as? [String]
        #expect(declared != nil, "NSBonjourServices is absent from the app's Info.plist")
        #expect(declared?.contains("_bonjour._tcp") == true,
                "declared services were \(declared ?? [])")
    }

    @Test("The glasses use Bluetooth LE for setup without an External Accessory declaration")
    func bluetoothLESetup() throws {
        let modes = try #require(Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])
        #expect(modes.contains("bluetooth-central"))
        #expect(!modes.contains("external-accessory"))
        let protocols = Bundle.main.object(forInfoDictionaryKey: "UISupportedExternalAccessoryProtocols") as? [String]
        #expect(protocols?.contains("com.meta.ar.wearable") != true)
    }

    @Test("The built app declares a complete Meta callback for the selected mode")
    func thisBuildOwnsItsCallback() throws {
        let callback = try #require(WearablesCallback.current)
        let mode = try #require(Bundle.main.object(forInfoDictionaryKey: "MetaClawRegistrationMode") as? String)
        if mode == "developer" {
            let scheme = try #require(Bundle.main.bundleIdentifier)
            let urlTypes = try #require(Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]])
            let schemes = urlTypes.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
            #expect(schemes.contains(scheme))
            #expect(callback.endpoint == "\(scheme)://")
        } else {
            let host = try #require(Bundle.main.object(forInfoDictionaryKey: "MetaClawUniversalLinkHost") as? String)
            #expect(mode == "production")
            #expect(callback.endpoint == "https://\(host)/wearables")
        }
    }

    private func productionInfo(host: String = "example.org") -> [String: Any] {
        [
            "CFBundleIdentifier": "org.example.MetaClaw",
            "MetaClawRegistrationMode": "production",
            "MetaClawUniversalLinkHost": host,
            "MWDAT": [
                "AppLinkURLScheme": "https://\(host)/wearables",
                "MetaAppID": "1", "ClientToken": "test", "TeamID": "test"
            ]
        ]
    }

    @Test("Production accepts only the configured HTTPS endpoint and one action")
    func universalLinkScope() throws {
        let callback = try #require(WearablesCallback(info: productionInfo()))
        let valid = try #require(URL(string: "https://example.org/wearables?state=ok&metaWearablesAction=registration"))
        #expect(callback.accepts(valid))
        for endpoint in [
            "org.example.MetaClaw://callback", "http://example.org/wearables",
            "https://sub.example.org/wearables", "https://example.org.example.net/wearables",
            "https://user@example.org/wearables", "https://example.org:443/wearables",
            "https://example.org/wearables/", "https://example.org/Wearables",
            "https://example.org/%77earables", "https://example.org/other/../wearables"
        ] {
            let url = try #require(URL(string: endpoint + "?metaWearablesAction=registration"))
            #expect(!callback.accepts(url), "\(endpoint)")
        }
        for query in [
            "state=ok", "metaWearablesAction", "metaWearablesAction=",
            "metaWearablesAction=one&metaWearablesAction=two", "metaWearablesAction=one#fragment"
        ] {
            let url = try #require(URL(string: callback.endpoint + "?" + query))
            #expect(!callback.accepts(url), "\(query)")
        }
    }

    @Test("Invalid production settings never enable a custom-scheme fallback")
    func incompleteRegistrationFailsClosed() throws {
        for host in ["", "localhost", "127.0.0.1", "a..example.org", "example.org/path", "example.org:443", "*.example.org", "user@example.org"] {
            #expect(WearablesCallback(info: productionInfo(host: host)) == nil)
        }
        var info = productionInfo()
        let sdk = try #require(info["MWDAT"] as? [String: String])
        for (key, invalid) in [
            ("ClientToken", ""), ("TeamID", " "), ("MetaAppID", "0"),
            ("AppLinkURLScheme", "org.example.MetaClaw://"),
            ("AppLinkURLScheme", "https://other.example.org/wearables")
        ] {
            var changed = sdk
            changed[key] = invalid
            info["MWDAT"] = changed
            #expect(WearablesCallback(info: info) == nil)
        }
        info["MWDAT"] = sdk
        info["MetaClawRegistrationMode"] = "unknown"
        #expect(WearablesCallback(info: info) == nil)
    }

    @Test("Developer Mode uses only the current bundle's custom scheme")
    func developerModeScope() throws {
        let callback = try #require(WearablesCallback(info: [
            "MetaClawRegistrationMode": "developer",
            "CFBundleIdentifier": "org.example.MetaClaw",
            "MWDAT": ["AppLinkURLScheme": "org.example.MetaClaw://", "MetaAppID": "0"]
        ]))
        let own = try #require(URL(string: "org.example.MetaClaw://callback?metaWearablesAction=registration"))
        let other = try #require(URL(string: "org.example.Other://callback?metaWearablesAction=registration"))
        let web = try #require(URL(string: "https://example.org/wearables?metaWearablesAction=registration"))
        #expect(callback.accepts(own))
        #expect(!callback.accepts(other))
        #expect(!callback.accepts(web))
    }

    @Test("Unrelated deep links never enter the pending SDK callback queue")
    func ignoreUnrelatedURLs() async throws {
        let scheme = try #require(Bundle.main.bundleIdentifier)
        let manager = GlassesConnectionManager()
        for value in [
            "\(scheme)://callback?status=ok",
            "\(scheme)://callback?other=metaWearablesAction",
            "\(scheme).other://callback?metaWearablesAction=registration",
            "https://example.com/?metaWearablesAction=registration"
        ] {
            let url = try #require(URL(string: value))
            await manager.handleURL(url)
        }
        #expect(manager.pendingCallbackCount == 0)
        #expect(manager.lastError == nil)
    }

    /// The partner half. Present on main already, pinned here because the
    /// checker requires BOTH and an empty string counts as absent — so a
    /// well-meaning tidy-up of the usage string would silently take the link
    /// down again with the key still in place.
    @Test("The local-network usage description the same requirement pairs with is non-empty")
    func theLocalNetworkUsageDescriptionIsNonEmpty() {
        let text = Bundle.main.object(
            forInfoDictionaryKey: "NSLocalNetworkUsageDescription") as? String
        #expect(text?.isEmpty == false)
    }
}

// MARK: - The decisions on either side of a hardware round trip

@MainActor
struct GlassesLinkPortTests {

    // MARK: A failed callback must not demote a connected pair

    /// `handleUrl` answers PERMISSION callbacks as well as registration ones:
    /// the user tapped Request Camera Access, backed out of the Meta AI app,
    /// and the callback threw. The Bluetooth link never moved, and `.error`
    /// here hid the camera card, made `sharedSession()` and `startStreaming`
    /// refuse, and took Forget These Glasses off the card — with nothing to
    /// repair it, because every writer of `.connected` fires on change.
    @Test("A failed callback leaves connected glasses connected")
    func aFailedCallbackLeavesConnectedGlassesConnected() {
        let connected = GlassesConnectionState.connected(deviceName: "Ray-Ban Display")
        #expect(GlassesConnectionManager.callbackFailureState(current: connected) == connected)
    }

    /// The suppression is narrow on purpose. In these states the callback
    /// really was the registration, so the failure is the truth — and the card
    /// does offer the button the message names.
    @Test("A failed callback before the glasses are registered still reports the error")
    func aFailedCallbackBeforeConnectingStillReportsTheError() {
        for state in [GlassesConnectionState.disconnected, .registering] {
            #expect(GlassesConnectionManager.callbackFailureState(current: state)
                    == .error("Callback failed"), "\(state)")
        }
    }

    /// `.connected` is not the only thing a permission round trip must not
    /// destroy. `.registered` and `.deviceFound` are the SDK's own statement
    /// that the pairing exists; a camera prompt the user backed out of says
    /// nothing about it, and both are edge-triggered — nothing rewrites them
    /// short of a relaunch.
    @Test("A pairing the SDK has already reported survives a refused callback")
    func aPairingTheSDKHasAlreadyReportedSurvives() {
        for state in [GlassesConnectionState.registered,
                      .deviceFound(deviceName: "Ray-Ban")] {
            #expect(GlassesConnectionManager.callbackFailureState(current: state)
                    == state, "\(state)")
        }
    }

    /// And the banner follows the state, as it must: these cards have no
    /// Request Camera Access control on them, so the connected wording would
    /// name a button the user cannot see — but registration did not fail
    /// either.
    @Test("A surviving pairing is not told its registration failed")
    func aSurvivingPairingIsNotToldItsRegistrationFailed() {
        for state in [GlassesConnectionState.registered,
                      .deviceFound(deviceName: "Ray-Ban")] {
            let outcome = GlassesConnectionManager.callbackFailureState(current: state)
            let banner = GlassesConnectionManager.callbackFailureMessage(state: outcome)
            #expect(!banner.contains("registration"), "\(state)")
            #expect(!banner.contains("Request Camera Access"), "\(state)")
            #expect(banner.contains("still paired"), "\(state)")
        }
    }

    /// The state write and the sentence have to describe one screen, which is
    /// why they are keyed on the same property and the message is read after
    /// the state is decided. Keeping a connected pair connected means
    /// GlassesStatusView shows its connected branch — Forget These Glasses and
    /// nothing else — so "try again from the Glasses tab" named a control that
    /// is not on it.
    @Test("The banner matches the card the user is left looking at")
    func theBannerMatchesTheCardTheUserIsLeftLookingAt() {
        let connected = GlassesConnectionState.connected(deviceName: "Ray-Ban Display")
        let surviving = GlassesConnectionManager.callbackFailureState(current: connected)
        let banner = GlassesConnectionManager.callbackFailureMessage(state: surviving)
        #expect(banner.contains("Request Camera Access"))
        #expect(!banner.contains("registration"))
    }

    /// And the other way round: wherever the state really does become
    /// `.error`, the original registration wording is what the user needs,
    /// because that card does offer Connect to Glasses / Retry Connection.
    @Test("A callback that was the registration still says so")
    func aCallbackThatWasTheRegistrationStillSaysSo() {
        for state in [GlassesConnectionState.disconnected, .registering,
                      .error("Callback failed")] {
            let outcome = GlassesConnectionManager.callbackFailureState(current: state)
            let banner = GlassesConnectionManager.callbackFailureMessage(state: outcome)
            #expect(banner.contains("Could not complete glasses registration"), "\(state)")
        }
    }

    // MARK: A cancelled start-wait is not a hardware failure

    /// `waitForStart` returns a bare `false` for its fifteen-second timeout AND
    /// for its own cancellation — under cancellation every child of its group
    /// finishes at once. Cancellation is the caller going away, which is the
    /// routine case (an answer landing cancels the thinking card mid-turn), so
    /// there is nothing true to say about the glasses.
    @Test("A cancelled start wait blames nobody")
    func aCancelledStartWaitBlamesNobody() {
        #expect(GlassesConnectionManager.startFailureMessage(
            cancelled: true,
            fallback: "The glasses session didn't start.") == nil)
    }

    /// The silence is ONLY for cancellation. A wait that ran out of time on
    /// hardware that never came up must still explain itself, or "the test card
    /// does nothing" has no clue attached again.
    @Test("A timed-out start wait still says something")
    func aTimedOutStartWaitStillSaysSomething() {
        #expect(GlassesConnectionManager.startFailureMessage(
            cancelled: false,
            fallback: "The glasses session didn't start.")
            == "The glasses session didn't start.")
        #expect(GlassesConnectionManager.startFailureMessage(
            cancelled: false,
            fallback: "The glasses session didn't come back.")
            == "The glasses session didn't come back.")
    }

    // MARK: A late link event speaks only for the pair it was installed for

    /// Registration revoked in the Meta AI app, or Forget These Glasses: the
    /// state goes `.disconnected` and the device is let go, so the dying link's
    /// `.disconnected` — already through the hop, past any cancel — can no
    /// longer write `.registered` back over it and strand the user on
    /// "Registered - Searching..." unable to re-pair.
    @Test("A late link event cannot speak for a pair the app has let go of")
    func aLateLinkEventCannotSpeakForAPairTheAppHasLetGoOf() {
        #expect(!GlassesConnectionManager.linkEventStillApplies(
            listener: "pair-A", current: nil))
        // The two-pairs case the same guard covers.
        #expect(!GlassesConnectionManager.linkEventStillApplies(
            listener: "pair-A", current: "pair-B"))
        // And the ordinary event still lands.
        #expect(GlassesConnectionManager.linkEventStillApplies(
            listener: "pair-A", current: "pair-A"))
    }

    // MARK: A listener hop that outlived its stream publishes nothing

    /// `await token?.cancel()` cannot retract a callback the SDK has already
    /// dispatched, so the hop can run after `stopStreaming`'s synchronous tail
    /// — which nil'd `stream` and cleared the raw multi-megabyte JPEG for
    /// exactly this reason.
    @Test("A photo landing after the teardown is not published")
    func aPhotoLandingAfterTheTeardownIsNotPublished() {
        let stream = StubGlassesResource()
        let identity = ObjectIdentifier(stream)
        #expect(!GlassesConnectionManager.hopStillOwnsTheStream(
            current: nil, captured: identity))
        // A restart got there first: the properties belong to ITS stream now.
        let replacement = StubGlassesResource()
        #expect(!GlassesConnectionManager.hopStillOwnsTheStream(
            current: replacement, captured: identity))
        // Identity, not `isStreaming`: the ordinary frame — including one from
        // a legitimately `.paused` stream — still arrives.
        #expect(GlassesConnectionManager.hopStillOwnsTheStream(
            current: stream, captured: identity))
    }

    // MARK: The lifetime watcher goes exactly when its session does

    /// The lens display still held the session, so `stopStreaming`'s idle check
    /// declined to retire it, and the app came back before the display's own
    /// background clear could finish. Nothing re-arms
    /// `observeSessionForLifetime` — it runs only for a freshly created session
    /// — so cancelling here left a live session unwatched for the whole next
    /// foreground run.
    @Test("A session that survives backgrounding keeps its watcher")
    func aSessionThatSurvivesBackgroundingKeepsItsWatcher() {
        let session = StubGlassesResource()
        #expect(!GlassesConnectionManager.watcherDiesWithTheSession(
            installed: session, torndown: session))
    }

    /// And when the session really did go — released, or replaced while the
    /// teardown was suspended — the watcher goes with it.
    @Test("A session that actually went takes its watcher with it")
    func aSessionThatActuallyWentTakesItsWatcherWithIt() {
        let session = StubGlassesResource()
        #expect(GlassesConnectionManager.watcherDiesWithTheSession(
            installed: nil, torndown: session))
        let replacement = StubGlassesResource()
        #expect(GlassesConnectionManager.watcherDiesWithTheSession(
            installed: replacement, torndown: session))
    }

    /// Both nil, which Swift's `!==` calls IDENTICAL — so a predicate written
    /// as `installed !== torndown` alone answers "keep it" for a session that
    /// does not exist. That state is ordinary: the `.starting`/`.paused`
    /// re-entry failure and the fresh-creation failure both retire the session
    /// and nil `deviceSession` WITHOUT cancelling the watcher. Glasses out of
    /// range, a card send times out after fifteen seconds, the user backgrounds
    /// the app — and the watcher went on iterating the retired session's error
    /// and state streams through the background window, writing `lastError`
    /// where nobody could read it.
    @Test("A watcher left over from an earlier give-up is still cancelled")
    func aWatcherLeftOverFromAnEarlierGiveUpIsStillCancelled() {
        #expect(GlassesConnectionManager.watcherDiesWithTheSession(
            installed: nil, torndown: nil))
    }
}

/// Stand-in for the SDK reference types these decisions compare by identity.
/// `DeviceSession` and `MWDATCamera.Stream` are final classes with no public
/// initialiser, and identity is the only thing being asked about.
private final class StubGlassesResource {}
