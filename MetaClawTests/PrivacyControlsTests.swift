import Foundation
import Testing
@testable import MetaClaw

@MainActor
struct PrivacyControlsTests {
    private let suite = "MetaClawTests.privacy.\(UUID().uuidString)"
    private var store: UserDefaults { UserDefaults(suiteName: suite)! }

    private func manager(_ settings: AppSettings) -> ConversationManager {
        let glasses = GlassesConnectionManager()
        return ConversationManager(
            openClawService: OpenClawService(settings: settings),
            speechService: SpeechRecognitionService(), ttsService: TextToSpeechService(),
            glassesManager: glasses, displayService: GlassesDisplayService(glasses: glasses),
            deviceActions: DeviceActionsService(), settings: settings,
            historyURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).json")
        )
    }

    @Test func optInsAreIndependentAndResetOnNewGatewayOrAccount() {
        defer { store.removePersistentDomain(forName: suite) }
        let settings = AppSettings(store: store)
        #expect(!settings.voicePhotosEnabled)
        #expect(!settings.deviceActionsEnabled)
        settings.gatewayAddress = "https://\(UUID()).example"
        settings.deviceActionsEnabled = true
        let restored = AppSettings(store: store)
        #expect(!restored.voicePhotosEnabled)
        #expect(restored.deviceActionsEnabled)
        restored.voicePhotosEnabled = true
        #expect(AppSettings(store: store).voicePhotosEnabled)
        restored.gatewayAddress = "https://\(UUID()).example"
        #expect(!restored.deviceActionsEnabled)
        #expect(!restored.voicePhotosEnabled)
        restored.voicePhotosEnabled = true
        restored.deviceActionsEnabled = true
        restored.gatewayToken = "test-token"
        defer { restored.gatewayToken = "" }
        #expect(!restored.voicePhotosEnabled)
        #expect(!restored.deviceActionsEnabled)
    }

    @Test func modelTagsNeedTheOriginalApprovalAtDispatchAndThroughoutABatch() async throws {
        defer { store.removePersistentDomain(forName: suite) }
        let settings = AppSettings(store: store)
        let chat = manager(settings)
        let response = #"Done. [ACTION:contact_lookup:{"name":"Example"}] [ACTION:timer_set:{"minutes":1}]"#
        let blocked = chat.permittedReply(response, grant: nil)
        #expect(blocked.0 == ConversationManager.blockedActionNotice)
        #expect(blocked.1.isEmpty)
        #expect(chat.permittedReply("Hello", grant: nil).0 == "Hello")
        settings.deviceActionsEnabled = true
        #expect(chat.permittedReply(response, grant: nil).1.isEmpty)
        let grant = try #require(settings.deviceActionGrant)
        let approved = chat.permittedReply(response, grant: grant)
        #expect(approved.1.map(\.name) == ["contact_lookup", "timer_set"])
        var executed: [String] = []
        let result = await chat.runActions(approved.1, grant: grant) { action in
            executed.append(action.name)
            settings.deviceActionsEnabled = false
            return "private reading"
        }
        #expect(result == nil)
        #expect(executed == ["contact_lookup"])
        await chat.finishDataTurn(resultText: "private", grant: grant) {
            Issue.record("A revoked reading must stay on this phone")
            return nil
        }
        settings.deviceActionsEnabled = true
        #expect(chat.permittedReply(response, grant: grant).1.isEmpty)
        let stale = await chat.runActions(approved.1, grant: grant) { _ in
            Issue.record("A new opt-in must not revive an old action")
            return ""
        }
        #expect(stale == nil)
    }

    @Test func eachRequestGetsOnlyItsOwnAuthorizedAttachment() throws {
        defer { store.removePersistentDomain(forName: suite) }
        let settings = AppSettings(store: store)
        let gateway = OpenClawService(settings: settings)
        let session = settings.gatewaySessionID
        let old = ChatMessage(role: .user, content: "old", imageData: Data([1]), gatewaySessionID: session)
        let current = ChatMessage(role: .user, content: "now", imageData: Data([2]), gatewaySessionID: session)
        let rows = [
            old,
            ChatMessage(role: .actionResult, content: "old reading", gatewaySessionID: session),
            ChatMessage(role: .assistant, content: "private summary"),
            current
        ]
        func payload(_ attachment: OpenClawService.Attachment) -> [[String: Any]] {
            gateway.buildAPIMessages(from: rows, attachment: attachment)
        }
        #expect(payload(.none).compactMap { $0["content"] as? String } == [settings.systemPrompt, "old", "now"])
        #expect(payload(.manualPhoto(messageID: old.id)).last?["content"] as? String == "now")
        let manual = payload(.manualPhoto(messageID: current.id))
        #expect(manual[1]["content"] as? String == "old")
        #expect(manual.last?["content"] is [[String: Any]])
        settings.voicePhotosEnabled = true
        let photoGrant = try #require(settings.voicePhotoGrant)
        let voice = OpenClawService.Attachment.voicePhoto(messageID: current.id, grant: photoGrant)
        #expect(payload(voice).last?["content"] is [[String: Any]])
        settings.voicePhotosEnabled = false
        #expect(payload(voice).last?["content"] as? String == "now")
        settings.deviceActionsEnabled = true
        let actionGrant = try #require(settings.deviceActionGrant)
        let followUp = OpenClawService.Attachment.actionResult(text: "new reading", grant: actionGrant)
        #expect(payload(followUp).compactMap { $0["content"] as? String }
            == [settings.fullSystemPrompt, "old", "now", "Device action result:\nnew reading"])
        settings.deviceActionsEnabled = false
        #expect(payload(followUp).count == 3)
        let loaded = try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(current))
        #expect(loaded.imageData == nil)
        #expect(!ConversationView.retryWouldReaskLastTurn([loaded]))
    }

    @Test func textContextSurvivesRelaunchButNeverCrossesGatewaysOrAccounts() throws {
        defer { store.removePersistentDomain(forName: suite) }
        let settings = AppSettings(store: store)
        settings.gatewayAddress = "https://\(UUID()).example"
        let old = ChatMessage(role: .user, content: "private", gatewaySessionID: settings.gatewaySessionID)
        let rows = try JSONDecoder().decode([ChatMessage].self, from: JSONEncoder().encode([old]))
        let restored = AppSettings(store: store)
        let gateway = OpenClawService(settings: restored)
        #expect(gateway.buildAPIMessages(from: rows, attachment: .none).count == 2)
        restored.gatewayToken = "different-account"
        #expect(gateway.buildAPIMessages(from: rows, attachment: .none).count == 1)
        let more = ChatMessage(role: .assistant, content: "reply", gatewaySessionID: restored.gatewaySessionID)
        restored.gatewayAddress = "https://\(UUID()).example"
        #expect(gateway.buildAPIMessages(from: rows + [more], attachment: .none).count == 1)
        #expect(restored.gatewayToken.isEmpty)
    }
}
