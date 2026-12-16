import SwiftUI
import Testing
import UIKit
@testable import ClawLens

@MainActor
struct DesignSystemPortTests {
    @Test func accentTextRemainsReadableOnPanelsInBothAppearances() {
        for scheme in [ColorScheme.light, .dark] {
            #expect(contrast(.brandAccent(for: scheme), .brandSurface(for: scheme)) >= 4.5)
        }
    }

    @Test func filledActionForegroundMaintainsNormalTextContrast() {
        for scheme in [ColorScheme.light, .dark] {
            #expect(contrast(.brandAccent(for: scheme), .brandOnAccent(for: scheme)) >= 4.5)
        }
    }

    /// White on coral is the pairing the dark-mode rule exists to avoid.
    @Test func whiteOnCoralIsTheFailureTheRuleAvoids() {
        #expect(contrast(.brandCoral, .white) < 4.5)
        #expect(Color.brandOnAccent(for: .dark) == .black)
    }

    private func contrast(_ a: Color, _ b: Color) -> Double {
        let first = luminance(a), second = luminance(b)
        return (max(first, second) + 0.05) / (min(first, second) + 0.05)
    }

    private func luminance(_ color: Color) -> Double {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        func linear(_ value: CGFloat) -> Double {
            let channel = Double(value)
            return channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
        }
        return linear(red) * 0.2126 + linear(green) * 0.7152 + linear(blue) * 0.0722
    }
}
