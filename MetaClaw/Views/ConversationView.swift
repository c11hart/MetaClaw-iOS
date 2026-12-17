import SwiftUI

struct ConversationView: View {
    @Environment(ConversationManager.self) private var conversationManager
    @Environment(GlassesConnectionManager.self) private var glassesManager
    @Environment(OpenClawService.self) private var openClawService
    @Environment(SpeechRecognitionService.self) private var speechService
    @Environment(AppSettings.self) private var settings

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @State private var textInput: String = ""
    @FocusState private var composerFocused: Bool
    @State private var showingClearConfirmation = false
    @State private var pendingResend: UUID?
    @State private var showingResendConfirmation = false
    /// The delayed hands-free start. Held so it can be called off: untracked,
    /// it outlived a trip to the background inside its two seconds and opened
    /// the microphone with the app no longer in front — in the user's pocket,
    /// with nothing on screen to say so.
    @State private var handsFreeStartTask: Task<Void, Never>?

    private var accent: Color { Color.brandAccent(for: colorScheme) }
    private var visibleMessages: [ChatMessage] {
        conversationManager.messages.filter { $0.role != .system && $0.role != .actionResult }
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                BrandPageBackground()

                VStack(spacing: 0) {
                    statusBar
                    if let notice = conversationManager.historyNotice {
                        HStack {
                            Text(notice)
                            if conversationManager.historyUnavailable {
                                Button("Try Again") { conversationManager.retryHistoryRead() }
                            }
                        }
                        .font(.footnote)
                        .padding(12)
                        .accessibilityIdentifier("conversation.history-warning")
                    }
                    if settings.sharingNeedsReview {
                        Label(AppSettings.reviewSharingNotice, systemImage: "hand.raised")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .padding(12)
                            .accessibilityIdentifier("conversation.sharing-required")
                    }
                    // The banner sits IN the column, not over it. As an overlay
                    // it covered the newest messages — including, on a failed
                    // turn, the message it was complaining about.
                    if let error = conversationManager.currentError {
                        ErrorBanner(
                            error: error,
                            // Retry only re-sends the chat history, so it is an
                            // offer to ask the last question AGAIN. The
                            // failures that reach this banner from the listen
                            // path — the recognizer being unavailable, an audio
                            // error from another domain — leave no question
                            // behind: the transcript still ends on the previous
                            // reply, and re-sending it asked the gateway to
                            // CONTINUE an answer that had already landed. That
                            // continuation is appended, spoken, and scanned for
                            // action tags.
                            canReask: Self.retryWouldReaskLastTurn(conversationManager.messages)
                        ) {
                            conversationManager.dismissError()
                        } onRetry: {
                            requestRetry()
                        }
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .padding(.top, 4)
                    }
                    messagesList
                    switch speechService.listeningMode {
                    case .passiveListening:
                        passiveListeningBar
                    case .activeListening, .wakeWordDetected:
                        LiveTranscriptBar(accent: accent)
                    case .idle:
                        EmptyView()
                    }
                    inputArea
                }
                .onChange(of: settings.gatewaySessionID) { _, _ in
                    // A permission change ends the current microphone session.
                    if conversationManager.isConversationActive {
                        conversationManager.pauseHandsFreeConversation()
                    }
                    if settings.hasGatewayConsent && settings.handsFreeModeEnabled {
                        conversationManager.startHandsFreeConversation()
                    }
                }
                .onChange(of: settings.handsFreeModeEnabled) { _, enabled in
                    if enabled {
                        conversationManager.startHandsFreeConversation()
                    } else {
                        conversationManager.stopHandsFreeConversation()
                    }
                }
                .onAppear {
                    conversationManager.retryHistoryRead()
                    conversationManager.isOnChatScreen = true
                    // Delay hands-free start to let audio session fully initialize
                    if settings.handsFreeModeEnabled && !conversationManager.isHandsFreeMode {
                        handsFreeStartTask?.cancel()
                        handsFreeStartTask = Task {
                            try? await Task.sleep(for: .seconds(2))
                            guard !Task.isCancelled else { return }
                            // Everything that was true two seconds ago has to
                            // still be true — above all that the app is in
                            // front. Asked of UIKit, not of `scenePhase`: this
                            // closure captured the view as it was at onAppear,
                            // so `scenePhase` read here would always answer
                            // `.active`.
                            guard Self.shouldStartDelayedHandsFree(
                                handsFreeEnabled: settings.handsFreeModeEnabled,
                                isHandsFreeMode: conversationManager.isHandsFreeMode,
                                isAppActive: UIApplication.shared.applicationState == .active
                            ) else { return }
                            conversationManager.startHandsFreeConversation()
                        }
                    }
                }
                .onDisappear {
                    conversationManager.isOnChatScreen = false
                }
                // The screen stays "appeared" when the app goes to the
                // background, so onDisappear never fires for it, and the
                // pending start survived to open the microphone after the
                // background teardown had closed it. Coming back is handled by
                // the app's own `.active` branch, which resumes hands-free.
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        conversationManager.retryHistoryRead()
                        return
                    }
                    handsFreeStartTask?.cancel()
                    handsFreeStartTask = nil
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                conversationManager.retryHistoryRead()
            }
            .animation(.spring(duration: 0.35), value: conversationManager.currentError != nil)
            .navigationTitle(settings.botName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if AppEdition.includesGlasses && glassesManager.isStreaming && !settings.sharingNeedsReview {
                            Button {
                                Task { await conversationManager.captureAndAsk() }
                            } label: {
                                Label("Capture & Ask", systemImage: "camera.viewfinder")
                            }
                            // Mid-turn the capture has nothing to join; the
                            // manager refuses it, and an enabled item beside a
                            // disabled Send just looks broken.
                            .disabled(conversationManager.isProcessing || conversationManager.historyUnavailable)
                        }
                        Button(role: .destructive) {
                            showingClearConfirmation = true
                        } label: {
                            Label("Clear Chat", systemImage: "trash")
                        }
                        .disabled(conversationManager.isProcessing || conversationManager.historyUnavailable)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .fontWeight(.medium)
                    }
                    .accessibilityLabel("More actions")
                }
                // Keep the draft intact when dismissing the keyboard. A keyboard
                // accessory toolbar can have zero width during first presentation.
                if composerFocused {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Done") { composerFocused = false }
                            .accessibilityLabel("Dismiss keyboard")
                            .accessibilityIdentifier("conversation-dismiss-keyboard")
                    }
                }
            }
            .alert("Send this question again?", isPresented: $showingResendConfirmation, presenting: pendingResend) { id in
                Button("Send Again") {
                    Task { await conversationManager.retryLastMessage(confirmedID: id) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text(ConversationManager.uncertainNotice)
            }
            .confirmationDialog(
                "Clear this conversation?",
                isPresented: $showingClearConfirmation,
                titleVisibility: .visible
            ) {
                Button("Clear Chat", role: .destructive) {
                    // Re-check rather than trusting the menu item's own
                    // `.disabled`: the dialog inserts a human-length pause
                    // between the two, which is long enough for a hands-free
                    // turn to claim the conversation. Clearing into an
                    // in-flight turn is exactly what that `.disabled` exists to
                    // prevent.
                    guard !conversationManager.isProcessing else { return }
                    conversationManager.clearConversation()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This deletes the transcript and any recovery copy on this phone. This can't be undone.")
            }
        }
    }

    // MARK: - Connection Indicators

    private var connectionIndicators: some View {
        HStack(spacing: 8) {
            #if !METACLAW_PHONE
            StatusDot(
                state: glassesManager.connectionState.isConnected ? .connected
                    : (glassesManager.connectionState.isError ? .error : .disconnected),
                label: "Glasses"
            )
            #endif
            StatusDot(
                state: openClawService.connectionState == .connected ? .connected
                    : (openClawService.connectionState == .connecting ? .connecting : .disconnected),
                label: settings.botName
            )
        }
    }

    // MARK: - Status Bar

    private var statusBar: some View {
        VStack(spacing: 0) {
            // Connection indicators — always visible
            HStack(spacing: 16) {
                connectionIndicators
                Spacer()
                if conversationManager.isProcessing {
                    HStack(spacing: 6) {
                        ProgressView()
                            .scaleEffect(0.7)
                        Text(conversationManager.statusMessage)
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundStyle(.secondary)
                    }
                } else if conversationManager.statusMessage != "Ready" {
                    Text(conversationManager.statusMessage)
                        .font(.caption)
                        .fontWeight(.medium)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial)
        }
        .animation(.easeInOut(duration: 0.2), value: conversationManager.statusMessage)
    }

    // MARK: - Messages

    private var messagesList: some View {
        // Retry re-sends the whole history, so it always retries the LAST turn
        // no matter which bubble it was tapped from. It was offered on EVERY
        // user bubble, so tapping it on an older question silently re-ran a
        // different one.
        let lastUserMessageID = visibleMessages.last(where: { $0.role == .user })?.id
        // Read from the FULL history, not `visibleMessages`: one of the
        // trailing failure markers `retryLastMessage` strips is a `.system`
        // "Error:" row, which `visibleMessages` filters out.
        let canReask = Self.retryWouldReaskLastTurn(conversationManager.messages)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 16) {
                    if visibleMessages.isEmpty {
                        emptyState
                    }
                    ForEach(visibleMessages) { message in
                        MessageBubble(message: message, botName: settings.botName)
                            .id(message.id)
                            .accessibilityIdentifier("conversation-message")
                            .contextMenu {
                                Button {
                                    UIPasteboard.general.string = message.content
                                } label: {
                                    Label("Copy", systemImage: "doc.on.doc")
                                }

                                // Shown only where it tells the truth: on the
                                // bubble it would actually re-ask, and only
                                // when there is something to re-ask. On a turn
                                // that SUCCEEDED nothing is stripped, so the
                                // re-sent history ends on the assistant's
                                // reply — the prefill shape `retryLastMessage`
                                // exists to avoid, which the providers behind
                                // the gateway continue rather than answer.
                                if message.role == .user,
                                   message.id == lastUserMessageID,
                                   canReask {
                                    Button {
                                        requestRetry()
                                    } label: {
                                        Label("Retry", systemImage: "arrow.clockwise")
                                    }
                                }

                                Button(role: .destructive) {
                                    conversationManager.deleteMessage(message)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                    }
                    if conversationManager.isProcessing {
                        TypingIndicator(botName: settings.botName)
                            .id("typing-indicator")
                    }
                    if conversationManager.isSpeaking {
                        SpeakingIndicator(botName: settings.botName)
                            .id("speaking-indicator")
                    }
                }
                .padding(.horizontal)
                .padding(.top, 8)
                .padding(.bottom, 16)
            }
            .scrollDismissesKeyboard(.interactively)
            .onAppear {
                scrollToBottom(proxy: proxy, animated: false)
            }
            .onChange(of: conversationManager.messages.count) { _, _ in
                // Small delay lets LazyVStack lay out the new row before scrolling
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(50))
                    scrollToBottom(proxy: proxy, animated: true)
                }
            }
            .onChange(of: conversationManager.isProcessing) { _, isProcessing in
                if isProcessing {
                    withAnimation(.easeOut(duration: 0.3)) {
                        proxy.scrollTo("typing-indicator", anchor: .bottom)
                    }
                }
            }
            .onChange(of: speechService.listeningMode) { _, _ in
                // When the listening/transcript bar appears it shrinks the scroll area —
                // scroll to bottom so the latest messages stay visible.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(50))
                    scrollToBottom(proxy: proxy, animated: true)
                }
            }
            .onChange(of: conversationManager.currentError != nil) { _, showing in
                // The banner is inserted ABOVE this list and the input bar pins
                // the bottom, so the scroll view shrinks from the TOP. The
                // preserved content offset then leaves the newest message below
                // the fold. Only on appearance: dismissing the banner gives the
                // height back, which reveals content rather than hiding it.
                guard showing else { return }
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(50))
                    scrollToBottom(proxy: proxy, animated: true)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 22) {
            if !typeSize.isAccessibilitySize {
                HStack {
                    Text(AppEdition.includesGlasses ? "YOUR GLASSES, YOUR ASSISTANT" : "YOUR OPENCLAW ASSISTANT")
                        .font(.caption2.weight(.semibold))
                        .tracking(2)
                        .foregroundStyle(accent)
                    Spacer()
                    Image(systemName: "sparkle")
                        .foregroundStyle(accent)
                        .accessibilityHidden(true)
                }
            }

            // At accessibility sizes the mark would squeeze the heading into a
            // column a word wide; the words are what matter, so the mark goes.
            if typeSize.isAccessibilitySize {
                welcomeHeading
            } else {
                HStack(spacing: 16) {
                    welcomeHeading
                        .frame(maxWidth: .infinity, alignment: .leading)
                    BrandCoreMark(size: 84)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text("Start with a thought")
                    .font(.subheadline.weight(.semibold))
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        ForEach(Self.starterDrafts, id: \.self) { starterButton($0) }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Self.starterDrafts, id: \.self) { starterButton($0) }
                    }
                }
                Text("Adds a draft. Nothing is sent until you tap Send.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 16)
        .frame(maxWidth: 620, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    private var welcomeHeading: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Talk to \(settings.botName)")
                .font(.title.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            // .secondary, not .tertiary: this is the only instruction a new
            // user gets, and at subheadline the tertiary label falls below the
            // 4.5:1 contrast minimum.
            Text(Self.emptyStateHint(handsFree: settings.handsFreeModeEnabled, botName: settings.botName))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The drafts the empty state offers.
    static let starterDrafts = ["Plan my day", "Compare two options"]

    private func starterButton(_ draft: String) -> some View {
        Button {
            // A suggestion is a draft, never an action or an automatic send.
            guard let text = Self.composerText(afterStarter: draft, current: textInput) else { return }
            textInput = text
            composerFocused = true
        } label: {
            Text(draft)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(accent.opacity(0.10), in: Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(accent)
        .disabled(!textInput.isEmpty)
        .accessibilityHint("Adds an editable draft without sending it")
    }

    /// What a starter chip leaves in the composer, or nil to leave it alone.
    ///
    /// Only an empty composer takes the draft: whatever the user has typed is
    /// theirs, and a chip must not overwrite it. The chip never sends — the
    /// draft waits in the field for the user's own Send.
    static func composerText(afterStarter draft: String, current: String) -> String? {
        current.isEmpty ? draft : nil
    }

    /// The mic button is disabled while hands-free is on, so telling a
    /// hands-free user to tap it pointed at the one control they cannot use.
    /// And the wake word listens only while Hands-Free is on — it is off on a
    /// fresh install — so with it off the line says where it lives rather than
    /// promising a name nothing is listening for.
    static func emptyStateHint(handsFree: Bool, botName: String) -> String {
        handsFree
            ? "Say \"\(botName)\" or type a message to start."
            : "Tap the mic or type a message to start. Turn on Hands-Free in Settings to use the wake word."
    }

    // MARK: - Passive Listening Bar

    private var passiveListeningBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "ear.fill")
                .font(.subheadline)
                .foregroundStyle(.green)
                .symbolEffect(.pulse)
            Text("Say \"\(settings.botName)\" to start...")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .animation(.easeInOut(duration: 0.2), value: speechService.listeningMode)
    }

    // MARK: - Input Area

    private var inputArea: some View {
        HStack(spacing: 10) {
            // Mic button
            Button {
                if conversationManager.isConversationActive {
                    conversationManager.stopVoiceConversation()
                } else {
                    conversationManager.startVoiceConversation()
                }
            } label: {
                // A stop square while the loop runs, a microphone while it
                // does not: `mic` / `mic.fill` was the same glyph filled or
                // not, and read as a state rather than as what a tap would do.
                // 40pt as drawn, 48pt as touched.
                ZStack {
                    Circle()
                        .fill(accent.opacity(conversationManager.isConversationActive ? 0.25 : 0.15))
                        .frame(width: 40, height: 40)
                    Image(systemName: conversationManager.isConversationActive
                          ? "stop.fill" : "mic.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(accent)
                }
                .frame(width: 48, height: 48)
                .contentShape(Circle())
            }
            .disabled(settings.handsFreeModeEnabled || (settings.sharingNeedsReview && !conversationManager.isConversationActive))
            .opacity(settings.handsFreeModeEnabled ? 0.4 : 1)
            .accessibilityLabel(conversationManager.isConversationActive
                                ? "Stop listening" : "Start listening")

            // Camera capture button — visible when glasses are streaming
            if AppEdition.includesGlasses && glassesManager.isStreaming && !settings.sharingNeedsReview {
                Button {
                    Task { await conversationManager.captureAndAsk() }
                } label: {
                    ZStack {
                        Circle()
                            .fill(Color(.tertiarySystemFill))
                            .frame(width: 40, height: 40)
                        Image(systemName: "camera.viewfinder")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityLabel("Capture photo and ask")
                // Same gate as the Send button beside it.
                .disabled(conversationManager.isProcessing || conversationManager.historyUnavailable)
            }

            // Text field
            TextField("Message \(settings.botName)...", text: $textInput)
                .focused($composerFocused)
                .accessibilityIdentifier("conversation-composer")
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Color(.tertiarySystemFill))
                .clipShape(RoundedRectangle(cornerRadius: 20))
                .onSubmit { sendTextMessage() }

            // Send button
            Button {
                sendTextMessage()
            } label: {
                // 36pt circle as drawn, 44pt as touched — the visual is
                // unchanged, the hit target now meets the minimum.
                ZStack {
                    Circle()
                        .fill(canSend ? accent : Color(.tertiarySystemFill))
                        .frame(width: 36, height: 36)
                    // Not white: on the dark-mode coral, white measures ~3.4:1.
                    Image(systemName: "arrow.up")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(canSend ? Color.brandOnAccent(for: colorScheme) : Color(.tertiaryLabel))
                }
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .disabled(!canSend)
            .accessibilityLabel("Send")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .modifier(GlassInputBarModifier())
    }

    private var canSend: Bool {
        !textInput.trimmingCharacters(in: .whitespaces).isEmpty
        && !settings.sharingNeedsReview && !conversationManager.isProcessing && !conversationManager.historyUnavailable
    }

    // MARK: - Decisions (pure, so they can be tested without a device)

    /// Whether the chat screen's delayed hands-free start may still go ahead
    /// when its two seconds are up. The setting can have been switched off,
    /// the app's own `.active` branch can have started the loop already, and —
    /// the case this exists for — the app can have left the foreground, where
    /// the background teardown has just closed the microphone this would
    /// reopen.
    static func shouldStartDelayedHandsFree(
        handsFreeEnabled: Bool, isHandsFreeMode: Bool, isAppActive: Bool
    ) -> Bool {
        handsFreeEnabled && !isHandsFreeMode && isAppActive
    }

    /// Whether `ConversationManager.retryLastMessage()` would actually re-ask
    /// the user's question.
    ///
    /// It strips one trailing failure marker and re-sends the history as it
    /// stands, so unless what remains goes out as a user turn the request ends
    /// on an assistant reply — the prefill shape that function's own comment
    /// warns about, which the providers behind the gateway continue rather than
    /// answer. Offering Retry there re-runs a turn that SUCCEEDED.
    ///
    /// The three strippable shapes are kept in step with `retryLastMessage()`
    /// deliberately; a cancelled turn's notice is one of them, so cancelling
    /// and retrying still asks the question again.
    static func retryWouldReaskLastTurn(_ messages: [ChatMessage]) -> Bool {
        var index = messages.count - 1
        guard index >= 0 else { return false }
        if messages[index].isLocalFailure { index -= 1 }
        guard index >= 0 else { return false }
        // Device results and previous photos stay local. A retry of either
        // would ask a different question without the original context.
        return messages[index].role == .user && messages[index].imageData == nil
            && messages[index].hadPhoto != true
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        if conversationManager.isProcessing {
            if animated {
                withAnimation(.easeOut(duration: 0.3)) {
                    proxy.scrollTo("typing-indicator", anchor: .bottom)
                }
            } else {
                proxy.scrollTo("typing-indicator", anchor: .bottom)
            }
        } else if let lastVisible = visibleMessages.last {
            if animated {
                withAnimation(.easeOut(duration: 0.3)) {
                    proxy.scrollTo(lastVisible.id, anchor: .bottom)
                }
            } else {
                proxy.scrollTo(lastVisible.id, anchor: .bottom)
            }
        }
    }

    private func requestRetry() {
        if let id = conversationManager.retryNeedsConfirmation {
            pendingResend = id
            showingResendConfirmation = true
        } else {
            Task { await conversationManager.retryLastMessage() }
        }
    }

    private func sendTextMessage() {
        // Gate on canSend BEFORE clearing the field: the Send BUTTON is
        // disabled mid-turn, but the keyboard return key reached this path
        // ungated — the message appeared in chat and was then silently dropped
        // by the re-entrancy guard, with the user's text already gone.
        guard canSend else { return }
        let text = textInput.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        Task {
            // Clear the field on THIS side of the hop, not before it.
            //
            // `canSend` above is read synchronously in the button/return-key
            // handler while this body runs later, and the voice loop can claim
            // `isProcessing` in the gap. The manager then refuses the message,
            // and the only trace is a "Busy" status that the in-flight turn
            // overwrites with "Thinking..." a frame later — so the words would
            // have been gone from the field, absent from the transcript, and
            // the send would have looked like it simply evaporated. Re-checking
            // here keeps them where the user can send them again, with the
            // greyed-out Send button explaining why nothing happened.
            guard !conversationManager.isProcessing else { return }
            textInput = ""
            await conversationManager.sendTextMessage(text)
        }
    }
}

// MARK: - Glass Input Bar Modifier (iOS 26+)

struct GlassInputBarModifier: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content
                .background(.clear)
                .glassEffect(in: .rect(cornerRadius: 0))
        } else {
            content
        }
    }
}

// MARK: - Live Transcript

/// Its own view on purpose, not a computed property of `ConversationView`.
///
/// Partial speech results arrive several times a second, and reading
/// `currentTranscript` from the parent's `body` invalidated the entire screen
/// on each one — re-running the message filter and re-laying out the list to
/// repaint one line of text. Reading it here confines that to this bar.
/// Rendering is identical; only the observer moved.
struct LiveTranscriptBar: View {
    @Environment(SpeechRecognitionService.self) private var speechService
    let accent: Color

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform")
                .font(.subheadline)
                .foregroundStyle(accent)
                .symbolEffect(.variableColor.iterative)
            Text(speechService.currentTranscript.isEmpty
                 ? "Listening..."
                 : speechService.currentTranscript)
                .font(.subheadline)
                .foregroundStyle(speechService.currentTranscript.isEmpty ? .secondary : .primary)
                .lineLimit(2)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .animation(.easeInOut(duration: 0.2), value: speechService.isListening)
    }
}

// MARK: - Status Dot

struct StatusDot: View {
    enum State {
        case connected, connecting, disconnected, error
    }

    let state: State
    let label: String

    private var dotColor: Color {
        switch state {
        case .connected: .green
        case .connecting: .orange
        case .disconnected: Color(.tertiaryLabel)
        case .error: .red
        }
    }

    /// The state in words. The dot carried it in colour alone, so VoiceOver
    /// read "Glasses" and the bot name and stopped — the one thing this strip
    /// exists to say, whether either is reachable, never reached a VoiceOver
    /// user at all. Green / orange / red is also the classic deuteranope
    /// collision, so the state was unreadable for some sighted users too.
    static func stateDescription(for state: State) -> String {
        switch state {
        case .connected: "Connected"
        case .connecting: "Connecting"
        case .disconnected: "Not connected"
        case .error: "Error"
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.caption2)
                .fontWeight(.medium)
                .foregroundStyle(.secondary)
        }
        // The Circle is a decorative shape with no label of its own, so the
        // pair is announced as one element carrying the state as its value.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(Self.stateDescription(for: state))
    }
}

// MARK: - Message Bubble

struct MessageBubble: View {
    let message: ChatMessage
    let botName: String
    @Environment(\.colorScheme) private var colorScheme

    private var accent: Color { Color.brandAccent(for: colorScheme) }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if message.role == .user { Spacer(minLength: 48) }

            if message.role == .assistant {
                // Bot avatar
                ZStack {
                    Circle()
                        .fill(accent.opacity(0.15))
                        .frame(width: 28, height: 28)
                    Text(String(botName.prefix(1)).uppercased())
                        .font(.caption2)
                        .fontWeight(.bold)
                        .foregroundStyle(accent)
                }
            }

            VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 4) {
                if let imageData = message.imageData,
                   let uiImage = UIImage(data: imageData) {
                    Image(uiImage: uiImage)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(maxWidth: 220, maxHeight: 180)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                }

                Group {
                    Text(message.content)
                        .font(.subheadline)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(bubbleBackground)
                .foregroundStyle(bubbleForeground)
                .clipShape(RoundedRectangle(cornerRadius: 18))

                Text(message.timestamp, style: .time)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 4)
            }

            if message.role == .assistant { Spacer(minLength: 48) }
        }
    }

    /// Fill for the user's own bubble, which carries white text.
    ///
    /// In dark mode the accent is the brand coral, and white on that measures
    /// 3.38:1 — under the 4.5:1 WCAG AA minimum for text this size, on the one
    /// surface in the app that is nothing but text. This is the same hue with
    /// its linear luminance scaled to 0.68, which measures 4.62:1. Light mode
    /// keeps the accent (navy, ~11:1), and the avatar and the rest of the
    /// coral chrome keep the brighter tone — they are decoration, not copy.
    static func userBubbleFill(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.767, green: 0.312, blue: 0.245)
            : Color.brandAccent(for: scheme)
    }

    private var bubbleBackground: Color {
        switch message.role {
        case .user: Self.userBubbleFill(for: colorScheme)
        case .assistant: Color(.systemGray5)
        case .system, .actionResult: Color.orange.opacity(0.15)
        }
    }

    private var bubbleForeground: Color {
        switch message.role {
        case .user: .white
        case .assistant, .system, .actionResult: .primary
        }
    }
}

// MARK: - Error Banner

struct ErrorBanner: View {
    let error: AppError
    /// False when the history holds no question for a retry to re-ask, in which
    /// case the pill is hidden rather than shown: Retry there could only ask
    /// the gateway to continue a reply that already landed.
    let canReask: Bool
    let onDismiss: () -> Void
    let onRetry: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var accent: Color { Color.brandAccent(for: colorScheme) }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: error.icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .background(Color.red.opacity(0.8))
                .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 2) {
                Text("Something went wrong")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
                // Four lines, not two. Every message in `AppError` ends in the
                // remedy — the address to check, the setting to turn on — and
                // two lines truncated exactly that half away. Still bounded,
                // because `.unknown` carries a server string of unknown length.
                Text(error.userMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                if canRetry {
                    Button {
                        onRetry()
                    } label: {
                        Text("Retry")
                            .font(.caption)
                            .fontWeight(.semibold)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(accent)
                            // Not white: white on the dark-mode coral measures
                            // ~3.4:1, under the 4.5:1 this caption needs.
                            .foregroundStyle(Color.brandOnAccent(for: colorScheme))
                            .clipShape(Capsule())
                    }
                }

                Button {
                    onDismiss()
                } label: {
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
        }
        .padding(12)
        .background(.ultraThinMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .shadow(color: .black.opacity(0.1), radius: 8, y: 4)
        .padding(.horizontal, 12)
    }

    private var canRetry: Bool {
        canReask && Self.errorIsRetryable(error)
    }

    /// Whether re-sending the chat history could address this failure at all.
    ///
    /// `.speechUnavailable` is the speech RECOGNIZER being unavailable, which
    /// re-sending the history never addressed — the message's own "Try again"
    /// means say it again, and the pill sent a chat turn instead. `.unknown`
    /// stays, because it also carries every gateway-side failure worth
    /// retrying: a timeout, a parse error, an ElevenLabs failure.
    ///
    /// Except the one `.unknown` that is not a gateway failure at all: Capture &
    /// Ask coming back without a photo. Nothing was sent, so Retry could only
    /// re-ask whatever question the transcript happens to end on — a different
    /// one from the photo the user was asking about.
    static func errorIsRetryable(_ error: AppError) -> Bool {
        switch error {
        case .unknown(let message):
            message != ConversationManager.captureFailedNotice
        case .networkUnreachable, .serverError:
            true
        default:
            false
        }
    }
}

// MARK: - Typing Indicator

struct TypingIndicator: View {
    let botName: String
    @Environment(\.colorScheme) private var colorScheme
    @State private var phase: CGFloat = 0

    private var accent: Color { Color.brandAccent(for: colorScheme) }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            // Bot avatar
            ZStack {
                Circle()
                    .fill(accent.opacity(0.15))
                    .frame(width: 28, height: 28)
                Text(String(botName.prefix(1)).uppercased())
                    .font(.caption2)
                    .fontWeight(.bold)
                    .foregroundStyle(accent)
            }

            HStack(spacing: 5) {
                ForEach(0..<3) { index in
                    Circle()
                        .fill(Color(.tertiaryLabel))
                        .frame(width: 7, height: 7)
                        .offset(y: dotOffset(for: index))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Color(.systemGray5))
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .onAppear {
                withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) {
                    phase = 1
                }
            }

            Spacer(minLength: 48)
        }
    }

    private func dotOffset(for index: Int) -> CGFloat {
        let delay = CGFloat(index) * 0.15
        let progress = max(0, min(1, phase - delay))
        return -4 * sin(progress * .pi)
    }
}
// MARK: - Speaking Indicator

struct SpeakingIndicator: View {
    let botName: String
    @Environment(\.colorScheme) private var colorScheme

    private var accent: Color { Color.brandAccent(for: colorScheme) }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            // Bot avatar
            ZStack {
                Circle()
                    .fill(accent.opacity(0.15))
                    .frame(width: 28, height: 28)
                Text(String(botName.prefix(1)).uppercased())
                    .font(.caption2)
                    .fontWeight(.bold)
                    .foregroundStyle(accent)
            }

            HStack(spacing: 6) {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(accent)
                    .symbolEffect(.variableColor.iterative)
                Text("Speaking...")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(.systemGray5))
            .clipShape(RoundedRectangle(cornerRadius: 18))

            Spacer(minLength: 48)
        }
    }
}
