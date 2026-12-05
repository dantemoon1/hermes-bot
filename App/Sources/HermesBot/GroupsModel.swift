import Foundation
import HermesBotUI
import HermesKit
import Observation
import SwiftUI

/// One thing shown in a group chat.
enum GroupItem: Identifiable, Equatable {
    case date(Date)
    /// What the person said. `going` is nil once it is in the log; until then it says how
    /// the sending stands.
    /// `files` came with it, as the log has them; `picked` are those still on their way.
    case person(id: String, text: String, files: [GroupFile], picked: [PickedFile], going: GroupRoom.Going?)
    /// What one of the group's bots said, and the files it handed over with it.
    case member(id: String, memberID: String, text: String, blocks: [StyledBlock], files: [GroupFile])
    /// A quiet line: a bot's turn that failed, the bots being stopped, or who was given a message.
    case line(id: String, text: String)
    /// The bots stopped talking among themselves at Hermes's cap. `discussion` can be
    /// continued while `isOpen`: nothing has moved it on since.
    case paused(id: String, discussion: String, isOpen: Bool)

    var id: String {
        switch self {
        case .date(let date): "date-\(date.timeIntervalSince1970)"
        case .person(let id, _, _, _, _): "person-\(id)"
        case .member(let id, _, _, _, _): "member-\(id)"
        case .line(let id, _): "line-\(id)"
        case .paused(let id, _, _): "paused-\(id)"
        }
    }
}

/// One group chat as it is on screen: its log, what its bots are doing, and the message box.
@Observable
@MainActor
final class GroupRoom {
    enum Phase: Equatable { case loading, loaded, failed(String) }

    let id: String
    private(set) var events: [GroupEvent] = []
    private(set) var items: [GroupItem] = []
    var status = GroupStatus()
    var phase: Phase = .loading
    var draft = ""
    /// How the sending of something said here stands.
    enum Going: Equatable {
        /// On its way.
        case sending
        /// The gateway has it, at this place in the log, which has not been read that far yet.
        case said(seq: Int)
        /// No answer came, so it may or may not have been said. Kept to be tried again under
        /// the same id, which says it once.
        case unsure
        /// The gateway refused it, and there were words in the box to keep it out of.
        case refused
    }

    struct Outgoing: Equatable {
        let id: String
        let text: String
        /// What goes with it: as picked, and as the gateway names them once it has them.
        var picked: [PickedFile] = []
        var files: [GroupFile]?
        /// When the gateway took them, and how often they have been handed over afresh: it
        /// lets go of a file no message has named within the hour.
        var filesTaken: ContinuousClock.Instant?
        var handings = 0
        var going: Going
        /// Some try at sending it got no answer, or one that did not say: it may be in the
        /// group, whatever a later try is told. Never taken back once set.
        var mayHaveLanded = false
    }

    /// Said here and not yet in the log as read, oldest first. Each keeps the id it is sent
    /// under, so trying again says it once.
    private(set) var sending: [Outgoing] = []
    /// Why the last message did not go, or the last change did not stay.
    var problem: String?
    /// Approvals whose answer is on its way.
    var answering: Set<String> = []
    /// Who answers, as just chosen, while that is being saved: one save at a time for a
    /// group, however often its pane is opened.
    var leadBeingSaved: GroupRouting?
    /// Discussions whose Continue is on its way.
    var continuing: Set<String> = []
    var isStopping = false
    /// Asks to find words in this group (⌘F).
    private(set) var findAsks = 0
    func find() { findAsks += 1 }
    @ObservationIgnored var reading: Task<Void, Never>?
    @ObservationIgnored var readAgain = false
    /// When the log and what the bots are doing were last read, for the reading that goes
    /// on by the clock where the gateway does not say when a group moves.
    @ObservationIgnored var lastRead: ContinuousClock.Instant?
    @ObservationIgnored private var styled: [String: [StyledBlock]] = [:]

    init(id: String) { self.id = id }

    /// How far the log on screen goes. Only what was read from the log counts: a message's
    /// receipt says where it landed, not that everything before it has been read.
    var lastSeq: Int { events.last?.seq ?? 0 }
    /// How far it goes in what was said: a turn's bookkeeping after the last message is not
    /// something to read.
    var lastSaidSeq: Int { events.last(where: { $0.kind == "message.user" || $0.kind == "message.member" })?.seq ?? 0 }
    var isWorking: Bool { status.isWorking || sending.contains { $0.going == .sending } }

    func queue(_ text: String, with picked: [PickedFile] = []) -> String {
        let id = UUID().uuidString.lowercased()
        sending.append(Outgoing(id: id, text: text, picked: picked, going: .sending))
        rebuild(members: lastMembers)
        return id
    }

    func outgoing(_ id: String) -> Outgoing? { sending.first { $0.id == id } }

    /// The gateway has a message's files, under these names of its own.
    func noteFiles(_ files: [GroupFile], of id: String) {
        guard let place = sending.firstIndex(where: { $0.id == id }) else { return }
        sending[place].files = files
        // Counted from when the first of them began to go, which is the oldest.
        if sending[place].filesTaken == nil { sending[place].filesTaken = .now }
    }

    /// A message's files begin to be handed over. Noted before the first goes, so a round
    /// that broke off part way is also let go in time: its ids may name files no longer kept.
    func beginHanding(of id: String) {
        guard let place = sending.firstIndex(where: { $0.id == id }), sending[place].filesTaken == nil else { return }
        sending[place].filesTaken = .now
    }

    /// How long the gateway's names for a message's files are gone by: well inside the hour
    /// Hermes keeps a file no message has named (`UNCOMMITTED_TTL_SECONDS`).
    static let filesKeep = Duration.seconds(30 * 60)
    /// The most files, by weight, that messages still on their way may hold between them.
    static let mostBytesWaiting = 100_000_000

    /// The gateway's names for a message's files, while they can still be gone by. Past
    /// that they are let go, and the next try hands the files over afresh under new ids.
    func filesStillKept(of id: String, for keep: Duration = GroupRoom.filesKeep) -> [GroupFile] {
        guard let place = sending.firstIndex(where: { $0.id == id }), let taken = sending[place].filesTaken else { return [] }
        if .now - taken < keep { return sending[place].files ?? [] }
        sending[place].files = nil
        sending[place].filesTaken = nil
        sending[place].handings += 1
        return []
    }

    // MARK: Files picked to go with the next message

    var attachments: [PickedFile] = []
    var attachProblem: String?
    var filesBeingRead = 0
    var canAttach: Bool { attachments.count + filesBeingRead < GroupFile.mostPerMessage }

    /// Takes files the person picked, dropped or pasted: read off the main thread, and one
    /// that is too large, or one too many, is left out and said.
    /// `held` places were already kept for them (`expect`), as for files dropped, whose
    /// places are found only a moment after the drop.
    func attach(_ urls: [URL], held: Int = 0) {
        attachProblem = nil
        filesBeingRead -= min(held, filesBeingRead)
        let places = GroupFile.mostPerMessage - attachments.count - filesBeingRead
        if urls.count > places { attachProblem = "At most \(GroupFile.mostPerMessage) files go with one message." }
        let taking = Array(urls.prefix(max(places, 0)))
        guard !taking.isEmpty else { return }
        filesBeingRead += taking.count
        Task {
            for url in taking {
                let read = await Task.detached(operation: { PickedFile.read(url) }).value
                filesBeingRead -= 1
                switch read {
                case .success(let file): take(file)
                case .failure(let problem): attachProblem = problem.text
                }
            }
        }
    }

    /// Holds places for files that have been dropped and are not here yet, so nothing is
    /// said without them meanwhile. Returns how many were held, to hand to `attach`.
    func expect(_ count: Int) -> Int {
        let held = max(min(count, GroupFile.mostPerMessage - attachments.count - filesBeingRead), 0)
        filesBeingRead += held
        return held
    }

    func attach(picture data: Data) {
        guard canAttach else { return }
        attachProblem = nil
        filesBeingRead += 1
        Task {
            let made = await Task.detached(operation: { PickedFile.picture(data, named: "Pasted picture.png") }).value
            filesBeingRead -= 1
            switch made {
            case .success(let file): take(file)
            case .failure(let problem): attachProblem = problem.text
            }
        }
    }

    /// A group takes less than a bot's chat does: each file, and all of a message's together.
    private func take(_ file: PickedFile) {
        let megabytes = { (bytes: Int) in "\(bytes / 1_000_000) MB" }
        if attachments.count >= GroupFile.mostPerMessage {
            attachProblem = "\(file.name) was left out: one message takes \(GroupFile.mostPerMessage) files at most."
        } else if file.data.count > GroupFile.mostBytes {
            attachProblem = "\(file.name) is too large for a group chat. The most is \(megabytes(GroupFile.mostBytes))."
        } else if attachments.reduce(file.data.count, { $0 + $1.data.count }) > GroupFile.mostBytesPerMessage {
            attachProblem = "\(file.name) was left out: one message takes \(megabytes(GroupFile.mostBytesPerMessage)) of files at most."
        } else {
            attachments.append(file)
        }
    }

    /// A try at sending it could not say whether it landed.
    func noteMayHaveLanded(_ id: String) {
        guard let place = sending.firstIndex(where: { $0.id == id }) else { return }
        sending[place].mayHaveLanded = true
    }

    /// How a message's sending now stands. Said at a place the log has already been read
    /// past (or nowhere the gateway named), it is done.
    func set(_ id: String, _ going: Going) {
        guard let place = sending.firstIndex(where: { $0.id == id }) else { return }
        sending[place].going = going
        settle()
        rebuild(members: lastMembers)
    }

    /// Takes a message out: sent and read back, or given up on.
    func drop(_ id: String) {
        sending.removeAll { $0.id == id }
        rebuild(members: lastMembers)
    }

    /// The gateway refused a message. Its words go back in the box when the box is empty;
    /// otherwise it stays where it was said, to be tried again or taken out.
    func refused(_ id: String, _ why: String) {
        guard let place = sending.firstIndex(where: { $0.id == id }) else { return }
        problem = why
        // Not while files are still being read for the box: they would be added to these.
        if draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, attachments.isEmpty, filesBeingRead == 0 {
            let message = sending.remove(at: place)
            draft = message.text
            attachments = message.picked
        } else {
            sending[place].going = .refused
        }
        rebuild(members: lastMembers)
    }

    /// Lets go of what the log now holds: a message said at a place read past, and one
    /// that got no answer whose words have since come back from the person.
    private func settle() {
        let last = lastSeq
        // A message opens a thread named by the id it was sent under, which the log keeps
        // (`payload.thread_id`): that is this message come back, whatever its receipt said.
        let threads = Set(events.filter { $0.kind == "message.user" }.compactMap { $0.payload["thread_id"]?.stringValue })
        let before = sending.count
        sending.removeAll { message in
            if threads.contains(message.id) { return true }
            if case .said(let seq) = message.going { return seq <= last }
            return false
        }
        // What was said about a message not going no longer holds once none is left waiting.
        if sending.count < before, !sending.contains(where: { $0.going == .unsure || $0.going == .refused }) { problem = nil }
    }

    @ObservationIgnored private var lastMembers: [GroupMember] = []

    /// Adds entries read from the gateway, in order and once each.
    func take(_ new: [GroupEvent]) {
        let known = Set(events.map(\.seq))
        let fresh = new.filter { !known.contains($0.seq) }
        guard !fresh.isEmpty else { return }
        events = (events + fresh).sorted { $0.seq < $1.seq }
        settle()
        rebuild(members: lastMembers)
    }

    func rebuild(members: [GroupMember]) {
        lastMembers = members
        var built: [GroupItem] = []
        var lastDate: Date?
        func stamp(_ date: Date?) {
            guard let date else { return }
            if lastDate.map({ date.timeIntervalSince($0) >= 3600 }) ?? true { built.append(.date(date)) }
            lastDate = max(lastDate ?? date, date)
        }
        func name(_ memberID: String?) -> String? {
            members.first { $0.id == memberID }.map { ShownText.visible($0.displayName.isEmpty ? $0.handle : $0.displayName, oneLine: true) }
        }
        func names(_ value: JSONValue?, leavingOut left: String? = nil) -> [String] {
            guard case .array(let ids)? = value else { return [] }
            return ids.compactMap { $0.stringValue == left ? nil : name($0.stringValue) }
        }
        let open = GroupPause.open(in: events, mostContinues: status.mostContinues)
        for event in events {
            switch event.kind {
            case "message.user":
                let files = event.files
                guard !event.text.isEmpty || !files.isEmpty else { continue }
                stamp(event.date)
                built.append(.person(id: event.id, text: event.text, files: files, picked: [], going: nil))
            case "message.member":
                let files = event.files
                guard !event.text.isEmpty || !files.isEmpty, let member = event.memberID else { continue }
                stamp(event.date)
                let blocks = styled[event.id] ?? ChatModel.style(reply: event.text, files: false)
                styled[event.id] = blocks
                built.append(.member(id: event.id, memberID: member, text: event.text, blocks: blocks, files: files))
            case "room.assignment":
                // The lead gave the message to others: who, in a line. One it kept is not said.
                let lead = event.payload["lead_member_id"]?.stringValue
                // Only those it gave it to: a lead that also kept it is not named twice.
                let given = names(event.payload["member_ids"], leavingOut: lead)
                guard event.payload["fallback"] != .bool(true), let from = name(lead), !given.isEmpty else { continue }
                built.append(.line(id: event.id, text: "\(from) → \(given.formatted(.list(type: .and)))"))
            case "room.routed":
                // Hermes picked who answers. Everyone, or a pick that failed, is as it ever was.
                let given = names(event.payload["member_ids"])
                guard event.payload["fallback"] != .bool(true), event.payload["everyone"] != .bool(true), !given.isEmpty else { continue }
                built.append(.line(id: event.id, text: "To \(given.formatted(.list(type: .and)))"))
            case "room.activity":
                guard event.isPause else { continue }
                built.append(.paused(id: event.id, discussion: event.discussionID ?? "", isOpen: open.contains(event.seq)))
            case "turn.failed":
                let name = members.first { $0.id == event.memberID }.map { ShownText.visible($0.displayName.isEmpty ? $0.handle : $0.displayName, oneLine: true) } ?? "A bot"
                built.append(.line(id: event.id, text: "\(name) couldn't answer"))
            case "room.stop_requested":
                built.append(.line(id: event.id, text: "Stopped"))
            default:
                continue
            }
        }
        for message in sending { built.append(.person(id: message.id, text: message.text, files: [], picked: message.picked, going: message.going)) }
        items = built
    }
}

/// Group chats on the gateway, owned by `RosterModel` as Chats' state is.
@Observable
@MainActor
final class GroupsState {
    enum Phase: Equatable { case unknown, loaded, unsupported }

    var phase: Phase = .unknown
    var support: GroupSupport?
    /// Files that came with what was said in groups, by the gateway's id for each.
    @ObservationIgnored var files: [String: Data] = [:]
    var groups: [GroupChat] = []
    /// The group showing in place of a bot's chat, in Bots.
    var selectedID: String?
    var rooms: [String: GroupRoom] = [:]
    var deleting: Set<String> = []
    /// How far each group has been read on this Mac, by its log's place.
    var seen: [String: Int] = [:]
    @ObservationIgnored var defaults: UserDefaults = .standard
    @ObservationIgnored var gateway = ""
    @ObservationIgnored var listing: Task<Void, Never>?
    /// Which reading of the list `listing` is, so one that ends late leaves a newer one be.
    @ObservationIgnored var listingToken: UUID?
    @ObservationIgnored var listAgain = false
    /// Counts the changes made from here (a group made, renamed or deleted): a list read
    /// before one is older than what is shown, and is read again.
    @ObservationIgnored var mutations = 0
    /// Groups the last list left out though it came in pages, where one may slip between
    /// two: let go of only when the next list leaves them out too.
    @ObservationIgnored var missing: Set<String> = []
    /// Every group is to be read at the next listing, not only those whose log moved: what
    /// its bots wait for can change without a word said.
    @ObservationIgnored var readsEvery = false
    /// Reads groups by the clock: see `RosterModel.groupTick`.
    @ObservationIgnored var ticking: Task<Void, Never>?
    /// The load of the roster the clock was started for: it stops when another begins.
    @ObservationIgnored var tickingLoad: Int?
    @ObservationIgnored var lastListed: ContinuousClock.Instant?
    /// A list has been read on this gateway. Until one has, it is asked for more often.
    @ObservationIgnored var listedOnce = false
    /// Groups the person marked unread, which keep their dot until turned to again.
    var keptUnread: Set<String> = []
    /// Approvals already seen on this gateway, so each is told of once.
    @ObservationIgnored var alerted: Set<String> = []
    @ObservationIgnored var keepsShowing = false
    @ObservationIgnored var shownForDevelopment = false

    private var seenKey: String { "groups.seen.\(gateway)" }
    private var keptKey: String { "groups.unread.\(gateway)" }

    /// Marks a group unread, or takes the mark off, and keeps that on this Mac with how far
    /// groups were read, so a mark outlasts the app being quit and the gateway being left.
    func keep(_ id: String, unread: Bool) {
        guard unread != keptUnread.contains(id) else { return }
        if unread { keptUnread.insert(id) } else { keptUnread.remove(id) }
        defaults.set(keptUnread.sorted(), forKey: keptKey)
    }

    func bind(gateway: String, defaults: UserDefaults) {
        self.defaults = defaults
        self.gateway = gateway
        let saved = defaults.dictionary(forKey: seenKey) as? [String: Int] ?? [:]
        seen = saved
        keptUnread = Set(defaults.stringArray(forKey: keptKey) ?? [])
    }

    func note(_ id: String, seenThrough seq: Int) {
        guard seq > (seen[id] ?? -1) else { return }
        seen[id] = seq
        defaults.set(seen, forKey: seenKey)
    }

    func forget(_ id: String) {
        rooms[id]?.reading?.cancel()
        rooms[id] = nil
        keep(id, unread: false)
        seen[id] = nil
        defaults.set(seen, forKey: seenKey)
    }

    func reset() {
        listing?.cancel()
        listing = nil
        ticking?.cancel()
        ticking = nil
        tickingLoad = nil
        lastListed = nil
        listedOnce = false
        listingToken = nil
        listAgain = false
        mutations = 0
        missing = []
        readsEvery = false
        for room in rooms.values { room.reading?.cancel() }
        phase = .unknown
        support = nil
        files = [:]
        groups = []
        selectedID = nil
        rooms = [:]
        deleting = []
        seen = [:]
        keptUnread = []
        alerted = []
    }
}

extension RosterModel {
    /// Group chats are there to show: the gateway has them.
    var offersGroups: Bool { groupState.phase == .loaded }
    var groups: [GroupChat] { groupState.groups.filter { !groupState.deleting.contains($0.id) } }
    /// The group showing in place of a bot's chat.
    var showingGroup: GroupChat? {
        guard appMode == .bots, let id = groupState.selectedID else { return nil }
        return groups.first { $0.id == id }
    }
    var groupIsLookedAt: Bool { isLookedAt && showingGroup != nil }

    /// The bots that may be put in a new group.
    var seatableBots: [Bot] {
        // Hermes keeps `all` and `everyone` for the whole group and refuses a group seating
        // a bot that answers to one (`validate_roster`), so such a bot is not offered.
        let all = bots.filter { !deleting.contains($0.id) && !["all", "everyone"].contains($0.id.lowercased()) }
        guard let seatable = groupState.support?.seatable else { return all }
        return all.filter { seatable.contains($0.id) }
    }

    func room(for group: GroupChat) -> GroupRoom {
        if let room = groupState.rooms[group.id] { return room }
        let room = GroupRoom(id: group.id)
        room.rebuild(members: group.members)
        groupState.rooms[group.id] = room
        return room
    }

    /// The bot in a seat, where it is still on the gateway.
    func bot(in seat: GroupMember) -> Bot? { bots.first { $0.id == seat.profile } }
    /// The name a seat goes by, fit to show: a seat's own name is whatever the gateway that
    /// made the group gave it (a bot of another gateway's, perhaps), so it is shown as any
    /// text from outside is, on one line with nothing that turns or hides text.
    func name(of seat: GroupMember) -> String {
        ShownText.visible(bot(in: seat)?.title ?? (seat.displayName.isEmpty ? seat.handle : seat.displayName), oneLine: true)
    }

    /// A group has something said in it since it was last looked at.
    func isUnread(_ group: GroupChat) -> Bool {
        if groupState.keptUnread.contains(group.id) { return true }
        if group.id == groupState.selectedID, groupIsLookedAt { return false }
        // Seen for the first time, it counts as read as far as it then went.
        guard let seen = groupState.seen[group.id] else { return false }
        return group.latestSeq > seen && (groupState.rooms[group.id].map { $0.lastSaidSeq > seen } ?? true)
    }
    func isWaiting(_ group: GroupChat) -> Bool {
        !(groupState.rooms[group.id]?.status.approvals.isEmpty ?? true)
    }
    func showsDot(for group: GroupChat) -> Bool {
        isUnread(group) || (isWaiting(group) && !(group.id == groupState.selectedID && groupIsLookedAt))
    }
    var groupsNeedAttention: Bool { groups.contains { showsDot(for: $0) } }

    /// A group's line in the roster: who is at work, or the last thing said.
    func rowPreview(for group: GroupChat) -> String {
        guard let room = groupState.rooms[group.id] else { return memberNames(of: group) }
        if !room.status.approvals.isEmpty { return "Waiting for approval" }
        // Who is at work, as a bot's row says of itself.
        if let work = room.status.work.first(where: { $0.status == "running" }),
           let seat = group.members.first(where: { $0.id == work.memberID }) {
            return "\(name(of: seat)) is working…"
        }
        guard let last = room.events.last(where: { $0.kind == "message.user" || $0.kind == "message.member" }) else { return memberNames(of: group) }
        let words = ReplyFormat.preview(of: last.text)
        guard last.kind == "message.member", let seat = group.members.first(where: { $0.id == last.memberID }) else { return "You: \(words)" }
        return "\(name(of: seat)): \(words)"
    }

    func memberNames(of group: GroupChat) -> String {
        group.members.map { name(of: $0) }.joined(separator: ", ")
    }

    // MARK: Reading

    /// Whether the gateway runs a group's bots. Without it a group can be read, not spoken in.
    var runsGroups: Bool { groupState.support?.runsGroups ?? false }

    /// Asks the gateway whether it has group chats and reads them. Called once the roster
    /// has loaded, for each connection.
    func loadGroups(on client: GatewayClient, attempt: Int = 0) {
        groupState.bind(gateway: gatewayAddress ?? "", defaults: regularState.modeDefaults ?? .standard)
        let thisLoad = loadCount
        Task {
            do {
                let support = try await client.groupSupport()
                // Still this gateway, and still the connection it has: an answer from one
                // since left says nothing of the next.
                guard thisLoad == loadCount, (try? await self.client(in: thisLoad)) === client else { return }
                groupState.support = support
                groupState.phase = .loaded
                refreshGroups(everything: true)
                startGroupTicks()
            } catch GatewayError.unsupported {
                // A gateway without them: no section at all.
                if thisLoad == loadCount, groupState.phase == .unknown { groupState.phase = .unsupported }
            } catch {
                // It did not say: asked twice more a little apart, on whatever connection is
                // then in use, before the section is left out until the next connection.
                guard thisLoad == loadCount, attempt < 2 else { return }
                try? await Task.sleep(for: .seconds(3))
                guard thisLoad == loadCount, groupState.phase == .unknown, let again = try? await self.client(in: thisLoad) else { return }
                loadGroups(on: again, attempt: attempt + 1)
            }
        }
    }

    /// Reads the list again; one reading at a time, and once more if asked meanwhile.
    /// `everything` also reads each group, for what its bots wait for: on a new connection,
    /// and when the gateway says something moved without naming a group.
    func refreshGroups(everything: Bool = false) {
        guard offersGroups else { return }
        if everything { groupState.readsEvery = true }
        if groupState.listing != nil {
            groupState.listAgain = true
            return
        }
        let thisLoad = loadCount
        let token = UUID()
        groupState.listingToken = token
        groupState.listing = Task {
            repeat {
                groupState.listAgain = false
                let made = groupState.mutations
                // Timed from the asking, so one that fails is asked again by the clock.
                groupState.lastListed = .now
                guard let client = try? await self.client(in: thisLoad),
                      let listed = try? await client.groupList(), thisLoad == loadCount else { break }
                groupState.listedOnce = true
                // A group was made, renamed or deleted here meanwhile: this list is older.
                if made != groupState.mutations {
                    groupState.listAgain = true
                    continue
                }
                take(groups: listed.groups, inPages: listed.inPages)
            } while groupState.listAgain && thisLoad == loadCount
            if groupState.listingToken == token {
                groupState.listing = nil
                groupState.listingToken = nil
            }
        }
    }

    private func take(groups listed: [GroupChat], inPages: Bool) {
        var listed = listed.filter { !groupState.deleting.contains($0.id) }
        let ids = Set(listed.map(\.id))
        let known = Set(groupState.groups.map(\.id)).union(groupState.rooms.keys)
        var gone = known.subtracting(ids).subtracting(groupState.deleting)
        // A list that came in pages can leave out a group that moved between two of them:
        // one is let go only when two lists running leave it out.
        if inPages {
            let kept = gone.subtracting(groupState.missing)
            groupState.missing = gone
            listed += groupState.groups.filter { kept.contains($0.id) }
            gone.subtract(kept)
        } else {
            groupState.missing = []
        }
        groupState.groups = listed.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
        for id in gone { groupState.forget(id) }
        if let selected = groupState.selectedID, gone.contains(selected) { groupState.selectedID = nil }
        let everything = groupState.readsEvery
        groupState.readsEvery = false
        for group in groupState.groups {
            // Seen for the first time on this Mac: read as far as it then went, and looked
            // at once for what its bots wait for.
            let isNew = groupState.seen[group.id] == nil
            if isNew { groupState.note(group.id, seenThrough: group.latestSeq) }
            groupState.rooms[group.id]?.rebuild(members: group.members)
            // One with something new is read in, so its row can say what and its dot is true.
            if everything || isNew || group.id == groupState.selectedID
                || group.latestSeq > (groupState.rooms[group.id]?.lastSeq ?? groupState.seen[group.id] ?? 0) {
                read(group)
            }
        }
        // For screenshots in development: HERMES_BOT_SHOW_GROUP names a group to open once listed.
        if let wanted = ProcessInfo.processInfo.environment["HERMES_BOT_SHOW_GROUP"], !groupState.shownForDevelopment,
           let group = groupState.groups.first(where: { $0.id == wanted }) {
            groupState.shownForDevelopment = true
            show(group)
            // And HERMES_BOT_GROUP_DRAFT puts words in its box, to show the menu of bots.
            if let words = ProcessInfo.processInfo.environment["HERMES_BOT_GROUP_DRAFT"] { room(for: group).draft = words }
        }
        // A group that went took what it was waiting for with it.
        waitingChanged()
    }

    /// The gateway says these groups moved on, or, naming none, that something did.
    func groupsChanged(_ ids: [String]) {
        guard offersGroups else { return }
        refreshGroups(everything: ids.isEmpty)
        for id in ids {
            // What a group's bots are doing moves without its log moving: read whether or
            // not it has been opened here.
            if let group = groups.first(where: { $0.id == id }) { read(group) }
        }
    }

    /// Reads what a group's log has gained, and what its bots are doing.
    func read(_ group: GroupChat) {
        // Only a group still listed: a late answer never brings back one that went.
        guard groupState.groups.contains(where: { $0.id == group.id }), !groupState.deleting.contains(group.id) else { return }
        let room = room(for: group)
        if room.reading != nil {
            room.readAgain = true
            return
        }
        let thisLoad = loadCount
        room.reading = Task {
            repeat {
                room.readAgain = false
                do {
                    let client = try await self.client(in: thisLoad)
                    async let events = client.groupEvents(group.id, after: room.lastSeq)
                    async let state = client.groupState(group.id)
                    let (new, now) = try await (events, state)
                    guard thisLoad == loadCount, !Task.isCancelled, groupState.rooms[group.id] === room else { break }
                    // How often a discussion may be continued decides which pauses are open.
                    let limitMoved = room.status.mostContinues != now.status.mostContinues
                    room.status = now.status
                    room.take(new)
                    if limitMoved { room.rebuild(members: group.members) }
                    room.phase = .loaded
                    room.lastRead = .now
                    looked(at: group)
                    waitingChanged()
                } catch {
                    guard thisLoad == loadCount, !Task.isCancelled, groupState.rooms[group.id] === room else { break }
                    if room.phase == .loading { room.phase = .failed(GatewayProblem.text(for: error)) }
                }
            } while room.readAgain && thisLoad == loadCount && groupState.rooms[group.id] === room
            room.reading = nil
        }
    }

    /// Reads by the clock what the gateway's word should bring, and would not always: a
    /// gateway that passes groups on to their owner sends no word when one moves (it leaves
    /// `change_events` out), and a word can be lost with a connection. A group at work,
    /// waiting, being said in or on screen is read every few seconds where no word comes
    /// and every half minute where it does; the list likewise, more slowly.
    func startGroupTicks() {
        // One clock for this load of the roster. One started for an earlier load has stopped
        // itself (the roster was read afresh, as by Try Again), and is replaced.
        if groupState.ticking != nil, groupState.tickingLoad == loadCount { return }
        groupState.ticking?.cancel()
        let thisLoad = loadCount
        groupState.tickingLoad = thisLoad
        groupState.ticking = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.groupTickEvery)
                guard let self, thisLoad == self.loadCount, !Task.isCancelled else { return }
                self.groupTick()
            }
        }
    }

    static let groupTickEvery: Duration = .seconds(3)

    func groupTick(now: ContinuousClock.Instant = .now) {
        guard offersGroups else { return }
        var unheard = false
        for group in groups {
            guard let room = groupState.rooms[group.id] else { continue }
            // One on screen whose first reading failed is read again, without being asked.
            if case .failed = room.phase, group.id == groupState.selectedID, groupIsLookedAt { read(group) }
            guard room.phase == .loaded, let last = room.lastRead else { continue }
            let told = room.status.tellsOfChanges
            if !told { unheard = true }
            let live = room.status.isWorking || !room.status.approvals.isEmpty || !room.sending.isEmpty
                || (group.id == groupState.selectedID && groupIsLookedAt)
            if live, now - last >= (told ? .seconds(30) : Self.groupTickEvery) { read(group) }
        }
        let every: Duration = !groupState.listedOnce ? .seconds(9) : unheard ? .seconds(15) : .seconds(60)
        if let listed = groupState.lastListed, now - listed >= every { refreshGroups() }
    }

    /// The group on screen, with the app in front, is read as far as it is shown.
    func looked(at group: GroupChat) {
        guard group.id == groupState.selectedID, groupIsLookedAt, let room = groupState.rooms[group.id], room.phase == .loaded else { return }
        // Marked unread by the person while it was showing: kept until they turn to it again.
        guard !groupState.keptUnread.contains(group.id) else { return }
        // Only as far as the log was read: what the list says is there and has not come yet
        // has not been seen.
        groupState.note(group.id, seenThrough: room.lastSeq)
    }

    /// Mark as Read and Mark as Unread on a group's row. How far a group was read is kept on
    /// this Mac: Hermes keeps nothing per group for an app to write it in.
    func mark(_ group: GroupChat, unread: Bool) {
        if unread {
            groupState.keep(group.id, unread: true)
        } else {
            groupState.keep(group.id, unread: false)
            groupState.note(group.id, seenThrough: max(groupState.rooms[group.id]?.lastSeq ?? 0, group.latestSeq))
        }
    }

    /// The id a group goes by where bots and groups are told apart by one word: View Unread's
    /// order and a notification's bot.
    static func groupKey(_ id: String) -> String { "group:\(id)" }
    static func groupID(fromKey key: String) -> String? {
        key.hasPrefix("group:") ? String(key.dropFirst("group:".count)) : nil
    }

    /// Leave a group's bots are waiting for, as keys and notices for the app's alerts: each
    /// told of once, and only while the window is not in front.
    func groupNotices() -> (open: Set<String>, new: [WaitingAlerts.Notice]) {
        var open: Set<String> = []
        var new: [WaitingAlerts.Notice] = []
        for group in groups {
            for approval in groupState.rooms[group.id]?.status.approvals ?? [] {
                let key = "\(Self.groupKey(group.id))\n\(approval.id)"
                open.insert(key)
                if groupState.alerted.insert(key).inserted, !isLookedAt {
                    new.append(.init(id: key, botID: Self.groupKey(group.id), botTitle: ShownText.visible(group.name, oneLine: true), body: "Waiting for approval"))
                }
            }
        }
        // Only those still asked are kept, so the note does not grow.
        groupState.alerted.formIntersection(open)
        return (open, new)
    }

    // MARK: Showing

    func show(_ group: GroupChat) {
        let was = groupState.selectedID
        groupState.selectedID = group.id
        if appMode != .bots { appMode = .bots }
        // Turned to: a mark made while it was showing, or before, has been looked past.
        groupState.keep(group.id, unread: false)
        guard was != group.id else {
            looked(at: group)
            return
        }
        // The bot's chat behind it is no longer being looked at.
        lookedAgainFromModeSwitch()
        read(group)
        looked(at: group)
    }

    /// Back to the bots: the group is put away and the bot's chat is looked at again.
    func leaveGroup() {
        guard groupState.selectedID != nil, !groupState.keepsShowing else { return }
        groupState.selectedID = nil
        lookedAgainFromModeSwitch()
    }

    // MARK: Changing

    /// Says what is in the box. Returns nothing: what went wrong shows over the box.
    func send(in group: GroupChat) {
        guard runsGroups else { return }
        let room = room(for: group)
        let text = room.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        // Files go with words or alone, once all of them have been read in.
        guard !text.isEmpty || !room.attachments.isEmpty, room.filesBeingRead == 0 else { return }
        let picked = room.attachments
        // A message that has not gone keeps its files to be tried again with, so not without
        // end: with this much already waiting, the earlier ones are settled first.
        let waiting = room.sending.reduce(0) { $0 + $1.picked.reduce(0) { $0 + $1.data.count } }
        if !picked.isEmpty, waiting + picked.reduce(0, { $0 + $1.data.count }) > GroupRoom.mostBytesWaiting {
            room.problem = "Earlier messages with files haven't gone yet. Try them again or remove them first."
            return
        }
        room.draft = ""
        room.attachments = []
        room.attachProblem = nil
        room.problem = nil
        deliver(room.queue(text, with: picked), in: group)
    }

    /// Sends a message said here, or sends it again: always under the id it was first sent
    /// with, so the gateway says it once however often it is asked.
    func deliver(_ id: String, in group: GroupChat) {
        guard runsGroups, let room = groupState.rooms[group.id], let message = room.outgoing(id) else { return }
        room.set(id, .sending)
        room.problem = nil
        let thisLoad = loadCount
        Task {
            var said: GroupEvent?
            var failure: (any Error)?
            // Whether every try so far, this time and before, is known to have left nothing
            // with the gateway.
            var nothingTaken = !message.mayHaveLanded
            // No answer is not a refusal: asked once more, on whatever connection this
            // gateway then has.
            for attempt in 0..<2 {
                do {
                    let client = try await self.client(in: thisLoad)
                    // Its files first, each under an id of its own made from the message's, so
                    // a file asked for again is kept once. Nothing of the message is with the
                    // gateway until it is said.
                    var files = room.filesStillKept(of: id)
                    if files.isEmpty, !message.picked.isEmpty {
                        // Handed over afresh after the gateway may have let them go, they
                        // take new ids: the old ones may answer with files no longer kept.
                        room.beginHanding(of: id)
                        let round = (room.outgoing(id)?.handings).flatMap { $0 > 0 ? "-r\($0)" : nil } ?? ""
                        do {
                            for (place, file) in message.picked.enumerated() {
                                files.append(try await client.uploadToGroup(group.id, uploadID: "\(id)\(round)-\(place)", name: file.name, mime: file.type, data: file.data))
                            }
                        } catch is CancellationError {
                            return
                        } catch {
                            // A file that did not go: the message was never said, whatever
                            // came of the file.
                            failure = FileNotTaken(why: Self.fileProblem(error, named: message.picked[min(files.count, message.picked.count - 1)].name))
                            guard attempt == 0, Self.gotNoAnswer(error) else { break }
                            continue
                        }
                        room.noteFiles(files, of: id)
                    }
                    said = try await client.say(message.text, with: files, inGroup: group.id, eventID: id)
                    failure = nil
                    break
                } catch is CancellationError {
                    return
                } catch let refusal as GatewayClient.GroupNotSaid {
                    // The gateway says it took nothing of this try.
                    failure = refusal
                    break
                } catch {
                    failure = error
                    nothingTaken = false
                    room.noteMayHaveLanded(id)
                    guard attempt == 0, Self.gotNoAnswer(error) else { break }
                }
            }
            guard thisLoad == loadCount, groupState.rooms[group.id] === room else { return }
            if let failure {
                if nothingTaken {
                    // Refused outright: the words are the person's to change and send again.
                    room.refused(id, "Couldn't send that. \(Self.groupProblem(failure))")
                } else {
                    // It may have been said: no answer came, or a refusal that does not say
                    // (a gateway passing it on to the group's owner answers so when the
                    // owner's answer is lost). Kept under its id, to be asked again or found
                    // in the log.
                    room.set(id, .unsure)
                    room.problem = "Couldn't tell whether that was sent. \(Self.groupProblem(failure))"
                }
                // A group deleted elsewhere is refused too, and the list says so.
                refreshGroups()
            } else if let said {
                room.set(id, .said(seq: said.seq))
            } else {
                room.drop(id)
            }
            read(group)
        }
    }

    /// A file meant to go with a message could not be handed to the gateway.
    struct FileNotTaken: Error { let why: String }

    /// Why a file did not go. Hermes refuses one it will not take in the words it refuses a
    /// group that has gone, so here they are taken to be about the file.
    static func fileProblem(_ error: any Error, named name: String) -> String {
        if case GatewayError.rejected(_, let message) = error, message == "invalid_params" || message == "permission_denied" {
            return "The gateway wouldn't take \(name)."
        }
        return groupProblem(error)
    }

    /// Takes out a message that did not go. One that got no answer may still have been
    /// said: the log shows it if so.
    func discard(_ id: String, in group: GroupChat) {
        groupState.rooms[group.id]?.drop(id)
    }

    /// The gateway did not answer, so what was asked may or may not have been done.
    static func gotNoAnswer(_ error: any Error) -> Bool {
        switch error {
        case GatewayError.timedOut, GatewayError.connectionLost, GatewayError.notConnected: true
        default: false
        }
    }

    func stop(_ group: GroupChat) {
        guard isListed(group) else { return }
        let room = room(for: group)
        room.isStopping = true
        let thisLoad = loadCount
        Task {
            var problem: String?
            do { try await self.client(in: thisLoad).stopGroup(group.id) } catch is CancellationError { return } catch { problem = "Couldn't stop the bots. \(Self.groupProblem(error))" }
            room.isStopping = false
            guard thisLoad == loadCount, groupState.rooms[group.id] === room else { return }
            if let problem { room.problem = problem }
            read(group)
        }
    }

    func answer(_ approval: GroupApproval, in group: GroupChat, allow: Bool) {
        // Leave is given only for what could be read.
        guard allow ? approval.canAllow : approval.offersDeny, isListed(group) else { return }
        let room = room(for: group)
        guard room.answering.insert(approval.id).inserted else { return }
        let thisLoad = loadCount
        Task {
            var problem: String?
            do {
                try await self.client(in: thisLoad).answer(approval, inGroup: group.id, allow: allow)
            } catch is CancellationError {
                room.answering.remove(approval.id)
                return
            } catch GatewayError.rejected(_, let message) where message.contains("no longer pending") {
                // Answered elsewhere, or no longer asked: the reading below takes it away.
            } catch {
                problem = "Couldn't answer that. \(Self.groupProblem(error))"
            }
            room.answering.remove(approval.id)
            guard thisLoad == loadCount, groupState.rooms[group.id] === room else { return }
            if let problem { room.problem = problem }
            read(group)
        }
    }

    /// Makes a group and shows it. Returns what went wrong, or nil.
    func makeGroup(named name: String, of members: [Bot], id: String, lead: GroupLead = .everyone) async -> String? {
        let seats = members.map { GroupMember.seat(for: $0, among: bots) }
        let thisLoad = loadCount
        do {
            var made: GroupChat?
            var failure: (any Error)?
            for attempt in 0..<2 {
                do {
                    made = try await self.client(in: thisLoad).makeGroup(id: id, name: name, members: seats)
                    failure = nil
                    break
                } catch {
                    failure = error
                    guard attempt == 0, Self.gotNoAnswer(error) else { break }
                }
            }
            if let failure { throw failure }
            // Made on a gateway since left: it is not this one's to show.
            guard thisLoad == loadCount, let made else { return "The gateway was left meanwhile." }
            groupState.mutations += 1
            if !groupState.groups.contains(where: { $0.id == made.id }) { groupState.groups.insert(made, at: 0) }
            groupState.note(made.id, seenThrough: made.latestSeq)
            show(made)
            refreshGroups()
            // Who answers is a setting of the group once made. Everyone is what Hermes gives it.
            if lead != .everyone, let routing = lead.routing(in: made, among: bots) {
                if let problem = await setRouting(routing, in: made) { room(for: made).problem = problem }
            }
            return nil
        } catch {
            return Self.groupProblem(error)
        }
    }

    /// Hermes can pick who answers by itself, as far as any group read so far has said.
    var picksGroupLeads: Bool { groupState.rooms.values.contains { $0.status.canPickAutomatically } }

    /// Says who answers in a group. The group's other settings are read first and sent back
    /// as they are, since a save takes all of them.
    func setRouting(_ routing: GroupRouting, in group: GroupChat) async -> String? {
        guard isListed(group) else { return nil }
        let room = room(for: group)
        // A save takes all of a group's settings as just read, so two at once could each
        // put back what the other changed.
        guard room.leadBeingSaved == nil else { return nil }
        room.leadBeingSaved = routing
        defer { room.leadBeingSaved = nil }
        let thisLoad = loadCount
        do {
            let client = try await self.client(in: thisLoad)
            guard let settings = try await client.groupSettings(group.id) else { return "This gateway doesn't keep who answers in a group." }
            try await client.setRouting(routing, inGroup: group.id, keeping: settings)
            guard thisLoad == loadCount else { return nil }
            if let room = groupState.rooms[group.id] { room.status.settings = GroupSettings(purpose: settings.purpose, notes: settings.notes, routing: routing) }
            read(group)
            return nil
        } catch {
            if case GatewayError.rejected(_, "invalid_params") = error { return "Couldn't change who answers. The gateway refused that." }
            return "Couldn't change who answers. \(Self.groupProblem(error))"
        }
    }

    /// Lets the bots go on with a discussion that stopped at Hermes's cap.
    func goOn(with discussion: String, in group: GroupChat) {
        guard isListed(group), runsGroups else { return }
        let room = room(for: group)
        guard room.continuing.insert(discussion).inserted else { return }
        room.problem = nil
        let thisLoad = loadCount
        Task {
            var problem: String?
            do { try await self.client(in: thisLoad).continueGroup(group.id, discussion: discussion) } catch is CancellationError {} catch {
                // Refused so, it is no longer one to continue: the log read again says.
                if case GatewayError.rejected(_, "invalid_params") = error {
                    problem = "Couldn't continue. The bots may have moved on, or it has been continued as often as it can be."
                } else {
                    problem = "Couldn't continue. \(Self.groupProblem(error))"
                }
            }
            room.continuing.remove(discussion)
            guard thisLoad == loadCount, groupState.rooms[group.id] === room else { return }
            if let problem { room.problem = problem }
            read(group)
        }
    }

    /// A file that came with something said in a group: fetched once, and kept while the
    /// gateway is in use.
    func groupFile(_ file: GroupFile, of event: String, in group: GroupChat) async throws -> Data {
        if let kept = groupState.files[file.id] { return kept }
        let thisLoad = loadCount
        let data = try await self.client(in: thisLoad).groupFile(file.id, of: event, inGroup: group.id)
        if thisLoad == loadCount {
            // Not without end: a long group with many pictures lets go of them all at once.
            if groupState.files.values.reduce(data.count, { $0 + $1.count }) > 200_000_000 { groupState.files.removeAll() }
            groupState.files[file.id] = data
        }
        return data
    }

    /// A group this gateway lists. Something asked late (a name saved as its pane closes, a
    /// delete agreed to) may be about a group of a gateway since left, and is not passed on.
    private func isListed(_ group: GroupChat) -> Bool { groupState.groups.contains { $0.id == group.id } }

    func rename(_ group: GroupChat, to name: String) async -> String? {
        guard isListed(group) else { return nil }
        let thisLoad = loadCount
        do {
            let renamed = try await self.client(in: thisLoad).renameGroup(group.id, to: name) ?? group.named(name)
            guard thisLoad == loadCount else { return nil }
            groupState.mutations += 1
            if let place = groupState.groups.firstIndex(where: { $0.id == group.id }) { groupState.groups[place] = renamed }
            refreshGroups()
            return nil
        } catch {
            return Self.groupProblem(error)
        }
    }

    func delete(_ group: GroupChat) async -> String? {
        guard isListed(group) else { return nil }
        let thisLoad = loadCount
        groupState.deleting.insert(group.id)
        if groupState.selectedID == group.id { leaveGroup() }
        do {
            try await self.client(in: thisLoad).deleteGroup(group.id)
            guard thisLoad == loadCount else { return nil }
            groupState.mutations += 1
            groupState.groups.removeAll { $0.id == group.id }
            groupState.forget(group.id)
            groupState.deleting.remove(group.id)
            // What it was waiting for went with it.
            waitingChanged()
            refreshGroups()
            return nil
        } catch {
            guard thisLoad == loadCount else { return nil }
            groupState.deleting.remove(group.id)
            refreshGroups()
            return Self.groupProblem(error)
        }
    }

    /// A refusal in the app's words. Hermes's are for programs (`invalid_params`).
    static func groupProblem(_ error: any Error) -> String {
        if error is CancellationError { return "The gateway was left meanwhile." }
        if let file = error as? FileNotTaken { return file.why }
        var refusal: String?
        if case GatewayError.rejected(_, let message) = error { refusal = message }
        if let notSaid = error as? GatewayClient.GroupNotSaid { refusal = notSaid.message }
        if let message = refusal {
            switch message {
            case "runtime_coordination_required": return "This gateway isn't running group chats just now."
            // Hermes refuses a group that has gone in these same words, so they are not
            // taken to be about leave: the list is read again and says whether it is there.
            case "permission_denied", "invalid_params": return "The gateway refused that. The group may no longer be there."
            // A sentence is Hermes's own reason, where it gives one; a bare word is a code.
            default:
                if message.contains(" ") { return ShownText.visible(message, oneLine: true) }
                return GatewayProblem.text(for: GatewayError.rejected(code: 0, message: message))
            }
        }
        return GatewayProblem.text(for: error)
    }
}


/// Who answers in a group, as chosen when one is made: by bot, since its seats are not yet made.
enum GroupLead: Hashable {
    case everyone, automatic
    case bot(Bot.ID)

    @MainActor
    func routing(in group: GroupChat, among bots: [Bot]) -> GroupRouting? {
        switch self {
        case .everyone: return .everyone
        case .automatic: return .automatic
        case .bot(let id):
            guard let bot = bots.first(where: { $0.id == id }) else { return nil }
            let seat = GroupMember.seat(for: bot, among: bots)
            return group.members.first { $0.profile == seat.profile }.map { .lead(memberID: $0.id) }
        }
    }
}
