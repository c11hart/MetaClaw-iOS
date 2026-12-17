import Foundation
import Testing
@testable import MetaClaw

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
        #expect(OpenClawService.gatewayEndpoint(endpoint, chat: true)?.absoluteString == "https://192.168.1.20:18789/prefix/v1/chat/completions")
        #expect(OpenClawService.gatewayEndpoint("https://" + endpoint, chat: false)?.scheme == "wss")
        #expect(OpenClawService.gatewayEndpoint("ws://127.0.0.1:18789", chat: true)?.scheme == "http")
    }

    @Test func localCleartextRequiresAnExplicitSchemeAndSeparateCredentials() {
        for host in ["192.168.1.10", "10.10.4.1", "172.31.1.2", "169.254.3.4", "hub.local"] {
            let address = host + ":18789/Home"
            let secure = OpenClawService.deviceTokenKey(for: address)
            #expect(secure == OpenClawService.deviceTokenKey(for: "HTTPS://" + address))
            #expect(secure == OpenClawService.deviceTokenKey(for: "wss://" + address))
            #expect(secure != OpenClawService.deviceTokenKey(for: "ws://" + address))
            #expect(AppSettings.tokenKey(for: address) != AppSettings.tokenKey(for: "http://" + address))
            #expect(OpenClawService.gatewayEndpoint(address, chat: false)?.scheme == "wss")
            #expect(OpenClawService.gatewayEndpoint(address, chat: true)?.scheme == "https")
            for scheme in ["http://", "WS://"] {
                let chosen = scheme + address
                #expect(OpenClawService.usesCleartextTransport(chosen))
                #expect(OpenClawService.gatewayEndpoint(chosen, chat: true)?.scheme == "http")
                #expect(OpenClawService.gatewayEndpoint(chosen, chat: false)?.scheme == "ws")
            }
        }
    }

    @Test func loopbackKeepsTheDemoButNeverOverridesExplicitTLS() {
        for host in ["LOCALHOST", "127.0.0.1", "[::1]"] {
            let address = host + ":18789"
            #expect(OpenClawService.gatewayEndpoint(address, chat: false)?.scheme == "ws")
            #expect(OpenClawService.gatewayEndpoint(address, chat: true)?.scheme == "http")
            #expect(OpenClawService.gatewayEndpoint("HTTPS://" + address, chat: false)?.scheme == "wss")
            #expect(OpenClawService.deviceTokenKey(for: address) == OpenClawService.deviceTokenKey(for: "http://" + address))
        }
    }
}
