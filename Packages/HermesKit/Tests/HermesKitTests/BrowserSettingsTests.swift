import Foundation
import Testing
@testable import HermesKit

struct BrowserSettingsTests {
    @Test func parsesDesktopStatusAndSandboxPlacement() throws {
        let json: JSONValue = .object([
            "profile": .string("default"),
            "supported": .bool(true),
            "installed": .bool(true),
            "missing": .array([]),
            "running": .bool(true),
            "display": .string(":20"),
            "geometry": .string("1440x900"),
            "install_command": .null,
            "browser": .string("/opt/hermes/tools/chromium/chrome"),
            "blocker": .null,
            "placement": .string("gateway"),
            "memory_available_mb": .number(6856),
            "memory_limit_mb": .number(8192),
        ])
        let status = try #require(BotDesktopStatus(json: json))
        #expect(status.supported)
        #expect(status.installed)
        #expect(status.running)
        #expect(status.display == ":20")
        #expect(status.browser == "/opt/hermes/tools/chromium/chrome")
        #expect(!status.isInTerminalSandbox)
        #expect(status.memoryAvailableMB == 6856)

        let sandbox = try #require(BotDesktopStatus(json: .object([
            "supported": .bool(true),
            "installed": .bool(true),
            "missing": .array([.string("Xvnc")]),
            "placement": .string("terminal:docker"),
        ])))
        #expect(sandbox.isInTerminalSandbox)
        #expect(sandbox.missing == ["Xvnc"])
        #expect(BotDesktopStatus(json: .object(["profile": .string("default")])) == nil)
    }

    @Test func parsesBrowserConfigRedactsCDPTreatsLocalCloudAsLocalAndBuildsPatch() {
        let cfg = BrowserConfig(config: .object([
            "browser": .object([
                "headed": .bool(true),
                "use_real_profile": .bool(false),
                "user_data_dir": .string("  hermie-browser  "),
                "engine": .string("lightpanda"),
                "cdp_url": .string("wss://user:secret@remote.example.com:9222/devtools/browser?token=abc"),
                "cloud_provider": .string("browserbase"),
            ]),
            "bot_desktop": .object([
                "auto_start": .bool(true),
                "placement": .string("gateway"),
            ]),
        ]))
        #expect(cfg.headed)
        #expect(!cfg.useRealProfile)
        #expect(cfg.userDataDir == "hermie-browser")
        #expect(cfg.usesLightpanda)
        #expect(cfg.hasRemoteCloudProvider)
        #expect(cfg.redactedCDPDisplay == "wss://remote.example.com:9222")
        #expect(cfg.botDesktopAutoStart)
        #expect(cfg.botDesktopPlacement == "gateway")

        // Upstream `hermes tools` writes `cloud_provider: "local"`, which must NOT be treated as remote cloud.
        let localCloud = BrowserConfig(cloudProvider: "  Local ")
        #expect(!localCloud.hasRemoteCloudProvider)

        let patch = BrowserConfigPatch(headed: true, engine: "auto", cloudProvider: "", botDesktopAutoStart: true)
        #expect(patch.body == .object([
            "config": .object([
                "browser": .object([
                    "headed": .bool(true),
                    "engine": .string("auto"),
                    "cloud_provider": .string(""),
                ]),
                "bot_desktop": .object(["auto_start": .bool(true)]),
            ])
        ]))
    }

    @Test func declinesDisplayInstallSudoWhenNoInstallIsRunning() async throws {
        let (server, endpoint) = try await FakeGateway.start { id, method in
            if method == "ping" {
                return [
                    #"{"jsonrpc":"2.0","id":"srq-1","method":"display.install.sudo","params":{"profile_key":"/opt/data"}}"#,
                    #"{"jsonrpc":"2.0","id":\#(id),"result":{"ok":true}}"#,
                ]
            }
            return [#"{"jsonrpc":"2.0","id":\#(id),"result":{}}"#]
        }
        defer { server.stop() }

        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        defer { Task { await client.disconnect() } }

        _ = try await client.request("ping")
        for _ in 0..<40 where server.responses.isEmpty {
            try await Task.sleep(for: .milliseconds(25))
        }
        let reply = try #require(server.responses.first)
        let result = reply["result"] as? [String: Any]
        #expect(result?["value"] as? String == "")
    }

    @Test func installsBotDesktopOverWebSocketAndStreamsLogs() async throws {
        let (server, endpoint) = try await FakeGateway.start { id, method in
            if method == "display.install" {
                return [
                    #"{"jsonrpc":"2.0","id":\#(id),"result":{"started":true,"profile_key":"/opt/data"}}"#,
                    #"{"jsonrpc":"2.0","method":"event","params":{"type":"display.install.log","payload":{"profile_key":"/opt/data","line":"Setting up tigervnc-standalone-server..."}}}"#,
                    #"{"jsonrpc":"2.0","method":"event","params":{"type":"display.install.done","payload":{"profile_key":"/opt/data","code":0,"status":{"supported":true,"installed":true,"running":false}}}}"#,
                ]
            }
            return [#"{"jsonrpc":"2.0","id":\#(id),"result":{}}"#]
        }
        defer { server.stop() }

        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        defer { Task { await client.disconnect() } }

        let logs = LogBox()
        let result = try await client.installBotDesktop(
            askSudoPassword: { nil },
            onLog: { line in logs.append(line) }
        )
        #expect(result.succeeded)
        #expect(result.status?.installed == true)
        #expect(logs.lines == ["Setting up tigervnc-standalone-server..."])
    }

    @Test func timesOutWhenInstallNeverSendsDone() async throws {
        let (server, endpoint) = try await FakeGateway.start { id, method in
            if method == "display.install" {
                return [#"{"jsonrpc":"2.0","id":\#(id),"result":{"started":true,"profile_key":"/opt/data"}}"#]
            }
            return [#"{"jsonrpc":"2.0","id":\#(id),"result":{}}"#]
        }
        defer { server.stop() }

        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        defer { Task { await client.disconnect() } }

        await #expect(throws: GatewayError.timedOut(method: "display.install")) {
            _ = try await client.installBotDesktop(
                timeout: .milliseconds(150),
                askSudoPassword: { nil },
                onLog: { _ in }
            )
        }
    }

    @Test func throwsUnexpectedReplyOnMalformedDisplayStatus() async throws {
        let (server, endpoint) = try await FakeGateway.start { id, method in
            if method == "display.status" {
                return [#"{"jsonrpc":"2.0","id":\#(id),"result":{"profile":"default"}}"#]
            }
            return [#"{"jsonrpc":"2.0","id":\#(id),"result":{}}"#]
        }
        defer { server.stop() }

        let client = GatewayClient(endpoint: endpoint, token: "demo")
        await client.connect()
        defer { Task { await client.disconnect() } }

        await #expect(throws: GatewayError.unexpectedReply(method: "display.status")) {
            _ = try await client.botDesktopStatus()
        }
    }
}

private final class LogBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    var lines: [String] { lock.withLock { storage } }
    func append(_ line: String) { lock.withLock { storage.append(line) } }
}
