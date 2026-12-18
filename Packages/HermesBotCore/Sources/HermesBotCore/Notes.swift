import Foundation
import HermesBotUI
import HermesKit

/// A change to what this app notes about a bot on its gateway (the `hermes-bot` key of the
/// bot's `ui_meta`), as what is to be changed and never as the whole, so it can be put on the
/// notes as they stand at whatever moment it is saved.
struct NotesChange {
    var title: String?
    var look: AvatarLook?
    var starter: BotStarter?
    /// How far the bot's chat has been read.
    var read: Date?
    var pinned: Bool?
    var mark: RosterModel.Mark?
    /// On the main bot only: how far group chats were read, and the marks on them.
    var groups: GroupNotes.Change?
    /// On the main bot only: the person's name for the gateway.
    var gatewayName: GatewayNaming?
    var panel: SpacePanel.Change?
    /// On the main bot only, relative to the bookmarks in the fresh listing.
    var spaceMove: SpacePanel.Move?

    /// A name for the gateway: one just given here (or, with nil, taken away), or one from when
    /// each device kept its own, for a gateway that has none.
    enum GatewayNaming: Equatable {
        case asked(String?)
        case ifUnnamed(String)
    }

    /// Names and faces, for saying what did not stay.
    var isNameOrFace: Bool { title != nil || look != nil }

    @MainActor @discardableResult
    func apply(to ours: inout [String: JSONValue], bots: [Bot] = []) -> Bool {
        if let spaceMove, !spaceMove.apply(to: &ours, bots: bots) { return false }
        if let starter { ours["starter"] = .string(starter.rawValue) }
        if let title { ours["title"] = .string(title) }
        if let look {
            ours["avatar"] = .object(["shape": .string(look.shape.rawValue), "color": .string(look.color.rawValue)])
        }
        if let read {
            // Never back: another device may have read further.
            let theirs = ours["read"]?.numberValue
            if theirs.map({ read.timeIntervalSince1970 - $0 > 0.01 }) ?? true { ours["read"] = .number(max(theirs ?? 0, read.timeIntervalSince1970)) }
        }
        // Written only when true, and taken out when not, so our notes carry only what is so.
        if let pinned { ours["pinned"] = pinned ? .bool(true) : nil }
        if let mark { RosterModel.apply(mark, to: &ours) }
        groups?.apply(to: &ours)
        panel?.apply(to: &ours)
        switch gatewayName {
        case .asked(let name): ours[Bot.gatewayNameKey] = name.map(JSONValue.string)
        case .ifUnnamed(let name): if Bot.gatewayName(in: .object(ours)) == nil { ours[Bot.gatewayNameKey] = .string(name) }
        case nil: break
        }
        return true
    }
}

/// What this app notes about group chats on the main bot, since Hermes keeps nothing of an
/// app's per group: how far each was read, by its log's place, and when one was marked unread.
/// Two small maps by the group's id.
struct GroupNotes: Equatable {
    static let readKey = "groupsRead"
    static let unreadKey = "groupsUnread"

    var read: [String: Int] = [:]
    var unread: [String: Date] = [:]

    var ids: Set<String> { Set(read.keys).union(unread.keys) }

    init() {}

    init(_ ours: JSONValue?) {
        if case .object(let places)? = ours?[Self.readKey] { read = places.compactMapValues(\.logPlace) }
        if case .object(let marks)? = ours?[Self.unreadKey] {
            unread = marks.compactMapValues { $0.numberValue.map(Date.init(timeIntervalSince1970:)) }
        }
    }

    /// What has happened here that the gateway is not known to hold.
    struct Change: Equatable, Codable {
        /// Read this far. Only ever forward.
        var read: [String: Int] = [:]
        /// Seen here for the first time, and taken as read this far: only where the gateway
        /// knows no better, since another device may have looked before.
        var firstSeen: [String: Int] = [:]
        var marks: [String: RosterModel.Mark] = [:]
        /// Groups that are no more, which the gateway's notes still name.
        var gone: Set<String> = []

        var ids: Set<String> { Set(read.keys).union(firstSeen.keys).union(marks.keys) }

        var isEmpty: Bool { read.isEmpty && firstSeen.isEmpty && marks.isEmpty && gone.isEmpty }

        func apply(to ours: inout [String: JSONValue]) {
            var places: [String: JSONValue] = [:]
            var unread: [String: JSONValue] = [:]
            if case .object(let held)? = ours[GroupNotes.readKey] { places = held }
            if case .object(let held)? = ours[GroupNotes.unreadKey] { unread = held }
            for id in gone {
                places[id] = nil
                unread[id] = nil
            }
            for (id, place) in firstSeen where places[id]?.logPlace == nil { places[id] = .number(Double(place)) }
            for (id, place) in read where place > places[id]?.logPlace ?? -1 { places[id] = .number(Double(place)) }
            for (id, mark) in marks {
                switch mark {
                // The later of two: one told late does not stand in for one made since.
                case .on(let at): unread[id] = .number(max(at.timeIntervalSince1970, unread[id]?.numberValue ?? 0))
                case .off(let before):
                    if let made = unread[id]?.numberValue, made < before.timeIntervalSince1970 { unread[id] = nil }
                }
            }
            ours[GroupNotes.readKey] = places.isEmpty ? nil : .object(places)
            ours[GroupNotes.unreadKey] = unread.isEmpty ? nil : .object(unread)
        }

        /// Takes up what was kept by an earlier run, or under another name for the gateway,
        /// whichever of the two is the older.
        mutating func take(_ kept: Change) {
            read.merge(kept.read, uniquingKeysWith: max)
            // The less of the two, so nothing not looked at counts as read; and a place read
            // to stands over either.
            firstSeen.merge(kept.firstSeen, uniquingKeysWith: min)
            firstSeen = firstSeen.filter { read[$0.key] == nil }
            marks.merge(kept.marks) { $0.time < $1.time ? $1 : $0 }
            gone.formUnion(kept.gone)
        }

        /// Takes out what the gateway has now been given, leaving anything newer.
        mutating func settle(_ saved: Change) {
            read = read.filter { saved.read[$0.key] != $0.value }
            firstSeen = firstSeen.filter { saved.firstSeen[$0.key] != $0.value }
            marks = marks.filter { saved.marks[$0.key] != $0.value }
            gone.subtract(saved.gone)
        }
    }
}

extension JSONValue {
    /// A place in a group's log: a whole number, not negative.
    var logPlace: Int? { numberValue.flatMap { Int(exactly: $0) }.flatMap { $0 >= 0 ? $0 : nil } }
}

extension Bot {
    static let gatewayNameKey = "gatewayName"

    /// The person's name for the gateway, as our notes on a bot (the main one's) give it.
    static func gatewayName(in ours: JSONValue?) -> String? {
        guard let name = ours?[gatewayNameKey]?.stringValue else { return nil }
        let shown = ShownText.visible(String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60)), oneLine: true, prose: true)
        return shown.isEmpty ? nil : shown
    }

    var gatewayName: String? { Self.gatewayName(in: uiMeta["hermes-bot"]) }
    var groupNotes: GroupNotes { GroupNotes(uiMeta["hermes-bot"]) }
}

extension RosterModel {
    /// The main bot's notes have been read, or saved: what they say of group chats and of the
    /// gateway's name is taken up here, and what they lack of ours is saved to them.
    func mainNotesRead() {
        guard let main = mainBot else { return }
        groupState.hold(main.groupNotes)
        if !gatewayIsFixed, !mainNotesRefused, !cannotEditBots {
            switch store.nicknameStanding {
            case .asked: break
            case .own:
                // A name from when each device kept its own: the gateway's is taken over it.
                if main.gatewayName != nil || store.nickname == nil { store.setNickname(main.gatewayName, standing: .gateways) }
            case .gateways: store.setNickname(main.gatewayName, standing: .gateways)
            }
        }
        showNickname()
        shareNickname()
        saveMainNotes()
    }

    /// The name this device has for the gateway that the main bot's notes may lack.
    private var namingToSave: NotesChange.GatewayNaming? {
        guard !gatewayIsFixed else { return nil }
        return switch store.nicknameStanding {
        case .asked: .asked(store.nickname)
        case .own: store.nickname.map { .ifUnnamed($0) }
        case .gateways: nil
        }
    }

    /// Saves to the main bot's notes, in a moment, what happened here that they are not known
    /// to hold. One save at a time, covering whatever has come by the time it goes. One that
    /// does not get through is tried again later; a gateway that will not keep our notes is
    /// not asked again, and what is kept on this device is all there is, as it always was.
    func saveMainNotes(after wait: Duration = .seconds(2)) {
        guard mainNotesSaving == nil, !mainNotesRefused, !cannotEditBots, let main = mainBot else { return }
        guard !groupState.unsaved.isEmpty || namingToSave != nil else { return }
        let thisLoad = loadCount
        mainNotesSaving = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self, thisLoad == self.loadCount else { return }
            let groups = self.groupState.unsaved
            let naming = self.namingToSave
            let saved = await self.saveInTurn(NotesChange(groups: groups, gatewayName: naming), forBot: main.id, in: thisLoad).value
            // Cancelled: another has been asked for in its place, and settles the same.
            guard !Task.isCancelled, thisLoad == self.loadCount else { return }
            self.mainNotesSaving = nil
            switch saved {
            case .done:
                self.groupState.saved(groups)
                // Named again meanwhile, that is still to be told.
                if naming != nil, naming == self.namingToSave { self.store.setNickname(self.store.nickname, standing: .gateways) }
                self.mainNotesRead()
            case .refused: self.mainNotesRefused = true
            // A token no longer taken is not tried again and again; being let in is heard of.
            // No main bot listed: what is owed goes when the roster is next read with it there.
            case .gone: break
            case .failed: if !self.tokenRefused { self.saveMainNotes(after: self.mainNotesRetry) }
            }
        }
    }
}
