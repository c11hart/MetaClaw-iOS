import AVFoundation
import Foundation
import Testing
@testable import MetaClaw

/// Per-request controllers keep URLProtocol tests independent, with no real
/// ElevenLabs request and no writes to the test host's actual Keychain.
private nonisolated final class SpeechHTTPController: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: SpeechHTTPProtocol?
    private var starts = 0
    let key = UUID().uuidString

    func start(_ request: SpeechHTTPProtocol) {
        lock.lock()
        pending = request
        starts += 1
        lock.unlock()
    }

    var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return starts
    }

    func respond(status: Int = 200, data: Data = Data("not audio".utf8)) {
        lock.lock()
        let request = pending
        pending = nil
        lock.unlock()
        guard let request else { return }
        let response = HTTPURLResponse(
            url: request.request.url!, statusCode: status,
            httpVersion: nil, headerFields: ["Content-Type": "audio/mpeg"]
        )!
        request.client?.urlProtocol(request, didReceive: response, cacheStoragePolicy: .notAllowed)
        request.client?.urlProtocol(request, didLoad: data)
        request.client?.urlProtocolDidFinishLoading(request)
    }

    func stop(_ request: SpeechHTTPProtocol) {
        lock.lock()
        if pending === request { pending = nil }
        lock.unlock()
    }
}

private nonisolated final class SpeechHTTPProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var controllers: [String: SpeechHTTPController] = [:]

    static func register(_ controller: SpeechHTTPController) {
        lock.lock()
        controllers[controller.key] = controller
        lock.unlock()
    }

    static func unregister(_ controller: SpeechHTTPController) {
        lock.lock()
        controllers[controller.key] = nil
        lock.unlock()
    }

    private static func controller(for request: URLRequest) -> SpeechHTTPController? {
        lock.lock()
        defer { lock.unlock() }
        return controllers[request.value(forHTTPHeaderField: "xi-api-key") ?? ""]
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let controller = Self.controller(for: request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        controller.start(self)
    }
    override func stopLoading() { Self.controller(for: request)?.stop(self) }
}

@MainActor
struct MainSpeechReliabilityTests {
    private func settings(key: String) throws -> AppSettings {
        // Snapshot and restore synchronously on the main actor: no other test
        // can observe these temporary secret-store writes at an await boundary.
        let oldSecrets = try #require(AppSettings.keychainOverride)
        defer { AppSettings.keychainOverride = oldSecrets }
        let store = UserDefaults(suiteName: "MetaClawTests.mainSpeech.\(UUID().uuidString)")!
        let settings = AppSettings(store: store)
        settings.elevenLabsAPIKey = key
        settings.elevenLabsVoiceID = "test-voice"
        settings.useElevenLabs = true
        return settings
    }

    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SpeechHTTPProtocol.self]
        config.timeoutIntervalForRequest = 2
        return URLSession(configuration: config)
    }

    private func waitForRequest(_ controller: SpeechHTTPController, count: Int = 1) async -> Bool {
        for _ in 0..<100 {
            if controller.requestCount >= count { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return controller.requestCount >= count
    }

    @Test func revokedVoiceSharingBlocksConfiguredRequestsAndDiscardsLateAudio() async throws {
        let controller = SpeechHTTPController()
        SpeechHTTPProtocol.register(controller)
        defer { SpeechHTTPProtocol.unregister(controller) }
        let settings = try settings(key: controller.key)
        let service = ElevenLabsService(settings: settings, urlSession: session())
        let speech = Task { try await service.speak("previously approved") }
        try #require(await waitForRequest(controller))
        settings.useElevenLabs = false
        controller.respond()
        do {
            try await speech.value
            Issue.record("Played a response after sharing was revoked")
        } catch is CancellationError {}
        do {
            try await service.speak("must stay local")
            Issue.record("Synthesis succeeded after sharing was revoked")
        } catch ElevenLabsError.sharingNotApproved {}
        #expect(controller.requestCount == 1)
        #expect(!service.isSpeaking)
    }

    @Test func stoppingDuringSynthesisCancelsRatherThanPlayingItsLateReply() async throws {
        let controller = SpeechHTTPController()
        SpeechHTTPProtocol.register(controller)
        defer { SpeechHTTPProtocol.unregister(controller) }
        let service = ElevenLabsService(settings: try settings(key: controller.key), urlSession: session())
        let speech = Task { try await service.speak("old reply") }
        #expect(await waitForRequest(controller))
        service.stopSpeaking()
        do {
            try await speech.value
            Issue.record("Stopped synthesis reported success")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(!service.isSpeaking)
    }

    @Test func cancellingTheCallerCancelsSynthesisWithoutSystemVoiceFallback() async throws {
        let controller = SpeechHTTPController()
        SpeechHTTPProtocol.register(controller)
        defer { SpeechHTTPProtocol.unregister(controller) }
        let settings = try settings(key: controller.key)
        let service = ElevenLabsService(settings: settings, urlSession: session())
        let tts = TextToSpeechService()
        tts.settings = settings
        tts.elevenLabsService = service
        let speech = Task { await tts.speak("cancelled reply") }
        #expect(await waitForRequest(controller))
        speech.cancel()
        await speech.value
        #expect(!service.isSpeaking)
        #expect(!tts.isSpeaking)
    }

    @Test func anUnplayableSuccessResponseReportsPlaybackFailure() async throws {
        let controller = SpeechHTTPController()
        SpeechHTTPProtocol.register(controller)
        defer { SpeechHTTPProtocol.unregister(controller) }
        let service = ElevenLabsService(settings: try settings(key: controller.key), urlSession: session())
        let speech = Task { try await service.speak("unsaid reply") }
        #expect(await waitForRequest(controller))
        controller.respond()
        do {
            try await speech.value
            Issue.record("Invalid audio reported success")
        } catch ElevenLabsError.playbackFailed(_) {
            #expect(!service.isSpeaking)
        }
    }

    @Test func replacingAPendingReplyDoesNotClearTheNewRequest() async throws {
        let controller = SpeechHTTPController()
        SpeechHTTPProtocol.register(controller)
        defer { SpeechHTTPProtocol.unregister(controller) }
        let service = ElevenLabsService(settings: try settings(key: controller.key), urlSession: session())
        let first = Task { try await service.speak("old reply") }
        #expect(await waitForRequest(controller))
        let replacement = Task { try await service.speak("new reply") }
        do {
            try await first.value
            Issue.record("Replaced synthesis reported success")
        } catch {
            #expect(error is CancellationError)
        }
        // A fresh pending request must remain owned by the replacement. Its
        // explicit stop proves the old caller did not discard its fetch handle.
        #expect(await waitForRequest(controller, count: 2))
        service.stopSpeaking()
        do {
            try await replacement.value
            Issue.record("Stopped replacement reported success")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(!service.isSpeaking)
    }

    @Test func anInterruptionDuringSynthesisIsNotASilentFailureFallback() async throws {
        let controller = SpeechHTTPController()
        SpeechHTTPProtocol.register(controller)
        defer { SpeechHTTPProtocol.unregister(controller) }
        let center = NotificationCenter()
        let service = ElevenLabsService(
            settings: try settings(key: controller.key), urlSession: session(), notificationCenter: center
        )
        let speech = Task { try await service.speak("reply into a call") }
        #expect(await waitForRequest(controller))
        center.post(
            name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        controller.respond()
        do {
            try await speech.value
            Issue.record("Interrupted synthesis reported success")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(!service.isSpeaking)
    }

    @Test func earlyDecodeFailureRemainsSilentRegardlessOfMainActorDelay() {
        let started = Date(timeIntervalSinceReferenceDate: 100)
        let callbackTime = started.addingTimeInterval(0.02)
        let outcome = ElevenLabsService.playbackOutcome(
            decoded: false, startedAt: started, firedAt: callbackTime
        )
        if case .silent = outcome { } else { Issue.record("Silent decode failure marked audible") }
    }

    @Test func partialPlaybackDoesNotRepeatTheWholeReplyInAnotherVoice() {
        let started = Date(timeIntervalSinceReferenceDate: 100)
        #expect(ElevenLabsService.playbackOutcome(
            decoded: false, startedAt: started, firedAt: started.addingTimeInterval(1)
        ) == .played)
        #expect(ElevenLabsService.playbackOutcome(
            decoded: true, startedAt: nil, firedAt: started
        ) == .played)
    }

    @Test func cancellationClassificationExcludesActualNetworkFailures() {
        #expect(ElevenLabsService.isCancellation(CancellationError()))
        #expect(ElevenLabsService.isCancellation(URLError(.cancelled)))
        #expect(!ElevenLabsService.isCancellation(URLError(.timedOut)))
        #expect(!ElevenLabsService.isCancellation(URLError(.notConnectedToInternet)))
    }
}
