import Foundation
import HermesKit
import Testing
@testable import HermesBot

/// Installing Hermes from setup, always with the pretend installer and pretend gateway.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct InstallTests {
    private func store() -> (GatewayStore, cleanUp: () -> Void) {
        let name = "HermesBotTests.\(UUID().uuidString)"
        let store = GatewayStore(suite: name, service: name)
        return (store, {
            try? store.clear()
            UserDefaults().removePersistentDomain(forName: name)
        })
    }

    private func tool(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Tools/\(name)")
    }

    private struct PretendInstall {
        let folder: URL
        let installer: URL
        let command: URL
        let control: URL
        let pidFile: URL
        let ensurePidFile: URL
        func remove() { try? FileManager.default.removeItem(at: folder) }
    }

    /// The pretend installer, told where to put its pretend `hermes` command. Nothing in
    /// it or in the command it writes can reach a real Hermes.
    private func pretendInstaller(origin: String, delay: Double = 0, ensureDelay: Double = 0) throws -> PretendInstall {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("install-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let installer = folder.appendingPathComponent("install.sh")
        let command = folder.appendingPathComponent("bin/hermes")
        let control = folder.appendingPathComponent("fail-stage")
        let pidFile = folder.appendingPathComponent("pid")
        let ensurePidFile = folder.appendingPathComponent("ensure-pid")
        var lines = [
            "#!/bin/sh",
            "export FAKE_INSTALL_COMMAND='\(command.path)'",
            "export FAKE_HERMES_ORIGIN='\(origin)'",
            "export FAKE_INSTALL_PIDFILE='\(pidFile.path)'",
            "export FAKE_HERMES_ENSURE_PIDFILE='\(ensurePidFile.path)'",
        ]
        if delay != 0 { lines.append("export FAKE_INSTALL_DELAY='\(delay)'") }
        if ensureDelay != 0 { lines.append("export FAKE_HERMES_ENSURE_DELAY='\(ensureDelay)'") }
        lines.append("if [ -f '\(control.path)' ]; then export FAKE_INSTALL_FAIL=\"$(cat '\(control.path)')\"; fi")
        lines.append("exec /bin/bash '\(tool("fake-install.sh").path)' \"$@\"")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: installer)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: installer.path)
        return PretendInstall(folder: folder, installer: installer, command: command, control: control, pidFile: pidFile, ensurePidFile: ensurePidFile)
    }

    private func roster(
        store: GatewayStore,
        install: PretendInstall,
        gateway: (address: String, token: String)? = nil,
        command: URL? = nil
    ) -> RosterModel {
        RosterModel(
            gateway: gateway,
            store: store,
            readsEnvironment: false,
            hermesCommand: command,
            findHermes: { FileManager.default.isExecutableFile(atPath: install.command.path) ? install.command : nil },
            installerScript: install.installer
        )
    }

    private func savedConnectionsFile() throws -> URL {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("connections-\(UUID().uuidString).json")
        try Data(#"{"connections": [{"id": "a", "kind": "remote", "label": "Home NAS", "url": "http://nas.local:9119", "authMode": "token", "token": {"encoding": "plain", "value": "made-up"}}]}"#.utf8).write(to: file)
        return file
    }

    @Test func installCanBeOfferedOnlyWithNoCommandAndNoFixedGateway() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "tickets")
        let install = try pretendInstaller(origin: "http://\(pretend.address)")
        defer { install.remove() }
        let (store, cleanUp) = store()
        defer { cleanUp() }

        let none = roster(store: store, install: install)
        #expect(none.canInstallHermes)

        let fixed = roster(store: store, install: install, gateway: (pretend.address, "demo"))
        #expect(!fixed.canInstallHermes)

        let command = install.folder.appendingPathComponent("already-hermes")
        try Data("#!/bin/sh\nexit 3\n".utf8).write(to: command)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        let installed = roster(store: store, install: install, command: command)
        #expect(!installed.canInstallHermes)
    }

    @Test func installRunsStartsHermesAndConnectsToThisMac() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "tickets")
        let install = try pretendInstaller(origin: "http://\(pretend.address)", delay: 0.2)
        defer { install.remove() }
        let (store, cleanUp) = store()
        defer { cleanUp() }
        let roster = roster(store: store, install: install)
        #expect(roster.phase == .needsSetup)
        #expect(roster.canInstallHermes)

        var stages: [String] = []
        let installing = Task { await roster.installHermes() }
        let firstDeadline = Date.now.addingTimeInterval(3)
        while roster.installState == .idle, stages.isEmpty, Date.now < firstDeadline {
            try await Task.sleep(for: .milliseconds(5))
            if case .running(let title, _, _, _) = roster.installState { stages.append(title) }
        }
        let runningDeadline = Date.now.addingTimeInterval(8)
        while roster.installState != .idle, Date.now < runningDeadline {
            if case .running(let title, _, _, _) = roster.installState, stages.last != title { stages.append(title) }
            try await Task.sleep(for: .milliseconds(5))
        }
        await installing.value

        for title in [
            "System prerequisites",
            "Download Hermes Agent",
            "Create Python environment",
            "Install Python dependencies",
            "Prepare config and skills",
            "Install command and app",
            "Finish install",
            "Starting Hermes",
        ] {
            #expect(stages.contains(title), "missing \(title); saw \(stages)")
        }
        #expect(roster.phase == .loaded)
        #expect(roster.gatewayAddress == "This Mac")
        #expect(!roster.bots.isEmpty)
        #expect(store.read() == .thisMac)
    }


    @Test func cancellingAnInstallLeavesASavedRemoteGatewaySaved() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "tickets")
        let install = try pretendInstaller(origin: "http://\(pretend.address)")
        defer { install.remove() }
        let (store, cleanUp) = store()
        defer { cleanUp() }
        let saved = SavedGateway(address: "http://saved.example:9119", token: "saved-token")
        try store.save(saved)
        let roster = roster(store: store, install: install)
        roster.beforeSavingThisMac = { roster.cancelInstall() }

        await roster.installHermes()

        #expect(store.read() == .gateway(saved))
        #expect(roster.gatewayAddress != "This Mac")
        #expect(roster.phase != .loaded || roster.bots.isEmpty)
    }

    @Test func installProgressCannotBeWrittenAfterItCloses() {
        let progress = RosterModel.InstallProgress()
        let number = progress.take(HermesInstaller.Progress(title: "One", index: 0, count: 1, detail: nil))
        progress.close()
        #expect(!progress.apply(number))
    }

    @Test func aFailingStageIsKeptAndTryingAgainCanSucceed() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "tickets")
        let install = try pretendInstaller(origin: "http://\(pretend.address)")
        defer { install.remove() }
        let (store, cleanUp) = store()
        defer { cleanUp() }
        let roster = roster(store: store, install: install)
        try Data("python-deps".utf8).write(to: install.control)

        await roster.installHermes()
        guard case .failed(let stage, let reason, let lastLine) = roster.installState else {
            Issue.record("install was not failed: \(roster.installState)")
            return
        }
        #expect(stage == "Install Python dependencies")
        #expect(reason == "Could not install Python dependencies: connection reset")
        #expect(lastLine == "error: Failed to download wheel for pydantic-core (connection reset)")
        #expect(roster.phase == .needsSetup)
        #expect(roster.bots.isEmpty)

        try FileManager.default.removeItem(at: install.control)
        await roster.installHermes()
        #expect(roster.installState == .idle)
        #expect(roster.phase == .loaded)
        #expect(roster.gatewayAddress == "This Mac")
    }

    @Test func cancellingAnInstallReturnsToIdleWithoutConnectingOrAProcess() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "tickets")
        let install = try pretendInstaller(origin: "http://\(pretend.address)", delay: 5)
        defer { install.remove() }
        let (store, cleanUp) = store()
        defer { cleanUp() }
        let roster = roster(store: store, install: install)
        let installing = Task { await roster.installHermes() }
        var pid: Int32?
        for _ in 0..<100 {
            if let text = try? String(contentsOf: install.pidFile, encoding: .utf8) {
                pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
                if pid != nil { break }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(pid != nil)
        roster.cancelInstall()
        await installing.value
        #expect(roster.installState == .idle)
        #expect(roster.phase == .needsSetup)
        #expect(roster.bots.isEmpty)
        #expect(pid.map { kill($0, 0) != 0 } == true)
    }


    @Test func aSecondInstallWhileOneRunsStartsNothing() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "tickets")
        let install = try pretendInstaller(origin: "http://\(pretend.address)", delay: 0.4)
        defer { install.remove() }
        let (store, cleanUp) = store()
        defer { cleanUp() }
        let roster = roster(store: store, install: install)
        let first = Task { await roster.installHermes() }
        let deadline = Date.now.addingTimeInterval(2)
        while roster.installState == .idle, Date.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .running = roster.installState else {
            Issue.record("first install never started")
            return
        }
        let started = ContinuousClock.now
        await roster.installHermes()
        #expect(ContinuousClock.now - started < .milliseconds(200))
        await first.value
        #expect(roster.phase == .loaded)
    }

    @Test func cancellingWhileHermesStartsNeverConnects() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "tickets")
        let install = try pretendInstaller(origin: "http://\(pretend.address)", ensureDelay: 30)
        defer { install.remove() }
        let (store, cleanUp) = store()
        defer { cleanUp() }
        let roster = roster(store: store, install: install)
        let installing = Task { await roster.installHermes() }
        let deadline = Date.now.addingTimeInterval(3)
        var starting = false
        while !starting, Date.now < deadline {
            if case .running(let title, _, _, _) = roster.installState, title == "Starting Hermes" { starting = true }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(starting)
        var pid: Int32?
        for _ in 0..<100 {
            if let text = try? String(contentsOf: install.ensurePidFile, encoding: .utf8) {
                pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
                if pid != nil { break }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(pid != nil)
        #expect(store.read() == .nothing)
        roster.cancelInstall()
        #expect(roster.installState == .idle)
        await installing.value
        #expect(roster.installState == .idle)
        #expect(roster.phase == .needsSetup)
        #expect(roster.bots.isEmpty)
        #expect(store.read() == .nothing)
        #expect(pid.map { kill($0, 0) != 0 } == true)
    }

    @Test func anEnsureFailureStillConnectsWhenTicketsWork() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "tickets")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ensure-fails-hermes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let command = folder.appendingPathComponent("hermes")
        let script = "#!/bin/sh\nexec /usr/bin/env python3 '\(tool("fake-hermes.py").path)' 'ensure-fails:http://\(pretend.address)' \"$@\"\n"
        try Data(script.utf8).write(to: command)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        let (store, cleanUp) = store()
        defer { cleanUp() }
        let roster = RosterModel(store: store, readsEnvironment: false, hermesCommand: command)
        #expect(await roster.connectToThisMac() == nil)
        #expect(roster.phase == .loaded)
        #expect(roster.gatewayAddress == "This Mac")
    }

    @Test func installIntoAFreshGatewayEndsAtTheProviderStep() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "tickets-fresh-install")
        let install = try pretendInstaller(origin: "http://\(pretend.address)")
        defer { install.remove() }
        let (store, cleanUp) = store()
        defer { cleanUp() }
        let roster = roster(store: store, install: install)
        await roster.installHermes()
        #expect(roster.installState == .idle)
        #expect(roster.phase == .loaded)
        #expect(roster.needsProvider)
    }

    @Test func installedButNotRunningIsOfferedAndConnectingStartsIt() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "tickets")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("installed-hermes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let started = folder.appendingPathComponent("started")
        let command = folder.appendingPathComponent("hermes")
        let script = """
        #!/bin/sh
        if [ "$1" = gateway ] && [ "$2" = ensure ]; then
          touch '\(started.path)'
          echo '{"ok":true}'
          exit 0
        fi
        if [ -f '\(started.path)' ]; then
          exec /usr/bin/env python3 '\(tool("fake-hermes.py").path)' 'http://\(pretend.address)' "$@"
        fi
        exec /usr/bin/env python3 '\(tool("fake-hermes.py").path)' none "$@"
        """
        try Data((script + "\n").utf8).write(to: command)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        let (store, cleanUp) = store()
        defer { cleanUp() }
        let roster = RosterModel(store: store, readsEnvironment: false, hermesCommand: command)
        await roster.settleThisMac()
        #expect(!roster.thisMacIsRunning)
        #expect(roster.setupOffers.first?.label == "This Mac")
        #expect(roster.setupOffers.first?.detail == "Hermes is installed here")

        #expect(await roster.connectToThisMac() == nil)
        #expect(FileManager.default.fileExists(atPath: started.path))
        #expect(roster.phase == .loaded)
        #expect(roster.gatewayAddress == "This Mac")
    }

    @Test func theInstallRowIsLastAndOnlyWithSavedConnections() async throws {
        let pretend = try await SendingTests.Pretend(whenBusy: "tickets")
        let install = try pretendInstaller(origin: "http://\(pretend.address)")
        defer { install.remove() }
        let (store, cleanUp) = store()
        defer { cleanUp() }
        let file = try savedConnectionsFile()
        defer { try? FileManager.default.removeItem(at: file) }

        let withSaved = RosterModel(
            store: store,
            readsEnvironment: false,
            hermesConnections: file,
            findHermes: { nil },
            installerScript: install.installer
        )
        #expect(withSaved.setupOffers.map(\.label) == ["Home NAS", "Install Hermes"])
        #expect(withSaved.setupOffers.last?.detail == "On this Mac")

        let noSaved = RosterModel(
            store: store,
            readsEnvironment: false,
            findHermes: { nil },
            installerScript: install.installer
        )
        #expect(noSaved.setupOffers.isEmpty)
    }
}
