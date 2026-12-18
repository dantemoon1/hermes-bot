import Testing
@testable import HermesBot

@MainActor
struct PrivateAccessTests {
    @Test func onlyPrivateNumericAddressesGoIntoSetupCommands() {
        for ip in ["100.64.0.1", "100.127.255.254", "100.101.102.103"] {
            #expect(PrivateAccessView.privateIP(" " + ip + "\n") == ip)
        }
        for value in ["", "0.0.0.0", "100.63.1.2", "100.128.1.2", "100.64.1.256", "100.64.01.1", "100.64.1.2:9120", "100.64.1.2; echo", "100.64.1.2\nnext", "100.64.1.2 extra", "100.64..2", "home.ts.net"] {
            #expect(PrivateAccessView.privateIP(value) == nil)
        }
    }
}
