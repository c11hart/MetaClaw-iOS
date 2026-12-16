import SwiftUI
import MWDATCore
import UserNotifications

// MARK: - App Delegate (catches URLs some SDKs send via UIApplication delegate)

class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    // Holds a reference so the SwiftUI App can hand it the glassesManager
    static var glassesManager: GlassesConnectionManager?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Without a delegate, iOS silently suppresses notification banners
        // while the app is foregrounded — timers and reminders the assistant
        // sets would never present.
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    @available(iOS, deprecated: 26.0)
    func application(
        _ app: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        guard GlassesConnectionManager.isWearablesCallback(url),
              let manager = Self.glassesManager else { return false }
        Task { await manager.handleURL(url) }
        return true
    }
}

@main
struct ClawLensApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    @State private var settings: AppSettings
    @State private var glassesManager: GlassesConnectionManager
    @State private var glassesDisplay: GlassesDisplayService
    @State private var speechService: SpeechRecognitionService
    @State private var ttsService: TextToSpeechService
    @State private var audioRouter: AudioRoutingManager
    @State private var openClawService: OpenClawService
    @State private var deviceActions: DeviceActionsService
    @State private var conversationManager: ConversationManager
    @State private var startupComplete = false

    init() {
        let settings = AppSettings()
        let openClaw = OpenClawService(settings: settings)
        let glassesManager = GlassesConnectionManager()
        let glassesDisplay = GlassesDisplayService(glasses: glassesManager)
        let speechService = SpeechRecognitionService()
        let ttsService = TextToSpeechService()
        let elevenLabs = ElevenLabsService(settings: settings)
        let deviceActions = DeviceActionsService()
        let audioRouter = AudioRoutingManager()

        // Connect TTS to its dependencies
        ttsService.settings = settings
        ttsService.elevenLabsService = elevenLabs
        // And the two it consults at an utterance's exit to hand the audio
        // session back to whatever the utterance paused. See
        // `TextToSpeechService.speak`.
        ttsService.audioRouter = audioRouter
        ttsService.speechService = speechService

        _settings = State(initialValue: settings)
        _openClawService = State(initialValue: openClaw)
        _glassesManager = State(initialValue: glassesManager)
        _glassesDisplay = State(initialValue: glassesDisplay)
        _speechService = State(initialValue: speechService)
        _ttsService = State(initialValue: ttsService)
        _audioRouter = State(initialValue: audioRouter)
        _deviceActions = State(initialValue: deviceActions)

        _conversationManager = State(initialValue: ConversationManager(
            openClawService: openClaw,
            speechService: speechService,
            ttsService: ttsService,
            glassesManager: glassesManager,
            displayService: glassesDisplay,
            deviceActions: deviceActions,
            settings: settings
        ))
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(settings)
                .environment(glassesManager)
                .environment(glassesDisplay)
                .environment(openClawService)
                .environment(speechService)
                .environment(ttsService)
                .environment(audioRouter)
                .environment(deviceActions)
                .environment(conversationManager)
                .onOpenURL { url in
                    Task {
                        await glassesManager.handleURL(url)
                    }
                }
                // A rename reaches a wake loop that is already listening. Per
                // keystroke on purpose: the service waits for the name to
                // settle and ignores one too short to match. No `initial:`,
                // because `listenForWakeWord` seeds the name from its own
                // argument.
                .onChange(of: settings.botName) { _, name in
                    speechService.renameWakeWord(to: name)
                }
                .task {
                    AppDelegate.glassesManager = glassesManager
                    if !AppSettings.isRunningUnderTests { glassesManager.configure() }
                    audioRouter.configureAudioSession()

                    // Speech and device actions ask on first use.
                    let address = settings.gatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !address.isEmpty {
                        Task { await openClawService.checkConnection() }
                    }

                    // Signal that core setup is done — hands-free can start now
                    startupComplete = true
                }
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .background:
                // Take the lens down before the session goes. A card left up
                // sits in the wearer's field of view with nothing running behind
                // it to ever clear it.
                //
                // This needs real background time. `teardownForBackground()`
                // waits briefly for the clear to be acknowledged and then
                // releases the display capability — and that release is the only
                // thing that lets the shared device session go. Fired with no
                // background task behind it, the app can suspend mid-way and
                // leave a started session holding the Bluetooth link and the
                // glasses' battery.
                //
                // The expiration handler is not a formality: an identifier still
                // open when the budget runs out is iOS terminating the app, not
                // a warning. Either racer can get there first, so the ender
                // closes the identifier exactly once — ending one twice is its
                // own crash. Glasses that walk out of range in the same second
                // the app backgrounds are the case both racers are written for.
                let ender = BackgroundTaskEnder()
                // Bound out here because the expiration handler below is a plain
                // closure isolated to nothing, whatever thread UIKit runs it on:
                // let it capture the service rather than reach through this
                // App struct's main-actor state for it.
                let display = glassesDisplay
                ender.id = UIApplication.shared.beginBackgroundTask(
                    withName: "glasses-teardown"
                ) {
                    // UIKit calls this on the main thread, which is why it can
                    // end the identifier synchronously — a hop through `Task {}`
                    // might not run before suspension. `teardown()` is
                    // synchronous and idempotent, so it is safe to call with a
                    // clear still in flight, and safe again when that clear
                    // finally returns and runs it a second time.
                    MainActor.assumeIsolated {
                        display.teardown()
                        ender.end()
                    }
                }
                Task {
                    await display.teardownForBackground()
                    ender.end()
                }
                glassesManager.cleanup()
                conversationManager.pauseHandsFreeConversation()
                // Last, once nothing of ours can still want the audio: the
                // pause above has stopped the recogniser and the voice. The
                // session every capture and utterance activated is non-mixable,
                // and until it is released with `.notifyOthersOnDeactivation`
                // the music it paused stays paused — leaving the app used to
                // leave it that way for good.
                audioRouter.deactivateSession()
            case .active:
                // Restart glasses observers that were cancelled on background
                if !AppSettings.isRunningUnderTests { glassesManager.configure() }
                // Resume hands-free if setup is done and the setting is enabled
                if startupComplete && settings.handsFreeModeEnabled && !conversationManager.isHandsFreeMode {
                    conversationManager.startHandsFreeConversation()
                }
            default:
                break
            }
        }
    }
}

/// Closes a `beginBackgroundTask` identifier exactly once, whichever racer gets
/// there first — the work finishing, or iOS calling time on it. Both halves
/// matter and iOS punishes each differently: an identifier that is never ended
/// terminates the app at budget expiry, and one that is ended twice traps on the
/// second call.
@MainActor
private final class BackgroundTaskEnder {
    var id: UIBackgroundTaskIdentifier = .invalid

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
