import Foundation
import HermesBotCore

/// Commands start at home and run with the signed-in user's privileges.
@MainActor enum MacShell {
    static let maxOutputBytes = 60_000

    static func run(_ command: String, in folder: URL = FileManager.default.homeDirectoryForCurrentUser,
                    timeout: Duration = .seconds(60),
                    current: @MainActor () -> Bool) async throws -> String {
        try await execute(command, folder: folder, timeout: timeout, current: current)
    }

    static func run(command: String, cwd: String? = nil, timeout: Duration = .seconds(60),
                    current: @MainActor () -> Bool) async throws -> String {
        try Task.checkCancellation()
        guard current() else { throw CancellationError() }
        let folder: URL
        if let cwd = cwd?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
            let expanded = (cwd as NSString).expandingTildeInPath
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                return "Invalid working directory: \(cwd)"
            }
            folder = URL(fileURLWithPath: expanded, isDirectory: true)
        } else {
            folder = FileManager.default.homeDirectoryForCurrentUser
        }
        return try await execute(command, folder: folder, timeout: timeout, current: current)
    }

    static func run(_ lookup: MacLookup, current: @MainActor () -> Bool) async throws -> String {
        guard let command = lookup.command else { throw CancellationError() }
        let seconds = min(max(lookup.timeout ?? 60, 1), 90)
        return try await run(command: command, cwd: lookup.cwd, timeout: .seconds(seconds), current: current)
    }

    private static func execute(_ command: String, folder: URL, timeout: Duration,
                                current: @MainActor () -> Bool) async throws -> String {
        try Task.checkCancellation()
        guard current() else { throw CancellationError() }
        let child = Process(), output = Pipe()
        let reader = output.fileHandleForReading, writer = output.fileHandleForWriting
        defer { try? reader.close(); try? writer.close() }
        let fd = reader.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw CocoaError(.fileReadUnknown) }
        child.executableURL = URL(filePath: "/bin/zsh")
        child.arguments = ["-lc", command]
        child.currentDirectoryURL = folder
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = output
        child.standardError = output
        try child.run()
        try? writer.close()
        let deadline = ContinuousClock.now + timeout
        var bytes = [UInt8](), buffer = [UInt8](repeating: 0, count: 8192)
        var truncated = false
        defer {
            if child.isRunning {
                let pid = child.processIdentifier
                if pid > 1 {
                    let pgid = getpgid(pid)
                    if pgid == pid { kill(-pid, SIGKILL) } else { kill(pid, SIGKILL) }
                }
            }
        }
        while true {
            try Task.checkCancellation()
            guard current(), .now < deadline else { throw CancellationError() }
            let finished = !child.isRunning
            var drained = false
            for _ in 0..<16 {
                let size = read(fd, &buffer, buffer.count)
                if size <= 0 { drained = true; break }
                let room = maxOutputBytes - bytes.count
                bytes += buffer.prefix(min(max(room, 0), size))
                if size > room { truncated = true }
            }
            if finished && drained { break }
            try await Task.sleep(for: .milliseconds(drained ? 25 : 1))
        }
        var text = String(decoding: bytes, as: UTF8.self)
        if text.utf8.count > maxOutputBytes {
            text = MacOutput.clip(text, maxBytes: maxOutputBytes, suffix: "")
            truncated = true
        }
        let status = child.terminationReason == .exit ? "Exit" : "Signal"
        return "\(status) \(child.terminationStatus)\n" + text + (truncated ? "\n[Output shortened]" : "")
    }
}
