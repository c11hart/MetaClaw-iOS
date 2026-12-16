import SwiftUI

struct OnboardingView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(OpenClawService.self) private var openClawService
    @Environment(SpeechRecognitionService.self) private var speechService

    @Environment(\.colorScheme) private var colorScheme
    @State private var currentPage = 0
    @State private var sharingReview: AppSettings.SharingScope?
    /// The Token field's draft — see `SecretFieldEditor`. Here rather than in
    /// the field because Test Connection, Next and Start commit it first.
    @State private var tokenEditor = SecretFieldEditor(\.gatewayToken)

    private var accent: Color { Color.brandAccent(for: colorScheme) }

    /// Text and glyphs on an `accent` fill. White read ~3.4:1 on coral, the
    /// dark-mode accent — under the 4.5:1 a `.headline` label needs, on the
    /// buttons that carry the user through setup.
    private var onAccent: Color { Color.brandOnAccent(for: colorScheme) }

    /// Whether the Bot Name field is still waiting on the user.
    ///
    /// The FIELD, not the resolved name: `settings.botName` is never empty, so
    /// gating on it would leave Next enabled on a blank form. Trimmed, because
    /// a name of nothing but spaces is one `AppSettings.resolvedBotName` will
    /// silently replace with "Nova" — the button would advance past a name
    /// the user believes they entered. Only the gate trims; the field itself
    /// still holds exactly what was typed, so a half-typed name is never
    /// rewritten mid-edit.
    private var botNameFieldIsBlank: Bool {
        settings.botNameRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ZStack {
            Color(.systemBackground)
                .ignoresSafeArea()

            TabView(selection: $currentPage) {
                page { welcomeBody }.tag(0)
                page { botNameBody }.tag(1)
                page { gatewayBody }.tag(2)
                page { permissionsBody }.tag(3)
                page { readyBody }.tag(4)
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .animation(.easeInOut(duration: 0.3), value: currentPage)
            .sheet(item: $sharingReview) { scope in
                GatewaySharingReview(scope: scope)
            }
            .onChange(of: settings.gatewaySessionID) { _, _ in
                if !settings.hasGatewayConsent { openClawService.disconnect() }
            }
        }
    }

    /// Every page is a fixed-height column, and a paging `TabView` clips what
    /// does not fit rather than scrolling it. At larger Dynamic Type sizes —
    /// and on the two pages that take text, whenever the keyboard is up — the
    /// Back/Next row was pushed off the bottom edge with no way to reach it,
    /// and so no way out of onboarding at all.
    ///
    /// `minHeight: geo.size.height` is what keeps this from being a redesign:
    /// while the content fits, the `Spacer()`s still expand and each page
    /// renders exactly as it did before. It starts scrolling only once the
    /// content genuinely overflows.
    private func page<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let content = content()
        return GeometryReader { geo in
            ScrollView {
                content.frame(minHeight: geo.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    // MARK: - Welcome Page

    private var welcomeBody: some View {
        VStack(spacing: 32) {
            Spacer()

            Image("AppIcon-Display")
                .resizable()
                .scaledToFit()
                .frame(width: 120, height: 120)
                .clipShape(RoundedRectangle(cornerRadius: 28))

            VStack(spacing: 12) {
                Text("Welcome to MetaClaw")
                    .font(.largeTitle)
                    .fontWeight(.bold)

                Text((AppEdition.includesGlasses ? "Talk to your own OpenClaw gateway from your phone or compatible smart glasses." : "Type or talk to your OpenClaw assistant from your iPhone."))
                    .padding(.horizontal, 28)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Spacer()

            pageIndicator(current: 0, total: 5)

            Button {
                currentPage = 1
            } label: {
                Text("Get Started")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(accent)
                    .foregroundStyle(onAccent)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .accessibilityIdentifier("onboarding.get-started")
            .padding(.horizontal, 24)
            .padding(.bottom, 32)
        }
    }

    // MARK: - Bot Name Page

    private var botNameBody: some View {
        VStack(spacing: 32) {
            Spacer()

            @Bindable var s = settings

            ZStack {
                Circle()
                    .fill(accent.opacity(0.15))
                    .frame(width: 100, height: 100)
                Text(String(settings.botName.prefix(1)).uppercased())
                    .font(.system(size: 44, weight: .bold))
                    .foregroundStyle(accent)
            }

            VStack(spacing: 12) {
                Text("Name Your Assistant")
                    .font(.title2)
                    .fontWeight(.bold)

                Text("Give your AI assistant a name.\nYou can change this later in Settings.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            // The RAW name, so clearing the field to retype it is not fought
            // per keystroke; `AppSettings.botName` — read by the avatar glyph
            // above, the wake-word matcher and every interpolation — resolves a
            // blank entry to the placeholder this field already shows.
            TextField("Nova", text: $s.botNameRaw)
                .font(.title3)
                .fontWeight(.semibold)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .background(Color(.tertiarySystemFill))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 48)
                .autocorrectionDisabled()

            Spacer()

            pageIndicator(current: 1, total: 5)

            HStack(spacing: 12) {
                Button {
                    currentPage = 0
                } label: {
                    Text("Back")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color(.secondarySystemFill))
                        .foregroundStyle(.secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }

                Button {
                    currentPage = 2
                } label: {
                    Text("Next")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(botNameFieldIsBlank ? Color(.secondarySystemFill) : accent)
                        .foregroundStyle(botNameFieldIsBlank ? Color.secondary : onAccent)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }
                .disabled(botNameFieldIsBlank)
                .accessibilityIdentifier("onboarding.name.next")
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 32)
        }
    }

    // MARK: - Gateway Page

    private var gatewayBody: some View {
        VStack(spacing: 24) {
            Spacer()

            @Bindable var s = settings

            ZStack {
                RoundedRectangle(cornerRadius: 20)
                    .fill(Color.green.opacity(0.15))
                    .frame(width: 100, height: 100)
                Image(systemName: "server.rack")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(.green)
            }

            VStack(spacing: 12) {
                Text("Connect to Gateway")
                    .font(.title2)
                    .fontWeight(.bold)

                Text((AppEdition.includesGlasses ? "Use a gateway you trust. It receives your messages, transcripts and any photos you choose to share, and may forward them to its AI provider." : "Use a gateway you trust. It receives your messages and transcripts and may forward them to its AI provider."))
                    .padding(.horizontal, 24)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            VStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Gateway Address")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("192.168.1.100:18789", text: $s.gatewayAddress)
                        .keyboardType(.URL)
                        // The Test Connection button below opens a real
                        // socket, and nothing closes it when this field is then
                        // edited: the gateway just left keeps that socket —
                        // still delivering, still holding the bearer it was
                        // given — for the rest of the session, while onboarding
                        // finishes pointed somewhere else. The same decision
                        // as the Settings copy of this field.
                        .onChange(of: settings.gatewayAddress) { old, new in
                            if SettingsView.addressEditReleasesSocket(openClawService, from: old, to: new) {
                                openClawService.disconnect()
                            }
                        }
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color(.tertiarySystemFill))
                        .clipShape(RoundedRectangle(cornerRadius: 10))

                    // A private address has no usable certificate, so it
                    // connects in the clear. Legitimate on a home LAN, but it
                    // must never be silent: the token and everything in the
                    // conversation cross the wire readable.
                    if OpenClawService.usesCleartextTransport(s.gatewayAddress) {
                        Label(
                            "Use HTTPS when possible. An unencrypted local connection exposes your token and conversations to others on the network. Remote gateways require HTTPS.",
                            systemImage: "lock.open.trianglebadge.exclamationmark"
                        )
                        .font(.caption2)
                        // Full strength on the plain background, so the same
                        // ~2.0:1 that made the button unreadable applied here
                        // too — and this is the one line that says the token
                        // crosses the wire in the clear.
                        .foregroundStyle(BrandTint.color(BrandTint.warningTintRGB(for: colorScheme)))
                        .fixedSize(horizontal: false, vertical: true)
                    }

                    // .secondary, not .tertiary: at caption2 the tertiary
                    // label sits under the 4.5:1 contrast minimum, and this
                    // line is the only place the accepted address formats are
                    // spelled out.
                    Text("Try https://gateway.example.com or 192.168.1.50:18789. Editing the address clears the token field.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("Token")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    // A draft, not the stored token: bound straight to
                    // `gatewayToken`, one Backspace in a populated field —
                    // which iOS empties on the first edit after refocus —
                    // deleted the saved bearer. See `SecretFieldEditor`.
                    SecretField(
                        placeholder: "Bearer token",
                        editor: tokenEditor,
                        removalTitle: "Forget the gateway token?",
                        removalMessage: SecretFieldEditor.gatewayTokenRemovalMessage
                    )
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(Color(.tertiarySystemFill))
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
            .padding(.horizontal, 24)

            // Why it failed, in its own row rather than inside the button's
            // label. Settings shows the same reason the same way.
            if case .error(let msg) = openClawService.connectionState {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 24)
            }

            // Test connection button
            Button {
                // Reads the stored token: a pasted one is committed first, and
                // an emptied field is asked about before anything is tested.
                guard tokenEditor.commit(to: settings) != .awaitingRemovalConfirmation else { return }
                if settings.sharingNeedsReview, let scope = settings.sharingScope {
                    sharingReview = scope
                    return
                }
                Task {
                    await openClawService.checkConnection()
                    if openClawService.connectionState == .connected {
                        settings.saveCurrentConnection()
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    if openClawService.connectionState == .connecting {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(0.8)
                    }
                    Text(settings.sharingNeedsReview ? "Review sharing & connect" : connectionButtonText)
                        .font(.subheadline)
                        .fontWeight(.medium)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(connectionButtonColor.opacity(0.15))
                .foregroundStyle(connectionButtonColor)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .padding(.horizontal, 24)

            Spacer()

            pageIndicator(current: 2, total: 5)

            HStack(spacing: 12) {
                Button {
                    currentPage = 1
                } label: {
                    Text("Back")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color(.secondarySystemFill))
                        .foregroundStyle(.secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }

                Button {
                    // No page left here to ask on, so an emptied field
                    // reverts rather than erasing; a typed token is kept.
                    tokenEditor.commit(to: settings, askBeforeRemoving: false)
                    currentPage = 3
                } label: {
                    Text(settings.sharingNeedsReview ? "Set up later" : "Next")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(accent)
                        .foregroundStyle(onAccent)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }
                .accessibilityIdentifier("onboarding.gateway.next")
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 32)
        }
    }

    // MARK: - Permissions Page

    private var permissionsBody: some View {
        VStack(spacing: 32) {
            Spacer()

            ZStack {
                RoundedRectangle(cornerRadius: 20)
                    .fill(Color.orange.opacity(0.15))
                    .frame(width: 100, height: 100)
                Image(systemName: "shield.checkered")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(.orange)
            }

            VStack(spacing: 12) {
                Text("Permissions")
                    .font(.title2)
                    .fontWeight(.bold)

                Text((AppEdition.includesGlasses ? "Use text chat without microphone access. Voice and glasses are optional." : "Type without granting microphone access. Voice is optional."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            VStack(spacing: 0) {
                permissionRow(
                    icon: "mic.fill",
                    color: accent,
                    title: "Microphone",
                    subtitle: "Listen to your voice commands"
                )
                Divider().padding(.leading, 56)
                permissionRow(
                    icon: "waveform",
                    color: .blue,
                    title: "Speech Recognition",
                    subtitle: "Transcribe questions locally or with Apple"
                )
                Divider().padding(.leading, 56)
                #if !METACLAW_PHONE
                permissionRow(
                    icon: "antenna.radiowaves.left.and.right",
                    color: .gray,
                    title: "Bluetooth",
                    subtitle: "Connect to Meta glasses"
                )
                Divider().padding(.leading, 56)
                #endif
                permissionRow(
                    icon: "network",
                    color: .green,
                    title: "Local Network",
                    subtitle: (AppEdition.includesGlasses ? "Reach your gateway and glasses over Wi-Fi" : "Reach a gateway on your Wi-Fi network")
                )
            }
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .modifier(GlassCardModifier())
            .padding(.horizontal, 24)

            Text((AppEdition.includesGlasses ? "Automatic device actions and photos with voice questions start off. You can opt in under Settings → Assistant." : "Automatic device actions start off. You can opt in under Settings → Assistant."))
                .padding(.horizontal, 24)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Spacer()

            pageIndicator(current: 3, total: 5)

            HStack(spacing: 12) {
                Button {
                    currentPage = 2
                } label: {
                    Text("Back")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color(.secondarySystemFill))
                        .foregroundStyle(.secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }

                Button {
                    currentPage = 4
                } label: {
                    Text("Next")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(accent)
                        .foregroundStyle(onAccent)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }
                .accessibilityIdentifier("onboarding.permissions.next")
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 32)
        }
    }

    // MARK: - Ready Page

    private var readyBody: some View {
        VStack(spacing: 32) {
            Spacer()

            ZStack {
                Circle()
                    .fill(accent.opacity(0.15))
                    .frame(width: 120, height: 120)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(accent)
            }

            VStack(spacing: 12) {
                Text("You're All Set")
                    .font(.title)
                    .fontWeight(.bold)

                Text(settings.hasGatewayConsent ? (AppEdition.includesGlasses ? "Start chatting on your phone. Pair smart glasses anytime in the Glasses tab." : "Start chatting with your assistant.") : "Set up your gateway and review AI sharing in Settings → Connections to start chatting.")
                    .padding(.horizontal, 24)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            // Summary
            VStack(spacing: 0) {
                summaryRow(label: "Assistant", value: settings.botName, icon: "person.circle.fill", color: accent)
                Divider().padding(.leading, 56)
                summaryRow(
                    label: "Gateway",
                    value: settings.gatewayAddress.isEmpty ? "Not configured" : settings.gatewayAddress,
                    icon: "server.rack",
                    color: .green
                )
            }
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .modifier(GlassCardModifier())
            .padding(.horizontal, 24)

            Spacer()

            pageIndicator(current: 4, total: 5)

            Button {
                // Commit a token still in the field (a swipe past the gateway
                // page skips its Next): the dial below reads the stored one.
                // An emptied field reverts here — there is no page left to
                // ask on.
                tokenEditor.commit(to: settings, askBeforeRemoving: false)
                Self.finish(settings, gatewayConnected: openClawService.isConnected) {
                    Task { await openClawService.checkConnection() }
                }
            } label: {
                Text("Start Using MetaClaw")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(accent)
                    .foregroundStyle(onAccent)
                    .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .accessibilityIdentifier("onboarding.start")
            .padding(.horizontal, 24)
            .padding(.bottom, 32)
        }
    }

    // MARK: - Helpers

    /// What "Start Using MetaClaw" does: finish onboarding, and open the
    /// gateway link if nothing has.
    ///
    /// The app dials on its own in one place, the launch `.task` — which on a
    /// first run found the address empty, because onboarding had not happened
    /// yet — and the scene's `.active` handler never dials. So a user who
    /// typed the address and token, skipped Test Connection and tapped Start
    /// had no socket at all until their first chat (`ensureConnected` dials
    /// before a turn), and Settings read "Not Connected" the whole time.
    ///
    /// No dial with no address — `checkConnection` would only turn that into
    /// an error on a Settings screen the user has not opened — and none over
    /// a link Test Connection already brought up, which a second dial would
    /// open with `disconnect()` and tear down. `dial` is the service call in
    /// the app and a counter in the tests.
    static func finish(_ settings: AppSettings, gatewayConnected: Bool, dial: () -> Void) {
        settings.hasCompletedOnboarding = true
        let address = settings.gatewayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, settings.hasGatewayConsent, !gatewayConnected else { return }
        dial()
    }

    /// The button keeps a verb in every state. It used to render the failure
    /// message inside its own label — a handshake error carries the whole
    /// URLError sentence, so a one-line pill grew into a five-line block that
    /// pushed the page indicator and the Back/Next row off the bottom. The
    /// reason now lives in a detail row above, the way Settings shows it.
    private var connectionButtonText: String {
        switch openClawService.connectionState {
        case .connected: "Connected"
        case .connecting: "Testing..."
        case .error: "Retry Connection"
        case .disconnected: "Test Connection"
        }
    }

    /// The button paints this colour as BOTH the 15% fill and the
    /// `.subheadline` label on top of it, so the label is read against its own
    /// tint. `systemGreen`/`systemOrange`/`systemRed` compute to ~2.0-2.9:1
    /// that way in light mode; `BrandTint` darkens only the light values and
    /// keeps the system ones in dark mode, where they already measure ~6:1.
    /// The idle `accent` case is `brandNavy`, which was never the problem.
    private var connectionButtonColor: Color {
        switch openClawService.connectionState {
        case .connected: BrandTint.color(BrandTint.connectedTintRGB(for: colorScheme))
        case .connecting: BrandTint.color(BrandTint.warningTintRGB(for: colorScheme))
        case .error: BrandTint.color(BrandTint.errorTintRGB(for: colorScheme))
        case .disconnected: accent
        }
    }

    private func pageIndicator(current: Int, total: Int) -> some View {
        HStack(spacing: 8) {
            ForEach(0..<total, id: \.self) { index in
                Capsule()
                    .fill(index == current ? accent : Color(.tertiarySystemFill))
                    .frame(width: index == current ? 24 : 8, height: 8)
            }
        }
        .padding(.bottom, 8)
    }

    private func permissionRow(icon: String, color: Color, title: String, subtitle: String) -> some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(color.opacity(0.15))
                    .frame(width: 36, height: 36)
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(color)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline)
                    .fontWeight(.medium)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func summaryRow(label: String, value: String, icon: String, color: Color) -> some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(color.opacity(0.15))
                    .frame(width: 36, height: 36)
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(color)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.subheadline)
                    .fontWeight(.medium)
            }

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}
