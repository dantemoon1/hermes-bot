import Foundation

/// A run of moves a face makes, worked out beforehand: where it goes, when it sets off and
/// how long it takes. What it looks like at any moment follows from that alone.
struct FaceReel: Equatable, Sendable {
    enum Ease: Sendable { case smooth, out, over, spin, linear

        func callAsFunction(_ t: Double) -> Double {
            switch self {
            case .linear: return t
            case .smooth: return t * t * (3 - 2 * t)
            case .out: return 1 - pow(1 - t, 3)
            case .over:
                let back = 1.4, u = t - 1
                return 1 + (back + 1) * u * u * u + back * u * u
            case .spin:
                // Gathers speed for a quarter of the way, goes evenly round the back, and
                // comes in a little past its rest before settling there.
                let past = 10.0 / 360
                if t < 0.28 { return 0.25 * pow(t / 0.28, 1.556) }
                if t < 0.64 { return 0.25 + 0.5 * (t - 0.28) / 0.36 }
                if t < 0.86 {
                    let u = (t - 0.64) / 0.22, speed = 0.22 * 0.5 / 0.36
                    return 0.75 + speed * u * (1 - u) * (1 - u) + (0.25 + past) * u * u * (3 - 2 * u)
                }
                return 1 + past * (1 - Ease.smooth((t - 0.86) / 0.14))
            }
        }
    }

    struct Move: Equatable, Sendable {
        var at: Double
        var over: Double
        var to: FacePose
        var ease: Ease
    }

    /// How long a blink takes, and when it is at its most shut.
    static let blink = 0.17
    /// How long Hermie's wings flutter: two beats, dying away.
    static let flutter = 0.4

    var from: FacePose
    private(set) var moves: [Move] = []
    private(set) var blinks: [Double] = []
    private(set) var flutters: [Double] = []
    /// When the face is three dots, from setting off to being a face again.
    private(set) var dots: [ClosedRange<Double>] = []
    /// Where the next move would set off.
    private(set) var end = 0.0

    init(from: FacePose = .upright) { self.from = from }

    var last: FacePose { (moves.last?.to ?? from).unwound }

    /// Goes to a pose, then stays there a while.
    mutating func go(_ pose: FacePose, over: Double, _ ease: Ease = .smooth, hold: Double = 0) {
        moves.append(Move(at: end, over: over, to: pose, ease: ease))
        end += over + hold
    }

    mutating func hold(_ seconds: Double) { end += seconds }
    /// Blinks while whatever comes next goes on.
    mutating func blink(after seconds: Double = 0) { blinks.append(end + seconds) }
    /// Flutters the wings, where there are any, while whatever comes next goes on.
    mutating func flutter(after seconds: Double = 0) { flutters.append(end + seconds) }

    /// Is three dots for a while, then a face again.
    mutating func becomeDots(for seconds: Double, then pose: FacePose = .upright) {
        let begun = end
        var dotted = last
        dotted.dots = 1
        go(dotted, over: 0.2, hold: seconds)
        if seconds.isFinite { go(pose, over: 0.22) }
        dots.append(begun...max(begun, seconds.isFinite ? end : .infinity))
    }

    mutating func append(_ other: FaceReel) {
        moves += other.moves.map { Move(at: $0.at + end, over: $0.over, to: $0.to, ease: $0.ease) }
        blinks += other.blinks.map { $0 + end }
        flutters += other.flutters.map { $0 + end }
        dots += other.dots.map { ($0.lowerBound + end)...($0.upperBound + end) }
        end += other.end
    }

    func pose(at time: Double) -> FacePose {
        var pose = from
        if let index = moves.lastIndex(where: { $0.at <= time }) {
            let move = moves[index]
            let before = index == 0 ? from : moves[index - 1].to.unwound
            let along = move.over <= 0 ? 1 : min(1, (time - move.at) / move.over)
            pose = along >= 1 ? move.to.unwound : .mix(before, move.to, move.ease(along))
        }
        if let blink = blinks.last(where: { $0 <= time && time < $0 + Self.blink }) {
            let along = (time - blink) / Self.blink
            // Shut for the middle of it.
            pose.eyes = pose.eyes.shut(min(1, 1.6 * sin(.pi * along)))
        }
        if let flutter = flutters.last(where: { $0 <= time && time < $0 + Self.flutter }) {
            let along = (time - flutter) / Self.flutter
            pose.wing += 10 * sin(4 * .pi * along) * (1 - along)
        }
        if let spell = dots.last(where: { $0.contains(time) }) {
            // The face goes into the middle one, and the large one sets off from there.
            pose.wave = (1 + max(0, time - spell.lowerBound - 0.2) / 0.35).truncatingRemainder(dividingBy: 3)
        }
        return pose
    }

    /// When the face next moves at or after a time: that time itself while it is moving, and
    /// nil when it never does again.
    func nextMove(at time: Double) -> Double? {
        var next = Double.infinity
        for move in moves where move.at + move.over > time { next = min(next, max(move.at, time)); if move.at >= time { break } }
        for blink in blinks where blink + Self.blink > time { next = min(next, max(blink, time)) }
        for flutter in flutters where flutter + Self.flutter > time { next = min(next, max(flutter, time)) }
        for spell in dots where spell.upperBound > time { next = min(next, max(spell.lowerBound, time)) }
        return next.isFinite ? next : nil
    }
}

extension FacePose.Eyes {
    static let bars = FacePose.Eyes()
    /// Small and round, as on arriving.
    static let round = both(0.15, 0.15, gap: 0.24)
    /// Wide and round, musing.
    static let wide = both(0.17, 0.145, gap: 0.22)
    /// Half shut, writing.
    static let dash = both(0.17, 0.07, gap: 0.24)
    static let happy = both(0.195, 0.085, gap: 0.255, arch: 1)
    /// Slightly smaller bars: looking at something far off.
    static let narrow = both(0.09, 0.185, gap: 0.19)

    /// Round, with the nearer one the larger: the head turned to look to one side.
    static func turned(_ side: Double, y: Double = 0) -> Self {
        let near = 0.155, far = 0.12
        return Self(
            leftWidth: side < 0 ? near : far, leftHeight: side < 0 ? near : far,
            rightWidth: side < 0 ? far : near, rightHeight: side < 0 ? far : near,
            gap: 0.2, x: side * 0.6, y: y)
    }

    func looking(_ x: Double, _ y: Double) -> Self {
        var eyes = self
        (eyes.x, eyes.y) = (x, y)
        return eyes
    }
}

/// Chance that comes out the same each time for the same beginning, so that the same bot's
/// face does the same thing everywhere it is shown. (SplitMix64.)
struct FaceChance: RandomNumberGenerator {
    var state: UInt64

    init(_ seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The things a face does, each starting and ending upright with bar eyes.
enum FaceShot: String, CaseIterable, Sendable {
    /// Tips its head one way and blinks, then the other.
    case tilt
    /// Dips, and goes head over heels.
    case tumble
    /// Spins on its upright axis.
    case spin
    /// Looks off to one side, then round to the other with wide eyes.
    case look
    /// Wide-eyed, its head going from side to side.
    case muse
    /// Leans back to look up at something, then across.
    case peer
    /// Swings from side to side.
    case rock
    /// Draws back, small and wide-eyed.
    case back
    /// Hops.
    case hop
    /// Nods.
    case nod

    func reel(_ chance: inout FaceChance) -> FaceReel {
        var reel = FaceReel()
        let side: Double = Bool.random(using: &chance) ? 1 : -1
        func vary(_ value: Double, by part: Double = 0.2) -> Double { value * Double.random(in: 1 - part...1 + part, using: &chance) }
        switch self {
        case .tilt:
            reel.blink(after: 0.62)
            reel.go(FacePose(roll: 12 * side, y: 0.01), over: 0.32, hold: vary(0.85))
            reel.go(.upright, over: 0.22, hold: 0.05)
            reel.go(FacePose(roll: -9 * side), over: 0.28, hold: vary(0.7))
            reel.go(.upright, over: 0.25)
        case .tumble:
            let eyes = FacePose.Eyes.bars.looking(0, 0.3)
            reel.go(FacePose(y: 0.04, stretch: 0.98, eyes: eyes), over: 0.14, hold: 0.06)
            reel.go(FacePose(pitch: 360, eyes: eyes), over: 0.38, .spin, hold: 0.05)
            reel.go(.upright, over: 0.2)
        case .spin:
            reel.go(FacePose(roll: -20 * side), over: 0.3, hold: vary(0.2))
            reel.go(FacePose(yaw: 360 * side, eyes: .bars.looking(0.3 * side, 0)), over: 0.38, .spin)
            reel.go(.upright, over: 0.18)
        case .look:
            reel.go(FacePose(x: -0.02 * side, eyes: .bars.looking(-0.45 * side, 0)), over: 0.22, hold: vary(0.6))
            reel.go(FacePose(roll: 2 * side, x: 0.08 * side, eyes: .turned(side)), over: 0.24, .out, hold: vary(0.8))
            reel.go(FacePose(x: 0.02 * side, eyes: .bars.looking(0.3 * side, 0)), over: 0.2, hold: vary(0.5))
            reel.go(.upright, over: 0.16)
        case .muse:
            let eyes = FacePose.Eyes.wide
            reel.go(FacePose(eyes: eyes.looking(0, -0.1)), over: 0.22, hold: 0.3)
            reel.go(FacePose(roll: -17 * side, x: 0.03 * side, eyes: eyes.looking(-0.35 * side, 0.4)), over: 0.4, hold: vary(0.35))
            reel.go(FacePose(roll: -2 * side, eyes: eyes.looking(0, -0.4)), over: 0.4, hold: vary(0.5))
            reel.go(FacePose(roll: -13 * side, x: 0.04 * side, eyes: eyes.looking(0.3 * side, -0.45)), over: 0.35, hold: vary(0.3))
            reel.go(FacePose(roll: 14 * side, x: -0.03 * side, eyes: eyes.looking(-0.3 * side, 0.1)), over: 0.35, hold: vary(0.3))
            reel.go(FacePose(roll: 0, eyes: eyes), over: 0.5, hold: 0.1)
            reel.go(FacePose(roll: -11 * side, eyes: eyes.looking(0.15 * side, 0)), over: 0.4, hold: vary(0.35))
            reel.go(.upright, over: 0.4)
        case .peer:
            reel.go(FacePose(roll: -26 * side, eyes: .narrow.looking(0.35 * side, -0.6)), over: 0.35, hold: vary(0.9))
            reel.go(FacePose(roll: 0, x: -0.07 * side, eyes: .narrow.looking(-0.4 * side, 0)), over: 0.35, hold: vary(0.6))
            reel.go(FacePose(roll: -27 * side, y: -0.01, eyes: .narrow.looking(0.1 * side, -0.4)), over: 0.35, hold: vary(0.3))
            reel.go(FacePose(roll: -8 * side), over: 0.25, hold: 0.15)
            reel.go(.upright, over: 0.3)
        case .rock:
            var to = side
            for swing in 0..<Int.random(in: 3...4, using: &chance) {
                reel.go(FacePose(roll: vary(30, by: 0.08) * to, eyes: .bars.looking(0.12 * to, 0.15)), over: swing == 0 ? 0.5 : 0.9, hold: 0.05)
                to = -to
            }
            reel.go(.upright, over: 0.45)
        case .back:
            reel.go(FacePose(scale: 0.65, eyes: .round.looking(0.3 * side, -0.2)), over: 0.24, hold: vary(0.75))
            reel.go(.upright, over: 0.28, .out)
        case .hop:
            reel.go(FacePose(y: 0.045, stretch: 0.93), over: 0.13)
            reel.go(FacePose(y: -0.07, stretch: 1.06), over: 0.18, .out)
            reel.go(FacePose(y: 0.03, stretch: 0.97), over: 0.16)
            reel.go(.upright, over: 0.2, .over)
        case .nod:
            for _ in 0..<2 {
                reel.go(FacePose(pitch: -18, y: 0.03, eyes: .bars.looking(0, 0.3)), over: 0.18)
                reel.go(FacePose(y: -0.01, eyes: .bars.looking(0, -0.1)), over: 0.2)
            }
            reel.go(.upright, over: 0.12)
        }
        return reel
    }
}

extension FaceReel {
    /// How long one working reel runs before the next.
    static let workingLength = 60.0

    /// A minute of work: the shots in a chance order, a spin of one sort or the other every
    /// ten seconds or so, and one spell of dots past the middle. Begins and ends upright.
    static func working(seed: UInt64, hasDots: Bool = true) -> FaceReel {
        var chance = FaceChance(seed)
        var reel = FaceReel()
        if let only = FaceWork.only {
            // For looking at one of them, over and over.
            while reel.end < workingLength - 8 {
                reel.hold(0.8)
                if let only { reel.append(only.reel(&chance)) } else { reel.becomeDots(for: 4) }
            }
            return reel
        }
        func pause(_ range: ClosedRange<Double>) {
            let seconds = Double.random(in: range, using: &chance)
            // A long look straight ahead has a blink in it.
            if seconds > 0.9 { reel.blink(after: seconds * 0.45) }
            reel.hold(seconds)
        }
        let dotsAt = Double.random(in: 26...40, using: &chance)
        var dotted = !hasDots
        var turns: [FaceShot] = [], between: [FaceShot] = [], previous: FaceShot?
        pause(0.5...1.0)
        while true {
            if turns.isEmpty { turns = [.tumble, .spin].shuffled(using: &chance) }
            // Two or so quieter things, then a turn right round.
            for _ in 0..<Int.random(in: 1...2, using: &chance) {
                if between.isEmpty { between = [.tilt, .look, .muse, .peer, .rock, .back, .hop, .nod, .look, .tilt].shuffled(using: &chance) }
                if between.last == previous, between.count > 1 { between.swapAt(0, between.count - 1) }
                let shot = between.removeLast()
                let made = shot.reel(&chance)
                guard reel.end + made.end < workingLength - 3 else { return reel }
                reel.append(made)
                previous = shot
                pause(1.0...2.4)
            }
            if !dotted, reel.end > dotsAt {
                dotted = true
                reel.becomeDots(for: Double.random(in: 3...4.2, using: &chance))
                pause(0.5...0.9)
            }
            let made = turns.removeLast().reel(&chance)
            guard reel.end + made.end < workingLength - 3 else { return reel }
            reel.append(made)
            pause(1.4...2.8)
        }
    }

    /// Writing the answer: eyes half shut, rocking slowly, with a spin now and then.
    static let writingLength = 24.0
    static func writing(seed: UInt64) -> FaceReel {
        var chance = FaceChance(seed)
        let eyes = FacePose.Eyes.dash
        var reel = FaceReel(from: FacePose(eyes: eyes.looking(0, -0.2)))
        var side = Bool.random(using: &chance) ? 1.0 : -1.0
        var spinAt = Double.random(in: 7...10, using: &chance)
        while reel.end < writingLength - 2.6 {
            reel.go(FacePose(roll: side * Double.random(in: 14...19, using: &chance), eyes: eyes.looking(0.15 * side, -0.3)), over: Double.random(in: 0.65...0.8, using: &chance), hold: Double.random(in: 0.12...0.25, using: &chance))
            if reel.end > spinAt {
                spinAt += Double.random(in: 8...12, using: &chance)
                reel.go(FacePose(roll: -side * 10, yaw: 360 * side, eyes: eyes.looking(-0.15 * side, -0.3)), over: 0.4, .spin, hold: 0.2)
            }
            side = -side
        }
        reel.go(reel.from, over: 0.45)
        return reel
    }

    static let arrivalLength = 0.9
    /// How long it takes to stand up out of its rest.
    static let risen = 0.15
    /// Arriving: out of its rest, upright and wide-eyed, and straight to work.
    static let arrival: FaceReel = {
        var reel = FaceReel(from: .resting)
        reel.go(FacePose(eyes: .round), over: risen, .out, hold: arrivalLength - risen - 0.18)
        reel.go(.upright, over: 0.18)
        return reel
    }()

    /// Arriving with nothing yet to say: wide-eyed, and from that into the dots.
    static let waiting: FaceReel = {
        var reel = FaceReel(from: .resting)
        reel.go(FacePose(eyes: .round), over: risen, .out, hold: arrivalLength - risen)
        reel.becomeDots(for: .infinity)
        return reel
    }()

    /// Waiting again later on: the dots, until something is heard.
    static let dotted: FaceReel = {
        var reel = FaceReel()
        reel.becomeDots(for: .infinity)
        return reel
    }()

    /// Being stopped: upright, and only blinking.
    static let still: FaceReel = {
        var reel = FaceReel()
        for _ in 0..<6 { reel.hold(3); reel.blink(); reel.hold(1.6) }
        return reel
    }()

    /// Done: pleased, with a flutter of the wings, two bounces, then back to rest.
    static let done: FaceReel = {
        let eyes = FacePose.Eyes.happy
        var reel = FaceReel()
        reel.flutter()
        reel.go(FacePose(eyes: eyes), over: 0.16, hold: 0.28)
        func bounce(_ roll: Double) {
            reel.go(FacePose(y: 0.05, stretch: 0.93, eyes: eyes), over: 0.15)
            reel.go(FacePose(roll: roll, y: -0.06, stretch: 1.06, eyes: eyes), over: 0.2, .out, hold: 0.04)
            reel.go(FacePose(roll: roll, y: 0.03, stretch: 0.96, eyes: eyes), over: 0.16)
        }
        bounce(0)
        reel.go(FacePose(eyes: eyes), over: 0.16, .out, hold: 0.55)
        bounce(-11)
        reel.go(FacePose(roll: 18, y: -0.02, eyes: eyes), over: 0.28, .out, hold: 0.3)
        reel.go(FacePose(eyes: eyes), over: 0.3, hold: 0.8)
        reel.go(.upright, over: 0.16)
        reel.blink(after: 0.35)
        reel.hold(0.7)
        reel.go(.resting, over: 0.32, .out)
        return reel
    }()

    /// Straight back to rest.
    static let settling: FaceReel = {
        var reel = FaceReel()
        reel.go(.resting, over: 0.3, .out)
        return reel
    }()
}
