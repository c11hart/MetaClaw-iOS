import SwiftUI

struct GlassesStatusView: View {
    @Environment(GlassesConnectionManager.self) private var glassesManager
    @Environment(GlassesDisplayService.self) private var glassesDisplay
    @Environment(AppSettings.self) private var settings
    @Environment(\.colorScheme) private var colorScheme
    @State private var showCaptureFlash = false
    @State private var confirmForget = false
    @State private var capturedPhoto: UIImage?

    private var accent: Color { Color.brandAccent(for: colorScheme) }

    /// Text on an `accent` fill. White is right on navy and wrong on coral —
    /// about 3.4:1 in dark mode, under what a button label needs — so the
    /// pairing comes from the design system rather than a literal.
    private var onAccent: Color { Color.brandOnAccent(for: colorScheme) }

    /// Decode a capture off the main actor and at a sane size.
    ///
    /// Glasses stills are multi-megabyte JPEGs. Decoding one in `body` cost a
    /// full-resolution decode on the main thread on EVERY body pass — and while
    /// the stream is running that is roughly fifteen times a second, because
    /// each new frame invalidates the view. The thumbnail is drawn a few
    /// hundred points wide, so 1024px on the long edge is more than the card
    /// can show.
    private static func decodeCapture(_ data: Data) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            guard let source = UIImage(data: data) else { return nil }
            let limit: CGFloat = 1024
            let longEdge = max(source.size.width, source.size.height)
            guard longEdge > limit else { return source }
            let scale = limit / longEdge
            // Target the image's own aspect ratio — a square box would letterbox
            // the result into transparent margins.
            let target = CGSize(
                width: source.size.width * scale,
                height: source.size.height * scale
            )
            return UIGraphicsImageRenderer(size: target).image { _ in
                source.draw(in: CGRect(origin: .zero, size: target))
            }
        }.value
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    BrandSectionHeading(
                        title: "On your glasses",
                        subtitle: "Connect your Meta glasses to ClawLens and manage their camera and lens.")
                        .padding(.bottom, 2)
                    // Each card is a finished view; the panel is what gives
                    // them one padding, radius and edge rather than each
                    // drawing its own.
                    BrandPanel { connectionCard }
                    if glassesManager.connectionState.isConnected {
                        BrandPanel { cameraCard }
                    }
                    if glassesManager.isStreaming {
                        BrandPanel { livePreviewCard }
                    }
                    if let capturedPhoto {
                        BrandPanel { capturedPhotoCard(capturedPhoto) }
                    }
                }
                .padding(.horizontal)
                .padding(.top, 20)
                .padding(.bottom, 24)
                .task(id: glassesManager.latestPhotoData) {
                    guard let data = glassesManager.latestPhotoData else { return }
                    let decoded = await Self.decodeCapture(data)
                    // Publish only if this is still the newest capture, or if
                    // the mailbox has been emptied by the stream standing down
                    // (nothing else is coming, so this decode is the last word).
                    // Testing cancellation instead would throw the image away
                    // in exactly that teardown case, because clearing the bytes
                    // is itself what cancels this task.
                    let current = glassesManager.latestPhotoData
                    guard let decoded, current == nil || current == data else { return }
                    capturedPhoto = decoded
                }
            }
            // Pinned, not scrolled with the content. `lastError` is the only
            // channel this screen reports failures on — a refused Capture, a
            // denied camera permission, every stream error — and it used to be
            // the first child of the VStack, several hundred points above the
            // Capture button that raises half of those messages. Raised while
            // the user was down at the Live Preview card it appeared entirely
            // off screen, so the failure was silent and the same tap was
            // repeated. As an inset it is visible at any scroll offset; the
            // material is what keeps it readable while the cards slide
            // underneath it.
            .safeAreaInset(edge: .top, spacing: 0) {
                if let error = glassesManager.lastError {
                    errorBanner(error)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                        .background(.regularMaterial)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .background { BrandPageBackground() }
            .navigationTitle("Glasses")
            .navigationBarTitleDisplayMode(.inline)
            // A pair the devices stream named before its device handle
            // resolved has no lens answer yet, and nothing else asks again
            // within a foreground run. This tab is where the answer shows —
            // the lens row below is gated on it — so it asks as it appears.
            .onAppear { _ = glassesManager.resolveDisplaySupport() }
        }
    }

    // MARK: - Error Banner

    private func errorBanner(_ error: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(error)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button {
                glassesManager.dismissError()
            } label: {
                // 24pt circle as drawn, 44pt as touched: the
                // visual is unchanged, the hit target now meets
                // the minimum.
                Image(systemName: "xmark")
                    .font(.caption2)
                    .fontWeight(.bold)
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(Color(.tertiarySystemFill))
                    .clipShape(Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Dismiss")
        }
        .padding(12)
        .background(Color.orange.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Connection Card

    private var connectionCard: some View {
        VStack(spacing: 16) {
            HStack {
                // The badge names the card, not the state. The state is the
                // status line beside it and the checkmark after it — words and
                // a shape — so turning the glyph green as well said nothing
                // those two did not.
                BrandIconBadge(systemName: "eyeglasses")

                VStack(alignment: .leading, spacing: 2) {
                    Text("Meta Glasses")
                        .font(.subheadline)
                        .fontWeight(.semibold)
                    Text(glassesManager.connectionState.displayText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if glassesManager.connectionState.isConnected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }

            // Error detail inline
            if case .error(let msg) = glassesManager.connectionState {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            lensRow

            switch Self.recoveryOption(
                sdkReady: glassesManager.sdkReady,
                connectionState: glassesManager.connectionState,
                hasKnownDevice: glassesManager.currentDeviceId != nil
            ) {
            case .paired(let linkIsUp):
                if !linkIsUp {
                    // Refresh the live link without repeating registration.
                    Button {
                        glassesManager.configure()
                    } label: {
                        Text("Reconnect")
                            .font(.subheadline)
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(accent)
                            .foregroundStyle(onAccent)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    Text("These glasses are already paired with ClawLens. Put them on and make sure they're nearby, then tap Reconnect.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // The button says what the call does: this unpairs the glasses
                // from ClawLens, it does not put the link to sleep. It used to
                // be labelled "Disconnect" and ran on the first tap, so the
                // cheapest-sounding button on the card was the only
                // irreversible one.
                Button(role: .destructive) {
                    confirmForget = true
                } label: {
                    Text("Forget These Glasses")
                        .font(.subheadline)
                        .fontWeight(.medium)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color.red.opacity(0.1))
                        .foregroundStyle(.red)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .confirmationDialog(
                    "Forget these glasses?",
                    isPresented: $confirmForget,
                    titleVisibility: .visible
                ) {
                    Button("Forget These Glasses", role: .destructive) {
                        Task { await glassesManager.unregister() }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("ClawLens unpairs from \(glassesManager.currentDeviceName.isEmpty ? "your glasses" : glassesManager.currentDeviceName). To use them again you'll have to connect from scratch through the Meta AI app.")
                }

            case .retrySetup:
                // Registration is not what is broken here, and offering it is
                // actively harmful: startRegistration() reaches an accessor
                // that traps until the SDK has been configured, so the retry
                // shown *because* configuration failed was the one action that
                // could not survive it. configure() is the only call that can
                // recover this state, so that is what the button runs.
                Button {
                    glassesManager.configure()
                } label: {
                    Text("Retry Setup")
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(accent)
                        .foregroundStyle(onAccent)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }

                Text("ClawLens talks to your glasses through Meta's own software. Install or open the Meta AI app, then tap Retry Setup.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)

            case .register:
                if let sdk = Bundle.main.object(forInfoDictionaryKey: "MWDAT") as? [String: Any],
                   let appID = sdk["MetaAppID"] as? String, appID.isEmpty || appID == "0" {
                    Text("For this development build, verify your Meta developer account and turn on Developer Mode in the Meta AI app before connecting.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button {
                    Task { await glassesManager.startRegistration() }
                } label: {
                    Text(glassesManager.connectionState.isError ? "Retry Connection" : "Connect to Glasses")
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(accent)
                        .foregroundStyle(onAccent)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }
        }
    }

    /// What the connection card offers below the status line.
    enum RecoveryOption: Equatable {
        /// The SDK never came up. Only `configure()` can recover it, and
        /// `startRegistration()` reaches an accessor that traps until it has.
        case retrySetup
        /// A pairing exists, so Forget These Glasses — the one control that can
        /// undo it — is offered, plus a reconnect while the link is down.
        case paired(linkIsUp: Bool)
        /// No pairing yet: registration is the only thing that can make one.
        case register
    }

    /// Which recovery the card offers, decided on whether a PAIRING exists
    /// rather than on what the link is doing.
    ///
    /// `.error` is written over whatever the state was, `.connected` included —
    /// a permission callback the user backed out of is enough. Gating on
    /// `connectionState.isConnected` alone therefore hid Forget These Glasses,
    /// the only control that could undo the pairing, exactly when the card was
    /// stuck; the single button left was "Retry Connection", which ran
    /// `startRegistration()` and could only latch a second, wrongly diagnosed
    /// error on a device that was already registered. `.registered` and
    /// `.deviceFound` are pairings too, and were offered the same dead
    /// registration.
    static func recoveryOption(
        sdkReady: Bool,
        connectionState: GlassesConnectionState,
        hasKnownDevice: Bool
    ) -> RecoveryOption {
        // Checked first, and before `sdkReady`, exactly as the card did: a live
        // link cannot exist without the SDK.
        if connectionState.isConnected { return .paired(linkIsUp: true) }
        guard sdkReady else { return .retrySetup }
        switch connectionState {
        case .registered, .deviceFound:
            // The SDK's own word that registration has already happened.
            return .paired(linkIsUp: false)
        default:
            // `.error` says nothing about the pairing, so ask the device list.
            return hasKnownDevice ? .paired(linkIsUp: false) : .register
        }
    }

    // MARK: - Lens Display Row

    /// One row, and only on glasses that actually have a lens.
    ///
    /// The SDK answers `supportsDisplay` per device and most hardware answers
    /// no, so for most users this row simply does not exist — which is the whole
    /// of what "no change for people without a display" means here. It is also
    /// gated on the answer being KNOWN, so it does not flicker into view while
    /// the device is still resolving.
    @ViewBuilder
    private var lensRow: some View {
        @Bindable var settings = settings
        if glassesManager.displaySupportKnown, glassesManager.supportsDisplay {
            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: $settings.showRepliesOnLens) {
                    Label("Show replies on the lens", systemImage: "eye")
                        .font(.subheadline)
                }
                .tint(accent)

                // The lens's own failures, not the connection's. They are worth
                // showing here because nothing else in the app can: a card that
                // does not arrive is silent by design, since speech carries the
                // reply regardless.
                if settings.showRepliesOnLens, let error = glassesDisplay.lastError {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.tertiarySystemFill).opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
    }

    // MARK: - Camera Card

    /// Disabled only when we KNOW the answer is no. `nil` means we have not
    /// asked yet, and the stream's own check is still the authority — greying
    /// the button out on an unknown would block the ordinary first run.
    private var cameraDenied: Bool {
        glassesManager.cameraPermissionGranted == false
    }

    private var cameraCard: some View {
        VStack(spacing: 14) {
            HStack {
                Label("Camera", systemImage: "camera.fill")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Spacer()
                if glassesManager.isStreaming {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(.red)
                            .frame(width: 6, height: 6)
                        Text("LIVE")
                            .font(.caption2)
                            .fontWeight(.bold)
                            .foregroundStyle(.red)
                    }
                }
            }

            // Camera permission: the button only makes sense while there is
            // something to ask for. Once access is granted it becomes a plain
            // status line — deliberately not a pill, so it doesn't read as a
            // control that does nothing when tapped.
            if glassesManager.cameraPermissionGranted == true {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text("Camera access granted")
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Button {
                    Task { await glassesManager.requestCameraPermission() }
                } label: {
                    Label("Request Camera Access", systemImage: "lock.shield")
                        .font(.caption)
                        .fontWeight(.medium)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color(.tertiarySystemFill))
                        .foregroundStyle(.secondary)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            }

            if glassesManager.isStreaming {
                Button {
                    Task { await glassesManager.stopStreaming() }
                } label: {
                    Label("Stop Stream", systemImage: "stop.fill")
                        .font(.caption)
                        .fontWeight(.medium)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color.red.opacity(0.1))
                        .foregroundStyle(.red)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
            } else {
                Text("Streaming uses the glasses’ Wi-Fi. Allow Local Network access and join the network when prompted.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    Task { await glassesManager.startStreaming() }
                } label: {
                    Label("Start Stream", systemImage: "video.fill")
                        .font(.caption)
                        .fontWeight(.medium)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(cameraDenied
                                    ? Color(.tertiarySystemFill)
                                    : accent.opacity(0.12))
                        .foregroundStyle(cameraDenied ? Color.secondary : accent)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                .disabled(cameraDenied)
            }
        }
        // The permission lives in the Meta AI app, so it can change while we
        // are in the background: re-read it each time the card appears rather
        // than trusting the last answer.
        .task { await glassesManager.refreshCameraPermission() }
    }

    // MARK: - Live Preview

    /// Whether `message` is a refusal `GlassesConnectionManager.capturePhoto()`
    /// just wrote, meaning the shutter never fired.
    ///
    /// The Capture button played its white flash unconditionally, at tap time —
    /// so a capture the device refused (the stream down, the hinges closing)
    /// looked exactly like one that worked, and the "Last Photo" card below went
    /// on showing the previous photo as if it were the new one. The flash is a
    /// shutter confirmation, so it may only play for a shutter that fired.
    ///
    /// `capturePhoto()` is synchronous and reports refusal only by writing
    /// `lastError` — one of two sentences — so reading it after the call is how
    /// the button knows. Matched by prefix, the way
    /// `DeviceActionsService.resultIsFailure` matches its strings, so a reworded
    /// tail cannot silently turn a refusal back into a shutter.
    static func isCaptureFailure(_ message: String?) -> Bool {
        guard let message else { return false }
        return message.hasPrefix("Photo capture failed")
            || message.hasPrefix("Start the camera stream")
    }

    private var livePreviewCard: some View {
        VStack(spacing: 10) {
            HStack {
                Label("Live Preview", systemImage: "eye.fill")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Spacer()
            }

            if let frame = glassesManager.latestFrame {
                Image(uiImage: frame)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(.tertiarySystemFill))
                    .frame(height: 200)
                    .overlay {
                        ProgressView()
                    }
            }

            Button {
                // Clear this button's OWN previous refusal first, so what
                // `lastError` holds after the call belongs to this tap.
                // `capturePhoto()` writes the same sentence every time and
                // never clears it on success, so "unchanged" cannot tell a
                // second refusal from a capture that worked. Narrowed to the
                // two capture sentences so a permission or stream message is
                // never cleared by a tap that did not address it.
                if Self.isCaptureFailure(glassesManager.lastError) {
                    glassesManager.dismissError()
                }
                glassesManager.capturePhoto()
                // Visual feedback — for a shutter that actually fired.
                guard !Self.isCaptureFailure(glassesManager.lastError) else { return }
                withAnimation(.easeOut(duration: 0.15)) { showCaptureFlash = true }
                Task {
                    try? await Task.sleep(for: .milliseconds(150))
                    withAnimation(.easeIn(duration: 0.2)) { showCaptureFlash = false }
                }
            } label: {
                Label("Capture", systemImage: "camera.shutter.button.fill")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(showCaptureFlash ? Color.white : accent)
                    .foregroundStyle(showCaptureFlash ? accent : onAccent)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    // MARK: - Captured Photo

    private func capturedPhotoCard(_ photo: UIImage) -> some View {
        VStack(spacing: 10) {
            HStack {
                Label("Last Photo", systemImage: "photo.fill")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Spacer()
            }
            Image(uiImage: photo)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }
}
