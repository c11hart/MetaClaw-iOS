import Foundation

/// The pages the Settings hub opens, and the search that finds them.
///
/// A discoverability index, not a second settings store. Searching reads no
/// setting and no credential, so nothing typed into a field can ever be found
/// by searching for it, and every result opens the page that holds the real
/// controls.
///
/// The keywords name controls that exist on this app's pages and nothing
/// else. A search that lands on a page without the thing searched for is a
/// dead end that reads as a missing feature, which is worse than no result:
/// "No Results" at least says so.
nonisolated enum SettingsCategory: String, CaseIterable, Identifiable, Hashable, Sendable {
    case connections, voice, assistant, about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .connections: "Connections"
        case .voice: "Voice & listening"
        case .assistant: "Assistant"
        case .about: "About"
        }
    }

    var subtitle: String {
        switch self {
        case .connections: "Gateway, AI sharing & saved connections"
        case .voice: "Voice engine, hands-free & audio"
        case .assistant: "Privacy, name & personality"
        case .about: "Privacy, terms, support & version"
        }
    }

    var systemImage: String {
        switch self {
        case .connections: "network"
        case .voice: "waveform"
        case .assistant: "sparkles"
        case .about: "info.circle"
        }
    }

    /// Words for what each page holds, beyond its title and subtitle. The
    /// bot name is also the wake word, so "wake word" finds both the page
    /// that turns it on and the page that names it.
    private var keywords: String {
        switch self {
        case .connections: "gateway address server URL host IP port HTTPS token bearer model saved connections check test retry connection status AI sharing consent permission revoke stop"
        case .voice: "ElevenLabs API key voice ID preview test iOS system voice engine hands-free wake word listening microphone battery audio output input route speaker Bluetooth AirPods" + (AppEdition.includesGlasses ? " glasses" : "")
        case .assistant: "bot name assistant personality system prompt reset default wake word privacy device actions" + (AppEdition.includesGlasses ? " photos camera" : "")
        case .about: "version gateway saved connections privacy policy terms of use support help"
        }
    }

    /// The categories every whitespace-separated term of `query` appears in,
    /// in hub order. Case- and diacritic-insensitive; an empty query is every
    /// category.
    static func matching(_ query: String) -> [Self] {
        let terms = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !terms.isEmpty else { return allCases }
        return allCases.filter { category in
            let searchableText = [category.title, category.subtitle, category.keywords].joined(separator: " ")
            return terms.allSatisfy { searchableText.localizedStandardContains($0) }
        }
    }
}
