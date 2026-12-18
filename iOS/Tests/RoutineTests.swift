import Foundation
import HermesKit
import Testing
@testable import Hermes_Bot

@MainActor
struct RoutineTests {
    private func row(_ fields: String) throws -> Routine {
        try JSONDecoder().decode(Routine.self, from: Data(#"{"job_id":"a",\#(fields)}"#.utf8))
    }

    @Test func pausedJobsDontPromiseARunAndCompletedJobsArentPaused() throws {
        let paused = try row(#""enabled":false,"state":"paused","schedule":"every 30m","next_run_at":"2026-12-12T07:00:00Z""#)
        #expect(RoutineWording.when(paused) == "Paused · Every 30 minutes")
        #expect(RoutineWording.last(paused).isEmpty)
        let complete = try row(#""enabled":false,"state":"completed","last_status":"ok""#)
        #expect(RoutineWording.when(complete) == "Finished")
        #expect(RoutineWording.last(complete) == "Ran")
    }

    @Test func deliveryAndExecutionFailuresAreDistinctAndNoErrorLeaks() throws {
        let run = try row(#""last_status":"error","last_error":"secret""#)
        let delivery = try row(#""last_status":"ok","last_delivery_error":"secret""#)
        #expect(RoutineWording.failed(run) && RoutineWording.failed(delivery))
        #expect(RoutineWording.last(run) == "Couldn’t run")
        #expect(RoutineWording.last(delivery) == "Couldn’t deliver")
        let next = try row(#""schedule":"every 30m","next_run_at":"2026-12-12T07:00:00.512+00:00""#)
        #expect(RoutineWording.when(next).hasPrefix("Every 30 minutes · Next "))
    }
}
