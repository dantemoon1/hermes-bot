import CryptoKit
import Foundation
import HermesKit
import PretendGateway
import Testing
@testable import HermesBotCore

@MainActor
struct SpacesTests {
    @Test func sharedPinsFollowTheirOwnerAcrossReloadAndPreserveOtherNotes() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        roster.isLookedAt = false
        await roster.load()
        let bot = try #require(roster.mainBot)
        let load = roster.loadCount
        let panel = try #require(bot.spacePanels.first)
        #expect(roster.spacePanels.count == 3)
        let added = try #require(SpacePanel(botID: bot.id, path: "/demo/forecast.html", title: "Weather"))
        #expect(await roster.keepPanel(added, adding: true, in: load - 1) == false)
        let originalRead = try #require(bot.uiMeta["hermes-bot"]?["read"])
        #expect(await roster.keepPanel(added, adding: true, in: load))
        #expect(try await roster.panelSource(added, in: load).contains("Lisbon"))
        let otherDevice = RosterModel(gateway: (gateway.address, "demo"))
        otherDevice.isLookedAt = false
        await otherDevice.load()
        #expect(otherDevice.spacePanels.count == 4)
        #expect(otherDevice.mainBot?.spacePanels.count == 2)
        #expect(await otherDevice.keepPanel(panel, adding: false, in: otherDevice.loadCount))
        #expect(await roster.keepPanel(added, adding: false, in: load))
        #expect(roster.mainBot?.spacePanels.isEmpty == true)
        #expect(roster.mainBot?.uiMeta["hermes-bot"]?["read"] == originalRead)
        #expect(roster.spacePanels.contains { $0.botID == "trips" && $0.path == added.path })
        await #expect(throws: CancellationError.self) { try await roster.panelSource(added, in: load) }
        #expect(try await roster.file(at: panel.path, from: bot).data.count > 0)
    }

    @Test func aRewriteIsVisibleWithoutReadingTheChatOrTouchingOtherPanels() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        roster.isLookedAt = false
        await roster.load()
        let bot = try #require(roster.mainBot)
        let load = roster.loadCount
        let panel = try #require(bot.spacePanels.first)
        let books = try #require(roster.spacePanels.first { $0.botID == "books" })
        let mark = roster.readMark(of: bot.id)
        let before = try await roster.panelSource(panel, in: load)
        let shelf = try await roster.panelSource(books, in: load)
        #expect(roster.readMark(of: bot.id) == mark)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        chat.draft = "Update /demo/rest.html with movement first"
        #expect(chat.send(to: bot, through: roster))
        await chat.settled()
        let after = try await roster.panelSource(panel, in: load)
        #expect(after != before && after.contains("show(true)\n</script>"))
        #expect(try await roster.panelSource(books, in: load) == shelf)
        await #expect(throws: CancellationError.self) { try await roster.panelSource(books, in: load - 1) }
    }

    @Test func malformedPinsAreIgnoredAndUnknownNotesSurvive() throws {
        for invalid in ["../../other.html", "http://example.org/a.html", "page.html\n", "page.js", "@file:n.html"] {
            #expect(SpacePanel(botID: "a", path: invalid, title: "Invalid") == nil)
        }
        let valid = try #require(SpacePanel(botID: "a", path: "/demo/home.html", title: "Home"))
        var notes: [String: JSONValue] = ["other": .bool(true), "spaces": .object(["bad": .null])]
        NotesChange(panel: .init(panel: valid, adding: true)).apply(to: &notes)
        #expect(SpacePanel.read(.object(notes), botID: "a").map(\.id) == [valid.id])
        NotesChange(panel: .init(panel: valid, adding: false)).apply(to: &notes)
        #expect(notes == ["other": .bool(true), "spaces": .object(["bad": .null])])
    }

    @Test func undoLeavesANewerSaveForTheSameFileAlone() throws {
        let old = try #require(SpacePanel(botID: "a", path: "/demo/home.html", title: "Home"))
        let newer = try #require(SpacePanel(botID: "a", path: old.path, title: old.title,
                                            saved: old.saved.addingTimeInterval(1)))
        var notes: [String: JSONValue] = [:]
        SpacePanel.Change(panel: newer, adding: true).apply(to: &notes)
        SpacePanel.Change(panel: old, adding: false).apply(to: &notes)
        #expect(SpacePanel.read(.object(notes), botID: "a") == [newer])
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SpaceSendTests {
    private func open(_ gateway: Pretend) async throws -> (RosterModel, Bot, ChatModel) {
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        roster.isLookedAt = false
        await roster.load()
        let bot = try #require(roster.mainBot)
        let chat = roster.chat(for: bot)
        await chat.load(bot, from: roster)
        return (roster, bot, chat)
    }

    private let build = SpaceRequest.build.message("Chicago weather")

    @Test func currentSpaceRequestsFoldInstructionsAndPreserveTheQuestion() throws {
        for request in [SpaceRequest.build, .ask("/a.html"), .schedule("/a.html"), .redesign("/a.html")] {
            let question = "How did you do that?\n\nShow the code."
            let message = request.message(question)
            #expect(ChatRequest.split(message)?.request == .space(request))
            #expect(ChatRequest.preview(message) == question)
            #expect(ChatRequest.split(message)?.body == question)
            #expect(request.instructions.contains("progress"))
            #expect(request.instructions.contains("verified schedules"))
        }
        #expect(!SpaceRequest.ask("/a.html").instructions.contains("--space-width"))
        #expect(SpaceRequest.schedule("/a.html").instructions.contains("[SILENT]"))
        #expect(SpaceRequest.build.instructions.contains("::preview"))
        #expect(SpaceRequest.build.instructions.contains("deliver=bot-chat"))
        #expect(SpaceRequest.build.instructions.contains("Future runs only"))
    }

    @Test func previewsKeepImplementationOutOfRosterAndCatchUp() {
        let question = SpaceRequest.ask("/demo/rest.html").message("Should I bring an umbrella?")
        #expect(SpaceRequest.preview(question) == "Should I bring an umbrella?")
        #expect(SpaceRequest.preview(String(build.prefix(80))) == "New Space")
        #expect(SpaceRequest.preview(String(question.prefix(80))) == "Space request")
        #expect(SpaceRequest.preview("[Hermie Space] my notes") == "[Hermie Space] my notes")
    }

    @Test func creationSurvivesLeavingAndNeverTouchesTheShareInReview() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let (roster, bot, chat) = try await open(gateway)
        let picture = PickedFile(name: "photo.png", data: Data([1]), type: "image/png", isPicture: true)
        let review = ShareReview(begin: { Issue.record("Submitted the share") }, finish: { _ in Issue.record("Retired the share") })
        try #require(chat.acceptShare("/private text", files: [picture], review: review))
        let before = roster.spacePanels
        try #require(chat.sendSpace(build, creating: true, to: bot, through: roster))
        chat.leave()
        #expect(roster.creatingSpaces.first?.item.subject == SpaceRequest.split(build)?.body)
        #expect(roster.creatingSpaces.first?.item.status == .creating)
        await chat.settled()
        #expect(roster.creatingSpaces.isEmpty)
        let panel = try #require(chat.addedSpace)
        #expect(panel.botID == bot.id)
        #expect(panel.title == "Chicago Weather")
        #expect(roster.spacePanels == [panel] + before)
        #expect(try await roster.panelSource(panel, in: roster.loadCount).contains("Chicago"))
        #expect(chat.draft == "/private text")
        #expect(chat.attachments == [picture])
        #expect(chat.shareReview === review)
        #expect(chat.unsentSpace == nil)
        #expect(chat.latest?.words == build)
        #expect(chat.latest?.hadAttachments == false)
        chat.clearAddedSpace()
        #expect(chat.addedSpace == nil)
        await chat.load(bot, from: roster)
        #expect(chat.addedSpace == nil)
    }

    @Test func ordinarySendsAndEditsCannotAuthorizeAddingEvenWithIdenticalWords() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let (roster, bot, chat) = try await open(gateway)
        let before = roster.spacePanels
        try #require(chat.send(to: bot, through: roster, words: build))
        await chat.settled()
        try #require(chat.sendSpace(build, creating: false, to: bot, through: roster))
        await chat.settled()
        #expect(chat.addedSpace == nil)
        #expect(roster.spacePanels == before)
        try #require(chat.sendSpace("quick without a preview", creating: true, to: bot, through: roster))
        await chat.settled()
        #expect(chat.addedSpace == nil)
        #expect(roster.spacePanels == before)
    }

    @Test func anIdenticalRequestFromAnotherDeviceIsOutsideThisTurn() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let (roster, bot, chat) = try await open(gateway)
        roster.selectedID = nil
        let (other, secondBot, secondChat) = try await open(gateway)
        try #require(secondChat.send(to: secondBot, through: other, words: build))
        await secondChat.settled()
        let previous = try #require(secondChat.styled.values.joined().first(where: { $0.kind == .page })?.raw)
        try #require(chat.sendSpace(build, creating: true, to: bot, through: roster))
        await chat.settled()
        let added = try #require(chat.addedSpace)
        #expect(added.path != previous)
        #expect(!roster.spacePanels.contains(where: { $0.path == previous }))
    }

    @Test func aRefusalKeepsTheRequestApartFromTheComposerAndItsPicks() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let (roster, bot, chat) = try await open(gateway)
        let file = PickedFile(name: "draft.txt", data: Data([1]), type: "text/plain", isPicture: false)
        let review = ShareReview(begin: {}, finish: { _ in })
        try #require(chat.acceptShare("my draft", files: [file], review: review))
        let request = build + " refuse this message"
        try #require(chat.sendSpace(request, creating: true, to: bot, through: roster))
        chat.draft += " edited"
        await chat.settled()
        #expect(chat.draft == "my draft edited")
        #expect(chat.attachments == [file])
        #expect(chat.shareReview === review)
        #expect(chat.spaceCreation?.status == .failed)
        #expect(chat.unsentSpace?.message == request)
        #expect(chat.unsentSpace?.creating == true)
        #expect(chat.unsentSpace?.unconfirmed == false)
        #expect(chat.addedSpace == nil)
        #expect(!chat.sendSpace(build, creating: true, to: bot, through: roster))
        chat.clearUnsentSpace()
        #expect(chat.unsentSpace == nil)
        #expect(chat.sendProblem == nil)
    }

    @Test func aLostAcknowledgementCanOnlyRetireTheSeparateRecoveryCopy() async throws {
        let gateway = try await Pretend(whenBusy: "defer-submit")
        let (roster, bot, chat) = try await open(gateway)
        chat.draft = build
        try #require(chat.sendSpace(build, creating: true, to: bot, through: roster))
        await chat.settled()
        #expect(chat.spaceCreation?.status == .uncertain)
        #expect(chat.unsentSpace?.unconfirmed == true)
        #expect(chat.draft == build)
        _ = try await URLSession.shared.data(from: URL(string: "http://\(gateway.address)/api/publish-submits")!)
        let pending = try #require(chat.unsentSpace)
        #expect(await chat.retrySpace(pending, to: bot, through: roster))
        #expect(!chat.isWorking)
        let tile = try #require(chat.spaceCreation)
        #expect(tile.status == .review)
        chat.dismissCreation(tile.id)
        #expect(roster.creatingSpaces.isEmpty)
        #expect(chat.unsentSpace == nil)
        #expect(chat.addedSpace == nil)
        #expect(chat.draft == build)
    }

    @Test func busyWrongOwnerAndWaitingForADecisionRejectTheRequest() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let (roster, bot, chat) = try await open(gateway)
        let other = try #require(roster.otherBots.first)
        #expect(!chat.sendSpace(build, creating: true, to: other, through: roster))
        try #require(chat.send(to: bot, through: roster, words: "quick but slow"))
        while !chat.canAddToTurn && chat.isWorking { try await Task.sleep(for: .milliseconds(10)) }
        try #require(chat.canAddToTurn)
        #expect(!chat.sendSpace(build, creating: true, to: bot, through: roster))
        chat.stop(bot)
        await chat.settled()
        let question = BotQuestion(id: "a", sessionID: "s", route: .prompt(generation: 1),
                                   kind: .approval(Approval(subject: .command("ls"), choices: [.once, .deny])))
        chat.questions.ask(question, on: try await roster.liveClient())
        #expect(!chat.sendSpace(build, creating: true, to: bot, through: roster))
        #expect(chat.unsentSpace == nil)
        #expect(chat.addedSpace == nil)
    }

    @Test func aSpaceSendNeverTakesALegacyPhotoLeftByAnotherRun() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let (roster, bot, chat) = try await open(gateway)
        let earlier = GatewayClient(endpoint: try #require(GatewayEndpoint(gateway.address)), token: "demo")
        await earlier.connect()
        let open = try await earlier.openChat(try #require(bot.chat), profile: bot.name)
        _ = try await earlier.attachImage(Data([0x89, 0x50, 0x4e, 0x47]), named: "left.png", in: open, profile: bot.name)
        await earlier.disconnect()
        try #require(chat.sendSpace(build, creating: true, to: bot, through: roster))
        await chat.settled()
        #expect(chat.latest?.words == build)
        #expect(chat.latest?.hadAttachments == false)
        #expect(chat.addedSpace != nil)
    }

    @Test func aRemoteTurnIsNotInterruptedOrJoined() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let (roster, bot, chat) = try await open(gateway)
        let (other, secondBot, secondChat) = try await open(gateway)
        try #require(secondChat.send(to: secondBot, through: other, words: "quick but slow"))
        while secondChat.isWaitingForWords { try await Task.sleep(for: .milliseconds(10)) }
        try #require(secondChat.isWorking)
        try #require(chat.sendSpace(build, creating: true, to: bot, through: roster))
        await chat.settled()
        #expect(chat.unsentSpace?.unconfirmed == false)
        #expect(chat.addedSpace == nil)
        #expect(secondChat.isWorking)
        #expect(chat.unsentSpace?.reason?.contains("still working") == true)
        secondChat.stop(secondBot)
        await secondChat.settled()
        #expect(secondChat.latest?.words == "quick but slow")
    }

    @Test func stoppingBeforeCreationStartsLeavesNoFailureOrRetry() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let (roster, bot, chat) = try await open(gateway)
        chat.draft = "Keep my draft"
        try #require(chat.sendSpace(build, creating: true, to: bot, through: roster))
        chat.stop(bot)
        await chat.settled()
        #expect(chat.draft == "Keep my draft")
        #expect(chat.unsentSpace == nil)
        #expect(chat.sendProblem == nil)
        #expect(chat.addedSpace == nil)
        #expect(roster.creatingSpaces.isEmpty)
    }

    @Test func aStoppedCreationAndAnAbandonedChatCannotAddAnything() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let (roster, bot, chat) = try await open(gateway)
        let before = roster.spacePanels
        try #require(chat.sendSpace(build + " slow", creating: true, to: bot, through: roster))
        while chat.isWaitingForWords { try await Task.sleep(for: .milliseconds(10)) }
        chat.stop(bot)
        await chat.settled()
        #expect(chat.addedSpace == nil)
        #expect(roster.spacePanels == before)
        #expect(chat.spaceCreation == nil)
        #expect(chat.unsentSpace == nil)
        chat.abandon()
        #expect(roster.creatingSpaces.isEmpty)
        #expect(!chat.sendSpace(build, creating: true, to: bot, through: roster))
    }

    @Test func anExistingBookmarkOnAnotherDeviceKeepsItsTitleAndSaveDate() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let (roster, bot, chat) = try await open(gateway)
        let (other, _, _) = try await open(gateway)
        let panel = try #require(SpacePanel(botID: bot.id, path: "/demo/forecast.html", title: "My title"))
        try #require(await other.keepPanel(panel, adding: true, in: other.loadCount))
        #expect(await roster.keepNewSpace(at: panel.path, for: bot, in: roster.loadCount) == nil)
        try #require(chat.sendSpace("quick html weather", creating: true, to: bot, through: roster))
        await chat.settled()
        #expect(chat.addedSpace == nil)
        #expect(roster.spacePanels.contains(panel))
        #expect(await roster.keepNewSpace(at: "/missing.html", for: bot, in: roster.loadCount) == nil)
        #expect(await roster.keepNewSpace(at: "/demo/books.html", for: bot, in: roster.loadCount - 1) == nil)
    }

    @Test func onlyOneMatchingVisiblePreviewCanBeSaved() {
        let page = #"::preview{file="/demo/forecast.html"}"#
        let request = ChatMessage(id: 2, role: "user", text: build)
        let answer = ChatMessage(id: 3, role: "assistant", text: page)
        let earlier = ChatMessage(id: 1, role: "assistant", text: page)
        func path(_ rows: [ChatMessage], reply: String = page) -> String? {
            SpacePanel.preview(for: build, after: 1, reply: reply, in: rows)
        }
        #expect(path([earlier, request, answer]) == "/demo/forecast.html")
        #expect(path([earlier, request]) == nil)
        #expect(path([request, answer], reply: page + "\n\n" + page) == nil)
        #expect(path([request, answer], reply: #"::preview{file="/demo/rest.html"}"#) == nil)
        #expect(path([request, answer, ChatMessage(id: 4, role: "assistant", text: page)]) == nil)
        #expect(path([request, ChatMessage(id: 3, role: "assistant", text: page, displayKind: "hidden")]) == nil)
        #expect(path([request, ChatMessage(id: 3, role: "assistant", text: page, toolCalls: ["notes"])]) == nil)
        #expect(path([request, ChatMessage(id: 3, role: "user", text: "something else"), answer]) == nil)
        #expect(path([ChatMessage(id: 2, role: "user", text: build, displayKind: "hidden"), answer]) == nil)
        #expect(SpacePanel.preview(for: build, after: 3, reply: page, in: [request, answer]) == nil)
        #expect(SpacePanel.storedPreview(for: build, after: 1, in: [earlier, request, answer]) == "/demo/forecast.html")
        #expect(SpacePanel.storedPreview(for: build, after: 3, in: [request, answer]) == nil)
    }

    @Test func clarifyingQuestionFollowUpSavesNewSpace() async throws {
        let gateway = try await Pretend(whenBusy: "spaces")
        let (roster, bot, chat) = try await open(gateway)
        let before = roster.spacePanels
        // Turn 1: bot asks a clarifying question (no preview yet) -> creationInFlight enters .review.
        try #require(chat.sendSpace("quick without a preview", creating: true, to: bot, through: roster))
        await chat.settled()
        #expect(chat.addedSpace == nil)
        #expect(chat.spaceCreation?.status == .review)
        // Turn 2: user answers in the composer -> bot outputs the Space page -> auto-saved!
        chat.draft = build
        try #require(chat.send(to: bot, through: roster))
        await chat.settled()
        let panel = try #require(chat.addedSpace)
        #expect(panel.title == "Chicago Weather")
        #expect(roster.spacePanels == [panel] + before)
        #expect(chat.spaceCreation == nil)
    }

    @Test func validatesTheDownloadedFileWithoutRunningIt() throws {
        let path = "/demo/evening-weather_report.htm"
        let name = SpacePanel.suggestedTitle(path: path)
        #expect(name == "Evening Weather Report")
        let panel = try #require(SpacePanel(botID: "a", path: path, title: name))
        func validated(_ html: String, type: String = "text/html") -> SpacePanel? {
            panel.validated(with: .init(data: Data(html.utf8), type: type, name: path))
        }
        #expect(validated("<div>OK</div>")?.title == name)
        #expect(validated("<!--<title>bad</title>--><script>'<title>bad</title>'</script><TITLE>Rain &amp; Snow</TITLE>")?.title == "Rain & Snow")
        #expect(validated("<title>   </title><div>OK</div>")?.title == name)
        #expect(validated("<html></html>", type: "image/png") == nil)
        for type in ["", "application/octet-stream", "text/html; charset=utf-8"] {
            #expect(validated("<div>OK</div>", type: type) != nil)
            #expect(validated("plain text", type: type) == nil)
        }
        #expect(validated("some plain text") == nil)
        #expect(validated("<html>" + String(repeating: "a", count: SpacePanel.byteLimit)) == nil)
        #expect(panel.validated(with: .init(data: Data([0xff]), type: "text/html", name: path)) == nil)
    }
}
