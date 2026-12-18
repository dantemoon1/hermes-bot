import Foundation
import Testing
@testable import HermesKit

struct DiagnosticLogTests {
    @Test func scrubsURLsWithQueryParamsIPsTokensEmailsPathsAndHosts() {
        let raw = "connect failed https://my.home.ts.net:8642/ws?token=abc123def456&profile=alice Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTYifQ.abcdef123456 from 100.100.1.2:8642 user@example.com /Users/someone/.hermes/.env sk-secretKeyValue1234567890"
        let scrubbed = DiagnosticLog.scrub(raw)

        #expect(!scrubbed.contains("my.home.ts.net"))
        #expect(!scrubbed.contains("abc123def456"))
        #expect(!scrubbed.contains("profile=alice"))
        #expect(!scrubbed.contains("eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9"))
        #expect(!scrubbed.contains("100.100.1.2"))
        #expect(!scrubbed.contains("user@example.com"))
        #expect(!scrubbed.contains("/Users/someone"))
        #expect(!scrubbed.contains("sk-secretKeyValue"))
        #expect(scrubbed.contains("<url>"))
        #expect(scrubbed.contains("<ip>"))
        #expect(scrubbed.contains("<email>"))
        #expect(scrubbed.contains("<path>"))
        #expect(scrubbed.contains("<redacted>"))
    }

    @Test func scrubsBareLocalHostsSingleLabelPortsQuotedSecretsAndPreservesNormalTextAndTimes() {
        let hosts = DiagnosticLog.scrub("tried my-mac.local and hermes.tail1234.ts.net and localhost:8642 and nas:8080")
        #expect(!hosts.contains("my-mac.local"))
        #expect(!hosts.contains("tail1234.ts.net"))
        #expect(!hosts.contains("localhost:8642"))
        #expect(!hosts.contains("nas:8080"))

        let quoted = DiagnosticLog.scrub(#"auth failed password="my secret pass" {"password":"hunter2","access_token":"tok123456"} path=/tmp/hermes.log C:\Users\alice\file.txt"#)
        #expect(!quoted.contains("my secret pass"))
        #expect(!quoted.contains("hunter2"))
        #expect(!quoted.contains("tok123456"))
        #expect(!quoted.contains("/tmp/hermes.log"))
        #expect(!quoted.contains(#"C:\Users\alice"#))

        // Must NOT corrupt ordinary diagnostic messages or wall-clock times.
        #expect(DiagnosticLog.scrub("token connect ok") == "token connect ok")
        #expect(DiagnosticLog.scrub("token connect failed") == "token connect failed")
        #expect(DiagnosticLog.scrub("retried at 12:30:45 after timeout") == "retried at 12:30:45 after timeout")

        // Real IPv6 still scrubs cleanly.
        let ipv6 = DiagnosticLog.scrub("socket closed on fe80::1 and [::1]:8642 and 2001:db8:85a3:0:0:8a2e:370:7334")
        #expect(!ipv6.contains("fe80::1"))
        #expect(!ipv6.contains("[::1]:8642"))
        #expect(!ipv6.contains("2001:db8"))
    }

    @Test func keepsRingBufferAtCapacity() {
        let log = DiagnosticLog(capacity: 5)
        for i in 1...8 {
            log.record(.gateway, "event-\(i)")
        }
        let messages = log.snapshot.map(\.message)
        #expect(messages == ["event-4", "event-5", "event-6", "event-7", "event-8"])
    }

    @Test func exportIncludesHeaderAndScrubbedLines() {
        let log = DiagnosticLog(capacity: 10)
        log.record(.setup, "probe failed on host.local:8642")
        let report = log.exportReport(
            appVersion: "0.6.0",
            platform: .macos,
            osMajor: 15,
            gatewayVersion: .init(parsing: "0.21.6")
        )
        #expect(report.contains("Hermie Diagnostics"))
        #expect(report.contains("App: 0.6.0"))
        #expect(report.contains("Gateway: 0.21"))
        #expect(report.contains("[setup] probe failed on <host>"))
        #expect(!report.contains("host.local:8642"))
    }
}
