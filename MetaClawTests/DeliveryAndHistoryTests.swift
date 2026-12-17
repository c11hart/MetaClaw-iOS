import Foundation
import Testing
@testable import MetaClaw

@MainActor
struct DeliveryAndHistoryTests {
    @MainActor private struct Rig {
        let url: URL
        let settings: AppSettings
        let gateway: OpenClawService
        let suite: String

        init() {
            let suite = "MetaClawTests.history.\(UUID())"
            self.suite = suite
            let settings = AppSettings(store: UserDefaults(suiteName: suite)!)
            self.settings = settings
            gateway = OpenClawService(settings: settings)
            url = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).json")
        }

        var sidecar: URL { url.appendingPathExtension("corrupt") }

        func clean() {
            gateway.disconnect()
            settings.store.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: sidecar)
        }

        func manager(_ storage: ConversationHistory? = nil) -> ConversationManager {
            let glasses = GlassesConnectionManager()
            return ConversationManager(
                openClawService: gateway, speechService: SpeechRecognitionService(),
                ttsService: TextToSpeechService(), glassesManager: glasses,
                displayService: GlassesDisplayService(glasses: glasses),
                deviceActions: DeviceActionsService(), settings: settings,
                historyURL: url, history: storage ?? ConversationHistory())
        }

        func connect(to server: FakeGateway) async throws {
            let port = try await server.start()
            settings.gatewayAddress = "http://127.0.0.1:\(port)"
            let scope = try #require(settings.sharingScope)
            #expect(settings.approveSharing(for: scope))
            await gateway.checkConnection()
            try #require(gateway.isConnected)
        }
    }

    @Test func lostReplyProducesOnePOSTAndRequiresConfirmationForThatQuestion() async throws {
        let rig = Rig()
        let server = try FakeGateway(.handshake(ok: true, gated: false), .dropPOST)
        defer { rig.clean(); server.stop() }
        try await rig.connect(to: server)
        let manager = rig.manager()
        await manager.sendTextMessage("first-unique-question")
        #expect(server.postedBodies.count == 1)
        #expect(manager.currentError?.userMessage == ConversationManager.uncertainNotice)
        let id = try #require(manager.retryNeedsConfirmation)
        let reopened = rig.manager()
        #expect(reopened.retryNeedsConfirmation == id)
        await reopened.retryLastMessage()
        await reopened.retryLastMessage(confirmedID: UUID())
        #expect(server.postedBodies.count == 1)
        await reopened.retryLastMessage(confirmedID: id)
        #expect(server.postedBodies.count == 2)
        #expect(server.postedBodies.allSatisfy { String(decoding: $0, as: UTF8.self).contains("first-unique-question") })
        await reopened.sendTextMessage("second-unique-question")
        await reopened.retryLastMessage(confirmedID: id)
        #expect(server.postedBodies.count == 3)
        let finalBody = try #require(server.postedBodies.last)
        #expect(!String(decoding: finalBody, as: UTF8.self).contains("first-unique-question"))
        #expect(String(decoding: finalBody, as: UTF8.self).contains("second-unique-question"))
    }

    @Test func cancelledPOSTNeverReappearsEvenAfterDeletingNoticeAndRestarting() async throws {
        let rig = Rig()
        let server = try FakeGateway(.handshake(ok: true, gated: false), .holdPOST, .dropPOST)
        defer { rig.clean(); server.stop() }
        try await rig.connect(to: server)
        let manager = rig.manager()
        let task = Task { await manager.sendTextMessage("private-cancelled-question") }
        await server.wait(for: .postReceived)
        let interrupted = rig.manager()
        #expect(interrupted.retryNeedsConfirmation != nil)
        task.cancel()
        await task.value
        let notice = try #require(manager.messages.last)
        #expect(notice.content == ConversationManager.cancelledTurnNotice)
        manager.deleteMessage(notice)
        let reopened = rig.manager()
        #expect(reopened.retryNeedsConfirmation != nil)
        await reopened.sendTextMessage("next-question")
        #expect(server.postedBodies.count == 2)
        let body = String(decoding: try #require(server.postedBodies.last), as: UTF8.self)
        #expect(!body.contains("private-cancelled-question"))
        #expect(body.contains("next-question"))
    }

    @Test func aConnectionRefusalRecoversBeforeTheOnlyPOST() async throws {
        let rig = Rig()
        let server = try FakeGateway(.handshake(ok: true, gated: false), .dropPOST)
        defer { rig.clean(); server.stop() }
        try await rig.connect(to: server)
        let manager = rig.manager()
        var attempts = 0
        manager.beforeChatSendForTesting = {
            attempts += 1
            if attempts == 1 { throw URLError(.cannotConnectToHost) }
        }
        await manager.sendTextMessage("recover-connect")
        #expect(attempts == 2)
        #expect(server.postedBodies.count == 1)
        #expect(manager.retryNeedsConfirmation != nil)
    }

    @Test func failedAndCancelledReconnectDoNotMakeTheOriginalAttemptSafe() async throws {
        let rig = Rig()
        defer { rig.clean() }
        let question = ChatMessage(role: .user, content: "unknown", gatewaySessionID: rig.settings.gatewaySessionID)
        try JSONEncoder().encode([question]).write(to: rig.url)
        let manager = rig.manager()
        #expect(manager.retryNeedsConfirmation == question.id)
        await manager.retryLastMessage(confirmedID: question.id)
        #expect(manager.retryNeedsConfirmation == question.id)
        let task = Task { await manager.retryLastMessage(confirmedID: question.id) }
        task.cancel()
        await task.value
        #expect(rig.manager().retryNeedsConfirmation == question.id)
    }

    @Test func cannotDispatchWithAnOldDeliveryStateOnDisk() async throws {
        let rig = Rig()
        defer { rig.clean() }
        let manager = rig.manager()
        await manager.sendTextMessage("unsent")
        #expect(manager.retryNeedsConfirmation == nil)
        let original = try Data(contentsOf: rig.url)
        try FileManager.default.removeItem(at: rig.url)
        try FileManager.default.createDirectory(at: rig.url, withIntermediateDirectories: false)
        await manager.retryLastMessage()
        #expect(manager.historyNotice != nil)
        #expect(manager.currentError?.userMessage.contains("not sent") == true)
        #expect(manager.messages.last?.delivery == .notSent)
        try FileManager.default.removeItem(at: rig.url)
        try original.write(to: rig.url)
        #expect(rig.manager().retryNeedsConfirmation == nil)
    }

    @Test func cancelledLookupExcludesBothHalvesOfTheOriginalExchange() async throws {
        let rig = Rig()
        defer { rig.clean() }
        rig.settings.deviceActionsEnabled = true
        let grant = try #require(rig.settings.deviceActionGrant)
        let session = rig.settings.gatewaySessionID
        let manager = rig.manager()
        manager.messages.append(ChatMessage(role: .user, content: "lookup", gatewaySessionID: session))
        manager.messages.append(ChatMessage(role: .assistant, content: "checking", gatewaySessionID: session))
        let task = Task {
            await manager.finishDataTurn(resultText: "test result", grant: grant) {
                withUnsafeCurrentTask { $0?.cancel() }
                return nil
            }
        }
        await task.value
        let marker = try #require(manager.messages.first { $0.role == .actionResult })
        manager.deleteMessage(marker)
        #expect(rig.gateway.buildAPIMessages(from: rig.manager().messages, attachment: .none).count == 1)
    }

    @Test func genuineGatewayResponseCannotMasqueradeAsLocalFailure() {
        for reply in ["⚠️ Weather advisory", ConversationManager.cancelledTurnNotice] {
            let session = UUID()
            #expect(!ConversationView.retryWouldReaskLastTurn([
                ChatMessage(role: .user, content: "question", gatewaySessionID: session),
                ChatMessage(role: .assistant, content: reply, gatewaySessionID: session)
            ]))
        }
    }

    @Test func legacyCancellationSurvivesRemovingTheNotice() throws {
        let rig = Rig()
        defer { rig.clean() }
        let question = ChatMessage(role: .user, content: "legacy", gatewaySessionID: rig.settings.gatewaySessionID)
        let notice = ChatMessage(role: .assistant, content: ConversationManager.cancelledTurnNotice)
        try JSONEncoder().encode([question, notice]).write(to: rig.url)
        let manager = rig.manager()
        #expect(manager.retryNeedsConfirmation == question.id)
        manager.deleteMessage(notice)
        #expect(rig.gateway.buildAPIMessages(from: rig.manager().messages, attachment: .none).count == 1)
    }

    @Test func lockedHistoryCannotBeMovedReplacedOrClearedUntilUnlock() async throws {
        let rig = Rig()
        defer { rig.clean() }
        let data = try JSONEncoder().encode([ChatMessage(role: .assistant, content: "saved")])
        try data.write(to: rig.url)
        var locked = true
        let manager = rig.manager(ConversationHistory(read: {
            if locked { throw CocoaError(.fileReadNoPermission) }
            return try Data(contentsOf: $0)
        }))
        #expect(manager.historyUnavailable)
        #expect(manager.historyNotice != nil)
        manager.clearConversation()
        await manager.sendTextMessage("blocked")
        #expect(try Data(contentsOf: rig.url) == data)
        #expect(!FileManager.default.fileExists(atPath: rig.sidecar.path))
        locked = false
        manager.retryHistoryRead()
        #expect(!manager.historyUnavailable)
        #expect(manager.historyNotice == nil)
        #expect(manager.messages.last?.content == "saved")
        await manager.sendTextMessage("after unlock")
        #expect(rig.manager().messages.contains { $0.content == "after unlock" })
    }

    @Test(arguments: [true, false])
    func failureRemovingEitherFileIsVisibleAndRetryClearsBoth(failSidecar: Bool) throws {
        let rig = Rig()
        defer { rig.clean() }
        try JSONEncoder().encode([ChatMessage(role: .assistant, content: "saved")]).write(to: rig.url)
        try Data("recovery".utf8).write(to: rig.sidecar)
        let manager = rig.manager(ConversationHistory(remove: { url in
            if url == (failSidecar ? rig.sidecar : rig.url) { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.removeItem(at: url)
        }))
        manager.clearConversation()
        #expect(manager.historyNotice?.contains("failed") == true)
        #expect(manager.messages.last?.content == "saved")
        let reopened = rig.manager()
        #expect(reopened.messages.last?.content == "saved")
        reopened.clearConversation()
        #expect(reopened.historyNotice == nil)
        #expect(!FileManager.default.fileExists(atPath: rig.url.path))
        #expect(!FileManager.default.fileExists(atPath: rig.sidecar.path))
        #expect(rig.manager().messages.map(\.role) == [.system])
    }

    @Test func failedRecoveryMoveDoesNotOverwriteEitherPath() async throws {
        let rig = Rig()
        defer { rig.clean() }
        let broken = Data("invalid JSON".utf8)
        try broken.write(to: rig.url)
        try FileManager.default.createDirectory(at: rig.sidecar, withIntermediateDirectories: false)
        let manager = rig.manager()
        #expect(manager.historyUnavailable)
        await manager.sendTextMessage("blocked")
        #expect(try Data(contentsOf: rig.url) == broken)
        #expect(FileManager.default.fileExists(atPath: rig.sidecar.path))
    }
}
