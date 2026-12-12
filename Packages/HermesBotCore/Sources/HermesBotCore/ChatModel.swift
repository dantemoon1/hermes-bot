import HermesBotUI
import HermesKit
import SwiftUI
import os

/// A page's message was not sent: the page, or its line, was no longer in sight.
struct PageOutOfSight: Error {}
/// A message held back because a change to approvals was asked for while it waited its
/// turn: it would have gone under the approvals being left.
struct ApprovalsWereChanging: Error {}

/// Writes of approval modes under way that every chat holds its messages for.
@Observable
final class ApprovalsHold {
    var count = 0
}

/// One bot's chat: what is stored, and the message being answered right now.
@MainActor
@Observable
public final class ChatModel {
    public enum Phase: Equatable {
        case loading
        case loaded
        /// Something went wrong that trying again might fix.
        case failed(String)
        /// This gateway can't show chats at all. Trying again would not help.
        case unavailable(String)
    }

    public private(set) var phase = Phase.loading
    /// The stored chat, as last read.
    private(set) var stored: [TranscriptItem] = []
    /// The newest row of the stored chat as last read in and shown: what "on screen as far
    /// as it goes" is checked against before a regular chat is noted as read.
    private(set) var newestStoredRow: Int?
    /// What the bot has asked in this chat and is waiting on, and lines for what is over.
    public let questions = ChatQuestions()
    /// When each row shown was said, where known: places the line a question leaves.
    @ObservationIgnored private var storedDates: [TranscriptItem.ID: Date] = [:]
    @ObservationIgnored private var liveDates: [TranscriptItem.ID: Date] = [:]
    /// Each bubble's text with its formatting worked out once, not on every redraw.
    public private(set) var styled: [TranscriptItem.ID: [StyledBlock]] = [:]
    /// What is typed and not yet sent. Kept here so it survives selecting another bot.
    public var draft = ""
    /// The person's last message and the bot's last answer to it, as stored: the only turn
    /// Retry and Undo act on.
    struct LatestTurn: Equatable {
        /// The person's message, by stored row.
        let asked: Int
        /// Its words, without what went with it.
        let words: String
        /// Files or pictures went with it. Retry is not offered: it would send the words alone.
        let hadAttachments: Bool
        /// The bot's last reply after it, if it said anything.
        let answer: Int?
        /// Nothing of the person's came before it in the chat as read.
        let isFirst: Bool

        var rewind: Rewind { Rewind(rowID: asked, emptiesChat: isFirst) }
    }
    private(set) var latest: LatestTurn?
    /// For each turn Hermes counts as the person's in the stored chat, oldest first, whether
    /// it is shown as something else: another bot's message, or Hermes's unmarked notice.
    /// Hermes's own undo and retry would take those, so `/undo` and `/retry` look here first.
    private(set) var turnsNotThePersons: [Bool] = []
    /// The stored chat was read whole, so `turnsNotThePersons` holds every turn there is. A
    /// long chat is read only as far back as its window.
    private(set) var turnsAreAll = false

    /// One of the last `count` turns Hermes would take back is not the person's, or cannot
    /// be known to be: a count that reaches back past what was read of a long chat may take
    /// a turn never looked at.
    func undoWouldTakeAnothers(_ count: Int = 1) -> Bool {
        let count = max(1, count)
        if count > turnsNotThePersons.count, !turnsAreAll { return true }
        return turnsNotThePersons.suffix(count).contains(true)
    }
    /// Reactions on stored rows, by row.
    public private(set) var reactions: [Int: [Reaction]] = [:]
    /// The emoji offered for reacting.
    public static let quickReactions = ["👍", "❤️", "😂", "😮", "🙏", "👀"]
    /// This gateway keeps no reactions, so none are offered.
    private(set) var cannotReact = false
    /// This gateway cannot take messages back, so Retry and Undo are not offered.
    private(set) var cannotRewind = false
    /// Words of a message to give back if the gateway turns out to have taken it back without
    /// asking it again: a Retry or Undo whose outcome was not heard. Settled by the next read
    /// of the chat that comes back, by the row, never by matching words alone.
    private var wordsIfGone: (row: Int, words: String)?
    /// The person's message being asked again, by stored row: it and what follows are not
    /// shown from the stored chat meanwhile. The stored chat itself is left as it was read, so
    /// a retry that does not go shows it again.
    private var askingAgain: Int?
    /// Reactions on their way to the gateway, by row: one after another, the last in line.
    @ObservationIgnored private var reacting: [Int: Task<Void, Never>] = [:]
    /// How many reactions for each row have not been answered. A read of the chat meanwhile
    /// leaves the row as the person last set it.
    @ObservationIgnored private var reactionsUnanswered: [Int: Int] = [:]
    /// Each row's reactions as the gateway last said they were, to go back to when a change
    /// does not go.
    @ObservationIgnored private var confirmedReactions: [Int: [Reaction]] = [:]
    /// Goes up whenever a reaction is set or answered. A read of the chat that began before a
    /// row's last change leaves that row alone, since it may predate the change.
    @ObservationIgnored private var reactionClock = 0
    @ObservationIgnored private var reactionChanged: [Int: Int] = [:]
    /// The notice showing is about a reaction.
    @ObservationIgnored private var reactionProblem = false
    /// Counts asks to put the caret in the composer.
    public private(set) var focusAsks = 0

    /// Puts the caret back in the composer, as after a panel over the chat has closed.
    public func focus() { focusAsks += 1 }
    /// Counts asks to find words in this chat (⌘F).
    public private(set) var findAsks = 0

    /// Opens the field for finding words in the chat, or puts the caret back in it.
    public func find() { findAsks += 1 }

    /// Offers words to send, from a suggestion. Words already being typed are the person's
    /// and stay; either way the caret goes to the composer.
    public func suggest(_ text: String) {
        if messageDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { messageDraft = text }
        focusAsks += 1
    }
    /// Why the last message didn't go through or wasn't finished, until the next one is sent.
    public private(set) var sendProblem: String?
    /// This gateway can't take messages, so there is nothing to type into.
    public private(set) var cannotSend = false
    /// What the person has picked to go with the next message.
    public private(set) var attachments: [PickedFile] = []
    /// What went with the message now on its way, shown under it until the stored chat,
    /// which knows what was attached, takes its place.
    public private(set) var sentAttachments: [PickedFile] = []
    /// The row those belong to: the message on its way, and no other.
    public var sentAttachmentsRow: Int { sentID }
    /// Files picked and still being read. The message waits for them.
    public private(set) var filesBeingRead = 0
    /// Why something picked could not be attached.
    public var attachProblem: String?
    /// This gateway has no way of taking attachments, so none are offered.
    public private(set) var cannotAttach = false
    /// Not while the bot is answering: what is attached goes with a message of its own.
    public var canAttach: Bool { !cannotAttach && !cannotSend && !isWorking && attachments.count + filesBeingRead < Self.mostAttachments }
    static let mostAttachments = 10

    /// Takes files the person picked, dropped or pasted. Read off the main thread; one
    /// that is too large or cannot be read is left out, and said; so are `lost` photos that
    /// could not be had to read.
    public func attach(_ urls: [URL], expected: Int = 0, lost: Int = 0) {
        // Places held for these while they were on their way are theirs to take now.
        filesBeingRead -= min(expected, filesBeingRead)
        guard !cannotAttach else { return }
        attachProblem = nil
        // Places are counted as taken while their files are still being read.
        let room = Self.mostAttachments - attachments.count - filesBeingRead
        if urls.count > room { attachProblem = "At most \(Self.mostAttachments) files go with one message." }
        if let said = PickedFile.couldNotHave(lost, besides: urls.count) { attachProblem = said }
        let taking = Array(urls.prefix(max(room, 0)))
        guard !taking.isEmpty else { return }
        filesBeingRead += taking.count
        Task {
            for url in taking {
                let read = await Task.detached(operation: { PickedFile.read(url) }).value
                filesBeingRead -= 1
                // Found meanwhile that this gateway takes none.
                guard !cannotAttach else { continue }
                switch read {
                case .success(let file): attachments.append(file)
                case .failure(let problem): attachProblem = problem.text
                }
            }
        }
    }

    /// Holds places for files that have been dropped and are not here yet, so nothing is
    /// sent without them meanwhile. Returns how many were held, to hand to `attach`.
    public func expect(_ count: Int) -> Int {
        let held = max(min(count, Self.mostAttachments - attachments.count - filesBeingRead), 0)
        filesBeingRead += held
        return held
    }

    /// Takes a picture that was pasted as a picture, with no file behind it. `data` is
    /// as the pasteboard held it; it is made into a PNG off the main thread.
    public func attach(picture data: Data) {
        guard !cannotAttach, attachments.count + filesBeingRead < Self.mostAttachments else { return }
        attachProblem = nil
        filesBeingRead += 1
        Task {
            let made = await Task.detached(operation: { PickedFile.picture(data, named: "Pasted picture.png") }).value
            filesBeingRead -= 1
            guard !cannotAttach else { return }
            switch made {
            case .success(let file): attachments.append(file)
            case .failure(let problem): attachProblem = problem.text
            }
        }
    }

    public func removeAttachment(_ id: PickedFile.ID) {
        attachments.removeAll { $0.id == id }
        attachProblem = nil
    }

    /// A stored message read for what went with it, once: the view asks every time it draws.
    @ObservationIgnored private var readParts: [String: SentParts] = [:]
    public func parts(of stored: String) -> SentParts {
        if let read = readParts[stored] { return read }
        let read = SentParts(stored: stored)
        if readParts.count > 400 { readParts.removeAll() }
        readParts[stored] = read
        return read
    }

    /// What slash commands have left in this chat, oldest first. Kept in this window only,
    /// for as long as the app runs; never sent or stored.
    public private(set) var notes: [ChatNote] = []
    private var notesMade = 0
    /// A command waiting for the person to agree to it.
    public var confirming: CommandConfirm?
    /// The chat being opened for a command, which any other command waits for.
    public var commandOpen: Task<(GatewayClient, LiveChat), any Error>?

    /// Adds a note after what the chat now ends with, and brings it into sight.
    @discardableResult
    func addNote(_ kind: ChatNote.Kind, asked: String) -> Int {
        notesMade += 1
        notes.append(ChatNote(id: notesMade, kind: kind, asked: asked, after: items.last?.id))
        scrollCount += 1
        return notesMade
    }

    /// Says how a command went in its note. A readout of more than two lines is a card,
    /// whatever its command: a list read as one centred line is hard to follow.
    func finish(_ id: Int, _ text: String, asCard: Bool = false) {
        guard let index = notes.firstIndex(where: { $0.id == id }) else { return }
        notes[index].text = text
        if asCard || text.split(whereSeparator: \.isNewline).count > 2, case .line = notes[index].kind {
            notes[index].kind = .readout
        }
        scrollCount += 1
    }

    public func dismissNote(_ id: Int) { notes.removeAll { $0.id == id } }

    /// Counts the times the stored chat has been put on screen, to know whether a read took.
    public private(set) var shows = 0
    /// Changes to approvals asked for and not yet answered. No message goes meanwhile.
    var approvalsChanging = 0
    /// The roster's hold while it writes approval modes from Settings or to a new bot, shared
    /// by every chat, those made meanwhile too.
    var approvalsHold: ApprovalsHold?
    /// Whether messages are held for a change to approvals, this chat's own or the roster's.
    public var approvalsHeld: Bool { approvalsChanging > 0 || (approvalsHold?.count ?? 0) > 0 }
    /// Said of a message held back for one.
    static let heldForApprovals = "Not sent while approvals were changing. Send it again."
    /// The last change to approvals asked for: each waits for the one before, so they land
    /// in the order asked.
    var approvalQueue: Task<Void, Never>?

    /// Puts back what was to go with a message that did not go.
    private func giveBack(_ files: [PickedFile]) {
        sentAttachments = []
        // Not where they cannot be sent at all: left in the box they would only fail again.
        guard !cannotAttach else {
            attachments = []
            return
        }
        // Ahead of anything picked since, and no more than a message takes.
        attachments = Array((files + attachments).prefix(Self.mostAttachments))
    }
    /// Goes up with each message sent, for the view to follow it to the end of the chat.
    private(set) var sendCount = 0

    /// How far the message being sent has got.
    private enum Stage {
        /// Opening the chat on the gateway. Nothing has been sent.
        case opening
        /// The message is on its way; the gateway has not said it has it.
        case submitting
        case answering
        /// The answer is over and the stored chat is being read to replace what was shown live.
        case settling
    }

    /// What the loop following an answer is told.
    private enum LiveItem {
        case step(TurnEvent)
        /// The chat has been quiet for a while.
        case quiet
        /// Something changed in `send()`: look again.
        case poke
    }

    /// The loop in `deliver` is following an answer, so more can be added to it.
    private var isFollowing = false
    /// Wakes that loop. Nil when there is none.
    private var poke: (() -> Void)?
    /// Messages added mid-answer that the gateway has not answered for yet.
    private var addedInFlight = 0 { didSet { followWork() } }
    /// A turn ending is not the end of the answer; see `deliver`.
    private var followsOn = false
    /// Goes up with every step received and everything sent, to notice either happening
    /// while something else is awaited.
    private var activity = 0
    /// Goes up with each message sent, for the view to follow it to the end of the chat.
    public private(set) var scrollCount = 0
    /// The last message added mid-answer on its way to the bot; each waits for the one before.
    private var adding: Task<Void, Never>?
    /// A message was queued by the gateway and the turn that answers it has not begun.
    private var owesATurn = false { didSet { followWork() } }
    /// Turns seen to begin while the current answer has been followed.
    private var turnsBegun = 0
    /// Words given back to the composer in this exchange, as they now stand at its start.
    private var givenBack = ""
    /// What the person has sent in this exchange, to tell their unanswered message in the
    /// stored chat from someone else's.
    private var ours: [String] = []

    /// The message just sent and the answer arriving, until the stored chat has them. A
    /// hidden one, sent by a page, is not shown as the person's.
    private var sent: (text: String, date: Date, hidden: Bool)?
    /// Parts of the answer that are messages a page added to it, not shown as the person's.
    private var hiddenParts: Set<Int> = []
    /// The answer as the chat shows it. Words arriving faster than the screen can usefully
    /// follow are gathered and shown at most `streamInterval` apart; `turn` is always the
    /// latest, for everything but drawing.
    private var shownTurn: LiveTurn? { didSet { followWork() } }
    @ObservationIgnored private var pendingTurn: LiveTurn?
    @ObservationIgnored private var pendingShow: Task<Void, Never>?
    @ObservationIgnored private var lastShown = ContinuousClock.now
    static let streamInterval = Duration.milliseconds(33)
    private var turn: LiveTurn? {
        // What is shown is read first, so a view reading this follows it even while newer
        // words wait to be shown.
        get { let shown = shownTurn; return pendingTurn ?? shown }
        set {
            pendingTurn = nil
            pendingShow?.cancel()
            pendingShow = nil
            shownTurn = newValue
        }
    }
    private var stage = Stage.opening { didSet { followWork() } }
    private var sending: Task<Void, Never>? { didSet { followWork() } }
    private var stopRequested = false { didSet { followWork() } }
    private(set) var isAbandoned = false
    /// How many times in a row a waiting message is found still unanswered, three seconds
    /// apart, before it is given up on. Five minutes, unless a test wants less.
    var quietChecksAllowed = 100
    private var live: (chat: LiveChat, client: GatewayClient)?
    private var lastStoredDate: Date?
    /// Counts reads of the stored chat, so one that was overtaken, by a newer read or by a
    /// message being sent, leaves the chat alone.
    private var loadCount = 0

    /// Stand-in ids for the rows shown live, below zero so they can't meet a stored row's, and
    /// different for each send so rows kept from an earlier one don't share them.
    private var sentID: Int { -1000 * sendCount }
    /// A part's id is steady for the part's life, so its row and its cached formatting are too.
    private func partID(_ part: LiveTurn.Part) -> Int { sentID - part.id }

    /// A message of ours is with the bot, or on its way, and not finished with.
    public var isWorking: Bool { sending != nil }

    /// The bot has the message and is not saying anything right now.
    public var isWaitingForWords: Bool {
        // Waiting on the person, not working: the question says so itself.
        guard isWorking, stage != .settling, !questions.isWaiting else { return false }
        if case .said? = turn?.parts.last?.content, turn?.isWorking == true { return false }
        // Its turn is over with nothing of ours left to answer: the chat is only followed a
        // while longer, in case another turn begins (`followsOn`), and the bot is not working.
        if turn?.isWorking == false { return owesATurn || addedInFlight > 0 || stopRequested }
        return true
    }

    /// What the bot is doing while nothing is being said, in a word or two. Nil until the
    /// gateway has taken the message: before that there is nothing known to say.
    public var waitingStatus: String? {
        guard isWaitingForWords, stage == .answering else { return nil }
        // Asked to stop, and not yet stopped.
        if stopRequested { return "Stopping…" }
        // Waiting its turn behind another answer, or after one that has finished: the
        // bot is not thinking about this yet, or any more.
        if owesATurn || turn?.isWorking == false { return nil }
        switch turn?.parts.last?.content {
        // It has used a tool, or said something and gone back to work.
        case .used?, .said?: return "Working…"
        case .added?, nil: return "Thinking…"
        }
    }

    // MARK: The bot's face

    /// What the bot is up to over a message of ours, for its face.
    private var doing: FaceWork?
    /// Whose face that is.
    @ObservationIgnored private var faceOf = ""

    /// What the bot is up to, for its face wherever it is shown. Nil at rest, which it goes
    /// back to a few seconds after answering.
    public var work: FaceWork? { questions.isWaiting ? .asking : doing }

    /// The bot's face goes on to whatever is now being done about the message.
    private func followWork() {
        guard sending != nil, stage != .settling else { return finishWork() }
        // A turn that has ended is the end of the work unless another is owed, though the
        // chat is followed a while longer; one that then begins is work again.
        let isOver = stage == .answering && turn?.isWorking == false && !owesATurn && addedInFlight == 0 && !stopRequested
        if isOver { return finishWork() }
        let now: FaceWork.Stage
        if stopRequested {
            now = .stopping
        } else if case .said? = turn?.parts.last?.content, turn?.isWorking == true {
            now = .writing
        } else if stage != .answering || owesATurn || turn?.isWorking == false {
            // As `waitingStatus`: nothing is known to say about it.
            now = .waiting
        } else {
            now = .working
        }
        guard let doing else {
            // Back at rest after a turn, and off again.
            doing = FaceWork(of: faceOf, stage: now)
            return
        }
        if now != doing.stage { self.doing = doing.turned(to: now) }
    }

    /// The bot has finished, pleased with itself if it answered, and goes back to rest.
    private func finishWork() {
        guard let doing, doing.isAtWork else { return }
        let answered = turn?.outcome == .complete && sendProblem == nil && !stopRequested
        let over = doing.turned(to: answered ? .done : .settling)
        self.doing = over
        guard let ends = over.ends else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, ends.timeIntervalSinceNow)))
            // Unless it has been given something else to do.
            if let self, self.doing == over { self.doing = nil }
        }
    }

    /// More can be sent while the bot answers: it goes to the bot at once.
    public var canAddToTurn: Bool { isWorking && stage == .answering && !stopRequested && isFollowing }

    /// A message is opening the chat on the gateway, which nothing else may do meanwhile.
    var isOpeningChat: Bool { isWorking && stage == .opening }

    /// Everything the chat shows, oldest first.
    public var items: [TranscriptItem] {
        guard let sent else { return stored }
        var items = stored
        if let askingAgain, let place = stored.firstIndex(where: { $0.id == TranscriptItem.user(id: askingAgain, text: "").id }) {
            // The message asked again stands where it stood, under the same time stamp.
            items = Array(stored[..<place])
        } else if lastStoredDate.map({ sent.date.timeIntervalSince($0) >= 3600 }) ?? true, !sent.hidden || shownTurn?.parts.contains(where: { !hiddenParts.contains($0.id) }) == true {
            // A page's message shows nothing of its own: the time goes over what the bot says.
            items.append(.date(sent.date))
        }
        if !sent.hidden { items.append(.user(id: sentID, text: sent.text)) }
        for part in shownTurn?.parts ?? [] {
            switch part.content {
            case .said(let text): items.append(.bot(id: partID(part), text: text))
            case .used(let tools): items.append(.activity(id: partID(part), tools: tools))
            case .added(let text): if !hiddenParts.contains(part.id) { items.append(.user(id: partID(part), text: text)) }
            }
        }
        return items
    }

    /// The first stored row someone other than the person said after `date`: where a line
    /// marking what is new goes, over the time and the quiet lines that lead to it. Nil when
    /// everything shown is older, or is the person's own.
    public func firstSaid(after date: Date) -> TranscriptItem.ID? {
        overWhatLeads(to: stored.firstIndex { item in
            switch item {
            case .bot, .fromBot, .notice: (storedDates[item.id] ?? .distantPast).timeIntervalSince(date) > 0.01
            case .date, .activity, .user: false
            }
        }, after: date)
    }

    /// The row at `place`, or the first of the times and tool lines straight above it: they
    /// go with what it says, unless they had been read.
    private func overWhatLeads(to place: Int?, after date: Date? = nil) -> TranscriptItem.ID? {
        guard var place else { return nil }
        while place > 0 {
            switch stored[place - 1] {
            case .date: place -= 1
            case .activity where date.map { (storedDates[stored[place - 1].id] ?? $0).timeIntervalSince($0) > 0.01 } ?? true: place -= 1
            default: return stored[place].id
            }
        }
        return stored[place].id
    }

    /// Where a line marking what is new goes in a chat whose read mark is the gateway's flag
    /// alone (a regular chat): the first stored row someone other than the person said after
    /// the person's last stored message. Nil when there is none.
    public func firstSaidSinceLastTurn() -> TranscriptItem.ID? {
        let lastTurn = stored.lastIndex { if case .user = $0 { true } else { false } }
        let from = lastTurn.map { stored.index(after: $0) } ?? stored.startIndex
        return overWhatLeads(to: stored[from...].firstIndex { item in
            switch item {
            case .bot, .fromBot, .notice: true
            case .date, .activity, .user: false
            }
        })
    }

    /// How far a chat has been read, for the line marking what is new since.
    public enum ReadMark: Equatable, Sendable {
        /// Up to a time, as a bot's chat is.
        case through(Date)
        /// To the person's last message: of a regular chat the gateway says only that it is unread.
        case lastTurn
        /// To its end.
        case all
    }

    /// How far the chat had been read when it was turned to, until it leaves the screen.
    /// Turning to a chat can count it as read at once (a reply to the person that came while
    /// they were elsewhere has been read in already), before its screen can look.
    @ObservationIgnored var readMarkWhenTurnedTo: ReadMark?

    /// The first row said since the chat was read that far: where the line goes.
    public func firstSaid(since mark: ReadMark) -> TranscriptItem.ID? {
        switch mark {
        case .through(let date): firstSaid(after: date)
        case .lastTurn: firstSaidSinceLastTurn()
        case .all: nil
        }
    }

    /// The time of the newest row on screen, where known.
    var newestShown: Date? {
        (Array(storedDates.values) + Array(liveDates.values)).max()
    }

    /// The message being written, wherever it is just now: in the box, or put aside while the
    /// box answers clarifying questions. Words given back or suggested go here, never into
    /// an answer.
    var messageDraft: String {
        get { putAside?.draft ?? draft }
        set { if putAside != nil { putAside?.draft = newValue } else { draft = newValue } }
    }

    /// Puts words in the message being written, ahead of anything typed there: never into
    /// an answer to clarifying questions.
    func putAhead(_ words: String) {
        guard !words.isEmpty else { return }
        messageDraft = messageDraft.isEmpty ? words : words + "\n" + messageDraft
    }

    /// What was in the message box when clarifying questions came, which then takes their
    /// typed answers; it is put back when they go. The question it was put aside for.
    @ObservationIgnored private var putAside: (draft: String, for: UUID)?

    /// Clarifying questions have come or gone: the message box becomes their answer, and
    /// what was being typed is kept aside until it is the message box again. Words typed as
    /// an answer and not sent go with the questions.
    public func clarifyingChanged(to instance: UUID?) {
        if let instance {
            if putAside == nil {
                putAside = (draft, instance)
                draft = ""
            } else if putAside?.for != instance {
                // Another set after the first: what was typed for the first is not its answer.
                putAside?.for = instance
                draft = ""
            }
        } else if let kept = putAside {
            putAside = nil
            draft = kept.draft
        }
    }

    /// Where each question that is over sits among the rows: after the last row said before
    /// it was asked, by row id; under nil, above every row. Questions still open come
    /// after everything, and are not here.
    public var settledQuestions: [TranscriptItem.ID?: [ChatQuestions.Asked]] {
        let over = questions.all.filter { !$0.isOpen }
        guard !over.isEmpty else { return [:] }
        let rows = items
        var dated: [(id: TranscriptItem.ID, date: Date)] = []
        for item in rows {
            let date: Date? = switch item {
            case .date(let date): date
            default: storedDates[item.id] ?? liveDates[item.id]
            }
            if let date { dated.append((item.id, date)) }
        }
        var places: [TranscriptItem.ID?: [ChatQuestions.Asked]] = [:]
        for asked in over {
            // A row with no time of its own goes by its place: only rows with one are counted.
            let after = dated.last { $0.date <= asked.placed }?.id
            places[after, default: []].append(asked)
        }
        return places
    }

    /// Shows the answer as it now stands, working out the formatting of what changed.
    /// The turning to full colour of the words that last arrived in each part of a reply,
    /// while it waits its moment.
    private var settling: [TranscriptItem.ID: Task<Void, Never>] = [:]

    private func publish(_ answer: LiveTurn) {
        // Only more words for what the bot is saying: gathered, and shown with the next lot,
        // so a fast reply is laid out a few dozen times a second, not once for every word.
        if let before = turn, Self.onlyWordsAdded(from: before, to: answer) {
            let wait = Self.streamInterval - (ContinuousClock.now - lastShown)
            if wait > .zero {
                pendingTurn = answer
                if pendingShow == nil {
                    pendingShow = Task { [weak self] in
                        try? await Task.sleep(for: wait)
                        guard !Task.isCancelled, let self, let pending = self.pendingTurn else { return }
                        self.display(pending)
                    }
                }
                return
            }
        }
        display(answer)
    }

    /// The answer differs from the one before only by more words at the end of the last
    /// thing the bot is saying.
    static func onlyWordsAdded(from before: LiveTurn, to after: LiveTurn) -> Bool {
        guard before.parts.count == after.parts.count, let was = before.parts.last, let now = after.parts.last,
              was.id == now.id, before.outcome == after.outcome, before.hasStarted == after.hasStarted,
              case .said(let old) = was.content, case .said(let new) = now.content,
              new.count > old.count, new.hasPrefix(old) else { return false }
        return before.parts.dropLast() == after.parts.dropLast()
    }

    private func display(_ answer: LiveTurn) {
        lastShown = .now
        let before = shownTurn
        turn = answer
        if let sent { liveDates[TranscriptItem.user(id: sentID, text: "").id] = liveDates[TranscriptItem.user(id: sentID, text: "").id] ?? sent.date }
        for part in answer.parts {
            let partKey: TranscriptItem.ID = switch part.content {
            case .said: TranscriptItem.bot(id: partID(part), text: "").id
            case .used: TranscriptItem.activity(id: partID(part), tools: []).id
            case .added: TranscriptItem.user(id: partID(part), text: "").id
            }
            if liveDates[partKey] == nil { liveDates[partKey] = .now }
            guard before?.parts.first(where: { $0.id == part.id }) != part else { continue }
            switch part.content {
            case .said(let text):
                let id = TranscriptItem.bot(id: partID(part), text: "").id
                // The words that have just arrived come in grey and turn to full colour a
                // moment later.
                var fresh = text.count
                if case .said(let was)? = before?.parts.first(where: { $0.id == part.id })?.content, text.hasPrefix(was) {
                    fresh = text.count - was.count
                }
                styled[id] = Self.greying(last: fresh, of: Self.style(reply: text, reusing: styled[id] ?? []))
                // One wait per part of the reply: words after a tool was used are a part of
                // their own, and must not leave the part before them grey.
                settling[id]?.cancel()
                settling[id] = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(380))
                    guard !Task.isCancelled, let self else { return }
                    self.settling[id] = nil
                    guard self.styled[id]?.last?.isGreyed == true else { return }
                    self.styled[id] = Self.style(reply: text, reusing: self.styled[id] ?? [])
                }
            case .added(let text): styled[TranscriptItem.user(id: partID(part), text: "").id] = Self.style(text)
            case .used: break
            }
        }
    }

    /// How many of the chat's latest stored rows are read and shown: a page when the chat is
    /// opened, and a page more each time the person scrolls to the top of what is shown, so a
    /// long chat costs no more to draw than a short one until it is read back.
    static let pageSize = 50
    /// Hermes gives at most this many rows in one read.
    static let mostShown = 500
    public private(set) var window = ChatModel.pageSize
    /// The chat goes back further than what is shown, and more can be read in.
    public private(set) var hasOlder = false
    public private(set) var isLoadingOlder = false

    /// Older rows can be read in just now. Not while an answer is shown live: reading the
    /// stored chat would put it in the answer's place.
    public var canLoadOlder: Bool { hasOlder && !isLoadingOlder && !isWorking && phase == .loaded }

    /// Goes up each time a page of older rows has been shown, in the same moment as the rows:
    /// the view keeps its place by it as they are laid out.
    public private(set) var olderShown = 0
    /// How many rows the chat was last shown for.
    @ObservationIgnored private var windowShown = ChatModel.pageSize

    /// Stable identity for SwiftUI view continuity across draft-to-persisted chat promotion.
    public let viewID = UUID()

    /// The chat as it is open on this connection, if it is: one opened on a connection since
    /// lost is not this one's.
    func liveChat(on client: GatewayClient) -> LiveChat? {
        live?.client === client ? live?.chat : nil
    }

    /// Another read of the chat was asked for while a page of older rows was being read, for
    /// the target as it then was: it is made once that read is done, so nothing overtakes it.
    @ObservationIgnored private var readAfterOlder: ChatTarget?

    /// Reads a page more of the chat's history, above what is shown. True when it is shown.
    /// The window stays as it was if it is not (the read failed, or a message sent meanwhile
    /// set it aside).
    @discardableResult
    public func loadOlder(_ bot: Bot, from roster: RosterModel) async -> Bool {
        await loadOlder(ChatTarget(bot), from: roster)
    }

    @discardableResult
    public func loadOlder(_ target: ChatTarget, from roster: RosterModel) async -> Bool {
        guard canLoadOlder else { return false }
        isLoadingOlder = true
        let was = window, olderBefore = olderShown
        window = min(window + Self.pageSize, Self.mostShown)
        await read(target, from: roster)
        let shown = olderShown != olderBefore
        if !shown, window > was { window = was }
        isLoadingOlder = false
        // What was asked for meanwhile (the chat moved on elsewhere), now, for the target as
        // it was last asked for, with the window as it stands. Any read asked for from here
        // goes straight ahead.
        if let waiting = readAfterOlder {
            readAfterOlder = nil
            await read(waiting, from: roster)
        }
        return shown
    }

    /// The chat is being opened: it shows its latest page again, however far back it was read.
    public func showLatest() {
        window = Self.pageSize
    }

    /// Reads the stored chat. The first time it shows a spinner; after that the chat stays
    /// on screen while it is read again. While a page of older rows is being read, this read
    /// is made after it.
    public func load(_ bot: Bot, from roster: RosterModel) async {
        await load(ChatTarget(bot), from: roster)
    }

    public func load(_ target: ChatTarget, from roster: RosterModel) async {
        if target.isDraft {
            stored = []
            hasOlder = false
            phase = .loaded
            shows += 1
            return
        }
        if isLoadingOlder {
            readAfterOlder = target
            return
        }
        await read(target, from: roster)
    }

    @discardableResult
    private func read(_ target: ChatTarget, from roster: RosterModel) async -> Bool {
        switch target.kind {
        case .bot(let bot):
            return await read(bot, from: roster)
        case .draft:
            stored = []
            hasOlder = false
            phase = .loaded
            shows += 1
            return true
        case .regular:
            guard !isWorking, !isAbandoned else { return false }
            loadCount += 1
            let thisLoad = loadCount
            let asked = window
            let clock = reactionClock
            do {
                let messages = try await roster.messages(for: target, limit: asked)
                guard thisLoad == loadCount, !isAbandoned else { return false }
                freshen(show(messages, asked: asked, readFrom: clock), of: target, through: roster)
                roster.didShow(target)
                return true
            } catch is CancellationError {
                return false
            } catch {
                guard thisLoad == loadCount, !isAbandoned else { return false }
                if phase != .loaded {
                    phase = .failed(roster.text(for: error))
                }
                return false
            }
        }
    }

    /// True when what was read is shown.
    @discardableResult
    private func read(_ bot: Bot, from roster: RosterModel) async -> Bool {
        // Mid-answer the stored chat is behind what is on screen; it is read when the answer ends.
        guard !isWorking, !isAbandoned else { return false }
        loadCount += 1
        let thisLoad = loadCount
        if phase != .loaded { phase = .loading }
        let clock = reactionClock
        let asked = window
        do {
            let messages = try await roster.messages(for: bot, limit: asked)
            guard thisLoad == loadCount, !Task.isCancelled, !isAbandoned else { return false }
            freshen(show(messages, asked: asked, readFrom: clock), of: bot, through: roster)
            // On screen as far as this copy of the bot knew: the roster may count it read.
            roster.didShow(bot)
            return true
        } catch {
            // A load that was cancelled or overtaken has nothing to report. Nor does a
            // failed re-read: the chat already on screen is better than an error.
            guard thisLoad == loadCount, !Task.isCancelled, !(error is CancellationError), phase != .loaded else { return false }
            let text = roster.text(for: error)
            if case GatewayError.unsupported = error { phase = .unavailable(text) } else { phase = .failed(text) }
            return false
        }
    }

    /// Shows the stored chat, and says which files the bot's replies new since it was last
    /// shown name (pages and files handed over): the bot may have written any of them again.
    @discardableResult
    private func show(_ read: [ChatMessage], asked: Int, readFrom clock: Int? = nil) -> (pages: Set<String>, files: Set<String>) {
        // Read for a larger window than there is now (the chat was opened again meanwhile):
        // only the window's worth is shown.
        let messages = read.count > window ? Array(read.suffix(window)) : read
        // The last row as the gateway orders them, not the highest id: after a chat has been
        // compressed Hermes orders rows by where each first stood, so the two can differ.
        newestStoredRow = read.last?.id
        let asked = min(asked, window)
        // A read that came back full may have left older rows behind.
        hasOlder = messages.count >= asked && asked < Self.mostShown
        if asked > windowShown { olderShown += 1 }
        windowShown = asked
        // The stored chat is in full colour; nothing waits to turn.
        for wait in settling.values { wait.cancel() }
        settling = [:]
        let shownBefore = phase == .loaded ? Set(stored.compactMap { if case .bot(let id, _) = $0, id >= 0 { id } else { nil } }) : nil
        let dated = Transcript.dated(from: messages)
        // What each row said when last shown, so a row that has not changed keeps its
        // formatting rather than being read again: the chat is read again after every turn.
        let saidBefore = Dictionary(stored.compactMap { item -> (TranscriptItem.ID, String)? in
            switch item {
            case .bot(_, let text), .user(_, let text): (item.id, text)
            case .fromBot(_, let message): (item.id, message.words)
            default: nil
            }
        }, uniquingKeysWith: { first, _ in first })
        let styledBefore = styled
        stored = dated.map(\.item)
        storedDates = Dictionary(dated.compactMap { row in row.date.map { (row.item.id, $0) } }, uniquingKeysWith: { first, _ in first })
        liveDates = [:]
        lastStoredDate = messages.last?.date
        var read = Dictionary(messages.compactMap { $0.reactions.isEmpty ? nil : ($0.id, $0.reactions) }, uniquingKeysWith: { first, _ in first })
        var confirmed = read
        // A row with a change on its way, or changed since this read began, stays as it is.
        let kept = Set(reactionsUnanswered.filter { $0.value > 0 }.keys)
            .union(reactionChanged.filter { change in clock.map { change.value > $0 } ?? false }.keys)
        for row in kept {
            // What this read found stands as the gateway's word until an answer comes.
            confirmed[row] = confirmedReactions[row] ?? read[row]
            read[row] = reactions[row]
        }
        reactions = read
        confirmedReactions = confirmed
        latest = Self.latestTurn(in: messages, shown: stored)
        let shownAsPersons = Set(stored.compactMap { if case .user(let id, _) = $0 { id } else { nil } })
        turnsNotThePersons = messages
            .filter { $0.isPersons && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { !shownAsPersons.contains($0.id) }
        // Fewer rows than were asked for is all of them.
        turnsAreAll = messages.count < asked
        askingAgain = nil
        // Only a read that holds the whole chat, or reaches back as far as the row, can say
        // whether it is gone; one that cannot leaves the question for a later read.
        if let (row, words) = wordsIfGone, messages.count < asked || messages.first.map({ $0.id <= row }) ?? true {
            wordsIfGone = nil
            // Gone, and not asked again since: a newer row of the person's with the same words.
            let askedAgain = messages.contains { $0.isPersons && $0.id > row && SentParts(stored: $0.text).words == words }
            if !messages.contains(where: { $0.id == row }), !askedAgain, !words.isEmpty {
                let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                draft = typed.isEmpty ? words : words + "\n" + draft
            }
        }
        styled = Dictionary(stored.compactMap { item in
            switch item {
            case .bot(_, let text), .user(_, let text):
                if saidBefore[item.id] == text, let kept = styledBefore[item.id], kept.last?.isGreyed != true { return (item.id, kept) }
                if case .user(let id, _) = item { return (item.id, Self.style(id < 0 ? text : parts(of: text).words)) }
                return (item.id, Self.style(reply: text))
            case .fromBot(_, let message):
                if let kept = styledBefore[item.id], saidBefore[item.id] == message.words { return (item.id, kept) }
                return (item.id, Self.style(reply: message.words))
            default: return nil
            }
        }, uniquingKeysWith: { first, _ in first })
        linesRead = Self.pageLines(in: messages, styled: styled)
        let newestBefore = lastRow
        lastRow = messages.map(\.id).max() ?? lastRow
        // A page whose reply was shown only as it arrived now stands under its stored id:
        // what was sent from it is in the stored chat.
        let pages = Set(styled.flatMap { id, blocks in blocks.compactMap { block -> String? in
            if case .page = block.kind { Self.pageKey(id, block.id) } else { nil }
        } })
        linesSent = linesSent.filter { pages.contains($0.key) }
        showLines()
        sent = nil
        sentAttachments = []
        turn = nil
        phase = .loaded
        shows += 1
        // A note after something no longer shown (a message that was arriving, or one /undo
        // took out) now follows what the chat ends with. One made in an empty chat stays first.
        let shown = Set(stored.map(\.id))
        for index in notes.indices {
            if let after = notes[index].after, !shown.contains(after) { notes[index].after = stored.last?.id }
        }
        // On first showing, nothing is new: what is kept of a file is as fresh as the chat.
        guard let shownBefore else { return ([], []) }
        var named: (pages: Set<String>, files: Set<String>) = ([], [])
        for item in stored {
            // Older rows read in above are not new: only those after the newest seen before.
            guard case .bot(let id, _) = item, !shownBefore.contains(id), id > newestBefore else { continue }
            for block in styled[item.id] ?? [] {
                switch block.kind {
                case .page: named.pages.insert(block.raw)
                case .file: named.files.insert(block.raw)
                default: break
                }
            }
        }
        return named
    }

    /// A reply new to this chat names files the bot may have written again since they were
    /// fetched: what was kept of them is let go, and every page in the chat showing one is
    /// read again, with the files beside it, and drawn again if it changed. A picture or
    /// card already on screen keeps what it showed; the new reply's own is fetched afresh.
    private func freshen(_ named: (pages: Set<String>, files: Set<String>), of bot: Bot, through roster: RosterModel) {
        freshen(named, of: ChatTarget(bot), through: roster)
    }

    private func freshen(_ named: (pages: Set<String>, files: Set<String>), of target: ChatTarget, through roster: RosterModel) {
        guard !named.pages.isEmpty || !named.files.isEmpty else { return }
        roster.forget(named.pages.union(named.files), of: target)
        // A page showing a file named by either, `::preview` or `MEDIA:`, is read again.
        for path in named.pages.union(named.files) { rereads[path] = Self.nextReading() }
    }

    // MARK: Pages that send their bot a message

    /// The grey line under a page that sent its bot something: the words, exactly, and
    /// how the page is getting on with them.
    public struct PageLine: Equatable {
        public enum Status { case updating, updated }
        public let words: String
        /// The file the page shows.
        let path: String
        public var status: Status?
        /// The bot is done, and the page is to be read again before it says Updated.
        var awaitsRead = false
        /// Which send from here it is; 0 for one read from the stored chat.
        var send = 0
        /// Sent from here, and the gateway has not yet said whether it took it.
        var pending = false
        /// The stored row it was read from; 0 for one sent from here.
        var row = 0
    }

    /// The line under each page that has one, by the page's place in the chat (`pageKey`).
    public private(set) var pageLines: [String: PageLine] = [:]
    /// What the stored chat says each page last sent.
    @ObservationIgnored private var linesRead: [String: PageLine] = [:]
    /// What each page sent from here while this chat has been open, oldest first, and how
    /// it went. The last is shown; one the gateway refuses is taken out, so the one before
    /// it shows again.
    @ObservationIgnored private var linesSent: [String: [PageLine]] = [:]
    @ObservationIgnored private var pageSends = 0
    /// The last stored row when a page first sent from here: a stored line from a row
    /// before it cannot be one of those sends.
    @ObservationIgnored private var sendingSince: Int?
    @ObservationIgnored private var lastRow = 0
    /// Told each time a message of the person's has gone to a bot (not a page's): the app
    /// counts them for its request for a star on GitHub (`StarPrompt`).
    public static var personSent: () -> Void = {}
    /// When a page's message last went to the gateway, from any chat.
    static var lastPageMessage: ContinuousClock.Instant?
    /// For a file, the reading the pages showing it are to fetch it at, as the bot may have
    /// written it again: a number from one clock for every file and chat, so a file kept for
    /// one page's reading can be told to be new enough, or not, for another's
    /// (`RosterModel.file`).
    public private(set) var rereads: [String: Int] = [:]
    private static var readings = 0
    private static func nextReading() -> Int {
        readings += 1
        return readings
    }
    /// A page's message has not yet gone. Every page in the chat keeps its height meanwhile,
    /// so none can move a line out of sight between its last check and its going.
    public private(set) var holdsPages = false

    /// A page's place in the chat: the message it stands in, and which block of it.
    public static func pageKey(_ item: TranscriptItem.ID, _ block: Int) -> String { "\(item)#\(block)" }

    /// The line each page has from the stored chat. Hermes keeps nothing that says which
    /// page sent a hidden message, so one is taken to be from the nearest page above it,
    /// if it could have been sent by a page at all; any other is shown nowhere.
    public static func pageLines(in messages: [ChatMessage], styled: [TranscriptItem.ID: [StyledBlock]]) -> [String: PageLine] {
        var lines: [String: PageLine] = [:]
        var lastPage: (key: String, path: String)?
        for message in messages {
            if message.role == "assistant" {
                let id = TranscriptItem.bot(id: message.id, text: "").id
                if let page = styled[id]?.last(where: { if case .page = $0.kind { true } else { false } }) {
                    lastPage = (pageKey(id, page.id), page.raw)
                }
            } else if message.role == "user", message.isHidden, let lastPage {
                let words = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
                // Only what a page could have sent: not one of Hermes's own notices to the bot.
                if PageWords.mayBeSent(words) {
                    lines[lastPage.key] = PageLine(words: words, path: lastPage.path, row: message.id)
                }
            }
        }
        return lines
    }

    /// What was sent from here goes before what was read, wherever the stored chat would
    /// put the same words.
    private func showLines() {
        let lines = Self.merged(read: linesRead, sent: linesSent.compactMapValues(\.last), since: sendingSince)
        if lines != pageLines { pageLines = lines }
        // Until it has gone: once it has, it was seen going, and the check is behind it.
        let holds = linesSent.values.contains { $0.contains(where: \.pending) }
        if holds != holdsPages { holdsPages = holds }
    }

    /// Each page's line: what it sent from here, else what the stored chat says. A stored
    /// line gives way to the same words sent from here only when it is from a row stored
    /// after the first of those sends (`since`), so could be one of them.
    static func merged(read: [String: PageLine], sent: [String: PageLine], since: Int?) -> [String: PageLine] {
        let words = Set(sent.values.map(\.words))
        var lines = read.filter { _, line in !(words.contains(line.words) && line.row > (since ?? .max)) }
        lines.merge(sent) { _, ours in ours }
        return lines
    }

    /// Changes every line sent from here that `where` picks.
    private func changeLines(where picked: (PageLine) -> Bool, in only: String? = nil, _ change: (inout PageLine) -> Void) {
        for key in linesSent.keys where only == nil || key == only {
            for index in linesSent[key, default: []].indices where picked(linesSent[key]![index]) {
                change(&linesSent[key]![index])
            }
        }
    }

    /// Sends the bot words a page asked to send. It goes as a typed message does, stored as
    /// one no one sees, and says whether the gateway took it. The page's line shows the
    /// words at once.
    ///
    /// `seen` says whether the page and its line are still in sight. It is asked again just
    /// before the message goes, which is a moment after the line is drawn, a second after
    /// any page's last message, and perhaps after the chat has been opened: a page that has
    /// gone, or moved its line out of sight, meanwhile sends nothing.
    public func send(fromPage words: String, at key: String, showing path: String, to bot: Bot, through roster: RosterModel, seen: @escaping @MainActor () -> Bool) async -> Bool {
        await send(fromPage: words, at: key, showing: path, to: ChatTarget(bot), through: roster, seen: seen)
    }

    public func send(fromPage words: String, at key: String, showing path: String, to target: ChatTarget, through roster: RosterModel, seen: @escaping @MainActor () -> Bool) async -> Bool {
        guard !cannotSend, phase == .loaded, !isAbandoned else { return false }
        // One at a time from a page: while one has not gone, its line shows it, so no other
        // may go meanwhile under a line that shows something else.
        guard linesSent[key]?.contains(where: \.pending) != true else { return false }
        pageSends += 1
        let number = pageSends
        return await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            let went = send(words, hidden: true, to: target, through: roster, seen: seen) { [weak self] took in
                if let self {
                    switch took {
                    case true?: self.changeLines(where: { $0.send == number }) { $0.pending = false }
                    // Not sent: its line goes, and the one before it shows again.
                    case false?: self.linesSent[key]?.removeAll { $0.send == number }
                    // No answer either way: the words stay, saying nothing of how it went.
                    case nil: self.changeLines(where: { $0.send == number }) { $0.status = nil; $0.pending = false }
                    }
                    self.prune(key)
                    self.showLines()
                }
                done.resume(returning: took == true)
            }
            if went {
                if sendingSince == nil { sendingSince = lastRow }
                linesSent[key, default: []].append(PageLine(words: words, path: path, status: .updating, send: number, pending: true))
                prune(key)
                showLines()
            } else {
                done.resume(returning: false)
            }
        }
    }

    /// Keeps a page's last send the gateway took, or may have, and those after it it has
    /// not answered for yet: what a refusal could give way to, and no more.
    private func prune(_ key: String) {
        guard let lines = linesSent[key], let last = lines.lastIndex(where: { !$0.pending }) else { return }
        linesSent[key] = Array(lines[last...])
    }

    /// Waits until a page's message may go: its line drawn and laid out, a second after any
    /// page's last message, and the page still in sight with its line. Says whether it may.
    /// Waits for any soul being saved to the bot; then a page's message waits its turn, and
    /// goes only if the page is still in sight. Decided last, with nothing awaited after it
    /// by the caller, so a soul asked for meanwhile is waited for and the page asked again.
    private func soulsThenPage(_ seen: (@MainActor () -> Bool)?, for target: ChatTarget, through roster: RosterModel) async -> Bool {
        while true {
            await roster.personalitySettled(for: target)
            let souls = roster.lastSoulSave(for: target)
            guard let seen else { return true }
            guard await Self.pageTurn(seen) else { return false }
            if roster.lastSoulSave(for: target) == souls { return true }
        }
    }

    /// A page's message is counted for the next one's second (`lastPageMessage`) by the
    /// caller, just before it goes, once nothing else can hold it back.
    private static func pageTurn(_ seen: @MainActor () -> Bool) async -> Bool {
        try? await Task.sleep(for: .milliseconds(300))
        while let last = lastPageMessage, ContinuousClock.now - last < .seconds(1), !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1) - (ContinuousClock.now - last))
        }
        return !Task.isCancelled && seen()
    }

    /// An exchange is over. The pages that sent something in it are read again, and say
    /// Updated once they have been, unless it did not end well.
    private func pagesAnswered(well: Bool) {
        var paths = Set<String>()
        changeLines(where: { $0.status == .updating && !$0.awaitsRead }) { line in
            line.awaitsRead = well
            if !well { line.status = nil }
            paths.insert(line.path)
        }
        for path in paths { rereads[path] = Self.nextReading() }
        showLines()
    }

    /// The page at `key` has fetched its file again, or tried to and could not.
    public func pageWasRead(at key: String, well: Bool = true) {
        changeLines(where: { $0.awaitsRead }, in: key) { line in
            line.awaitsRead = false
            line.status = well ? .updated : nil
        }
        showLines()
    }

    /// The person's last message in the stored chat and the bot's last answer after it. A row
    /// the gateway does not count as the person's (a hidden turn) is passed over, as the
    /// gateway's own undo passes over it, and anything after the message goes with it.
    static func latestTurn(in messages: [ChatMessage], shown: [TranscriptItem]) -> LatestTurn? {
        guard let index = messages.lastIndex(where: { $0.isPersons && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return nil }
        let asked = messages[index]
        // The last turn must be shown as the person's. Hermes's unmarked notice of background
        // work is counted as a turn here (`isPersons`), since a Hermes from before its session
        // rules may count it and its undo would then take the notice: so no Undo or Retry past one.
        guard let place = shown.firstIndex(where: { if case .user(asked.id, _) = $0 { true } else { false } }) else { return nil }
        let answer = shown[place...].last(where: { if case .bot = $0 { true } else { false } })
        let parts = SentParts(stored: asked.text)
        var answerID: Int?
        if case .bot(let id, _)? = answer { answerID = id }
        // A picture the gateway could only put as a stand-in, with no place to show it from,
        // went with the message all the same.
        // Read as SentParts reads the placed ones: only a line at the very end. The gateway
        // writes the same line for one the person typed, so Undo keeps the words whole (a
        // stand-in left in the box can be deleted; typed words taken off would be lost).
        let last = parts.words.components(separatedBy: "\n").last?.trimmingCharacters(in: .whitespaces) ?? ""
        let standIn = ["[image]", "[screenshot]"].contains(last)
        return LatestTurn(
            asked: asked.id, words: parts.words, hadAttachments: !parts.files.isEmpty || !parts.images.isEmpty || standIn,
            answer: answerID, isFirst: !messages[..<index].contains(where: \.isPersons)
        )
    }

    /// Retry and Undo can be offered: the chat on screen is the stored one, and nothing is
    /// on its way. While the bot works, Stop is what acts on the turn.
    private var offersTurnActions: Bool {
        phase == .loaded && !isWorking && sent == nil && !cannotSend && !cannotRewind
    }

    /// Undo is offered on this row: the person's last message.
    public func canUndo(_ id: Int) -> Bool { offersTurnActions && latest?.asked == id }

    /// Retry is offered on this row: the bot's last answer, to a message that was words alone.
    public func canRetry(_ id: Int) -> Bool {
        guard offersTurnActions, let latest, latest.answer == id else { return false }
        return !latest.hadAttachments && !latest.words.isEmpty
    }

    /// A reaction can be set on this row: a stored one, while nothing is being sent.
    public func canReact(_ id: Int) -> Bool { id >= 0 && phase == .loaded && !isWorking && !cannotSend && !cannotReact }

    /// The person's reaction on a row, if any.
    public func myReaction(on id: Int) -> String? { reactions[id]?.first(where: \.isPersons)?.emoji }

    public func react(_ emoji: String, to row: Int, of bot: Bot, through roster: RosterModel) {
        react(emoji, to: row, of: ChatTarget(bot), through: roster)
    }

    /// Sets the person's reaction on a stored row; the same one again takes it off. Shown at
    /// once, and sent after any still on its way for that row, so the gateway ends as shown.
    public func react(_ emoji: String, to row: Int, of target: ChatTarget, through roster: RosterModel) {
        guard canReact(row) else { return }
        let before = reactions[row] ?? []
        let chosen: String? = before.first(where: \.isPersons)?.emoji == emoji ? nil : emoji
        reactions[row] = before.filter { !$0.isPersons } + (chosen.map { [Reaction(emoji: $0, author: "user")] } ?? [])
        // Only a reaction's own notice goes; one about a message stays.
        if reactionProblem { sendProblem = nil }
        reactionProblem = false
        reactionsUnanswered[row, default: 0] += 1
        reactionClock += 1
        reactionChanged[row] = reactionClock
        let earlier = reacting[row]
        let task = Task {
            await earlier?.value
            var now: [Reaction]?
            var problem: (any Error)?
            do {
                let client = try await roster.liveClient()
                guard !isAbandoned else { throw CancellationError() }
                let open = try await liveChat(of: target, on: client, through: roster)
                now = try await client.react(chosen, toRow: row, in: open, profile: target.profile)
            } catch {
                problem = error
            }
            reactionsUnanswered[row, default: 1] -= 1
            guard !isAbandoned else { return }
            reactionClock += 1
            reactionChanged[row] = reactionClock
            if let now { confirmedReactions[row] = now }
            let last = reactionsUnanswered[row] == 0
            // With nothing more on its way, the row is as the gateway last said: this answer,
            // or after a failure the last one that came.
            if last { reactions[row] = confirmedReactions[row] ?? [] }
            guard let problem, !(problem is CancellationError) else { return }
            if case GatewayError.unsupported = problem {
                cannotReact = true
            } else {
                sendProblem = GatewayProblem.actionText("react", for: problem)
                reactionProblem = true
            }
        }
        reacting[row] = task
    }

    public func undo(_ bot: Bot, through roster: RosterModel) {
        undo(ChatTarget(bot), through: roster)
    }

    /// Takes the person's last message back out of the chat, with the answer to it, and puts
    /// its words in the composer unless something is already typed there.
    public func undo(_ target: ChatTarget, through roster: RosterModel) {
        guard let latest, canUndo(latest.asked) else { return }
        // Nothing can be sent or read in meanwhile; there is nothing to stop.
        loadCount += 1
        sendProblem = nil
        stage = .settling
        sending = Task {
            do {
                let client = try await roster.liveClient()
                guard !isAbandoned else { throw CancellationError() }
                let open = try await liveChat(of: target, on: client, through: roster)
                // The fence first, then the check: anything said after the check moves the
                // fence, and the gateway then refuses the cut.
                let fence = try await client.rewindFence(in: open, profile: target.profile)
                try await stillLatest(latest, of: target, through: roster)
                // Without an answer it may still have been done: then the next read, which
                // finds the row gone, gives the words back.
                wordsIfGone = (latest.asked, latest.words)
                try await client.undo(latest.rewind, fence: fence, in: open, profile: target.profile)
                wordsIfGone = nil
                if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    draft = latest.words
                    focus()
                } else if !latest.words.isEmpty {
                    sendProblem = "Undone. Its words weren't put in the message box, as something is already typed there."
                }
                if latest.hadAttachments, sendProblem == nil { sendProblem = "Undone. What was attached to it wasn't put back." }
            } catch where !isAbandoned && !(error is CancellationError) {
                // A gateway without it: the feature goes, as any missing method's does.
                if case GatewayError.unsupported = error { cannotRewind = true } else {
                    sendProblem = GatewayProblem.actionText("undo", for: error)
                }
            } catch {}
            // The chat as the gateway now has it.
            settle(target, through: roster, readStored: true)
        }
    }

    public func retry(_ bot: Bot, through roster: RosterModel) {
        retry(ChatTarget(bot), through: roster)
    }

    /// Drops the bot's last answer and asks the person's message again in its place.
    public func retry(_ target: ChatTarget, through roster: RosterModel) {
        guard let latest, let answer = latest.answer, canRetry(answer) else { return }
        send(latest.words, hidden: false, to: target, through: roster, rewinding: latest)
    }

    /// Fails unless the person's last message on the gateway is still the one shown: another
    /// device may have said something meanwhile, and the cut must not take that too.
    private func stillLatest(_ latest: LatestTurn, of target: ChatTarget, through roster: RosterModel) async throws {
        let now: ChatTarget
        switch target.kind {
        case .bot(let bot):
            now = (roster.bots.first(where: { $0.id == bot.id }) ?? bot).chatTarget
        case .regular(let chat):
            now = (roster.regularChats.first(where: { $0.id == chat.id }) ?? chat).chatTarget
        case .draft:
            now = target
        }
        let messages = try await roster.messages(for: now)
        guard !isAbandoned else { throw CancellationError() }
        guard messages.last(where: \.isPersons)?.id == latest.asked else {
            throw GatewayError.rejected(code: 0, message: "Something new was said in the chat meanwhile.")
        }
    }

    @discardableResult
    public func send(to bot: Bot, through roster: RosterModel, words: String? = nil) -> Bool {
        send(to: ChatTarget(bot), through: roster, words: words)
    }

    /// Sends the draft to the bot and follows its answer. While the bot is answering, the
    /// draft goes to it as more for the same answer. `words`, when given, are sent in place
    /// of the draft, which is left alone, and nothing picked goes with them: a message a
    /// slash command hands back. False when nothing could be sent just now.
    @discardableResult
    public func send(to target: ChatTarget, through roster: RosterModel, words: String? = nil) -> Bool {
        let fromBox = words == nil
        let text = (words ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        // Not while a picked file is still being read: it would be left for the next message.
        guard !text.isEmpty || (fromBox && !attachments.isEmpty), !fromBox || filesBeingRead == 0 else { return false }
        return send(text, hidden: false, given: !fromBox, to: target, through: roster)
    }

    /// Sends `text`, from the composer or, `hidden`, from a page. A hidden one leaves the
    /// composer and what is attached alone, is not shown as the person's, does not move the
    /// chat, and tells `receipt` whether the gateway took it: nil when it is not known.
    /// Returns whether it was sent on its way. `given` words came from somewhere other
    /// than the box (a slash command): they leave the box and what is attached alone.
    /// `rewinding` is the turn it is asked again in place of (Retry).
    @discardableResult
    private func send(_ text: String, hidden: Bool, given: Bool = false, to target: ChatTarget, through roster: RosterModel, seen: (@MainActor () -> Bool)? = nil, receipt: ((Bool?) -> Void)? = nil, rewinding: LatestTurn? = nil) -> Bool {
        // Nothing goes while a change to approvals is on its way: it would run under the old ones.
        guard !cannotSend, phase == .loaded, !approvalsHeld else { return false }
        // Words alone can join an answer under way; what is attached waits for a message
        // of its own, and stays in the box until then.
        if canAddToTurn, !text.isEmpty, let live, var answer = turn {
            // Everything the loop following the answer goes by is set here, at once, so it
            // cannot decide the chat is done between this message going and its arriving.
            if !hidden, !given { draft = "" }
            sendProblem = nil
            let part = answer.add(text)
            if hidden { hiddenParts.insert(part) }
            publish(answer)
            addedInFlight += 1
            followsOn = true
            activity += 1
            if !hidden { scrollCount += 1 }
            ours.append(text)
            let thisSend = sendCount
            // One after another, in the order typed: sent side by side, two messages could
            // reach the bot the wrong way round.
            let earlier = adding
            adding = Task {
                await earlier?.value
                var problem: String?
                var arrived = false
                var took = false
                defer { receipt?(took ? true : arrived ? nil : false) }
                // A new soul being saved is had by the turn this may begin, waited for before
                // anything is decided, so a Stop meanwhile keeps this from going. A page's then
                // waits its turn, and goes only if the page is still in sight.
                let mayGo = await soulsThenPage(seen, for: target, through: roster)
                // Stopped, or the answer no longer followed, before its turn to go came: it is not sent.
                // Held back if approvals began changing while it waited its turn: it would go
                // under the approvals being left.
                if approvalsHeld { problem = Self.heldForApprovals }
                if mayGo, !approvalsHeld, thisSend == sendCount, stage == .answering, isFollowing, !stopRequested, !isAbandoned {
                    do {
                        if seen != nil { Self.lastPageMessage = .now }
                        let begunBefore = turnsBegun
                        let receipt = try await live.client.send(text, in: live.chat, profile: target.profile, hidden: hidden)
                        arrived = true
                        took = true
                        if !hidden { Self.personSent() }
                        // Not taken into the running turn, it gets a turn of its own. That turn
                        // may already have been seen to begin, before this receipt got here.
                        if receipt != .joined, thisSend == sendCount, turnsBegun == begunBefore { owesATurn = true }
                        // Stop was pressed while it was on its way: it must not start the bot again.
                        if stopRequested { try? await live.client.stop(live.chat, profile: target.profile) }
                    } catch {
                        switch error {
                        // 4090 covers "it may be queued" as well as a refusal; the gateway's
                        // words say which, and only "nothing was sent" is definite.
                        case GatewayError.rejected(4090, let message)
                            where !message.localizedCaseInsensitiveContains("nothing was sent"):
                            arrived = true
                            problem = GatewayProblem.sendText(for: error, onThisMac: roster.isThisMac, signedIn: roster.isSignedIn)
                        case GatewayError.unsupported, GatewayError.notConnected, GatewayError.rejected:
                            problem = GatewayProblem.sendText(for: error, onThisMac: roster.isThisMac, signedIn: roster.isSignedIn)
                        default:
                            // No answer either way. It stays on screen; the stored chat will tell.
                            arrived = true
                            problem = "The last message may not have been sent. Check the chat before sending it again."
                        }
                    }
                }
                // Another message may have been sent since, as a fresh send.
                guard thisSend == sendCount else { return }
                addedInFlight -= 1
                activity += 1
                if !arrived {
                    // It did not reach the bot. Take it off the screen and give the words back.
                    if var answer = turn {
                        answer.takeBack(part)
                        publish(answer)
                    }
                    if let index = ours.lastIndex(of: text) { ours.remove(at: index) }
                    if !hidden { giveBackAdded(text) }
                }
                if let problem, !stopRequested { sendProblem = problem }
                poke?()
            }
            return true
        }
        // Nor while a command is opening the chat: two openings would leave two live chats.
        guard !isWorking, commandOpen == nil else { return false }
        // A read of the stored chat still on its way would wipe the message off the screen.
        loadCount += 1
        // An earlier exchange the stored chat never came to replace stays on screen: keep it
        // with the stored rows, so it is not lost when this message takes its place.
        if let sent {
            stored = items
            lastStoredDate = sent.date
        }
        sendCount += 1
        if !hidden { scrollCount += 1 }
        ours = [text]
        hiddenParts = []
        owesATurn = false
        givenBack = ""
        // What is typed is the person's own when a message is asked again.
        if !hidden, !given, rewinding == nil { draft = "" }
        sendProblem = nil
        stopRequested = false
        stage = .opening
        sent = (text, .now, hidden)
        turn = LiveTurn()
        styled[TranscriptItem.user(id: sentID, text: text).id] = Self.style(text)
        // What is attached goes with what the person sends, never with a page's message.
        let files = hidden || given || rewinding != nil ? [] : attachments
        if !hidden, rewinding == nil {
            if !given {
                attachments = []
                attachProblem = nil
            }
            sentAttachments = files
        }
        // Shown from here as a message on its way, in place of the one asked again.
        askingAgain = rewinding?.asked
        faceOf = target.key
        doing = FaceWork(of: faceOf)
        sending = Task { await deliver(text, hidden: hidden, with: files, to: target, through: roster, seen: seen, receipt: receipt, rewinding: rewinding) }
        return true
    }

    private func deliver(_ text: String, hidden: Bool = false, with files: [PickedFile] = [], to target: ChatTarget, through roster: RosterModel, seen: (@MainActor () -> Bool)? = nil, receipt: ((Bool?) -> Void)? = nil, rewinding: LatestTurn? = nil) async {
        // Kept here as well as in `turn`, so nothing that clears the screen can leave this waiting.
        var answer = LiveTurn()
        var accepted = false
        // Whether the gateway took it, said once: as soon as it did, or when it is known it did not.
        var told = false
        func tell(_ took: Bool?) {
            guard !told else { return }
            told = true
            receipt?(took)
        }
        defer { tell(false) }
        // Words not sent go back to the composer, unless a page sent them.
        let unsent = hidden ? "" : text
        /// Takes back what was handed over for this message, while it has not gone.
        var staged: (() -> Void)?
        defer { if !accepted { staged?() } }
        var activeTarget = target
        do {
            let client = try await roster.liveClient()
            // Left for another gateway meanwhile: that connection is not this chat's to use.
            guard !isAbandoned else { throw CancellationError() }
            // A new soul being saved is had by this turn: the chat is told to take it up, or a
            // chat not started yet starts with it, before anything goes.
            await roster.personalitySettled(for: activeTarget)
            try Task.checkCancellation()
            guard !isAbandoned else { throw CancellationError() }
            var open = try await liveChat(of: activeTarget, on: client, through: roster)
            if activeTarget.isDraft {
                    // What the chat was made with, which after a first try whose answer was lost
                // may not be what the pickers say now.
                let made = roster.regularState.draftCreation
                let modelLabel = (made.map { $0.model?.model } ?? roster.regularState.draftModel?.model) ?? roster.mainBot?.model
                let created = roster.promoteDraftChat(
                    to: open,
                    profile: activeTarget.profile,
                    client: client,
                    firstPrompt: text.isEmpty ? "New Chat" : text,
                    modelLabel: modelLabel
                )
                activeTarget = ChatTarget(created)
            }
            // The fence first, then the check: anything said after the check moves the fence.
            var fence: RewindFence?
            if let rewinding {
                fence = try await client.rewindFence(in: open, profile: activeTarget.profile)
                try await stillLatest(rewinding, of: activeTarget, through: roster)
            }
            // Pictures from a message that did not go may still be waiting in this chat.
            // Nothing is sent into it until they are known to be gone.
            open = try await emptied(open, of: activeTarget, on: client, through: roster)
            let steps = await client.turnEvents(in: open)
            try Task.checkCancellation()
            // What is attached is handed to the gateway first, and the message then names it.
            var message = text
            var pictures: [StagedPicture] = []
            if !files.isEmpty {
                // Whatever happens from here until the gateway has said it has the
                // message, the pictures handed over are taken back.
                let into = open
                let targetForTakeBack = activeTarget
                staged = { [weak self] in self?.takeBack(in: into, on: client, for: targetForTakeBack, through: roster) }
                (message, pictures) = try await attach(files, to: text, in: open, on: client, for: activeTarget, through: roster)
            }
            // Any soul saved while the files went, and a page's turn.
            guard await soulsThenPage(seen, for: activeTarget, through: roster) else {
                try Task.checkCancellation()
                throw PageOutOfSight()
            }
            try Task.checkCancellation()
            guard !isAbandoned else { throw CancellationError() }
            // A change to approvals asked for while this waited goes first: sent now, it
            // would run under the approvals being left. Nothing is awaited from here to the send.
            guard !approvalsHeld else { throw ApprovalsWereChanging() }
            stage = .submitting
            if seen != nil { Self.lastPageMessage = .now }
            let receipt = try await client.send(message, in: open, profile: activeTarget.profile, pictures: pictures, hidden: hidden, rewinding: rewinding?.rewind, fence: fence)
            accepted = true
            tell(true)
            staged = nil
            if !hidden { Self.personSent() }
            // They went with it.
            roster.picturesWent(in: open)
            try Task.checkCancellation()
            stage = .answering
            // The bot was already working and took the message into that work.
            if receipt == .joined { answer.joinRunningTurn() }
            publish(answer)
            // Sent to a bot that was already working, or with more sent mid-answer, a turn
            // ending is not the end: the answer may come in a later turn, or in several. From
            // then on the chat is followed until it has gone quiet with nothing of the
            // person's left unanswered in the stored chat.
            followsOn = receipt != .started
            owesATurn = receipt == .queued
            turnsBegun = 0
            addedInFlight = 0
            activity = 0

            let (items, feed) = AsyncStream.makeStream(of: LiveItem.self)
            let pump = Task {
                for await step in steps {
                    activity += 1
                    feed.yield(.step(step))
                }
                // The events have run out. That counts as something happening, so a read of
                // the stored chat under way does not go on to settle as if all were well.
                activity += 1
                feed.finish()
            }
            poke = { feed.yield(.poke) }
            isFollowing = true
            var quiet: Task<Void, Never>?
            var quietChecks = 0
            var sawATurnEnd = false
            var gaveUp = false
            /// The loop ended by deciding the answer was over, not by the events running out.
            var finished = false
            /// Asks for a nudge if the chat stays quiet for a while.
            func nudge() {
                quiet?.cancel()
                quiet = Task {
                    try? await Task.sleep(for: .seconds(3))
                    if !Task.isCancelled { feed.yield(.quiet) }
                }
            }
            // A message that had to wait may never be reached, and then nothing at all
            // arrives: start the clock now, not at the first turn's end.
            if followsOn { nudge() }
            defer {
                isFollowing = false
                poke = nil
                pump.cancel()
                quiet?.cancel()
            }
            listening: for await item in items {
                // `turn` is the one copy: a message added mid-answer changes it from send().
                answer = turn ?? answer
                switch item {
                case .poke:
                    // Something was sent or heard back about. Between turns, wait on for
                    // whatever turn that brings.
                    if !answer.isWorking { nudge() }
                case .quiet:
                    // A nudge that crossed with our turn beginning is stale.
                    guard !(answer.isWorking && answer.hasStarted) else { continue }
                    // Something sent mid-answer has not been heard back about yet.
                    guard addedInFlight == 0 else {
                        nudge()
                        continue
                    }
                    if sawATurnEnd {
                        // A turn ended and no further one began. If the stored chat still ends
                        // on something the person said, it has yet to be answered.
                        let seenBefore = activity
                        var stored: [ChatMessage]?
                        if !isAbandoned {
                            // The roster first: an answer can move the chat on to a new id.
                            // And it may have written again to a file it handed over before.
                            roster.answered(activeTarget)
                            let now: ChatTarget?
                            switch activeTarget.kind {
                            case .bot(let bot):
                                _ = await roster.refreshBots()
                                now = roster.bots.first(where: { $0.id == bot.id }).map(ChatTarget.init)
                            case .regular(let chat):
                                _ = await roster.refreshRegularChats()
                                now = (roster.regularChats.first(where: { $0.id == chat.id }) ?? chat).chatTarget
                            case .draft:
                                now = nil
                            }
                            // Checked again before the read, which goes to whatever gateway is current.
                            if !isAbandoned, let now {
                                stored = try? await roster.messages(for: now)
                            }
                        }
                        // Something happened during that read: deal with it before deciding.
                        guard activity == seenBefore else {
                            nudge()
                            continue
                        }
                        // Done when nothing is owed and the chat was read and does not end
                        // on something of the person's. A read that failed settles nothing,
                        // and a queued message's row can sit above the answer before it.
                        if !owesATurn, let last = stored?.last, !(last.role == "user" && isOurs(last.text)) {
                            finished = true
                            break listening
                        }
                    }
                    // Still waiting for a turn. Not for ever: the gateway drops a waiting
                    // message without a word when someone stops the bot. Shorter would give
                    // up on a bot that is only deep in one long piece of work.
                    quietChecks += 1
                    guard quietChecks < quietChecksAllowed else {
                        gaveUp = true
                        finished = true
                        break listening
                    }
                    nudge()
                case .step(let step):
                    if step == .started {
                        // Whichever turn this is, a queued message of ours is not kept waiting
                        // on the strength of a flag: from here the stored chat says if it is.
                        turnsBegun += 1
                        owesATurn = false
                    }
                    if !answer.isWorking {
                        // A turn ended while something of ours may still have been waiting. A
                        // new turn beginning says it was, and that turn answers it.
                        switch step {
                        case .started:
                            quiet?.cancel()
                            quietChecks = 0
                            // After something added mid-answer it is the same answer carrying
                            // on. Otherwise what came before was someone else's: start again.
                            if answer.hasAdditions { answer.carryOn() } else { answer = LiveTurn() }
                        case .trouble(let reason), .finished(_, .failed(let reason)):
                            // Ours could not begin. With nothing else on its way, that is the end.
                            sendProblem = reason.isEmpty ? "The bot couldn't start on the message." : reason
                            if addedInFlight == 0 {
                                finished = true
                                break listening
                            }
                            continue
                        default:
                            continue
                        }
                    }
                    answer.apply(step)
                    publish(answer)
                    if followsOn, answer.isWorking, !answer.hasStarted {
                        // Another turn is still talking, so the chat is not quiet.
                        quietChecks = 0
                        nudge()
                    }
                    guard !answer.isWorking else { continue }
                    var over = !(followsOn || addedInFlight > 0) || stopRequested
                    // A turn that failed is not followed by another: say why now.
                    if case .failed = answer.outcome, addedInFlight == 0 { over = true }
                    guard !over else {
                        finished = true
                        break listening
                    }
                    sawATurnEnd = true
                    nudge()
                }
            }
            // Nothing can be added from here on: the loop that would follow it has gone.
            isFollowing = false
            answer = turn ?? answer
            if !finished {
                // The events ran out first: Stop gave up waiting, or the connection went,
                // perhaps between two turns with an answer still to come.
                guard stopRequested else { throw GatewayError.connectionLost("") }
                if answer.isWorking {
                    answer.endStopped()
                    publish(answer)
                }
            }
            if stopRequested {
                sendProblem = nil
            } else if gaveUp {
                sendProblem = "The bot hasn't started on this message. It may have been dropped; check before sending it again."
            } else if case .failed(let reason) = answer.outcome {
                sendProblem = reason.isEmpty ? "The bot couldn't finish its answer." : reason
            }
            settle(activeTarget, through: roster, readStored: true)
        } catch {
            if let rewinding, stage == .opening || stage == .submitting {
                // A retry that did not go: the gateway's chat says what is left. The words are
                // given back only if the message was taken back and not asked again.
                if case GatewayError.unsupported = error { cannotRewind = true } else if error is ApprovalsWereChanging {
                    sendProblem = Self.heldForApprovals
                } else if !stopRequested {
                    sendProblem = GatewayProblem.actionText("retry", for: error)
                }
                let open = stage == .submitting && stopRequested ? live : nil
                live = nil
                sent = nil
                turn = nil
                // Shown as it was read until the read below says otherwise.
                askingAgain = nil
                // Once the request that cuts has gone, the cut may have been made with the
                // message not asked again (the session authority cuts first; a refusal can
                // come after it). The next read says. Before that, nothing was cut.
                if stage == .submitting { wordsIfGone = (rewinding.asked, text) }
                settle(activeTarget, through: roster, readStored: true, stopping: open)
                return
            }
            switch stage {
            case .opening:
                // Never sent. Put the words back; say why, unless it was Stop.
                giveBack(unsent)
                giveBack(files)
                if case GatewayError.unsupported = error { cannotSend = true }
                // A page that went out of sight before its message could go: nothing to say.
                if error is ApprovalsWereChanging {
                    sendProblem = Self.heldForApprovals
                } else if !stopRequested, !(error is PageOutOfSight) {
                    // For a bot or draft with no chat yet, what the gateway lacks is starting one.
                    if case GatewayError.unsupported = error, activeTarget.storedChat == nil {
                        sendProblem = activeTarget.isRegular
                            ? "This gateway can't start a new chat."
                            : "This gateway can't start a new bot's chat."
                    } else {
                        sendProblem = GatewayProblem.sendText(for: error, onThisMac: roster.isThisMac, signedIn: roster.isSignedIn)
                    }
                }
                settle(activeTarget, through: roster, readStored: false)
            case .submitting:
                // Refused outright, as opposed to no answer either way.
                let refused = switch error {
                case GatewayError.unsupported, GatewayError.notConnected, GatewayError.rejected: true
                default: false
                }
                if refused {
                    if case GatewayError.unsupported = error { cannotSend = true }
                    giveBack(unsent)
                    giveBack(files)
                    // The open chat may be what the gateway refused; open it afresh next time.
                    live = nil
                    sendProblem = GatewayProblem.sendText(for: error, onThisMac: roster.isThisMac, signedIn: roster.isSignedIn)
                    // 4090 covers both "nothing was sent" and "it may be queued"; the gateway's
                    // own words, shown above, say which, and the stored chat settles it.
                    var mayHaveIt = false
                    if case GatewayError.rejected(4090, _) = error { mayHaveIt = true }
                    if case GatewayError.rejected(_, let message) = error, message.localizedCaseInsensitiveContains("nothing was sent") { mayHaveIt = false }
                    tell(mayHaveIt ? nil : false)
                    settle(activeTarget, through: roster, readStored: mayHaveIt)
                } else {
                    // Stopped, or no answer either way. The bot has it or may have it, so
                    // stop it if that was asked, and let the stored chat say what happened.
                    let open = live
                    if !accepted {
                        tell(nil)
                        giveBack(unsent)
                        giveBack(files)
                        live = nil
                        sendProblem = "The message may not have been sent. Check the chat before sending it again."
                    }
                    settle(activeTarget, through: roster, readStored: true, stopping: stopRequested ? open : nil)
                }
            default:
                // Lost mid-answer. What arrived stays on screen until the chat is read again.
                live = nil
                sendProblem = "Lost the connection while the bot was answering. The rest will be here when the chat is opened again."
                settle(activeTarget, through: roster, readStored: false)
            }
        }
    }

    /// Hands each file to the gateway and returns the message to send, with what was
    /// handed over: the words, and a reference for each file that is not a picture. Where
    /// the session authority handles chats, pictures are only held on the gateway, and are
    /// returned to be named on the message; nothing waits in the chat there.
    ///
    /// A picture handed over waits on the gateway for the next message in that chat, so
    /// one left there would go with whatever is sent next. So the file on its way is
    /// never cut short: it is let finish even if the send is stopped meanwhile, so that
    /// every picture the gateway has is known, and can be taken back. No more are begun.
    private func attach(_ files: [PickedFile], to text: String, in open: LiveChat, on client: GatewayClient, for target: ChatTarget, through roster: RosterModel) async throws -> (message: String, pictures: [StagedPicture]) {
        let profile = target.profile
        let held = await client.usesSessionAuthority
        // Written down before the first picture goes, and kept by the roster rather than
        // here: if this chat is left part way, whoever sends into it next still knows.
        if !held, files.contains(where: \.isPicture) { roster.picturesMayWait(in: open) }
        // Off the main thread: making a large file into text for sending takes a moment.
        // The one on its way is let finish, so that where the gateway put it is known;
        // no more are begun once the send is stopped or the chat left.
        let stopped = OSAllocatedUnfairLock(initialState: false)
        let staging = Task.detached { () -> (attached: [Attached], failure: (any Error)?) in
            var attached: [Attached] = []
            for file in files {
                if stopped.withLock({ $0 }) { return (attached, CancellationError()) }
                do {
                    // That route takes no BMP as a picture: it goes as a PNG.
                    let file = held ? try file.asHeldPicture() : file
                    if stopped.withLock({ $0 }) { return (attached, CancellationError()) }
                    // Noted before it goes, and kept until the gateway answers about it.
                    if !held, file.isPicture {
                        await roster.pictureGoes(in: open)
                        // Stopped while that was being noted: it does not go.
                        if stopped.withLock({ $0 }) {
                            await roster.pictureAnswered(in: open)
                            return (attached, CancellationError())
                        }
                    }
                    let one = file.isPicture
                        ? try await client.attachImage(file.data, named: file.name, in: open, profile: profile)
                        : try await client.attachFile(file.data, named: file.name, type: file.type, in: open, profile: profile)
                    if case .image(let path, _) = one {
                        await roster.pictureWaits(at: path, in: open)
                        await roster.pictureAnswered(in: open)
                    }
                    attached.append(one)
                } catch {
                    // With no answer either way, the gateway may queue it after any count it gives.
                    if !held, file.isPicture, Self.answered(error) { await roster.pictureAnswered(in: open) }
                    return (attached, error)
                }
            }
            return (attached, nil)
        }
        // Waited for whatever happens to this send: its own task is not the one cancelled.
        // The caller takes back what was handed over if this throws.
        // Whoever sends into this open chat next waits for it too, this screen or another.
        roster.afterPictureWork(in: open) { _ = await staging.value }
        let (attached, failure) = await withTaskCancellationHandler {
            await staging.value
        } onCancel: {
            stopped.withLock { $0 = true }
        }
        if let failure {
            // A gateway with no such method is not one that cannot be sent to.
            if case GatewayError.unsupported = failure {
                cannotAttach = true
                throw GatewayError.rejected(code: 0, message: "This gateway doesn't take attachments.")
            }
            throw failure
        }
        try Task.checkCancellation()
        let references = attached.compactMap { item -> String? in
            if case .file(let reference, _) = item { return reference }
            return nil
        }
        let pictures = attached.compactMap { item -> StagedPicture? in
            if case .staged(let picture) = item { return picture }
            return nil
        }
        var message = ([text] + references).filter { !$0.isEmpty }.joined(separator: " ")
        // Pictures and no words: Hermes's own stand-in for the words, which it takes out again.
        if message.isEmpty {
            message = attached.compactMap { item -> String? in
                switch item {
                case .image(_, let name): "[User attached image: \(name)]"
                case .staged(let picture): "[User attached image: \(picture.name)]"
                case .file: nil
                }
            }.joined(separator: "\n")
        }
        // What the stored chat will hold for it, to know it for our own.
        ours = [message]
        return (message, pictures)
    }

    /// Takes back pictures handed to the gateway for a message that did not go. In a task
    /// of its own, since the send it belonged to may be the very thing that was stopped;
    /// the next send into this chat waits for it, and checks what it left.
    private func takeBack(in open: LiveChat, on client: GatewayClient, for target: ChatTarget, through roster: RosterModel) {
        guard roster.picturesWaiting(in: open) != nil else { return }
        let profile = target.profile
        roster.afterPictureWork(in: open) { _ = await Self.takeBack(in: open, on: client, profile: profile, through: roster) }
    }

    /// Asks the gateway to take back each picture known to wait in `open`, and then how
    /// many are left. True when it says none: only then is the chat's note cleared. A
    /// picture the gateway took without our hearing so is not known by its place, so
    /// taking back the known ones is no proof on its own.
    private static func takeBack(in open: LiveChat, on client: GatewayClient, profile: String, through roster: RosterModel) async -> Bool {
        guard let paths = roster.picturesWaiting(in: open) else { return true }
        var left: Int?
        for path in paths + [GatewayClient.noPicture] {
            do {
                left = try await client.detachImage(at: path, in: open, profile: profile)
            } catch GatewayError.unsupported where paths.isEmpty {
                // A gateway that knows nothing of pictures, and took none: none wait.
                left = 0
            } catch {
                left = nil
            }
        }
        guard left == 0, !roster.picturesMayLandLate(in: open) else { return false }
        roster.picturesWent(in: open)
        return true
    }

    /// The gateway answered the request, so it has done whatever it was going to do with it.
    nonisolated private static func answered(_ error: any Error) -> Bool {
        switch error {
        case GatewayError.rejected, GatewayError.unsupported, GatewayError.unexpectedReply: true
        default: false
        }
    }

    /// The open chat with nothing waiting in it from a message that did not go. If the
    /// gateway cannot be got to say so, and the bot is not at work in it, the open chat
    /// is closed and opened afresh, which drops whatever waited. A chat the bot is at
    /// work in is never closed for this, nor one the gateway will not speak for: then
    /// nothing is sent.
    private func emptied(_ open: LiveChat, of target: ChatTarget, on client: GatewayClient, through roster: RosterModel) async throws -> LiveChat {
        await roster.pictureWorkEnded(in: open)
        guard roster.picturesWaiting(in: open) != nil else { return open }
        guard !isAbandoned else { throw CancellationError() }
        if await Self.takeBack(in: open, on: client, profile: target.profile, through: roster) { return open }
        let waiting = GatewayError.rejected(code: 0, message: "A picture from a message that didn't go may still be waiting on the gateway, and would go with this one. Try again when the bot has finished what it is doing.")
        guard let chat = target.storedChat, await client.isAnswering(in: chat, profile: target.profile) == false else { throw waiting }
        do {
            try await client.close(open, profile: target.profile)
        } catch {
            throw waiting
        }
        roster.picturesWent(in: open)
        live = nil
        guard !isAbandoned else { throw CancellationError() }
        return try await liveChat(of: target, on: client, through: roster)
    }

    /// One of our own messages, as the stored chat holds it: alone, or joined to others the
    /// gateway merged it with while they waited.
    private func isOurs(_ stored: String) -> Bool {
        // Without what the gateway adds after a message that had attachments.
        let stored = SentParts(stored: stored).asSent
        let pieces = stored.components(separatedBy: "\n\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return ours.contains { stored.trimmingCharacters(in: .whitespacesAndNewlines) == $0 || pieces.contains($0) }
    }

    /// Puts the words of an added message that was not sent back in the composer: after any
    /// given back before it, so they read in the order sent, and ahead of anything typed since.
    private func giveBackAdded(_ text: String) {
        if !givenBack.isEmpty, messageDraft.hasPrefix(givenBack) {
            let typed = messageDraft.dropFirst(givenBack.count)
            givenBack += "\n" + text
            messageDraft = givenBack + typed
        } else {
            givenBack = text
            messageDraft = messageDraft.isEmpty ? text : text + "\n" + messageDraft
        }
    }

    /// Puts unsent words back in the composer, ahead of anything typed since.
    private func giveBack(_ text: String) {
        sent = nil
        sentAttachments = []
        turn = nil
        putAhead(text)
    }

    /// Ends a send. `isWorking` stays true until the stored chat has replaced what was shown
    /// live, so nothing can be sent into that gap and then wiped by the read.
    private func settle(
        _ target: ChatTarget, through roster: RosterModel, readStored: Bool,
        stopping open: (chat: LiveChat, client: GatewayClient)? = nil
    ) {
        stage = .settling
        // Words gathered and not yet shown are shown: what arrived stays on screen if the
        // chat is not read again.
        if let pending = pendingTurn {
            display(pending)
            if case .regular(let chat) = target.kind, !pending.reply.isEmpty {
                roster.updateRegularChatPreview(chat.id, text: pending.reply, bumpLastActive: true)
            }
        }
        guard !isAbandoned else {
            sending = nil
            return
        }
        // A new task: this one may have been cancelled by Stop, and a cancelled task can
        // neither stop the bot nor read the chat.
        let adding = adding
        sending = Task {
            // A message added mid-answer may still be on its way. Nothing new is sent into
            // this chat until it has landed or been given up.
            await adding?.value
            if let open { try? await open.client.stop(open.chat, profile: target.profile) }
            // Before the stored chat takes the place of what was shown live: a page in a reply
            // shown only live is read again too.
            pagesAnswered(well: readStored && sendProblem == nil && !stopRequested)
            if readStored, !isAbandoned {
                let clock = reactionClock
                let asked = window
                var shown: ChatTarget?
                switch target.kind {
                case .bot(let bot):
                    // The roster first: an answer can move the chat on to a new id.
                    _ = await roster.refreshBots()
                    // Checked again before the read, which goes to whatever gateway is current.
                    // A bot whose first chat the roster does not yet show has no stored chat to
                    // read: what is on screen stays, rather than being taken for an empty chat.
                    if !isAbandoned, let now = roster.bots.first(where: { $0.id == bot.id }), now.chat != nil || bot.chat != nil {
                        let resolved = ChatTarget(now)
                        if let messages = try? await roster.messages(for: resolved, limit: asked), !isAbandoned {
                            freshen(show(messages, asked: asked, readFrom: clock), of: resolved, through: roster)
                            shown = resolved
                        }
                    }
                case .regular(let chat):
                    _ = await roster.refreshRegularChats()
                    if !isAbandoned {
                        let resolved = ChatTarget(roster.regularChats.first(where: { $0.id == chat.id }) ?? chat)
                        if let messages = try? await roster.messages(for: resolved, limit: asked), !isAbandoned {
                            freshen(show(messages, asked: asked, readFrom: clock), of: resolved, through: roster)
                            shown = resolved
                        }
                    }
                case .draft:
                    break
                }
                sending = nil
                // The answer is on screen as stored, so the roster may count it read, and
                // need not read it in again.
                if let shown {
                    roster.didShow(shown)
                } else if target.isRegular {
                    // The stored chat could not be read: it is tried again, so an answer
                    // watched as it came is still noted as read.
                    roster.catchUpRegularShowing(force: true)
                }
            }
            sending = nil
            // The turn is over: the sidebar's line is the gateway's again.
            if case .regular(let chat) = target.kind { roster.endLivePreview(chat.id) }
        }
    }

    /// Stop can do something: a message is on its way to the bot or being answered.
    public var canStop: Bool { isWorking && stage != .settling && !stopRequested }

    /// The gateway this chat belongs to is being left. Nothing begun here may go on to read
    /// from or write to whatever gateway comes next.
    func abandon() {
        isAbandoned = true
        sending?.cancel()
        commandOpen?.cancel()
        // Nothing asked about here may be agreed to for whatever gateway comes next.
        leave()
    }

    /// Counts the times this chat has been left, so a question prepared for it before is
    /// not asked when it is next shown.
    private(set) var leaves = 0

    /// The chat is no longer showing: what it was asking goes, as answered with Cancel.
    public func leave() {
        leaves += 1
        readMarkWhenTurnedTo = nil
        let pending = confirming
        confirming = nil
        pending?.cancel()
    }

    /// Waits until no message of this chat's is being sent or answered.
    public func settled() async {
        while let task = sending {
            await task.value
            // One that is over and still in place is not waited on again.
            if sending == task { return }
        }
    }

    public func stop(_ bot: Bot) {
        stop(ChatTarget(bot))
    }

    /// Stops the message being sent or answered. On the gateway this stops whatever the bot
    /// is doing in this chat and drops anything waiting behind it.
    public func stop(_ target: ChatTarget) {
        guard canStop else { return }
        stopRequested = true
        guard stage == .answering, let live else {
            // Not known to be with the bot yet: stop the sending itself.
            sending?.cancel()
            return
        }
        let answering = sending
        let thisSend = sendCount
        Task {
            do {
                try await live.client.stop(live.chat, profile: target.profile)
            } catch {
                // Not stopped, so keep following the answer, if it is still this one.
                if thisSend == sendCount, stage == .answering {
                    stopRequested = false
                    sendProblem = "Couldn't stop the bot."
                }
                return
            }
            // The gateway ends a running turn within moments. It says nothing about a message
            // that was still waiting its turn, so don't wait for long.
            try? await Task.sleep(for: .seconds(3))
            if thisSend == sendCount, stage == .answering, stopRequested { answering?.cancel() }
        }
    }

    func usage(for bot: Bot) async -> ChatUsage? {
        await usage(for: ChatTarget(bot))
    }

    /// How full the open chat is and what it has used. Nil when it is not open, or the
    /// gateway can't say.
    func usage(for target: ChatTarget) async -> ChatUsage? {
        guard let live else { return nil }
        return try? await live.client.usage(of: live.chat, profile: target.profile)
    }

    func liveChat(of bot: Bot, on client: GatewayClient, through roster: RosterModel) async throws -> LiveChat {
        try await liveChat(of: ChatTarget(bot), on: client, through: roster)
    }

    /// The open chat on this connection, opened on first use. A bot or draft that has never
    /// had a chat gets one started.
    func liveChat(of target: ChatTarget, on client: GatewayClient, through roster: RosterModel) async throws -> LiveChat {
        if let live, live.client === client { return live.chat }
        let open: LiveChat
        var started = false
        switch target.kind {
        case .bot(let bot):
            if let chat = bot.chat {
                open = try await client.openChat(chat, profile: bot.name)
            } else {
                do {
                    open = try await client.startChat(profile: bot.name)
                    started = true
                } catch let refusal as GatewayError {
                    guard case .rejected = refusal else { throw refusal }
                    // Perhaps the bot has a chat after all, started somewhere else since the
                    // roster was read: the gateway would not make a second. Find that one and
                    // open it. If there is none, the refusal was about something else: say so.
                    await roster.refreshBots()
                    guard !isAbandoned else { throw CancellationError() }
                    guard let chat = roster.bots.first(where: { $0.id == bot.id })?.chat else { throw refusal }
                    open = try await client.openChat(chat, profile: bot.name)
                }
            }
            guard !isAbandoned else { throw CancellationError() }
            if started { roster.started(open, for: bot) }
        case .regular(let chat):
            open = try await client.openChat(chat.chatRef, profile: chat.profile)
            guard !isAbandoned else { throw CancellationError() }
        case .draft(let profile):
            // The same key on every try for this draft: a first try whose answer was lost
            // is then answered with the chat it made, not a second one.
            // With the model and level first sent, whatever has been picked since: the gateway
            // answers a key used again only for the very same asking.
            let creation = roster.regularState.draftCreation
                ?? (UUID().uuidString, roster.regularState.draftModel, roster.regularState.draftReasoning)
            roster.regularState.draftCreation = creation
            do {
                open = try await client.startRegularChat(
                    profile: profile,
                    model: creation.model,
                    reasoning: creation.reasoning,
                    creationKey: creation.key
                )
            } catch let error as GatewayError {
                // A plain refusal of the same asking made no chat, so the next try is a new one.
                if case .rejected = error { roster.regularState.draftCreation = nil }
                throw error
            }
            started = true
            guard !isAbandoned else { throw CancellationError() }
        }
        // Pictures may wait in an open chat handed back from a run that was quit. Not in one
        // just started, nor where the session authority handles chats: this app queues none there.
        let held = await client.usesSessionAuthority
        // Asked again after that hop: the gateway may have been left meanwhile.
        guard !isAbandoned else { throw CancellationError() }
        if !started, !held { roster.opened(open) }
        live = (open, client)
        // Questions the bot or chat was already waiting on there, and any that came before this.
        roster.chatOpened(open, of: target, on: client)
        return open
    }

    /// The gateway has let go of this open chat: the next use opens it again. Not while a
    /// message is under way, whose own following of the chat decides.
    func letGo(of open: LiveChat) {
        if !isWorking, live?.chat == open { live = nil }
    }

    func reopened(_ open: LiveChat, of bot: Bot, on client: GatewayClient, through roster: RosterModel) async throws -> LiveChat {
        try await reopened(open, of: ChatTarget(bot), on: client, through: roster)
    }

    /// The open chat as the gateway holds it this very moment: asked again, unless a message
    /// is under way in it, which shows it open. An older Hermes (before September 2026) took
    /// an id it had let go of for no chat at all, and applied `/yolo` to every chat it runs.
    /// Taken up as any opening is: the next message uses it, and the roster is told, so the
    /// questions in its snapshot are put up and those asked in it later find this chat.
    func reopened(_ open: LiveChat, of target: ChatTarget, on client: GatewayClient, through roster: RosterModel) async throws -> LiveChat {
        guard !isWorking, let chat = target.storedChat else { return open }
        let fresh = try await client.openChat(chat, profile: target.profile)
        let held = await client.usesSessionAuthority
        guard !isAbandoned else { throw CancellationError() }
        if live == nil || (live?.chat == open && live?.client === client) { live = (fresh, client) }
        // Opened again under another live id, pictures may wait in it as in any chat handed back.
        if fresh.sessionID != open.sessionID, !held { roster.opened(fresh) }
        roster.chatOpened(fresh, of: target, on: client)
        return fresh
    }

    /// What the person sent: bold, italics, code and links inside a line, and otherwise as typed.
    private static func style(_ text: String) -> [StyledBlock] {
        [StyledBlock(id: 0, kind: .paragraph, raw: text, text: inline(text))]
    }

    /// What a bot said, with its headings, lists, quotes and code blocks laid out. Blocks
    /// that read the same as before are kept, so a reply still arriving costs only its end.
    /// In a group chat nothing is fetched for a bot's words, so there (`files` false) a file or
    /// page a reply names stays as the words that name it.
    static func style(reply text: String, reusing before: [StyledBlock] = [], files: Bool = true) -> [StyledBlock] {
        ReplyFormat.blocks(of: text).map { block in
            if !files, block.kind == .file || block.kind == .page {
                return StyledBlock(id: block.id, kind: .paragraph, raw: block.text, text: AttributedString(block.text))
            }
            // Not one still grey at its end: that is styled again, in full colour.
            if block.id < before.count, before[block.id].kind == block.kind, before[block.id].raw == block.text, !before[block.id].isGreyed {
                return before[block.id]
            }
            switch block.kind {
            // Code is shown exactly as written, marks and all.
            case .code: return StyledBlock(id: block.id, kind: .code, raw: block.text, text: AttributedString(block.text))
            // Where a file is, exactly as written.
            case .file, .page: return StyledBlock(id: block.id, kind: block.kind, raw: block.text, text: AttributedString(block.text))
            case .table:
                return StyledBlock(
                    id: block.id, kind: .table, raw: block.text, text: AttributedString(),
                    cells: ReplyFormat.rows(ofTable: block.text).map { $0.map(inline) }
                )
            default: return StyledBlock(id: block.id, kind: block.kind, raw: block.text, text: inline(block.text))
            }
        }
    }

    /// The blocks with the last few characters of the last one in grey: the words that
    /// have only just arrived. A table is left alone.
    private static func greying(last count: Int, of blocks: [StyledBlock]) -> [StyledBlock] {
        guard count > 0, var block = blocks.last, block.kind != .table, !block.text.characters.isEmpty else { return blocks }
        var text = block.text
        let start = text.characters.index(text.endIndex, offsetBy: -min(count, text.characters.count))
        text[start..<text.endIndex].foregroundColor = Color.gray
        block = StyledBlock(id: block.id, kind: block.kind, raw: block.raw, text: text, cells: block.cells, isGreyed: true)
        return blocks.dropLast() + [block]
    }

    private static func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

extension GatewayProblem {
    /// Why Retry, Undo or a reaction did not happen. `verb` is what was being done.
    static func actionText(_ verb: String, for error: any Error) -> String {
        switch error {
        case GatewayError.unsupported: "This gateway can't \(verb)."
        // The session authority's refusals are words for programs.
        case GatewayError.rejected(_, "revision_conflict"), GatewayError.rejected(_, "stale_generation"):
            "Couldn't \(verb). Something new was said in the chat meanwhile."
        case GatewayError.rejected(_, "session_busy"): "Couldn't \(verb). The bot is busy in this chat."
        case GatewayError.rejected(_, "not_found"): "Couldn't \(verb). That message is no longer in the chat."
        case GatewayError.rejected(_, let message) where !message.isEmpty: "Couldn't \(verb). \(message)"
        default: "Couldn't \(verb). \(text(for: error))"
        }
    }

    static func sendText(for error: any Error, onThisMac: Bool = false, signedIn: Bool = false) -> String {
        switch error {
        case GatewayError.unauthorized where signedIn: "Couldn't send. \(signInEnded)"
        // On this Mac there is no token to have been refused.
        case GatewayError.unauthorized where onThisMac: "Couldn't send. \(thisMacRefused)"
        case GatewayError.unsupported: "This gateway doesn't offer sending messages."
        case GatewayError.rejected(_, let message) where !message.isEmpty: "The gateway didn't take the message: \(message)"
        case GatewayError.timedOut: "The bot took too long to wake up."
        default: "Couldn't send. \(text(for: error))"
        }
    }
}

private extension Bot {
    var chatTarget: ChatTarget { ChatTarget(self) }
}

private extension RegularChat {
    var chatTarget: ChatTarget { ChatTarget(self) }
}

/// One block of a message, with the formatting inside its lines worked out.
public struct StyledBlock: Identifiable, Equatable {
    public let id: Int
    public let kind: ReplyBlock.Kind
    /// As it was written, to tell whether it has changed.
    public let raw: String
    public var text: AttributedString
    /// A table's cells, row by row, headings first. Empty for every other kind.
    public var cells: [[AttributedString]] = []
    /// Its last words are in grey, having only just arrived.
    var isGreyed = false

    public init(id: Int, kind: ReplyBlock.Kind, raw: String, text: AttributedString, cells: [[AttributedString]] = [], isGreyed: Bool = false) {
        self.id = id
        self.kind = kind
        self.raw = raw
        self.text = text
        self.cells = cells
        self.isGreyed = isGreyed
    }
}
