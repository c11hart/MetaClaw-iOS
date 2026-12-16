import Foundation
import AVFoundation

@Observable
final class AudioRoutingManager {
    var currentRoute: String = "Unknown"
    var currentInputName: String = "Unknown"
    var isBluetoothConnected: Bool = false
    var configurationError: String?

    private let audioSession = AVAudioSession.sharedInstance()
    private let notificationCenter: NotificationCenter
    private var routeChangeObserver: NSObjectProtocol?
    private var routeChangeWorkItem: DispatchWorkItem?
    /// Route-change notifications this manager's observer has received,
    /// whatever their reason. A seam: one notification must count once, however
    /// many times `configureAudioSession` has run.
    @ObservationIgnored private(set) var routeChangeNotificationsReceived = 0

    /// - Parameter notificationCenter: where the route-change observer is
    ///   registered. Production passes nothing and gets `.default`; a test
    ///   passes its own, so it can post to it without touching the real
    ///   session.
    init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
    }

    deinit {
        if let routeChangeObserver {
            notificationCenter.removeObserver(routeChangeObserver)
        }
    }

    func configureAudioSession() {
        installRouteChangeObserver()

        do {
            // Cleared HERE, before the routing runs, not after it. Order is the
            // whole fix: `routeToBestAvailable()` reports its own failure by
            // writing `configurationError`, and this method used to clear the
            // property one line AFTER calling it — so a throw from any of the
            // setCategory / overrideOutputAudioPort / setPreferredInput calls
            // inside the routing was erased the moment it was recorded, and the
            // session's failure to route was invisible for the life of the
            // process. Clearing first lets the routing have the last word: it
            // nils the property itself on success and sets a message on
            // failure. Don't tidy this back down to the bottom.
            configurationError = nil
            try audioSession.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.allowBluetoothHFP, .allowBluetoothA2DP, .defaultToSpeaker]
            )
            // Deliberately NOT activating here. Setting the category at launch
            // is harmless; ACTIVATING is what interrupts other audio, and
            // `.playAndRecord` without `.mixWithOthers` is non-mixable — so
            // opening the app stopped whatever the user was playing, before
            // they had done anything, and nothing ever told the other app it
            // could resume. Every path that actually needs audio activates for
            // itself (SpeechRecognitionService does so on each capture; the
            // players activate implicitly), and `deactivateSession()` hands it
            // back once nothing of ours wants it.
            routeToBestAvailable()
        } catch {
            configurationError = "Audio session configuration failed: \(error.localizedDescription)"
        }
    }

    /// Observe route changes — only react to actual device changes
    /// (Bluetooth connect/disconnect), not our own audio session
    /// reconfigurations.
    ///
    /// Idempotent. It used to assign a fresh observer over the old one on every
    /// `configureAudioSession`, and a block observer stays registered until it
    /// is removed, so the old one was leaked still firing: each extra configure
    /// doubled every route-change reaction for the life of the process. The
    /// launch `.task` that calls it runs again whenever the root view appears
    /// again, as it does when iOS disconnects and reconnects the app's scene
    /// within one process. And it runs before the session work, outside its
    /// `do`: `setCategory` throws when another app holds the session (opening
    /// the app during a call), and the throw skipped the registration, leaving
    /// Bluetooth connects and disconnects unobserved until relaunch. Internal
    /// so a test can install it without touching the real session.
    func installRouteChangeObserver() {
        if let routeChangeObserver {
            notificationCenter.removeObserver(routeChangeObserver)
        }
        routeChangeObserver = notificationCenter.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            self.routeChangeNotificationsReceived += 1
            let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let routeReason = AVAudioSession.RouteChangeReason(rawValue: reason ?? 0)
            // Only respond to external device changes
            guard routeReason == .newDeviceAvailable || routeReason == .oldDeviceUnavailable else {
                return
            }
            self.routeChangeWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.routeToBestAvailable()
            }
            self.routeChangeWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
        }
    }

    /// Give the audio session back to whatever we took it from.
    ///
    /// `setActive(false, options: .notifyOthersOnDeactivation)` appeared
    /// NOWHERE in this app, and that option is the entire point of the call.
    /// Every utterance activates the non-mixable `.playAndRecord` session
    /// implicitly, which pauses whatever else is playing, and without this the
    /// paused app is never told it may start again — so a chat answer read
    /// with music on left the music dead for as long as the app stayed in
    /// front, and backgrounding did not hand it back either. Called at an
    /// utterance's exit when nothing else of ours wants the audio (see
    /// `TextToSpeechService.speak`) and when the app backgrounds.
    ///
    /// A throw here is ordinary and deliberately not surfaced as a
    /// `configurationError`: iOS refuses the deactivation while any of our own
    /// audio is still running (a voice finishing its sentence as the app goes
    /// away), and the next capture or utterance reactivates regardless.
    func deactivateSession() {
        do {
            try audioSession.setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            #if DEBUG
            print("[MetaClaw] setActive(false) refused: \(error.localizedDescription)")
            #endif
        }
    }

    /// Automatically routes to the best available output:
    /// Bluetooth (glasses / AirPods) if connected, otherwise speaker.
    /// Whether the current output is something other than the phone itself.
    ///
    /// By exclusion rather than an allow-list, so ports nobody enumerated —
    /// lineOut, HDMI — are treated as real accessories too. An empty route
    /// deliberately fails the test: "I cannot see an output" must not
    /// authorise forcing the speaker.
    private func isWiredOrExternalOutput() -> Bool {
        let outputs = audioSession.currentRoute.outputs
        guard !outputs.isEmpty else { return false }
        return !outputs.allSatisfy { $0.portType == .builtInReceiver || $0.portType == .builtInSpeaker }
    }

    func routeToBestAvailable() {
        do {
            if let btInput = findBluetoothInput() {
                // Bluetooth device available — route audio there
                try audioSession.setCategory(
                    .playAndRecord,
                    mode: .default,
                    options: [.allowBluetoothHFP, .allowBluetoothA2DP]
                )
                try audioSession.overrideOutputAudioPort(.none)
                try audioSession.setPreferredInput(btInput)
                isBluetoothConnected = true
            } else if isWiredOrExternalOutput() {
                // A real accessory the user plugged in or connected: leave the
                // route alone. `overrideOutputAudioPort(.speaker)` forces the
                // built-in speaker REGARDLESS of what is attached — that is
                // what it is for — so this branch used to capture wired
                // headsets, USB-C interfaces, CarPlay and AirPlay and push them
                // all to the phone speaker. Worse, the route-change observer
                // re-runs this on `.newDeviceAvailable`, so plugging headphones
                // IN was precisely the event that overrode them.
                try audioSession.setCategory(
                    .playAndRecord,
                    mode: .default,
                    options: [.allowBluetoothHFP, .allowBluetoothA2DP]
                )
                try audioSession.overrideOutputAudioPort(.none)
                try audioSession.setPreferredInput(nil)
                isBluetoothConnected = false
            } else {
                // Nothing attached: the phone itself. `.defaultToSpeaker`
                // already gives receiver -> speaker, and the override makes it
                // explicit for the case where the route is the earpiece.
                try audioSession.setCategory(
                    .playAndRecord,
                    mode: .default,
                    options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP]
                )
                try audioSession.overrideOutputAudioPort(.speaker)
                try audioSession.setPreferredInput(nil)
                isBluetoothConnected = false
            }

            updateCurrentRoute()
            configurationError = nil
        } catch {
            configurationError = "Failed to route audio: \(error.localizedDescription)"
        }
    }

    func updateCurrentRoute() {
        let route = audioSession.currentRoute
        if let output = route.outputs.first {
            currentRoute = output.portName
        } else {
            currentRoute = "No output"
        }
        if let input = route.inputs.first {
            currentInputName = input.portName
        } else {
            currentInputName = "No input"
        }
    }

    private func findBluetoothInput() -> AVAudioSessionPortDescription? {
        audioSession.availableInputs?.first { input in
            input.portType == .bluetoothHFP || input.portType == .bluetoothLE
        }
    }
}
