#if DEBUG
import Foundation
import Testing
@testable import HermesBotUI

@MainActor struct ReplyUsageTests {
    @Test func disabledInOrdinarySessions() {
        #expect(ReplyUsage.session == nil)
    }

    @Test func countsVisitedCardsAndEngagedVisitsNotTapsOrRenderPasses() {
        var snapshots = [[String: ReplyUsage.Tally]]()
        let usage = ReplyUsage { snapshots.append($0) }
        let visit = ReplyVisit(.card(.products), usage: usage)
        #expect(snapshots.isEmpty)
        visit.shown()
        visit.shown()
        for _ in 0..<20 { visit.interact() }
        visit.shown()
        ReplyVisit(.card(.products), usage: usage).shown()
        #expect(snapshots.count == 3)
        #expect(snapshots.last == ["products": .init(shown: 2, interacted: 1)])
    }

    @Test func quickTapAndClosedSchema() throws {
        let usage = ReplyUsage { _ in }
        let kinds = ReplyPresentation.allCases.map(ReplyKind.card) + [.image, .gallery, .pdf]
        for kind in kinds {
            let visit = ReplyVisit(kind, usage: usage)
            visit.interact()
            visit.shown()
            visit.interact()
        }
        let bytes = try JSONEncoder().encode(usage.totals)
        let report = try JSONDecoder().decode([String: [String: Int]].self, from: bytes)
        #expect(Set(report.keys) == ["compare", "trend", "metrics", "timeline", "products", "places",
                                     "email", "schedule", "reservation", "purchase", "image", "pdf", "gallery"])
        #expect(report.values.allSatisfy { $0 == ["shown": 1, "interacted": 1] })
    }
}
#endif
