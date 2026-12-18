import Foundation
import HermesKit
import Testing
@testable import HermesBotCore

@MainActor private final class FakeMacHub {
    var enabled = true
    var hosts: [String: (name: String, fullAccess: Bool)] = [:]
    var queued: [String: [[String: JSONValue]]] = [:]
    var replies: [String: (answer: String, unshared: Bool)] = [:]
    var offlineCalls: [String] = []
    var cancelledCalls: Set<String> = []

    func transport(scope: String = "fixture") -> MacHostTransport {
        MacHostTransport(scope: scope) { [self] params in
            guard enabled else { throw MacHostTransport.Unavailable() }
            switch params["action"]?.stringValue {
            case "status":
                let list: [JSONValue] = hosts.map { id, info in
                    .object([
                        "id": .string("opaque-\(id.prefix(8))"),
                        "name": .string(info.name),
                        "full_access": .bool(info.fullAccess),
                    ])
                }
                return .object(["ok": .bool(true), "macs": .array(list)])
            case "heartbeat":
                let call = params["call"]?.stringValue ?? ""
                return .object(["ok": .bool(true), "cancelled": .bool(cancelledCalls.contains(call))])
            case "poll":
                guard let id = params["host_id"]?.stringValue,
                      let name = params["name"]?.stringValue,
                      let full = params["full_access"]?.boolValue else {
                    throw MacHostTransport.Unavailable()
                }
                hosts[id] = (name, full)
                if var list = queued[id], !list.isEmpty {
                    let next = list.removeFirst()
                    queued[id] = list
                    return .object(["ok": .bool(true), "request": .object(next)])
                }
                return .object(["ok": .bool(true)])
            case "reply":
                guard let call = params["call"]?.stringValue,
                      let answer = params["answer"]?.stringValue else {
                    throw MacHostTransport.Unavailable()
                }
                replies[call] = (answer, params["unshared"]?.boolValue ?? false)
                return .object(["ok": .bool(true)])
            case "offline":
                if let id = params["host_id"]?.stringValue {
                    hosts.removeValue(forKey: id)
                    offlineCalls.append(id)
                }
                return .object(["ok": .bool(true)])
            default:
                throw MacHostTransport.Unavailable()
            }
        }
    }
}

@MainActor struct MacRelayTests {
    @Test func structuredToolRequestsAndFullAccessBoundaries() throws {
        let req = MacToolRequest(
            source: "calendar",
            query: "",
            start: "2026-12-14T00:00:00-06:00",
            end: "2026-12-21T00:00:00-06:00",
            limit: 100,
            filter: "Work",
            action: "list",
            call: UUID()
        )
        let lookup = try #require(MacLookup(request: req, bot: "default"))
        #expect(lookup.source == .calendar && lookup.words.isEmpty && !lookup.requiresFullAccess)
        #expect(lookup.start == "2026-12-14T00:00:00-06:00" && lookup.limit == 100 && lookup.filter == "Work")

        let writeReq = MacToolRequest(source: "reminders", action: "create", payload: .object(["title": .string("Milk")]), call: UUID())
        let writeLookup = try #require(MacLookup(request: writeReq, bot: "default"))
        #expect(writeLookup.source == .reminders && writeLookup.requiresFullAccess)

        let statusLookup = try #require(MacLookup(request: MacToolRequest(source: "status", call: UUID()), bot: "default"))
        #expect(statusLookup.isStatus && !statusLookup.requiresFullAccess)

        let directPath = try #require(MacLookup(
            request: MacToolRequest(source: "files", filter: "~/.ssh/id_ed25519", call: UUID()),
            bot: "default"
        ))
        #expect(directPath.requiresFullAccess)

        let command = try #require(MacLookup(tool: "command", query: "pwd", call: UUID(), bot: "default"))
        #expect(command.requiresFullAccess)

        // Large outputs trim cleanly under 65,536 UTF-8 bytes without splitting multibyte scalars.
        let huge = String(repeating: "é", count: 40_000) // 80,000 UTF-8 bytes
        let fitted = MacHostTransport.fitAnswer(huge)
        #expect(fitted.utf8.count <= MacHostTransport.maxAnswerBytes)
        #expect(fitted.hasSuffix("\n[Output shortened]"))
    }

    #if os(macOS)
    @Test func directMacHostPollReplyAndOffline() async throws {
        let hub = FakeMacHub()
        let mac = MacLink(transport: hub.transport()) { _, _ in }
        let phone = MacLink(transport: hub.transport()) { _, _ in }

        // Remote access defaults to ON, full access defaults to OFF.
        #expect(mac.remoteAccess && !mac.fullAccess)

        let listener = Task {
            await mac.listen(name: "Studio Mac", unlocked: { true }) { query in
                if let cmd = query.command { return .toolOutput("ran: \(cmd)") }
                return .toolOutput("found: \(query.words)")
            }
        }
        defer { listener.cancel() }

        // Wait for initial poll to register this Mac.
        let deadline = ContinuousClock.now + .seconds(3)
        while hub.hosts[mac.hostID] == nil && .now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        await phone.refreshStatus()
        #expect(phone.available && phone.hasOnlineMac)
        #expect(phone.onlineMacs.first?.name == "Studio Mac")
        #expect(phone.onlineMacs.first?.fullAccess == false)

        // Safe read succeeds with Full access off.
        let readCall = UUID()
        hub.queued[mac.hostID, default: []].append([
            "profile": .string("default"),
            "call": .string(readCall.uuidString.uppercased()),
            "source": .string("messages"),
            "query": .string("dinner"),
        ])
        while hub.replies[readCall.uuidString.uppercased()] == nil && .now < ContinuousClock.now + .seconds(3) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(hub.replies[readCall.uuidString.uppercased()]?.answer == "found: dinner")
        #expect(hub.replies[readCall.uuidString.uppercased()]?.unshared == false)

        // Command is refused as unshared while Full access is off.
        let deniedCall = UUID()
        hub.queued[mac.hostID, default: []].append([
            "profile": .string("default"),
            "call": .string(deniedCall.uuidString.uppercased()),
            "source": .string("command"),
            "query": .string("pwd"),
        ])
        while hub.replies[deniedCall.uuidString.uppercased()] == nil && .now < ContinuousClock.now + .seconds(3) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(hub.replies[deniedCall.uuidString.uppercased()]?.unshared == true)

        // Turning on Full access allows commands cleanly.
        mac.setFullAccess(true)
        let allowedCall = UUID()
        hub.queued[mac.hostID, default: []].append([
            "profile": .string("default"),
            "call": .string(allowedCall.uuidString.uppercased()),
            "source": .string("command"),
            "query": .string("pwd"),
        ])
        while hub.replies[allowedCall.uuidString.uppercased()] == nil && .now < ContinuousClock.now + .seconds(3) {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(hub.replies[allowedCall.uuidString.uppercased()]?.answer == "ran: pwd")
        #expect(hub.replies[allowedCall.uuidString.uppercased()]?.unshared == false)

        // Turning off remote access announces offline cleanly.
        mac.setRemoteAccess(false)
        let offDeadline = ContinuousClock.now + .seconds(3)
        while hub.hosts[mac.hostID] != nil && .now < offDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(hub.hosts[mac.hostID] == nil)
        #expect(hub.offlineCalls.contains(mac.hostID))
    }

    @Test func sleepPauseAndWakeResumesListeningWithoutReconnecting() async throws {
        let hub = FakeMacHub()
        let mac = MacLink(transport: hub.transport()) { _, _ in }
        var awake = true
        let listener = Task {
            await mac.listen(name: "Air", unlocked: { awake }) { query in
                .toolOutput("ok: \(query.words)")
            }
        }
        defer { listener.cancel() }

        let deadline = ContinuousClock.now + .seconds(3)
        while hub.hosts[mac.hostID] == nil && .now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(hub.hosts[mac.hostID] != nil)

        // Simulate Mac sleep: awake = false + pause().
        awake = false
        mac.pause()
        let sleepDeadline = ContinuousClock.now + .seconds(3)
        while hub.hosts[mac.hostID] != nil && .now < sleepDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(hub.hosts[mac.hostID] == nil)

        // Simulate Mac wake without replacing GatewayClient: listener resumes polling automatically.
        awake = true
        let wakeDeadline = ContinuousClock.now + .seconds(3)
        while hub.hosts[mac.hostID] == nil && .now < wakeDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(hub.hosts[mac.hostID] != nil)

        let callID = UUID()
        hub.queued[mac.hostID, default: []].append([
            "profile": .string("default"),
            "call": .string(callID.uuidString.uppercased()),
            "source": .string("notes"),
            "query": .string("after-wake"),
        ])
        let replyDeadline = ContinuousClock.now + .seconds(3)
        while hub.replies[callID.uuidString.uppercased()] == nil && .now < replyDeadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(hub.replies[callID.uuidString.uppercased()]?.answer == "ok: after-wake")
    }

    @Test func keychainReadAndWriteFailuresFailClosedAndStayRevokedAfterRecovery() {
        let hub = FakeMacHub()
        var removedScopes: [String] = []
        var revokedScopes: Set<String> = []
        var failWrite = false
        var failRead = true
        let mac = MacLink(
            transport: hub.transport(),
            remoteAccess: false,
            load: { _ in
                if failRead { throw MacHostTransport.Unavailable() }
                return nil
            },
            remove: { removedScopes.append($0) },
            isRevoked: { revokedScopes.contains($0) },
            setRevoked: { revoked, scope in
                if revoked { revokedScopes.insert(scope) } else { revokedScopes.remove(scope) }
            },
            persist: { _, _ in if failWrite { throw MacHostTransport.Unavailable() } }
        )
        // Unreadable Keychain must fail closed (remoteAccess stays false).
        mac.loadSavedState(for: "fixture")
        #expect(mac.storageFailed && !mac.remoteAccess && !mac.fullAccess)

        // Enabling succeeds when write works, then revoking with a write failure fails closed and marks revoked.
        mac.setRemoteAccess(true)
        mac.setFullAccess(true)
        #expect(mac.remoteAccess && mac.fullAccess && !mac.storageFailed)

        failWrite = true
        mac.setRemoteAccess(false)
        #expect(mac.storageFailed && !mac.fullAccess && !mac.remoteAccess)
        #expect(removedScopes == ["fixture"])
        #expect(revokedScopes.contains("fixture"))

        // Even after Keychain recovers and returns nil (missing record), the revocation marker
        // prevents silently re-enabling remote access on reconnect/relaunch.
        failRead = false
        failWrite = false
        mac.loadSavedState(for: "fixture")
        #expect(!mac.storageFailed && !mac.remoteAccess && !mac.fullAccess)

        // Independent preferences: Full access ON with remote access OFF survives reload cleanly.
        var stored: Data?
        let independent = MacLink(
            transport: hub.transport(),
            remoteAccess: false,
            load: { _ in stored },
            remove: { _ in stored = nil },
            isRevoked: { revokedScopes.contains($0) },
            setRevoked: { revoked, scope in
                if revoked { revokedScopes.insert(scope) } else { revokedScopes.remove(scope) }
            },
            persist: { data, _ in stored = data }
        )
        independent.setFullAccess(true)
        #expect(!independent.remoteAccess && independent.fullAccess)
        independent.loadSavedState(for: "fixture")
        #expect(!independent.remoteAccess && independent.fullAccess)
    }

    @Test func revokingRemoteAccessMidFlightCancelsAndRefusesResult() async throws {
        let hub = FakeMacHub()
        let mac = MacLink(transport: hub.transport()) { _, _ in }
        var started = false
        let listener = Task {
            await mac.listen(name: "Air", unlocked: { true }, heartbeatInterval: .milliseconds(40)) { _ in
                started = true
                try? await Task.sleep(for: .milliseconds(400))
                return .toolOutput("sensitive data")
            }
        }
        defer { listener.cancel() }

        let callID = UUID()
        let callStr = callID.uuidString.uppercased()
        hub.queued[mac.hostID, default: []].append([
            "profile": .string("default"),
            "call": .string(callStr),
            "source": .string("messages"),
            "query": .string("secret"),
        ])
        let startDeadline = ContinuousClock.now + .seconds(3)
        while !started && .now < startDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(started)
        mac.setRemoteAccess(false)

        let replyDeadline = ContinuousClock.now + .seconds(3)
        while hub.replies[callStr] == nil && .now < replyDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(hub.replies[callStr]?.unshared == true)
        #expect(hub.replies[callStr]?.answer == "")
    }

    @Test func heartbeatCancellationStopsRunningWork() async throws {
        let hub = FakeMacHub()
        let mac = MacLink(transport: hub.transport()) { _, _ in }
        mac.setFullAccess(true)
        var cancelledObserved = false
        let listener = Task {
            await mac.listen(name: "Air", unlocked: { true }, heartbeatInterval: .milliseconds(50)) { _ in
                do {
                    try await Task.sleep(for: .seconds(5))
                    return .toolOutput("finished")
                } catch {
                    cancelledObserved = true
                    return .unreadable
                }
            }
        }
        defer { listener.cancel() }

        let callID = UUID()
        let callStr = callID.uuidString.uppercased()
        hub.cancelledCalls.insert(callStr)
        hub.queued[mac.hostID, default: []].append([
            "profile": .string("default"),
            "call": .string(callStr),
            "source": .string("command"),
            "query": .string("sleep 30"),
        ])
        let deadline = ContinuousClock.now + .seconds(3)
        while hub.replies[callStr] == nil && .now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(cancelledObserved)
        #expect(hub.replies[callStr]?.answer == "The command did not finish on your Mac.")
    }
    #endif

    @Test func unavailableGatewayMarksLinkUnavailable() async throws {
        let hub = FakeMacHub()
        hub.enabled = false
        let link = MacLink(transport: hub.transport()) { _, _ in }
        await link.refreshStatus()
        #expect(!link.available && !link.hasOnlineMac)
    }
}
