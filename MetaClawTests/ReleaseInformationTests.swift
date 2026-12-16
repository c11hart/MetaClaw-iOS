import Testing
import Foundation
@testable import MetaClaw

struct ReleaseInformationTests {
    @Test func publicSiteRequiresABareHost() {
        let page = ReleaseInformationView.Page.privacy
        for host in ["", "localhost", "https://example.org", "a.b/other", "a..b",
                     "foo@bar.test", "a.b?redirect", "-a.b", "foo.example:9000"] {
            #expect(page.website(host: host) == nil)
        }
        #expect(page.website(host: "metaclaw.example")?.absoluteString == "https://metaclaw.example/privacy/")
    }

    @Test func offlinePagesAreBundled() {
        for page in ReleaseInformationView.Page.allCases {
            let sections = page.sections()
            #expect(sections.count >= 4)
            #expect(sections.allSatisfy { $0.count >= 2 && !$0[0].isEmpty })
        }
        #expect(ReleaseInformationView.Page.privacy.sections().contains { $0.first == "Camera questions" })
    }
}
