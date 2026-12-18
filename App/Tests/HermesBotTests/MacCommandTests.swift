import Foundation
import Testing
import HermesBotCore
import HermesKit
@testable import HermesBot

@MainActor struct MacCommandTests {
    @Test func commandsStartAtHomeAndCanChangeFilesElsewhere() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let marker = folder.appendingPathComponent("test.txt")
        let command = "test \"$PWD\" = \"$HOME\" && cd '\(folder.path)' && printf sample >> test.txt && cat test.txt"
        let query = try #require(MacLookup(tool: "command", query: command, call: UUID(), bot: "Trips"))
        #expect(await MacHelper.handle(query, current: { false }) == .unshared)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(await MacHelper.handle(query, current: { true }) == .toolOutput("Exit 0\nsample"))
        #expect(await MacHelper.handle(query, current: { true }) == .toolOutput("Exit 0\nsamplesample"))
        #expect(try String(contentsOf: marker, encoding: .utf8) == "samplesample")
    }

    @Test func revokedDuringExecutionAndTimedOut() async throws {
        var checks = 0
        await #expect(throws: CancellationError.self) {
            try await MacShell.run("sleep 3", current: { checks += 1; return checks < 3 })
        }
        await #expect(throws: CancellationError.self) {
            try await MacShell.run("sleep 3", timeout: .milliseconds(75), current: { true })
        }
    }

    @Test func toolArguments() {
        #expect(MacLookup(tool: "command", query: " ", call: UUID(), bot: "Trips") == nil)
        #expect(MacLookup(tool: "command", query: "pwd", call: UUID(), bot: "Trips")?.command == "pwd")
        #expect(MacLookup(tool: "messages", query: "", call: UUID(), bot: "Trips") != nil)
    }

    @Test func workingDirectoryExpansionValidationAndLookupEntry() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let home = try await MacShell.run(command: "test \"$PWD\" = \"$HOME\" && printf home",
                                          current: { true })
        #expect(home == "Exit 0\nhome")
        let tilde = try await MacShell.run(command: "test \"$PWD\" = \"$HOME\" && printf tilde",
                                           cwd: "~", current: { true })
        #expect(tilde == "Exit 0\ntilde")
        let missing = try await MacShell.run(command: "pwd", cwd: "/definitely/missing-\(UUID().uuidString)",
                                             current: { true })
        #expect(missing.contains("Invalid working directory"))
        #expect(!missing.contains("Exit"))
        let temp = try await MacShell.run(command: "pwd", cwd: folder.path, current: { true })
        #expect(temp.hasPrefix("Exit 0\n"))
        #expect(temp.contains(folder.path) || temp.contains(folder.resolvingSymlinksInPath().path))

        let plain = try #require(MacLookup(tool: "command", query: "printf lookup", call: UUID(), bot: "Trips"))
        #expect(try await MacShell.run(plain, current: { true }) == "Exit 0\nlookup")
        let located = try #require(MacLookup(request: MacToolRequest(source: "command", query: "pwd",
                                                                     cwd: folder.path, timeout: 60, call: UUID()),
                                             bot: "Trips"))
        #expect(try await MacShell.run(located, current: { true }).hasPrefix("Exit 0\n"))
        let absent = try #require(MacLookup(request: MacToolRequest(source: "command", query: "pwd",
                                                                    cwd: "/definitely/missing", call: UUID()),
                                             bot: "Trips"))
        #expect(try await MacShell.run(absent, current: { true }).contains("Invalid working directory"))
    }

    @Test func outputBudgetIsSixtyKilobytes() async throws {
        let output = try await MacShell.run(command: "printf '%70000s' '' | tr ' ' a",
                                            timeout: .seconds(10), current: { true })
        #expect(output.hasPrefix("Exit 0\n"))
        #expect(output.contains("[Output shortened]"))
        #expect(output.utf8.count <= 65_536)
        #expect(output.utf8.count > 59_000)
    }
}
