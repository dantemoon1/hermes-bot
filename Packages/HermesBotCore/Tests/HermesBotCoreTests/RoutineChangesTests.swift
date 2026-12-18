import Foundation
import HermesKit
import PretendGateway
import Testing
@testable import HermesBotCore

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct RoutineChangesTests {
    @Test func onlyExactRoutineReferencesAreFolded() {
        for bad in ["", "unknown", "@file:secret", "a\nb", "a.1", String(repeating: "x", count: 129)] {
            #expect(ChatRequest.split(ChatRequest.routine(bad).message("Run once")) == nil)
        }
        let message = ChatRequest.routine("abc-1_q").message("Run once")
        #expect(ChatRequest.split(message.replacingOccurrences(of: "this profile", with: "any profile")) == nil)
        #expect(ChatRequest.split("Please explain " + message) == nil)
        #expect(ChatRequest.preview("[Hermie Routine] my own words") == "[Hermie Routine] my own words")
    }

    @Test func storedRoutineRequestsFoldWithoutThePlugin() {
        let create = "[Hermie Routine] Ask for any missing details before scheduling on this profile. Verify the saved schedule before confirming when it will run."
        let existing = "[Hermie Routine] Use routine ID r1 on this profile only. Report the result or next step in plain language. Verify any schedule before confirming it."
        for (request, note) in [(ChatRequest.newRoutine, create), (.routine("r1"), existing)] {
            let stored = note + "\n\nMy own words"
            #expect(ChatRequest.split(stored)?.request == request)
            #expect(ChatRequest.preview(stored) == "My own words")
            #expect(ChatRequest.preview(String(stored.prefix(70))) == "Routine")
            #expect(ChatRequest.split(note + " Edited.\n\nMy own words") == nil)
        }
        #expect(ChatRequest.newRoutine.message("Please help").contains("Verify the saved schedule"))
    }

    @Test func undoRetainsOnlyEditableWordsInTheComposer() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let target = ChatTarget(bot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        let request = ChatRequest.routine("r1")
        #expect(request.title(for: bot, in: roster) == "Routine")
        _ = await roster.routines(of: bot)
        #expect(request.title(for: bot, in: roster) == "Morning brief")
        chat.draft = request.message("A quick question")
        try #require(chat.send(to: target, through: roster))
        await chat.settled()
        chat.undo(target, through: roster)
        await chat.settled()
        let field = chat.draftText(for: target)
        #expect(field.wrappedValue == "A quick question")
        field.wrappedValue = "When will this run?"
        #expect(chat.draft == request.message("When will this run?"))
        field.wrappedValue = ""
        #expect(!chat.send(to: target, through: roster))
        #expect(chat.draftReference(for: target)?.request == request)
        chat.draft = SpaceRequest.ask("/a.html").message("Check the forecast")
        #expect(field.wrappedValue == "Check the forecast")
        field.wrappedValue = "What about tomorrow?"
        #expect(chat.draft == SpaceRequest.ask("/a.html").message("What about tomorrow?"))
    }

    @Test func runningOncePreservesBothCheckInsAndTheFinalResult() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let jobs = try #require(await roster.routines(of: bot))
        let text = try #require(jobs.first?.request(in: bot, run: true))
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        chat.suggest(text)
        try #require(chat.send(to: bot, through: roster))
        await chat.settled()
        let messages = chat.items.compactMap { item -> String? in
            if case .bot(_, let words) = item { return words }
            return nil
        }
        #expect(messages.suffix(3) == ["I’m checking today’s plans.",
                                       "I’m checking the forecast for your walk home.",
                                       "Your dentist appointment is at 3:30. Take an umbrella for the walk home."])
        #expect(chat.draft.isEmpty)
    }

    @Test func pauseResumeAndRunDraftStayOnTheOwningProfile() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let other = try #require(roster.bots.first(where: { !$0.isDefault }))
        let rows = try #require(await roster.routines(of: bot))
        let job = try #require(rows.first)
        #expect(job.isEnabled && job.canChange)
        #expect(job.skills == ["Calendar"])
        #expect(job.outcome == .completed)
        #expect(rows.contains { $0.outcome == .failed })
        #expect(job.request(in: other, run: true) == nil)
        let text = try #require(job.request(in: bot, run: true))
        #expect(text.contains(job.id))
        #expect(roster.routineTitles[bot.id]?[job.id] == job.shownName)
        for run in [true, false] {
            let message = try #require(job.request(in: bot, run: run))
            let draft = try #require(ChatRequest.split(message))
            #expect(draft.request == .routine(job.id))
            #expect(!draft.body.contains(job.id))
            #expect(!message.contains(job.name))
            let edit = "What happens next?\n\nPlease explain in detail."
            let edited = draft.request.message(edit)
            #expect(ChatRequest.split(edited)?.body == edit)
            #expect(ChatRequest.preview(edited) == edit)
            #expect(ChatRequest.preview(String(edited.prefix(70))) == "Routine")
            #expect(ChatFind.shownBlocks(of: .user(id: 1, text: edited), in: ChatModel())?.first?.raw == edit)
        }
        let chat = roster.chat(for: bot)
        chat.draft = "half written"
        chat.suggest(text)
        #expect(chat.draft == "half written")
        #expect(!chat.isWorking)

        let load = roster.loadCount
        #expect(await roster.toggleRoutine(job, of: other, in: load) == false)
        #expect(await roster.toggleRoutine(job, of: bot, in: load - 1) == false)
        #expect(await roster.toggleRoutine(job, of: bot, in: load))
        #expect(roster.routineRevision(for: bot.id) == 1)
        #expect(roster.routineRevision(for: other.id) == 0)
        let paused = try #require(await roster.routines(of: bot)?.first)
        #expect(!paused.isEnabled)
        #expect(paused.nextRun == nil)
        #expect(await roster.toggleRoutine(job, of: bot, in: load) == false)
        #expect(await roster.toggleRoutine(paused, of: bot, in: load))
        #expect(await roster.routines(of: bot)?.first?.isEnabled == true)
        #expect(chat.notes.isEmpty)
    }

    @Test func aConfirmedChangeIsPlacedUnderTheReplyOnce() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        let history = RoutineChanges()
        await history.read(bot, in: roster, afterTurn: false)
        chat.draft = "Pause my morning routine"
        try #require(chat.send(to: bot, through: roster))
        await chat.settled()
        await history.read(bot, in: roster, afterTurn: true)
        await history.read(bot, in: roster, afterTurn: true)
        #expect(chat.notes.map(\.text) == ["Morning brief paused"])
        #expect(chat.notes.last?.after == chat.items.last?.id)
    }

    @Test func routineReceiptsIgnoreTicksAndDescribeScheduleChanges() throws {
        func row(_ schedule: String, _ result: String) throws -> Routine {
            let json = #"{"job_id":"a","name":"Brief","schedule":"\#(schedule)","last_status":"\#(result)"}"#
            return try JSONDecoder().decode(Routine.self, from: Data(json.utf8))
        }
        let before = try row("every 30m", "ok")
        let later = try row("every 30m", "error")
        let changed = try row("every 1h", "ok")
        #expect(RoutineChanges.receipt(before: [before], after: [later]) == nil)
        #expect(RoutineChanges.receipt(before: [before], after: [changed]) == "Brief updated · Every hour")
        #expect(RoutineChanges.receipt(before: [], after: [before]) == "Brief scheduled · Every 30 minutes")
        #expect(RoutineChanges.receipt(before: [changed], after: []) == "Brief removed")
        #expect(RoutineChanges.mayHaveChanged([.activity(id: 7, tools: ["cronjob_manage"]), .bot(id: 8, text: "Done")]))
        #expect(!RoutineChanges.mayHaveChanged([.activity(id: 1, tools: ["cronjob"]), .user(id: 2, text: "Hello")]))
    }
}
