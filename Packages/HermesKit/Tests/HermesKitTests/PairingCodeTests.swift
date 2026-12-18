import Foundation
import Testing
@testable import HermesKit

struct PairingCodeTests {
    @Test func aTokenCodeComesBackAsItWent() {
        let code = PairingCode(address: "http://nas.local:9119", way: .token("a b&c=d/é"), name: "Home & away")
        #expect(PairingCode(text: code.text) == code)
    }

    @Test func aPasswordGatewayCarriesTheUsernameAndNoSecret() {
        let code = PairingCode(address: "https://hermes.example.com/app", way: .password(username: "sam"))
        #expect(PairingCode(text: code.text) == code)
        #expect(!code.text.contains("t="))
    }

    @Test func anythingElseIsNotACode() {
        #expect(PairingCode(text: "https://example.com/?a=http://nas.local&t=x") == nil)
        #expect(PairingCode(text: "hermesbot:pair?v=2&a=http://nas.local&t=x") == nil)
        #expect(PairingCode(text: "hermesbot:pair?v=1&a=file:///etc/passwd&t=x") == nil)
        #expect(PairingCode(text: "hermesbot:pair?v=1&a=http://user:pw@nas.local&t=x") == nil)
        #expect(PairingCode(text: "hermesbot:pair?v=1&a=http://nas.local") == nil)
        #expect(PairingCode(text: "hermesbot:other?v=1&a=http://nas.local&t=x") == nil)
        #expect(PairingCode(text: String(repeating: "a", count: 5000)) == nil)
    }

    @Test func theFirstOfARepeatedFieldIsTheOneRead() {
        #expect(PairingCode(text: "hermesbot:pair?v=1&a=http://nas.local&t=one&t=two")?.way == .token("one"))
    }

    @Test func anAddressOnlyThatComputerCanUseIsKnown() {
        #expect(PairingCode.isLoopback("http://127.0.0.1:9119"))
        #expect(PairingCode.isLoopback("http://localhost:9119"))
        #expect(PairingCode.isLoopback("http://[::1]:9119"))
        #expect(PairingCode.isLoopback("http://[::]:9120"))
        #expect(PairingCode.isLoopback("http://0.0.0.0:9120"))
        #expect(PairingCode.isLoopback("http://localhost.:9120"))
        #expect(!PairingCode.isLoopback("http://192.168.1.20:9119"))
        #expect(!PairingCode.isLoopback("https://nas.tail1234.ts.net"))
    }

    @Test func aCodeDescribesItselfWithoutItsToken() {
        let code = PairingCode(address: "http://nas.local:9119", way: .token("sekret"))
        #expect(!"\(code)".contains("sekret"))
        #expect(!String(reflecting: code).contains("sekret"))
    }
}
