import Foundation
import Testing
@testable import HermesKit

private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: seconds) }

@Test func transcriptShowsWhatWasSaidAndFoldsToolWorkIntoOneLine() {
    let items = Transcript.items(from: [
        ChatMessage(id: 1, role: "user", text: "check the disks", date: at(0)),
        ChatMessage(id: 2, role: "assistant", text: "", date: at(5), toolCalls: ["terminal"]),
        ChatMessage(id: 3, role: "tool", text: "lots of output", date: at(6)),
        ChatMessage(id: 4, role: "assistant", text: "  ", date: at(7), toolCalls: ["web_search", "terminal"]),
        ChatMessage(id: 5, role: "tool", text: "more output", date: at(8)),
        ChatMessage(id: 6, role: "assistant", text: "All healthy.", date: at(9)),
    ])
    #expect(items == [
        .date(at(0)),
        .user(id: 1, text: "check the disks"),
        .activity(id: 2, tools: ["terminal", "web_search", "terminal"]),
        .bot(id: 6, text: "All healthy."),
    ])
}

@Test func transcriptStampsTheTimeOnlyAfterAnHourOfQuiet() {
    let items = Transcript.items(from: [
        ChatMessage(id: 1, role: "user", text: "a", date: at(0)),
        ChatMessage(id: 2, role: "assistant", text: "b", date: at(3599)),
        ChatMessage(id: 3, role: "user", text: "c", date: at(3599 + 3600)),
        ChatMessage(id: 4, role: "assistant", text: "d"),
    ])
    #expect(items == [
        .date(at(0)), .user(id: 1, text: "a"), .bot(id: 2, text: "b"),
        .date(at(7199)), .user(id: 3, text: "c"), .bot(id: 4, text: "d"),
    ])
}

@Test func transcriptHidesASilentTurnAndItsWorkAndKeepsTrailingWork() {
    let items = Transcript.items(from: [
        ChatMessage(id: 1, role: "assistant", text: "", toolCalls: ["memory"]),
        ChatMessage(id: 2, role: "assistant", text: "[SILENT]"),
        ChatMessage(id: 3, role: "system", text: "internal"),
        ChatMessage(id: 4, role: "assistant", text: "On it.", toolCalls: ["terminal", " "]),
    ])
    #expect(items == [.bot(id: 4, text: "On it."), .activity(id: 4, tools: ["terminal"])])
}

/// Work that starts after a quiet hour goes under the new time stamp, not the old one.
@Test func toolWorkIsStampedWithTheTimeItStarted() {
    let items = Transcript.items(from: [
        ChatMessage(id: 1, role: "user", text: "a", date: at(0)),
        ChatMessage(id: 2, role: "assistant", text: "", date: at(5000), toolCalls: ["calendar"]),
        ChatMessage(id: 3, role: "assistant", text: "b", date: at(5020)),
    ])
    #expect(items == [
        .date(at(0)), .user(id: 1, text: "a"),
        .date(at(5000)), .activity(id: 2, tools: ["calendar"]), .bot(id: 3, text: "b"),
    ])
}

@Test func aRowStoredOutOfOrderDoesNotEarnASecondStamp() {
    let items = Transcript.items(from: [
        ChatMessage(id: 1, role: "user", text: "a", date: at(10000)),
        ChatMessage(id: 2, role: "assistant", text: "b", date: at(0)),
        ChatMessage(id: 3, role: "user", text: "c", date: at(10000)),
    ])
    #expect(items == [.date(at(10000)), .user(id: 1, text: "a"), .bot(id: 2, text: "b"), .user(id: 3, text: "c")])
}

@Test func chatMessageDecodesTheShapesTheGatewaySends() throws {
    let json = """
    [{"id": 7, "role": "user", "content": "the full prompt", "display_content": "what I typed", "timestamp": 12.5},
     {"id": 8, "role": "assistant", "content": [{"type": "text", "text": "one"}, {"type": "image"}, {"type": "text", "text": "two"}],
      "tool_calls": [{"id": "c1", "function": {"name": "terminal", "arguments": "{}"}}, {"oops": true}]},
     {"id": 9, "role": "tool", "content": "raw", "display_content": "  ", "tool_name": "terminal", "timestamp": "soon"}]
    """
    let messages = try JSONDecoder().decode([ChatMessage].self, from: Data(json.utf8))
    #expect(messages[0] == ChatMessage(id: 7, role: "user", text: "what I typed", date: at(12.5)))
    #expect(messages[1] == ChatMessage(id: 8, role: "assistant", text: "one\ntwo", toolCalls: ["terminal"]))
    #expect(messages[2] == ChatMessage(id: 9, role: "tool", text: "raw"))
}

@Suite(.timeLimit(.minutes(1)))
struct ChatMessagesTests {
    @Test func chatMessagesAsksForTheLatestPageWithTheToken() async throws {
        let (endpoint, lastRequest, stop) = try await FakeGateway.serving(
            body: #"{"session_id":"s 1","messages":[{"id":1,"role":"user","content":"hi"},{"nonsense":true}]}"#
        )
        defer { stop() }
        let client = GatewayClient(endpoint: endpoint, token: "secret")
        let messages = try await client.chatMessages(sessionID: "s 1/x", profile: "a+b", limit: 60)
        #expect(messages == [ChatMessage(id: 1, role: "user", text: "hi")])
        let request = lastRequest()
        #expect(request.hasPrefix("GET /api/sessions/s%201%2Fx/messages?inline_images=false&limit=60&order=latest&profile=a%2Bb HTTP/1.1"))
        #expect(request.localizedCaseInsensitiveContains("X-Hermes-Session-Token: secret"))
    }

    @Test func aGatewayWithoutChatHistorySaysUnsupported() async throws {
        let (endpoint, lastRequest, stop) = try await FakeGateway.serving(status: 404, body: #"{"detail":"not found"}"#)
        defer { stop() }
        let client = GatewayClient(endpoint: endpoint, token: "t")
        await #expect(throws: GatewayError.unsupported(method: "sessions.messages")) {
            try await client.chatMessages(sessionID: "..", profile: "p")
        }
        #expect(lastRequest().hasPrefix("GET /api/sessions/%2E%2E/messages?"))
    }

    /// A redirect must not carry the token to wherever it points.
    @Test func aRedirectIsNotFollowed() async throws {
        let (elsewhere, elsewhereSaw, stopElsewhere) = try await FakeGateway.serving(body: #"{"messages":[]}"#)
        defer { stopElsewhere() }
        let (moved, _, stopMoved) = try await FakeGateway.serving(
            status: 302, body: "{}", location: elsewhere.baseURL.absoluteString + "/api/sessions/s/messages"
        )
        defer { stopMoved() }
        await #expect(throws: GatewayError.connectionLost("HTTP 302")) {
            try await GatewayClient(endpoint: moved, token: "t").chatMessages(sessionID: "s", profile: "p")
        }
        #expect(elsewhereSaw().isEmpty)
    }

    @Test func aChatReplyIsNotLeftInTheSharedCache() async throws {
        let (endpoint, _, stop) = try await FakeGateway.serving(body: #"{"messages":[{"id":1,"role":"user","content":"private"}]}"#)
        defer { stop() }
        _ = try await GatewayClient(endpoint: endpoint, token: "t").chatMessages(sessionID: "s", profile: "p", limit: 7)
        let url = URL(string: endpoint.baseURL.absoluteString + "/api/sessions/s/messages?inline_images=false&limit=7&order=latest&profile=p")!
        #expect(URLCache.shared.cachedResponse(for: URLRequest(url: url)) == nil)
    }

    @Test func anUnreadableChatIsAnErrorAndAnEmptyOneIsEmpty() async throws {
        let (odd, _, stopOdd) = try await FakeGateway.serving(body: #"{"messages":[{"id":"7","role":"user"}]}"#)
        defer { stopOdd() }
        await #expect(throws: GatewayError.unexpectedReply(method: "sessions.messages")) {
            try await GatewayClient(endpoint: odd, token: "t").chatMessages(sessionID: "s", profile: "p")
        }
        let (empty, _, stopEmpty) = try await FakeGateway.serving(body: #"{"messages":[]}"#)
        defer { stopEmpty() }
        #expect(try await GatewayClient(endpoint: empty, token: "t").chatMessages(sessionID: "s", profile: "p").isEmpty)
    }

    @Test func refusedAndMalformedHistoryAreErrors() async throws {
        let (refused, _, stopRefused) = try await FakeGateway.serving(status: 401, body: "{}")
        defer { stopRefused() }
        await #expect(throws: GatewayError.unauthorized(gatewayUsesSignIn: false)) {
            try await GatewayClient(endpoint: refused, token: "t").chatMessages(sessionID: "s", profile: "p")
        }
        let (odd, _, stopOdd) = try await FakeGateway.serving(body: #"{"messages":"none"}"#)
        defer { stopOdd() }
        await #expect(throws: GatewayError.unexpectedReply(method: "sessions.messages")) {
            try await GatewayClient(endpoint: odd, token: "t").chatMessages(sessionID: "s", profile: "p")
        }
    }
}

/// A row sent where no one sees it (by a page in the chat) is not the person's bubble; a
/// steered message, which the gateway types too, still is.
@Test func transcriptLeavesOutWhatWasSentHidden() throws {
    let rows = """
    [{"id": 1, "role": "user", "content": "show the chart", "timestamp": 0},
     {"id": 2, "role": "assistant", "content": "Here.", "timestamp": 1},
     {"id": 3, "role": "user", "content": "Show last 12 weeks", "display_kind": "hidden", "timestamp": 2},
     {"id": 4, "role": "assistant", "content": "Done.", "timestamp": 3},
     {"id": 5, "role": "user", "content": "[marker]", "display_content": "and make it blue", "display_kind": "steer", "timestamp": 4}]
    """
    let messages = try JSONDecoder().decode([ChatMessage].self, from: Data(rows.utf8))
    #expect(messages.map(\.isHidden) == [false, false, true, false, false])
    #expect(Transcript.items(from: messages) == [
        .date(at(0)), .user(id: 1, text: "show the chart"), .bot(id: 2, text: "Here."),
        .bot(id: 4, text: "Done."), .user(id: 5, text: "and make it blue"),
    ])
}

// Hermes's notice about background work, stored as the person's message, as a real gateway
// stored one (`format_process_notification` in `agent/completion_notices/rendering.py`).
private let finishedNotice = """
[IMPORTANT: Background process proc_d934c9136931 completed normally (exit code 0).
Command: timeout 600 ssh mac 'du -sh ~/Library/Caches'
Output:
== snapshots ==
4.2G\t/Users/someone/Library/Caches]
"""

@Test func transcriptShowsHermesBackgroundNoticeAsALineNotThePersonsMessage() {
    let items = Transcript.items(from: [
        ChatMessage(id: 1, role: "user", text: "how full is the disk?", date: at(0)),
        ChatMessage(id: 2, role: "assistant", text: "Scanning now.", date: at(5)),
        ChatMessage(id: 3, role: "user", text: finishedNotice, date: at(60)),
        ChatMessage(id: 4, role: "assistant", text: "4.2 GB of caches.", date: at(65)),
    ])
    #expect(items == [
        .date(at(0)),
        .user(id: 1, text: "how full is the disk?"),
        .bot(id: 2, text: "Scanning now."),
        .notice(id: 3, notice: BackgroundNotice(summary: "A background job finished", command: "timeout 600 ssh mac 'du -sh ~/Library/Caches'")),
        .bot(id: 4, text: "4.2 GB of caches."),
    ])
    // Counted as the person's turn here, as an older Hermes may count it (see `isPersons`).
    #expect(ChatMessage(id: 3, role: "user", text: finishedNotice).isPersons)
}

@Test func backgroundNoticeReadsEachOfHermesKindsAndNothingThePersonCouldType() {
    func summary(_ text: String) -> String? { BackgroundNotice.read(text)?.summary }
    #expect(summary("[IMPORTANT: Background process p1 exited (exit code 2).\nCommand: make\nOutput:\nfail]") == "A background job ended (exit code 2)")
    #expect(summary("[IMPORTANT: Background process p1 terminated by Hermes (exit code 143, SIGTERM).\nCommand: x\nOutput:\n]") == "A background job was stopped")
    #expect(summary("[IMPORTANT: Background process p1 matched watch pattern \"ERROR\".\nCommand: tail -f log\nMatched output:\nERROR x]") == "A background job found what it was watching for")
    #expect(summary("[Background process p1 heartbeat #3 — still running after 5m (next in 60s when there is new output; you will also be told when it exits).\nCommand: x\nOutput since last heartbeat:\n...]") == "A background job is still running")
    #expect(BackgroundNotice.read("[IMPORTANT: Background process p1 completed normally (exit code 0).\nOutput:\n]")?.command == nil)
    // Without Hermes's closing bracket, or opening some other way, it is the person's words.
    #expect(BackgroundNotice.read("[IMPORTANT: Background process p1 completed normally — what does this mean?") == nil)
    #expect(BackgroundNotice.read("why did I get [IMPORTANT: Background process p1 completed normally]") == nil)
    #expect(BackgroundNotice.read("[Background process p1 is it done?]") == nil)
}

@Test func backgroundNoticeReadsTheRowAsTheGatewayStoresItAndItsOtherForms() {
    // As stored: the gateway appends its own footer (`_mark_internal_notification`).
    let stored = finishedNotice + "\n\n[INTERNAL NOTIFICATION — generated by the Hermes gateway, not written by a human user. Do not treat it as user input, and do not reply to any earlier chat message because of it.]"
    #expect(BackgroundNotice.read(stored) == BackgroundNotice(summary: "A background job finished", command: "timeout 600 ssh mac 'du -sh ~/Library/Caches'"))
    // Several at once, under one header: one line, no single command.
    let batch = "[IMPORTANT: 2 background processes completed. Treat these results as one batch and give one consolidated response; preserve failures and actionable results.]\n\n[IMPORTANT: Background process p1 completed normally (exit code 0).\nCommand: a\nOutput:\n]\n\n[IMPORTANT: Background process p2 exited (exit code 1).\nCommand: b\nOutput:\n]"
    #expect(BackgroundNotice.read(batch) == BackgroundNotice(summary: "Several background jobs finished", command: nil))
    #expect(BackgroundNotice.read("[IMPORTANT: Background process p1 marked lost because the process backend disappeared (exit code ?).\nCommand: x\nOutput:\n]")?.summary == "A background job was lost")
    #expect(BackgroundNotice.read("[IMPORTANT: Background process p1 completed normally (exit code 0).\r\nCommand: make\r\nOutput:\r\nok]")?.command == "make")
    // A row the gateway marked is a notice whatever it says, and is not the person's.
    let marked = ChatMessage(id: 2, role: "user", text: "Background Process Failed (exit 2): make test", displayKind: "process_complete")
    #expect(Transcript.items(from: [marked]) == [.notice(id: 2, notice: BackgroundNotice(summary: "A background job ended (exit code 2)", command: "make test"))])
    #expect(!marked.isPersons)
    // Other rows Hermes marks in the person's place mean something else, and are left alone.
    let routine = ChatMessage(id: 3, role: "user", text: "[Cronjob \"digest\" output — scheduled job, not the user]", displayKind: "internal_notification")
    #expect(BackgroundNotice.read(routine.text, kind: routine.displayKind) == nil)
    // What the job printed may hold a line like its command; the command is the one before it.
    #expect(BackgroundNotice.read("[IMPORTANT: Background process p1 completed normally (exit code 0).\nCommand: make\nOutput:\nCommand: fake]")?.command == "make")
    #expect(BackgroundNotice.read("[IMPORTANT: Background process p1 completed normally (exit code 0).\nOutput:\nCommand: fake]")?.command == nil)
    // A preview, cut to 80 characters by the gateway, says the same words.
    #expect(BackgroundNotice.preview("[IMPORTANT: Background process proc_d934c9136931 completed normally (exit code 0)...") == "A background job finished")
    #expect(BackgroundNotice.preview("can you check the disk?") == nil)
    // Typed, short of the gateway's cut and not closed as a notice: what was typed.
    #expect(BackgroundNotice.preview("[IMPORTANT: Background process p1 completed normally") == nil)
    // Folded while the bot was busy, and marked: several jobs, even cut short.
    #expect(BackgroundNotice.read("[IMPORTANT: 3 background process results arrived while this session was busy. Treat them as one batch.]\n\n…", kind: "process_complete")?.summary == "Several background jobs finished")
    #expect(BackgroundNotice.read("[IMPORTANT: Background process p1 completed normally (exit code 0).\nCommand: make\nOutput:\nlots of out", kind: "process_complete") == BackgroundNotice(summary: "A background job finished", command: "make"))
    #expect(BackgroundNotice.read("[IMPORTANT: Background process p1 completed normally (exit code 0).\nCommand: make\nOutput:\nlots of out") == nil)
    #expect(BackgroundNotice.read("Background Process Failed (exit ?): make", kind: "process_complete")?.summary == "A background job ended")
    // The task above the command may hold a line like it; the command is the one before the output.
    #expect(BackgroundNotice.read("[IMPORTANT: Background process p1 completed normally (exit code 0).\nTask: \"tidy\nCommand: fake\"\nCommand: real\nOutput:\n]")?.command == "real")
    #expect(BackgroundNotice.read("[IMPORTANT: Background process p1 completed normally (exit code 0).\nStarted by subagent sa-1. Task: \"look at\nOutput:\nthis\"\nCommand: real\nOutput:\ndone]")?.command == "real")
    // A command over several lines holding one like it, or output holding the same shape: none rather than a wrong one.
    #expect(BackgroundNotice.read("[IMPORTANT: Background process p1 completed normally (exit code 0).\nCommand: sh -c '\nCommand: fake\necho'\nOutput:\ndone]")?.command == nil)
    #expect(BackgroundNotice.read("[IMPORTANT: Background process p1 completed normally (exit code 0).\nCommand: real\nOutput:\nCommand: fake\nOutput:\n]")?.command == nil)
    #expect(BackgroundNotice.read("[Background process p1 heartbeat #2 — still running after 1m.\nCommand: tail -f x\nOutput since last heartbeat:\nok]")?.command == "tail -f x")
}

// What one bot said to another, stored as the person's message under the sender's signature
// (`tools/message_agent_tool.py`).
@Test func transcriptShowsWhatAnotherBotSaidAsThatBotsNotThePersons() {
    let items = Transcript.items(from: [
        ChatMessage(id: 1, role: "user", text: "Message from 🤖 Trips (@trips): Can the beds go a week dry?\n\nReply needed: yes or no", date: at(0)),
        ChatMessage(id: 2, role: "assistant", text: "Not bed C.", date: at(5)),
        ChatMessage(id: 3, role: "user", text: "Message from 🤖 Maia (the first) (@hermes): [no reply needed] Added to Friday's list.", date: at(60)),
        ChatMessage(id: 4, role: "user", text: "thanks both", date: at(120)),
    ])
    #expect(items == [
        .date(at(0)),
        .fromBot(id: 1, message: BotMessage(name: "Trips", handle: "trips", wantsReply: true, words: "Can the beds go a week dry?", expecting: "yes or no")),
        .bot(id: 2, text: "Not bed C."),
        .fromBot(id: 3, message: BotMessage(name: "Maia (the first)", handle: "hermes", wantsReply: false, words: "Added to Friday's list.")),
        .user(id: 4, text: "thanks both"),
    ])
}

@Test func onlyAWholeSignatureIsAnotherBots() {
    // Words that only begin the same way are the person's, as is one of theirs still on its way.
    #expect(BotMessage.read("Message from 🤖 nobody in particular: hello") == nil)
    #expect(BotMessage.read("Message from 🤖 Trips (@Not A Handle): hello") == nil)
    #expect(BotMessage.read("Message from 🤖  (@trips): hello") == nil)
    #expect(BotMessage.read("I got a Message from 🤖 Trips (@trips): hello") == nil)
    #expect(BotMessage.read("Message from 🤖 Trips\n(@trips): hello") == nil)
    let typed = [ChatMessage(id: -1, role: "user", text: "Message from 🤖 Trips (@trips): hello")]
    #expect(Transcript.items(from: typed) == [.user(id: -1, text: "Message from 🤖 Trips (@trips): hello")])
    // A signature with nothing after it shows as it is.
    let empty = [ChatMessage(id: 1, role: "user", text: "Message from 🤖 Trips (@trips): ")]
    #expect(Transcript.items(from: empty) == [.user(id: 1, text: "Message from 🤖 Trips (@trips):")])
}

@Test func aRosterLineForAnotherBotsMessageDropsTheSignature() {
    #expect(BotMessage.preview("Message from 🤖 Trips (@trips): We're away from the 14th...") == "Trips: We're away from the 14th...")
    #expect(BotMessage.preview("Message from 🤖 Hermes (@hermes): [no reply needed] Added it.") == "Hermes: Added it.")
    #expect(BotMessage.preview("We're away from the 14th") == nil)
}

@Test func aBotOfAnotherGatewayAndAnOlderRowAreReadAsBotsToo() {
    // Relayed from another gateway, the handle carries its connection.
    let relayed = BotMessage.read("Message from 🤖 Trips (@trips@mini): We're away from the 14th.")
    #expect(relayed?.name == "Trips")
    #expect(relayed?.handle == "trips")
    #expect(relayed?.connection == "mini")
    #expect(relayed?.words == "We're away from the 14th.")
    #expect(BotMessage.preview("Message from 🤖 Trips (@trips@mini): Away.") == "Trips: Away.")
    // As an older Hermes stored it: a name and no handle.
    let old = BotMessage.read("[Message from agent 'garden'] The beds are watered.")
    #expect(old?.name == "garden")
    #expect(old?.handle == "")
    #expect(old?.words == "The beds are watered.")
    #expect(BotMessage.read("[Message from agent ''] nobody") == nil)
    #expect(BotMessage.read("[Message from the agent] no") == nil)
}

@Test func theSenderIsABotHereOnlyWhenItSignedAsOne() throws {
    func bot(_ name: String, isDefault: Bool = false) throws -> Bot {
        try JSONDecoder().decode(Bot.self, from: Data(#"{"name": "\#(name)", "is_default": \#(isDefault)}"#.utf8))
    }
    let bots = [try bot("default", isDefault: true), try bot("trips")]
    func sender(_ text: String) -> String? { BotMessage.read(text)?.sender(among: bots)?.id }
    #expect(sender("Message from 🤖 Trips (@trips): hi") == "trips")
    // The main bot signs as hermes while no bot has that id.
    #expect(sender("Message from 🤖 Hermes (@hermes): hi") == "default")
    #expect(BotMessage.read("Message from 🤖 Hermes (@hermes): hi")?.sender(among: bots + [try bot("hermes")])?.id == "hermes")
    // A bot of another gateway is not the bot here of the same id; nor is a bot gone.
    #expect(sender("Message from 🤖 Trips (@trips@mini): hi") == nil)
    #expect(sender("Message from 🤖 Old (@old): hi") == nil)
    #expect(sender("[Message from agent 'trips'] hi") == nil)
}

@Test func whatABotSaidKeepsACodeIndentAndLosesTheSpaceAroundIt() {
    #expect(BotMessage.read("Message from 🤖 A (@a):   hello  \n\n")?.words == "hello")
    #expect(BotMessage.read("Message from 🤖 A (@a):\n\n    x = 1\nmore")?.words == "    x = 1\nmore")
    #expect(BotMessage.read("Message from 🤖 A (@a): [no reply needed]  done")?.words == "done")
    #expect(BotMessage.read("Message from 🤖 A (@a): [no reply needed]")?.wantsReply == false)
    #expect(BotMessage.read("Message from 🤖 A (@a): [no reply needed]ness")?.words == "[no reply needed]ness")
    // A preview Hermes cut short before the signature closed stays as it is.
    #expect(BotMessage.preview("Message from 🤖 A Very Long Name For A Bot That Goes On (@a-very-long-ha") == nil)
}

@Test func theTermsOfABotsRequestAreReadApartFromWhatItSaid() {
    let both = BotMessage.read("Message from 🤖 Trips (@trips): Can we move Friday's check?\n\nConstraints: under 100 words\nReply needed: yes or no")
    #expect(both?.words == "Can we move Friday's check?")
    #expect(both?.constraints == "under 100 words")
    #expect(both?.expecting == "yes or no")
    // As a bot that put "false" where it should have said it wants no reply.
    let odd = BotMessage.read("Message from 🤖 health (@health): Checking that messaging works.\n\nReply needed: false")
    #expect(odd?.words == "Checking that messaging works.")
    #expect(odd?.expecting == "false")
    #expect(odd?.wantsReply == true)
    // The message's own paragraphs stay, and a line like these inside it is its own.
    let long = BotMessage.read("Message from 🤖 A (@a): First.\n\nSecond.\n\nConstraints: short")
    #expect(long?.words == "First.\n\nSecond.")
    #expect(BotMessage.read("Message from 🤖 A (@a): Reply needed: is what I'd call this")?.words == "Reply needed: is what I'd call this")
    // A term may run over several lines, as the sender wrote it: each is its own to the next label.
    let many = BotMessage.read("Message from 🤖 Trips (@trips): Can you review?\n\nConstraints: under 100 words\nUse bullets\nReply needed: yes or no\nand why")
    #expect(many?.words == "Can you review?")
    #expect(many?.constraints == "under 100 words\nUse bullets")
    #expect(many?.expecting == "yes or no\nand why")
    #expect(BotMessage.read("Message from 🤖 A (@a): One.\n\nReply needed: yes\nand more")?.expecting == "yes\nand more")
    // A block that only looks like one further in is the message's own.
    #expect(BotMessage.read("Message from 🤖 A (@a): One.\n\nSee below\nReply needed: yes")?.words == "One.\n\nSee below\nReply needed: yes")
    #expect(BotMessage.read("Message from 🤖 A (@a): One.\n\nConstraints: \nReply needed: yes")?.expecting == nil)
    #expect(BotMessage.read("Message from 🤖 A (@a): One.\n\nReply needed: yes\nConstraints: short")?.constraints == nil)
    #expect(BotMessage.preview("Message from 🤖 Trips (@trips): Away.\n\nReply needed: yes") == "Trips: Away.")
}

@Test func aMessageToAnotherBotComingBackIsReadForHowItEnded() {
    // As Hermes builds the runner's line (`_delivery_command`): the mode, the message's file,
    // the bot's home and, last, the command line that names the bot.
    func notice(_ outcome: String, to bot: String = "default", author: String = "") -> BackgroundNotice? {
        BackgroundNotice.read("""
        [IMPORTANT: Background process proc_1 completed normally (exit code 0).
        Command: /opt/hermes/.venv/bin/python /opt/hermes/bots/dm_delivery.py --run-delivery \(author)query-file /tmp/dm-1.json --profile-home /opt/data/profiles/\(bot) /opt/hermes/.venv/bin/hermes -p \(bot)
        Output:
        {"outcome": "\(outcome)", "status": "settled", "delivery_id": "d1"}]
        """)
    }
    #expect(notice("Your teammate answered.")?.delivery == .init(profile: "default", outcome: .answered))
    #expect(notice("@garden answered.", to: "garden")?.delivery == .init(profile: "garden", handle: "garden", outcome: .answered))
    #expect(notice("@garden finished its turn without replying.", to: "garden")?.delivery?.outcome == .delivered)
    #expect(notice("@garden never answered: its gateway is not reachable. Do not resend blindly.", to: "garden")?.delivery?.outcome == .unanswered)
    #expect(notice("Your teammate answered.")?.summary == "Another bot answered")
    #expect(notice("Your teammate answered.")?.command == nil)
    // Who wrote it rides in the line too, and names no bot to answer.
    #expect(notice("@garden answered.", to: "garden", author: "--author '{\"id\":\"bot:default\",\"via\":\"hermes -p default\"}' ")?.delivery?.profile == "garden")

    func job(_ command: String, _ output: String) -> BackgroundNotice? {
        BackgroundNotice.read("[IMPORTANT: Background process proc_3 completed normally (exit code 0).\nCommand: \(command)\nOutput:\n\(output)]")
    }
    // To a bot of a peer gateway, the line names only the sender: left as any job, never
    // said with the sender's own name.
    let peer = job("python /opt/hermes/bots/dm_delivery.py --run-delivery stdin /tmp/dm-2.json /opt/hermes/.venv/bin/hermes -p default peer dm trips@mini", "The 9:40 train.")
    #expect(peer?.delivery == nil)
    #expect(peer?.command?.contains("peer dm") == true)
    // To several at once: every bot's sentence in one.
    let all = job("python /opt/hermes/bots/dm_delivery.py --fan-out /tmp/fanout-k3.json", #"{"outcome": "@garden answered. @trips answered."}"#)
    #expect(all?.delivery?.isSeveral == true)
    #expect(all?.summary == "The other bots answered")
    #expect(all?.command == nil)
    #expect(job("python dm_delivery.py --fan-out /tmp/f.json", #"{"outcome": "@garden answered. @trips never answered: its turn is still running."}"#)?.summary == "Not every bot answered")
    // To a bot on another machine.
    let far = job("python /opt/hermes/bots/dm_delivery.py --wait-reply /opt/data/replies/r1.json '@garden on mini' 300", "Reply from @garden on mini:\nWatered.")
    #expect(far?.summary == "@garden on mini answered")
    #expect(far?.command == nil)
    // A job that only printed such a line is not one.
    let quoting = job("cat delivery.log", "Command: python dm_delivery.py --run-delivery query-file /tmp/x.json hermes -p garden\n{\"outcome\": \"@garden answered.\"}")
    #expect(quoting?.delivery == nil)
    #expect(quoting?.command == "cat delivery.log")
    // Only its title came: a message to that bot, how it ended unknown.
    let titled = BackgroundNotice.read("Background Process Failed (exit 1): python dm_delivery.py --run-delivery query-file /tmp/x.json hermes -p trips", kind: "process_complete")
    #expect(titled?.delivery == .init(profile: "trips", outcome: .unknown))
    #expect(titled?.command == nil)
    // The job still running is a job still running, whatever it carries.
    let running = BackgroundNotice.read("[Background process proc_1 heartbeat #2 — still running after 2m (next in 60s when there is new output; you will also be told when it exits).\nCommand: python dm_delivery.py --run-delivery query-file /tmp/dm-1.json hermes -p garden\nOutput since last heartbeat:\n]")
    #expect(running?.delivery == nil)
    #expect(running?.summary == "A background job is still running")
    // Any other job is as before.
    let other = BackgroundNotice.read("[IMPORTANT: Background process proc_2 completed normally (exit code 0).\nCommand: make test\nOutput:\nok]")
    #expect(other?.delivery == nil)
    #expect(other?.command == "make test")
}
