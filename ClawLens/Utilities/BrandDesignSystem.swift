import SwiftUI

// MARK: - Surfaces
//
// Use navy on light surfaces and coral on dark surfaces. Tests cover both
// text against a panel and glyphs against the accent fill.

extension Color {
    /// The fill under a `BrandPanel`. White in light mode; in dark mode a
    /// navy-leaning charcoal, dark enough that coral text on it keeps AA (~5:1).
    static func brandSurface(for scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.09, green: 0.10, blue: 0.13)
            : Color.white
    }

    /// Text and glyphs drawn ON a `brandAccent` fill. Black on coral, not
    /// white: white on coral measures ~3.4:1, under the 4.5:1 that body text
    /// needs; black measures ~6.2:1. White on navy is ~11:1.
    static func brandOnAccent(for scheme: ColorScheme) -> Color {
        scheme == .dark ? .black : .white
    }
}

/// Quiet, adaptive depth behind a whole page. Decorative only: nothing here
/// conveys connection or work status, so VoiceOver never meets it.
struct BrandPageBackground: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        LinearGradient(colors: scheme == .dark
            ? [Color(red: 0.05, green: 0.06, blue: 0.09), Color(red: 0.03, green: 0.035, blue: 0.055)]
            : [Color(red: 0.955, green: 0.96, blue: 0.975), Color(red: 0.93, green: 0.94, blue: 0.96)],
            startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay(alignment: .topTrailing) {
                RadialGradient(colors: [Color.brandAccent(for: scheme).opacity(0.07), .clear],
                    center: .topTrailing, startRadius: 0, endRadius: 430)
            }
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }
}

/// One card on a page. Replaces the padded `secondarySystemGroupedBackground`
/// rectangle every card used to draw for itself, so the cards on a page agree
/// on padding, radius and edge.
struct BrandPanel<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.brandSurface(for: scheme), in: RoundedRectangle(cornerRadius: 24))
            .overlay {
                RoundedRectangle(cornerRadius: 24)
                    .strokeBorder(scheme == .dark ? .white.opacity(0.08) : .black.opacity(0.045), lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

/// `BrandPanel` as a modifier, for a card whose body is already a finished
/// view expression.
struct BrandPanelStyle: ViewModifier {
    func body(content: Content) -> some View {
        BrandPanel { content }
    }
}

/// A leading glyph in a tinted rounded square. Scales with Dynamic Type and
/// is hidden from VoiceOver: the row beside it carries the words.
struct BrandIconBadge: View {
    let systemName: String
    @Environment(\.colorScheme) private var scheme
    @ScaledMetric(relativeTo: .body) private var size = 44.0

    var body: some View {
        Image(systemName: systemName)
            .font(.body.weight(.semibold))
            .foregroundStyle(Color.brandAccent(for: scheme))
            .frame(width: size, height: size)
            .background(Color.brandAccent(for: scheme).opacity(0.11), in: RoundedRectangle(cornerRadius: 14))
            .accessibilityHidden(true)
    }
}

struct BrandSectionHeading: View {
    let title: String
    var subtitle: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.title3.weight(.semibold))
            if let subtitle { Text(subtitle).font(.subheadline).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Navigation labels use explicit names so VoiceOver and UI automation keep
/// stable destinations even as the descriptive copy beneath them changes.
struct BrandNavigationRow: View {
    let title: String
    let subtitle: String
    let icon: String

    var body: some View {
        HStack(spacing: 14) {
            BrandIconBadge(systemName: icon)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body.weight(.semibold)).foregroundStyle(.primary)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 2)
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .frame(minHeight: 52)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
    }
}

/// A decorative mark, not an invented activity meter or a constantly running
/// animation.
struct BrandCoreMark: View {
    var size: CGFloat = 104
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            Circle().stroke(Color.brandAccent(for: scheme).opacity(0.10), lineWidth: 1)
            Circle().trim(from: 0.08, to: 0.42)
                .stroke(Color.brandAccent(for: scheme).opacity(0.55), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-70))
            Circle().fill(Color.brandAccent(for: scheme).opacity(0.06)).padding(12)
            Circle().stroke(Color.brandAccent(for: scheme).opacity(0.18), lineWidth: 1).padding(12)
            Image(systemName: "waveform")
                .font(.system(size: size * 0.30, weight: .light))
                .foregroundStyle(Color.brandAccent(for: scheme))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
