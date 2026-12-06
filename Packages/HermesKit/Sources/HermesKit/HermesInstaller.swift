import Foundation

#if os(macOS)
/// Runs Hermes's own install script one stage at a time. Only the stages that need no
/// input are run: setup and the gateway are this app's own next steps.
public actor HermesInstaller {
    public struct Progress: Equatable, Sendable {
        public let title: String
        public let index: Int
        public let count: Int
        public let detail: String?

        public init(title: String, index: Int, count: Int, detail: String? = nil) {
            self.title = title
            self.index = index
            self.count = count
            self.detail = detail
        }
    }

    public enum Failure: Error, Equatable {
        /// The script could not be fetched.
        case download(String)
        /// `--manifest` gave nothing we understand.
        case manifest
        case stage(title: String, reason: String, lastLine: String)
        case cancelled
    }

    public static let officialScript = URL(string: "https://hermes-agent.nousresearch.com/install.sh")!
    public static var log: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hermes/logs/install.log")
    }

    private let script: URL
    private let session: URLSession
    private let processGroup = ProcessGroupControl()
    private var downloadTask: Task<(file: URL, folder: URL?), Error>?
    private var cancelWanted = false

    public init(script: URL = officialScript, session: URLSession = .shared) {
        self.script = script
        self.session = session
    }

    /// Fetches the script when it is a web address, reads its manifest and runs each stage
    /// that needs no input, in order. `count` includes the caller's own following steps.
    public func install(extraSteps: Int = 0, progress: @Sendable @escaping (Progress) -> Void) async throws {
        // A roster makes a new installer for a retry, so a cancel that reached this one
        // first is not erased here: it still means this attempt is not wanted.
        var temporary: URL?
        defer {
            if let temporary { try? FileManager.default.removeItem(at: temporary) }
            downloadTask = nil
        }
        try throwIfCancelled()
        let scriptPath: URL
        if script.isFileURL {
            scriptPath = script
        } else {
            let task = Task { try await self.downloadScript() }
            downloadTask = task
            let downloaded = try await task.value
            downloadTask = nil
            scriptPath = downloaded.file
            temporary = downloaded.folder
        }

        try throwIfCancelled()
        let manifest = try await run(scriptPath, arguments: ["--manifest"])
        try throwIfCancelled()
        guard manifest.status == 0, let stages = Self.manifestStages(from: manifest.stdout), !stages.isEmpty else {
            throw Failure.manifest
        }
        let automatic = stages.filter { !$0.needsInput }
        let count = automatic.count + max(0, extraSteps)
        for (at, stage) in automatic.enumerated() {
            try throwIfCancelled()
            progress(Progress(title: stage.title, index: at + 1, count: count, detail: nil))
            let outcome = try await run(scriptPath, arguments: ["--stage", stage.name, "--json", "--non-interactive"]) { line in
                guard let detail = Self.detailLine(line) else { return }
                progress(Progress(title: stage.title, index: at + 1, count: count, detail: detail))
            }
            try throwIfCancelled()
            let output = outcome.stdout + "\n" + outcome.stderr
            let frame = Self.resultFrame(in: output, stage: stage.name)
            let lastLine = Self.lastPlainLine(in: output)
            guard outcome.status == 0, frame?.ok == true else {
                let reason = frame?.reason?.isEmpty == false ? frame!.reason! : "stage failed (exit \(outcome.status))"
                throw Failure.stage(
                    title: stage.title,
                    reason: Self.capped(Self.cleaned(reason), 240),
                    lastLine: Self.capped(lastLine, 240)
                )
            }
        }
    }

    /// Ends the stage now running. `install` then throws `.cancelled`.
    public func cancel() {
        cancelWanted = true
        downloadTask?.cancel()
        terminateNow()
    }

    /// Signals the process group synchronously, for app termination where no async hop may run.
    public nonisolated func terminateNow() {
        processGroup.terminate()
    }

    /// Ends every stage group still alive, synchronously, as the app itself is ending.
    public static func terminateAllForQuit() {
        ProcessGroupControl.terminateAllForQuit()
    }

    static func allowLaunchesAgain() {
        ProcessGroupControl.allowLaunchesAgain()
    }

    private func throwIfCancelled() throws {
        if cancelWanted { throw Failure.cancelled }
    }

    /// Fetches the script over https only, at most 2 MB, into a private temporary folder.
    private func downloadScript() async throws -> (file: URL, folder: URL?) {
        guard script.scheme?.lowercased() == "https" else {
            throw Failure.download("The installer address must use https.")
        }
        var created: URL?
        do {
            let configuration = session.configuration.copy() as? URLSessionConfiguration ?? .ephemeral
            let got = try await LimitedDownload.run(
                URLRequest(url: script),
                limit: 2 * 1024 * 1024,
                allowsRedirect: { $0.url?.scheme?.lowercased() == "https" },
                configuration: configuration
            )
            guard got.status == 200 else { throw Failure.download("The installer could not be downloaded.") }
            try throwIfCancelled()
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hermes-install-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            created = folder
            let file = folder.appendingPathComponent("install.sh")
            try got.data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            return (file, folder)
        } catch let failure as Failure {
            if let created { try? FileManager.default.removeItem(at: created) }
            throw failure
        } catch GatewayError.rejected(code: 413, message: _) {
            if let created { try? FileManager.default.removeItem(at: created) }
            throw Failure.download("The installer file was larger than expected.")
        } catch {
            if let created { try? FileManager.default.removeItem(at: created) }
            if cancelWanted { throw Failure.cancelled }
            throw Failure.download("Couldn't download the installer. Check your internet connection and try again.")
        }
    }

    private struct Outcome {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    /// Runs `/bin/bash <script> ...` in a process group of its own, with no shell string
    /// and a PATH a Mac app has.
    private func run(_ script: URL, arguments: [String], line: (@Sendable (String) -> Void)? = nil) async throws -> Outcome {
        let out = Pipe(), err = Pipe()
        let spawned: SpawnedStage
        do {
            spawned = try SpawnedStage(script: script, arguments: arguments, stdout: out, stderr: err, group: processGroup)
        } catch {
            // Bash itself could not be started: treat it as the script giving no manifest,
            // or as the stage failing once one is being run.
            return Outcome(status: 127, stdout: "", stderr: error.localizedDescription)
        }
        // The parent does not write: keeping these open would keep EOF from ever arriving.
        try? out.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()
        let outReader = PipeReader(handle: out.fileHandleForReading, line: line)
        let errReader = PipeReader(handle: err.fileHandleForReading, line: line)
        let status = await spawned.wait()
        // The script may have exited while a child it left behind still holds its end of a
        // pipe open. Give the pipe a moment for the last bytes, then use what came. The group
        // is still signallable through that drain.
        async let outData = outReader.finish()
        async let errData = errReader.finish()
        let stdoutData = await outData
        let stderrData = await errData
        processGroup.finish(spawned.pid)
        return Outcome(status: status, stdout: Self.strictText(stdoutData), stderr: Self.strictText(stderrData))
    }

    private struct ManifestStage {
        let name: String
        let title: String
        let needsInput: Bool
    }

    private static func manifestStages(from output: String) -> [ManifestStage]? {
        for line in output.components(separatedBy: "\n").reversed() {
            let line = line.hasSuffix("\r") ? String(line.dropLast()) : line
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = object["stages"] as? [[String: Any]] else { continue }
            let stages = rows.compactMap { row -> ManifestStage? in
                guard let name = row["name"] as? String, !name.isEmpty,
                      let title = row["title"] as? String,
                      let needsInput = strictBool(row["needs_user_input"])
                else { return nil }
                return ManifestStage(name: name, title: capped(cleaned(title), 80), needsInput: needsInput)
            }
            if stages.count == rows.count { return stages }
            return nil
        }
        return nil
    }

    private struct Frame {
        let ok: Bool
        let reason: String?
    }

    /// The last well-formed result frame for this stage. Installer output may carry other
    /// JSON lines; none of them decides whether the stage succeeded.
    private static func resultFrame(in output: String, stage: String) -> Frame? {
        for line in output.components(separatedBy: "\n").reversed() {
            let line = line.hasSuffix("\r") ? String(line.dropLast()) : line
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["stage"] as? String == stage,
                  let ok = strictBool(object["ok"])
            else { continue }
            if let skipped = object["skipped"], strictBool(skipped) == nil { continue }
            if object["reason"] != nil, !(object["reason"] is String) { continue }
            return Frame(ok: ok, reason: object["reason"] as? String)
        }
        return nil
    }

    /// The last non-empty progress/log line, plain meaning not a JSON frame, without ANSI
    /// styling and never longer than what a notice should hold.
    private static func lastPlainLine(in output: String) -> String {
        output.components(separatedBy: "\n").reversed().map(cleaned).first { line in
            !line.isEmpty && !line.hasPrefix("{")
        } ?? ""
    }

    /// A plain installer line worth showing while its stage runs, without its leading mark.
    private static func detailLine(_ line: String) -> String? {
        var text = cleaned(line)
        if let first = text.first, "→⚠✓✗".contains(first) {
            text = String(text.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        guard !text.isEmpty, !text.hasPrefix("{") else { return nil }
        return capped(text, 240)
    }

    private static func cleaned(_ line: String) -> String {
        var text = line
        text = text.replacingOccurrences(
            of: #"\x{1B}\[[0-?]*[ -/]*[@-~]"#,
            with: "",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: #"\x{1B}\][^\x{7}\x{1B}]*(?:\x{7}|\x{1B}\\)"#,
            with: "",
            options: .regularExpression
        )
        text = String(text.unicodeScalars.filter { scalar in
            scalar.value == 9 || scalar.value == 10 || scalar.value == 13 || (scalar.value >= 32 && !(127...159).contains(scalar.value))
        }.map(Character.init))
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Valid UTF-8 lines only: one bad line never takes the collected output with it.
    private static func strictText(_ data: Data) -> String {
        data.split(separator: 0x0a, omittingEmptySubsequences: false)
            .compactMap { String(data: Data($0), encoding: .utf8) }
            .joined(separator: "\n")
    }

    /// JSONSerialization turns every number into NSNumber, and Swift would let 1 pass as Bool.
    private static func strictBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func capped(_ text: String, _ length: Int) -> String {
        text.count > length ? String(text.prefix(length)) : text
    }
}

/// The process group a stage is in. Signalling the group also reaches children that outlive bash.
private final class ProcessGroupControl: @unchecked Sendable {
    private static let registry = Registry()

    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var groups: Set<pid_t> = []
        var shuttingDown = false
    }

    private let lock = NSLock()
    private var group: pid_t?
    private var cancelled = false

    private static func unregister(_ group: pid_t) {
        _ = registry.lock.withLock { registry.groups.remove(group) }
    }

    static func launch(_ spawn: () throws -> pid_t) throws -> pid_t {
        try registry.lock.withLock {
            if registry.shuttingDown {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ECANCELED), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(ECANCELED))])
            }
            let pid = try spawn()
            registry.groups.insert(pid)
            return pid
        }
    }

    static func terminateAllForQuit() {
        func exists(_ group: pid_t) -> Bool {
            if kill(-group, 0) == 0 { return true }
            return errno != ESRCH
        }
        let groups = registry.lock.withLock {
            registry.shuttingDown = true
            return registry.groups
        }
        for group in groups { kill(-group, SIGTERM) }
        var left = groups
        let deadline = Date.now.addingTimeInterval(1)
        while Date.now < deadline {
            left = left.filter(exists)
            if left.isEmpty { break }
            usleep(50_000)
        }
        for group in left { kill(-group, SIGKILL) }
        for group in groups { unregister(group) }
    }

    static func allowLaunchesAgain() {
        registry.lock.withLock { registry.shuttingDown = false }
    }

    func begin(_ pid: pid_t) {
        lock.withLock { group = pid }
    }

    func finish(_ pid: pid_t) {
        let remove = lock.withLock {
            if group == pid, !cancelled {
                group = nil
                return true
            }
            return false
        }
        if remove { Self.unregister(pid) }
    }

    func terminate() {
        let group = lock.withLock {
            cancelled = true
            return group
        }
        guard let group else { return }
        kill(-group, SIGTERM)
        Task.detached {
            try? await Task.sleep(for: .seconds(3))
            kill(-group, SIGKILL)
            Self.unregister(group)
        }
    }
}

/// A bash stage started with `posix_spawn`, so it can be put at the head of its own
/// process group without a shell string or a pre-exec hook.
private final class SpawnedStage: @unchecked Sendable {
    let pid: pid_t

    init(script: URL, arguments: [String], stdout: Pipe, stderr: Pipe, group: ProcessGroupControl) throws {
        var actions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, stdout.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, stderr.fileHandleForWriting.fileDescriptor, STDERR_FILENO)

        var attributes: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        posix_spawnattr_setpgroup(&attributes, 0)
        var signals = sigset_t()
        sigemptyset(&signals)
        posix_spawnattr_setsigmask(&attributes, &signals)
        sigfillset(&signals)
        posix_spawnattr_setsigdefault(&attributes, &signals)

        var environment = ProcessInfo.processInfo.environment
        let home = environment["HOME"] ?? FileManager.default.homeDirectoryForCurrentUser.path
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:\(home)/.local/bin"
        let argvText = ["/bin/bash", script.path] + arguments
        var argv: [UnsafeMutablePointer<CChar>?] = argvText.map { strdup($0) } + [nil]
        let envText = environment.map { "\($0.key)=\($0.value)" }
        var envp: [UnsafeMutablePointer<CChar>?] = envText.map { strdup($0) } + [nil]
        defer {
            for value in argv { free(value) }
            for value in envp { free(value) }
        }

        self.pid = try ProcessGroupControl.launch {
            var pid: pid_t = 0
            let result = posix_spawn(&pid, "/bin/bash", &actions, &attributes, &argv, &envp)
            guard result == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(result), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(result))])
            }
            return pid
        }
        group.begin(pid)
    }

    /// Reaps bash and turns its wait status into the exit-status shape Process used.
    func wait() async -> Int32 {
        var status: Int32 = 0
        while true {
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { break }
            if result == 0 {
                try? await Task.sleep(for: .milliseconds(20))
                continue
            }
            if errno == EINTR { continue }
            break
        }
        if status & 0x7f == 0 { return (status >> 8) & 0xff }
        return 128 + (status & 0x7f)
    }
}

/// Reads a process pipe in chunks as it becomes readable. `finish` waits at most a second
/// past the process's end, since a child the script left behind can hold the pipe open.
private final class PipeReader: @unchecked Sendable {
    private let handle: FileHandle
    private let lineCallback: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var data = Data()
    private var partialLine = Data()
    private var ended = false

    init(handle: FileHandle, line: (@Sendable (String) -> Void)? = nil) {
        self.handle = handle
        lineCallback = line
        handle.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            let chunk = handle.availableData
            self.lock.withLock {
                guard !self.ended else { return }
                if chunk.isEmpty {
                    handle.readabilityHandler = nil
                    self.ended = true
                } else {
                    self.data.append(chunk)
                    // Only the end is needed: the result frame and the last plain line are there.
                    if self.data.count > 64 * 1024 {
                        self.data.removeFirst(self.data.count - 64 * 1024)
                    }
                    self.partialLine.append(chunk)
                    if self.partialLine.count > 16 * 1024, !self.partialLine.contains(0x0a) {
                        self.partialLine.removeFirst(self.partialLine.count - 16 * 1024)
                    }
                }
                let lines = self.takeLines(ending: chunk.isEmpty)
                // Report before the ended state can be observed by finish, so install cannot
                // return ahead of the last line callback for its stage.
                if let report = self.lineCallback {
                    for line in lines { report(line) }
                }
            }
        }
    }

    /// Complete lines held so far. A final unterminated line is read when the pipe ends.
    private func takeLines(ending: Bool) -> [String] {
        var lines: [String] = []
        while let at = partialLine.firstIndex(of: 0x0a) {
            var one = partialLine.subdata(in: partialLine.startIndex..<at)
            if one.last == 0x0d { one.removeLast() }
            if let line = String(data: one, encoding: .utf8) { lines.append(line) }
            partialLine.removeSubrange(partialLine.startIndex...at)
        }
        if ending, !partialLine.isEmpty {
            if let line = String(data: partialLine, encoding: .utf8) { lines.append(line) }
            partialLine.removeAll()
        }
        return lines
    }

    func finish() async -> Data {
        let giveUp = ContinuousClock.now + .seconds(1)
        while ContinuousClock.now < giveUp {
            if lock.withLock({ ended }) { return lock.withLock { data } }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return close()
    }

    private func close() -> Data {
        lock.withLock {
            handle.readabilityHandler = nil
            if !ended { try? handle.close() }
            ended = true
            return data
        }
    }
}
#endif
