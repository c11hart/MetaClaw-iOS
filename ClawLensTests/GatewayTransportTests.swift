import Foundation
import Testing
@testable import ClawLens

@MainActor
struct GatewayTransportTests {
    @Test func remoteGatewaysUseTLS() {
        for address in ["gateway.example.com", "https://gateway.example.com", "wss://gateway.example.com"] {
            #expect(OpenClawService.gatewayEndpoint(address, chat: false)?.absoluteString == "wss://gateway.example.com")
            #expect(OpenClawService.gatewayEndpoint(address, chat: true)?.absoluteString == "https://gateway.example.com/v1/chat/completions")
        }
    }

    @Test func avoidAmbiguousOrUnencryptedDestinations() {
        for address in ["", "ws://gateway.example.com", "http://192.168.1.1.example.org",
                        "http://localhost@gateway.example", "https://user@example.org",
                        "https://example.org?token=value", "https://example.org/#login", "file:///x"] {
            for chat in [false, true] {
                #expect(OpenClawService.gatewayEndpoint(address, chat: chat) == nil)
            }
        }
    }

    @Test func localPathsAndExplicitTLSArePreserved() {
        let endpoint = "192.168.1.20:18789/prefix/"
        #expect(OpenClawService.gatewayEndpoint(endpoint, chat: true)?.absoluteString == "http://192.168.1.20:18789/prefix/v1/chat/completions")
        #expect(OpenClawService.gatewayEndpoint("https://" + endpoint, chat: false)?.scheme == "wss")
        #expect(OpenClawService.gatewayEndpoint("ws://127.0.0.1:18789", chat: true)?.scheme == "http")
    }
}
