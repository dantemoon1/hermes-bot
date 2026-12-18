import Foundation
import Testing
@testable import HermesBotUI

@MainActor
struct SpaceRenderQueueTests {
    @Test func cancellationReturnsASlotAndSkipsWaitingCards() async throws {
        let queue = SpaceRenderQueue()
        var running = Set<Int>()
        var peak = 0
        var started: [Int] = []
        func start(_ id: Int) -> Task<Void, Never> {
            Task {
                await queue.render {
                    started.append(id)
                    running.insert(id)
                    defer { running.remove(id) }
                    peak = max(peak, running.count)
                    try? await Task.sleep(for: .seconds(10))
                }
            }
        }
        let cards = (0..<3).map(start)
        defer { cards.forEach { $0.cancel() } }
        for _ in 0..<100 where running.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
        try #require(running.count == 3)
        let skipped = start(3)
        let next = start(4)
        defer { next.cancel() }
        await Task.yield()
        skipped.cancel()
        await skipped.value
        cards[0].cancel()
        for _ in 0..<100 where !running.contains(4) { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!started.contains(3))
        #expect(running == [1, 2, 4])
        #expect(peak == 3)
    }
}
