import Foundation
import UIKit
import MWDATCore
import MWDATCamera

/// The callback declared in MWDAT must agree with this build's registration
/// mode. An incomplete production configuration cannot fall back to a scheme.
nonisolated struct WearablesCallback: Sendable {
    static let current = WearablesCallback(info: Bundle.main.infoDictionary ?? [:])

    let endpoint: String
    private let developerScheme: String?

    init?(info: [String: Any]) {
        guard let sdk = info["MWDAT"] as? [String: Any],
              let callback = sdk["AppLinkURLScheme"] as? String,
              let appID = sdk["MetaAppID"] as? String,
              let bundleID = info["CFBundleIdentifier"] as? String, !bundleID.isEmpty
        else { return nil }
        let host = info["MetaClawUniversalLinkHost"] as? String ?? ""
        let clientToken = sdk["ClientToken"] as? String ?? ""
        switch info["MetaClawRegistrationMode"] as? String {
        case "developer":
            guard appID == "0", clientToken.isEmpty, host.isEmpty,
                  callback == "\(bundleID)://" else { return nil }
            developerScheme = bundleID
        case "production":
            guard let team = sdk["TeamID"] as? String,
                  !team.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !clientToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  appID.range(of: #"\A[1-9][0-9]*\z"#, options: .regularExpression) != nil,
                  Self.validHost(host),
                  callback == "https://\(host)/wearables" else { return nil }
            developerScheme = nil
        default:
            return nil
        }
        endpoint = callback
    }

    /// Require a bare lowercase DNS name. Do not let a port, user, path,
    /// wildcard, or query parameter in a build setting change the endpoint.
    private static func validHost(_ host: String) -> Bool {
        let dns = #"\A(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}\z"#
        return host.utf8.count <= 253 && host.range(of: dns, options: .regularExpression) != nil
    }

    func accepts(_ url: URL) -> Bool {
        guard url.baseURL == nil,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.fragment == nil, parts.user == nil, parts.password == nil, parts.port == nil,
              let actions = parts.queryItems?.filter({ $0.name == "metaWearablesAction" }),
              actions.count == 1, let action = actions[0].value,
              !action.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return false }
        if let developerScheme {
            return parts.scheme?.caseInsensitiveCompare(developerScheme) == .orderedSame
        }
        // Match the complete HTTPS endpoint up to the query delimiter. Comparing
        // before decoding also rejects path aliases such as /%77earables.
        return url.absoluteString.hasPrefix(endpoint + "?")
    }
}

@Observable
final class GlassesConnectionManager {
    var connectionState: GlassesConnectionState = .disconnected
    var currentDeviceId: DeviceIdentifier?
    var currentDeviceName: String = ""
    var isStreaming: Bool = false
    var latestFrame: UIImage?
    /// Raw JPEG bytes of the most recent capture, held only until the view has
    /// decoded them. Full-size glasses stills run to several megabytes, so this
    /// is cleared alongside `latestFrame` whenever the stream stands down —
    /// otherwise one capture stayed resident for the life of the process.
    var latestPhotoData: Data?
    var lastError: String?

    /// Result of the last camera permission check, `nil` until one has run.
    ///
    /// The permission button used to be a no-op from the user's side: granting
    /// (or having already granted) access changed nothing on screen, so the only
    /// visible outcome was a failure. The view reads this to report success and
    /// to stop offering a stream that cannot start.
    private(set) var cameraPermissionGranted: Bool?

    /// Whether these glasses have a lens display at all.
    ///
    /// Straight from the SDK's own answer, never inferred from a model name.
    /// False is the common case — plain glasses — and everything display-shaped
    /// in the app has to stay silent when it is.
    private(set) var supportsDisplay: Bool = false

    /// Whether `supportsDisplay` was actually ANSWERED, as opposed to being
    /// false because nobody has asked yet.
    ///
    /// The distinction matters: `supportsDisplay` starts false and is only
    /// written once a device resolves out of the devices stream, so "no lens on
    /// this hardware" and "we have not looked yet" are the same value. Only the
    /// first is a settled answer.
    private(set) var displaySupportKnown: Bool = false

    /// One device session owns both the camera and the lens. Either feature
    /// can run on its own, so the session lives until both have detached.
    private var deviceSession: DeviceSession?
    private var stream: MWDATCamera.Stream?
    /// The camera owns the stream and is what we stop. Held separately
    /// because `stream` is still what the frame and state publishers hang off.
    private var camera: MWDATCamera.Camera?
    private var registrationTask: Task<Void, Never>?
    private var devicesTask: Task<Void, Never>?
    /// Watches the shared session for the whole time it lives, so a session the
    /// GLASSES end is noticed rather than discovered by the next failed card.
    private var sessionWatchTask: Task<Void, Never>?
    private var linkStateToken: (any AnyListenerToken)?
    private var stateListenerToken: (any AnyListenerToken)?
    private var frameListenerToken: (any AnyListenerToken)?
    private var photoListenerToken: (any AnyListenerToken)?
    private var errorListenerToken: (any AnyListenerToken)?

    // MARK: - SDK Configuration

    /// True once `Wearables.configure()` has succeeded at least once.
    ///
    /// `Wearables.shared` is not an Optional and does not throw: it traps
    /// ("Call `configure()` before attempting to access Wearables!") if the SDK
    /// was never configured, which is exactly the state a phone without the
    /// Meta AI app installed is left in. Every call that reaches that getter
    /// has to be gated on this flag, or the first tap terminates the app.
    private(set) var sdkReady = false

    /// Which foreground run we are in.
    ///
    /// Backgrounding starts teardown work that suspends — clearing the lens is a
    /// device round-trip, and cancelling listener tokens is asynchronous.
    /// Returning to the app quickly lets `configure()` and a fresh session run
    /// BEFORE that teardown resumes, at which point it would stop the session
    /// and capabilities that had just been built. Every deferred teardown
    /// captures this and stands down if it no longer matches.
    private(set) var lifecycleEpoch = 0

    /// True between `cleanup()` (background) and `configure()` (foreground).
    ///
    /// Gates session creation. Work still finishing inside iOS's background
    /// execution window could otherwise re-create the device session seconds
    /// after the background handler tore it down, leaving a live Bluetooth
    /// session running with nobody left to release it.
    private var isShutDown = false

    /// Callback URLs that arrived before the SDK was ready, replayed by
    /// `configure()`. A cold launch straight from a Meta AI callback can
    /// deliver the URL before the scene's setup task has run.
    private var pendingCallbackURLs: [URL] = []
    var pendingCallbackCount: Int { pendingCallbackURLs.count }

    /// Gate for anything that reaches `Wearables.shared`.
    ///
    /// The remedy is the same wherever it is hit — get Meta's software running,
    /// then re-initialise — so the message is too.
    private func sdkIsReady() -> Bool {
        if sdkReady { return true }
        lastError = "Meta's glasses software isn't running. Install or open the Meta AI app, then tap Retry Setup on the Glasses tab."
        return false
    }

    func configure() {
        // Foregrounding. Re-open the gate `cleanup()` closed, and move to a new
        // epoch so any teardown still in flight from the last background knows
        // it is no longer describing the current run.
        isShutDown = false
        lifecycleEpoch &+= 1
        guard WearablesCallback.current != nil else {
            connectionState = .error("Invalid glasses setup")
            lastError = "This build has incomplete or inconsistent Meta registration settings."
            return
        }
        do {
            try Wearables.configure()
        } catch WearablesError.alreadyConfigured {
            // Routine, not a failure. This method runs again on every
            // background → foreground cycle, and the second call always throws
            // this: treating it as an error put the whole glasses stack into
            // `.error` behind a misleading "install the Meta AI app" message,
            // AND skipped restarting the observers that `cleanup()` had just
            // cancelled — so the glasses never came back without relaunching
            // the app. Fall through to the success path.
        } catch {
            // `GlassesConnectionState.displayText` prefixes this with "Error: "
            // and the card repeats it under the status line, so interpolating
            // the SDK's own description printed "Error: SDK config failed:
            // WearablesError(rawValue: 1)" twice, in the one place attached to
            // the hardware, while the banner above already said the useful
            // thing.
            connectionState = .error("Couldn't start the Meta SDK")
            lastError = "Failed to initialize Meta SDK. Make sure the Meta AI app is installed."
            return
        }

        let wasReady = sdkReady
        sdkReady = true
        // A retry that WORKED has to clear the failure it was retrying.
        // Narrowly scoped on purpose: `sdkReady` is never set back to false, so
        // this can only fire on the configure() that finally succeeded after one
        // failed — never on the foreground re-entry path, where connectionState
        // may legitimately be `.connected` and must not be demoted.
        if !wasReady, connectionState.isError {
            connectionState = .disconnected
            lastError = nil
        }
        flushPendingCallbackURLs()
        // Start (or restart, after cleanup()) observing registration state and
        // devices, so we pick previously-registered glasses back up.
        observeRegistrationState()
        observeDevices()
    }

    private func flushPendingCallbackURLs() {
        let urls = pendingCallbackURLs
        pendingCallbackURLs.removeAll()
        guard !urls.isEmpty else { return }
        // One task walking the list in order, not one per URL: nothing
        // sequences sibling tasks, so a fan-out could hand the SDK the
        // callbacks in a different order than they arrived.
        Task {
            for url in urls { await handleURL(url) }
        }
    }

    func dismissError() {
        lastError = nil
    }

    // MARK: - Registration

    func startRegistration() async {
        // This is the call the Glasses tab's button ran while the card was
        // showing a config failure — i.e. precisely when `Wearables.shared`
        // traps. Refuse before touching it; the view offers Retry Setup, which
        // calls `configure()`, in that state instead.
        guard sdkIsReady() else { return }
        connectionState = .registering
        lastError = nil

        // Ensure observers are running (may already be from configure())
        observeRegistrationState()
        observeDevices()

        do {
            try await Wearables.shared.startRegistration()
        } catch {
            if error == .alreadyRegistered {
                connectionState = .registered
                observeDevices()
                return
            }
            connectionState = .error("Registration failed")
            switch error {
            case .unauthorized:
                lastError = "Meta AI didn’t authorize this build. For local testing, verify your Meta developer account and enable Developer Mode in Meta AI."
            case .configurationInvalid:
                lastError = "Check the app’s Meta registration settings and callback URL in Xcode."
            case .networkUnavailable:
                lastError = "Connect to the internet and try registering your glasses again."
            default:
                lastError = "Could not start glasses registration. Make sure the Meta AI app is installed and your glasses are nearby."
            }
        }
    }

    private var isHandlingURL = false

    /// Only forward callbacks for this build. The SDK validates the action itself.
    nonisolated static func isWearablesCallback(_ url: URL) -> Bool {
        WearablesCallback.current?.accepts(url) == true
    }

    @MainActor
    func handleURL(_ url: URL) async {
        guard Self.isWearablesCallback(url) else { return }
        // A callback can arrive before the SDK is up — a cold launch straight
        // from the Meta AI app delivers the URL while the scene's setup task
        // may still be pending. Hold it rather than reaching for the trap
        // getter; `configure()` replays the queue as soon as it succeeds.
        guard sdkReady else {
            if !pendingCallbackURLs.contains(url) { pendingCallbackURLs.append(url) }
            return
        }
        // Guard against duplicate calls (AppDelegate + onOpenURL both fire)
        guard !isHandlingURL else { return }
        isHandlingURL = true
        defer { isHandlingURL = false }

        // Handle as registration or permission callback
        do {
            _ = try await Wearables.shared.handleUrl(url)
        } catch {
            connectionState = Self.callbackFailureState(current: connectionState)
            // Read AFTER the line above: the sentence has to match the card the
            // user is left looking at, and that card is chosen by the state
            // that line just decided.
            lastError = Self.callbackFailureMessage(state: connectionState)
        }
    }

    /// What `connectionState` reads after a callback the SDK refused.
    ///
    /// `handleUrl` answers PERMISSION callbacks as well as registration ones —
    /// `requestCameraPermission` opens the Meta AI app and the answer comes
    /// back through this same door — and a permission round trip the user
    /// backed out of says nothing about the Bluetooth link. Writing `.error`
    /// over a `.connected` pair hid the camera card (GlassesStatusView gates it
    /// on `isConnected`), made `sharedSession()` and `startStreaming` refuse
    /// work on glasses sitting on the user's face, and replaced Forget These
    /// Glasses with a "Retry Connection" that only runs `startRegistration()`
    /// on already-registered hardware. There is no way back from it either:
    /// every writer of `.connected` is edge-triggered — the link listener fires
    /// on change, `devicesStream` on membership — so nothing repairs the state
    /// short of relaunching.
    ///
    /// Every state the SDK has already said registration reached is preserved,
    /// not just `.connected`. `.registered` ("Registered - Searching...") and
    /// `.deviceFound` are the SDK's own word that the pairing exists; a camera
    /// permission round trip the user backed out of is no evidence against it,
    /// and overwriting them with `.error("Callback failed")` throws away the
    /// only thing the app knows about the hardware for a reason that has
    /// nothing to do with it.
    ///
    /// `.disconnected`, `.registering` and an existing `.error` still take the
    /// new error: there the callback really was the registration, so the
    /// failure is the truth and the card does offer the button the message
    /// names.
    nonisolated static func callbackFailureState(
        current: GlassesConnectionState
    ) -> GlassesConnectionState {
        switch current {
        case .connected, .registered, .deviceFound: current
        case .disconnected, .registering, .error: .error("Callback failed")
        }
    }

    /// What the banner says about a callback the SDK refused.
    ///
    /// Split the SAME way as `callbackFailureState`, and read after it, because
    /// the two answers have to describe one screen. Once a connected
    /// pair survives, GlassesStatusView shows its connected branch — Forget
    /// These Glasses and nothing else — so "try again from the Glasses tab"
    /// named a button that is not there. The case that actually reaches here
    /// from a connected pair is a PERMISSION round trip, so that is what the
    /// sentence talks about.
    nonisolated static func callbackFailureMessage(
        state: GlassesConnectionState
    ) -> String {
        switch state {
        case .connected:
            "Could not complete that request from the Meta AI app. If you were granting camera access, tap Request Camera Access again."
        case .registered, .deviceFound:
            // Same door, but Request Camera Access is on the CONNECTED card
            // only, so naming it here would point at a control the user cannot
            // see. What they need to know is that the pairing survived.
            "Could not complete that request from the Meta AI app. Your glasses are still paired."
        case .disconnected, .registering, .error:
            "Could not complete glasses registration. Try again from the Glasses tab."
        }
    }

    func unregister() async {
        guard sdkIsReady() else { return }
        do {
            try await Wearables.shared.startUnregistration()
            // Unregistering tears the BT link down ASYNCHRONOUSLY, so a
            // listener left installed fires `.disconnected` a moment after this
            // and `updateConnectionFromLinkState` writes `.registered` straight
            // back over the `.disconnected` set below. Nothing re-fires
            // afterwards — linkState fires on change, devicesStream on
            // membership — so the tab sat on "Registered - Searching..." for
            // glasses the user had just forgotten. Cancelling a token only
            // SPAWNS its cancel and cannot retract a callback already through
            // the hop, so clearing `currentDeviceId` is the half that actually
            // stops one: the listener's own id guard then rejects it.
            if let token = linkStateToken {
                Task { await token.cancel() }
                linkStateToken = nil
            }
            connectionState = .disconnected
            currentDeviceId = nil
            currentDeviceName = ""
        } catch {
            lastError = "Failed to disconnect glasses. Try closing and reopening the app."
        }
    }

    // MARK: - Observation

    // Both observers reach `Wearables.shared` and are private, so the guard is
    // here rather than repeated at each call site — including the deferred
    // read of `deviceForIdentifier` inside the devices loop below.
    private func observeRegistrationState() {
        guard sdkReady else { return }
        registrationTask?.cancel()
        registrationTask = Task {
            for await state in Wearables.shared.registrationStateStream() {
                await MainActor.run {
                    switch state {
                    case .registered:
                        // Re-bind if the branch below has let go of the device.
                        // `.unavailable` is the SDK's "registration service
                        // unavailable" (it ships
                        // dat_error_registration_network_unavailable), not "the
                        // user unpaired", so the condition can lift again — and
                        // nothing else restores the binding: `devicesStream`
                        // fires on set membership, `linkState` on change, and
                        // `configure()` runs only at launch and on foreground.
                        // Re-subscribing is what re-binds, because
                        // `devicesStream` replays its current value to every new
                        // subscriber; without it the tab sat on "Registered -
                        // Searching..." over a live link until the user
                        // backgrounded the app.
                        if self.currentDeviceId == nil { self.observeDevices() }
                        self.connectionState = .registered
                    case .unavailable, .available:
                        // Let the device go with the registration, exactly as
                        // `unregister()` does. Revocation tears the BT link down
                        // a moment later, and a listener left installed wrote
                        // `.registered` straight back over the `.disconnected`
                        // below — after which nothing re-fires to repair it and
                        // the user could not re-pair. Cancelling only SPAWNS the
                        // cancel, so clearing `currentDeviceId` is what actually
                        // stops a callback already through the hop: the
                        // listener's own id guard then rejects it.
                        if let token = self.linkStateToken {
                            Task { await token.cancel() }
                            self.linkStateToken = nil
                        }
                        self.currentDeviceId = nil
                        self.connectionState = .disconnected
                    case .registering:
                        self.connectionState = .registering
                    @unknown default:
                        break
                    }
                }
            }
        }
    }

    private func observeDevices() {
        guard sdkReady else { return }
        devicesTask?.cancel()
        devicesTask = Task {
            for await deviceIds in Wearables.shared.devicesStream() {
                await MainActor.run {
                    // Cancel previous link state listener
                    if let token = self.linkStateToken {
                        Task { await token.cancel() }
                        self.linkStateToken = nil
                    }

                    if let firstId = deviceIds.first {
                        self.currentDeviceId = firstId
                        let device = Wearables.shared.deviceForIdentifier(firstId)
                        self.currentDeviceName = device?.name ?? "\(firstId)"

                        // Check actual link state instead of assuming connected
                        if let device {
                            self.bindResolvedDevice(device, id: firstId)
                        } else {
                            // The id is in the stream but the device object is
                            // not resolvable, so nothing can be said about a
                            // lens. Say that, rather than leaving the previous
                            // pair's answer standing over this one. Nothing on
                            // this path asks again; `resolveDisplaySupport`
                            // binds the pair in full the next time something
                            // is about to act on the answer.
                            self.displaySupportKnown = false
                            self.supportsDisplay = false
                            self.connectionState = .connected(
                                deviceName: self.currentDeviceName
                            )
                        }
                    } else {
                        self.currentDeviceId = nil
                        self.currentDeviceName = ""
                        self.displaySupportKnown = false
                        self.supportsDisplay = false
                        if case .connected = self.connectionState {
                            self.connectionState = .registered
                        }
                    }
                }
            }
        }
    }

    /// Everything the app binds to one resolved pair: its name, whether it has
    /// a lens, the connection its live link implies, and the link listener
    /// that keeps that connection current.
    ///
    /// One helper for both places that bind — the devices stream, and
    /// `resolveDisplaySupport` for a pair the stream named before its device
    /// handle resolved — so the two cannot drift. The second did not exist: a
    /// pair bound that way stayed half-bound, with no lens answer and no link
    /// listener, until the device LIST changed or the app went through the
    /// background, so the lens never showed a card and a link that dropped
    /// never demoted `.connected`.
    private func bindResolvedDevice(_ device: Device, id: DeviceIdentifier) {
        currentDeviceName = device.name
        // Ask here, where the device object exists. Everything display-shaped
        // keys off this, and a pair with no lens must produce silence rather
        // than an error, so both halves are recorded: the answer, and the fact
        // that there IS an answer.
        supportsDisplay = device.supportsDisplay()
        displaySupportKnown = true
        updateConnectionFromLinkState(device.linkState)

        // Monitor ongoing link state changes (glasses on/off). The devices
        // stream has already cancelled the previous pair's listener; the heal
        // path has none to cancel, but a stray one must not survive a rebind.
        if let token = linkStateToken {
            Task { await token.cancel() }
        }
        linkStateToken = device.addLinkStateListener { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self,
                      Self.linkEventStillApplies(listener: id, current: self.currentDeviceId)
                else { return }
                self.updateConnectionFromLinkState(newState)
            }
        }
    }

    /// Ask the SDK once more about a pair whose lens answer is still unknown,
    /// and bind it in full if its device handle resolves now. Answers whether
    /// display support is known after the call; `supportsDisplay` then holds
    /// the answer.
    ///
    /// For a lens card about to be refused, and for the Glasses tab as it
    /// appears. Otherwise nothing within a foreground run asks again:
    /// `supportsDisplay` is written only by a devices-stream emission, which
    /// fires on set membership. When the handle still does not resolve,
    /// nothing is touched — that is the evidence the first bind already had.
    @discardableResult
    func resolveDisplaySupport() -> Bool {
        guard !displaySupportKnown, sdkReady, let id = currentDeviceId,
              let device = Wearables.shared.deviceForIdentifier(id)
        else { return displaySupportKnown }
        bindResolvedDevice(device, id: id)
        return displaySupportKnown
    }

    /// Whether a link-state event still speaks for the app.
    ///
    /// The listener carries the id it was installed for, and cancelling its
    /// token only SPAWNS the cancel — no cancel can retract an event already
    /// through the hop — so the answer has to be re-checked at delivery. A
    /// `nil` current is the case that matters: registration loss and
    /// `unregister()` both let go of the device precisely so the dying link's
    /// last `.disconnected` cannot write `.registered` over the `.disconnected`
    /// they just set.
    nonisolated static func linkEventStillApplies(listener: String, current: String?) -> Bool {
        current == listener
    }

    private func updateConnectionFromLinkState(_ linkState: LinkState) {
        switch linkState {
        case .connected:
            connectionState = .connected(deviceName: currentDeviceName)
            lastError = nil
        case .connecting:
            connectionState = .deviceFound(deviceName: currentDeviceName)
        case .disconnected:
            // Gated on the RESOURCE, not the UI flag. `isStreaming` only
            // becomes true at `.streaming`, and `.paused` / `.waitingForDevice`
            // are exactly what a stream goes to as the glasses walk out of
            // range — the transition that arrives immediately before this one.
            // So the commonest disconnect tore nothing down: the camera and its
            // listeners stayed installed against dead hardware, and with
            // `stream` left non-nil the idle check below could never pass again,
            // which now also means the shared session could never be released.
            // `stopStreaming` handles a session with no stream and carries its
            // own identity guard, so it is safe either way round.
            if stream != nil || isStreaming {
                isStreaming = false
                Task { await stopStreaming() }
            }
            connectionState = .registered
        }
    }

    // MARK: - Camera Permission

    /// Read the current camera permission without prompting.
    ///
    /// The Meta AI app is where the permission actually lives, so it can be
    /// revoked while we are backgrounded. Called when the camera card appears
    /// so a revoked permission puts the request button back.
    func refreshCameraPermission() async {
        guard sdkReady else { return }
        let status = try? await Wearables.shared.checkPermissionStatus(.camera)
        cameraPermissionGranted = status.map { $0 == .granted }
    }

    func requestCameraPermission() async {
        guard sdkIsReady() else { return }
        await refreshCameraPermission()
        if cameraPermissionGranted == true { return }

        // Permission not yet granted — request it (opens Meta AI app)
        do {
            let result = try await Wearables.shared.requestPermission(.camera)
            cameraPermissionGranted = (result == .granted)
            if result == .denied {
                lastError = "Camera permission denied. Open the Meta AI app to grant camera access for MetaClaw."
            }
        } catch {
            lastError = "Could not request camera permission. Make sure the Meta AI app is installed."
        }
    }

    // MARK: - Shared Device Session

    /// The one device session, for whichever capability asks first.
    ///
    /// The camera and the lens display both need a session and the device only
    /// permits one, so they attach to this. Split guards rather than one silent
    /// nil, because "we are backgrounded" needs no UI and "the glasses are not
    /// connected" very much does.
    func sharedSession() async -> DeviceSession? {
        guard !isShutDown else {
            return nil
        }
        guard connectionState.isConnected else {
            lastError = "Glasses aren't connected (\(connectionState.displayText)). Connect them on the Glasses tab."
            return nil
        }
        return await ensureStartedSession()
    }

    /// Set by the display service while its capability is attached, so the idle
    /// check below does not pull the session out from under it.
    var displayAttached: Bool = false

    /// Identity of the shared session, for a capability holder to tell that the
    /// session it attached to is gone.
    ///
    /// A `Display` outlives its session as a dead object and nothing on it says
    /// so — its state simply never advances, which is indistinguishable from a
    /// handshake still in flight. Every teardown path here nils `deviceSession`,
    /// so this is derived truth rather than another flag to keep in sync.
    var activeSessionID: ObjectIdentifier? {
        deviceSession.map(ObjectIdentifier.init)
    }

    /// Detaching the display runs the idle check HERE, so correctness does not
    /// depend on task ordering. The display's teardown suspends in a device
    /// round-trip first, so a version that merely wrote the flag would routinely
    /// write it after this check had already looked at it — and the started
    /// session would survive into background holding the Bluetooth link.
    func displayDetached() {
        displayAttached = false
        releaseSessionIfIdle()
    }

    /// Tear the shared session down once nothing is attached to it.
    ///
    /// `expected` is the session the caller believes it is releasing. Pass it
    /// from anywhere that has suspended since it last looked: a caller that
    /// resumes after a REPLACEMENT session was installed would otherwise stop
    /// that one, with live capabilities on it.
    private func releaseSessionIfIdle(expected: DeviceSession? = nil) {
        guard stream == nil, !displayAttached else { return }
        guard let session = deviceSession else { return }
        if let expected, session !== expected { return }
        sessionWatchTask?.cancel()
        sessionWatchTask = nil
        // `retire`, not a bare stop. This is the path a stream restart takes
        // (stop → here → start → createSession) and those land microseconds
        // apart: the session is still `.stopping` when the new one is asked for,
        // which throws `.sessionAlreadyExists`.
        retire(session)
        deviceSession = nil
    }

    /// Hand back a started session for the current device, creating one if
    /// there isn't a usable one already.
    ///
    /// `attempt` bounds the re-entry below, where a caller that lost a race to
    /// install the session starts over to use the winner's.
    private func ensureStartedSession(attempt: Int = 0) async -> DeviceSession? {
        // The same gate `sharedSession()` applies, here at the choke point every
        // caller passes through — including Start Stream, which reaches this
        // directly. A start in flight when the app backgrounds would otherwise
        // resume inside iOS's execution window and build a fresh started session
        // AFTER cleanup() had torn everything down.
        guard !isShutDown else { return nil }
        // The other choke-point gate: `createSession` below reaches
        // `Wearables.shared`, which traps if the SDK was never configured.
        guard sdkIsReady() else { return nil }

        if let current = deviceSession {
            // A started session for the WRONG pair is not reusable however
            // healthy it is: the UI and `supportsDisplay` would describe one
            // device while the camera and lens operated another.
            if let deviceId = currentDeviceId, current.deviceId != deviceId {
                retire(current)
                deviceSession = nil
                displayAttached = false
                // After the property is cleared, never before — see
                // `releaseStreamOrphaned(by:)`.
                await releaseStreamOrphaned(by: current)
            } else {
                switch current.state {
                case .started:
                    return current
                case .starting, .paused:
                    // `.paused` matters: `createSession` only tolerates
                    // replacing a session that has reached `.stopped`, so a live
                    // paused one makes it throw `.sessionAlreadyExists`. A
                    // paused session resumes on its own when the glasses come
                    // back, so wait for it exactly like a starting one.
                    let started = await waitForStart(current)
                    // Backgrounded while we waited. Deliberately no retire: this
                    // session may be the display's, and cleanup() owns it.
                    guard !isShutDown else { return nil }
                    // And the device may have changed under us. Nothing can
                    // reach into a call that is already suspended, so the check
                    // at the top of this function speaks only for the session
                    // that was installed when we began; this one speaks for the
                    // session we just spent fifteen seconds waiting on.
                    guard stillCurrentDevice(current) else {
                        if deviceSession === current {
                            retire(current)
                            deviceSession = nil
                            displayAttached = false
                        }
                        await releaseStreamOrphaned(by: current)
                        return await restartForNewDevice(attempt: attempt)
                    }
                    if started { return current }
                    // Silent for exactly one case, a CANCELLED wait, which is
                    // the caller going away rather than the glasses refusing —
                    // see `startFailureMessage`.
                    if let message = Self.startFailureMessage(
                        cancelled: Task.isCancelled,
                        fallback: "The glasses session didn't come back. Make sure the glasses are on, worn and nearby."
                    ) {
                        lastError = message
                    }
                    // Identity-guarded, because the wait above suspends for up
                    // to fifteen seconds: a caller running in that gap may have
                    // installed a REPLACEMENT and retired this one already.
                    // Clearing the property blind would orphan theirs — a live
                    // session nobody holds, so nothing can stop it and every
                    // later create throws for the rest of the app run — and
                    // retiring twice would replace the outstanding retirement
                    // debt with a second one.
                    if deviceSession === current {
                        retire(current)
                        deviceSession = nil
                        // The display died with the session, and this was the
                        // teardown that never said so. Left true, the flag
                        // outlives what it describes and the idle check keeps
                        // the NEXT session alive for a capability nothing holds.
                        displayAttached = false
                    }
                    // And the camera, if it was on this session. A stream left
                    // running while the glasses are folded or taken off parks
                    // the session in `.paused`, and a lens card that gave up
                    // waiting for it here retired the session with the stream
                    // still installed.
                    await releaseStreamOrphaned(by: current)
                    return nil
                default:
                    // `.stopped` / `.stopping` / `.idle`: dead weight. Create
                    // tolerates `.stopped` but not the other two, so discard
                    // explicitly and let every path below start clean.
                    retire(current)
                    deviceSession = nil
                    // The display died with the session. Left true, this flag
                    // outlives what it describes and the idle check keeps the
                    // NEXT session alive for a capability nothing holds.
                    displayAttached = false
                    // The camera too, for the same reason: a session the
                    // glasses ended can reach here before its lifetime watcher
                    // does, and the replacement created below cancels that
                    // watcher.
                    await releaseStreamOrphaned(by: current)
                }
            }
        }

        // `stop()` only REQUESTS a transition; a session passes through
        // `.stopping` on its way out, and `createSession` only tolerates
        // replacing one that has reached `.stopped`. Every path that discards a
        // session hands it to `retire`, and this is where that debt is
        // collected — without it, a stream restart that stops and immediately
        // recreates throws `.sessionAlreadyExists` microseconds later.
        //
        // A refusal says what the settle found, and a CANCELLED wait says
        // nothing: that is the caller going away — a lens reading sequence
        // that a clear cancelled while it re-attached — not the glasses
        // refusing, the same rule `startFailureMessage` keeps. Either way
        // nothing is created.
        let settled = await settleRetiredSession()
        guard settled == .settled else {
            if let message = Self.settleFailureMessage(settled) { lastError = message }
            return nil
        }
        // Re-check after the wait: the entry gate only catches a caller that was
        // still outside this function when the app backgrounded. Nothing is
        // owned yet, so bailing is clean.
        guard !isShutDown else { return nil }
        // Somebody else installed a session while we waited. The settle wait is
        // a suspension in what used to be one uninterrupted run, so two callers
        // — a card and a Start Stream, say — can both arrive with nothing
        // installed and both wait out the same retirement. Whoever wakes second
        // must NOT create; start over and use theirs.
        if deviceSession != nil, attempt < 2 {
            return await ensureStartedSession(attempt: attempt + 1)
        }
        // A specific device, NOT a freshly built AutoDeviceSelector.
        //
        // `AutoDeviceSelector` resolves its active device ASYNCHRONOUSLY from
        // the devices stream, while `createSession` is synchronous and demands
        // an eligible device at the instant it is called — so a selector
        // constructed on the line above can answer nil and the call throws
        // `.noEligibleDevice` on hardware that is connected and permitted.
        // `currentDeviceId` is already maintained from `devicesStream()`, so
        // name the device outright and skip the race. There is deliberately no
        // Auto fallback: it would reintroduce exactly that race and report "no
        // glasses paired" on working hardware.
        //
        // Read HERE, with nothing suspending between this line and the create
        // below, rather than before the settle wait: that read would be up to
        // three seconds stale, and a device change in the gap would open a
        // session against the pair the user has navigated away from.
        guard let deviceId = currentDeviceId else {
            lastError = "No glasses are paired yet — connect them on the Glasses tab first."
            return nil
        }
        guard Wearables.shared.registrationState == .registered else {
            lastError = "Finish registering your glasses in Meta AI before starting a session."
            return nil
        }
        let session: DeviceSession
        do {
            session = try Wearables.shared.createSession(
                deviceSelector: SpecificDeviceSelector(device: deviceId))
        } catch {
            switch error {
            case .notRegistered:
                lastError = "Finish registering your glasses in Meta AI before starting a session."
            case .insufficientSDKVersion:
                lastError = "These glasses require a newer version of the Meta Wearables SDK. Update MetaClaw and try again."
            default:
                lastError = "Could not open a session with the glasses: \(error.description)"
            }
            return nil
        }
        deviceSession = session

        // Subscribe BEFORE start, or the transition can be missed.
        let states = session.stateStream()
        do {
            try session.start()
        } catch {
            // Stop before dropping the reference: `createSession` has already
            // registered this session for the device, and one whose `start()`
            // threw is not in `.stopped` — so the next create would throw
            // `.sessionAlreadyExists` forever, and camera and lens would both be
            // dead until relaunch.
            lastError = "Could not start the glasses session: \(error.description)"
            retire(session)
            if deviceSession === session { deviceSession = nil }
            return nil
        }
        guard await waitForStart(session, states: states) else {
            // No line at all when the wait was merely CANCELLED — see
            // `startFailureMessage`. The session is still retired and cleared
            // below either way: one left started with nobody holding it is the
            // leak these guards exist for.
            if let message = Self.startFailureMessage(
                cancelled: Task.isCancelled,
                fallback: "The glasses session didn't start. Make sure the glasses are on, worn and nearby."
            ) {
                lastError = message
            }
            retire(session)
            if deviceSession === session { deviceSession = nil }
            return nil
        }
        // That wait suspends for up to fifteen seconds, which is ample time for
        // the app to have been backgrounded and cleanup() to have run. Handing
        // this session back now would leave a live session with nobody to
        // release it — the exact leak `isShutDown` exists to prevent, arriving
        // through a longer await. We own this one, so retire it.
        guard !isShutDown else {
            retire(session)
            if deviceSession === session { deviceSession = nil }
            return nil
        }
        // And the device may have changed under us in the same window. Handing
        // this back would attach the camera or the lens to hardware the app has
        // stopped describing.
        guard stillCurrentDevice(session) else {
            if deviceSession === session {
                retire(session)
                deviceSession = nil
                displayAttached = false
            }
            // A concurrent caller may have been handed this session while it
            // was installed and attached the camera to it.
            await releaseStreamOrphaned(by: session)
            return await restartForNewDevice(attempt: attempt)
        }
        observeSessionForLifetime(session)
        return session
    }

    /// Start over for the pair that is current NOW, after a device change
    /// invalidated the session this call had been building.
    ///
    /// Bounded by the same `attempt` counter as the lost-the-install-race
    /// re-entry, so a user flicking between two pairs cannot recurse forever.
    /// The give-up says so out loud rather than returning a silent nil.
    private func restartForNewDevice(attempt: Int) async -> DeviceSession? {
        guard attempt < 2 else {
            lastError = "The glasses changed while the session was starting. Try again."
            return nil
        }
        return await ensureStartedSession(attempt: attempt + 1)
    }

    /// Whether a session still belongs to the pair the rest of the app is
    /// describing. No opinion when the device is unknown, deliberately: a nil id
    /// means the device vanished from the stream, which the observer above
    /// handles on its own terms.
    private func stillCurrentDevice(_ session: DeviceSession) -> Bool {
        guard let deviceId = currentDeviceId else { return true }
        return session.deviceId == deviceId
    }

    /// The session the camera was added to, so a path that discards that
    /// session can take the camera with it — see `releaseStreamOrphaned`.
    private var cameraSession: DeviceSession?

    /// Remove the camera stream from a session this file has just discarded.
    ///
    /// `ensureStartedSession` retires a session and clears `deviceSession` on
    /// several paths — the wrong pair, a `.starting`/`.paused` wait that gave
    /// up, a session already `.stopping`, a fresh one for a pair no longer
    /// current — and none of them touched the camera. Nothing else would:
    /// `releaseFinishedSession` opens with an identity guard the cleared
    /// property fails, and the replacement's lifetime watcher cancels the old
    /// one before it gets that far. So the stream stayed installed on dead
    /// hardware, the tab went on offering Capture for it, and
    /// `releaseSessionIfIdle` — which requires `stream == nil` — could never
    /// release a later session, which then held the Bluetooth link with
    /// nothing using it.
    ///
    /// Only a stream that was added to `discarded`, and only through
    /// `stopStreaming`'s orphaned path: that proceeds only while the named
    /// stream is still the installed one, and its closing idle release answers
    /// to `discarded`, so a replacement session and any stream on it are never
    /// touched. Call it AFTER the path's own identity check and clearing, never
    /// between `retire` and that check.
    private func releaseStreamOrphaned(by discarded: DeviceSession) async {
        guard Self.streamOrphanedByDiscard(cameraSession: cameraSession, discarded: discarded),
              let orphan = stream
        else { return }
        await stopStreaming(expecting: discarded, orphaned: orphan)
    }

    /// Whether discarding `discarded` orphans the installed camera stream:
    /// exactly when the camera was added to that session.
    nonisolated static func streamOrphanedByDiscard(
        cameraSession: AnyObject?, discarded: AnyObject
    ) -> Bool {
        cameraSession === discarded
    }

    /// A session we have stopped but whose `.stopping` transition may still be
    /// in flight. Held rather than dropped purely so the next create can wait
    /// for it: an abandoned reference is still registered SDK-side.
    private var retiringSession: DeviceSession?

    /// When the outstanding retirement was requested, for the expiry below.
    private var retiredAt: Date?

    /// How long a stopping session may block session creation before we give up
    /// on it and build a new one anyway.
    ///
    /// There has to be a bound. Refusing to create over a `.stopping` session is
    /// right, but the debt is cleared ONLY by that session reaching `.stopped` —
    /// so one that never gets there would otherwise disable the camera and the
    /// lens for the rest of the process with no way back short of relaunching.
    /// Past this, a thrown `.sessionAlreadyExists` on the next attempt is the
    /// better outcome: it is recoverable, and it says something.
    private static let retirementGiveUp: TimeInterval = 30

    /// Stop a session we are discarding, and remember it until it has actually
    /// stopped. Always use this instead of a bare `stop()` on a session that
    /// will not be reused.
    private func retire(_ session: DeviceSession) {
        session.stop()
        retiringSession = session
        retiredAt = Date()
    }

    /// What a bounded wait on the outstanding retirement came to.
    nonisolated enum SettleOutcome: Equatable, Sendable {
        /// Nothing outstanding, it reached `.stopped`, or its debt expired: a
        /// session may be created.
        case settled
        /// The waiting task was cancelled — the caller going away, not the
        /// glasses refusing. Nothing may be created, and nothing is said.
        case cancelled
        /// Still stopping, so nothing may be created. Carries what the user is
        /// told.
        case refused(String)
    }

    /// What `lastError` reads when a still-stopping session refuses creation.
    ///
    /// Names its bound. The refusal is not open-ended — the debt expires at
    /// `retirementGiveUp` and the next attempt then goes through — but "give it
    /// a moment" did not say so, and a bounded refusal that does not name its
    /// bound reads as a dead lens: the natural response is to restart glasses
    /// that a retry half a minute later would have reached. The generic line
    /// is only for a debt with no recorded start.
    nonisolated static func settleRefusal(
        retiredAt: Date?, now: Date, giveUp: TimeInterval
    ) -> String {
        guard let retiredAt else {
            return "The previous glasses session is still shutting down. Give it a moment and try again."
        }
        let left = max(1, Int(giveUp - now.timeIntervalSince(retiredAt)))
        let wait = left == 1 ? "1 second" : "\(left) seconds"
        return "The glasses are still letting go of the last session. Try again in about \(wait)."
    }

    /// What `ensureStartedSession` writes for a settle that did not settle:
    /// the refusal the settle composed, or nothing for a cancelled wait.
    ///
    /// The wait returned a bare `false` for both, and the caller wrote "still
    /// shutting down" for either — so a lens reading sequence that a clear
    /// cancelled mid-attach put a session failure on the Glasses tab over a
    /// pair that was fine.
    nonisolated static func settleFailureMessage(_ outcome: SettleOutcome) -> String? {
        switch outcome {
        case .settled, .cancelled: return nil
        case .refused(let message): return message
        }
    }

    /// Bounded wait for a retired session to finish stopping.
    ///
    /// Polled rather than driven off `stateStream()` because this must also be
    /// correct when the session is already gone. Anything but `.settled` means
    /// the debt is still outstanding and the caller must NOT create, or it
    /// throws `.sessionAlreadyExists` and reports a session failure on hardware
    /// whose only problem was needing a moment. This composes the refusal; the
    /// caller only writes it.
    private func settleRetiredSession(timeout: TimeInterval = 3) async -> SettleOutcome {
        guard let retiring = retiringSession else { return .settled }
        if retiring.state == .stopped {
            if retiringSession === retiring {
                retiringSession = nil
                retiredAt = nil
            }
            return .settled
        }
        let deadline = Date().addingTimeInterval(timeout)
        while retiring.state != .stopped, Date() < deadline {
            // Under cancellation `Task.sleep` returns IMMEDIATELY and `try?`
            // hides it, so without this the loop stops sleeping and spins the
            // main actor for the rest of the deadline. Voice turns are cancelled
            // routinely, and this can run inside one.
            if Task.isCancelled { return .cancelled }
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard retiring.state == .stopped else {
            // Cancelled during the last sleep: still the caller going away,
            // and still no session for a caller that has gone.
            if Task.isCancelled { return .cancelled }
            // Normally KEPT, not cleared: the debt is real and the next caller
            // inherits it. Clearing here would discharge it one caller deep, so
            // anything entering during the poll would see nothing outstanding
            // and create against a session still stopping.
            //
            // But the debt expires — see `retirementGiveUp`.
            if let retiredAt, Date().timeIntervalSince(retiredAt) > Self.retirementGiveUp {
                if retiringSession === retiring {
                    retiringSession = nil
                    self.retiredAt = nil
                }
                return .settled
            }
            return .refused(Self.settleRefusal(
                retiredAt: retiredAt, now: Date(), giveUp: Self.retirementGiveUp))
        }
        if retiringSession === retiring {
            retiringSession = nil
            retiredAt = nil
        }
        return .settled
    }

    /// Keep watching a session that has already started.
    ///
    /// `waitForStart` stops looking the moment the session reaches `.started`,
    /// so a session the GLASSES tear down a heartbeat later went entirely
    /// unobserved: the camera and the lens both died with nothing recorded, and
    /// `deviceSession` stayed installed pointing at a corpse — which the display
    /// service reads through `activeSessionID` to decide whether its capability
    /// is still valid, so it would wait on a handshake that could never land.
    private func observeSessionForLifetime(_ session: DeviceSession) {
        sessionWatchTask?.cancel()
        let errors = session.errorStream()
        let states = session.stateStream()
        sessionWatchTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for await error in errors {
                        guard !Task.isCancelled else { return }
                        await MainActor.run {
                            guard let self, self.deviceSession === session else { return }
                            if error == .dwaOutOfStuRange {
                                self.lastError = "The glasses reported a compatibility warning. Some features may be unavailable."
                            } else {
                                self.lastError = "The glasses session failed: \(error.description)"
                            }
                        }
                    }
                }
                group.addTask {
                    for await state in states {
                        guard !Task.isCancelled else { return }
                        if state == .stopped { return }
                    }
                }
                await group.next()
                group.cancelAll()
            }
            // Cleanup lives HERE, after the group, rather than inside the state
            // child. Both streams finish when the session stops and this group
            // cancels the loser the instant either finishes — with the teardown
            // inside one consumer, the other finishing first would cancel it
            // before it could act, and the dead session would stay installed
            // with its capabilities attached and nothing able to release them.
            guard !Task.isCancelled else { return }
            await self?.releaseFinishedSession(session)
        }
    }

    /// Discard a session that has ended, whichever stream reported it.
    ///
    /// Idempotent and identity-guarded: a replacement installed while this was
    /// in flight owns the properties now, and tearing it down would kill live
    /// hardware.
    private func releaseFinishedSession(_ session: DeviceSession) async {
        guard deviceSession === session else {
            // Already discarded by someone else, whose own path removes the
            // camera it carried (`releaseStreamOrphaned(by:)`). Asked again
            // here because it is idempotent, not because it is enough: the
            // replacement's lifetime watcher usually cancels this one first.
            await releaseStreamOrphaned(by: session)
            return
        }
        // The camera dies with the session, and clearing only the session would
        // leave `stream` installed forever — after which the idle check's
        // `stream == nil` guard could never pass again and NO later session
        // would ever be released. Stopping an already-dead camera is a no-op.
        await stopStreaming(expecting: session)
        guard deviceSession === session else { return }
        deviceSession = nil
        displayAttached = false
    }

    // MARK: - Camera Streaming

    /// True while a `startStreaming` is between its first await and the point
    /// where it has installed a stream.
    ///
    /// The Start button does not disable until the SDK reports `.streaming`, so
    /// two taps both clear the `stream != nil` check below and both attach a
    /// camera. The loser's `addCamera` throws `.capabilityAlreadyActive` — and
    /// its failure path releases the session, which the winner is still building
    /// on and which nothing is holding yet. One guard closes both halves.
    private var isStartingStream = false

    func startStreaming() async {
        // Ahead of the connected check: `createSession`, the permission read
        // and the device selector below all go through `Wearables.shared`.
        guard sdkIsReady() else { return }
        guard !isStartingStream else { return }
        isStartingStream = true
        defer { isStartingStream = false }

        guard connectionState.isConnected else {
            lastError = "Glasses must be connected to start streaming."
            return
        }

        // Ensure camera permission before streaming
        do {
            let status = try await Wearables.shared.checkPermissionStatus(.camera)
            cameraPermissionGranted = (status == .granted)
            if status != .granted {
                lastError = "Camera permission required. Tap \"Request Camera Access\" first."
                return
            }
        } catch {
            lastError = "Could not check camera permission: \(error.localizedDescription)"
            return
        }

        // Drop only a previous STREAM. The session is shared with the lens
        // display, so tearing it down here would blank the HUD every time the
        // camera restarted — and would then have to rebuild it a line later.
        if stream != nil { await stopStreaming() }

        // The session is created and started once, for whoever needs it; this
        // returns a `.started` one or nil with `lastError` already set.
        guard let session = await ensureStartedSession() else { return }

        let config = StreamConfiguration(
            videoCodec: .raw,
            resolution: .medium,
            frameRate: 15
        )
        // Keep the camera alive for the lifetime of its stream. The session may
        // refuse attachment with a device error or return no camera.
        let attached: Camera?
        do {
            attached = try session.addCamera(config: config)
        } catch {
            lastError = "Could not attach the camera to the glasses: \(error.description)"
            // Release rather than stop outright. An abandoned session stays
            // registered with the SDK, so it must not simply be dropped — but it
            // is shared now, and the lens may be holding it, so the idle check
            // is what decides whether it actually goes. `expected:` because a
            // replacement may have been installed while we were attaching.
            releaseSessionIfIdle(expected: session)
            return
        }
        guard let camera = attached else {
            lastError = "The glasses didn't hand back a camera. Make sure they're on and worn, then try again."
            releaseSessionIfIdle(expected: session)
            return
        }
        self.camera = camera
        cameraSession = session
        let stream = camera.stream
        self.stream = stream
        // Who the listeners below are FOR. Their main-actor hops can land after
        // a teardown has already dropped this stream — `await token?.cancel()`
        // cannot retract a callback the SDK has dispatched — and by then these
        // properties describe whatever came next, or nothing at all. Carried as
        // an identity rather than the object so the closures do not keep the
        // stream (and its buffers) alive through the publisher that owns them.
        let streamIdentity = ObjectIdentifier(stream)

        stateListenerToken = stream.statePublisher.listen { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self,
                      Self.hopStillOwnsTheStream(current: self.stream, captured: streamIdentity)
                else { return }
                switch state {
                case .streaming:
                    self.isStreaming = true
                case .stopped, .stopping:
                    self.isStreaming = false
                case .waitingForDevice:
                    break // Transient state — not an error
                default:
                    break
                }
            }
        }

        errorListenerToken = stream.errorPublisher.listen { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self,
                      Self.hopStillOwnsTheStream(current: self.stream, captured: streamIdentity)
                else { return }
                switch error {
                case .deviceNotConnected, .deviceNotFound:
                    self.lastError = "Couldn’t reach the glasses camera. Check that your glasses are nearby, allow Local Network access and join the glasses’ Wi-Fi when prompted."
                    self.isStreaming = false
                case .permissionDenied:
                    self.lastError = "Camera permission denied. Enable it in the Meta AI app."
                case .hingesClosed:
                    self.lastError = "Glasses hinges are closed. Open them to use the camera."
                case .timeout:
                    self.lastError = "Camera stream timed out. Try again."
                case .thermalHot:
                    self.lastError = "Glasses are too warm to keep streaming. Let them cool down."
                    self.isStreaming = false
                case .batteryLow:
                    self.lastError = "Glasses battery is too low to stream. Charge them."
                    self.isStreaming = false
                case .peakPowerLimit:
                    self.lastError = "The glasses reached their power limit. Wait a moment and restart the stream."
                    self.isStreaming = false
                case .photoCaptureFailed:
                    self.lastError = "Photo capture failed. Check the preview and try again."
                default:
                    self.lastError = "Camera error: \(error.description)"
                }
            }
        }

        frameListenerToken = stream.videoFramePublisher.listen { [weak self] frame in
            // Keep the last preview frame when conversion fails.
            guard let image = frame.makeUIImage() else { return }
            Task { @MainActor [weak self] in
                // The same in-flight hop the photo listener below guards
                // against: a frame landing after the teardown, putting the
                // preview back up for a camera that is already gone.
                guard let self,
                      Self.hopStillOwnsTheStream(
                        current: self.stream, captured: streamIdentity)
                else { return }
                self.latestFrame = image
            }
        }

        photoListenerToken = stream.photoDataPublisher.listen { [weak self] photoData in
            let data = photoData.data
            Task { @MainActor [weak self] in
                // `await token?.cancel()` cannot retract a callback the SDK has
                // already dispatched, so this hop can land after
                // `stopStreaming`'s synchronous tail has run. Publishing then
                // re-populated `latestPhotoData` — the RAW multi-megabyte
                // glasses JPEG the teardown had just cleared for exactly that
                // reason — and it stayed resident until the next teardown.
                // Identity, not `isStreaming`: a legitimately `.paused` stream
                // still delivers photos and those must still be delivered.
                guard let self,
                      Self.hopStillOwnsTheStream(
                        current: self.stream, captured: streamIdentity)
                else { return }
                self.latestPhotoData = data
            }
        }

        // A stream requires a started session. ensureStartedSession() above
        // waits for that state before we attach the camera.
        stream.start()
    }

    /// Whether a listener hop that has already left the SDK's queue may still
    /// publish what it is carrying.
    ///
    /// Every listener in this file is cancelled by `await token?.cancel()`, and
    /// no cancel can retract a callback the SDK has already dispatched — the
    /// discipline the link-state observer keeps by naming the device it was
    /// installed for. These two name their stream. `current` nil is the
    /// ordinary case: the teardown ran, and nothing this hop carries describes
    /// anything the app still has.
    nonisolated static func hopStillOwnsTheStream(
        current: AnyObject?,
        captured: ObjectIdentifier
    ) -> Bool {
        guard let current else { return false }
        return ObjectIdentifier(current) == captured
    }

    /// What to tell the user when a start wait comes back unstarted — nil for
    /// "say nothing".
    ///
    /// `waitForStart` returns false for its fifteen-second timeout AND for its
    /// own cancellation: under cancellation every child of its group finishes
    /// at once — the `for await` over `states` ends, both `try? await
    /// Task.sleep` calls return immediately, and the polling child's own
    /// `Task.isCancelled` check returns false — so the group's first result is
    /// the same bare `false`. The two are not the same event. Cancellation is
    /// the CALLER going away, which is routine (an answer landing cancels the
    /// thinking card mid-turn), and the glasses never said no — so blaming the
    /// hardware put a false failure on the Glasses tab and into the next card's
    /// failure text while the session was coming up perfectly well.
    nonisolated static func startFailureMessage(
        cancelled: Bool,
        fallback: String
    ) -> String? {
        cancelled ? nil : fallback
    }

    /// Bounded wait for `.started`. Unbounded would hang a UI action forever if
    /// the glasses never come up.
    ///
    /// `states` is passed in by the caller that CREATED the session, which
    /// subscribes before calling `start()` so the transition cannot be missed.
    /// A caller waiting on a session that is already running (one found
    /// `.starting` or `.paused`) has no such ordering problem and lets this
    /// subscribe for itself.
    private func waitForStart(
        _ session: DeviceSession,
        states: AsyncStream<DeviceSessionState>? = nil
    ) async -> Bool {
        let states = states ?? session.stateStream()
        // Sample AFTER subscribing, so a transition landing in between is still
        // caught: whether `stateStream()` replays its current value is not
        // documented, and guessing wrong here would strand a healthy session.
        if session.state == .started { return true }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await state in states {
                    if state == .started { return true }
                    if state == .stopped { return false }
                }
                return false
            }
            // Polling backstop, correct under either stream semantics.
            group.addTask { @MainActor in
                for _ in 0..<60 {
                    try? await Task.sleep(for: .milliseconds(250))
                    if Task.isCancelled { return false }
                    if session.state == .started { return true }
                    if session.state == .stopped { return false }
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(15))
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    /// Stop the camera. The shared session goes with it only if nothing else is
    /// holding it.
    ///
    /// `expecting` names the session this teardown is for. The lifetime watcher
    /// passes it because its own identity check happens an actor hop earlier:
    /// without it, a stale watcher for a session that ended long ago could
    /// resume after a replacement was installed and tear THAT one down
    /// mid-start, reporting a failure on healthy hardware. Checked here, before
    /// the first suspension, and again inside `releaseSessionIfIdle` after the
    /// last one.
    ///
    /// `orphaned` is the one exception to that check, for
    /// `releaseStreamOrphaned(by:)`: the session is already gone because a
    /// discard path cleared it, but the stream that was on it is still
    /// installed. Named, and only while it is still the installed one, so a
    /// newer stream is never taken for it; the idle release at the end still
    /// answers to `expected` and so never touches a replacement session.
    func stopStreaming(
        expecting expected: DeviceSession? = nil,
        orphaned: MWDATCamera.Stream? = nil
    ) async {
        if let expected, deviceSession !== expected {
            guard let orphaned, stream === orphaned else { return }
        }
        // Not `guard let stream`: a session can exist without one (the session
        // started, addCamera failed) and still needs tearing down.
        // Stop the CAMERA, which cascades to its stream. Stopping the stream
        // alone would leave the camera resource attached to the session.
        camera?.stop()
        await stateListenerToken?.cancel()
        stateListenerToken = nil
        await errorListenerToken?.cancel()
        errorListenerToken = nil
        await frameListenerToken?.cancel()
        frameListenerToken = nil
        await photoListenerToken?.cancel()
        photoListenerToken = nil
        stream = nil
        camera = nil
        cameraSession = nil
        isStreaming = false
        latestFrame = nil
        // The raw JPEG goes with the frame. It is the one un-budgeted
        // multi-megabyte buffer in the app, and nothing re-reads it after the
        // view has decoded it — the Last Photo card keeps the image it already
        // holds, so it does not blink out when the stream stops.
        latestPhotoData = nil
        // `stream` is nil by now, so this releases the session unless the
        // display is holding it. Stopping the session outright here is what used
        // to make the two capabilities mutually exclusive.
        releaseSessionIfIdle(expected: expected)
    }

    func capturePhoto() {
        guard let stream, isStreaming else {
            lastError = "Start the camera stream before taking a photo."
            return
        }
        let success = stream.capturePhoto(format: .jpeg)
        if !success {
            lastError = "Photo capture failed. Make sure the stream is active and glasses are connected."
        }
    }

    // MARK: - Cleanup

    func cleanup() {
        // Close the gate first: anything still in flight that would build a
        // session must not, or the app suspends holding a live Bluetooth link
        // with nobody left to release it.
        isShutDown = true
        registrationTask?.cancel()
        devicesTask?.cancel()

        // Snapshot the tokens SYNCHRONOUSLY, before anything suspends.
        //
        // Reading each property inside the Task instead means reading it at
        // await time — and iOS guarantees no runtime after the background
        // handler returns, so that Task can resume after the next `configure()`
        // has installed FRESH listeners, and then cancel those instead. A fast
        // background → foreground flip produces the same interleave with no
        // suspension at all, because every cancel hop relinquishes the main
        // actor.
        let tokens: [(any AnyListenerToken)?] = [
            linkStateToken, stateListenerToken,
            frameListenerToken, photoListenerToken, errorListenerToken,
        ]
        linkStateToken = nil
        let epoch = lifecycleEpoch
        // Snapshotted with the tokens and for the same reason: these name the
        // camera and session whose listeners are about to be cancelled.
        let staleCamera = camera
        let staleSession = deviceSession
        // The session watcher is deliberately NOT cancelled here — see the
        // epoch-matched branch below. Killed synchronously it would die before
        // the guard that decides whether this teardown is even about the current
        // run, and nothing re-arms it: `configure()` restarts only the
        // registration and device observers. A session that survived a fast
        // app-switch (which the stand-down branch exists to keep) would then run
        // unwatched for the rest of the foreground run.
        Task { @MainActor [weak self] in
            for token in tokens { await token?.cancel() }
            guard let self else { return }
            // Cancelling those tokens is safe either way — they were snapshotted
            // before any suspension, so they name this run's listeners. Clearing
            // the manager's PROPERTIES is not: if the app came back while we
            // awaited, `configure()` has bumped the epoch and a fresh session may
            // already be installed, with a lens card on it. This teardown is not
            // about that one.
            guard self.lifecycleEpoch == epoch else {
                // Standing down must not mean walking away from a running
                // camera. Its listeners were cancelled a few lines up, so it is
                // now streaming into nothing — no state updates, no frames, no
                // way for the UI to hear from it again. Stop the object itself;
                // `Camera.stop()` cascades to its stream.
                if let staleCamera {
                    staleCamera.stop()
                    if self.camera === staleCamera {
                        self.camera = nil
                        self.cameraSession = nil
                        self.stream = nil
                        self.isStreaming = false
                        self.latestFrame = nil
                        self.latestPhotoData = nil
                    }
                }
                return
            }
            // Only now that this teardown is known to be about the current
            // run. Reaching this branch says the teardown describes the current
            // run — NOT that the session it names is going.
            await self.stopStreaming(expecting: staleSession)
            // Which is why the lifetime watcher goes only once the teardown has
            // SEEN its session go. `stopStreaming` ends at
            // `releaseSessionIfIdle`, which declines to retire a session the
            // lens display still holds — and it holds it right here, because
            // the display's background clear is a device round trip that only
            // detaches at the end of its own budget. If the app comes back
            // inside that budget, the display's teardown stands down and the
            // session survives into the new foreground run. Nothing re-arms
            // this watcher: `observeSessionForLifetime` runs only for a freshly
            // CREATED session and every reuse path returns before it. So the
            // unconditional cancel left a live session unwatched — when the
            // glasses later ended it, `releaseFinishedSession` never fired,
            // `deviceSession` stayed installed pointing at a corpse, and the
            // display service kept handing back a dead session id until a card
            // failed. `releaseSessionIfIdle` cancels the watcher itself on the
            // path where the release succeeds, so this only covers the rest.
            if Self.watcherDiesWithTheSession(
                installed: self.deviceSession, torndown: staleSession) {
                self.sessionWatchTask?.cancel()
                self.sessionWatchTask = nil
            }
        }
    }

    /// Whether the background teardown may cancel the session lifetime watcher:
    /// only when the session it was watching is no longer the installed one.
    ///
    /// A watcher outliving its session for a moment costs nothing — its streams
    /// have finished. A session outliving its watcher costs the rest of the
    /// foreground run, because nothing re-arms one.
    ///
    /// The `installed == nil` arm is not redundant with `!==`. Swift calls two
    /// nil `AnyObject?`s IDENTICAL, and both ARE nil whenever an earlier give-up
    /// arm has already retired the session: the `.starting`/`.paused` re-entry
    /// failure and the fresh-creation failure both do `retire(...)` and nil
    /// `deviceSession` WITHOUT cancelling the watcher `observeSessionForLifetime`
    /// armed at creation. Without this arm the predicate answers "keep it" for a
    /// session that no longer exists, and the watcher goes on iterating the
    /// retired session's error and state streams through the whole background
    /// window — writing `lastError` where nobody can see it and holding two SDK
    /// subscriptions open. Nothing installed means nothing to protect, so the
    /// pre-fix unconditional cancel stands everywhere except the one case this
    /// predicate exists for.
    nonisolated static func watcherDiesWithTheSession(
        installed: AnyObject?,
        torndown: AnyObject?
    ) -> Bool {
        installed == nil || installed !== torndown
    }
}
