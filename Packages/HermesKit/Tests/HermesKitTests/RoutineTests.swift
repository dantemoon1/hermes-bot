import Foundation
import Testing
@testable import HermesKit

@Suite(.timeLimit(.minutes(1)))
struct RoutineTests {
    private static let list = #"{"success":true,"scoped":"garden","jobs":[{"job_id":"a","name":"Watering","enabled":true,"schedule":"every 30m"}]}"#

    @Test func schedulerTimesAndFailuresAreReadWithoutGuessing() throws {
        let row = try JSONDecoder().decode(Routine.self, from: Data(#"""
        {"job_id":"a","schedule":"0 7 * * *","timezone":"America/Chicago","enabled":true,
         "skills":["Calendar","Weather"],"next_run_at":"2026-12-12T07:00:00-06:00",
         "last_run_at":"2026-12-11T07:00:01.123456-06:00","last_status":"delivery_failed"}
        """#.utf8))
        #expect(row.timeZone == "America/Chicago")
        #expect(row.skills == ["Calendar", "Weather"])
        #expect(row.nextRun == (try? Date("2026-12-12T13:00:00Z", strategy: .iso8601)))
        #expect(row.lastRun != nil)
        #expect(row.outcome == .deliveryFailed)

        func read(_ fields: String) throws -> Routine {
            try JSONDecoder().decode(Routine.self, from: Data(#"{"job_id":"x",\#(fields)}"#.utf8))
        }
        #expect(try read(#""enabled":false,"next_run_at":"2026-12-12T07:00:00Z""#).nextRun == nil)
        #expect(try read(#""last_status":"ok","last_fire_error":{"at":"now","detail":"secret"}"#).outcome == .missed)
        #expect(try read(#""last_delivery_unverified":["private"],"last_status":"ok""#).outcome == .deliveryUnconfirmed)
        #expect(try read(#""last_status":"cancelled""#).outcome == .cancelled)
        #expect(try read(#""last_status":"unknown","last_run_at":"invalid""#).outcome == nil)
    }

    @Test func staleOrWrongProfileStopsBeforeTheWrite() async throws {
        let (gateway, endpoint) = try await FakeGateway.start { id, _ in
            let response = id == 1 ? Self.list : Self.list.replacingOccurrences(of: #""scoped":"garden","#, with: "")
            return [#"{"jsonrpc":"2.0","id":\#(id),"result":\#(response)}"#]
        }
        defer { gateway.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "t")
        await client.connect()
        let row = try #require(try await client.routines(of: "garden").first)
        #expect(row.canChange)
        await #expect(throws: GatewayError.self) { try await client.setRoutine(row, enabled: false, of: "books") }
        await #expect(throws: GatewayError.self) { try await client.setRoutine(row, enabled: false, of: "garden") }
        #expect(gateway.params(of: "cron.manage").compactMap { $0["action"] as? String } == ["list", "list"])
    }

    @Test func partialRowsAndLegacyListsNeverProveChanges() async throws {
        let (gateway, endpoint) = try await FakeGateway.start { id, _ in
            let jobs = #"[{"job_id":"a","name":"[bot:garden] Watering","enabled":true},{"job_id":"dup"},{"job_id":"dup"},{"job_id":"b","name":"[bot:books] Private"}]"#
            return [#"{"jsonrpc":"2.0","id":\#(id),"result":{"success":true,"scoped":true,"jobs":\#(jobs)}}"#]
        }
        defer { gateway.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "t")
        await client.connect()
        let rows = try await client.routines(of: "garden")
        #expect(rows.map(\.name) == ["Watering"])
        #expect(rows.first?.canChange == false)
        await #expect(throws: GatewayError.self) { try await client.routines(of: "garden", requireComplete: true) }
    }

    @Test func aListShapedReplyDoesNotConfirmAPause() async throws {
        let (gateway, endpoint) = try await FakeGateway.start { id, _ in
            [#"{"jsonrpc":"2.0","id":\#(id),"result":\#(Self.list)}"#]
        }
        defer { gateway.stop() }
        let client = GatewayClient(endpoint: endpoint, token: "t")
        await client.connect()
        let row = try #require(try await client.routines(of: "garden").first)
        await #expect(throws: GatewayError.self) { try await client.setRoutine(row, enabled: false, of: "garden") }
        let calls = gateway.params(of: "cron.manage")
        #expect(calls.compactMap { $0["action"] as? String } == ["list", "list", "pause"])
        #expect(calls.last?["name"] as? String == "a")
        #expect(calls.last?["profile"] as? String == "garden")
    }
}
