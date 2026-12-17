import SwiftUI
import Security
import CryptoKit

@Observable
final class AppSettings {

    // MARK: - Storage seams (test isolation)
    //
    // The unit tests are hosted inside MetaClaw.app, so everything this class
    // persists lands in the *user's* defaults domain and the *user's* keychain.
    // Merely constructing an AppSettings in a test therefore rewrites the real
    // settings the person using this app depends on, and any test that assigns
    // to a stored property persists that assignment over their own value.
    //
    // The redirect is automatic rather than opt-in. A test that forgets to ask
    // for scratch storage is exactly the case that does the damage, so under a
    // test host the safe store is the default and cannot be forgotten. Neither
    // variable is ever set in a production process: `isRunningUnderTests` is
    // false there, so `defaultStore` is `.standard` and `keychainOverride` is
    // nil, and every path below behaves exactly as it did before this seam.
    //
    // `store` is swapped wholesale rather than injected key by key because the
    // `didSet` blocks write directly, and an initialiser parameter of any other
    // shape would have to reach every one of them.

    /// True when this process was launched by the test runner.
    ///
    /// The environment variables answer for UNIT tests, which are hosted inside
    /// the app process. They do NOT answer for UI tests: those live in a
    /// separate runner process, and the app `XCUIApplication` launches is an
    /// ordinary app launch with none of them set — so a UI test driving the
    /// real UI would type into the user's own gateway field, flip the user's
    /// own switches and overwrite the user's own system prompt, which is
    /// precisely the damage this whole seam exists to prevent.
    ///
    /// The launch argument covers that gap; the UI test target has to pass
    /// `-MetaClawUITest` in `app.launchArguments` for it to work.
    nonisolated static var isRunningUnderTests: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil
            || ProcessInfo.processInfo.arguments.contains("-MetaClawUITest")
    }

    /// The store a new AppSettings uses when the caller does not name one.
    ///
    /// A throwaway suite under test, `.standard` otherwise. Tests should still
    /// pass a suite of their own (see `init(store:)`); this fallback exists so
    /// that a test which forgets cannot reach real user data anyway.
    nonisolated(unsafe) static var defaultStore: UserDefaults = {
        guard isRunningUnderTests else { return .standard }
        let name = "MetaClawTests.scratch"
        guard let scratch = UserDefaults(suiteName: name) else { return .standard }
        // Start each test process from empty, so one run cannot see the last
        // run's writes and pass for the wrong reason.
        scratch.removePersistentDomain(forName: name)
        return scratch
    }()

    /// When non-nil, secrets live here instead of the keychain. Under test that
    /// is `[:]`, so the suite makes no Security-framework call at all — which
    /// keeps it out of the real keychain and off the prompt path on a locked
    /// simulator.
    nonisolated(unsafe) static var keychainOverride: [String: String]? =
        isRunningUnderTests ? [:] : nil

    /// This instance's store. Per-instance rather than one global, because the
    /// suite runs tests in parallel: with a single shared scratch suite, a test
    /// that flips a switch writes it where every other test's AppSettings will
    /// read it, and an unrelated test then observes a setting its own setup
    /// never made. Isolation has to be per-instance to actually isolate.
    let store: UserDefaults

    /// Old chat rows remain on this phone. Only the current gateway session
    /// may use its own rows as context. This identifier contains no secret.
    private(set) var gatewaySessionID: UUID

    /// Only an explicit approval of the current disclosure is valid. No
    /// credentials, chat text or images are kept in this local receipt.
    struct SharingScope: Codable, Identifiable, Equatable {
        let id: UUID
        let address: String
        let model: String
    }

    struct SharingReceipt: Codable {
        let scope: SharingScope
        let version: Int
        let approvedAt: Date
    }

    static let sharingVersion = 1
    private(set) var sharingReceipt: SharingReceipt?
    static let reviewSharingNotice = "Review AI sharing in Settings → Connections before connecting."

    enum GatewayStorageIssue {
        case unreadable, unsaved, deletion, reenter, approval

        var message: String {
            switch self {
            case .unreadable: "The gateway token could not be read. Unlock this iPhone and retry."
            case .unsaved: "The new token could not be saved. Unlock this iPhone and retry."
            case .deletion: "The saved token could not be removed. Unlock this iPhone and retry removal."
            case .reenter: "The last token change was not saved. Enter the token again or remove the saved token."
            case .approval: "Sharing approval could not be saved. Unlock this iPhone and review sharing again."
            }
        }
    }

    private(set) var gatewayStorageIssue: GatewayStorageIssue?

    // This binding stays in Keychain. A receipt in defaults by itself cannot
    // grant access after a failed edit, a restore or a change of credential.
    private var approvalKey: String { "approval." + Self.tokenKey(for: gatewayAddress) }
    private var approvalBinding: String {
        SHA256.hash(data: Data((gatewaySessionID.uuidString + gatewayToken).utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    var canReviewGatewaySharing: Bool {
        gatewayStorageIssue == nil || gatewayStorageIssue == .approval
    }

    var sharingScope: SharingScope? {
        let address = gatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard OpenClawService.gatewayEndpoint(address, chat: false) != nil else { return nil }
        return SharingScope(id: gatewaySessionID, address: address, model: chatModelRef)
    }

    var hasGatewayConsent: Bool {
        guard gatewayStorageIssue == nil, let receipt = sharingReceipt else { return false }
        return receipt.version == Self.sharingVersion && receipt.scope == sharingScope
    }

    var sharingNeedsReview: Bool {
        !gatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !hasGatewayConsent
    }

    @discardableResult
    func approveSharing(for reviewed: SharingScope) -> Bool {
        guard reviewed == sharingScope, canReviewGatewaySharing else {
            return false
        }
        let key = Self.tokenKey(for: gatewayAddress)
        let stored = Self.loadFromKeychain(key: key) ?? ""
        guard !Self.unreadableKeys.contains(key), stored.utf8.elementsEqual(gatewayToken.utf8) else {
            startNewGatewaySession()
            gatewayStorageIssue = Self.unreadableKeys.contains(key) ? .unreadable : .reenter
            return false
        }
        // A new grant cannot replay any unapproved questions or restore an
        // earlier session's automatic photo or device-action switches.
        startNewGatewaySession()
        guard let scope = sharingScope else { return false }
        let receipt = SharingReceipt(scope: scope, version: Self.sharingVersion, approvedAt: Date())
        guard let data = try? JSONEncoder().encode(receipt) else { return false }
        guard Self.saveToKeychain(key: approvalKey, value: approvalBinding) else {
            gatewayStorageIssue = .approval
            return false
        }
        gatewayStorageIssue = nil
        store.set(data, forKey: "gatewaySharingReceipt")
        sharingReceipt = receipt
        return true
    }

    func revokeSharing() {
        startNewGatewaySession()
    }

    private func startNewGatewaySession() {
        sharingReceipt = nil
        store.removeObject(forKey: "gatewaySharingReceipt")
        gatewaySessionID = UUID()
        store.set(gatewaySessionID.uuidString, forKey: "gatewaySessionID")
        voicePhotosEnabled = false
        deviceActionsEnabled = false
    }

    static func tokenKey(for address: String) -> String {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return "gatewayToken" }
        return "gatewayToken." + OpenClawService.deviceTokenKey(for: address)
    }

    private static func pendingChangeKey(_ tokenKey: String) -> String {
        "gatewayTokenChangePending." + tokenKey
    }

    private static func pendingChange(in store: UserDefaults, key: String) -> GatewayStorageIssue? {
        guard let pending = store.string(forKey: pendingChangeKey(key)) else { return nil }
        return pending == "erase" ? .deletion : .reenter
    }

    var gatewayAddress: String {
        didSet {
            // Approval for one gateway must never follow a saved-connection
            // switch or a pasted address to another server.
            if gatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                != oldValue.trimmingCharacters(in: .whitespacesAndNewlines) {
                startNewGatewaySession()
                // A saved chip keeps its own token. A manually edited address
                // must never inherit the previous field, even after a refused
                // Keychain deletion and a restart.
                if !currentGatewayToken.isEmpty && gatewayStorageIssue != .unsaved {
                    let oldKey = Self.tokenKey(for: oldValue)
                    if !Self.deleteFromKeychain(key: oldKey) {
                        store.set("erase", forKey: Self.pendingChangeKey(oldKey))
                    }
                }
                currentGatewayToken = ""
                gatewayStorageIssue = Self.pendingChange(in: store, key: Self.tokenKey(for: gatewayAddress))
                store.removeObject(forKey: "gatewayToken")
            }
            store.set(gatewayAddress, forKey: "gatewayAddress")
        }
    }

    /// A write the Keychain took also drops the plaintext copy an old install
    /// kept in defaults.
    ///
    /// `init` moves that copy into the Keychain and deletes it only once the
    /// Keychain has taken it, so a refused migration leaves it behind to try
    /// again next launch. Nothing else ever deleted it. A token typed or
    /// cleared later in that process reached the Keychain, and the next launch
    /// found the old copy still in defaults and migrated it straight over the
    /// newer token, or brought back the one the user had cleared. Once a write
    /// here lands, the Keychain holds the current value and the copy can only
    /// be stale. A refused write keeps it: then it is still the last value
    /// that was actually stored.
    private var currentGatewayToken: String
    var gatewayToken: String {
        get { currentGatewayToken }
        set {
            let key = Self.tokenKey(for: gatewayAddress)
            let changed = !newValue.utf8.elementsEqual(currentGatewayToken.utf8) || gatewayStorageIssue != nil
            if changed { startNewGatewaySession() }
            currentGatewayToken = newValue
            if Self.saveToKeychain(key: key, value: newValue) {
                store.removeObject(forKey: "gatewayToken")
                store.removeObject(forKey: Self.pendingChangeKey(key))
                gatewayStorageIssue = nil
            } else {
                // Never store the draft. After a restart the user must enter
                // it again or explicitly retry an already confirmed erase.
                gatewayStorageIssue = newValue.isEmpty ? .deletion : .unsaved
                store.set(newValue.isEmpty ? "erase" : "replace", forKey: Self.pendingChangeKey(key))
                if !changed { startNewGatewaySession() }
                store.removeObject(forKey: "gatewaySessionID")
            }
        }
    }

    func retryGatewayStorage() {
        switch gatewayStorageIssue {
        case .unreadable:
            let key = Self.tokenKey(for: gatewayAddress)
            let token = Self.loadFromKeychain(key: key)
            guard !Self.unreadableKeys.contains(key) else { return }
            currentGatewayToken = token ?? ""
            gatewayStorageIssue = nil
            startNewGatewaySession()
        case .unsaved:
            let draft = currentGatewayToken
            gatewayToken = draft
        case .deletion:
            _ = Self.loadFromKeychain(key: Self.tokenKey(for: gatewayAddress))
            gatewayToken = ""
        case .reenter, .approval, nil:
            break
        }
    }

    /// The name exactly as typed, including the empty string a field being
    /// retyped passes through. ONLY a name field binds to this; everything that
    /// USES the name reads `botName`, which is never blank.
    var botNameRaw: String {
        didSet {
            store.set(botNameRaw, forKey: "botName")
            // Re-key the prompt to the new name ONLY while it is still verbatim
            // the default for the OLD one. The test used to be
            // `systemPrompt.contains("You are ")` — which the default opens
            // with, so a prompt the user had written themselves matched too,
            // and this field fires per keystroke: typing one character into Bot
            // Name overwrote the customization and persisted it, with no undo.
            //
            // Both names the old value can stand for are tried. The RESOLVED
            // one is what a healthy prompt is keyed to, and matching only the
            // raw text lost the re-key the moment the field passed through
            // empty. The RAW one is the way back out for an install the shipped
            // field-clearing bug already damaged: there the prompt was rewritten
            // to `defaultSystemPrompt(for: "")` — "You are ," — and persisted,
            // and typing a name again is what undid it. Resolving both sides
            // closes the door that made the mess without also shutting the only
            // one that cleaned it up. Matching the raw text can still only
            // re-key a prompt that is verbatim a default for the literal old
            // field text, so a prompt the user wrote is never touched.
            for previous in Set([Self.resolvedBotName(oldValue), oldValue]) {
                if systemPrompt == Self.defaultSystemPrompt(for: previous) {
                    systemPrompt = Self.defaultSystemPrompt(for: botName)
                    break
                }
            }
        }
    }

    /// The assistant's name, guaranteed non-empty and free of surrounding
    /// whitespace.
    ///
    /// The guarantee lives here rather than in the two fields that edit the
    /// name, because the consumers are what break: `listenForWakeWord` matches
    /// with `localizedCaseInsensitiveContains`, where "" matches NOTHING (the
    /// wake word silently stops firing, across relaunches, while the recogniser
    /// keeps running) and " " matches EVERYTHING. The chat tab's title, the
    /// avatar glyph and every interpolation of the name go blank on the same
    /// value, and an empty STORED name is not nil, so it survives relaunching.
    ///
    /// Writing this writes the field text; reading it never yields what a
    /// half-finished edit left behind.
    var botName: String {
        get { Self.resolvedBotName(botNameRaw) }
        set { botNameRaw = newValue }
    }

    /// The name a blank or whitespace-only entry stands for: the placeholder
    /// both name fields already show.
    nonisolated static func resolvedBotName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Nova" : trimmed
    }

    var modelName: String {
        didSet {
            if modelName.trimmingCharacters(in: .whitespacesAndNewlines)
                != oldValue.trimmingCharacters(in: .whitespacesAndNewlines) {
                startNewGatewaySession()
            }
            store.set(modelName, forKey: "modelName")
        }
    }

    /// The model ref a chat request names: the Model field, trimmed, or the
    /// gateway's default when nothing is left.
    ///
    /// The field used to be sent exactly as typed. The gateway looks a ref up
    /// verbatim, so a pasted "openclaw/my-agent " went out with its trailing
    /// space and missed, and a field holding only spaces — not empty, so it
    /// never fell back — went out as a model named "  ". The field keeps what
    /// was typed; only what is sent is cleaned.
    var chatModelRef: String {
        let typed = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? "openclaw" : typed
    }

    var systemPrompt: String {
        didSet { store.set(systemPrompt, forKey: "systemPrompt") }
    }

    // MARK: - ElevenLabs

    /// See `gatewayToken` for why a landed write also drops the plaintext copy.
    var elevenLabsAPIKey: String {
        didSet {
            if Self.saveToKeychain(key: "elevenLabsAPIKey", value: elevenLabsAPIKey) {
                store.removeObject(forKey: "elevenLabsAPIKey")
            }
        }
    }

    var elevenLabsVoiceID: String {
        didSet { store.set(elevenLabsVoiceID, forKey: "elevenLabsVoiceID") }
    }

    // A pre-disclosure voice preference alone cannot authorize sending text.
    static let elevenLabsConsentVersion = 1
    private(set) var elevenLabsApprovedAt: Date?
    var useElevenLabs: Bool {
        get { elevenLabsApprovedAt != nil }
        set {
            store.removeObject(forKey: "useElevenLabs")
            if newValue {
                let approvedAt = Date()
                store.set(approvedAt, forKey: "elevenLabsApprovedAt")
                store.set(Self.elevenLabsConsentVersion, forKey: "elevenLabsConsentVersion")
                elevenLabsApprovedAt = approvedAt
            } else {
                store.removeObject(forKey: "elevenLabsConsentVersion")
                store.removeObject(forKey: "elevenLabsApprovedAt")
                elevenLabsApprovedAt = nil
            }
        }
    }

    var elevenLabsIsConfigured: Bool {
        !elevenLabsAPIKey.isEmpty && !elevenLabsVoiceID.isEmpty
    }

    var hasCompletedOnboarding: Bool {
        didSet { store.set(hasCompletedOnboarding, forKey: "hasCompletedOnboarding") }
    }

    var handsFreeModeEnabled: Bool {
        didSet { store.set(handsFreeModeEnabled, forKey: "handsFreeModeEnabled") }
    }

    /// Only the opt-in is persistent. A fresh ID binds work in flight to
    /// its original approval, even if a switch goes off and back on.
    private(set) var voicePhotoGrant: UUID?
    private(set) var deviceActionGrant: UUID?

    var voicePhotosEnabled: Bool {
        get { voicePhotoGrant != nil }
        set {
            voicePhotoGrant = newValue ? UUID() : nil
            store.set(newValue, forKey: "voicePhotosEnabled")
        }
    }

    var deviceActionsEnabled: Bool {
        get { deviceActionGrant != nil }
        set {
            deviceActionGrant = newValue ? UUID() : nil
            store.set(newValue, forKey: "deviceActionsEnabled")
        }
    }

    /// Whether a finished reply is also shown on the glasses lens.
    ///
    /// On by default, because on the hardware that lacks a lens — which is most
    /// of it — the feature is completely inert: nothing is drawn, nothing is
    /// attached, and no error can be produced. The switch exists for the case
    /// where there IS a lens and the wearer would rather not have text sitting
    /// in their field of view. It never affects speech either way.
    @ObservationIgnored var lensRevoked: (() -> Void)?
    var showRepliesOnLens: Bool {
        didSet {
            store.set(showRepliesOnLens, forKey: "showRepliesOnLens")
            if !showRepliesOnLens { lensRevoked?() }
        }
    }

    /// Saved gateway connections for quick switching
    var savedConnections: [SavedConnection] {
        didSet {
            if let data = try? JSONEncoder().encode(savedConnections) {
                store.set(data, forKey: "savedConnections")
            }
        }
    }

    /// Decodes a saved connection, or nothing, without failing its whole array.
    ///
    /// `[SavedConnection].self` is all-or-nothing: a single entry this build
    /// cannot represent — one written by a newer version, a truncated value —
    /// throws, the whole list decodes to nothing, and `savedConnections` starts
    /// empty. The `didSet` above then writes that empty list straight back over
    /// the stored blob on the first save or delete, so the user's gateways are
    /// gone for good and their bearer tokens are stranded in the Keychain under
    /// ids nothing references any more. Dropping the one unreadable entry costs
    /// one entry. (That entry's token is still stranded — but a token keyed by
    /// an id no list can name is inert, and there is no id left to delete it by.)
    private struct LenientConnection: Decodable {
        let connection: SavedConnection?
        init(from decoder: Decoder) throws {
            connection = try? SavedConnection(from: decoder)
        }
    }

    /// Whether an edit of the gateway address retargets the app at a different
    /// gateway while a socket is live, and so has to release the one it holds.
    ///
    /// Nothing else closes that socket. `disconnect()` is called on the way IN
    /// to a connection attempt, never when the field the app was dialled from
    /// changes underneath it, so gateway A keeps its socket — still delivering,
    /// still holding the bearer it was given, with `isConnected` reporting true
    /// — while the UI points at B.
    ///
    /// The identity compared is the trimmed address, which is what
    /// `OpenClawService` dials and what its own in-flight guard compares, so a
    /// paste's stray spacing is not a new gateway. `isConnected` gates it
    /// because typing before or during a Test Connection must stay a no-op:
    /// there is no socket to release, and an in-flight attempt already fails
    /// itself when the address moves under it.
    nonisolated static func addressEditReleasesSocket(
        isConnected: Bool, from old: String, to new: String
    ) -> Bool {
        guard isConnected else { return false }
        return old.trimmingCharacters(in: .whitespacesAndNewlines)
            != new.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// - Parameter store: where this instance persists. Production passes
    ///   nothing and gets `defaultStore`, which is `.standard`. A test should
    ///   pass a suite of its own, named with a fresh UUID, so that tests running
    ///   in parallel cannot read each other's writes.
    init(store: UserDefaults? = nil) {
        self.store = store ?? Self.defaultStore
        let defaults = self.store

        // Migrate from old host+port format
        let address: String
        if let oldHost = defaults.string(forKey: "gatewayHost"), !oldHost.isEmpty,
           defaults.object(forKey: "gatewayAddress") == nil {
            let oldPort = defaults.integer(forKey: "gatewayPort")
            let port = oldPort != 0 ? oldPort : 18789
            address = "\(oldHost):\(port)"
        } else {
            address = defaults.string(forKey: "gatewayAddress") ?? ""
        }
        self.gatewayAddress = address
        let tokenKey = Self.tokenKey(for: address)
        let issue: GatewayStorageIssue?
        if let pending = Self.pendingChange(in: defaults, key: tokenKey) {
            self.currentGatewayToken = ""
            issue = pending
        } else if let oldToken = defaults.string(forKey: "gatewayToken"), !oldToken.isEmpty {
            if Self.saveToKeychain(key: tokenKey, value: oldToken) {
                defaults.removeObject(forKey: "gatewayToken")
                issue = nil
            } else {
                issue = .unsaved
            }
            self.currentGatewayToken = oldToken
        } else {
            self.currentGatewayToken = Self.loadFromKeychain(key: tokenKey) ?? ""
            issue = Self.unreadableKeys.contains(tokenKey) ? .unreadable : nil
        }
        self.gatewayStorageIssue = issue
        if let previous = defaults.string(forKey: "gatewaySessionID").flatMap(UUID.init(uuidString:)),
           issue == nil {
            self.gatewaySessionID = previous
        } else {
            let sessionID = UUID()
            self.gatewaySessionID = sessionID
            defaults.set(sessionID.uuidString, forKey: "gatewaySessionID")
            defaults.removeObject(forKey: "gatewaySharingReceipt")
            defaults.removeObject(forKey: "voicePhotosEnabled")
            defaults.removeObject(forKey: "deviceActionsEnabled")
        }
        let storedName = defaults.string(forKey: "botName") ?? "Nova"
        self.botNameRaw = storedName
        self.modelName = defaults.string(forKey: "modelName") ?? ""
        // The prompt is keyed to the name the app will actually USE. The
        // shipped field-clearing bug wrote a stored name of "" beside
        // `defaultSystemPrompt(for: "")` — "You are ," — and an empty stored
        // name is not nil, so that pair survives every relaunch. Compared only
        // against the resolved name it reads as a prompt the user wrote, and is
        // preserved forever. Excluding the default keyed to the STORED name
        // repairs exactly that install and nothing else: a prompt that is not
        // verbatim a default for the stored name is still never touched, and
        // when the two names agree the else branch writes the identical string
        // back.
        let name = Self.resolvedBotName(storedName)
        let storedPrompt = defaults.string(forKey: "systemPrompt")
        if let storedPrompt, storedPrompt != Self.defaultSystemPrompt(for: storedName) {
            self.systemPrompt = storedPrompt // user-customized — never touch
        } else {
            self.systemPrompt = Self.defaultSystemPrompt(for: name)
        }
        self.hasCompletedOnboarding = defaults.bool(forKey: "hasCompletedOnboarding")
        self.handsFreeModeEnabled = defaults.bool(forKey: "handsFreeModeEnabled")
        self.voicePhotoGrant = defaults.bool(forKey: "voicePhotosEnabled") ? UUID() : nil
        self.deviceActionGrant = defaults.bool(forKey: "deviceActionsEnabled") ? UUID() : nil
        // `bool(forKey:)` answers false for a key that was never written, which
        // would read as "the user switched this off" on every fresh install.
        // Ask whether the key exists at all before believing the value.
        self.showRepliesOnLens = defaults.object(forKey: "showRepliesOnLens") == nil
            ? true
            : defaults.bool(forKey: "showRepliesOnLens")
        // Migrate ElevenLabs API key from UserDefaults to Keychain if needed
        if let oldKey = defaults.string(forKey: "elevenLabsAPIKey"), !oldKey.isEmpty {
            if Self.saveToKeychain(key: "elevenLabsAPIKey", value: oldKey) {
                defaults.removeObject(forKey: "elevenLabsAPIKey")
            }
            self.elevenLabsAPIKey = oldKey
        } else {
            self.elevenLabsAPIKey = Self.loadFromKeychain(key: "elevenLabsAPIKey") ?? ""
        }
        self.elevenLabsVoiceID = defaults.string(forKey: "elevenLabsVoiceID") ?? ""
        self.elevenLabsApprovedAt = defaults.integer(forKey: "elevenLabsConsentVersion") == Self.elevenLabsConsentVersion
            ? defaults.object(forKey: "elevenLabsApprovedAt") as? Date : nil

        // Per-element decode — see LenientConnection.
        if let data = defaults.data(forKey: "savedConnections"),
           let saved = try? JSONDecoder().decode([LenientConnection].self, from: data) {
            self.savedConnections = saved.compactMap(\.connection)
        } else {
            self.savedConnections = []
        }

        if let saved = defaults.data(forKey: "gatewaySharingReceipt") {
            if let receipt = try? JSONDecoder().decode(SharingReceipt.self, from: saved),
               receipt.version == Self.sharingVersion, receipt.scope == sharingScope,
               Self.loadFromKeychain(key: approvalKey) == approvalBinding {
                self.sharingReceipt = receipt
            } else {
                startNewGatewaySession()
                if Self.unreadableKeys.contains(approvalKey) { gatewayStorageIssue = .approval }
            }
        }
    }

    // MARK: - Saved Connections

    // Failure of a saved shortcut must not be mistaken for success or cause
    // a connection to whichever gateway was selected before a tap.
    private(set) var savedConnectionNotice: String?

    @discardableResult
    private func storeShortcutToken(_ connection: SavedConnection) -> Bool {
        guard Self.saveToKeychain(key: "conn-token-\(connection.id.uuidString)", value: gatewayToken) else {
            savedConnectionNotice = "The connection’s saved token could not be updated. Unlock this iPhone and try again before switching."
            return false
        }
        savedConnectionNotice = nil
        return true
    }

    func saveCurrentConnection(label: String? = nil) {
        guard gatewayStorageIssue == nil else { return }
        let address = gatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return }

        // Already saved: refresh its stored token instead of bailing. This runs
        // after a SUCCESSFUL connection test, the one moment the token is known
        // good, and the copy used to be written exactly once, when the chip was
        // created. Tokens rotate, so "the saved token" the checkmarked chip can
        // restore (see `loadConnection`) could be one retired long ago, and
        // the tap would ask about a token the test had just proved. A gateway
        // that accepted no token at all says nothing about the copy, so an
        // empty field leaves it alone rather than erasing it.
        if let existing = savedConnections.first(where: { $0.address == address }) {
            if !gatewayToken.isEmpty {
                storeShortcutToken(existing)
            }
            return
        }

        let name = label ?? Self.uniqueConnectionLabel(
            for: address, existing: savedConnections.map(\.label))
        let connection = SavedConnection(label: name, address: address)
        guard storeShortcutToken(connection) else { return }
        savedConnections.append(connection)
    }

    /// Which token a tap on the chip of the gateway already configured carries,
    /// when that is a real question — see `chipTapNeedsTokenChoice`.
    nonisolated enum SavedTokenChoice: Equatable {
        /// The token in the field.
        case keepTyped
        /// The copy saved with the connection — the chip's undo.
        case useSaved
    }

    /// Whether tapping this chip has to ask which token to use.
    ///
    /// True only for the chip of the gateway already configured — the
    /// checkmarked one, which is how a reconnect is asked for — while the field
    /// holds a token and the chip holds a DIFFERENT saved copy. Either answer
    /// can be the wrong one to pick silently. Keeping the field's token is
    /// right for a token rotated at the gateway and pasted in. But a stray or
    /// mistyped token reaches the field just the same, and the chip's copy is
    /// the one way back to the token that worked without retyping it. So the tap
    /// asks. A chip with no copy, and a copy equal to the live token, need no
    /// question; any other chip is an ordinary switch.
    ///
    /// A copy the locked keychain will not hand over answers false, and
    /// `loadConnection` then refuses the switch as it always has. The read is
    /// the one the tap's own load makes a moment later, so it marks and
    /// migrates nothing that load would not.
    func chipTapNeedsTokenChoice(_ connection: SavedConnection) -> Bool {
        guard !gatewayToken.isEmpty,
              gatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines) == connection.address,
              let saved = Self.loadFromKeychain(key: "conn-token-\(connection.id.uuidString)")
        else { return false }
        return saved != gatewayToken
    }

    /// - Parameter unboundTokenChoice: the answer to `chipTapNeedsTokenChoice`
    ///   when it asked. Consulted only for the chip of the gateway already
    ///   configured, while its saved copy differs from the live token.
    ///   `.keepTyped`, the default, is what "the token typed at the gateway
    ///   configured now" means for a caller that did not ask. (Unbound because
    ///   nothing here records which gateway accepted a token, so the one in the
    ///   field always belongs to the address beside it.)
    @discardableResult
    func loadConnection(_ connection: SavedConnection,
                        unboundTokenChoice: SavedTokenChoice = .keepTyped) -> Bool {
        savedConnectionNotice = nil
        let key = "conn-token-\(connection.id.uuidString)"
        let stored = Self.loadFromKeychain(key: key)

        // A failed keychain read (device locked when this launch started) would
        // assign "" here, and the didSet would then destroy the live gateway
        // token — one tap on a saved-connection chip and the app is
        // permanently unauthenticated. But guarding that by KEEPING the token
        // we already hold would be worse: the caller reconnects immediately, so
        // gateway A's bearer would be transmitted to gateway B. Treat the two
        // failures as the different things they are.
        if Self.unreadableKeys.contains(key) {
            // Locked device: B's token probably exists, we just can't see it.
            // Don't switch at all rather than connect to B as A.
            savedConnectionNotice = "The saved connection could not be opened. Unlock this iPhone and try again."
            return false
        }

        let leaving = gatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if !gatewayToken.isEmpty {
            if leaving == connection.address {
                // The chip tapped IS the gateway configured now — the
                // checkmarked one, tapped to reconnect. There is no switch to
                // make, and replacing the live token with the chip's copy
                // destroyed it: a token rotated and pasted in was overwritten
                // with the dead one it replaced, and a chip with no copy at all
                // wrote "" over the live bearer, which deletes it: the only
                // bearer on the phone.
                //
                // Kept, unless the tap was asked and answered "use the saved
                // token" (`chipTapNeedsTokenChoice`): then this is an ordinary
                // load below, and the field's token is dropped rather than
                // filed anywhere, being the one the user just chose against.
                // The chip's copy is not refreshed here: nothing has accepted
                // the field's token yet. A successful test refreshes it
                // (`saveCurrentConnection`), and switching away files it.
                let restoresSavedCopy = unboundTokenChoice == .useSaved
                    && stored != nil && stored != gatewayToken
                guard restoresSavedCopy else {
                    // Normalises a padded field to the address it matched.
                    gatewayAddress = connection.address
                    return canReviewGatewaySharing
                }
            } else if gatewayStorageIssue == nil, let current = savedConnections.first(where: { $0.address == leaving }) {
                // Don't lose the outgoing token on the way out, if the gateway
                // we're leaving is itself saved.
                guard storeShortcutToken(current) else { return false }
            }
        }

        gatewayAddress = connection.address
        // A readable-but-absent item means this gateway genuinely has no saved
        // token. Empty is the honest answer; carrying the previous gateway's
        // bearer to a different host is not.
        gatewayToken = stored ?? ""
        return canReviewGatewaySharing
    }

    @discardableResult
    func removeConnection(_ connection: SavedConnection) -> Bool {
        guard Self.deleteFromKeychain(key: "conn-token-\(connection.id.uuidString)") else { return false }
        savedConnectionNotice = nil
        savedConnections.removeAll { $0.id == connection.id }
        return true
    }

    /// The label a new chip gets, kept distinct from the chips already saved.
    ///
    /// `connectionLabel` has four possible outputs and the dedupe in
    /// `saveCurrentConnection` is by address, so two gateways on the same LAN
    /// became two chips both reading "Home (LAN)", identical on screen and told
    /// apart only by which one carries the checkmark — and a mis-tap retargets
    /// the app and swaps the bearer with it. The second one carries its host.
    static func uniqueConnectionLabel(for address: String, existing: [String]) -> String {
        let base = connectionLabel(for: address)
        guard existing.contains(base) else { return base }
        let host = displayHost(for: address)
        guard !host.isEmpty else { return base }
        return "\(base) · \(host)"
    }

    /// The address without its scheme — host, port and path, which is exactly
    /// what tells two gateways of the same kind apart. Display only.
    private static func displayHost(for address: String) -> String {
        var rest = address.trimmingCharacters(in: .whitespacesAndNewlines)
        for scheme in ["wss://", "ws://", "https://", "http://"] {
            if rest.hasPrefix(scheme) { rest = String(rest.dropFirst(scheme.count)); break }
        }
        return rest
    }

    /// Whether an address names a tailnet node: a MagicDNS `.ts.net` name, or
    /// an address inside 100.64/10 by PARSED octets.
    private static func isTailnetAddress(_ address: String) -> Bool {
        var host = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for scheme in ["wss://", "ws://", "https://", "http://"] {
            if host.hasPrefix(scheme) { host = String(host.dropFirst(scheme.count)); break }
        }
        if let slash = host.firstIndex(of: "/") { host = String(host[..<slash]) }
        if let colon = host.lastIndex(of: ":") { host = String(host[..<colon]) }
        if host.hasSuffix(".ts.net") { return true }
        // Exactly four components before parsing, so "100.64.1.2.evil.com"
        // cannot compactMap down to a tailnet address.
        let parts = host.split(separator: ".")
        guard parts.count == 4 else { return false }
        let octets = parts.compactMap { Int($0) }
        return octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
    }

    private static func connectionLabel(for address: String) -> String {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        // Tailnet first, and by parsed octets rather than by substring: a legal
        // 100.64/10 address whose second octet contains "10" — 100.110.5.3 —
        // matched the LAN test below and came back "Home (LAN)".
        if isTailnetAddress(trimmed) {
            return "Tailscale"
        }
        // Check for local/private IPs
        if trimmed.contains("192.168.") || trimmed.contains("10.") || trimmed.contains("172.") {
            return "Home (LAN)"
        }
        // The unanchored `contains("100.")` that used to sit here undid the
        // parse above: "100.64.1.2.evil.com" fails the four-component guard,
        // falls through, and was then claimed as "Tailscale" anyway. Every
        // address that really is on a tailnet is already answered by
        // `isTailnetAddress`, so there is nothing left for it to catch.
        if trimmed.hasPrefix("https://") || trimmed.contains(".") && !trimmed.contains(":") {
            return "Remote"
        }
        return "Custom"
    }

    static func defaultSystemPrompt(for name: String) -> String {
        #if METACLAW_PHONE
        "You are \(name), an AI assistant on iPhone. Keep answers brief, direct and easy to hear aloud."
        #else
        """
        You are \(name), an AI assistant accessed through Meta smart glasses. Be concise and helpful. The user may share images from their glasses camera.

        Keep responses short and conversational — the user is wearing smart glasses and likely on the go. Prefer brief, direct answers. When describing something visual, be vivid but concise.
        """
        #endif
    }

    /// The action grammar is offered only after opt-in. ConversationManager
    /// independently checks permission for every action a reply requests.
    var fullSystemPrompt: String {
        guard deviceActionsEnabled else { return systemPrompt }
        return systemPrompt + "\n\n" + Self.deviceActionInstructions
    }

    private static let deviceActionInstructions = """
    You may request device actions with action tags. Describe what you are requesting. Never claim an action succeeded before you have its result. The user must approve each private lookup and each handoff to another app on the phone. Opening a draft does not send a message.

    Available actions (use exact format — JSON must be on one line):

    CALENDAR:
    [ACTION:calendar_today:{"days":1}] — Get today's events (days=1) or upcoming (days=7)
    [ACTION:calendar_create:{"title":"Meeting","date":"2026-03-18 15:00","duration":60,"location":"Office","notes":"Discuss project"}] — Create event (duration in minutes)
    [ACTION:reminder_create:{"title":"Buy groceries","date":"2026-03-18 10:00","notes":"Milk, eggs, bread"}] — Create reminder

    CONTACTS:
    [ACTION:contact_lookup:{"name":"John"}] — Look up contact info by name

    LOCATION:
    [ACTION:location_current:{}] — Get user's current location
    [ACTION:location_search:{"query":"coffee shop"}] — Search nearby places
    [ACTION:location_navigate:{"destination":"Starbucks","mode":"driving"}] — Open Maps directions (mode: driving/walking/transit)

    TIMERS & NOTIFICATIONS:
    [ACTION:timer_set:{"minutes":10,"title":"Tea timer","message":"Your tea is ready!"}] — Set a countdown timer
    [ACTION:reminder_notify:{"title":"Meeting","message":"Meeting in 15 min","date":"2026-03-18 14:45"}] — Schedule notification

    PHONE/MESSAGING:
    [ACTION:phone_call:{"number":"555-1234"}] — Make a phone call
    [ACTION:send_text:{"number":"555-1234"}] — Open Messages to send a text
    [ACTION:send_email:{"address":"john@example.com","subject":"Hello"}] — Compose email
    [ACTION:open_url:{"url":"https://example.com"}] — Open a URL in Safari

    Rules:
    - Only use actions when the user clearly asks for them (e.g., "what's on my schedule", "set a timer", "call mom")
    - For dates, use ISO-ish format: "2026-03-18 15:00" or "2026-03-18T15:00:00"
    - Always provide a natural language response alongside the action
    - If unsure about a parameter, ask the user for clarification instead of guessing
    - You can use multiple actions in one response if needed
    """

    // MARK: - Keychain

    /// Test-only refusal model: failed writes leave the last stored copy intact.
    nonisolated(unsafe) static var keychainRefusals: Set<String> = []

    @discardableResult
    private static func saveToKeychain(key: String, value: String) -> Bool {
        if keychainOverride != nil, keychainRefusals.contains(key) { return false }
        if unreadableKeys.contains(key) {
            // A locked launch can supply an empty placeholder. Never erase
            // the stored value on the strength of that placeholder.
            guard !value.isEmpty else { return false }
            _ = loadFromKeychain(key: key)
            guard !unreadableKeys.contains(key) else { return false }
        }
        guard !value.isEmpty else { return deleteFromKeychain(key: key) }
        if keychainOverride != nil {
            keychainOverride?[key] = value
            return true
        }
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "org.example.MetaClaw")
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        // Never delete the last good secret before trying its replacement.
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    /// Explicit erase, so clearing a field in Settings genuinely removes the
    /// secret from the keychain rather than leaving it to be read back at launch.
    @discardableResult
    static func deleteFromKeychain(key: String) -> Bool {
        if keychainOverride != nil {
            guard !keychainRefusals.contains(key), !keychainReadRefusals.contains(key) else { return false }
            keychainOverride?[key] = nil
            return true
        }
        let status = SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "org.example.MetaClaw"),
        ] as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    nonisolated(unsafe) static var keychainReadRefusals: Set<String> = []

    /// Distinguish missing items from a failed read until a retry succeeds.
    nonisolated(unsafe) fileprivate static var unreadableKeys: Set<String> = []

    private static func loadFromKeychain(key: String) -> String? {
        if let override = keychainOverride {
            if keychainReadRefusals.contains(key) {
                unreadableKeys.insert(key)
                return nil
            }
            unreadableKeys.remove(key)
            // Matches the real path: a stored-but-empty value reads as absent.
            guard let value = override[key], !value.isEmpty else { return nil }
            return value
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: key,
            kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "org.example.MetaClaw"),
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            unreadableKeys.remove(key)
            return nil
        }
        guard status == errSecSuccess, let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else {
            unreadableKeys.insert(key)
            return nil
        }
        unreadableKeys.remove(key)
        guard !value.isEmpty else { return nil }
        // One-time migration: only writes set `kSecAttrAccessible`, and nothing
        // rewrites an unchanged secret, so without this the accessibility fix
        // above would apply to no existing install. Safe here — we hold the
        // plaintext and the device is demonstrably unlocked.
        //
        // `defaultStore` rather than an instance's `store`: this is static, and
        // the flag tracks the state of the keychain item, which is per-process
        // and not per-AppSettings. It is `.standard` in production, so the
        // migration reads and writes exactly the key it always did.
        if !defaultStore.bool(forKey: "keychainAccessibilityMigrated.\(key)"),
           saveToKeychain(key: key, value: value) {
            defaultStore.set(true, forKey: "keychainAccessibilityMigrated.\(key)")
        }
        return value
    }
}

// MARK: - Saved Connection

struct SavedConnection: Identifiable, Codable, Hashable {
    var id = UUID()
    var label: String
    var address: String
}
