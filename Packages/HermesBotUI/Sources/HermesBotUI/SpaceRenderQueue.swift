import Foundation

/// Per window. Only the visible cards need a turn in WebKit. SwiftUI cancels
/// their tasks on snapshot, resize or disappearance. Detail never waits here.
@MainActor
public final class SpaceRenderQueue {
    private var free = 3
    private var waiting: [(UUID, CheckedContinuation<Bool, Never>)] = []

    public init() {}

    public func render(_ body: () async -> Void) async {
        guard !Task.isCancelled else { return }
        if free > 0 {
            free -= 1
        } else {
            let id = UUID()
            let admitted = await withTaskCancellationHandler {
                await withCheckedContinuation { waiting.append((id, $0)) }
            } onCancel: {
                Task { @MainActor in
                    guard let i = self.waiting.firstIndex(where: { $0.0 == id }) else { return }
                    self.waiting.remove(at: i).1.resume(returning: false)
                }
            }
            guard admitted else { return }
        }
        defer {
            if waiting.isEmpty { free += 1 }
            else { waiting.removeFirst().1.resume(returning: true) }
        }
        guard !Task.isCancelled else { return }
        await body()
    }
}
