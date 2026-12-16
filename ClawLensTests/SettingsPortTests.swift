import Foundation
import SwiftUI
import Testing
@testable import ClawLens

/// An `AppSettings` on a defaults suite of its own, so these tests neither
/// touch the real settings of whoever runs them nor read each other's writes.
@MainActor
private func scratchSettings(
    _ store: UserDefaults? = nil
) -> AppSettings {
    AppSettings(store: store ?? scratchStore())
}

private func scratchStore() -> UserDefaults {
    UserDefaults(suiteName: "ClawLensTests.settingsport.\(UUID().uuidString)")!
}

// MARK: - The name the app uses is never blank

@MainActor
struct BotNameGuaranteeTests {

    /// The whole point of the guarantee. `""` is what a half-finished edit
    /// leaves in the field, and it is not nil, so it survives being persisted.
    @Test("A blank or whitespace name never reaches the app as blank")
    func aBlankNameNeverReachesTheApp() {
        let settings = scratchSettings()

        for typed in ["", " ", "   ", "\n", "\t "] {
            settings.botNameRaw = typed
            #expect(settings.botName == "Nova", "raw \(typed.debugDescription)")
            // The FIELD still shows what was typed — the guarantee is on the
            // read side, so clearing to retype is not fought per keystroke.
            #expect(settings.botNameRaw == typed)
        }
    }

    @Test("A name the user typed is used verbatim, minus the spacing around it")
    func aTypedNameSurvivesIntact() {
        let settings = scratchSettings()
        settings.botNameRaw = "Friday"
        #expect(settings.botName == "Friday")
        settings.botNameRaw = "  Friday  "
        #expect(settings.botName == "Friday")
    }

    /// The relaunch is the part that made this permanent: an empty stored name
    /// is not nil, so `string(forKey:) ?? "Nova"` returned "" forever.
    @Test("A blank name left on disk still resolves on the next launch")
    func aBlankStoredNameResolvesOnLaunch() {
        let store = scratchStore()
        let first = scratchSettings(store)
        first.botNameRaw = ""
        #expect(store.string(forKey: "botName") == "")

        let relaunched = scratchSettings(store)
        #expect(relaunched.botName == "Nova")
        withExtendedLifetime(first) {}
    }

    /// The regression the rework introduced, and the reason the didSet matches
    /// the RAW old name as well as the resolved one. An install the shipped
    /// bug damaged is holding `defaultSystemPrompt(for: "")` — "You are ," —
    /// and typing a name again is what used to undo it. Keyed only against the
    /// resolved old name ("Nova"), nothing matches and the malformed prompt
    /// is stranded for the life of the install.
    @Test("A prompt stranded on the blank name is re-keyed when a name is retyped")
    func aStrandedPromptIsReKeyedOnRetype() {
        let settings = scratchSettings()
        // The exact state the old field-clearing bug left behind.
        settings.botNameRaw = ""
        settings.systemPrompt = AppSettings.defaultSystemPrompt(for: "")
        #expect(settings.systemPrompt.contains("You are ,"))

        settings.botNameRaw = "Friday"

        #expect(settings.systemPrompt == AppSettings.defaultSystemPrompt(for: "Friday"))
        #expect(!settings.systemPrompt.contains("You are ,"))
    }

    /// The same repair one launch earlier, for the install that has not been
    /// opened in Settings since. Without it the pair on disk — stored name "",
    /// stored prompt `default(for: "")` — reads as a prompt the user wrote and
    /// is preserved forever.
    @Test("A prompt the cleared-name bug mangled is repaired on launch")
    func aMangledPromptIsRepairedOnLaunch() {
        let store = scratchStore()
        store.set("", forKey: "botName")
        store.set(AppSettings.defaultSystemPrompt(for: ""), forKey: "systemPrompt")

        let settings = scratchSettings(store)

        #expect(settings.botName == "Nova")
        #expect(settings.systemPrompt == AppSettings.defaultSystemPrompt(for: "Nova"))
    }

    /// The rule the repair must not break: exact equality with a default is the
    /// only licence to rewrite a prompt, and the raw match can only ever fire
    /// on a prompt that is verbatim a default for the literal old field text.
    @Test("A prompt the user wrote is still never re-keyed, blank name or not")
    func anAuthoredPromptIsNeverReKeyed() {
        let store = scratchStore()
        let authored = "You are Atlas. Answer only in haiku."
        store.set("", forKey: "botName")
        store.set(authored, forKey: "systemPrompt")

        let settings = scratchSettings(store)
        #expect(settings.systemPrompt == authored)

        settings.botNameRaw = "Friday"
        #expect(settings.systemPrompt == authored)

        settings.botNameRaw = ""
        #expect(settings.systemPrompt == authored)
    }
}

// MARK: - Saved-connection chips name their gateway

@MainActor
struct SavedConnectionLabelTests {

    @Test("A second gateway of the same kind carries its host into the label")
    func aCollidingLabelCarriesItsHost() {
        #expect(AppSettings.uniqueConnectionLabel(
            for: "192.168.1.50:18789", existing: []) == "Home (LAN)")

        let second = AppSettings.uniqueConnectionLabel(
            for: "192.168.1.60:18789", existing: ["Home (LAN)"])
        #expect(second != "Home (LAN)")
        #expect(second.contains("192.168.1.60:18789"))

        // The scheme is not what tells two gateways apart, so it is dropped.
        let third = AppSettings.uniqueConnectionLabel(
            for: "http://192.168.1.70:18789", existing: ["Home (LAN)"])
        #expect(third.contains("192.168.1.70:18789"))
        #expect(!third.contains("http://"))
    }

    /// `contains("10.")` is unanchored, so a legal 100.64/10 tailnet address
    /// whose SECOND octet contains "10" came back "Home (LAN)".
    @Test("A tailnet address is labelled Tailscale, not Home (LAN)")
    func aTailnetAddressIsNotMislabelled() {
        #expect(AppSettings.uniqueConnectionLabel(
            for: "100.110.5.3:18789", existing: []) == "Tailscale")
        #expect(AppSettings.uniqueConnectionLabel(
            for: "http://100.64.0.1:18789", existing: []) == "Tailscale")
        #expect(AppSettings.uniqueConnectionLabel(
            for: "gateway.tail1234.ts.net:18789", existing: []) == "Tailscale")
        // The LAN answer is unchanged for an address that really is one, and a
        // public host that merely parses like a tailnet one is not claimed.
        #expect(AppSettings.uniqueConnectionLabel(
            for: "192.168.1.50:18789", existing: []) == "Home (LAN)")
        #expect(AppSettings.uniqueConnectionLabel(
            for: "100.64.1.2.evil.com:18789", existing: []) != "Tailscale")
    }

    @Test("Two LAN gateways saved without labels do not end up identical")
    func twoSavedLANGatewaysAreDistinguishable() throws {
        let settings = scratchSettings()
        try #require(settings.savedConnections.isEmpty)

        settings.gatewayAddress = "192.168.1.50:18789"
        settings.saveCurrentConnection()
        settings.gatewayAddress = "192.168.1.60:18789"
        settings.saveCurrentConnection()

        let labels = settings.savedConnections.map(\.label)
        #expect(labels.count == 2)
        #expect(labels[0] != labels[1])
        withExtendedLifetime(settings) {}
    }

    /// Save-time de-duplication cannot reach an install that already collided,
    /// and a stored label is deliberately never rewritten — so the chip has to
    /// disambiguate at render.
    @Test("Two chips that already collide are still told apart on screen")
    func alreadyCollidingChipsAreToldApart() {
        let a = SavedConnection(label: "Home (LAN)", address: "192.168.1.50:18789")
        let b = SavedConnection(label: "Home (LAN)", address: "192.168.1.60:18789")
        let other = SavedConnection(label: "Remote", address: "gateway.example.com")
        let all = [a, b, other]

        let labelA = SettingsView.chipLabel(for: a, among: all)
        let labelB = SettingsView.chipLabel(for: b, among: all)
        #expect(labelA != labelB)
        #expect(labelA.contains("192.168.1.50:18789"))
        #expect(labelB.contains("192.168.1.60:18789"))

        // A label nothing collides with is left exactly as the user sees it.
        #expect(SettingsView.chipLabel(for: other, among: all) == "Remote")
        #expect(SettingsView.chipLabel(for: a, among: [a, other]) == "Home (LAN)")
    }
}

// MARK: - Retargeting releases the gateway the app holds

@MainActor
struct GatewayRetargetTests {

    @Test("Editing the address while connected releases the gateway it was on")
    func anAddressEditReleasesTheLiveSocket() {
        #expect(AppSettings.addressEditReleasesSocket(
            isConnected: true,
            from: "100.101.5.3:18789",
            to: "gateway.tail1234.ts.net:18789"))
        // Clearing the field is leaving that gateway too.
        #expect(AppSettings.addressEditReleasesSocket(
            isConnected: true, from: "192.168.1.50:18789", to: ""))
    }

    /// Typing before, or during, a Test Connection has no socket to release —
    /// an attempt already in flight fails itself when the address moves under
    /// it, and tearing down here would only take the state with it.
    @Test("Typing with nothing connected releases nothing")
    func typingWithNoSocketIsANoOp() {
        #expect(!AppSettings.addressEditReleasesSocket(
            isConnected: false, from: "192.168.1.50:18789", to: "192.168.1.60:18789"))
        #expect(!AppSettings.addressEditReleasesSocket(
            isConnected: false, from: "", to: "1"))
    }

    /// The identity compared is the one `OpenClawService` dials on, so a
    /// paste's stray spacing is not a different gateway.
    @Test("Stray spacing around the same address is not a new gateway")
    func cosmeticEditsKeepTheSocket() {
        #expect(!AppSettings.addressEditReleasesSocket(
            isConnected: true,
            from: "192.168.1.50:18789",
            to: "  192.168.1.50:18789 "))
        #expect(!AppSettings.addressEditReleasesSocket(
            isConnected: true,
            from: " 192.168.1.50:18789",
            to: "192.168.1.50:18789\n"))
    }
}

// MARK: - The Test Connection button is readable in both schemes

@MainActor
struct TestButtonContrastTests {

    /// WCAG 2.1 relative luminance of an sRGB colour.
    private static func luminance(_ rgb: (red: Double, green: Double, blue: Double)) -> Double {
        func linear(_ c: Double) -> Double {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb.red) + 0.7152 * linear(rgb.green) + 0.0722 * linear(rgb.blue)
    }

    private static func contrast(
        _ a: (red: Double, green: Double, blue: Double),
        _ b: (red: Double, green: Double, blue: Double)
    ) -> Double {
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// What the label is actually drawn on: the state colour at 12% over the
    /// card, which is `secondarySystemGroupedBackground`.
    private static func tintedCard(
        _ rgb: (red: Double, green: Double, blue: Double),
        scheme: ColorScheme
    ) -> (red: Double, green: Double, blue: Double) {
        let card: (red: Double, green: Double, blue: Double) = scheme == .dark
            ? BrandTint.rgb255(28, 28, 30)   // #1C1C1E
            : (red: 1.0, green: 1.0, blue: 1.0) // white
        return (red: 0.12 * rgb.red + 0.88 * card.red,
                green: 0.12 * rgb.green + 0.88 * card.green,
                blue: 0.12 * rgb.blue + 0.88 * card.blue)
    }

    /// The button paints its state colour as the fill AND the label, so the
    /// label is measured against its own tint. `.subheadline` is normal text:
    /// 4.5:1. systemGreen and systemOrange scored ~2.0:1 here in light mode.
    @Test("Connected and Retry Connection clear 4.5:1 in both schemes")
    func bothStatesAreReadable() {
        for scheme in [ColorScheme.light, .dark] {
            for tint in [BrandTint.connectedTintRGB(for: scheme),
                         BrandTint.warningTintRGB(for: scheme)] {
                let ratio = Self.contrast(tint, Self.tintedCard(tint, scheme: scheme))
                #expect(ratio >= 4.5, "\(scheme) tint \(tint) scored \(ratio):1")
            }
        }
    }

    /// Dark mode already measured ~6.8:1, so it keeps the system colours
    /// exactly; only the light values were darkened.
    @Test("Dark mode keeps the system colours and light mode does not")
    func onlyLightModeChanged() {
        #expect(BrandTint.connectedTintRGB(for: .dark) == BrandTint.rgb255(48, 209, 88))
        #expect(BrandTint.warningTintRGB(for: .dark) == BrandTint.rgb255(255, 159, 10))
        #expect(BrandTint.connectedTintRGB(for: .light) != BrandTint.rgb255(52, 199, 89))
        #expect(BrandTint.warningTintRGB(for: .light) != BrandTint.rgb255(255, 149, 0))
    }

    /// Onboarding's connection button is the same shape at a heavier 15% tint,
    /// over `systemBackground` rather than a grouped card — and it paints a
    /// third state, `.error`, in red. The tint that reads on the Settings card
    /// is not automatically the tint that reads here, so this measures the
    /// ground Onboarding actually draws on.
    @Test("Onboarding's connection button clears 4.5:1 in every state")
    func onboardingStatesAreReadable() {
        for scheme in [ColorScheme.light, .dark] {
            let ground: (red: Double, green: Double, blue: Double) = scheme == .dark
                ? (red: 0.0, green: 0.0, blue: 0.0)  // systemBackground, dark
                : (red: 1.0, green: 1.0, blue: 1.0)  // systemBackground, light
            for tint in [BrandTint.connectedTintRGB(for: scheme),
                         BrandTint.warningTintRGB(for: scheme),
                         BrandTint.errorTintRGB(for: scheme)] {
                let bg = (red: 0.15 * tint.red + 0.85 * ground.red,
                          green: 0.15 * tint.green + 0.85 * ground.green,
                          blue: 0.15 * tint.blue + 0.85 * ground.blue)
                let ratio = Self.contrast(tint, bg)
                #expect(ratio >= 4.5, "\(scheme) tint \(tint) scored \(ratio):1")
            }
        }
    }

    /// The cleartext warning is a full-strength `.caption2` Label on the plain
    /// background — no tint under it — so it is measured on its own.
    @Test("The cleartext warning is readable at caption2")
    func theCleartextWarningIsReadable() {
        #expect(Self.contrast(BrandTint.warningTintRGB(for: .light),
                              (red: 1.0, green: 1.0, blue: 1.0)) >= 4.5)
        #expect(Self.contrast(BrandTint.warningTintRGB(for: .dark),
                              (red: 0.0, green: 0.0, blue: 0.0)) >= 4.5)
    }
}
