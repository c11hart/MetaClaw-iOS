import SwiftUI

// MARK: - Brand Accent Colors (derived from ClawLens logo)

extension Color {
    /// Coral / red-orange — used as accent in dark mode
    static let brandCoral = Color(red: 0.91, green: 0.376, blue: 0.298)

    /// Navy — used as accent in light mode
    static let brandNavy = Color(red: 0.11, green: 0.22, blue: 0.42)

    /// Adaptive accent: navy in light mode, coral in dark mode
    static func brandAccent(for scheme: ColorScheme) -> Color {
        scheme == .dark ? .brandCoral : .brandNavy
    }
}

// MARK: — Liquid Glass Card Modifier (iOS 26+)

struct GlassCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 16

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content
                .background(.clear)
                .glassEffect(in: .rect(cornerRadius: cornerRadius))
        } else {
            content
        }
    }
}

// MARK: - State tints that stay readable as fill AND label

/// The connected / warning / error colours the connection controls paint as
/// BOTH a low-opacity fill and the label on top of it.
///
/// `systemGreen`, `systemOrange` and `systemRed` are tuned to be read against a
/// neutral background. Painted over their own 12–15% tint they compute to
/// ~2.0:1 in light mode — under half the 4.5:1 that `.subheadline` and
/// `.caption2` need, and hue is the one channel that has already failed. Dark
/// mode measures ~6.2:1 the same way, so it keeps the system values exactly and
/// only the light ones are darkened.
///
/// These live here rather than on the one view that needed them first: the same
/// pairing appears on the Settings Test Connection button and on Onboarding's,
/// and a second view should not have to reach into a first view's namespace for
/// its palette.
enum BrandTint {
    /// 0-255 channels as SwiftUI wants them. A function rather than tuple
    /// literals inline, because a ternary whose arms are each three untyped
    /// literal divisions is what the type checker gives up on.
    nonisolated static func rgb255(
        _ red: Double, _ green: Double, _ blue: Double
    ) -> (red: Double, green: Double, blue: Double) {
        (red: red / 255, green: green / 255, blue: blue / 255)
    }

    nonisolated static func connectedTintRGB(for scheme: ColorScheme) -> (red: Double, green: Double, blue: Double) {
        scheme == .dark
            ? rgb255(48, 209, 88)    // systemGreen, dark
            : rgb255(26, 110, 46)    // #1A6E2E
    }

    nonisolated static func warningTintRGB(for scheme: ColorScheme) -> (red: Double, green: Double, blue: Double) {
        scheme == .dark
            ? rgb255(255, 159, 10)   // systemOrange, dark
            : rgb255(179, 45, 0)     // #B32D00
    }

    /// Onboarding paints its failed-connection state red where Settings paints
    /// its own orange, and that difference is deliberate — the two cards say
    /// different things — so the mapping is a third entry rather than a reuse
    /// of `warningTintRGB`.
    nonisolated static func errorTintRGB(for scheme: ColorScheme) -> (red: Double, green: Double, blue: Double) {
        scheme == .dark
            ? rgb255(255, 69, 58)    // systemRed, dark
            : rgb255(179, 38, 30)    // #B3261E
    }

    nonisolated static func color(_ rgb: (red: Double, green: Double, blue: Double)) -> Color {
        Color(red: rgb.red, green: rgb.green, blue: rgb.blue)
    }
}
