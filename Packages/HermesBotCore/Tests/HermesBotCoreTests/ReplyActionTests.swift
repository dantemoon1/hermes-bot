import HermesKit
import PretendGateway
import HermesBotUI
import Testing
@testable import HermesBotCore

@MainActor struct ReplyActionTests {
    private func reply(_ text: String, to: String = "hello@field.example", key: String = "id=order") -> [StyledBlock] {
        ChatModel.style(reply: "::email{\(key)}\n| To | Subject | Message |\n|---|---|---|\n| \(to) | Order | \(text) |")
    }

    private let first = TranscriptItem.bot(id: 1, text: "")
    private let second = TranscriptItem.bot(id: 2, text: "")

    @Test func reviseInPlaceOnlyWhileVisible() throws {
        for visible in [true, false] {
            let state = ReplyActions()
            let rows = [first.id: reply("Hello"), second.id: reply("Shorter<br>thanks")]
            state.reconcile([first], styled: rows)
            state.visibility(first.id, block: 0, visible: visible)
            state.reconcile([first, second], styled: rows)
            let current = visible ? first : second
            guard case .ready(let mail) = state.state(current.id, block: 0) else { Issue.record("Missing proposal"); return }
            #expect(mail.message == "Shorter\nthanks")
            #expect(mail.canSend)
            #expect(state.state(visible ? second.id : first.id, block: 0) == (visible ? .updated : .earlier))
            state.visibility(first.id, block: 0, visible: false)
            state.reconcile([first, second], styled: rows)
            #expect(state.state(current.id, block: 0) == .ready(mail))
            for _ in 0..<2 {
                state.reconcile([first, second, .user(id: 3, text: mail.request)], styled: rows)
                #expect(state.state(current.id, block: 0) == .requested(mail))
                #expect(state.state(visible ? second.id : first.id, block: 0) == (visible ? .updated : .earlier))
            }
        }
    }

    @Test func reloadingSubmissionDoesNotOfferRepeatOrInferDelivery() {
        let state = ReplyActions()
        let rows = [first.id: reply("Hello")]
        state.reconcile([first], styled: rows)
        guard case .ready(let mail) = state.state(first.id, block: 0) else { Issue.record("No mail"); return }
        state.reconcile([first, .user(id: 2, text: mail.request)], styled: rows)
        #expect(state.state(first.id, block: 0) == .requested(mail))
        #expect(state.summary(mail.request) == "Send email to hello@field.example")
        #expect(state.summary(mail.request + "!") == nil)
        state.reconcile([], styled: [:])
        #expect(state.state(first.id, block: 0) == nil)
    }

    @Test func recipientChangesMoveToNewTurnAndMissingKeysNeverMerge() {
        let state = ReplyActions()
        let rows = [first.id: reply("Hello"), second.id: reply("Hello", to: "a@x.example,b@y.example")]
        state.reconcile([first], styled: rows)
        state.visibility(first.id, block: 0, visible: true)
        state.reconcile([first, second], styled: rows)
        #expect(state.state(first.id, block: 0) == .earlier)
        guard case .ready(let mail) = state.state(second.id, block: 0) else { Issue.record("No mail"); return }
        #expect(!mail.canSend)
        state.reconcile([first, second], styled: [first.id: reply("Hello", key: ""), second.id: reply("New", key: "")])
        for item in [first, second] {
            if case .ready = state.state(item.id, block: 0) {} else { Issue.record("Unexpected merge") }
        }
    }

    @Test func displayNameEmailsAndBareLocalISOTimestampsAreAcceptedSafely() {
        for validEmail in [
            "alex@example.com",
            "Alex <alex@example.com>",
            "Alex Rivera <alex.r+1@sub.example.co>",
            "José García <jose@example.com>",
            "\"Alex, Jr.\" <alex@example.com>",
            "<alex@example.com>",
        ] {
            let proposal = ReplyActions.Proposal(format: .email, values: [validEmail, "Hello", "Body"], key: "email:1", origin: "1/0")
            #expect(proposal.canSend, "\(validEmail)")
        }
        for invalidEmail in [
            "a@x.example,b@y.example",
            "Alex <a@x.example>, Bob <b@y.example>",
            "Alex <a@x.example>\nBcc: evil@y.example",
            "Alex <not-an-email>",
            "",
        ] {
            let proposal = ReplyActions.Proposal(format: .email, values: [invalidEmail, "Hello", "Body"], key: "email:1", origin: "1/0")
            #expect(!proposal.canSend, "\(invalidEmail)")
        }

        // Verify bare local ISO timestamps work end-to-end through markdown styling, ReplyActions,
        // and carry an explicit timezone offset in the outgoing request so UTC gateways book the right hour.
        for validStart in [
            "2099-05-08T18:30:00-05:00",
            "2099-05-08T18:30:00Z",
            "2099-05-08T18:30-05:00",
            "2099-05-08T18:30:00",
            "2099-05-08T18:30",
            "2099-05-08 18:30:00",
            "2099-05-08 18:30",
        ] {
            let styled = ChatModel.style(reply: "::schedule{id=s1}\n| Event | Start | Minutes |\n|---|---|---|\n| Dinner | \(validStart) | 60 |")
            #expect(styled.first?.presentation == .schedule, "\(validStart)")
            let actions = ReplyActions()
            actions.reconcile([first], styled: [first.id: styled])
            guard case .ready(let schedule) = actions.state(first.id, block: 0) else {
                Issue.record("Missing schedule proposal for \(validStart)")
                continue
            }
            #expect(schedule.canSend, "\(validStart)")
            // Request payload must always contain canonical ISO-8601 with explicit offset (never bare local).
            #expect(schedule.request.contains("2099-05-08T18:30:00"), "\(validStart)")
            #expect(!schedule.request.contains("\"start\":\"2099-05-08T18:30:00\""), "\(validStart)")
        }
        for invalidStart in [
            "2020-05-08T18:30:00",
            "2099-13-45T25:99",
            "2099-05-08T18:30:59Z",
            "tomorrow at 6pm",
            "",
        ] {
            let schedule = ReplyActions.Proposal(format: .schedule, values: ["Dinner", invalidStart, "60"], key: "schedule:1", origin: "1/0")
            #expect(!schedule.canSend, "\(invalidStart)")
        }
    }

    @Test func allKindsRetireStaleTapsAndPreserveRequestsOnReplay() throws {
        for kind in ["schedule", "reservation", "email"] {
            func proposal(_ value: String) -> [StyledBlock] {
                if kind == "email" { return reply(value) }
                let header = kind == "schedule" ? "Event | Start | Minutes" : "Place | Start | Guests"
                return ChatModel.style(reply: "::\(kind){id=order}\n| \(header) |\n|---|---|---|\n| Cedar | 2099-01-08T19:00:00-06:00 | \(value) |")
            }
            for showing in [true, false] {
                let state = ReplyActions()
                let third = TranscriptItem.bot(id: 4, text: "")
                let rows = [first.id: proposal("2"), second.id: proposal("3"), third.id: proposal("4")]
                state.reconcile([first], styled: rows)
                state.visibility(first.id, block: 0, visible: true)
                guard case .ready(let old) = state.state(first.id, block: 0) else { Issue.record("Missing \(kind)"); continue }
                #expect(state.canSubmit(old))
                state.visibility(first.id, block: 0, visible: showing)
                state.reconcile([first, second], styled: rows)
                #expect(!state.canSubmit(old))
                let anchor = showing ? first : second
                state.visibility(anchor.id, block: 0, visible: true)
                guard case .ready(let latest) = state.state(anchor.id, block: 0) else { Issue.record("Missing change"); continue }
                #expect(latest.values.last == "3")
                #expect(state.canSubmit(latest))
                let history: [TranscriptItem] = [first, second, .user(id: 3, text: latest.request), third]
                state.reconcile(history, styled: rows)
                #expect(!state.canSubmit(latest))
                #expect(state.state(anchor.id, block: 0) == .requested(latest))
                #expect(state.state(third.id, block: 0) == .earlier)
                let reopened = ReplyActions()
                reopened.reconcile(history, styled: rows)
                #expect(reopened.state(second.id, block: 0) == .requested(latest))
                #expect(reopened.state(third.id, block: 0) == .earlier)
            }
        }
    }

    @Test func identicalRequestsWithDistinctIDsRemainIndependent() {
        let state = ReplyActions()
        let rows = [first.id: reply("Same"), second.id: reply("Same", key: "id=other")]
        state.reconcile([first, second], styled: rows)
        guard case .ready(let old) = state.state(first.id, block: 0),
              case .ready(let other) = state.state(second.id, block: 0) else { Issue.record("No proposals"); return }
        #expect(old.request != other.request)
        state.reconcile([first, second, .user(id: 3, text: old.request)], styled: rows)
        #expect(state.state(first.id, block: 0) == .requested(old))
        #expect(state.state(second.id, block: 0) == .ready(other))
    }

    @Test func pagedHistoryKeepsOnlyTheNewestProposalActionable() {
        let state = ReplyActions()
        var rows = [TranscriptItem]()
        var styled = [String: [StyledBlock]]()
        for id in 1...500 {
            let row = id.isMultiple(of: 2) ? TranscriptItem.bot(id: id, text: "") : .user(id: id, text: "Anything else?")
            rows.append(row)
            if id.isMultiple(of: 10) {
                styled[row.id] = reply("Revision \(id)", key: "id=order-\(id % 100)")
            } else if id.isMultiple(of: 2) {
                styled[row.id] = ChatModel.style(reply: "Here’s what I found.")
            }
        }
        state.reconcile(Array(rows.suffix(50)), styled: styled)
        let newest = rows[499].id
        state.visibility(newest, block: 0, visible: true)
        guard case .ready(let proposal) = state.state(newest, block: 0) else { Issue.record("Missing proposal"); return }
        state.reconcile(rows, styled: styled)
        #expect(state.canSubmit(proposal))
        #expect(state.state(rows[399].id, block: 0) == .earlier)
        #expect(rows.filter { if case .ready = state.state($0.id, block: 0) { true } else { false } }.count == 10)
    }

    @Test func carelessAndExpiredProposalsCannotAct() {
        let state = ReplyActions()
        for input in ["2001-02-03T04:00:00Z | 3", "2099-02-30T12:00:00 | 3",
                      "2099-01-08T12:00:00Z | 0", "2099-01-08T12:00:00Z | 4.1"] {
            let row = ChatModel.style(reply: "::reservation{id=cedar}\n| Place | Start | Guests |\n|---|---|---|\n| Cedar | \(input) |")
            state.reconcile([first], styled: [first.id: row])
            state.visibility(first.id, block: 0, visible: true)
            if case .ready(let request) = state.state(first.id, block: 0) {
                #expect(!state.canSubmit(request))
            }
        }
    }

    @Test func onlyCompletePhotoSetsPairWithPlacesAndProducts() {
        for kind in ["places", "products"] {
            let table = "::\(kind){}\n| Name | Note |\n|---|---|\n| A | B |\n| C | D |\n\n"
            let photos = "MEDIA:/one.jpg\nMEDIA:/two.jpg"
            let good = ChatModel.style(reply: table + photos)
            #expect(ReplyRun.group(good, galleries: true).map(\.blocks.count) == [3])
            #expect(ReplyRun.group(good, galleries: false).map(\.blocks.count) == [1, 1, 1])
            for bad in ["MEDIA:/one.jpg", photos + "\nMEDIA:/three.jpg", "MEDIA:/one.svg\nMEDIA:/two.jpg"] {
                #expect(ReplyRun.group(ChatModel.style(reply: table + bad), galleries: true).first?.blocks.count == 1)
            }
        }
    }

    @Test func outcomesRequireTheMatchingTurnAndEvidence() throws {
        let state = ReplyActions()
        let styled = [first.id: reply("Hello")]
        state.reconcile([first], styled: styled)
        guard case .ready(let mail) = state.state(first.id, block: 0) else { Issue.record("No mail"); return }
        let prompt = ChatMessage(id: 2, role: "user", text: mail.request)
        let call = ChatMessage(id: 3, role: "assistant", text: "", toolCalls: ["mail"])
        let result = ChatMessage(id: 4, role: "tool", text: "Sent")
        func answer(_ status: String, id: Int = 5) -> ChatMessage {
            .init(id: id, role: "assistant", text: "Result.\n::outcome{id=\(mail.reference) result=\(status)}")
        }
        func replay(_ tail: [ChatMessage]) -> ActionStatus {
            let reopened = ReplyActions()
            let messages = [ChatMessage(id: 1, role: "assistant", text: "Proposal"), prompt] + tail
            let items = Transcript.items(from: messages)
            reopened.reconcile(items, styled: styled, messages: messages)
            #expect(reopened.state(first.id, block: 0) == .requested(mail))
            return reopened.status(mail)
        }
        for (raw, expected) in [("page", ActionStatus.confirmed), ("service", .confirmed), ("input", .needsInput),
                                ("failed", .failed), ("changed", .changed), ("unknown", .unknown), ("sent", .unknown)] {
            #expect(replay([call, result, answer(raw)]) == expected)
        }
        let yes = answer("service")
        #expect(replay([yes]) == .unknown)
        #expect(replay([call, yes]) == .unknown)
        #expect(replay([call, result]) == .unknown)
        #expect(replay([call, result, yes, yes]) == .unknown)
        #expect(replay([call, result, answer("page", id: -1)]) == .unknown)
        #expect(replay([call, result, .init(id: 5, role: "user", text: "Hello"), yes]) == .unknown)
        #expect(replay([call, result, .init(id: 5, role: "assistant", text: "Sent!")]) == .unknown)
        #expect(ActionOutcome.parse(yes.text, id: "wrong") == nil)
        #expect(ActionOutcome.parse("```\n" + yes.text, id: mail.reference) == nil)
        #expect(ChatModel.latestTurn(in: [prompt, call, result, yes], shown: [.user(id: 2, text: mail.request)]) == nil)
        let lookup = ChatMessage(id: 6, role: "user", text: mail.check)
        #expect(replay([answer("unknown"), lookup, call, result, yes]) == .confirmed)
        #expect(replay([call, result, yes, lookup, answer("failed")]) == .confirmed)
        #expect(mail.check.contains("Read-only") && !mail.check.contains("Send the exact email once"))
    }

    @Test func fencedReferencesDoNotHideARealOutcomeMarker() throws {
        let id = "123456abcdef"
        #expect(ActionOutcome.parse("Order confirmed.\n\n```\nOrder A-1042\nTotal USD 19.24\n```\n::outcome{id=\(id) result=page}", id: id) == "page")
        #expect(ActionOutcome.parse("Order confirmed.\n~~~\nReceipt A-1042\n~~~\n::outcome{id=\(id) result=service}", id: id) == "service")
        #expect(ActionOutcome.parse("Order confirmed.\n```\nOrder A-1042\n```\n::outcome{id=\(id) result=failed}", id: id) == "failed")

        // A marker quoted inside a fence, or the only line of an unclosed fence, never reports.
        #expect(ActionOutcome.parse("Order confirmed.\n```\n::outcome{id=\(id) result=page}\n```", id: id) == nil)
        #expect(ActionOutcome.parse("```\n::outcome{id=\(id) result=page}", id: id) == nil)
        #expect(ActionOutcome.parse("```\n::outcome{id=\(id) result=failed}\n```\n::outcome{id=\(id) result=page}", id: id) == nil)
        // Duplicates, mismatched IDs and anything after the marker are refused.
        #expect(ActionOutcome.parse("A\n::outcome{id=\(id) result=page}\n::outcome{id=\(id) result=page}", id: id) == nil)
        #expect(ActionOutcome.parse("Order confirmed.\n::outcome{id=\(id) result=page}", id: "abcdef123456") == nil)
        #expect(ActionOutcome.parse("::outcome{id=\(id) result=page}\nOrder confirmed.", id: id) == nil)
        #expect(ActionOutcome.parse("Order confirmed.\n::outcome{id=\(id) result=paid}", id: id) == nil)
        #expect(ActionOutcome.parse("Order confirmed.\n```\n```\n", id: id) == nil)
    }

    @Test func aFencedReceiptStillSettlesTheTurn() throws {
        let state = ReplyActions()
        let styled = [first.id: reply("Hello")]
        state.reconcile([first], styled: styled)
        guard case .ready(let mail) = state.state(first.id, block: 0) else {
            Issue.record("No mail"); return
        }
        let prompt = ChatMessage(id: 2, role: "user", text: mail.request)
        let call = ChatMessage(id: 3, role: "assistant", text: "", toolCalls: ["mail"])
        let result = ChatMessage(id: 4, role: "tool", text: "Sent")
        func replay(_ answer: String) -> ActionStatus {
            let reopened = ReplyActions()
            let messages = [ChatMessage(id: 1, role: "assistant", text: "Proposal"), prompt, call, result,
                            ChatMessage(id: 5, role: "assistant", text: answer)]
            reopened.reconcile(Transcript.items(from: messages), styled: styled, messages: messages)
            return reopened.status(mail)
        }
        let reference = mail.reference
        #expect(replay("Confirmed.\n\n```\nReceipt 1042\n```\n::outcome{id=\(reference) result=page}") == .confirmed)
        #expect(replay("Confirmed.\n```\nReceipt 1042\n::outcome{id=\(reference) result=page}\n```") == .unknown)
        #expect(replay("Confirmed.\n`::outcome{id=\(reference) result=page}`") == .unknown)
        #expect(replay("Confirmed.\n::outcome{id=\(reference) result=page}\nMore text") == .unknown)
    }

    @Test func retailApprovalRequiresTheExactReviewAndATap() {
        let text = "::purchase{id=item}\nMerchant | Items | Delivery | Payment | Terms | Total\n--- | --- | --- | --- | --- | ---\nshop.com | 1 book | Home | Visa 4242 | Tax included | USD 19.33"
        let state = ReplyActions()
        state.reconcile([first], styled: [first.id: ChatModel.style(reply: text)])
        guard case .ready(let order) = state.state(first.id, block: 0) else {
            Issue.record("Missing order review"); return
        }
        #expect(!state.canSubmit(order))
        #expect(order.request.contains("Independently reopen or refresh"))
        #expect(order.request.contains("If anything changed, stop"))
        #expect(order.request.contains("without resubmitting"))
        for field in order.values { #expect(order.request.contains(field)) }
        let proposal = ChatMessage(id: 1, role: "assistant", text: text)
        let hidden = ChatMessage(id: 2, role: "user", text: order.request, displayKind: "hidden")
        for invalid in [[hidden, proposal],
                        [proposal, ChatMessage(id: 2, role: "user", text: order.request + " extra", displayKind: "hidden")]] {
            state.reconcile(Transcript.items(from: invalid), styled: [first.id: ChatModel.style(reply: text)], messages: invalid)
            #expect(state.state(first.id, block: 0) == .ready(order))
        }
        let legacy = ChatMessage(id: 2, role: "user", text: order.previousRequest)
        state.reconcile([first], styled: [first.id: ChatModel.style(reply: text)], messages: [proposal, legacy])
        #expect(state.state(first.id, block: 0) == .requested(order))
    }

    @Test(arguments: [7, 11, 12, 13, 14, 15, 16, 17])
    func cardTapAndStatusAcrossSessionHistory(example: Int) async throws {
        let gateway = try await Pretend(whenBusy: "cards", extra: String(example))
        let roster = RosterModel(gateway: (gateway.address, "demo"))
        await roster.load()
        let bot = try #require(roster.mainBot)
        let target = ChatTarget(bot)
        let chat = roster.chat(for: target)
        await chat.load(target, from: roster)
        let id = try #require(chat.stored.last?.id)
        let block = try #require(chat.styled[id]?.last?.id)
        let actions = chat.replyActions
        guard case .ready(let proposal) = actions.state(id, block: block) else {
            Issue.record("Missing action"); return
        }
        actions.visibility(id, block: block, visible: true)
        let before = chat.items.compactMap { if case .user(_, let text) = $0 { text } else { nil } }
        chat.draft = "Keep this for later"
        func press(check: Bool = false) -> Bool {
            actions.submit(proposal, chat: chat, target: target, roster: roster, check: check)
        }
        #expect(!press(check: true))
        try #require(press())
        #expect(actions.status(proposal) == .working)
        #expect(!chat.items.contains(.user(id: -1, text: proposal.request)))
        #expect(chat.items.compactMap { if case .user(_, let text) = $0 { text } else { nil } } == before)
        #expect(!press())
        await chat.settled()
        #expect(chat.draft == "Keep this for later")
        #expect(!press())
        #expect(chat.latest == nil)
        if example == 14 {
            #expect(actions.status(proposal) == .unknown)
            try #require(press(check: true))
            #expect(actions.status(proposal) == .checking)
            #expect(!press(check: true))
            await chat.settled()
        }
        let expected: ActionStatus = [15: .changed, 16: .failed, 17: .needsInput][example] ?? .confirmed
        #expect(actions.status(proposal) == expected)
        if expected.isTerminal { #expect(!press(check: true)) }
        let reopened = RosterModel(gateway: (gateway.address, "demo"))
        await reopened.load()
        let restored = reopened.chat(for: target)
        await restored.load(target, from: reopened)
        #expect(restored.replyActions.state(id, block: block) == .requested(proposal))
        #expect(restored.replyActions.status(proposal) == expected)
        #expect(restored.stored.compactMap { if case .user(_, let text) = $0 { text } else { nil } } == before)
        #expect(restored.undoWouldTakeAnothers())
        #expect(restored.latest == nil)
        let messages = try await roster.messages(for: bot)
        let hidden = messages.filter { $0.role == "user" && $0.isHidden }.map(\.text)
        #expect(hidden == (example == 14 ? [proposal.request, proposal.check] : [proposal.request]))
    }
}
