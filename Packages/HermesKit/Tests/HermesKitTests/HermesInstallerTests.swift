import Foundation
import Testing
@testable import HermesKit

#if os(macOS)
@Suite(.serialized, .timeLimit(.minutes(1)))
struct HermesInstallerTests {
    private final class Locked<Value>: @unchecked Sendable {
        private var stored: Value
        private let lock = NSLock()
        init(_ stored: Value) { self.stored = stored }
        var value: Value { lock.withLock { stored } }
        func mutate(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
    }

    private func tool(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Tools/\(name)")
    }

    /// A wrapper carrying the pretend installer's environment, so tests never change the
    /// process-wide environment of the test runner.
    private func installerScript(fail: String? = nil, delay: Int = 0, pidFile: URL? = nil) throws -> (URL, URL, () -> Void) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("installer-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appendingPathComponent("install.sh")
        var lines = ["#!/bin/sh"]
        if let fail { lines.append("export FAKE_INSTALL_FAIL='\(fail)'") }
        if delay != 0 { lines.append("export FAKE_INSTALL_DELAY='\(delay)'") }
        if let pidFile { lines.append("export FAKE_INSTALL_PIDFILE='\(pidFile.path)'") }
        lines.append("exec /bin/bash '\(tool("fake-install.sh").path)' \"$@\"")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (script, folder, { try? FileManager.default.removeItem(at: folder) })
    }

    /// A pretend `hermes` command. Its wrapper writes its own pid before `exec`, so the
    /// pid is still the Python command's after the shell replaces itself.
    private func hermesCommand(saying origin: String, ensureDelay: Double = 0, pidFile: URL? = nil) throws -> (URL, () -> Void) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("hermes-command-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let command = folder.appendingPathComponent("hermes")
        var lines = ["#!/bin/sh"]
        if ensureDelay != 0 { lines.append("export HERMES_FAKE_ENSURE_DELAY='\(ensureDelay)'") }
        if let pidFile { lines.append("echo $$ > '\(pidFile.path)'") }
        lines.append("exec /usr/bin/env python3 '\(tool("fake-hermes.py").path)' '\(origin)' \"$@\"")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: command)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        return (command, { try? FileManager.default.removeItem(at: folder) })
    }

    @Test func stagesNeedingNoInputRunInOrderWithProgress() async throws {
        let (script, _, remove) = try installerScript()
        defer { remove() }
        let seen = Locked<[HermesInstaller.Progress]>([])
        try await HermesInstaller(script: script).install(extraSteps: 1) { progress in
            seen.mutate { $0.append(progress) }
        }
        let starts = seen.value.filter { $0.detail == nil }
        #expect(starts.map(\.title) == [
            "System prerequisites",
            "Download Hermes Agent",
            "Create Python environment",
            "Install Python dependencies",
            "Prepare config and skills",
            "Install command and app",
            "Finish install",
        ])
        #expect(starts.map(\.index) == Array(1...7))
        #expect(starts.allSatisfy { $0.count == 8 })
    }


    @Test func detailLinesArriveInOrderDuringTheirStageWithoutMarksOrFrames() async throws {
        let (script, _, remove) = try installerScript()
        defer { remove() }
        let seen = Locked<[HermesInstaller.Progress]>([])
        try await HermesInstaller(script: script).install { progress in
            seen.mutate { $0.append(progress) }
        }

        let events = seen.value
        let archiveLines = events.compactMap(\.detail).filter { $0.contains("Hermes Agent archive") }
        #expect(archiveLines == ["Downloading the Hermes Agent archive", "Unpacking the Hermes Agent archive"])
        #expect(events.allSatisfy { $0.detail?.hasPrefix("{") != true })
        #expect(events.allSatisfy { $0.detail?.first != "→" })

        let repositoryStart = try #require(events.firstIndex { $0.title == "Download Hermes Agent" && $0.detail == nil })
        let firstArchiveLine = try #require(events.firstIndex { $0.detail == "Downloading the Hermes Agent archive" })
        let venvStart = try #require(events.firstIndex { $0.title == "Create Python environment" && $0.detail == nil })
        #expect(repositoryStart < firstArchiveLine)
        #expect(firstArchiveLine < venvStart)
    }

    @Test func aFailingStageThrowsItsReasonAndLastLineAndStops() async throws {
        let (script, _, remove) = try installerScript(fail: "python-deps")
        defer { remove() }
        let seen = Locked<[String]>([])
        do {
            try await HermesInstaller(script: script).install { progress in
                if progress.detail == nil { seen.mutate { $0.append(progress.title) } }
            }
            Issue.record("install should have failed")
        } catch HermesInstaller.Failure.stage(let title, let reason, let lastLine) {
            #expect(title == "Install Python dependencies")
            #expect(reason == "Could not install Python dependencies: connection reset")
            #expect(lastLine == "error: Failed to download wheel for pydantic-core (connection reset)")
            #expect(seen.value == [
                "System prerequisites",
                "Download Hermes Agent",
                "Create Python environment",
                "Install Python dependencies",
            ])
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func cancelEndsTheRunningStageAndInstallThrowsCancelled() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("install-pid-\(UUID().uuidString)")
        let (script, _, remove) = try installerScript(delay: 5, pidFile: pidFile)
        defer { remove(); try? FileManager.default.removeItem(at: pidFile) }
        let installer = HermesInstaller(script: script)
        let installing = Task { try await installer.install { _ in } }
        var pid: Int32?
        for _ in 0..<100 {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8), let found = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                pid = found
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(pid != nil)
        await installer.cancel()
        do {
            try await installing.value
            Issue.record("install should have been cancelled")
        } catch HermesInstaller.Failure.cancelled {
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(pid.map { kill($0, 0) != 0 } == true)
    }

    @Test func aNonHTTPSWebScriptIsRefusedAndABadManifestThrows() async throws {
        do {
            try await HermesInstaller(script: URL(string: "http://example.com/install.sh")!).install { _ in }
            Issue.record("a non-https script should have been refused")
        } catch HermesInstaller.Failure.download {
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("installer-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bad = folder.appendingPathComponent("install.sh")
        try Data("#!/bin/sh\necho not-json\n".utf8).write(to: bad)
        do {
            try await HermesInstaller(script: bad).install { _ in }
            Issue.record("a bad manifest should have failed")
        } catch HermesInstaller.Failure.manifest {
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    /// A stage whose child keeps stdout open after bash has gone. The pid file lets the
    /// test kill that child rather than leaving sleeps behind.
    private func lingeringInstaller(fails: Bool) throws -> (script: URL, folder: URL, pidFile: URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lingering-installer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appendingPathComponent("install.sh")
        let pidFile = folder.appendingPathComponent("sleep.pid")
        let ending = fails
            ? [
                "echo 'error: pretend failure'",
                "echo '{\"ok\":false,\"stage\":\"linger\",\"skipped\":false,\"reason\":\"Pretend failure.\"}'",
                "exit 1",
            ]
            : [
                "wait",
                "echo '{\"ok\":true,\"stage\":\"linger\",\"skipped\":false}'",
            ]
        let lines = [
            "#!/bin/bash",
            "if [ \"$1\" = --manifest ]; then",
            "  echo '{\"protocol_version\":1,\"stages\":[{\"name\":\"linger\",\"title\":\"Lingering stage\",\"category\":\"test\",\"needs_user_input\":false}]}'",
            "  exit 0",
            "fi",
            "/bin/sh -c 'trap \"\" TERM HUP; echo holding; exec sleep 30' &",
            "echo $! > '\(pidFile.path)'",
        ] + ending
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: script)
        return (script, folder, pidFile)
    }

    private func killSleeper(in folder: URL) {
        let pidFile = folder.appendingPathComponent("sleep.pid")
        if let text = try? String(contentsOf: pidFile, encoding: .utf8),
           let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            kill(pid, SIGKILL)
        }
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func aFailureIsNotHeldOpenByAChildOfTheStage() async throws {
        let (script, folder, _) = try lingeringInstaller(fails: true)
        defer { killSleeper(in: folder) }
        let started = ContinuousClock.now
        do {
            try await HermesInstaller(script: script).install { _ in }
            Issue.record("install should have failed")
        } catch HermesInstaller.Failure.stage(_, let reason, _) {
            #expect(reason == "Pretend failure.")
            #expect(ContinuousClock.now - started < .seconds(2))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func cancellationIsNotHeldOpenByAChildOfTheStage() async throws {
        let (script, folder, pidFile) = try lingeringInstaller(fails: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let installer = HermesInstaller(script: script)
        let installing = Task { try await installer.install { _ in } }
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: pidFile.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(FileManager.default.fileExists(atPath: pidFile.path))
        let pidText = try? String(contentsOf: pidFile, encoding: .utf8)
        let pid = pidText.flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let started = ContinuousClock.now
        await installer.cancel()
        do {
            try await installing.value
            Issue.record("install should have been cancelled")
        } catch HermesInstaller.Failure.cancelled {
            #expect(ContinuousClock.now - started < .seconds(4))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        let deadline = Date.now.addingTimeInterval(5)
        while let pid, kill(pid, 0) == 0, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(pid.map { kill($0, 0) != 0 } == true)
    }


    /// Writes a one-stage installer whose manifest and stage output the test chooses exactly.
    private func exactInstaller(manifest: [String], stage: [String]) throws -> (URL, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("exact-installer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = folder.appendingPathComponent("install.sh")
        let lines = [
            "#!/bin/bash",
            "if [ \"$1\" = --manifest ]; then",
        ] + manifest + [
            "  exit 0",
            "fi",
        ] + stage
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return (script, folder)
    }

    @Test func crlfManifestAndFrameAreRead() async throws {
        let (script, folder) = try exactInstaller(
            manifest: [#"  printf '%s\r\n' '{"protocol_version":1,"stages":[{"name":"one","title":"One stage","needs_user_input":false}]}'"#],
            stage: [
                #"  printf '%s\r\n' 'plain output'"#,
                #"  printf '%s\r\n' '{"ok":true,"stage":"one","skipped":false}'"#,
            ])
        defer { try? FileManager.default.removeItem(at: folder) }
        try await HermesInstaller(script: script).install { _ in }
    }

    @Test func nonBooleanManifestAndFrameFieldsDoNotCount() async throws {
        let (badManifest, badFolder) = try exactInstaller(
            manifest: [#"  echo '{"protocol_version":1,"stages":[{"name":"one","title":"One stage","needs_user_input":"false"}]}'"#],
            stage: [#"  echo '{"ok":true,"stage":"one"}'"#])
        defer { try? FileManager.default.removeItem(at: badFolder) }
        do {
            try await HermesInstaller(script: badManifest).install { _ in }
            Issue.record("a string needs_user_input should not make a manifest")
        } catch HermesInstaller.Failure.manifest {
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        let (badFrame, frameFolder) = try exactInstaller(
            manifest: [#"  echo '{"protocol_version":1,"stages":[{"name":"one","title":"One stage","needs_user_input":false}]}'"#],
            stage: [#"  echo '{"ok":1,"stage":"one"}'"#, "  exit 0"])
        defer { try? FileManager.default.removeItem(at: frameFolder) }
        do {
            try await HermesInstaller(script: badFrame).install { _ in }
            Issue.record("a numeric ok should not make a result")
        } catch HermesInstaller.Failure.stage(_, let reason, _) {
            #expect(reason == "stage failed (exit 0)")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func unrelatedJSONDoesNotDecideAStageAndJSONIsNotTheLastPlainLine() async throws {
        let (script, folder) = try exactInstaller(
            manifest: [#"  echo '{"protocol_version":1,"stages":[{"name":"one","title":"One stage","needs_user_input":false}]}'"#],
            stage: [
                #"  echo 'last plain words'"#,
                #"  echo '{"ok":true,"stage":"one"}'"#,
                #"  echo '{"ok":false,"reason":"unrelated"}'"#,
                #"  echo '{"other":true}'"#,
            ])
        defer { try? FileManager.default.removeItem(at: folder) }
        try await HermesInstaller(script: script).install { _ in }

        let (failing, failFolder) = try exactInstaller(
            manifest: [#"  echo '{"protocol_version":1,"stages":[{"name":"one","title":"One stage","needs_user_input":false}]}'"#],
            stage: [
                #"  echo 'last plain words'"#,
                #"  echo '{"ok":false,"stage":"one","reason":"No good."}'"#,
                #"  echo '{"unrelated":true}'"#,
                "  exit 1",
            ])
        defer { try? FileManager.default.removeItem(at: failFolder) }
        do {
            try await HermesInstaller(script: failing).install { _ in }
            Issue.record("stage should have failed")
        } catch HermesInstaller.Failure.stage(_, _, let lastLine) {
            #expect(lastLine == "last plain words")
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func displayTextIsCappedAndControlSequencesAreStripped() async throws {
        let longTitle = String(repeating: "t", count: 100)
        let longReason = String(repeating: "r", count: 300)
        let (script, folder) = try exactInstaller(
            manifest: ["  echo '{\"protocol_version\":1,\"stages\":[{\"name\":\"one\",\"title\":\"\\u001b[31m\(longTitle)\\u0007\",\"needs_user_input\":false}]}'"],
            stage: [
                "  echo '{\"ok\":false,\"stage\":\"one\",\"reason\":\"\\u001b[31m\(longReason)\\u001b]8;;https://example\\u0007link\\u001b]8;;\\u0007\\u0001\"}'",
                "  exit 1",
            ])
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try await HermesInstaller(script: script).install { _ in }
            Issue.record("stage should have failed")
        } catch HermesInstaller.Failure.stage(let title, let reason, _) {
            #expect(title.count == 80)
            #expect(reason.count == 240)
            #expect(!reason.contains("\u{1b}"))
            #expect(!reason.contains("\u{7}"))
            #expect(!reason.contains("\u{1}"))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }


    @Test func cancelDuringThePipeDrainStillEndsTheProcessGroup() async throws {
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("installer-child-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let (script, folder) = try exactInstaller(
            manifest: [#"  echo '{"protocol_version":1,"stages":[{"name":"one","title":"One stage","needs_user_input":false}]}'"#],
            stage: [
                "  (trap '' TERM; sleep 60) &",
                "  echo $! > '\(pidFile.path)'",
                #"  echo '{"ok":true,"stage":"one"}'"#,
                "  exit 0",
            ])
        defer { try? FileManager.default.removeItem(at: folder) }
        var child: pid_t?
        defer { if let child { kill(child, SIGKILL) } }
        let installer = HermesInstaller(script: script)
        let installing = Task { try await installer.install { _ in } }
        try await Task.sleep(for: .milliseconds(300))
        await installer.cancel()
        do {
            try await installing.value
            Issue.record("install should have been cancelled")
        } catch HermesInstaller.Failure.cancelled {
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        let text = try? String(contentsOf: pidFile, encoding: .utf8)
        child = text.flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        try #require(child != nil)
        let deadline = Date.now.addingTimeInterval(5)
        while Date.now < deadline, kill(child!, 0) == 0 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(kill(child!, 0) != 0)
    }


    @Test func quitTerminationEndsACancelledGroupStillInsideItsKillWindow() async throws {
        defer { HermesInstaller.allowLaunchesAgain() }
        let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("installer-quit-child-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let (script, folder) = try exactInstaller(
            manifest: [#"  echo '{"protocol_version":1,"stages":[{"name":"one","title":"One stage","needs_user_input":false}]}'"#],
            stage: [
                "  (trap '' TERM; sleep 60) &",
                "  echo $! > '\(pidFile.path)'",
                #"  echo '{"ok":true,"stage":"one"}'"#,
                "  exit 0",
            ])
        defer { try? FileManager.default.removeItem(at: folder) }
        var child: pid_t?
        defer { if let child { kill(child, SIGKILL) } }
        let installer = HermesInstaller(script: script)
        let installing = Task { try await installer.install { _ in } }
        try await Task.sleep(for: .milliseconds(300))
        await installer.cancel()
        do {
            try await installing.value
            Issue.record("install should have been cancelled")
        } catch HermesInstaller.Failure.cancelled {
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        let text = try? String(contentsOf: pidFile, encoding: .utf8)
        child = text.flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        try #require(child != nil)
        #expect(kill(child!, 0) == 0)

        let started = ContinuousClock.now
        HermesInstaller.terminateAllForQuit()
        while kill(child!, 0) == 0, ContinuousClock.now - started < .milliseconds(1500) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(ContinuousClock.now - started < .milliseconds(1500))
        #expect(kill(child!, 0) != 0)
    }


    @Test func quitStopsAStageFromStartingUntilLaunchesAreAllowedAgain() async throws {
        defer { HermesInstaller.allowLaunchesAgain() }
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("installer-quit-marker-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let (script, folder) = try exactInstaller(
            manifest: [#"  echo '{"protocol_version":1,"stages":[{"name":"one","title":"One stage","needs_user_input":false}]}'"#],
            stage: [
                "  touch '\(marker.path)'",
                #"  echo '{"ok":true,"stage":"one"}'"#,
            ])
        defer { try? FileManager.default.removeItem(at: folder) }

        HermesInstaller.terminateAllForQuit()
        do {
            try await HermesInstaller(script: script).install { _ in }
            Issue.record("install should not run once quit has begun")
        } catch HermesInstaller.Failure.manifest {
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))

        HermesInstaller.allowLaunchesAgain()
        try await HermesInstaller(script: script).install { _ in }
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func invalidUTF8LinesAreDroppedAndC1ControlsAreStripped() async throws {
        let (script, folder) = try exactInstaller(
            manifest: [#"  echo '{"protocol_version":1,"stages":[{"name":"one","title":"One stage","needs_user_input":false}]}'"#],
            stage: [
                #"  printf '\xff\n'"#,
                #"  printf '\342\206\222 detail \177\302\200words\n'"#,
                #"  echo '{"ok":true,"stage":"one"}'"#,
            ])
        defer { try? FileManager.default.removeItem(at: folder) }
        let seen = Locked<[HermesInstaller.Progress]>([])
        try await HermesInstaller(script: script).install { progress in
            seen.mutate { $0.append(progress) }
        }
        #expect(seen.value.allSatisfy { progress in
            guard let detail = progress.detail else { return true }
            return !detail.contains("\u{fffd}") && !detail.contains("\u{7f}") && detail.unicodeScalars.allSatisfy { !(0x80...0x9f).contains($0.value) }
        })
    }

    @Test func ensureGatewayAnswersWhetherHermesStarted() async throws {
        let (good, removeGood) = try hermesCommand(saying: "http://127.0.0.1:1")
        defer { removeGood() }
        #expect(await LocalHermes.ensureGateway(command: good, timeout: .seconds(2)))
        let (none, removeNone) = try hermesCommand(saying: "none")
        defer { removeNone() }
        #expect(await !LocalHermes.ensureGateway(command: none, timeout: .seconds(2)))
    }

    @Test func cancellingAnEnsureEndsItsCommandAndAnswersFalse() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ensure-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pidFile = folder.appendingPathComponent("pid")
        let (command, remove) = try hermesCommand(saying: "http://127.0.0.1:1", ensureDelay: 30, pidFile: pidFile)
        defer { remove() }

        let ensuring = Task { await LocalHermes.ensureGateway(command: command, timeout: .seconds(30)) }
        var pid: Int32?
        for _ in 0..<100 {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8) {
                pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
                if pid != nil { break }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(pid != nil)
        let started = ContinuousClock.now
        ensuring.cancel()
        #expect(await !ensuring.value)
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(pid.map { kill($0, 0) != 0 } == true)
    }

    @Test func quittingEndsAnEnsureAndAnswersFalse() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ensure-quit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pidFile = folder.appendingPathComponent("pid")
        let (command, remove) = try hermesCommand(saying: "http://127.0.0.1:1", ensureDelay: 30, pidFile: pidFile)
        defer { remove() }

        let ensuring = Task { await LocalHermes.ensureGateway(command: command, timeout: .seconds(30)) }
        var pid: Int32?
        for _ in 0..<100 {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8) {
                pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
                if pid != nil { break }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(pid != nil)
        LocalHermes.terminateEnsuresForQuit()
        #expect(await !ensuring.value)
        #expect(pid.map { kill($0, 0) != 0 } == true)
    }
}
#endif
