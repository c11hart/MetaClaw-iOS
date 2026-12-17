import Foundation
import Testing
@testable import MetaClaw

@MainActor
struct FreshPhotoOwnershipTests {
    private let preview = Data([1])
    private let answer = Data([2])

    @Test func previewAndQuestionCannotOverlapOrConsumeEachOthersJPEG() async throws {
        let photos = FreshPhotoOwnership()
        let pending = try #require(photos.begin(.preview, timeout: .seconds(60)) { true })
        var fired = false
        let rejected = photos.begin(.question, timeout: .seconds(60)) {
            fired = true
            return false
        }
        #expect(rejected == nil)
        #expect(!fired)
        #expect(photos.receive(preview) == preview)
        #expect(await photos.result(for: pending) == nil)

        let question = try #require(photos.begin(.question, timeout: .seconds(60)) { true })
        #expect(photos.begin(.preview, timeout: .seconds(60)) { true } == nil)
        #expect(photos.receive(answer) == nil)
        #expect(photos.receive(preview) == nil)
        #expect(await photos.result(for: question) == answer)
        #expect(await photos.result(for: question) == nil)
    }

    @Test func shutterRefusalIsImmediateAndAnUnclaimedCallbackIsDiscarded() {
        let photos = FreshPhotoOwnership()
        let refused = photos.begin(.question, timeout: .seconds(60)) { false }
        #expect(refused == nil)
        #expect(!photos.busy)
        #expect(photos.retired)
        #expect(photos.begin(.question, timeout: .seconds(60)) { true } == nil)
        #expect(photos.receive(preview) == nil)
    }

    @Test func timeoutReservesTheNextCallbackForDiscard() async throws {
        let photos = FreshPhotoOwnership()
        let late = try #require(photos.begin(.question, timeout: .zero) { true })
        #expect(await photos.result(for: late) == nil)
        #expect(photos.begin(.question, timeout: .seconds(60)) { true } == nil)
        #expect(photos.receive(preview) == nil)
        let next = try #require(photos.begin(.question, timeout: .seconds(60)) { true })
        #expect(photos.receive(answer) == nil)
        #expect(await photos.result(for: next) == answer)
    }

    @Test func cancelledQuestionDrainsBeforeAnotherShutter() async throws {
        let photos = FreshPhotoOwnership()
        let old = try #require(photos.begin(.question, timeout: .seconds(60)) { true })
        let wait = Task { await photos.result(for: old) }
        wait.cancel()
        #expect(await wait.value == nil)
        #expect(photos.busy)
        #expect(photos.receive(preview) == nil)
        #expect(!photos.busy)
    }

    @Test func retiringAStreamDiscardsBothArrivedAndDelayedBytes() async throws {
        let old = FreshPhotoOwnership()
        let request = try #require(old.begin(.question, timeout: .seconds(60)) { true })
        #expect(old.receive(preview) == nil)
        old.retire()
        #expect(await old.result(for: request) == nil)
        #expect(old.begin(.preview, timeout: .seconds(60)) { true } == nil)
        let new = FreshPhotoOwnership()
        let question = try #require(new.begin(.question, timeout: .seconds(60)) { true })
        #expect(old.receive(preview) == nil)
        #expect(new.receive(answer) == nil)
        #expect(await new.result(for: question) == answer)
    }
}

@MainActor
struct GlassesSelectionOwnershipTests {
    private func connected() -> GlassesConnectionManager {
        let glasses = GlassesConnectionManager()
        glasses.currentDeviceId = "first"
        glasses.connectionState = .connected(deviceName: "first")
        return glasses
    }

    @Test func pendingCameraPermissionCannotFollowANewPairOrReconnect() async {
        for replacement: String? in [nil, "second", "first"] {
            let glasses = connected()
            let original = glasses.selectionGeneration
            var checked = false
            await glasses.startStreaming(checkPermission: {
                checked = true
                glasses.currentDeviceId = nil
                glasses.currentDeviceId = replacement
                await Task.yield()
                return true
            })
            #expect(checked)
            #expect(!glasses.ownsSelection(original))
            #expect(glasses.cameraPermissionGranted == nil)
            #expect(!glasses.isStreaming)
            #expect(glasses.activeSessionID == nil)
            #expect(glasses.lastError == nil)
        }
    }

    @Test func permissionRevocationCancelsAnOlderStartupAndClearsPreview() async {
        let glasses = connected()
        glasses.isStreaming = true
        glasses.latestPhotoData = Data([1])
        await glasses.startStreaming(checkPermission: {
            glasses.updateCameraPermission(false)
            return true
        })
        #expect(glasses.cameraPermissionGranted == false)
        #expect(!glasses.isStreaming)
        #expect(glasses.latestPhotoData == nil)
        #expect(glasses.lastError == nil)
    }

    @Test func lossOfLinkRevokesTheSelectionEvenWithAnUnchangedIdentifier() {
        let glasses = connected()
        let original = glasses.selectionGeneration
        glasses.isStreaming = true
        glasses.latestPhotoData = Data([1])
        glasses.displayAttached = true
        glasses.connectionState = .registered
        glasses.connectionState = .connected(deviceName: "first")
        #expect(!glasses.ownsSelection(original))
        #expect(!glasses.isStreaming)
        #expect(glasses.latestPhotoData == nil)
        #expect(!glasses.displayAttached)
    }

    @Test func multiPageOutputStopsOnRevocationOrPairChange() async throws {
        enum Interruption: CaseIterable { case none, disable, disableAndEnable, replace, disconnect }
        for interruption in Interruption.allCases {
            let name = "MetaClawTests.lens.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let settings = AppSettings(store: defaults)
            settings.showRepliesOnLens = true
            let glasses = connected()
            let display = GlassesDisplayService(glasses: glasses, settings: settings)
            var pages: [String] = []
            display.renderPageForTesting = { pages.append($0) }
            display.waitForPageForTesting = {
                switch interruption {
                case .none: break
                case .disable: settings.showRepliesOnLens = false
                case .disableAndEnable:
                    settings.showRepliesOnLens = false
                    settings.showRepliesOnLens = true
                case .replace: glasses.currentDeviceId = "second"
                case .disconnect: glasses.currentDeviceId = nil
                }
            }
            let body = String(repeating: "word ", count: 100)
            #expect(await display.showAnswer(body))
            await display.pageTask?.value
            #expect(pages.count == (interruption == .none ? GlassesDisplayService.paginate(body).pages.count : 1))
            if interruption != .none { #expect(display.currentCard == nil) }
        }
    }
}
