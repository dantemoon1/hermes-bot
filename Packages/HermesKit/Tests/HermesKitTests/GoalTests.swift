import Foundation
import Testing
@testable import HermesKit

struct GoalTests {
    private func read(_ json: String) throws -> GoalSnapshot {
        try GoalSnapshot(JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)), method: "session.control.read")
    }

    @Test func onlyAnExplicitlyEmptySnapshotAllowsCreation() throws {
        #expect(try read(#"{"control":{"goal":null,"revision":""}}"#).goal == nil)
        for malformed in [#"{}"#, #"{"control":{"goal":{"title":"Archived","status":"cleared"},"revision":"abc"}}"#, #"{"control":{"revision":""}}"#, #"{"control":{"goal":null}}"#,
                          #"{"control":{"goal":{"title":" ","status":"active"},"revision":"abc"}}"#,
                          #"{"control":{"goal":{"title":"saved","status":"paused"},"revision":""}}"#] {
            #expect(throws: GatewayError.self) { try read(malformed) }
        }
    }

    @Test func anUnrelatedHeartbeatCanChangeWithoutAuthorizingAnotherGoalTurn() throws {
        func snapshot(_ revision: String, turns: Int = 2, gate: String = "check", created: Int = 5) throws -> GoalSnapshot {
            try GoalSnapshot(.object(["control": .object([
                "revision": .string(revision), "goal": .object([
                    "status": .string("active"), "title": .string("Fares"),
                    "turns_used": .number(Double(turns)), "created_at": .number(Double(created)),
                    "gates": .array([.object(["command": .string(gate)])])
                ])
            ])]), method: "session.control.read")
        }
        let saved = try snapshot("start")
        #expect(try snapshot("heartbeat").permitsDelivery(of: saved))
        #expect(try !snapshot("advanced", turns: 3).permitsDelivery(of: saved))
        #expect(try !snapshot("replaced", created: 6).permitsDelivery(of: saved))
        #expect(try !snapshot("edited", gate: "new").permitsDelivery(of: saved))
    }

    @Test func projectsStateAndBudgetWithoutEstimatingProgress() throws {
        let snapshot = try read(#"""
        {"control":{"goal":{"status":"active","title":"Check fares","created_at":15.5,
          "turns_used":3,"max_turns":20,"last_reason":"Old reason",
          "wait_barrier":{"type":"session","target":"private","reason":"Waiting on a quote"}},
          "revision":"abc"}}
        """#)
        let goal = try #require(snapshot.goal)
        #expect(goal.status == .waiting)
        #expect(goal.reason == "Waiting on a quote")
        #expect(goal.turns == 3 && goal.limit == 20)
        #expect(goal.created == 15.5)
        let future = try read(#"{"control":{"goal":{"title":"New","status":"deferred","turns_used":-1,"max_turns":0},"revision":"xyz"}}"#)
        #expect(future.goal?.status == .unknown)
        #expect(future.goal?.turns == nil && future.goal?.limit == nil)
    }

    @Test func pausingKeepsTheLastReportUnlessHermesExplainsThePause() throws {
        for pause in [JSONValue.null, .string(""), .string("user-paused"), .string("No turns left")] {
            let row: JSONValue = .object(["title": .string("Compare fares"), "status": .string("paused"),
                                          "last_reason": .string("Best fare is $612"), "paused_reason": pause])
            let response: JSONValue = .object(["control": .object(["revision": .string("r1"), "goal": row])])
            let snapshot = try GoalSnapshot(response, method: "session.control")
            #expect(snapshot.goal?.status == .paused)
            #expect(snapshot.goal?.reason == (pause == .string("No turns left") ? "No turns left" : "Best fare is $612"))
        }
    }
}
