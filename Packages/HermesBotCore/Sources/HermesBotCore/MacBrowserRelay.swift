import Foundation
import HermesKit

/// Snapshot of the Mac's locally available Chromium host advertised to `plugin.hermie-device.mac_browser`.
public struct MacBrowserDescriptor: Equatable, Sendable {
    public let browserName: String
    public let running: Bool
    public let available: Bool
    /// Map of live profile slot -> opaque per-process instance UUID so the server retires routes
    /// whenever an individual slot's Chromium process crashes or is reaped.
    public let slots: [String: String]

    public init(browserName: String, running: Bool, available: Bool? = nil, slots: [String: String] = [:]) {
        self.browserName = browserName
        self.running = running
        self.available = available ?? !browserName.isEmpty
        self.slots = slots
    }
}

/// Outcome of launching or verifying the local Mac Chromium process.
public struct MacBrowserReadyResult: Equatable, Sendable {
    public let ok: Bool
    public let browserName: String
    public let mode: MacBrowserProfile
    public let error: String
    public let slotInstanceID: String

    public init(
        ok: Bool,
        browserName: String,
        mode: MacBrowserProfile,
        error: String = "",
        slotInstanceID: String = ""
    ) {
        self.ok = ok
        self.browserName = browserName
        self.mode = mode
        self.error = error
        self.slotInstanceID = slotInstanceID
    }
}

/// Platform backend implemented by the Mac app (`MacBrowserHost`) and mocked in Core unit tests.
public protocol MacBrowserBackend: Sendable {
    func currentDescriptor(for mode: MacBrowserProfile) async -> MacBrowserDescriptor
    func ensureBrowser(mode: MacBrowserProfile, profileKey: String) async -> MacBrowserReadyResult
    /// Stops running Chromium instance(s) and, when `deleteRealProfileSnapshot` is true, deletes
    /// the real-profile snapshot copy (returning an error description if deletion fails).
    func stopBrowser(deleteRealProfileSnapshot: Bool) async -> String?
    /// Stops only `.realProfile` Chromium instance(s) and deletes any real-profile snapshot copy
    /// without disturbing surviving `.dedicated` instances (e.g. across transport reconnects).
    func stopRealProfileOnlyAndDeleteSnapshot() async -> String?
    func openWebSocket(
        connID: String,
        kind: String,
        targetID: String,
        mode: MacBrowserProfile,
        profileKey: String,
        slotInstanceID: String,
        onMessage: @escaping @Sendable (String) -> Void,
        onClose: @escaping @Sendable (String) -> Void
    ) async -> (ok: Bool, error: String)
    /// Forwards `text` to an active local DevTools socket. Returns `false` if `connID` is unknown
    /// or closed so the relay can promptly notify the server with `ws_closed`.
    @discardableResult
    func sendWebSocket(connID: String, text: String) async -> Bool
    func closeWebSocket(connID: String) async
    func closeAllWebSockets() async
}

/// Dedicated authenticated sibling WebSocket strictly for blocking `pull` RPCs so pinned Hermes's
/// serial per-socket RPC dispatcher never stalls Mac chat, Settings, CDP `push`, or `offline`.
private actor SiblingPullSocket {
    private let parent: GatewayClient
    private var sibling: GatewayClient?

    init(parent: GatewayClient) {
        self.parent = parent
    }

    func request(_ method: String, _ params: JSONValue, timeout: Duration) async throws -> JSONValue {
        if let existing = sibling, await existing.isConnected {
            do {
                return try await existing.request(method, params, timeout: timeout)
            } catch {
                await existing.disconnect()
                sibling = nil
                throw error
            }
        }
        let fresh = await parent.makeSiblingClient()
        await fresh.connect()
        guard await fresh.isConnected, await fresh.sessionAuthorityOnceGreeted() else {
            await fresh.disconnect()
            throw MacBrowserTransport.Unavailable()
        }
        sibling = fresh
        do {
            return try await fresh.request(method, params, timeout: timeout)
        } catch {
            await fresh.disconnect()
            sibling = nil
            throw error
        }
    }

    func disconnect() async {
        let old = sibling
        sibling = nil
        await old?.disconnect()
    }
}

/// Authenticated RPC transport to `plugin.hermie-device.mac_browser` on the gateway's `default` profile.
public struct MacBrowserTransport: Sendable {
    public struct Unavailable: Error, Sendable {
        public init() {}
    }

    public typealias Call = @Sendable (_ params: [String: JSONValue], _ timeout: Duration) async throws -> JSONValue

    public let scope: String
    public let call: Call
    public let pullCall: Call?
    public let closePull: (@Sendable () async -> Void)?

    public init(
        scope: String,
        call: @escaping Call,
        pullCall: Call? = nil,
        closePull: (@Sendable () async -> Void)? = nil
    ) {
        self.scope = scope
        self.call = call
        self.pullCall = pullCall
        self.closePull = closePull
    }

    @MainActor
    public static func gateway(_ roster: RosterModel) async -> Self? {
        guard roster.phase == .loaded, let client = roster.webClient else { return nil }
        guard await client.sessionAuthorityOnceGreeted(), await client.installIsKnown,
              roster.phase == .loaded, roster.webClient === client,
              let key = await client.macAccessKey() else { return nil }
        let load = roster.loadCount
        let checkRoster: @MainActor @Sendable () -> Bool = { [weak roster] in
            roster?.loadCount == load && roster?.phase == .loaded && roster?.webClient === client
        }
        let pullSocket = SiblingPullSocket(parent: client)

        @Sendable func verify() async throws {
            let stillLive = await checkRoster()
            guard stillLive, !Task.isCancelled,
                  await client.usesSessionAuthority, await client.macAccessKey() == key else {
                throw Unavailable()
            }
        }

        return Self(
            scope: key,
            call: { params, timeout in
                try await verify()
                var full = params
                full["profile"] = .string("default")
                let result = try await client.request("plugin.hermie-device.mac_browser", .object(full), timeout: timeout)
                try await verify()
                guard result["ok"] == .bool(true) else { throw Unavailable() }
                return result
            },
            pullCall: { params, timeout in
                try await verify()
                var full = params
                full["profile"] = .string("default")
                let result = try await pullSocket.request("plugin.hermie-device.mac_browser", .object(full), timeout: timeout)
                try await verify()
                guard result["ok"] == .bool(true) else { throw Unavailable() }
                return result
            },
            closePull: {
                await pullSocket.disconnect()
            }
        )
    }

    public struct PullResponse: Sendable {
        public let enabled: Bool
        public let events: [[String: JSONValue]]
    }

    public func pull(
        hostID: String,
        name: String,
        mode: String,
        browserName: String,
        running: Bool,
        available: Bool = true,
        slots: [String: String]? = nil,
        waitMs: Int = 8_000
    ) async throws -> PullResponse {
        var params: [String: JSONValue] = [
            "action": .string("pull"),
            "host_id": .string(hostID),
            "name": .string(name),
            "mode": .string(mode),
            "browser_name": .string(browserName),
            "running": .bool(running),
            "available": .bool(available),
            "wait_ms": .number(Double(waitMs)),
        ]
        if let slots {
            var encodedSlots: [String: JSONValue] = [:]
            for (k, v) in slots {
                encodedSlots[k] = .string(v)
            }
            params["slots"] = .object(encodedSlots)
        }
        let invoke = pullCall ?? call
        let result = try await invoke(params, .seconds(max(12, waitMs / 1000 + 8)))
        let enabled = result["enabled"] == .bool(true)
        var events: [[String: JSONValue]] = []
        if case .array(let items)? = result["events"] {
            for item in items {
                if case .object(let obj) = item {
                    events.append(obj)
                }
            }
        }
        return PullResponse(enabled: enabled, events: events)
    }

    public func disconnectPull() async {
        await closePull?()
    }

    public func push(hostID: String, events: [[String: JSONValue]]) async throws {
        guard !events.isEmpty else { return }
        let result = try await call([
            "action": .string("push"),
            "host_id": .string(hostID),
            "events": .array(events.map { .object($0) }),
        ], .seconds(15))
        guard result["ok"] == .bool(true) else { throw Unavailable() }
    }

    public func offline(hostID: String, browserStopped: Bool = false) async throws {
        var params: [String: JSONValue] = [
            "action": .string("offline"),
            "host_id": .string(hostID),
        ]
        if browserStopped {
            params["browser_stopped"] = .bool(true)
        }
        _ = try await call(params, .seconds(5))
    }
}

/// Strictly ordered FIFO uplink queue backed by an `AsyncStream` so synchronous WebSocket
/// reader callbacks never reorder messages or `ws_closed` notifications across unstructured tasks.
public final class MacBrowserUplinkQueue: Sendable {
    public static let chunkSizeBytes = 512 * 1024
    static let maxBatchEvents = 32
    static let maxBatchBytes = 768 * 1024

    private enum Item: Sendable {
        case raw([String: JSONValue])
        case message(connID: String, text: String)
    }

    private final class ClosedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isClosed: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        func markClosed() {
            lock.lock()
            value = true
            lock.unlock()
        }
    }

    private let continuation: AsyncStream<Item>.Continuation
    private let drainTask: Task<Void, Never>
    private let closedFlag = ClosedFlag()

    public var isClosed: Bool { closedFlag.isClosed }

    public init(
        transport: MacBrowserTransport,
        hostID: String,
        onFatalFailure: @escaping @Sendable () -> Void = {}
    ) {
        let (stream, cont) = AsyncStream.makeStream(of: Item.self)
        let flag = self.closedFlag
        self.continuation = cont
        self.drainTask = Task {
            await Self.runDrain(stream: stream, transport: transport, hostID: hostID) {
                flag.markClosed()
                cont.finish()
                onFatalFailure()
            }
        }
    }

    public func enqueue(_ event: [String: JSONValue]) {
        continuation.yield(.raw(event))
    }

    public func enqueueMessage(connID: String, text: String) {
        continuation.yield(.message(connID: connID, text: text))
    }

    public func close() {
        closedFlag.markClosed()
        continuation.finish()
        drainTask.cancel()
    }

    private static func expand(_ item: Item) -> [[String: JSONValue]] {
        switch item {
        case .raw(let event):
            return [event]
        case .message(let connID, let text):
            let chunks = splitUTF8(text, maxBytes: chunkSizeBytes)
            if chunks.count == 1 {
                return [[
                    "type": .string("ws_msg"),
                    "conn_id": .string(connID),
                    "data": .string(chunks[0]),
                ]]
            }
            return chunks.enumerated().map { index, chunk in
                [
                    "type": .string("ws_chunk"),
                    "conn_id": .string(connID),
                    "data": .string(chunk),
                    "more": .bool(index < chunks.count - 1),
                ]
            }
        }
    }

    private static func runDrain(
        stream: AsyncStream<Item>,
        transport: MacBrowserTransport,
        hostID: String,
        onFatalFailure: @escaping @Sendable () -> Void
    ) async {
        for await item in stream {
            if Task.isCancelled { return }
            let expanded = expand(item)
            var index = 0
            while index < expanded.count {
                if Task.isCancelled { return }
                var batch: [[String: JSONValue]] = []
                var batchBytes = 0
                while index < expanded.count, batch.count < maxBatchEvents {
                    let next = expanded[index]
                    let size = estimatedBytes(next)
                    if !batch.isEmpty && batchBytes + size > maxBatchBytes {
                        break
                    }
                    batch.append(next)
                    batchBytes += size
                    index += 1
                }
                do {
                    try await transport.push(hostID: hostID, events: batch)
                } catch {
                    // Push failure means CDP replies/events were lost; fail closed so server unblocks immediately.
                    onFatalFailure()
                    return
                }
            }
        }
    }

    private static func estimatedBytes(_ event: [String: JSONValue]) -> Int {
        var total = 64
        for value in event.values {
            if case .string(let s) = value { total += s.utf8.count }
        }
        return total
    }

    /// Split a Swift string into valid UTF-8 chunks each <= `maxBytes` bytes.
    public static func splitUTF8(_ text: String, maxBytes: Int = chunkSizeBytes) -> [String] {
        let utf8 = Array(text.utf8)
        guard utf8.count > maxBytes else { return [text] }
        var out: [String] = []
        var pos = 0
        let total = utf8.count
        while pos < total {
            var end = min(total, pos + maxBytes)
            while end > pos && end < total && (utf8[end] & 0xC0) == 0x80 {
                end -= 1
            }
            if end == pos {
                end = min(total, pos + maxBytes)
            }
            let slice = Data(utf8[pos..<end])
            out.append(String(decoding: slice, as: UTF8.self))
            pos = end
        }
        return out
    }
}

/// Long-polling relay that bridges a remote Hermes gateway's `mac_browser` RPC to a local Mac Chromium backend.
@MainActor
public final class MacBrowserRelay {
    private static let maxReassembledBytes = 32 * 1024 * 1024

    private var chunkBuffers: [String: (parts: [String], bytes: Int)] = [:]
    private var activeRunID: UUID?
    private var activePullTask: Task<MacBrowserTransport.PullResponse, Error>?
    private var activeUplink: MacBrowserUplinkQueue?
    private var activeTransport: MacBrowserTransport?
    private var activeHostID: String?
    private var activeBackend: (any MacBrowserBackend)?
    private var lastServedProfile: MacBrowserProfile?
    private var pendingStopTask: Task<Void, Never>?
    private var stopSequence = 0

    public init() {}

    /// Sanitize a macOS host name so it always satisfies the server's label constraints (<= 120 UTF-8
    /// bytes, no control/format/line-separator characters such as ZWJ).
    public nonisolated static func sanitizeHostName(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate:
                return false
            default:
                return true
            }
        }
        let trimmed = String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Mac" }
        if trimmed.utf8.count <= 120 { return trimmed }
        var out = ""
        var bytes = 0
        for scalar in trimmed.unicodeScalars {
            let len = String(scalar).utf8.count
            if bytes + len > 120 { break }
            out.unicodeScalars.append(scalar)
            bytes += len
        }
        let final = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return final.isEmpty ? "Mac" : final
    }

    /// Immediately cancels any in-flight long poll, sends `offline` on the unblocked main socket,
    /// closes active tunnel sockets, and optionally stops Chromium (deleting any real-profile snapshot).
    public func interrupt(stopBrowser: Bool = true, deleteRealProfileSnapshot: Bool = false) {
        activePullTask?.cancel()
        activePullTask = nil
        chunkBuffers.removeAll()
        let interruptedRunID = activeRunID
        let uplink = activeUplink
        activeUplink = nil
        let transport = activeTransport
        let hostID = activeHostID
        let backend = activeBackend
        uplink?.close()

        // Run local destructive browser teardown immediately in a tracked task (never blocked
        // behind a potentially hung 5-second network `offline` RPC) so replacement runs can
        // await completion before serving and a stale interrupt can never stop a newer run.
        let stopTask: Task<Void, Never>?
        if stopBrowser {
            let previousStop = pendingStopTask
            stopSequence += 1
            let myStopSeq = stopSequence
            let task = Task { @MainActor [weak self] in
                await previousStop?.value
                await backend?.closeAllWebSockets()
                _ = await backend?.stopBrowser(deleteRealProfileSnapshot: deleteRealProfileSnapshot)
                if self?.stopSequence == myStopSeq {
                    self?.pendingStopTask = nil
                }
            }
            pendingStopTask = task
            stopTask = task
        } else {
            stopTask = nil
        }

        Task { @MainActor [weak self] in
            // Send immediate offline (browserStopped: false) + disconnect sibling pull so server
            // stops routing right away, then confirm `browserStopped: true` once local teardown
            // completes — without ever touching a replacement run's backend or host.
            if let transport, let hostID {
                try? await transport.offline(hostID: hostID, browserStopped: false)
            }
            await transport?.disconnectPull()
            if let stopTask {
                await stopTask.value
                if let transport, let hostID,
                   self?.activeRunID == nil || self?.activeRunID == interruptedRunID {
                    try? await transport.offline(hostID: hostID, browserStopped: true)
                }
            } else if self?.activeRunID == nil || self?.activeRunID == interruptedRunID {
                await backend?.closeAllWebSockets()
            }
        }
    }

    /// Runs while the Mac is connected to a remote gateway, long-polling `mac_browser` whenever
    /// awake, unlocked, `remoteAccess` is on, and `browserProfile` is not `.off`.
    public func run(
        transport: MacBrowserTransport,
        hostID: String,
        hostName: String,
        waitMs: Int = 8_000,
        pollIdleDelay: Duration = .milliseconds(400),
        awake: @escaping @MainActor () -> Bool,
        unlocked: @escaping @MainActor () -> Bool = { true },
        remoteAccess: @escaping @MainActor () -> Bool,
        profile: @escaping @MainActor () -> MacBrowserProfile,
        browserRevision: @escaping @MainActor () -> Int = { 0 },
        onCleanupError: @escaping @MainActor (String?) -> Void = { _ in },
        backend: any MacBrowserBackend
    ) async {
        let myRunID = UUID()
        // Cancel any previous overlapping run's pull immediately before installing our own ownership.
        activePullTask?.cancel()
        activePullTask = nil
        activeUplink?.close()
        activeUplink = nil
        chunkBuffers.removeAll()

        activeRunID = myRunID
        activeTransport = transport
        activeHostID = hostID
        activeBackend = backend

        let cleanName = Self.sanitizeHostName(hostName)
        var announcedOffline = false
        var backoffSeconds = 1

        func isCurrentRun() -> Bool {
            activeRunID == myRunID && !Task.isCancelled
        }

        func ensureLiveUplink() -> MacBrowserUplinkQueue {
            if let existing = activeUplink, !existing.isClosed, activeRunID == myRunID {
                return existing
            }
            let queue = MacBrowserUplinkQueue(transport: transport, hostID: hostID) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.activeRunID == myRunID else { return }
                    self.activePullTask?.cancel()
                    self.activePullTask = nil
                    self.activeUplink = nil
                    self.chunkBuffers.removeAll()
                    await backend.closeAllWebSockets()
                    try? await transport.offline(hostID: hostID)
                }
            }
            if activeRunID == myRunID {
                activeUplink = queue
            }
            return queue
        }

        _ = ensureLiveUplink()

        defer {
            let wasCurrentRun = (activeRunID == myRunID)
            if wasCurrentRun {
                activePullTask?.cancel()
                activePullTask = nil
                chunkBuffers.removeAll()
                activeUplink?.close()
                activeUplink = nil
                activeTransport = nil
                activeHostID = nil
                activeBackend = nil
                activeRunID = nil
            }
            Task { @MainActor [weak self] in
                await transport.disconnectPull()
                // Re-check AFTER every suspension so a replacement run that took ownership
                // never has its shared backend sockets closed or host offlined!
                guard wasCurrentRun, let self, self.activeRunID == nil else { return }
                await backend.closeAllWebSockets()
                guard self.activeRunID == nil else { return }
                try? await transport.offline(hostID: hostID, browserStopped: false)
            }
        }

        // Wait for any in-flight destructive teardown from a prior `interrupt(stopBrowser: true)`
        // to complete locally before reconciling or serving on the shared backend.
        if let pendingStop = pendingStopTask {
            await pendingStop.value
        }
        guard isCurrentRun() else { return }

        // Always reconcile real-profile instances & snapshot cleanup at startup if consent is not
        // `.realProfile`, while preserving surviving `.dedicated` Chromium instances across
        // transport-only reconnects (LAN <-> Tailscale, brief gateway drops).
        if profile() != .realProfile {
            let cleanupErr = await backend.stopRealProfileOnlyAndDeleteSnapshot()
            if isCurrentRun() {
                onCleanupError(cleanupErr)
            }
        }

        while isCurrentRun() {
            let currentProfile = profile()
            let currentRevision = browserRevision()
            let canHost = awake() && unlocked() && remoteAccess() && currentProfile != .off
            guard canHost, let wireMode = currentProfile.wireMode else {
                let shouldDeleteSnapshot = (currentProfile != .realProfile)
                if !announcedOffline {
                    announcedOffline = true
                    chunkBuffers.removeAll()
                    activeUplink?.close()
                    activeUplink = nil
                    try? await transport.offline(hostID: hostID, browserStopped: false)
                    await transport.disconnectPull()
                    await backend.closeAllWebSockets()
                    let cleanupErr = await backend.stopBrowser(deleteRealProfileSnapshot: shouldDeleteSnapshot)
                    try? await transport.offline(hostID: hostID, browserStopped: true)
                    if isCurrentRun() {
                        onCleanupError(cleanupErr)
                    }
                } else if shouldDeleteSnapshot && lastServedProfile == .realProfile {
                    let cleanupErr = await backend.stopRealProfileOnlyAndDeleteSnapshot()
                    if isCurrentRun() {
                        onCleanupError(cleanupErr)
                    }
                }
                lastServedProfile = currentProfile == .off ? nil : lastServedProfile
                try? await Task.sleep(for: pollIdleDelay)
                continue
            }

            // Switching between dedicated and real-profile tears down the previous mode immediately.
            if let prior = lastServedProfile, prior != currentProfile {
                let deleteSnapshot = (currentProfile != .realProfile)
                chunkBuffers.removeAll()
                activeUplink?.close()
                activeUplink = nil
                try? await transport.offline(hostID: hostID, browserStopped: false)
                await backend.closeAllWebSockets()
                let cleanupErr = await backend.stopBrowser(deleteRealProfileSnapshot: deleteSnapshot)
                try? await transport.offline(hostID: hostID, browserStopped: true)
                if isCurrentRun() {
                    onCleanupError(cleanupErr)
                }
            }
            lastServedProfile = currentProfile
            announcedOffline = false

            // Always ensure a fresh live uplink queue before polling or processing events.
            _ = ensureLiveUplink()

            let descriptor = await backend.currentDescriptor(for: currentProfile)
            guard isCurrentRun() else { break }

            let pullTask = Task {
                try await transport.pull(
                    hostID: hostID,
                    name: cleanName,
                    mode: wireMode,
                    browserName: descriptor.browserName,
                    running: descriptor.running,
                    available: descriptor.available,
                    slots: descriptor.slots,
                    waitMs: waitMs
                )
            }
            activePullTask = pullTask

            do {
                let response = try await withTaskCancellationHandler {
                    try await pullTask.value
                } onCancel: {
                    pullTask.cancel()
                    Task { await transport.disconnectPull() }
                }
                if activeRunID == myRunID {
                    activePullTask = nil
                }
                guard isCurrentRun() else { break }
                backoffSeconds = 1

                // Re-verify authorization immediately after long-poll returns!
                guard awake(), unlocked(), remoteAccess(),
                      profile() == currentProfile, browserRevision() == currentRevision else {
                    continue
                }

                if !response.enabled && descriptor.running {
                    chunkBuffers.removeAll()
                    await backend.closeAllWebSockets()
                    _ = await backend.stopBrowser(deleteRealProfileSnapshot: false)
                }

                for event in response.events {
                    guard isCurrentRun(), awake(), unlocked(), remoteAccess(),
                          profile() == currentProfile, browserRevision() == currentRevision else {
                        break
                    }
                    let uplink = ensureLiveUplink()
                    await handleEvent(
                        event,
                        mode: currentProfile,
                        stillCurrentRun: { self.activeRunID == myRunID && !Task.isCancelled },
                        stillAuthorized: {
                            self.activeRunID == myRunID && !Task.isCancelled
                                && awake() && unlocked() && remoteAccess()
                                && profile() == currentProfile && browserRevision() == currentRevision
                        },
                        backend: backend,
                        uplink: uplink
                    )
                }
            } catch is CancellationError {
                if activeRunID == myRunID {
                    activePullTask = nil
                    activeUplink?.close()
                    activeUplink = nil
                }
                if !isCurrentRun() { break }
                // Cancelled intentionally by `interrupt()` (sleep/lock/policy change): loop back immediately.
                continue
            } catch {
                if activeRunID == myRunID {
                    activePullTask = nil
                    chunkBuffers.removeAll()
                    activeUplink?.close()
                    activeUplink = nil
                }
                if !isCurrentRun() { break }
                await backend.closeAllWebSockets()
                // Notify server so stale sockets aren't left dangling when only the pull socket dropped.
                try? await transport.offline(hostID: hostID)
                try? await Task.sleep(for: .seconds(backoffSeconds))
                backoffSeconds = min(15, backoffSeconds * 2)
            }
        }
    }

    private func handleEvent(
        _ event: [String: JSONValue],
        mode: MacBrowserProfile,
        stillCurrentRun: @escaping @MainActor () -> Bool,
        stillAuthorized: @escaping @MainActor () -> Bool,
        backend: any MacBrowserBackend,
        uplink: MacBrowserUplinkQueue
    ) async {
        guard let type = event["type"]?.stringValue, stillAuthorized() else { return }
        switch type {
        case "ensure_browser":
            guard let reqID = event["req_id"]?.stringValue, !reqID.isEmpty else { return }
            let profileKey = event["profile_key"]?.stringValue ?? "default"
            let result = await backend.ensureBrowser(mode: mode, profileKey: profileKey)
            // If superseded by a newer reconnect run, never touch the shared backend!
            guard stillCurrentRun() else { return }
            // Re-verify consent AFTER launching so revocation mid-launch never returns a live browser!
            guard stillAuthorized() else {
                _ = await backend.stopBrowser(deleteRealProfileSnapshot: mode == .realProfile)
                uplink.enqueue([
                    "type": .string("browser_ready"),
                    "req_id": .string(reqID),
                    "ok": .bool(false),
                    "browser_name": .string(""),
                    "mode": .string(mode.wireMode ?? "dedicated"),
                    "error": .string("Mac browser hosting was revoked."),
                ])
                return
            }
            var reply: [String: JSONValue] = [
                "type": .string("browser_ready"),
                "req_id": .string(reqID),
                "ok": .bool(result.ok),
                "browser_name": .string(result.browserName),
                "mode": .string(result.mode.wireMode ?? "dedicated"),
                "error": .string(result.error),
            ]
            if !result.slotInstanceID.isEmpty {
                reply["slot_instance_id"] = .string(result.slotInstanceID)
            }
            uplink.enqueue(reply)

        case "stop_browser":
            chunkBuffers.removeAll()
            await backend.closeAllWebSockets()
            _ = await backend.stopBrowser(deleteRealProfileSnapshot: false)

        case "open_ws":
            guard let connID = event["conn_id"]?.stringValue, !connID.isEmpty else { return }
            let kind = event["kind"]?.stringValue ?? "browser"
            let targetID = event["target_id"]?.stringValue ?? ""
            let profileKey = event["profile_key"]?.stringValue ?? "default"
            let slotInstanceID = event["slot_instance_id"]?.stringValue ?? ""
            let outcome = await backend.openWebSocket(
                connID: connID,
                kind: kind,
                targetID: targetID,
                mode: mode,
                profileKey: profileKey,
                slotInstanceID: slotInstanceID,
                onMessage: { text in
                    // Synchronous yield into AsyncStream preserves strict FIFO message order.
                    uplink.enqueueMessage(connID: connID, text: text)
                },
                onClose: { reason in
                    uplink.enqueue([
                        "type": .string("ws_closed"),
                        "conn_id": .string(connID),
                        "reason": .string(reason),
                    ])
                }
            )
            guard stillAuthorized() else {
                await backend.closeWebSocket(connID: connID)
                uplink.enqueue([
                    "type": .string("ws_opened"),
                    "conn_id": .string(connID),
                    "ok": .bool(false),
                    "error": .string("Mac browser hosting was revoked."),
                ])
                return
            }
            uplink.enqueue([
                "type": .string("ws_opened"),
                "conn_id": .string(connID),
                "ok": .bool(outcome.ok),
                "error": .string(outcome.error),
            ])

        case "ws_send":
            guard let connID = event["conn_id"]?.stringValue,
                  let data = event["data"]?.stringValue else { return }
            let sent = await backend.sendWebSocket(connID: connID, text: data)
            if !sent {
                uplink.enqueue([
                    "type": .string("ws_closed"),
                    "conn_id": .string(connID),
                    "reason": .string("unknown connection"),
                ])
            }

        case "ws_chunk":
            guard let connID = event["conn_id"]?.stringValue,
                  let data = event["data"]?.stringValue,
                  let more = event["more"]?.boolValue else { return }
            let bytes = data.utf8.count
            var entry = chunkBuffers[connID] ?? ([], 0)
            if entry.bytes + bytes > Self.maxReassembledBytes {
                chunkBuffers.removeValue(forKey: connID)
                await backend.closeWebSocket(connID: connID)
                uplink.enqueue([
                    "type": .string("ws_closed"),
                    "conn_id": .string(connID),
                    "reason": .string("message too large"),
                ])
                return
            }
            entry.parts.append(data)
            entry.bytes += bytes
            if more {
                chunkBuffers[connID] = entry
            } else {
                chunkBuffers.removeValue(forKey: connID)
                let full = entry.parts.joined()
                let sent = await backend.sendWebSocket(connID: connID, text: full)
                if !sent {
                    uplink.enqueue([
                        "type": .string("ws_closed"),
                        "conn_id": .string(connID),
                        "reason": .string("unknown connection"),
                    ])
                }
            }

        case "close_ws":
            guard let connID = event["conn_id"]?.stringValue else { return }
            chunkBuffers.removeValue(forKey: connID)
            await backend.closeWebSocket(connID: connID)

        default:
            break
        }
    }
}
