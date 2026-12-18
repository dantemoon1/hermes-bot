import Foundation
import Testing
@testable import HermesKit

struct GatewayReachabilityTests {
    @Test func theWebappMustAnswerInPerson() throws {
        let url = try #require(URL(string: "https://example.invalid/api/status"))
        func check(_ text: String, code: Int = 200, cellular: Bool = false) throws -> GatewayReachability {
            let http = try #require(HTTPURLResponse(url: url, statusCode: code, httpVersion: "1.1", headerFields: nil))
            return GatewayReachability.interpret(Data(text.utf8), response: http, expectedID: "home", cellular: cellular)
        }
        let body = #"{"version":"1","auth_required":true,"install_id":"home"}"#
        #expect(try check(body, cellular: true) == .answered(cellular: true))
        #expect(try check(body, code: 302) == .unavailable)
        #expect(try check(body, code: 503) == .unavailable)
        #expect(try check(#"{"version":"1","auth_required":true,"install_id":"away"}"#) == .differentServer)
        #expect(try check(#"{"version":"1","gateway_running":true}"#) == .answered(cellular: false))
        #expect(try check(#"{"version":"1"}"#) == .unavailable)
        #expect(try check("Landing page") == .unavailable)
    }
}
