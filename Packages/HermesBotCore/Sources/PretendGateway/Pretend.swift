import Foundation

// For tests only: the pretend gateway in `Tools/fake-gateway.py`, shared by this package's
// tests and the Mac app's. It runs a process, so it is for the Mac.
#if os(macOS)
/// A pretend gateway on its own port, stopped when the test lets go of it.
public final class Pretend {
    public let process = Process()
    public let address: String
    public let port: Int

    /// `whenBusy` is what a message to a bot that is answering does: "interrupt" turns
    /// the answer to it, as Hermes does unless set otherwise, "queue" makes it wait, and
    /// "steers" has the answer take it in as it goes on.
    /// `extra` is a further word for a mode that takes one, such as the port that
    /// "redirects" sends its askers on to.
    public init(port: Int = 0, whenBusy: String = "interrupt", extra: String? = nil) async throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tools/fake-gateway.py")
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", script.path, String(port), whenBusy] + (extra.map { [$0] } ?? [])
        // Port 0 lets the system choose: a random one can still be held by the last
        // test's gateway, which is then what this test would find itself talking to.
        // The child writes the port it has bound to a file, since its stdout is shut.
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let portFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("hermes-pretend-\(UUID().uuidString)")
        var environment = ProcessInfo.processInfo.environment
        environment["HERMES_PRETEND_PORT_FILE"] = portFile.path
        process.environment = environment
        try process.run()
        defer { try? FileManager.default.removeItem(at: portFile) }
        var bound: Int?
        for _ in 0..<100 {
            if let written = try? String(contentsOf: portFile, encoding: .utf8) {
                bound = Int(written.trimmingCharacters(in: .whitespacesAndNewlines))
                if bound != nil { break }
            }
            if !process.isRunning { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard let bound else {
            process.terminate()
            process.waitUntilExit()
            throw StartupError(process.isRunning
                ? "The pretend gateway did not say which port it bound within five seconds."
                : "The pretend gateway exited before saying which port it bound.")
        }
        guard port == 0 || bound == port else {
            process.terminate()
            process.waitUntilExit()
            throw StartupError("The pretend gateway bound port \(bound) instead of \(port).")
        }
        self.port = bound
        address = "127.0.0.1:\(bound)"
        // Up when it answers.
        let status = URL(string: "http://\(address)/api/status")!
        for _ in 0..<100 {
            if (try? await URLSession.shared.data(from: status)) != nil { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        process.terminate()
        process.waitUntilExit()
        throw StartupError("The pretend gateway on port \(bound) did not answer within five seconds.")
    }

    struct StartupError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    deinit { process.terminate() }
}
#endif
