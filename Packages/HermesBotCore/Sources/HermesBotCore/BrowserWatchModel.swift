import Foundation
import HermesBotUI
import HermesKit
import Observation

/// What the state model needs from the gateway to watch one browser task. Tests
/// substitute a mock; the app uses `GatewayClient`.
public protocol BrowserWatchTransport: Sendable {
    func status(sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate
    func frame(sessionID: String, profile: String, viewer: String, last: String?, waitMs: Int) async throws -> BrowserWatchUpdate
    func takeControl(sessionID: String, profile: String, viewer: String, force: Bool) async throws -> BrowserWatchUpdate
    func sendInput(_ input: BrowserWatchInput, epoch: Int, sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate
    func back(epoch: Int, sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate
    func reload(epoch: Int, sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate
    func handBack(epoch: Int, sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate
}

extension GatewayClient: BrowserWatchTransport {
    public func status(sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate {
        try await browserStatus(sessionID: sessionID, profile: profile, viewer: viewer)
    }

    public func frame(sessionID: String, profile: String, viewer: String, last: String?, waitMs: Int) async throws -> BrowserWatchUpdate {
        try await browserFrame(sessionID: sessionID, profile: profile, viewer: viewer, last: last, waitMs: waitMs)
    }

    public func takeControl(sessionID: String, profile: String, viewer: String, force: Bool) async throws -> BrowserWatchUpdate {
        try await browserTakeControl(sessionID: sessionID, profile: profile, viewer: viewer, force: force)
    }

    public func sendInput(_ input: BrowserWatchInput, epoch: Int, sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate {
        try await browserSendInput(input, epoch: epoch, sessionID: sessionID, profile: profile, viewer: viewer)
    }

    public func back(epoch: Int, sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate {
        try await browserBack(epoch: epoch, sessionID: sessionID, profile: profile, viewer: viewer)
    }

    public func reload(epoch: Int, sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate {
        try await browserReload(epoch: epoch, sessionID: sessionID, profile: profile, viewer: viewer)
    }

    public func handBack(epoch: Int, sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate {
        try await browserHandBack(epoch: epoch, sessionID: sessionID, profile: profile, viewer: viewer)
    }
}

/// Live state for one watched browser task: status, optional inline/full-screen
/// frames, and explicit takeover. The latest eligible JPEG is held only in memory
/// and is wiped whenever the viewer collapses, leaves the scene, loses privacy,
/// disconnects or errors. Hiding the viewer never stops the host browser.
@Observable @MainActor
public final class BrowserWatchModel {
    public enum DisplayMode: Equatable, Sendable { case collapsed, inline, fullScreen }

    public private(set) var state: BrowserWatchState = .idle
    public private(set) var mode: DisplayMode = .collapsed
    public private(set) var origin: String = ""
    public private(set) var title: String = ""
    public private(set) var canTakeControl: Bool = false
    public private(set) var controlling: Bool = false
    public private(set) var epoch: Int = 0
    public private(set) var frameID: String?
    /// Only the latest eligible frame, never persisted to disk.
    public private(set) var latestFrameJPEG: Data?
    public private(set) var viewportWidth: Int = 0
    public private(set) var viewportHeight: Int = 0
    public private(set) var isSceneActive: Bool = true
    public private(set) var isReconnecting: Bool = false
    public private(set) var isBusyAction: Bool = false
    public private(set) var inputError: String?

    public var isStreaming: Bool {
        isSceneActive && mode != .collapsed && (state == .watching || state == .taking)
    }

    public var isVisibleInChat: Bool {
        state != .idle && state != .unavailable
    }

    @ObservationIgnored private let viewerID: String
    @ObservationIgnored private let pauseRetryDuration: Duration
    @ObservationIgnored private var transport: (any BrowserWatchTransport)?
    @ObservationIgnored private var watchStartedAt: Date?
    @ObservationIgnored private var watchConsentGeneration: UInt64?
    @ObservationIgnored private var sessionID: String?
    @ObservationIgnored private var profile: String?
    @ObservationIgnored private var bindingKey: BindingKey?
    @ObservationIgnored private var lifecycle = 0
    @ObservationIgnored private var streamToken = 0
    @ObservationIgnored private var actionGeneration = 0
    @ObservationIgnored private var frameTask: Task<Void, Never>?
    @ObservationIgnored private var sceneResumeTask: Task<Void, Never>?
    private enum QueuedOp {
        case input(BrowserWatchInput, followUp: BrowserWatchInput?)
        case back
        case reload
    }

    private struct QueuedControlOp {
        let op: QueuedOp
        let epoch: Int
        let continuation: CheckedContinuation<Bool, Never>
    }

    @ObservationIgnored private var inputQueue: [QueuedControlOp] = []
    @ObservationIgnored private var inputDrainTask: Task<Void, Never>?
    @ObservationIgnored private var inputDrainID = 0
    @ObservationIgnored private var busyCount = 0

    private static let viewerDefaultsKey = "hermie.browserWatchViewerID"

    private static func defaultViewerID() -> String {
        if let saved = UserDefaults.standard.string(forKey: viewerDefaultsKey), !saved.isEmpty, saved.utf8.count <= 64 {
            return saved
        }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: viewerDefaultsKey)
        return fresh
    }

    private struct BindingKey: Equatable {
        let sessionID: String
        let profile: String
        let generation: Int
    }

    public init(viewerID: String? = nil, pauseRetryDuration: Duration = .milliseconds(1500)) {
        self.viewerID = viewerID ?? Self.defaultViewerID()
        self.pauseRetryDuration = pauseRetryDuration
    }

    /// Bind to one conversation/generation. A different binding, or no binding at
    /// all, wipes the displayed frame and cancels every old poll immediately.
    public func bind(transport: (any BrowserWatchTransport)?, sessionID: String?, profile: String?, generation: Int) {
        let next: BindingKey? = if transport != nil, let sessionID, let profile {
            BindingKey(sessionID: sessionID, profile: profile, generation: generation)
        } else {
            nil
        }
        if let next, next == bindingKey {
            self.transport = transport
            return
        }
        lifecycle += 1
        actionGeneration += 1
        endWatchTelemetryIfNeeded()
        cancelFrameLoop()
        cancelInputQueue()
        sceneResumeTask?.cancel()
        sceneResumeTask = nil
        bindingKey = next
        self.transport = next == nil ? nil : transport
        self.sessionID = next?.sessionID
        self.profile = next?.profile
        resetPublishedState(keepMode: true)
        if next != nil, mode != .collapsed, isSceneActive {
            beginWatchTelemetryIfNeeded()
        }
    }

    /// Lightweight status poll. Starts frames only when the viewer is expanded.
    public func checkStatus() async {
        guard let transport, let sessionID, let profile else { return }
        let token = lifecycle
        let gen = actionGeneration
        do {
            let update = try await transport.status(sessionID: sessionID, profile: profile, viewer: viewerID)
            guard !Task.isCancelled, token == lifecycle, gen == actionGeneration else { return }
            isReconnecting = false
            apply(update, isFramePoll: false)
            if isSceneActive && mode != .collapsed && state != .idle && state != .unavailable {
                startFrameLoop()
            }
        } catch is CancellationError {
            return
        } catch let error as BrowserWatchError {
            guard !Task.isCancelled, token == lifecycle, gen == actionGeneration else { return }
            handleStatusError(error)
        } catch {
            guard !Task.isCancelled, token == lifecycle, gen == actionGeneration else { return }
            handleStatusError(.unavailable)
        }
    }

    /// Open, inline or hide the viewer. Collapsing stops the poll and drops the
    /// frame at once while the host browser keeps working.
    public func setMode(_ newMode: DisplayMode) {
        guard newMode != mode else {
            if newMode == .collapsed {
                cancelFrameLoop()
                clearFrame()
            }
            return
        }
        let expanding = mode == .collapsed && newMode != .collapsed
        mode = newMode
        if newMode == .collapsed {
            endWatchTelemetryIfNeeded()
            cancelFrameLoop()
            clearFrame()
            return
        }
        if expanding {
            beginWatchTelemetryIfNeeded()
        }
        if isSceneActive, expanding || frameTask == nil {
            startFrameLoop()
        }
    }

    /// Backgrounding or minimizing pauses frame polling and wipes the frame.
    /// Returning resumes status and a fresh long-poll if the viewer is expanded.
    public func setSceneActive(_ active: Bool) {
        guard active != isSceneActive else {
            if !active {
                cancelFrameLoop()
                clearFrame()
            }
            return
        }
        isSceneActive = active
        if !active {
            sceneResumeTask?.cancel()
            sceneResumeTask = nil
            endWatchTelemetryIfNeeded()
            cancelFrameLoop()
            clearFrame()
            return
        }
        guard transport != nil else { return }
        if mode != .collapsed {
            beginWatchTelemetryIfNeeded()
            startFrameLoop()
        }
        let token = lifecycle
        sceneResumeTask?.cancel()
        sceneResumeTask = Task { [weak self] in
            guard let self, token == self.lifecycle else { return }
            await self.checkStatus()
        }
    }

    /// Take exclusive input from the agent. Expands to full screen and
    /// restarts the frame poll on success.
    public func takeControl(force: Bool = false) async {
        guard let transport, let sessionID, let profile else { return }
        let token = lifecycle
        actionGeneration += 1
        let gen = actionGeneration
        inputError = nil
        cancelInputQueue()
        cancelFrameLoop()
        beginAction()
        defer { endAction() }
        do {
            let update = try await transport.takeControl(sessionID: sessionID, profile: profile,
                                                         viewer: viewerID, force: force)
            guard !Task.isCancelled, token == lifecycle, gen == actionGeneration else { return }
            if mode != .fullScreen {
                mode = .fullScreen
                beginWatchTelemetryIfNeeded()
            }
            apply(update, isFramePoll: false)
            if update.state == .taking { controlling = true }
            isReconnecting = false
            restartFrameLoop()
        } catch is CancellationError {
            return
        } catch let error as BrowserWatchError {
            guard !Task.isCancelled, token == lifecycle, gen == actionGeneration else { return }
            handleActionError(error)
            restartFrameLoop(reconnecting: error == .unavailable)
        } catch {
            guard !Task.isCancelled, token == lifecycle, gen == actionGeneration else { return }
            state = .unavailable
            controlling = false
            epoch = 0
            clearFrame()
            restartFrameLoop(reconnecting: true)
        }
    }

    /// Send one input through a strict FIFO serial queue while this viewer holds control.
    @discardableResult
    public func sendInput(_ input: BrowserWatchInput) async -> Bool {
        await enqueueOp(.input(input, followUp: nil), dropPrior: false)
    }

    /// Insert text and optionally press Enter atomically in FIFO order; returns true only if text insertion succeeded.
    public func submitText(_ text: String, pressEnter: Bool) async -> Bool {
        guard !text.isEmpty else {
            if pressEnter { return await sendInput(.key(.enter)) }
            return true
        }
        guard !text.contains("\0"), text.utf8.count <= 1024 else {
            inputError = "Text is too long to type at once (1,024-byte limit)."
            return false
        }
        return await enqueueOp(.input(.text(text), followUp: pressEnter ? .key(.enter) : nil), dropPrior: false)
    }

    public func goBack() async {
        _ = await enqueueOp(.back, dropPrior: true)
    }

    public func reload() async {
        _ = await enqueueOp(.reload, dropPrior: true)
    }

    private func enqueueOp(_ op: QueuedOp, dropPrior: Bool) async -> Bool {
        guard controlling, epoch > 0, transport != nil, sessionID != nil, profile != nil else { return false }
        inputError = nil
        let targetEpoch = epoch
        if dropPrior {
            dropPendingInputsOnly()
        }
        return await withCheckedContinuation { continuation in
            // Coalesce consecutive waiting scrolls on the same epoch so slow links never build a scroll backlog.
            if case .input(.scroll(let x, let y, let dx, let dy), nil) = op,
               let last = inputQueue.last, last.epoch == targetEpoch,
               case .input(.scroll(_, _, let pdx, let pdy), nil) = last.op {
                let merged = BrowserWatchInput.scroll(x: x, y: y, dx: pdx + dx, dy: pdy + dy)
                inputQueue[inputQueue.count - 1] = QueuedControlOp(
                    op: .input(merged, followUp: nil),
                    epoch: targetEpoch,
                    continuation: continuation
                )
                last.continuation.resume(returning: true)
            } else {
                inputQueue.append(QueuedControlOp(op: op, epoch: targetEpoch, continuation: continuation))
            }
            ensureInputDrain()
        }
    }

    /// Hand input back to the agent. Any card-live or private transition keeps
    /// the frame cleared and transitions immediately to `.private`.
    public func handBack() async {
        guard let transport, let sessionID, let profile else { return }
        let token = lifecycle
        actionGeneration += 1
        let gen = actionGeneration
        let sentEpoch = epoch
        inputError = nil
        cancelInputQueue()
        cancelFrameLoop()
        beginAction()
        defer { endAction() }
        do {
            let update = try await transport.handBack(epoch: sentEpoch, sessionID: sessionID,
                                                      profile: profile, viewer: viewerID)
            guard !Task.isCancelled, token == lifecycle, gen == actionGeneration else { return }
            apply(update, isFramePoll: false)
            controlling = false
            if update.cardLive || update.state == .private {
                state = .private
                clearFrame()
            }
            restartFrameLoop()
        } catch is CancellationError {
            return
        } catch let error as BrowserWatchError {
            guard !Task.isCancelled, token == lifecycle, gen == actionGeneration else { return }
            if error == .staleEpoch || error == .notControlling {
                controlling = false
                clearFrame()
                await checkStatus()
            } else {
                handleActionError(error)
                restartFrameLoop(reconnecting: error == .unavailable)
            }
        } catch {
            guard !Task.isCancelled, token == lifecycle, gen == actionGeneration else { return }
            clearFrame()
            restartFrameLoop(reconnecting: true)
        }
    }

    /// Cancel every poll and wipe the frame and metadata.
    public func teardown() {
        lifecycle += 1
        actionGeneration += 1
        endWatchTelemetryIfNeeded()
        cancelFrameLoop()
        cancelInputQueue()
        sceneResumeTask?.cancel()
        sceneResumeTask = nil
        transport = nil
        sessionID = nil
        profile = nil
        bindingKey = nil
        isSceneActive = true
        resetPublishedState()
    }

    // MARK: - Frame streaming

    private func startFrameLoop(reconnecting: Bool = false) {
        guard frameTask == nil, isSceneActive, mode != .collapsed,
              transport != nil, sessionID != nil, profile != nil else { return }
        isReconnecting = reconnecting
        let token = streamToken
        frameTask = Task { [weak self] in
            await self?.runFrameLoop(token: token)
        }
    }

    private func restartFrameLoop(reconnecting: Bool = false) {
        cancelFrameLoop()
        if isSceneActive && mode != .collapsed { startFrameLoop(reconnecting: reconnecting) }
    }

    private func cancelFrameLoop() {
        streamToken += 1
        frameTask?.cancel()
        frameTask = nil
        isReconnecting = false
    }

    private func clearFrame() {
        latestFrameJPEG = nil
        frameID = nil
    }

    private func runFrameLoop(token: Int) async {
        var backoffMs = 500
        var consecutiveUnavailable = 0
        defer {
            if token == streamToken {
                frameTask = nil
                isReconnecting = false
            }
        }
        while !Task.isCancelled, token == streamToken, isSceneActive, mode != .collapsed {
            guard let transport, let sessionID, let profile else { return }
            let last = frameID
            let gen = actionGeneration
            do {
                let update = try await transport.frame(sessionID: sessionID, profile: profile,
                                                       viewer: viewerID, last: last, waitMs: 10_000)
                guard !Task.isCancelled, token == streamToken, gen == actionGeneration,
                      isSceneActive, mode != .collapsed else { return }
                isReconnecting = false
                backoffMs = 500
                consecutiveUnavailable = 0
                apply(update, isFramePoll: true)
                if state == .idle || state == .unavailable {
                    // Tab closed or unavailable: stop streaming cleanly instead of spinning.
                    return
                }
                if state == .private || state == .busy {
                    // Host returns private/busy immediately; pace retries so we never tight-loop.
                    do { try await Task.sleep(for: pauseRetryDuration) } catch { return }
                }
            } catch is CancellationError {
                return
            } catch let error as BrowserWatchError {
                guard !Task.isCancelled, token == streamToken, gen == actionGeneration,
                      isSceneActive, mode != .collapsed else { return }
                switch error {
                case .busy:
                    state = .busy
                    canTakeControl = true
                    controlling = false
                    clearFrame()
                    do { try await Task.sleep(for: pauseRetryDuration) } catch { return }
                case .private:
                    state = .private
                    canTakeControl = false
                    controlling = false
                    clearFrame()
                    do { try await Task.sleep(for: pauseRetryDuration) } catch { return }
                case .notControlling, .staleEpoch:
                    controlling = false
                    clearFrame()
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                case .unavailable, .invalid:
                    consecutiveUnavailable += 1
                    isReconnecting = true
                    clearFrame()
                    if consecutiveUnavailable >= 3 {
                        await checkStatus()
                        if state == .idle || state == .unavailable { return }
                        consecutiveUnavailable = 0
                    }
                    do { try await Task.sleep(for: .milliseconds(backoffMs)) } catch { return }
                    backoffMs = min(backoffMs * 2, 2000)
                    guard token == streamToken, isSceneActive, mode != .collapsed else { return }
                }
            } catch {
                guard !Task.isCancelled, token == streamToken, gen == actionGeneration,
                      isSceneActive, mode != .collapsed else { return }
                isReconnecting = true
                clearFrame()
                do { try await Task.sleep(for: .milliseconds(backoffMs)) } catch { return }
                backoffMs = min(backoffMs * 2, 2000)
                guard token == streamToken, isSceneActive, mode != .collapsed else { return }
            }
        }
    }

    private func apply(_ update: BrowserWatchUpdate, isFramePoll: Bool) {
        // Ordering against take/handBack is enforced by `actionGeneration`, `streamToken`, and `inputDrainID`;
        // trust the host's authoritative `epoch` so host plugin reloads restarting at 0 reconcile cleanly.
        state = update.state
        if !update.origin.isEmpty || update.state == .idle || update.state == .unavailable {
            origin = update.origin
        }
        if !update.title.isEmpty || update.state == .idle || update.state == .unavailable {
            title = update.title
        }
        canTakeControl = update.canTakeControl
        controlling = update.controlling
        if update.state == .idle || update.state == .unavailable {
            epoch = 0
        } else {
            epoch = update.epoch
        }
        if update.width > 0 { viewportWidth = update.width }
        if update.height > 0 { viewportHeight = update.height }

        guard isSceneActive, mode != .collapsed else {
            clearFrame()
            return
        }
        switch update.state {
        case .watching, .taking:
            if let jpeg = update.jpegData {
                latestFrameJPEG = jpeg
                frameID = isFramePoll ? update.frameID : (update.frameID ?? frameID)
            } else if isFramePoll {
                if update.frameID != frameID {
                    latestFrameJPEG = nil
                    frameID = update.frameID
                }
            }
        case .private, .idle, .busy, .unavailable:
            clearFrame()
        }
    }

    // MARK: - Actions & serial input queue

    private func ensureInputDrain() {
        guard inputDrainTask == nil else { return }
        inputDrainID += 1
        let drainID = inputDrainID
        let token = lifecycle
        inputDrainTask = Task { [weak self] in
            await self?.drainInputQueue(token: token, drainID: drainID)
        }
    }

    private func cancelInputQueue() {
        inputDrainID += 1
        inputDrainTask?.cancel()
        inputDrainTask = nil
        dropPendingInputs()
    }

    private func dropPendingInputs() {
        let dropped = inputQueue
        inputQueue.removeAll()
        for item in dropped {
            item.continuation.resume(returning: false)
        }
    }

    private func dropPendingInputsOnly() {
        var kept: [QueuedControlOp] = []
        var dropped: [QueuedControlOp] = []
        for item in inputQueue {
            if case .input = item.op {
                dropped.append(item)
            } else {
                kept.append(item)
            }
        }
        inputQueue = kept
        for item in dropped {
            item.continuation.resume(returning: false)
        }
    }

    private func drainInputQueue(token: Int, drainID: Int) async {
        defer {
            if token == lifecycle && drainID == inputDrainID {
                inputDrainTask = nil
            }
        }
        while !Task.isCancelled, token == lifecycle, drainID == inputDrainID, !inputQueue.isEmpty {
            let next = inputQueue.removeFirst()
            guard controlling, epoch == next.epoch, epoch > 0,
                  let transport, let sessionID, let profile else {
                next.continuation.resume(returning: false)
                continue
            }
            let ok: Bool
            switch next.op {
            case .input(let input, let followUp):
                let firstOK = await dispatchOneInput(input, epoch: next.epoch, transport: transport,
                                                     sessionID: sessionID, profile: profile,
                                                     token: token, drainID: drainID)
                if firstOK, let followUp, !Task.isCancelled, token == lifecycle, drainID == inputDrainID,
                   controlling, epoch == next.epoch, epoch > 0,
                   let liveTransport = self.transport, let liveSession = self.sessionID, let liveProfile = self.profile {
                    _ = await dispatchOneInput(followUp, epoch: next.epoch, transport: liveTransport,
                                               sessionID: liveSession, profile: liveProfile,
                                               token: token, drainID: drainID)
                }
                ok = firstOK
            case .back:
                ok = await dispatchNav(epoch: next.epoch, transport: transport, sessionID: sessionID,
                                       profile: profile, token: token, drainID: drainID) { t, s, p, v, e in
                    try await t.back(epoch: e, sessionID: s, profile: p, viewer: v)
                }
            case .reload:
                ok = await dispatchNav(epoch: next.epoch, transport: transport, sessionID: sessionID,
                                       profile: profile, token: token, drainID: drainID) { t, s, p, v, e in
                    try await t.reload(epoch: e, sessionID: s, profile: p, viewer: v)
                }
            }
            next.continuation.resume(returning: ok)
        }
    }

    private func dispatchOneInput(
        _ input: BrowserWatchInput, epoch sentEpoch: Int,
        transport: any BrowserWatchTransport, sessionID: String, profile: String, token: Int, drainID: Int
    ) async -> Bool {
        do {
            let update = try await transport.sendInput(input, epoch: sentEpoch, sessionID: sessionID,
                                                       profile: profile, viewer: viewerID)
            guard !Task.isCancelled, token == lifecycle, drainID == inputDrainID else { return false }
            apply(update, isFramePoll: false)
            if update.state == .taking { controlling = true }
            return true
        } catch is CancellationError {
            return false
        } catch let error as BrowserWatchError {
            guard !Task.isCancelled, token == lifecycle, drainID == inputDrainID else { return false }
            if error == .staleEpoch || error == .notControlling {
                controlling = false
                clearFrame()
                dropPendingInputs()
                await checkStatus()
            } else if error == .invalid {
                inputError = "Couldn’t send that input."
            } else {
                inputError = "Input couldn’t reach the browser."
                handleActionError(error)
            }
            return false
        } catch {
            guard !Task.isCancelled, token == lifecycle, drainID == inputDrainID else { return false }
            inputError = "Connection lost while typing."
            clearFrame()
            return false
        }
    }

    private func dispatchNav(
        epoch sentEpoch: Int, transport: any BrowserWatchTransport,
        sessionID: String, profile: String, token: Int, drainID: Int,
        _ run: (any BrowserWatchTransport, String, String, String, Int) async throws -> BrowserWatchUpdate
    ) async -> Bool {
        beginAction()
        defer { endAction() }
        do {
            let update = try await run(transport, sessionID, profile, viewerID, sentEpoch)
            guard !Task.isCancelled, token == lifecycle, drainID == inputDrainID else { return false }
            apply(update, isFramePoll: false)
            if update.state == .taking { controlling = true }
            return true
        } catch is CancellationError {
            return false
        } catch let error as BrowserWatchError {
            guard !Task.isCancelled, token == lifecycle, drainID == inputDrainID else { return false }
            if error == .staleEpoch || error == .notControlling {
                controlling = false
                clearFrame()
                dropPendingInputs()
                await checkStatus()
            } else {
                handleActionError(error)
            }
            return false
        } catch {
            guard !Task.isCancelled, token == lifecycle, drainID == inputDrainID else { return false }
            clearFrame()
            return false
        }
    }

    private func handleActionError(_ error: BrowserWatchError) {
        switch error {
        case .busy:
            state = .busy
            canTakeControl = true
            controlling = false
            clearFrame()
        case .private:
            state = .private
            canTakeControl = false
            controlling = false
            clearFrame()
        case .notControlling, .staleEpoch:
            controlling = false
            clearFrame()
        case .unavailable:
            controlling = false
            epoch = 0
            clearFrame()
        case .invalid:
            clearFrame()
        }
    }

    private func handleStatusError(_ error: BrowserWatchError) {
        switch error {
        case .busy:
            state = .busy
            canTakeControl = true
            controlling = false
            clearFrame()
        case .private:
            state = .private
            canTakeControl = false
            controlling = false
            clearFrame()
        case .notControlling, .staleEpoch:
            controlling = false
            clearFrame()
        case .unavailable, .invalid:
            // Preserve an open full-screen takeover session during transient reconnects instead of dismissing it.
            if mode == .fullScreen && controlling {
                isReconnecting = true
                clearFrame()
            } else {
                state = .unavailable
                controlling = false
                epoch = 0
                clearFrame()
            }
        }
    }

    private func beginAction() {
        busyCount += 1
        isBusyAction = true
    }

    private func endAction() {
        busyCount = max(0, busyCount - 1)
        isBusyAction = busyCount > 0
    }

    private func resetPublishedState(keepMode: Bool = false) {
        state = .idle
        if !keepMode { mode = .collapsed }
        origin = ""
        title = ""
        canTakeControl = false
        controlling = false
        epoch = 0
        frameID = nil
        latestFrameJPEG = nil
        viewportWidth = 0
        viewportHeight = 0
        isReconnecting = false
        busyCount = 0
        isBusyAction = false
        inputError = nil
    }

    // MARK: - SwiftUI bridge

    /// Pure display snapshot for `BrowserWatchView` in `HermesBotUI`.
    public var snapshot: BrowserWatchSnapshot {
        let display: BrowserWatchDisplay = switch mode {
        case .collapsed: .collapsed
        case .inline: .inline
        case .fullScreen: .fullScreen
        }
        return BrowserWatchSnapshot(
            state: state,
            display: display,
            origin: origin,
            title: title,
            canTakeControl: canTakeControl,
            controlling: controlling,
            frameID: frameID,
            jpegData: latestFrameJPEG,
            viewportWidth: viewportWidth,
            viewportHeight: viewportHeight,
            isReconnecting: isReconnecting,
            isBusyAction: isBusyAction,
            inputError: inputError
        )
    }

    private func beginWatchTelemetryIfNeeded() {
        guard watchStartedAt == nil else { return }
        DiagnosticLog.shared.record(.browser, "watch started")
        // Only start measuring duration if telemetry is already opted in, bound to this consent generation
        // so pre-consent or across-opt-out watch time is never reported.
        guard Telemetry.shared.isEnabled else { return }
        watchStartedAt = Date()
        watchConsentGeneration = Telemetry.shared.currentConsentGeneration
        Telemetry.shared.record(.browserWatchStarted)
    }

    private func endWatchTelemetryIfNeeded() {
        let started = watchStartedAt
        let gen = watchConsentGeneration
        watchStartedAt = nil
        watchConsentGeneration = nil
        guard let started, let gen else { return }
        DiagnosticLog.shared.record(.browser, "watch ended")
        let elapsed = max(0, Date().timeIntervalSince(started))
        Telemetry.shared.record(.browserWatchEnded(duration: .init(seconds: elapsed)), ifConsentGeneration: gen)
    }

    /// Action bindings for `BrowserWatchView`.
    public var viewActions: BrowserWatchActions {
        BrowserWatchActions(
            setDisplay: { [weak self] display in
                let mapped: DisplayMode = switch display {
                case .collapsed: .collapsed
                case .inline: .inline
                case .fullScreen: .fullScreen
                }
                self?.setMode(mapped)
            },
            takeControl: { [weak self] force in
                guard let self else { return }
                Task { await self.takeControl(force: force) }
            },
            handBack: { [weak self] in
                guard let self else { return }
                Task { await self.handBack() }
            },
            sendInput: { [weak self] input in
                guard let self else { return }
                Task { _ = await self.sendInput(input) }
            },
            submitText: { [weak self] text, pressEnter in
                guard let self else { return false }
                return await self.submitText(text, pressEnter: pressEnter)
            },
            back: { [weak self] in
                guard let self else { return }
                Task { await self.goBack() }
            },
            reload: { [weak self] in
                guard let self else { return }
                Task { await self.reload() }
            }
        )
    }

    /// Bind this viewer to a chat and roster's active gateway client.
    public func bind(to chat: ChatModel, target: ChatTarget, roster: RosterModel) {
        let session = chat.browserWatchSessionID ?? target.storedChat?.liveID
        let activeClient = roster.phase == .loaded ? roster.webClient : nil
        bind(
            transport: activeClient,
            sessionID: session,
            profile: target.profile,
            generation: roster.loadCount * 10_000 + roster.connectionGeneration
        )
    }

    /// Observe browser availability for one chat while it is on screen. Performs a lightweight
    /// status check (never starting screencast until the person opens the viewer) and polls
    /// briefly while the bot is running a browser tool so the Watch pill appears promptly.
    public func observe(chat: ChatModel, target: ChatTarget, roster: RosterModel) async {
        bind(to: chat, target: target, roster: roster)
        guard isSceneActive, roster.phase == .loaded else { return }
        await checkStatus()
        while !Task.isCancelled && isSceneActive && chat.isWorking && chat.isUsingBrowser && !isVisibleInChat {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard !Task.isCancelled else { return }
            bind(to: chat, target: target, roster: roster)
            await checkStatus()
        }
    }
}
