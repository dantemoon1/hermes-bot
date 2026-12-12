import HermesKit

/// Where the NEW line goes in a chat, as the screen showing it keeps it: over the first thing
/// said since the chat was last read, placed once and left there while the chat is open.
@MainActor
public struct ChatNewLine {
    /// The row the line goes over.
    public private(set) var from: TranscriptItem.ID?
    /// How far the chat had been read when it was opened.
    private var mark: ChatModel.ReadMark?
    /// `ChatModel.shows` as the chat was opened.
    private var openedAt: Int?
    private var isPlaced = false
    /// Everything the bot said on screen was new when the line was placed, so what it said
    /// first since may be further up, in older messages not yet read in.
    private var mayBeEarlier = false

    public init() {}

    /// The chat is being opened: asked before its history is read, which counts it as read.
    /// Only the first time counts, however often its screen comes back.
    public mutating func opened(_ target: ChatTarget, in chat: ChatModel, of roster: RosterModel) {
        if mark == nil { mark = roster.readMarkWhenShown(target) }
        if openedAt == nil { openedAt = chat.shows }
    }

    /// Places the line once the chat's history has been read since it was opened: what it
    /// showed before may not hold what is new. While the person's message is being answered
    /// nothing is read, and what they watch arrive is not new.
    public mutating func place(in chat: ChatModel) {
        guard !isPlaced, let openedAt, chat.phase == .loaded, chat.shows != openedAt || chat.isWorking else { return }
        isPlaced = true
        find(in: chat)
    }

    /// Older messages have been read in, which may hold the first one said since.
    public mutating func olderShown(in chat: ChatModel) {
        if mayBeEarlier { find(in: chat) }
    }

    private mutating func find(in chat: ChatModel) {
        from = mark.flatMap { chat.firstSaid(since: $0) }
        mayBeEarlier = chat.hasOlder && from != nil && from == chat.firstSaid(after: .distantPast)
    }
}

/// The same in a group chat, by its log.
@MainActor
public struct GroupNewLine {
    public private(set) var from: GroupItem.ID?
    private var isPlaced = false

    public init() {}

    /// Places the line once the group's log has been read since it was turned to.
    public mutating func place(in group: GroupChat, of roster: RosterModel) {
        guard !isPlaced, roster.isReadSinceShown(group) else { return }
        isPlaced = true
        from = roster.readMarkWhenShown(group).flatMap { roster.room(for: group).firstSaid(after: $0) }
    }
}
