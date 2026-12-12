import Foundation
import HermesKit

/// Which primary workspace mode the app is showing: dedicated Bots or regular Chats.
public enum AppMode: String, CaseIterable, Codable, Sendable {
    case bots
    case chats

    static let storageKey = "appMode"

    public var label: String {
        switch self {
        case .bots: "Bots"
        case .chats: "Chats"
        }
    }

    var other: AppMode {
        switch self {
        case .bots: .chats
        case .chats: .bots
        }
    }
}

/// Active selection in Chats mode: either the blank draft composer or a persisted session.
public enum ChatSelection: Equatable, Hashable, Sendable {
    case draft
    case chat(String)

    public var sessionID: String? {
        if case .chat(let id) = self { return id }
        return nil
    }
}

/// A conversation target in either mode — a dedicated bot or a regular chat session
/// (persisted or unsaved draft) — keeping each target's local state under a disjoint key.
public struct ChatTarget: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case bot(Bot)
        case regular(RegularChat)
        case draft(profile: String)
    }

    static let draftKey = "chat:__draft__"

    static func regularKey(_ sessionID: String) -> String {
        "chat:\(sessionID)"
    }

    static func regularSessionID(fromKey key: String) -> String? {
        guard key.hasPrefix("chat:"), key != draftKey else { return nil }
        return String(key.dropFirst(5))
    }

    public let kind: Kind

    public init(_ bot: Bot) {
        self.kind = .bot(bot)
    }

    public init(_ regular: RegularChat) {
        self.kind = .regular(regular)
    }

    public static func draft(profile: String = "default") -> ChatTarget {
        ChatTarget(kind: .draft(profile: profile))
    }

    private init(kind: Kind) {
        self.kind = kind
    }

    public var id: String { key }

    /// Unique key in `RosterModel`'s local maps (`chats`, `shownThrough`, `liveSessions`).
    /// Prefixed for regular/draft chats so a session ID can never collide with a bot profile name.
    public var key: String {
        switch kind {
        case .bot(let bot): bot.id
        case .regular(let chat): Self.regularKey(chat.id)
        case .draft: Self.draftKey
        }
    }

    /// Gateway profile owning this chat (`bot.id` for bots, `"default"` for regular chats).
    public var profile: String {
        switch kind {
        case .bot(let bot): bot.id
        case .regular(let chat): chat.profile
        case .draft(let profile): profile
        }
    }

    public var displayTitle: String {
        switch kind {
        case .bot(let bot): bot.title
        case .regular(let chat): chat.displayTitle
        case .draft: "New Chat"
        }
    }

    public var speakerTitle: String {
        isRegular ? "Hermes" : displayTitle
    }

    public var bot: Bot? {
        if case .bot(let bot) = kind { return bot }
        return nil
    }

    var regular: RegularChat? {
        if case .regular(let chat) = kind { return chat }
        return nil
    }

    public var isDraft: Bool {
        if case .draft = kind { return true }
        return false
    }

    public var isRegular: Bool {
        switch kind {
        case .bot: false
        case .regular, .draft: true
        }
    }

    var storedChat: BotChat? {
        switch kind {
        case .bot(let bot): bot.chat
        case .regular(let chat): chat.chatRef
        case .draft: nil
        }
    }

    var modelLabel: String? {
        switch kind {
        case .bot(let bot): bot.model
        case .regular(let chat): chat.model
        case .draft: nil
        }
    }
}

/// Buckets for grouping regular chats in the Chats sidebar: live attention first, then
/// pinned, then chronological buckets.
public enum ChatDateGroup: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case needsAttention
    case pinned
    case today
    case yesterday
    case previous7Days
    case older

    public var id: Self { self }

    public var title: String {
        switch self {
        case .needsAttention: "Needs Attention"
        case .pinned: "Pinned"
        case .today: "Today"
        case .yesterday: "Yesterday"
        case .previous7Days: "Previous 7 Days"
        case .older: "Older"
        }
    }

    public struct Section: Identifiable, Equatable, Sendable {
        public let group: ChatDateGroup
        public let chats: [RegularChat]
        public var id: ChatDateGroup { group }
    }

    static func group(
        for date: Date?,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> ChatDateGroup {
        guard let date else { return .older }
        let startOfToday = calendar.startOfDay(for: now)
        if date >= startOfToday { return .today }
        if let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday),
           date >= startOfYesterday { return .yesterday }
        let sevenDaysAgo = calendar.date(byAdding: .day, value: -7, to: startOfToday) ?? startOfToday
        if date >= sevenDaysAgo { return .previous7Days }
        return .older
    }

    /// Groups regular chats into ordered, non-empty sections with newest chats first in each section.
    static func sections(
        for chats: [RegularChat],
        pinned: (RegularChat) -> Bool = \.isPinned,
        needsAttention: (RegularChat) -> Bool = { _ in false },
        now: Date = .now,
        calendar: Calendar = .current
    ) -> [Section] {
        var buckets: [ChatDateGroup: [RegularChat]] = [:]
        for chat in chats {
            let bucket: ChatDateGroup = needsAttention(chat)
                ? .needsAttention
                : (pinned(chat)
                    ? .pinned
                    : group(for: chat.lastActive ?? chat.startedAt, now: now, calendar: calendar))
            buckets[bucket, default: []].append(chat)
        }
        return allCases.compactMap { group in
            guard var items = buckets[group], !items.isEmpty else { return nil }
            items.sort { lhs, rhs in
                let lDate = lhs.lastActive ?? lhs.startedAt ?? .distantPast
                let rDate = rhs.lastActive ?? rhs.startedAt ?? .distantPast
                if lDate != rDate { return lDate > rDate }
                return lhs.id < rhs.id
            }
            return Section(group: group, chats: items)
        }
    }
}
