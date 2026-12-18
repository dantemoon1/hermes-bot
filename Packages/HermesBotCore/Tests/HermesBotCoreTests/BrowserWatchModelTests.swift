import Foundation
import HermesKit
import Testing
@testable import HermesBotCore

private enum MockStep: Sendable {
    case update(BrowserWatchUpdate)
    case error(BrowserWatchError)
    case network
}

private enum MockCall: Equatable, Sendable {
    case status
    case frame(last: String?, waitMs: Int)
    case take(force: Bool)
    case input(BrowserWatchInput, epoch: Int)
    case back(epoch: Int)
    case reload(epoch: Int)
    case handBack(epoch: Int)
}

/// Scripted transport with a live mailbox for frames so tests can push the next
/// long-poll answer while the model is waiting on it.
private actor MockWatchTransport: BrowserWatchTransport {
    private var statusSteps: [MockStep]
    private var frameSteps: [MockStep]
    private var takeSteps: [MockStep]
    private var inputSteps: [MockStep]
    private var backSteps: [MockStep]
    private var reloadSteps: [MockStep]
    private var handBackSteps: [MockStep]
    private(set) var calls: [MockCall] = []
    private(set) var activeFrames = 0

    init(status: [MockStep] = [], frame: [MockStep] = [], take: [MockStep] = [],
         input: [MockStep] = [], back: [MockStep] = [], reload: [MockStep] = [],
         handBack: [MockStep] = []) {
        statusSteps = status
        frameSteps = frame
        takeSteps = take
        inputSteps = input
        backSteps = back
        reloadSteps = reload
        handBackSteps = handBack
    }

    var frameCallCount: Int {
        calls.filter { if case .frame = $0 { true } else { false } }.count
    }

    var statusCallCount: Int {
        calls.filter { $0 == .status }.count
    }

    func enqueueFrame(_ step: MockStep) {
        frameSteps.append(step)
    }

    func enqueueInput(_ step: MockStep) {
        inputSteps.append(step)
    }

    func setStatus(_ step: MockStep) {
        statusSteps.append(step)
    }

    private enum Kind { case status, frame, take, input, back, reload, handBack }

    private func pop(_ kind: Kind) -> MockStep? {
        switch kind {
        case .status:
            return statusSteps.isEmpty ? nil : statusSteps.removeFirst()
        case .frame:
            return frameSteps.isEmpty ? nil : frameSteps.removeFirst()
        case .take:
            return takeSteps.isEmpty ? nil : takeSteps.removeFirst()
        case .input:
            return inputSteps.isEmpty ? nil : inputSteps.removeFirst()
        case .back:
            return backSteps.isEmpty ? nil : backSteps.removeFirst()
        case .reload:
            return reloadSteps.isEmpty ? nil : reloadSteps.removeFirst()
        case .handBack:
            return handBackSteps.isEmpty ? nil : handBackSteps.removeFirst()
        }
    }

    private func next(_ kind: Kind) async throws -> BrowserWatchUpdate {
        while true {
            try Task.checkCancellation()
            if let step = pop(kind) {
                switch step {
                case .update(let update):
                    return update
                case .error(let error):
                    throw error
                case .network:
                    throw URLError(.notConnectedToInternet)
                }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func status(sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate {
        calls.append(.status)
        return try await next(.status)
    }

    func frame(sessionID: String, profile: String, viewer: String, last: String?, waitMs: Int) async throws -> BrowserWatchUpdate {
        calls.append(.frame(last: last, waitMs: waitMs))
        activeFrames += 1
        defer { activeFrames -= 1 }
        return try await next(.frame)
    }

    func takeControl(sessionID: String, profile: String, viewer: String, force: Bool) async throws -> BrowserWatchUpdate {
        calls.append(.take(force: force))
        return try await next(.take)
    }

    func sendInput(_ input: BrowserWatchInput, epoch: Int, sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate {
        calls.append(.input(input, epoch: epoch))
        return try await next(.input)
    }

    func back(epoch: Int, sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate {
        calls.append(.back(epoch: epoch))
        return try await next(.back)
    }

    func reload(epoch: Int, sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate {
        calls.append(.reload(epoch: epoch))
        return try await next(.reload)
    }

    func handBack(epoch: Int, sessionID: String, profile: String, viewer: String) async throws -> BrowserWatchUpdate {
        calls.append(.handBack(epoch: epoch))
        return try await next(.handBack)
    }

    func frameCalls() -> [(last: String?, waitMs: Int)] {
        calls.compactMap { call in
            if case .frame(let last, let waitMs) = call { return (last, waitMs) }
            return nil
        }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct BrowserWatchModelTests {
    private static let frameA = Data([0xFF, 0xD8, 0xFF, 0xA1, 0x01])
    private static let frameB = Data([0xFF, 0xD8, 0xFF, 0xB2, 0x02])

    private func watching(frameID: String? = nil, jpeg: Data? = nil, epoch: Int = 0,
                          origin: String = "https://example.test", title: String = "Planner",
                          canTake: Bool = true) -> BrowserWatchUpdate {
        BrowserWatchUpdate(state: .watching, origin: origin, title: title, canTakeControl: canTake,
                           controlling: false, epoch: epoch, frameID: frameID, jpegData: jpeg,
                           width: 1000, height: 800)
    }

    private func taking(epoch: Int, frameID: String? = nil, jpeg: Data? = nil) -> BrowserWatchUpdate {
        BrowserWatchUpdate(state: .taking, origin: "https://example.test", title: "Planner",
                           canTakeControl: true, controlling: true, epoch: epoch,
                           frameID: frameID, jpegData: jpeg, width: 1000, height: 800)
    }

    private func waitUntil(_ timeout: Duration = .seconds(3),
                           _ condition: @escaping @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !(await condition()) {
            if ContinuousClock.now >= deadline {
                Issue.record("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func collapsedNeverPollsAndExpandingStreamsUntilCollapsed() async throws {
        let transport = MockWatchTransport(status: [.update(watching())])
        let model = BrowserWatchModel(viewerID: "viewer-test")
        model.bind(transport: transport, sessionID: "session-1", profile: "default", generation: 1)
        await model.checkStatus()
        #expect(model.state == .watching)
        #expect(model.origin == "https://example.test" && model.title == "Planner")
        #expect(model.canTakeControl)
        #expect(model.latestFrameJPEG == nil && model.frameID == nil)
        #expect(model.mode == .collapsed && !model.isStreaming && model.isVisibleInChat)
        #expect(await transport.calls == [.status])
        #expect(await transport.frameCallCount == 0)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await transport.frameCallCount == 0)

        let first = watching(frameID: "frame-1", jpeg: Self.frameA)
        let second = watching(frameID: "frame-2", jpeg: Self.frameB)
        let unchanged = watching(frameID: "frame-2", jpeg: nil)
        model.setMode(.inline)
        #expect(model.mode == .inline)
        await transport.enqueueFrame(.update(first))
        try await waitUntil { model.latestFrameJPEG == Self.frameA && model.frameID == "frame-1" }
        await transport.enqueueFrame(.update(second))
        try await waitUntil { model.latestFrameJPEG == Self.frameB && model.frameID == "frame-2" }
        await transport.enqueueFrame(.update(unchanged))
        try await waitUntil { await transport.frameCallCount >= 3 }
        try await Task.sleep(for: .milliseconds(30))
        // An unchanged long-poll timeout keeps the frame already displayed.
        #expect(model.latestFrameJPEG == Self.frameB && model.frameID == "frame-2")
        #expect(model.isStreaming)
        #expect(model.viewportWidth == 1000 && model.viewportHeight == 800)
        let frameCalls = await transport.frameCalls()
        #expect(frameCalls.count >= 3)
        #expect(frameCalls[0].last == nil && frameCalls[0].waitMs == 10_000)
        #expect(frameCalls[1].last == "frame-1" && frameCalls[1].waitMs == 10_000)
        #expect(frameCalls[2].last == "frame-2" && frameCalls[2].waitMs == 10_000)

        model.setMode(.collapsed)
        #expect(model.latestFrameJPEG == nil && model.frameID == nil)
        #expect(!model.isStreaming)
        // Collapsing hides the viewer; the browser task and status remain.
        #expect(model.state == .watching && model.origin == "https://example.test")
        try await waitUntil { await transport.activeFrames == 0 }
        let paused = await transport.frameCallCount
        try await Task.sleep(for: .milliseconds(60))
        #expect(await transport.frameCallCount == paused)
        model.teardown()
    }

    @Test func backgroundClearsFrameAndForegroundResumesOnAFreshFrame() async throws {
        let fresh = Data([0xFF, 0xD8, 0xFF, 0xC3, 0x03])
        let transport = MockWatchTransport()
        let model = BrowserWatchModel(viewerID: "viewer-test")
        model.bind(transport: transport, sessionID: "session-1", profile: "default", generation: 1)
        model.setMode(.fullScreen)
        try await waitUntil { await transport.frameCallCount >= 1 }
        await transport.enqueueFrame(.update(watching(frameID: "frame-1", jpeg: Self.frameA)))
        try await waitUntil { model.latestFrameJPEG == Self.frameA && model.frameID == "frame-1" }
        #expect(model.isStreaming)

        model.setSceneActive(false)
        #expect(!model.isSceneActive && !model.isStreaming)
        #expect(model.latestFrameJPEG == nil && model.frameID == nil)
        try await waitUntil { await transport.activeFrames == 0 }
        let paused = await transport.frameCallCount
        try await Task.sleep(for: .milliseconds(60))
        #expect(await transport.frameCallCount == paused)

        await transport.setStatus(.update(watching(epoch: 3)))
        await transport.enqueueFrame(.update(watching(frameID: "frame-2", jpeg: fresh, epoch: 3)))
        model.setSceneActive(true)
        #expect(model.isSceneActive)
        try await waitUntil { model.latestFrameJPEG == fresh && model.frameID == "frame-2" && !model.isReconnecting }
        #expect(model.isStreaming)
        try await waitUntil { await transport.statusCallCount >= 1 }
        let frameCalls = await transport.frameCalls()
        #expect(frameCalls.count > paused)
        #expect(frameCalls[paused].last == nil)
        #expect(frameCalls[paused].waitMs == 10_000)
        model.teardown()
        try await waitUntil { await transport.activeFrames == 0 }
    }

    @Test func privateBusyIdleUnavailableAndErrorsImmediatelyWipeTheFrame() async throws {
        let transport = MockWatchTransport()
        let model = BrowserWatchModel(viewerID: "viewer-test", pauseRetryDuration: .milliseconds(20))
        model.bind(transport: transport, sessionID: "session-1", profile: "default", generation: 1)
        model.setMode(.inline)
        try await waitUntil { await transport.frameCallCount >= 1 }

        await transport.enqueueFrame(.update(watching(frameID: "frame-1", jpeg: Self.frameA)))
        try await waitUntil { model.latestFrameJPEG == Self.frameA && model.frameID == "frame-1" }

        // A private update must wipe even if it carries the previous frame.
        await transport.enqueueFrame(.update(BrowserWatchUpdate(
            state: .private, origin: "https://example.test", title: "Planner",
            canTakeControl: true, frameID: "frame-1", jpegData: Self.frameA, width: 1000, height: 800)))
        try await waitUntil { model.state == .private }
        #expect(model.latestFrameJPEG == nil && model.frameID == nil)
        #expect(!model.isStreaming && model.isVisibleInChat)
        #expect(model.viewportWidth == 1000 && model.viewportHeight == 800)

        await transport.enqueueFrame(.update(watching(frameID: "frame-2", jpeg: Self.frameB)))
        try await waitUntil { model.latestFrameJPEG == Self.frameB && model.frameID == "frame-2" }
        await transport.enqueueFrame(.update(BrowserWatchUpdate(state: .busy, frameID: "frame-2", jpegData: Self.frameB)))
        try await waitUntil { model.state == .busy }
        #expect(model.latestFrameJPEG == nil && model.frameID == nil)
        #expect(!model.isStreaming)

        // Idle wipes the frame and stops the frame loop instead of spinning on a closed tab.
        await transport.enqueueFrame(.update(watching(frameID: "frame-3", jpeg: Self.frameA)))
        try await waitUntil { model.latestFrameJPEG == Self.frameA && model.frameID == "frame-3" }
        await transport.enqueueFrame(.update(BrowserWatchUpdate(state: .idle, frameID: "frame-3", jpegData: Self.frameA)))
        try await waitUntil {
            let active = await transport.activeFrames
            return model.state == .idle && active == 0
        }
        #expect(model.latestFrameJPEG == nil && model.frameID == nil)
        #expect(!model.isVisibleInChat && !model.isStreaming)

        // A subsequent status check seeing watching restarts streaming cleanly.
        await transport.setStatus(.update(watching()))
        await transport.enqueueFrame(.update(watching(frameID: "frame-4", jpeg: Self.frameB)))
        await model.checkStatus()
        try await waitUntil { model.latestFrameJPEG == Self.frameB && model.frameID == "frame-4" }
        await transport.enqueueFrame(.update(BrowserWatchUpdate(state: .unavailable, frameID: "frame-4", jpegData: Self.frameB)))
        try await waitUntil {
            let active = await transport.activeFrames
            return model.state == .unavailable && active == 0
        }
        #expect(model.latestFrameJPEG == nil && model.frameID == nil)
        #expect(!model.isVisibleInChat)

        await transport.setStatus(.update(watching()))
        await transport.enqueueFrame(.update(watching(frameID: "frame-5", jpeg: Self.frameA)))
        await model.checkStatus()
        try await waitUntil { model.latestFrameJPEG == Self.frameA && model.frameID == "frame-5" }
        await transport.enqueueFrame(.error(.private))
        try await waitUntil { model.state == .private }
        #expect(model.latestFrameJPEG == nil && model.frameID == nil)

        await transport.enqueueFrame(.update(watching(frameID: "frame-6", jpeg: Self.frameB)))
        try await waitUntil { model.latestFrameJPEG == Self.frameB && model.frameID == "frame-6" }
        await transport.enqueueFrame(.error(.busy))
        try await waitUntil { model.state == .busy }
        #expect(model.latestFrameJPEG == nil && model.frameID == nil)

        // A transient network failure wipes at once, backs off, then resumes on a fresh frame.
        await transport.enqueueFrame(.update(watching(frameID: "frame-7", jpeg: Self.frameA)))
        try await waitUntil { model.latestFrameJPEG == Self.frameA && model.frameID == "frame-7" }
        await transport.enqueueFrame(.network)
        try await waitUntil { model.isReconnecting }
        #expect(model.latestFrameJPEG == nil && model.frameID == nil)
        await transport.enqueueFrame(.update(watching(frameID: "frame-8", jpeg: Self.frameB)))
        try await waitUntil(.seconds(3)) {
            !model.isReconnecting && model.latestFrameJPEG == Self.frameB && model.frameID == "frame-8"
        }
        #expect(model.state == .watching)
        #expect(model.isStreaming)
        model.teardown()
        try await waitUntil { await transport.activeFrames == 0 }
    }

    @Test func takeoverInputBackReloadAndHandBackWithBusyForceAndStaleRecovery() async throws {
        let transport = MockWatchTransport(
            status: [.update(watching(epoch: 3))],
            take: [
                .error(.busy),
                .update(taking(epoch: 2)),
                .update(taking(epoch: 4)),
                .update(taking(epoch: 5))
            ],
            input: [
                .update(taking(epoch: 2)),
                .update(taking(epoch: 2)),
                .update(taking(epoch: 2)),
                .update(taking(epoch: 2)),
                .error(.staleEpoch)
            ],
            back: [.update(taking(epoch: 2))],
            reload: [.update(taking(epoch: 2))],
            handBack: [
                .update(BrowserWatchUpdate(state: .watching, origin: "https://example.test", title: "Planner",
                                           canTakeControl: true, controlling: false, epoch: 4,
                                           frameID: "frame-2", jpegData: Self.frameB, width: 1000, height: 800,
                                           cardLive: true)),
                .update(BrowserWatchUpdate(state: .private, origin: "https://example.test", title: "Planner",
                                           canTakeControl: true, controlling: false, epoch: 5,
                                           frameID: "frame-3", jpegData: Self.frameA, width: 1000, height: 800))
            ]
        )
        let model = BrowserWatchModel(viewerID: "viewer-life")
        model.bind(transport: transport, sessionID: "session-1", profile: "default", generation: 1)

        // Input and navigation are refused locally before control is held.
        await model.sendInput(.text("ignored"))
        await model.goBack()
        await model.reload()
        #expect(await transport.calls.isEmpty)

        await model.takeControl()
        #expect(model.state == .busy && !model.controlling)
        #expect(model.latestFrameJPEG == nil && model.frameID == nil)
        #expect(model.mode == .collapsed && !model.isStreaming)
        #expect(await transport.calls == [.take(force: false)])

        await model.takeControl(force: true)
        #expect(model.state == .taking && model.controlling && model.epoch == 2)
        #expect(model.mode == .fullScreen && model.isStreaming)
        try await waitUntil { await transport.frameCallCount >= 1 }
        await transport.enqueueFrame(.update(taking(epoch: 2, frameID: "frame-1", jpeg: Self.frameA)))
        try await waitUntil { model.latestFrameJPEG == Self.frameA && model.frameID == "frame-1" }

        await model.sendInput(.tap(x: 0.5, y: 0.25))
        await model.sendInput(.scroll(x: 0.5, y: 0.5, dx: 0, dy: -0.5))
        await model.sendInput(.text("hello"))
        await model.sendInput(.key(.tab))
        await model.goBack()
        await model.reload()
        #expect(model.controlling && model.epoch == 2)

        // A stale epoch drops control, wipes the frame and refreshes status.
        await model.sendInput(.text("stale"))
        #expect(!model.controlling && model.epoch == 3)
        #expect(model.latestFrameJPEG == nil && model.frameID == nil)
        #expect(await transport.statusCallCount == 1)
        let inputCount = (await transport.calls).filter { if case .input = $0 { true } else { false } }.count
        await model.sendInput(.text("ignored again"))
        #expect((await transport.calls).filter { if case .input = $0 { true } else { false } }.count == inputCount)

        // Taking again works, and handing back into a card-live state immediately enters private and wipes the frame.
        await model.takeControl()
        #expect(model.controlling && model.epoch == 4 && model.state == .taking)
        try await waitUntil { await transport.frameCallCount >= 2 }
        await transport.enqueueFrame(.update(taking(epoch: 4, frameID: "frame-9", jpeg: Self.frameA)))
        try await waitUntil { model.latestFrameJPEG == Self.frameA && model.frameID == "frame-9" }
        await model.handBack()
        #expect(!model.controlling && model.state == .private)
        #expect(model.latestFrameJPEG == nil && model.frameID == nil)

        // Handing back into a private step also keeps the frame cleared.
        await model.takeControl()
        #expect(model.controlling && model.epoch == 5 && model.state == .taking)
        try await waitUntil { await transport.frameCallCount >= 3 }
        await transport.enqueueFrame(.update(taking(epoch: 5, frameID: "frame-10", jpeg: Self.frameB)))
        try await waitUntil { model.latestFrameJPEG == Self.frameB && model.frameID == "frame-10" }
        await model.handBack()
        #expect(!model.controlling && model.state == .private)
        #expect(model.latestFrameJPEG == nil && model.frameID == nil)

        let calls = await transport.calls
        let inputs: [BrowserWatchInput] = calls.compactMap {
            if case .input(let input, _) = $0 { return input }
            return nil
        }
        #expect(inputs == [
            .tap(x: 0.5, y: 0.25),
            .scroll(x: 0.5, y: 0.5, dx: 0, dy: -0.5),
            .text("hello"),
            .key(.tab),
            .text("stale")
        ])
        let inputEpochs: [Int] = calls.compactMap {
            if case .input(_, let epoch) = $0 { return epoch }
            return nil
        }
        #expect(inputEpochs == [2, 2, 2, 2, 2])
        let takeForces: [Bool] = calls.compactMap {
            if case .take(let force) = $0 { return force }
            return nil
        }
        #expect(takeForces == [false, true, false, false])
        let backEpochs: [Int] = calls.compactMap {
            if case .back(let epoch) = $0 { return epoch }
            return nil
        }
        #expect(backEpochs == [2])
        let reloadEpochs: [Int] = calls.compactMap {
            if case .reload(let epoch) = $0 { return epoch }
            return nil
        }
        #expect(reloadEpochs == [2])
        let handBackEpochs: [Int] = calls.compactMap {
            if case .handBack(let epoch) = $0 { return epoch }
            return nil
        }
        #expect(handBackEpochs == [4, 5])
        model.teardown()
        try await waitUntil { await transport.activeFrames == 0 }
    }

    @Test func rebindingAndTeardownWipeFrameAndCancelOldTasks() async throws {
        let first = MockWatchTransport()
        let second = MockWatchTransport()
        let model = BrowserWatchModel(viewerID: "viewer-rebind")
        model.bind(transport: first, sessionID: "session-1", profile: "default", generation: 1)
        model.setMode(.fullScreen)
        try await waitUntil { await first.frameCallCount >= 1 }
        await first.enqueueFrame(.update(watching(frameID: "frame-1", jpeg: Self.frameA)))
        try await waitUntil { model.latestFrameJPEG == Self.frameA && model.frameID == "frame-1" }
        #expect(model.isStreaming)

        // Binding the same tuple keeps the live frame.
        model.bind(transport: first, sessionID: "session-1", profile: "default", generation: 1)
        #expect(model.latestFrameJPEG == Self.frameA && model.frameID == "frame-1")

        // A new generation cancels the old poll and wipes at once.
        model.bind(transport: second, sessionID: "session-1", profile: "default", generation: 2)
        #expect(model.latestFrameJPEG == nil && model.frameID == nil)
        #expect(model.state == .idle && model.origin.isEmpty && model.title.isEmpty)
        #expect(!model.controlling && model.epoch == 0 && !model.isVisibleInChat)
        try await waitUntil { await first.activeFrames == 0 }
        let firstCalls = await first.calls
        try await Task.sleep(for: .milliseconds(60))
        #expect(await first.calls == firstCalls)
        #expect(await second.calls.isEmpty)

        // The new binding works when status is checked and streams its own frames.
        await second.setStatus(.update(watching(origin: "https://second.test", title: "Second")))
        await model.checkStatus()
        #expect(model.state == .watching && model.origin == "https://second.test" && model.title == "Second")
        try await waitUntil { await second.frameCallCount >= 1 }
        await second.enqueueFrame(.update(watching(frameID: "frame-2", jpeg: Self.frameB,
                                                   origin: "https://second.test", title: "Second")))
        try await waitUntil { model.latestFrameJPEG == Self.frameB && model.frameID == "frame-2" }

        // A nil binding also wipes and cancels.
        model.bind(transport: nil, sessionID: nil, profile: nil, generation: 0)
        #expect(model.latestFrameJPEG == nil && model.frameID == nil && model.state == .idle)
        try await waitUntil { await second.activeFrames == 0 }

        // Teardown cancels everything and returns to idle.
        model.bind(transport: first, sessionID: "session-3", profile: "default", generation: 3)
        await first.setStatus(.update(watching()))
        await model.checkStatus()
        try await waitUntil { await first.frameCallCount >= 2 }
        await first.enqueueFrame(.update(watching(frameID: "frame-3", jpeg: Self.frameA)))
        try await waitUntil { model.latestFrameJPEG == Self.frameA && model.frameID == "frame-3" }
        model.teardown()
        #expect(model.state == .idle && model.latestFrameJPEG == nil && model.frameID == nil)
        #expect(model.mode == .collapsed && !model.isVisibleInChat && !model.isStreaming)
        #expect(model.origin.isEmpty && model.title.isEmpty && !model.controlling && model.epoch == 0)
        try await waitUntil { await first.activeFrames == 0 }
    }

    @Test func submitTextSerializesFifoAndRejectsOversizePayload() async throws {
        let transport = MockWatchTransport(
            take: [.update(taking(epoch: 1))],
            input: [
                .update(taking(epoch: 1)),
                .update(taking(epoch: 1)),
                .update(taking(epoch: 1))
            ]
        )
        let model = BrowserWatchModel(viewerID: "viewer-fifo")
        model.bind(transport: transport, sessionID: "session-1", profile: "default", generation: 1)
        await model.takeControl()
        #expect(model.controlling && model.epoch == 1)

        // Oversize input is rejected locally with an explicit message and zero transport calls.
        let oversize = String(repeating: "a", count: 1025)
        let rejected = await model.submitText(oversize, pressEnter: true)
        #expect(!rejected)
        #expect(model.inputError != nil)
        #expect((await transport.calls).filter { if case .input = $0 { true } else { false } }.isEmpty)

        // Two overlapping inputs preserve strict FIFO order: text -> enter -> tap.
        async let firstSubmit = model.submitText("hello", pressEnter: true)
        async let trailingTap = model.sendInput(.tap(x: 0.2, y: 0.8))
        let (submitOK, tapOK) = await (firstSubmit, trailingTap)
        #expect(submitOK && tapOK)
        #expect(model.inputError == nil)

        let sentInputs: [BrowserWatchInput] = (await transport.calls).compactMap {
            if case .input(let input, _) = $0 { return input }
            return nil
        }
        #expect(sentInputs == [.text("hello"), .key(.enter), .tap(x: 0.2, y: 0.8)])
        model.teardown()
    }

    @Test func hostPluginReloadReconcilesResetEpochDuringFullScreenTakeover() async throws {
        let transport = MockWatchTransport(
            status: [.update(watching(epoch: 0))],
            take: [.update(taking(epoch: 5))]
        )
        let model = BrowserWatchModel(viewerID: "viewer-epoch", pauseRetryDuration: .milliseconds(20))
        model.bind(transport: transport, sessionID: "session-1", profile: "default", generation: 1)
        await model.takeControl()
        #expect(model.controlling && model.epoch == 5 && model.state == .taking && model.mode == .fullScreen)

        // If the host plugin reloads and restarts epoch at 0 while the viewer is open, reconcile cleanly.
        await transport.enqueueFrame(.update(watching(frameID: "reloaded-frame", jpeg: Self.frameB, epoch: 0)))
        try await waitUntil { model.latestFrameJPEG == Self.frameB && model.frameID == "reloaded-frame" }
        #expect(!model.controlling && model.epoch == 0 && model.state == .watching)

        // Transitioning to idle stops the frame loop and keeps subsequent tasks working.
        await transport.enqueueFrame(.update(BrowserWatchUpdate(state: .idle, epoch: 0)))
        try await waitUntil {
            let active = await transport.activeFrames
            return model.state == .idle && active == 0
        }
        #expect(model.epoch == 0 && !model.controlling)

        await model.checkStatus()
        #expect(model.state == .watching && model.epoch == 0 && model.isVisibleInChat)
        model.teardown()
    }

    @Test func privateAndBusyStatesPaceFramePollingInsteadOfTightLooping() async throws {
        let transport = MockWatchTransport()
        let model = BrowserWatchModel(viewerID: "viewer-pace", pauseRetryDuration: .milliseconds(300))
        model.bind(transport: transport, sessionID: "session-1", profile: "default", generation: 1)
        model.setMode(.inline)
        try await waitUntil { await transport.frameCallCount >= 1 }

        await transport.enqueueFrame(.update(BrowserWatchUpdate(state: .private, origin: "https://pay.example", canTakeControl: true)))
        try await waitUntil { model.state == .private }
        let countAtPrivate = await transport.frameCallCount
        try await Task.sleep(for: .milliseconds(120))
        // Still sleeping in the 300ms pause window — no tight-loop retry yet.
        #expect(await transport.frameCallCount == countAtPrivate)
        model.teardown()
        try await waitUntil { await transport.activeFrames == 0 }
    }

    @Test func navigationAndInputShareSerialQueueAndCoalesceScrolls() async throws {
        let transport = MockWatchTransport(
            take: [.update(taking(epoch: 1))],
            input: [
                .update(taking(epoch: 1)),
                .update(taking(epoch: 1))
            ],
            back: [.update(taking(epoch: 1))],
            reload: [.update(taking(epoch: 1))]
        )
        let model = BrowserWatchModel(viewerID: "viewer-serial")
        model.bind(transport: transport, sessionID: "session-1", profile: "default", generation: 1)
        await model.takeControl()
        #expect(model.controlling && model.epoch == 1)

        // Start a first input, then queue two waiting scrolls — the two waiting scrolls coalesce into one!
        let tapFirst = Task { await model.sendInput(.tap(x: 0.1, y: 0.1)) }
        let scrollA = Task { await model.sendInput(.scroll(x: 0.5, y: 0.5, dx: 0, dy: 40)) }
        let scrollB = Task { await model.sendInput(.scroll(x: 0.5, y: 0.5, dx: 0, dy: 60)) }
        let (tapOK, aOK, bOK) = await (tapFirst.value, scrollA.value, scrollB.value)
        #expect(tapOK && aOK && bOK)

        let inputs: [BrowserWatchInput] = (await transport.calls).compactMap {
            if case .input(let input, _) = $0 { return input }
            return nil
        }
        #expect(inputs == [.tap(x: 0.1, y: 0.1), .scroll(x: 0.5, y: 0.5, dx: 0, dy: 100)])

        // While a tap is in flight on the transport, queue a waiting tap, then Back, then Reload:
        // Back drops the unstarted waiting tap, while Reload preserves Back in strict FIFO order.
        let inFlightTap = Task { await model.sendInput(.tap(x: 0.2, y: 0.2)) }
        try await waitUntil {
            (await transport.calls).contains(.input(.tap(x: 0.2, y: 0.2), epoch: 1))
        }
        let droppedTap = Task { await model.sendInput(.tap(x: 0.9, y: 0.9)) }
        await Task.yield()
        let backOp = Task { await model.goBack() }
        await Task.yield()
        let reloadOp = Task { await model.reload() }
        await Task.yield()
        await transport.enqueueInput(.update(taking(epoch: 1)))

        let inFlightRan = await inFlightTap.value
        let droppedRan = await droppedTap.value
        await backOp.value
        await reloadOp.value
        #expect(inFlightRan && !droppedRan)
        let tail = (await transport.calls).suffix(3)
        #expect(Array(tail) == [.input(.tap(x: 0.2, y: 0.2), epoch: 1), .back(epoch: 1), .reload(epoch: 1)])
        #expect(model.controlling && model.epoch == 1)
        model.teardown()
    }

    @Test func unavailableErrorResetsEpochForPluginReload() async throws {
        let transport = MockWatchTransport(
            status: [.error(.unavailable), .update(watching(epoch: 0))],
            take: [.update(taking(epoch: 5))]
        )
        let model = BrowserWatchModel(viewerID: "viewer-reload")
        model.bind(transport: transport, sessionID: "session-1", profile: "default", generation: 1)
        await model.takeControl()
        #expect(model.epoch == 5)
        model.setMode(.collapsed)
        await model.checkStatus()
        #expect(model.state == .unavailable && model.epoch == 0 && !model.controlling)

        // After a plugin reload restarting epoch at 0, watching updates are accepted cleanly.
        await model.checkStatus()
        #expect(model.state == .watching && model.epoch == 0 && model.isVisibleInChat)
        model.teardown()
    }

    @Test func chatLeavePreservesFullScreenCoverAndCollapsesInline() {
        let chat = ChatModel()
        chat.browserWatch.setMode(.fullScreen)
        chat.leave()
        // On iOS, presenting .fullScreenCover hides the underlying ChatScreen; leave() must not dismiss it.
        #expect(chat.browserWatch.mode == .fullScreen)

        chat.browserWatch.setMode(.inline)
        chat.leave()
        #expect(chat.browserWatch.mode == .collapsed)
        chat.browserWatch.teardown()
    }

    @Test func handBackConnectionFailureRestartsObservationToReconcileState() async throws {
        let transport = MockWatchTransport(
            take: [.update(taking(epoch: 2))],
            handBack: [.error(.unavailable)]
        )
        let model = BrowserWatchModel(viewerID: "viewer-handback-drop")
        model.bind(transport: transport, sessionID: "session-1", profile: "default", generation: 1)
        await model.takeControl()
        #expect(model.controlling && model.mode == .fullScreen)

        // Connection drops mid-handBack: observation resumes automatically to reconcile host state
        // without automatically retrying handBack.
        await model.handBack()
        #expect(model.isReconnecting)
        await transport.enqueueFrame(.update(watching(frameID: "frame-after", jpeg: Self.frameB, epoch: 3)))
        try await waitUntil {
            !model.isReconnecting && model.state == .watching && model.latestFrameJPEG == Self.frameB && !model.controlling
        }
        let handBackCount = (await transport.calls).filter { if case .handBack = $0 { true } else { false } }.count
        #expect(handBackCount == 1)
        model.teardown()
        try await waitUntil { await transport.activeFrames == 0 }
    }

    @Test func browserNarrationAbsorbsOnlyActiveBrowserTurnAndPreservesCarriedOnReply() async throws {
        let transport = MockWatchTransport(status: [.update(watching(epoch: 1))])
        let chat = ChatModel()
        chat.browserWatch.bind(transport: transport, sessionID: "session-narration", profile: "default", generation: 1)
        await chat.browserWatch.checkStatus()
        chat.browserWatch.setMode(.inline)
        #expect(chat.browserWatch.isVisibleInChat)

        func botTexts() -> [String] {
            chat.transcript.compactMap { item in
                if case .bot(_, let text) = item { return text }
                return nil
            }
        }

        // Turn 1 uses a browser tool: interim narration moves to the footer and hides from transcript.
        var turn = LiveTurn()
        turn.apply(.started)
        turn.apply(.tool("browser_exec"))
        turn.apply(.text("Checking schedule"))
        chat.setLiveTurnForTesting(turn, working: true)
        #expect(chat.absorbsLiveBrowserNarration)
        #expect(chat.browserWatchActivity?.notes == ["Checking schedule"])
        #expect(botTexts().isEmpty)

        // Turn 1 ends while a queued follow-up keeps `doing.isAtWork` true: settled reply
        // must immediately return to the transcript instead of staying inside the footer.
        turn.apply(.finished(reply: "Found two options.", outcome: .complete))
        chat.setLiveTurnForTesting(turn, working: true)
        #expect(!chat.absorbsLiveBrowserNarration)
        #expect(botTexts() == ["Found two options."])

        // Turn 1 fully at rest.
        chat.setLiveTurnForTesting(turn, working: false)
        #expect(!chat.absorbsLiveBrowserNarration)
        #expect(botTexts() == ["Found two options."])

        // Carried-on follow-up with no browser tool yet: card stays inline, nothing is swallowed.
        turn.carryOn()
        turn.apply(.text("Summarizing"))
        chat.setLiveTurnForTesting(turn, working: true)
        #expect(!chat.absorbsLiveBrowserNarration)
        #expect(botTexts() == ["Found two options.", "Summarizing"])

        // Carried-on follow-up invokes a browser tool: only the carried-on slice is absorbed;
        // the earlier completed reply stays visible in the transcript.
        turn.apply(.tool("browser_click"))
        turn.apply(.text("Opening details"))
        chat.setLiveTurnForTesting(turn, working: true)
        #expect(chat.absorbsLiveBrowserNarration)
        #expect(chat.browserWatchActivity?.notes == ["Summarizing", "Opening details"])
        #expect(botTexts() == ["Found two options."])

        // Brand-new non-browser turn with the stale inline card still open: never absorbed.
        var plainTurn = LiveTurn()
        plainTurn.apply(.started)
        plainTurn.apply(.text("Here is a plain summary."))
        chat.setLiveTurnForTesting(plainTurn, working: true)
        #expect(!chat.absorbsLiveBrowserNarration)
        #expect(chat.browserWatchActivity == nil)
        #expect(botTexts() == ["Here is a plain summary."])

        chat.browserWatch.teardown()
    }
}
