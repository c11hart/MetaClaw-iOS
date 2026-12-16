import SwiftUI

/// The same text is packaged offline and rendered by scripts/build-site.py.
struct ReleaseInformationView: View {
    nonisolated enum Page: String, CaseIterable {
        case privacy = "Privacy"
        case terms = "Terms"
        case support = "Support"

        var title: String {
            switch self {
            case .privacy: "Privacy Policy"
            case .terms: "Terms of Use"
            case .support: "Support"
            }
        }

        func website(host: String?) -> URL? {
            guard let host, host.count <= 253, host.contains("."),
                  host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                      (1...63).contains($0.count) && $0.first != "-" && $0.last != "-"
                          && $0.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-") }
                  }) else { return nil }
            return URL(string: "https://\(host)/\(rawValue.lowercased())/")
        }

        func sections(bundle: Bundle = .main) -> [[String]] {
            var resources = [rawValue]
            if self == .privacy && AppEdition.includesGlasses { resources.append("Wearables") }
            return resources.flatMap { resource -> [[String]] in
                guard let url = bundle.url(forResource: resource, withExtension: "txt"),
                      let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
                return text.trimmingCharacters(in: .whitespacesAndNewlines)
                    .components(separatedBy: "\n\n").map { $0.components(separatedBy: "\n") }
            }
        }
    }

    let page: Page
    var body: some View {
        let sections = page.sections()
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if let site = page.website(host: Bundle.main.object(forInfoDictionaryKey: "MetaClawSiteHost") as? String) {
                    Link(destination: site) {
                        Label("Open \(page.title) online", systemImage: "arrow.up.right.square")
                    }
                }
                ForEach(sections.indices, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 7) {
                        Text(sections[index][0]).font(.headline).accessibilityAddTraits(.isHeader)
                        Text(sections[index].dropFirst().joined(separator: "\n"))
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .textSelection(.enabled)
            .padding(22)
            .frame(maxWidth: 680, alignment: .leading)
        }
        .navigationTitle(page.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
