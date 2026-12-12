import Foundation
import Synchronization

/// What a bot at work is up to, for its face: the one description every place that shows
/// the bot draws from, so its face in the chat and its face in the sidebar move in step.
///
/// What the face does is worked out from this and the time alone. The moves are by chance,
/// but the same chance wherever it is asked.
public struct FaceWork: Hashable, Sendable {
    public enum Stage: Hashable, Sendable {
        /// Sent, and nothing yet to say about what the bot is doing: it arrives, then is dots.
        case waiting
        case working
        /// Saying its answer.
        case writing
        /// Asked to stop, and not yet stopped.
        case stopping
        /// Answered.
        case done
        /// Waiting on the person: awake, upright and still but for a blink.
        case asking
        /// Stopped or failed: back to rest with nothing made of it.
        case settling
    }

    public let seed: UInt64
    public let began: Date
    public let stage: Stage
    public let since: Date
    /// Whether a spell of work has one of dots in it: not where the face stands for nothing
    /// but being busy, with no words beside it.
    public let hasDots: Bool
    /// What came just before, blended out of.
    private let earlier: Earlier?

    private struct Earlier: Hashable, Sendable {
        let stage: Stage
        let since: Date
    }

    /// A bot waiting on the person, whoever it is working for.
    public static let asking = FaceWork(seed: 0, began: .distantPast, stage: .asking)

    /// How long one stage takes to become the next.
    private static let blend = 0.25

    init(seed: UInt64, began: Date = .now, stage: Stage = .waiting, hasDots: Bool = true) {
        (self.seed, self.began, self.stage, self.hasDots, since, earlier) = (seed, began, stage, hasDots, began, nil)
    }

    /// Work by something known by name, such as a bot: a different run of moves each time.
    public init(of name: String, began: Date = .now, stage: Stage = .waiting, hasDots: Bool = true) {
        // FNV-1a: `Hasher` is different every run of the app.
        let hash = name.utf8.reduce(0xcbf2_9ce4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x0000_0100_0000_01b3 }
        self.init(seed: hash &+ UInt64(bitPattern: Int64(began.timeIntervalSince1970 * 10)), began: began, stage: stage, hasDots: hasDots)
    }

    private init(_ work: FaceWork, stage: Stage, at date: Date) {
        (seed, began, hasDots, self.stage, since) = (work.seed, work.began, work.hasDots, stage, date)
        earlier = Earlier(stage: work.stage, since: work.since)
    }

    /// The same work gone on to another stage.
    public func turned(to stage: Stage, at date: Date = .now) -> FaceWork {
        stage == self.stage ? self : FaceWork(self, stage: stage, at: date)
    }

    /// When a face that is done is back at rest, for good. Nil while it is at work.
    public var ends: Date? {
        switch stage {
        case .done: since + FaceReel.done.end
        case .settling: since + FaceReel.settling.end
        default: nil
        }
    }

    /// The bot is at work, rather than having just finished.
    public var isAtWork: Bool { ends == nil }

    func pose(at date: Date) -> FacePose {
        let now = Self.pose(of: stage, since: since, in: self, at: date)
        let along = date.timeIntervalSince(since) / Self.blend
        guard let earlier, along < 1 else { return now }
        // It leaves off waiting where it was, once it has stood up: it does not go on into
        // dots it is only coming out of.
        let left = earlier.stage == .waiting ? min(date, max(since, began + FaceReel.risen)) : date
        let before = Self.pose(of: earlier.stage, since: earlier.since, in: self, at: left)
        return .mix(before.unwound, now, FaceReel.Ease.smooth(max(0, along)))
    }

    /// When the face next has to be drawn at or after a time. Nil once it is at rest for good.
    func nextMove(at date: Date) -> Date? {
        if earlier != nil, date.timeIntervalSince(since) < Self.blend { return date }
        let (reel, start) = Self.reel(of: stage, since: since, in: self, at: date)
        if let next = reel.nextMove(at: max(0, date.timeIntervalSince(start))) { return start + next }
        switch stage {
        // The next reel, once this one has run out.
        case .working: return date < workingStart(since) ? workingStart(since) : start + FaceReel.workingLength
        case .writing: return start + FaceReel.writingLength
        case .stopping, .asking: return start + FaceReel.still.end
        case .waiting, .done, .settling: return nil
        }
    }

    /// A face that has only just arrived stays so for its moment before it gets to work.
    private func workingStart(_ since: Date) -> Date { max(since, began + FaceReel.arrivalLength) }

    private static func pose(of stage: Stage, since: Date, in work: FaceWork, at date: Date) -> FacePose {
        let (reel, start) = reel(of: stage, since: since, in: work, at: date)
        return reel.pose(at: max(0, date.timeIntervalSince(start)))
    }

    /// The reel a stage is in at a time, and when that reel began.
    private static func reel(of stage: Stage, since: Date, in work: FaceWork, at date: Date) -> (FaceReel, Date) {
        func turn(_ start: Date, _ length: Double) -> (Int, Date) {
            let round = max(0, Int(date.timeIntervalSince(start) / length))
            return (round, start + Double(round) * length)
        }
        let seed = work.seed &+ UInt64(bitPattern: Int64(since.timeIntervalSince(work.began) * 100))
        switch stage {
        case .waiting:
            // It arrives once: waiting again later on is only the dots.
            return since == work.began ? (.waiting, since) : (.dotted, max(since, work.began + FaceReel.arrivalLength))
        case .working:
            let start = work.workingStart(since)
            guard date >= start else { return (.arrival, work.began) }
            let (round, began) = turn(start, FaceReel.workingLength)
            return (kept(.working, seed &+ UInt64(round), dots: work.hasDots), began)
        case .writing:
            let (round, began) = turn(since, FaceReel.writingLength)
            return (kept(.writing, seed &+ UInt64(round)), began)
        case .stopping, .asking:
            let (_, began) = turn(since, FaceReel.still.end)
            return (.still, began)
        case .done: return (.done, since)
        case .settling: return (.settling, since)
        }
    }

    // MARK: Reels already made

    private struct Key: Hashable { let stage: Stage, seed: UInt64, dots: Bool }
    private static let reels = Mutex<[Key: FaceReel]>([:])

    /// A minute's moves are made once and asked about many times a second.
    private static func kept(_ stage: Stage, _ seed: UInt64, dots: Bool = true) -> FaceReel {
        let key = Key(stage: stage, seed: seed, dots: dots)
        return reels.withLock { reels in
            if let reel = reels[key] { return reel }
            if reels.count > 24 { reels.removeAll() }
            let reel: FaceReel = stage == .writing ? .writing(seed: seed) : .working(seed: seed, hasDots: dots)
            reels[key] = reel
            return reel
        }
    }

    // MARK: Looking at one thing

    /// For screenshots and review in development: `HERMES_BOT_FACE=spin` (or `-face spin` at
    /// launch, on a phone) has every working face do that one thing over and over. `dots`
    /// is the spell of dots. Nil when nothing is asked for; `.some(nil)` is the dots.
    /// A phone's release build asks for nothing.
    static let only: FaceShot?? = {
        #if DEBUG || os(macOS)
        let asked = ProcessInfo.processInfo.environment["HERMES_BOT_FACE"] ?? UserDefaults.standard.string(forKey: "face")
        #else
        let asked: String? = nil
        #endif
        guard let asked else { return nil }
        if asked == "dots" { return .some(nil) }
        return FaceShot(rawValue: asked).map { .some($0) }
    }()
}
