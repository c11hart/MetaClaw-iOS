import SwiftUI

struct ContentView: View {
    @Environment(DeviceActionsService.self) private var actions
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AppSettings.self) private var settings
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Group {
            if settings.hasCompletedOnboarding {
                TabView {
                    Tab(settings.botName, systemImage: "message.fill") {
                        ConversationView()
                    }

                    #if !METACLAW_PHONE
                    Tab("Glasses", systemImage: "eyeglasses") {
                        GlassesStatusView()
                    }

                    #endif
                    Tab("Settings", systemImage: "gearshape.fill") {
                        SettingsView()
                    }
                }
                .tint(Color.brandAccent(for: colorScheme))
            } else {
                OnboardingView()
            }
        }
        .allowsHitTesting(actions.review.pending == nil)
        .accessibilityHidden(actions.review.pending != nil)
        .overlay {
            if let request = actions.review.pending {
                ActionReviewView(request: request) { allow in
                    actions.review.resolve(request.id, allow: allow)
                }
                .id(request.id)
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            actions.review.setForeground(phase == .active, temporarilyInactive: phase == .inactive)
        }
        .onChange(of: settings.deviceActionGrant) { _, _ in actions.review.cancel() }
        .onChange(of: settings.gatewaySessionID) { _, _ in actions.review.cancel() }
        .preferredColorScheme(Self.testColorScheme)
        .environment(\.dynamicTypeSize, Self.testUsesAccessibilityText ? .accessibility3 : dynamicTypeSize)
    }

    // MARK: - UI-test appearance
    //
    // The UI tests screenshot the same screens in light, dark and at an
    // accessibility text size, and a simulator's own appearance cannot be set
    // from inside a test. These flags are read only in a process
    // `AppSettings.isRunningUnderTests` recognises — which for a UI-test launch
    // means one that also passes `-MetaClawUITest` — so no argument can change
    // a real installation's appearance.

    private static let testArguments: Set<String> =
        AppSettings.isRunningUnderTests ? Set(ProcessInfo.processInfo.arguments) : []

    private static var testColorScheme: ColorScheme? {
        if testArguments.contains("-MetaClawUILight") { return .light }
        if testArguments.contains("-MetaClawUIDark") { return .dark }
        return nil
    }

    private static var testUsesAccessibilityText: Bool {
        testArguments.contains("-MetaClawUIAccessibility")
    }
}

private struct ActionReviewView: View {
    let request: DeviceActionReview.Request
    let answer: (Bool) -> Void

    var body: some View {
        VStack(spacing: 16) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Label("Device action requested by AI", systemImage: "hand.raised.fill")
                        .font(.headline)
                    Text(verbatim: request.title)
                        .font(.title.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: request.explanation)
                    Text("Request details").font(.headline)
                    Text(verbatim: request.name + "\n" + request.parameters)
                        .font(.system(.body, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                    Text("Only allow an action you requested. This request expires after one minute.")
                        .foregroundStyle(.secondary)
                }
            }
            Button("Deny", role: .cancel) { answer(false) }
                .accessibilityIdentifier("action-review.deny")
            Button("Allow once") { answer(true) }
                .accessibilityIdentifier("action-review.allow")
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { answer(false) }
    }
}
