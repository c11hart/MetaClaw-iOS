import SwiftUI

struct ContentView: View {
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

                    #if !CLAWLENS_PHONE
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
        .preferredColorScheme(Self.testColorScheme)
        .environment(\.dynamicTypeSize, Self.testUsesAccessibilityText ? .accessibility3 : dynamicTypeSize)
    }

    // MARK: - UI-test appearance
    //
    // The UI tests screenshot the same screens in light, dark and at an
    // accessibility text size, and a simulator's own appearance cannot be set
    // from inside a test. These flags are read only in a process
    // `AppSettings.isRunningUnderTests` recognises — which for a UI-test launch
    // means one that also passes `-ClawLensUITest` — so no argument can change
    // a real installation's appearance.

    private static let testArguments: Set<String> =
        AppSettings.isRunningUnderTests ? Set(ProcessInfo.processInfo.arguments) : []

    private static var testColorScheme: ColorScheme? {
        if testArguments.contains("-ClawLensUILight") { return .light }
        if testArguments.contains("-ClawLensUIDark") { return .dark }
        return nil
    }

    private static var testUsesAccessibilityText: Bool {
        testArguments.contains("-ClawLensUIAccessibility")
    }
}
