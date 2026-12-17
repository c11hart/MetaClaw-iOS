import SwiftUI

struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(OpenClawService.self) private var openClawService
    @Environment(AudioRoutingManager.self) private var audioRouter
    @Environment(TextToSpeechService.self) private var ttsService

    @Environment(\.colorScheme) private var colorScheme
    @State private var sharingReview: AppSettings.SharingScope?
    @State private var savedRemovalFailed = false
    @State private var searchText = ""
    @State private var isTestingVoice = false
    @State private var confirmElevenLabs = false
    @State private var confirmResetPrompt = false
    /// Drafts for the two secure fields — see `SecretFieldEditor`. Held here
    /// rather than in the fields, because the buttons that read these secrets
    /// (Check connection, a saved-connection chip, Preview voice) have to
    /// commit a pending edit first, and the fields live on pages that come
    /// and go under this view.
    @State private var gatewayTokenEditor = SecretFieldEditor(\.gatewayToken)
    @State private var elevenLabsKeyEditor = SecretFieldEditor(\.elevenLabsAPIKey)
    /// A tap on the checkmarked chip while the Token field holds a token that
    /// differs from the one saved with it — waiting for the answer to "which
    /// token?" (`AppSettings.chipTapNeedsTokenChoice`).
    @State private var chipAwaitingTokenChoice: SavedConnection?

    private var accent: Color { Color.brandAccent(for: colorScheme) }

    var body: some View {
        @Bindable var settings = settings

        // One long scroll of seven cards became a hub: a searchable list of
        // the four pages below, each holding the cards it names, drawn on the
        // shared `BrandPanel`. Search finds pages, never values — see
        // `SettingsCategory`.
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        settingsOverview
                        BrandSectionHeading(title: "Preferences")
                    }
                    let categories = SettingsCategory.matching(searchText)
                    if categories.isEmpty {
                        ContentUnavailableView.search(text: searchText)
                    } else {
                        BrandPanel {
                            VStack(spacing: 0) {
                                ForEach(categories) { category in
                                    NavigationLink(value: category) {
                                        BrandNavigationRow(
                                            title: category.title,
                                            subtitle: category.subtitle,
                                            icon: category.systemImage
                                        )
                                        .padding(.vertical, 6)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("settings.category.\(category.rawValue)")
                                    if category != categories.last {
                                        Divider().padding(.leading, 58)
                                    }
                                }
                            }
                        }
                    }
                    // Said once, because the secure fields are the exception
                    // to "saved as you make them" and a user who types a token
                    // and switches tabs should know it was kept.
                    Text("Changes are saved as you make them. A token or key is saved when you leave its field, and clearing one asks first.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                }
                .padding(20)
                .padding(.bottom, 12)
            }
            .background(BrandPageBackground())
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.large)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "Find a setting")
            .navigationDestination(for: SettingsCategory.self) { category in
                categoryPage(category, settings: $settings)
            }
        }
    }

    // MARK: - Hub

    /// Who the assistant is and whether it can reach its gateway — the two
    /// things a visit to Settings is most often checking — before any page
    /// is opened.
    private var settingsOverview: some View {
        BrandPanel {
            HStack(spacing: 14) {
                BrandIconBadge(systemName: "slider.horizontal.3")
                VStack(alignment: .leading, spacing: 5) {
                    Text(settings.botName)
                        .font(.title3.weight(.semibold))
                    Text(openClawService.connectionState.displayText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("settings.overview")
        }
    }

    private func categoryPage(_ category: SettingsCategory, settings: Bindable<AppSettings>) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                BrandSectionHeading(title: category.title, subtitle: category.subtitle)
                categoryControls(category, settings: settings)
            }
            .padding(20)
            .padding(.bottom, 12)
        }
        .background(BrandPageBackground())
        .navigationTitle(category.title)
        .sheet(item: $sharingReview) { scope in
            GatewaySharingReview(scope: scope)
        }
        .onChange(of: self.settings.gatewaySessionID) { _, _ in
            if !self.settings.hasGatewayConsent { openClawService.disconnect() }
        }
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func categoryControls(_ category: SettingsCategory, settings: Bindable<AppSettings>) -> some View {
        switch category {
        case .connections:
            gatewayCard(settings: settings)
        case .voice:
            handsFreeCard(settings: settings)
            voiceCard(settings: settings)
            audioCard(settings: settings)
        case .assistant:
            privacyCard(settings: settings)
            botNameCard(settings: settings)
            personalityCard(settings: settings)
        case .about:
            aboutCard
        }
    }

    /// The row every card opens with. A header trait so VoiceOver's rotor can
    /// step card to card on a page that now holds several.
    private func cardHeader(_ title: String, subtitle: String, icon: String) -> some View {
        HStack(spacing: 14) {
            BrandIconBadge(systemName: icon)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    // MARK: - Privacy

    private func privacyCard(settings: Bindable<AppSettings>) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            cardHeader(
                "Privacy",
                subtitle: "Changing the gateway address, token or model resets these permissions.",
                icon: "hand.raised.fill"
            )
            #if !METACLAW_PHONE
            PrivacyToggle(
                title: "Photos with voice questions",
                explanation: "While glasses are streaming, each mic or hands-free question can automatically send a new photo to your gateway and model. Photos may include bystanders. Capture & Ask still sends a photo when this is off.",
                identifier: "settings.voice-photos",
                enabled: settings.voicePhotosEnabled
            )
            Divider()
            #endif
            PrivacyToggle(
                title: "Automatic device actions",
                explanation: "The model can create events, reminders, notifications and timers automatically. Each private read or request to open a link or another app needs your approval in MetaClaw on your iPhone within 60 seconds. Read results go to your gateway and model. Only enable this for a gateway you trust.",
                identifier: "settings.device-actions",
                enabled: settings.deviceActionsEnabled
            )
        }
        .modifier(BrandPanelStyle())
    }

    private struct PrivacyToggle: View {
        let title: String
        let explanation: String
        let identifier: String
        @Binding var enabled: Bool
        @State private var confirming = false

        private func requestChange(_ requested: Bool) {
            if requested { confirming = true }
            else { enabled = false }
        }

        var body: some View {
            // Keep the switch's activation point on the control, independent
            // of wrapping and Dynamic Type in the explanation below it.
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture { requestChange(!enabled) }
                        .accessibilityHidden(true)
                    Toggle(title, isOn: Binding(get: { enabled }, set: requestChange))
                        .labelsHidden()
                        .accessibilityLabel(title)
                        .accessibilityIdentifier(identifier)
                }
                Text(explanation)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .alert("Enable \(title.lowercased())?", isPresented: $confirming) {
                Button("Cancel", role: .cancel) {}
                Button("Enable") { enabled = true }
            } message: {
                Text(explanation)
            }
        }
    }

    // MARK: - Bot Name Card

    private func botNameCard(settings: Bindable<AppSettings>) -> some View {
        VStack(spacing: 14) {
            cardHeader("Bot Name", subtitle: "Customize your AI assistant's name", icon: "person.crop.circle.fill")

            // Bound to the RAW name so clearing the field to retype it is not
            // fought per keystroke; `AppSettings.botName` — what the wake-word
            // matcher, the chat tab and every interpolation read — resolves a
            // blank entry to the placeholder this field already shows.
            TextField("Nova", text: settings.botNameRaw)
                .font(.title3)
                .fontWeight(.semibold)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color(.tertiarySystemFill))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .autocorrectionDisabled()
                .accessibilityLabel("Bot Name")
        }
        .modifier(BrandPanelStyle())
    }

    // MARK: - Gateway Card

    private func gatewayCard(settings: Bindable<AppSettings>) -> some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                cardHeader("Gateway", subtitle: openClawService.connectionState.displayText, icon: "server.rack")
                // The words above already say "Connected"; the mark repeats
                // them for a glance, so VoiceOver skips it. The BrandTint
                // green, not systemGreen, which measures ~2.2:1 on the white
                // panel — under the 3:1 a meaningful glyph needs.
                if openClawService.connectionState == .connected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(BrandTint.color(BrandTint.connectedTintRGB(for: colorScheme)))
                        .accessibilityHidden(true)
                }
            }

            // Saved connections
            if !self.settings.savedConnections.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Saved Connections")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(self.settings.savedConnections) { conn in
                                savedConnectionChip(conn)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .confirmationDialog(
                    "Which token?",
                    isPresented: Binding(
                        get: { chipAwaitingTokenChoice != nil },
                        set: { if !$0 { chipAwaitingTokenChoice = nil } }
                    ),
                    titleVisibility: .visible,
                    presenting: chipAwaitingTokenChoice
                ) { connection in
                    Button("Use the Token You Typed") {
                        switchToSavedConnection(connection, tokenChoice: .keepTyped)
                    }
                    Button("Use the Saved Token") {
                        switchToSavedConnection(connection, tokenChoice: .useSaved)
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { connection in
                    Text("The token in the field isn't the one saved with \(Self.chipLabel(for: connection, among: self.settings.savedConnections)).")
                }
            }

            VStack(spacing: 10) {
                settingsField(
                    label: "Address",
                    placeholder: "192.168.1.100:18789 or https://gateway.example.com",
                    text: settings.gatewayAddress,
                    identifier: "settings.gateway-address",
                    keyboard: .URL
                )
                // Retargeting the app has to release the old gateway. Nothing
                // else closes that socket, so it stayed up — still delivering,
                // still holding the bearer it was given — while the UI pointed
                // somewhere else.
                .onChange(of: self.settings.gatewayAddress) { old, new in
                    if Self.addressEditReleasesSocket(openClawService, from: old, to: new) {
                        openClawService.disconnect()
                    }
                }

                if OpenClawService.usesCleartextTransport(self.settings.gatewayAddress) {
                    Label("Use HTTPS when possible. On an unencrypted local connection others on the network can read your token and chat. Remote gateways require HTTPS.",
                          systemImage: "lock.open.trianglebadge.exclamationmark")
                        .font(.footnote)
                        .foregroundStyle(BrandTint.color(BrandTint.warningTintRGB(for: colorScheme)))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text("Addresses use TLS by default except on loopback. To use an unencrypted local gateway, enter http:// or ws:// explicitly. Changing the address clears the token field. Saved connections keep their own tokens. Changing the address, token or model starts a new chat context and turns off sharing.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)

                secretSettingsField(
                    label: "Token",
                    placeholder: "Bearer token",
                    editor: gatewayTokenEditor,
                    identifier: "settings.gateway-token",
                    removalTitle: "Forget the gateway token?",
                    removalMessage: SecretFieldEditor.gatewayTokenRemovalMessage
                )

                GatewayStorageNotice(settings: self.settings)
                if savedRemovalFailed {
                    Label("The saved connection could not be removed. Unlock this iPhone and retry removal.",
                          systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                }

                settingsField(
                    label: "Model",
                    placeholder: "default (leave empty for auto)",
                    text: settings.modelName,
                    identifier: "settings.model"
                )
            }

            if self.settings.hasGatewayConsent, let receipt = self.settings.sharingReceipt {
                VStack(alignment: .leading, spacing: 8) {
                    Label("AI sharing allowed", systemImage: "checkmark.shield")
                        .font(.headline)
                    Text("Approved on \(receipt.approvedAt.formatted(date: .abbreviated, time: .shortened)) · Disclosure v\(receipt.version)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(GatewaySharingReview.disclosure)
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Stop sharing", role: .destructive) {
                        self.settings.revokeSharing()
                        openClawService.disconnect()
                    }
                    .accessibilityIdentifier("settings.stop-sharing")
                    .frame(minHeight: 44)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // Error detail
            if case .error(let msg) = openClawService.connectionState {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                        .accessibilityHidden(true)
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            Button {
                // The check reads the stored token, so a pasted one that has
                // not been committed yet has to be first. An emptied field
                // asks before anything is erased, and nothing is checked until
                // that has been answered.
                guard gatewayTokenEditor.commit(to: self.settings) != .awaitingRemovalConfirmation else { return }
                guard self.settings.canReviewGatewaySharing else { return }
                if self.settings.sharingNeedsReview, let scope = self.settings.sharingScope {
                    sharingReview = scope
                    return
                }
                Task {
                    await openClawService.checkConnection()
                    if openClawService.connectionState == .connected {
                        self.settings.saveCurrentConnection()
                    }
                }
            } label: {
                HStack {
                    if openClawService.connectionState == .connecting {
                        ProgressView()
                            .scaleEffect(0.7)
                    }
                    Text(self.settings.sharingNeedsReview ? "Review sharing & connect" : testButtonText)
                        .font(.subheadline)
                        .fontWeight(.medium)
                }
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(testButtonColor.opacity(0.12))
                .foregroundStyle(testButtonColor)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .accessibilityIdentifier("settings.check-connection")
        }
        .modifier(BrandPanelStyle())
    }

    private func savedConnectionChip(_ connection: SavedConnection) -> some View {
        let isActive = self.settings.gatewayAddress == connection.address
        return Button {
            // A token edit in progress belongs to the gateway configured now,
            // so it is committed before the switch files it under that
            // gateway's chip — exactly as it would have been, keystroke by
            // keystroke, before the field held a draft. An emptied field is
            // not a removal here: there is no moment to ask, so it reverts.
            gatewayTokenEditor.commit(to: self.settings, askBeforeRemoving: false)
            // The checkmarked chip with a different token in the field than
            // the one it saved: a rotated token pasted in and a stray one look
            // the same from here, and either silent pick loses a token someone
            // needed. Ask; every other tap switches (or reconnects) at once.
            if self.settings.chipTapNeedsTokenChoice(connection) {
                chipAwaitingTokenChoice = connection
                return
            }
            switchToSavedConnection(connection, tokenChoice: .keepTyped)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isActive ? "checkmark.circle.fill" : "globe")
                    .font(.caption2)
                Text(Self.chipLabel(for: connection, among: self.settings.savedConnections))
                    .font(.caption)
                    .fontWeight(.medium)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(isActive ? accent.opacity(0.15) : Color(.tertiarySystemFill))
            .foregroundStyle(isActive ? accent : .secondary)
            .clipShape(Capsule())
            // The capsule as drawn, 44pt as touched: drawn, it is about 30pt
            // tall, under the minimum target, on the control that swaps the
            // gateway and the bearer.
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        // Which gateway this tap swaps to — the chip is the only place it is
        // ever shown, and VoiceOver otherwise reads two identical labels.
        .accessibilityValue(connection.address)
        .contextMenu {
            Button(role: .destructive) {
                savedRemovalFailed = !self.settings.removeConnection(connection)
            } label: {
                Label("Remove", systemImage: "trash")
            }
        }
    }

    /// Switch to (or reconnect) a saved connection and dial it.
    private func switchToSavedConnection(_ connection: SavedConnection,
                                         tokenChoice: AppSettings.SavedTokenChoice) {
        guard settings.loadConnection(connection, unboundTokenChoice: tokenChoice) else { return }
        if settings.sharingNeedsReview, let scope = settings.sharingScope {
            sharingReview = scope
            return
        }
        Task {
            await openClawService.checkConnection()
            // A connection this tap made proves its token; refresh the chip's
            // copy as Check connection does, so the question is not asked
            // again about a token the gateway just accepted.
            if openClawService.connectionState == .connected {
                self.settings.saveCurrentConnection()
            }
        }
    }

    // MARK: - Audio Card

    private func audioCard(settings: Bindable<AppSettings>) -> some View {
        VStack(spacing: 14) {
            cardHeader(
                "Audio",
                subtitle: audioRouter.isBluetoothConnected ? "Routing to Bluetooth" : "Using speaker",
                icon: audioRouter.isBluetoothConnected ? "airpodsmax" : "speaker.wave.2.fill"
            )

            // Current route info
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Output")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(audioRouter.currentRoute)
                        .font(.subheadline)
                        .fontWeight(.medium)
                }
                .accessibilityElement(children: .combine)
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("Input")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(audioRouter.currentInputName)
                        .font(.subheadline)
                        .fontWeight(.medium)
                }
                .accessibilityElement(children: .combine)
            }
            .padding(12)
            .background(Color(.tertiarySystemFill))
            .clipShape(RoundedRectangle(cornerRadius: 10))

            // .secondary, not .tertiary: at caption2 the tertiary label sits
            // below the 4.5:1 contrast minimum, and this sentence is the only
            // explanation of the routing behaviour anywhere in the app.
            Text("When a Bluetooth audio device disconnects, replies can play through the speaker.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .modifier(BrandPanelStyle())
    }

    // MARK: - Voice Card

    private func voiceCard(settings: Bindable<AppSettings>) -> some View {
        VStack(spacing: 14) {
            cardHeader(
                "Voice Engine",
                subtitle: self.settings.useElevenLabs ? "ElevenLabs" : "iOS System Voice",
                icon: "waveform.circle.fill"
            )

            Toggle(isOn: Binding(
                get: { self.settings.useElevenLabs },
                set: { requested in
                    if requested {
                        confirmElevenLabs = true
                    } else {
                        self.settings.useElevenLabs = false
                        ttsService.stopSpeaking()
                    }
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Use ElevenLabs")
                        .font(.subheadline)
                    Text("Your reply text goes to ElevenLabs for speech, including any private details in an answer.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(accent)
            .accessibilityIdentifier("settings.use-elevenlabs")
            .alert("Share text with ElevenLabs?", isPresented: $confirmElevenLabs) {
                Button("Cancel", role: .cancel) {}
                Button("Allow sharing") { self.settings.useElevenLabs = true }
            } message: {
                Text("For speech synthesis, MetaClaw sends preview text and spoken replies to ElevenLabs. These may contain personal information, including results of device actions. Turn this off anytime to use the iOS voice.")
            }

            if let approvedAt = self.settings.elevenLabsApprovedAt {
                Text("Sharing approved \(approvedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                VStack(spacing: 10) {
                    secretSettingsField(
                        label: "API Key",
                        placeholder: "xi-...",
                        editor: elevenLabsKeyEditor,
                        identifier: "settings.elevenlabs-key",
                        removalTitle: "Remove the ElevenLabs key?",
                        removalMessage: "Replies use the iOS voice until you enter a key again."
                    )

                    settingsField(
                        label: "Voice ID",
                        placeholder: "Your ElevenLabs voice ID",
                        text: settings.elevenLabsVoiceID,
                        identifier: "settings.elevenlabs-voice-id"
                    )
                }

                if self.settings.elevenLabsIsConfigured {
                    Button {
                        // The preview reads the stored key: commit a pasted
                        // one first, and ask about an emptied one before
                        // anything plays.
                        guard elevenLabsKeyEditor.commit(to: self.settings) != .awaitingRemovalConfirmation else { return }
                        isTestingVoice = true
                        Task {
                            await ttsService.speak("Hello, I'm \(self.settings.botName). This is how I sound.")
                            isTestingVoice = false
                        }
                    } label: {
                        HStack {
                            if isTestingVoice {
                                ProgressView()
                                    .scaleEffect(0.7)
                            }
                            Text(isTestingVoice ? "Playing…" : "Preview voice")
                                .font(.caption)
                                .fontWeight(.medium)
                        }
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(Color.indigo.opacity(0.12))
                        .foregroundStyle(.indigo)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .disabled(isTestingVoice)
                }

                // Always shown, not just before the credentials are filled in.
                // The fallback is silent — a rejected request is spoken by the
                // system voice with no error anywhere — so the moment the
                // caveat actually matters is AFTER setup, which is exactly when
                // it used to disappear.
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.indigo)
                        .font(.caption)
                        .accessibilityHidden(true)
                    Text(self.settings.elevenLabsIsConfigured
                         ? "If a reply sounds like the iOS system voice instead of yours, ElevenLabs turned the request down — check the API key and voice ID above."
                         : "Enter your API key and voice ID to use your custom voice. Falls back to the iOS voice if unavailable.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.indigo.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .modifier(BrandPanelStyle())
    }

    // MARK: - Hands-Free Card

    private func handsFreeCard(settings: Bindable<AppSettings>) -> some View {
        VStack(spacing: 14) {
            cardHeader("Hands-Free Mode", subtitle: "Wake word activation", icon: "ear.fill")

            Toggle(isOn: settings.handsFreeModeEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Enable Hands-Free")
                        .font(.subheadline)
                    Text("Say \"\(self.settings.botName)\" to start listening")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .tint(.green)
            .accessibilityIdentifier("settings.hands-free")

            HStack(spacing: 8) {
                Image(systemName: "battery.25percent")
                    .foregroundStyle(.orange)
                    .font(.caption)
                    .accessibilityHidden(true)
                Text("Hands-free mode keeps the microphone active and may increase battery usage. On-device recognition is used when available to reduce impact.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.06))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .modifier(BrandPanelStyle())
    }

    // MARK: - Personality Card

    private func personalityCard(settings: Bindable<AppSettings>) -> some View {
        VStack(spacing: 14) {
            cardHeader("Personality", subtitle: "System prompt for your bot", icon: "brain.head.profile.fill")

            TextEditor(text: settings.systemPrompt)
                .font(.subheadline)
                .frame(minHeight: 80)
                .padding(8)
                .scrollContentBackground(.hidden)
                .background(Color(.tertiarySystemFill))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .accessibilityLabel("System prompt")

            // Confirmed, because it overwrites text the user wrote and there
            // is no undo: the editor above can hold a prompt built up over
            // weeks, and this button sat one stray tap away from it.
            Button {
                confirmResetPrompt = true
            } label: {
                Text("Reset to Default")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .confirmationDialog(
                "Reset the personality prompt?",
                isPresented: $confirmResetPrompt,
                titleVisibility: .visible
            ) {
                Button("Reset to Default", role: .destructive) {
                    settings.wrappedValue.systemPrompt = AppSettings.defaultSystemPrompt(
                        for: self.settings.botName
                    )
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Your own wording is replaced with the built-in prompt. This can't be undone.")
            }
        }
        .modifier(BrandPanelStyle())
    }

    // MARK: - About Card

    /// No header of its own: it is the only card on the About page, whose
    /// heading already names it.
    private var aboutCard: some View {
        VStack(spacing: 8) {
            NavigationLink {
                ReleaseInformationView(page: .privacy)
            } label: {
                informationRow("Privacy Policy", icon: "hand.raised")
            }
            .accessibilityIdentifier("settings.about.privacy")
            NavigationLink {
                ReleaseInformationView(page: .terms)
            } label: {
                informationRow("Terms of Use", icon: "doc.text")
            }
            .accessibilityIdentifier("settings.about.terms")
            NavigationLink {
                ReleaseInformationView(page: .support)
            } label: {
                informationRow("Support", icon: "questionmark.circle")
            }
            .accessibilityIdentifier("settings.about.support")
            Divider()
            aboutRow(label: "Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0")
            aboutRow(label: "Gateway", value: settings.gatewayAddress.isEmpty ? "Not set" : settings.gatewayAddress)
            aboutRow(label: "Saved", value: "\(settings.savedConnections.count) connection\(settings.savedConnections.count == 1 ? "" : "s")")
        }
        .modifier(BrandPanelStyle())
    }

    private func informationRow(_ title: String, icon: String) -> some View {
        HStack {
            Label(title, systemImage: icon)
            Spacer()
            Image(systemName: "chevron.right").font(.caption).accessibilityHidden(true)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    // MARK: - Helpers

    /// What a chip reads, given the chips beside it.
    ///
    /// `AppSettings.uniqueConnectionLabel` de-duplicates at SAVE time only, and
    /// a stored `SavedConnection.label` is deliberately never rewritten — so an
    /// install that already collided keeps two chips reading "Home (LAN)",
    /// identical apart from which one carries the checkmark, either of which
    /// swaps the gateway address AND the bearer on one tap. Disambiguate at
    /// render; nothing stored is touched.
    static func chipLabel(for connection: SavedConnection,
                          among connections: [SavedConnection]) -> String {
        let collides = connections.contains {
            $0.id != connection.id && $0.label == connection.label
        }
        return collides ? "\(connection.label) · \(connection.address)" : connection.label
    }

    /// Whether an edit of an address field — this card's, or onboarding's —
    /// has to release the socket the service holds.
    ///
    /// Asked of the socket's state, not `OpenClawService.isConnected`. That
    /// also requires the socket's endpoint to match the address field, and an
    /// `onChange` of the field runs after the field already holds the NEW
    /// address — so it read false on every edit, the release never ran, and
    /// the gateway just left kept its socket and the bearer it was given.
    static func addressEditReleasesSocket(_ service: OpenClawService,
                                          from old: String, to new: String) -> Bool {
        AppSettings.addressEditReleasesSocket(
            isConnected: service.connectionState == .connected, from: old, to: new)
    }

    // MARK: - State tints
    //
    // The Check connection button paints its state colour as BOTH the 12% fill
    // and the label at full strength, which is what makes the system colours
    // unreadable here in light mode. The tints themselves live in
    // `BrandTint` (Utilities/BrandTheme.swift), beside `brandAccent(for:)`,
    // because Onboarding's connection button has the same shape and the same
    // problem and must not reach into this view for its palette.

    /// Sentence case and a verb for what the tap does now: it checks the link
    /// as often as it tests a new one.
    private var testButtonText: String {
        switch openClawService.connectionState {
        case .connected: "Connected"
        case .error: "Retry connection"
        default: "Check connection"
        }
    }

    private var testButtonColor: Color {
        switch openClawService.connectionState {
        case .connected: BrandTint.color(BrandTint.connectedTintRGB(for: colorScheme))
        case .error: BrandTint.color(BrandTint.warningTintRGB(for: colorScheme))
        default: accent
        }
    }

    /// A plain text row. Secrets never come through here: a secure field
    /// bound straight to a stored secret erased it on one stray Backspace —
    /// see `secretSettingsField`.
    ///
    /// The visible caption above the field is not what VoiceOver reads for
    /// it — that is the placeholder — so the caption is also its label.
    private func settingsField(
        label: String,
        placeholder: String,
        text: Binding<String>,
        identifier: String,
        keyboard: UIKeyboardType = .default
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(placeholder, text: text)
                .keyboardType(keyboard)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(.tertiarySystemFill))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityLabel(label)
                .accessibilityIdentifier(identifier)
        }
    }

    /// The same row for a secret, editing a draft (`SecretField`).
    private func secretSettingsField(
        label: String,
        placeholder: String,
        editor: SecretFieldEditor,
        identifier: String,
        removalTitle: String,
        removalMessage: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            SecretField(
                placeholder: placeholder,
                editor: editor,
                removalTitle: removalTitle,
                removalMessage: removalMessage
            )
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.tertiarySystemFill))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityLabel(label)
            .accessibilityIdentifier(identifier)
        }
    }

    private func aboutRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.subheadline)
                .fontWeight(.medium)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Secret fields

/// What a secure field in Settings or onboarding holds between the first
/// keystroke and the commit.
///
/// Those fields were bound straight to the stored secret, so every keystroke
/// was a Keychain write, and a keystroke that left the field empty was an
/// erase: `AppSettings.gatewayToken`'s didSet hands "" to `saveToKeychain`,
/// which treats an empty write as the deliberate delete. iOS empties a secure
/// field on the first edit after it regains focus, so one Backspace — or one
/// cut — in a populated Token field deleted the stored bearer in a single
/// step, and the socket staying up hid it until the next request went out
/// with an empty `Bearer`. The ElevenLabs key was the same field with a
/// quieter failure: replies went back to the iOS voice with no error.
///
/// Now the field edits `text`, and the stored secret changes only on
/// `commit` — Return, leaving the field, or an action about to read the
/// secret — and only if the text was edited. A non-empty edit replaces the
/// secret. An empty one is never a replacement: it asks first, and leaving
/// the screen without answering keeps the secret.
///
/// Here rather than beside `AppSettings`, because nothing but these two
/// views edits a secret through a field, and the model's own contract — an
/// empty write is an erase — is unchanged.
@Observable
final class SecretFieldEditor {
    nonisolated enum Commit: Equatable, Sendable {
        /// Nothing was edited, or an empty edit was abandoned; the secret is
        /// what it was.
        case unchanged
        /// The edited text is now the stored secret.
        case replaced
        /// The field was emptied; `isConfirmingRemoval` asks before anything
        /// is erased. The caller should not go on to use the secret.
        case awaitingRemovalConfirmation
    }

    /// The Token fields' removal message, shared so Settings and onboarding
    /// describe the same erase the same way.
    static let gatewayTokenRemovalMessage = "This removes the active gateway token and stops sharing. Saved connections keep their own copies until you remove them."

    /// Which secret this field edits.
    let keyPath: ReferenceWritableKeyPath<AppSettings, String>
    /// What the field shows and the user edits.
    var text = ""
    /// The stored secret this text was last in step with.
    private(set) var baseline = ""
    /// Drives the confirmation dialog for an emptied field.
    var isConfirmingRemoval = false

    init(_ keyPath: ReferenceWritableKeyPath<AppSettings, String>) {
        self.keyPath = keyPath
    }

    private var gatewayAtEdit: String?

    /// A pending draft belongs to the address that was visible when it
    /// was entered. Never commit it after an address change.
    func observeGateway(in settings: AppSettings) {
        guard keyPath == \AppSettings.gatewayToken else { return }
        let address = settings.gatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if let gatewayAtEdit, gatewayAtEdit != address {
            isConfirmingRemoval = false
            resync(with: settings)
        }
        gatewayAtEdit = address
    }

    /// Whether the user has edited the field since it was last in step.
    var isEdited: Bool { text != baseline }

    /// The stored secret changed under the field — a saved-connection chip
    /// swapped the gateway and its token, say. An unedited field follows it;
    /// an edit in progress is the user's and stays.
    func storedValueChanged(to stored: String) {
        guard !isEdited else { return }
        text = stored
        baseline = stored
    }

    /// Apply the edit, if there is one.
    ///
    /// - Parameter askBeforeRemoving: false where no dialog can be shown (the
    ///   field is leaving the screen, or a chip is about to swap the token):
    ///   an emptied field then reverts, because an erase is the one outcome
    ///   that cannot be undone.
    @discardableResult
    func commit(to settings: AppSettings, askBeforeRemoving: Bool = true) -> Commit {
        observeGateway(in: settings)
        guard isEdited else { return .unchanged }
        guard text.isEmpty else {
            settings[keyPath: keyPath] = text
            resync(with: settings)
            return .replaced
        }
        guard askBeforeRemoving else {
            // Also withdraws a question already asked: the editor outlives
            // the field, and a dialog left pending would pop up the next time
            // the page appeared, about an edit that no longer exists.
            isConfirmingRemoval = false
            resync(with: settings)
            return .unchanged
        }
        isConfirmingRemoval = true
        return .awaitingRemovalConfirmation
    }

    /// The user confirmed: erase the secret.
    func confirmRemoval(in settings: AppSettings) {
        observeGateway(in: settings)
        guard isConfirmingRemoval else { return }
        isConfirmingRemoval = false
        settings[keyPath: keyPath] = ""
        resync(with: settings)
    }

    /// The user kept the secret, or dismissed the question.
    func cancelRemoval(in settings: AppSettings) {
        isConfirmingRemoval = false
        resync(with: settings)
    }

    private func resync(with settings: AppSettings) {
        text = settings[keyPath: keyPath]
        baseline = text
    }
}

/// A secure field that edits a `SecretFieldEditor` draft rather than the
/// stored secret, so no keystroke reaches the Keychain — see that type for
/// what one stray Backspace used to erase. Used by Settings and onboarding.
///
/// Commits when the user presses Return or leaves the field. An emptied field
/// asks `removalTitle` before anything is erased; one that leaves the screen
/// without an answer keeps the secret.
struct SecretField: View {
    @Environment(AppSettings.self) private var settings
    let placeholder: String
    let editor: SecretFieldEditor
    let removalTitle: String
    let removalMessage: String
    @FocusState private var isFocused: Bool

    var body: some View {
        @Bindable var editor = editor
        SecureField(placeholder, text: $editor.text)
            .focused($isFocused)
            .onChange(of: settings.gatewayAddress, initial: true) { _, _ in
                editor.observeGateway(in: settings)
            }
            .onSubmit { editor.commit(to: settings) }
            .onChange(of: isFocused) { _, focused in
                if !focused { editor.commit(to: settings) }
            }
            // Keeps an unedited field in step with the stored secret: a chip
            // switch changes it underneath.
            .onChange(of: settings[keyPath: editor.keyPath], initial: true) { _, stored in
                editor.storedValueChanged(to: stored)
            }
            .onDisappear { editor.commit(to: settings, askBeforeRemoving: false) }
            .confirmationDialog(
                removalTitle,
                isPresented: Binding(
                    get: { editor.isConfirmingRemoval },
                    // Dismissed without an answer: keep the secret. Harmless
                    // after Remove too — that has already cleared the draft.
                    set: { presented in if !presented { editor.cancelRemoval(in: settings) } }
                ),
                titleVisibility: .visible
            ) {
                Button("Remove", role: .destructive) { editor.confirmRemoval(in: settings) }
                Button("Keep", role: .cancel) { editor.cancelRemoval(in: settings) }
            } message: {
                Text(removalMessage)
            }
    }
}

/// The same affirmative choice is required during onboarding and after
/// editing a connection. A dismissed sheet grants no permission.
struct GatewaySharingReview: View {
    let scope: AppSettings.SharingScope
    @Environment(AppSettings.self) private var settings
    @Environment(OpenClawService.self) private var gateway
    @Environment(\.dismiss) private var dismiss

    static var disclosure: String {
        let extras = AppEdition.includesGlasses ? " and photos you choose to share" : ""
        return "To connect, MetaClaw sends your gateway credentials, a device identifier and pairing details to this gateway. For answers, it sends your prompt, recent chat and transcribed questions\(extras). If you enable device actions, results can include contacts, calendar details and location. The gateway can forward your content to third-party AI providers. They may store it under their own policies."
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Label("Share with this gateway and its AI providers?", systemImage: "hand.raised")
                        .font(.title2.bold())
                    VStack(alignment: .leading, spacing: 5) {
                        Text(scope.address).font(.headline)
                        Text("Model · \(scope.model)").foregroundStyle(.secondary)
                    }
                    Text(Self.disclosure)
                    if OpenClawService.usesCleartextTransport(scope.address) {
                        Label("This connection is unencrypted. Others on this network can read credentials and chat.", systemImage: "lock.open")
                            .font(.callout.bold())
                    }
                    Text("Only continue if you trust the gateway and know which providers it uses. You can stop future sharing in Settings → Connections. This will not delete information already sent.")
                        .font(.callout)
                    NavigationLink("Privacy Policy") { ReleaseInformationView(page: .privacy) }
                    Button {
                        guard settings.approveSharing(for: scope) else { dismiss(); return }
                        let session = settings.gatewaySessionID
                        dismiss()
                        Task {
                            guard settings.gatewaySessionID == session else { return }
                            await gateway.checkConnection()
                            if settings.gatewaySessionID == session, gateway.isConnected {
                                settings.saveCurrentConnection()
                            }
                        }
                    } label: {
                        Text("Allow sharing & connect").frame(maxWidth: .infinity, minHeight: 36)
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("sharing.allow")
                    Button("Don’t allow", role: .cancel) { dismiss() }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .accessibilityIdentifier("sharing.decline")
                }
                .padding(24)
                .fixedSize(horizontal: false, vertical: true)
            }
            .navigationTitle("AI sharing")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

/// Shared by onboarding and Settings. A pending replacement never survives
/// process exit as plaintext and cannot be retried with the old saved value.
struct GatewayStorageNotice: View {
    let settings: AppSettings
    @State private var confirmRemoval = false

    var body: some View {
        if let notice = settings.savedConnectionNotice {
            Label(notice, systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let issue = settings.gatewayStorageIssue {
            VStack(alignment: .leading, spacing: 6) {
                Label(issue.message, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
                switch issue {
                case .unreadable, .unsaved, .deletion:
                    Button(issue == .deletion ? "Retry removal" : "Retry Keychain") {
                        settings.retryGatewayStorage()
                    }
                case .reenter:
                    Button("Remove saved token", role: .destructive) { confirmRemoval = true }
                        .confirmationDialog("Forget the gateway token?", isPresented: $confirmRemoval) {
                            Button("Remove token", role: .destructive) {
                                if settings.gatewayStorageIssue == .reenter { settings.gatewayToken = "" }
                            }
                        } message: { Text(SecretFieldEditor.gatewayTokenRemovalMessage) }
                case .approval:
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
