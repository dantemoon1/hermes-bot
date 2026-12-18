import Testing
@testable import Hermes_Bot

@MainActor
struct SampleCrewTests {
    @Test func theDecisionIsExplicitAndShared() {
        let crew = SampleCrew()
        crew.ask(.trips, words: "send the note")
        crew.confirm()
        #expect(crew.stay == .deciding)
        #expect(!crew.preview(.trips).contains("4829"))
        crew.read.insert(.inbox)
        crew.decide(send: true)
        #expect(crew.stay == .asking)
        crew.decide(send: false)
        #expect(crew.stay == .asking)
        crew.confirm()
        #expect(crew.stay == .confirmed)
        #expect(crew.preview(.trips).contains("4829"))
        #expect(crew.preview(.inbox).contains("4829"))
        #expect(!crew.read.contains(.inbox))
        crew.decide(send: true)
        crew.confirm()
        #expect(crew.messages[.trips]?.filter { $0 == .trip }.count == 1)
    }

    @Test func decliningNeverConfirms() {
        let crew = SampleCrew()
        crew.decide(send: false)
        crew.confirm()
        crew.decide(send: true)
        #expect(crew.stay == .skipped)
        #expect(crew.preview(.inbox).contains("draft"))
        crew.ask(.hermie, words: "Where is my key?")
        #expect(!crew.preview(.hermie).contains("4829"))
        #expect(crew.messages[.trips]?.last == .trip)
    }

    @Test func newSampleStartsClean() {
        let first = SampleCrew()
        first.drafts[.inbox] = "draft"
        first.morningForecast = false
        first.decide(send: true)
        let next = SampleCrew()
        first.confirm()
        #expect(first.preview(.hermie).contains("paused"))
        #expect(next.stay == .deciding)
        #expect(next.drafts.isEmpty)
        #expect(next.morningForecast)
        #expect(next.messages[.trips]?.last == .choice)
        #expect(next.read.isEmpty)
    }

    @Test func oneChatKeepsItsOwnDraft() {
        let crew = SampleCrew()
        crew.drafts[.trips] = "Departure"
        let initial = crew.messages
        crew.ask(.packing, words: "   ")
        #expect(crew.messages == initial)
        crew.ask(.packing, words: crew.suggestion(.packing))
        #expect(crew.preview(.packing).contains("jacket"))
        #expect(crew.drafts[.trips] == "Departure")
        #expect(crew.messages[.trips] == initial[.trips])
    }
}
