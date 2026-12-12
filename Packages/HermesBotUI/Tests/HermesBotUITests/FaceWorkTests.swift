import Foundation
import SwiftUI
import Testing
@testable import HermesBotUI

private let seeds: [UInt64] = [0, 1, 7, 42, 9_000_000_001, .max]
private let begun = Date(timeIntervalSince1970: 1_800_000_000)

/// Two poses nobody could tell apart.
private func near(_ a: FacePose, _ b: FacePose, within slack: Double = 0.001) -> Bool {
    let keys: [KeyPath<FacePose, Double>] = [\.lean, \.x, \.y, \.scale, \.stretch, \.dots, \.eyes.leftWidth, \.eyes.leftHeight, \.eyes.rightWidth, \.eyes.rightHeight, \.eyes.gap, \.eyes.x, \.eyes.y, \.eyes.arch]
    let turns: [KeyPath<FacePose, Double>] = [\.roll, \.yaw, \.pitch]
    let a = a.unwound, b = b.unwound
    return keys.allSatisfy { abs(a[keyPath: $0] - b[keyPath: $0]) <= slack } && turns.allSatisfy { abs(a[keyPath: $0] - b[keyPath: $0]) <= slack * 100 }
}

@Suite struct FaceReelTests {
    @Test(arguments: seeds) func theSameChanceMakesTheSameMoves(seed: UInt64) {
        #expect(FaceReel.working(seed: seed) == FaceReel.working(seed: seed))
        #expect(FaceReel.writing(seed: seed) == FaceReel.writing(seed: seed))
    }

    @Test func anotherChanceMakesOthers() {
        #expect(FaceReel.working(seed: 1) != FaceReel.working(seed: 2))
    }

    /// One reel runs on into the next, so each must leave off where it began.
    @Test(arguments: seeds) func aReelEndsWhereItBeganAndInItsTime(seed: UInt64) {
        let working = FaceReel.working(seed: seed)
        #expect(working.end <= FaceReel.workingLength)
        #expect(working.end > FaceReel.workingLength / 2)
        #expect(near(working.pose(at: FaceReel.workingLength), .upright))
        #expect(near(working.pose(at: 0), .upright))
        let writing = FaceReel.writing(seed: seed)
        #expect(writing.end <= FaceReel.writingLength)
        #expect(near(writing.pose(at: FaceReel.writingLength), writing.pose(at: 0)))
    }

    @Test func everyShotBeginsAndEndsUpright() {
        for shot in FaceShot.allCases {
            for seed in seeds {
                var chance = FaceChance(seed)
                let reel = shot.reel(&chance)
                #expect(near(reel.pose(at: 0), .upright), "\(shot)")
                #expect(near(reel.pose(at: reel.end), .upright), "\(shot)")
                #expect(reel.nextMove(at: reel.end + 0.01) == nil, "\(shot)")
            }
        }
    }

    /// A minute's work has a turn on each axis and one spell of dots, or none where it
    /// should have none.
    @Test(arguments: seeds) func aMinuteHasEverythingInIt(seed: UInt64) {
        let reel = FaceReel.working(seed: seed)
        #expect(reel.moves.contains { $0.to.yaw != 0 })
        #expect(reel.moves.contains { $0.to.pitch != 0 })
        #expect(reel.dots.count == 1)
        #expect(FaceReel.working(seed: seed, hasDots: false).dots.isEmpty)
    }

    /// The eye follows a face from one drawing to the next: nothing but a spin goes further
    /// than that between two sixtieths of a second.
    @Test(arguments: seeds) func itNeverJumps(seed: UInt64) {
        for (reel, length) in [(FaceReel.working(seed: seed), FaceReel.workingLength), (.writing(seed: seed), FaceReel.writingLength), (.done, FaceReel.done.end)] {
            var before = reel.pose(at: 0)
            for frame in 1...Int(length * 60) {
                let now = reel.pose(at: Double(frame) / 60)
                #expect(abs(now.roll - before.roll) < 7, "\(frame)")
                #expect(abs(now.x - before.x) < 0.04 && abs(now.y - before.y) < 0.04, "\(frame)")
                #expect(abs(now.scale - before.scale) < 0.06 && abs(now.stretch - before.stretch) < 0.06, "\(frame)")
                let turned = abs(FacePose(yaw: now.yaw - before.yaw, pitch: now.pitch - before.pitch).unwound.yaw)
                #expect(turned < 36, "\(frame)")
                before = now
            }
        }
    }

    /// Nothing is drawn while nothing moves: whenever the next move is said to be later,
    /// the face is just the same until then.
    @Test(arguments: seeds) func nothingMovesUntilItIsSaidTo(seed: UInt64) {
        for (reel, length) in [(FaceReel.working(seed: seed), FaceReel.workingLength), (.writing(seed: seed), FaceReel.writingLength), (.done, FaceReel.done.end), (.still, FaceReel.still.end)] {
            var time = 0.0, still = 0.0
            while time < length {
                let next = reel.nextMove(at: time) ?? length
                #expect(next >= time)
                if next > time {
                    for part in [0.0, 0.3, 0.6, 0.99] { #expect(near(reel.pose(at: time), reel.pose(at: time + (next - time) * part)), "at \(time)") }
                    still += next - time
                }
                time = max(next, time + 1.0 / 60)
            }
            #expect(still > length * 0.1, "it holds still some of the time")
        }
    }

    @Test func itIsPleasedThenBackAtRest() {
        #expect(FaceReel.done.pose(at: 1).eyes.arch == 1)
        #expect(FaceReel.done.pose(at: FaceReel.done.end) == .resting)
        #expect(FaceReel.settling.pose(at: FaceReel.settling.end) == .resting)
        #expect(FaceReel.settling.end <= 0.5)
    }

    /// Every eye on every face is on its body through everything a face does. While it is
    /// turning they go round the edge, and are cut off by it.
    @Test func eyesStayOnTheBodyWhateverItDoes() {
        var chance = FaceChance(3)
        var reels = FaceShot.allCases.map { ("\($0)", $0.reel(&chance)) }
        reels += [("writing", .writing(seed: 5)), ("arrival", .arrival), ("done", .done), ("settling", .settling), ("still", .still)]
        for shape in AvatarShape.allCases {
            for (name, reel) in reels {
                for step in 0...Int(reel.end / 0.1) {
                    let pose = reel.pose(at: Double(step) * 0.1)
                    let face = FaceDrawing(look: AvatarLook(shape: shape, color: .teal), pose: pose, size: 100, scheme: .light)
                    guard !face.isTurning, pose.dots == 0 else { continue }
                    let (solid, edge) = face.solid(center: .zero)
                    let whole = solid.union(solid.strokedPath(StrokeStyle(lineWidth: edge + 2, lineJoin: .round)))
                    for eye in face.eyes(center: .zero) {
                        let off = eye.subtracting(whole).boundingRect
                        #expect(off.isEmpty || off.width < 0.8 || off.height < 0.8, "\(shape)'s eye is off its body at \(step) of \(name): \(off)")
                    }
                }
            }
        }
    }
}

/// Every pose a face takes: each move it makes, and turns right round each way.
private func everyPose() -> [(String, FacePose)] {
    var chance = FaceChance(3)
    var reels = FaceShot.allCases.map { ("\($0)", $0.reel(&chance)) }
    reels += [("writing", .writing(seed: 5)), ("arrival", .arrival), ("done", .done), ("settling", .settling), ("still", .still)]
    var poses = reels.flatMap { name, reel in (0...Int(reel.end / 0.05)).map { ("\(name) at \(Double($0) * 0.05)", reel.pose(at: Double($0) * 0.05)) } }
    for angle in stride(from: 0.0, to: 360, by: 7.5) {
        poses += [("yaw \(angle)", FacePose(yaw: angle)), ("pitch \(angle)", FacePose(pitch: angle)), ("both \(angle)", FacePose(yaw: angle, pitch: angle / 2))]
    }
    for dots in stride(from: 0.0, through: 0.5, by: 0.05) { poses.append(("dots \(dots)", FacePose(dots: dots))) }
    return poses
}

/// The body as it is drawn: its outline and the line round it that softens its corners.
private func whole(_ face: FaceDrawing) -> Path {
    let (solid, edge) = face.solid(center: .zero)
    return solid.union(solid.strokedPath(StrokeStyle(lineWidth: edge + 2, lineJoin: .round)))
}

/// Hermie is a ball with wings, and stays one.
@Suite struct HermieTests {
    private func face(_ pose: FacePose, size: CGFloat = 100, color: AvatarColor = .ink) -> FaceDrawing {
        FaceDrawing(look: AvatarLook(shape: .hermie, color: color), pose: pose, size: size, scheme: .light)
    }

    /// His eyes stay on his head through everything he does. Seen square they are wholly on
    /// it; turning, they go round the back of him as on any ball, and are cut off by his
    /// outline as they go, but never wander off it.
    @Test func hisEyesStayOnHisHeadWhateverHeDoes() {
        for (name, pose) in everyPose() where pose.dots < 0.75 {
            let face = face(pose), body = whole(face)
            // An eye going over the top is drawn cut off by his outline, so its middle may sit
            // a little past it, never further.
            let near = body.union(body.strokedPath(StrokeStyle(lineWidth: 8, lineJoin: .round)))
            // One seen edge-on is drawn as nothing.
            for eye in face.eyes(center: .zero) where eye.boundingRect.width > 0.01 && eye.boundingRect.height > 0.01 {
                if face.isTurning {
                    let middle = CGPoint(x: eye.boundingRect.midX, y: eye.boundingRect.midY)
                    #expect(near.contains(middle), "an eye has wandered off his head at \(name): \(middle)")
                } else {
                    let off = eye.subtracting(body).boundingRect
                    #expect(off.isEmpty || off.width < 0.8 || off.height < 0.8, "an eye is off his head at \(name): \(off)")
                }
            }
        }
    }

    /// His wings are fixed to his head: in every pose each one still meets it, and none flies
    /// off; going into the dots they tuck away into the middle.
    @Test func hisWingsStayOnHisHead() {
        for (name, pose) in everyPose() {
            for size in [100.0, 16] as [CGFloat] {
                let face = face(pose, size: size), body = whole(face)
                let wings = face.wings(center: .zero)
                if pose.dots >= FaceDrawing.tucked { #expect(wings.isEmpty, "\(name)"); continue }
                #expect(wings.count == 2, "\(name)")
                for wing in wings {
                    #expect(!wing.shape.intersection(body).isEmpty, "a wing has come off at \(name), \(size) points")
                    // Never past the room a moving face is drawn in.
                    let reach = wing.shape.boundingRect.insetBy(dx: -0.001, dy: -0.001)
                    #expect(CGRect(x: -size * 0.7, y: -size * 0.7, width: size * 1.4, height: size * 1.4).contains(reach), "\(name): \(reach)")
                }
                // Ribs only where there is room for them, fading as the wings tuck.
                #expect(wings.allSatisfy { ($0.rib != nil) == (size >= EyeMetrics.small) }, "\(name)")
                #expect(wings.allSatisfy { pose.dots > 0 || $0.ribShows == 1 }, "\(name)")
            }
        }
    }

    /// Where each wing joins his head is a point on the ball, carried round with it: turned
    /// any way, it is where that point of a ball turned so would be.
    @Test func hisWingsGoRoundWithTheBall() {
        let size = 100.0
        let rest = face(.upright, size: CGFloat(size)).wings(center: .zero)
        for wing in rest {
            let x0 = Double(wing.joint.x), y0 = Double(wing.joint.y)
            let r = FaceDrawing.ball * size
            let z0 = max(0, r * r - x0 * x0 - y0 * y0).squareRoot()
            for angle in stride(from: 30.0, through: 330, by: 30) {
                let a = angle * .pi / 180
                let yawed = face(FacePose(yaw: angle), size: CGFloat(size)).wings(center: .zero).first { $0.side == wing.side }!.joint
                #expect(abs(Double(yawed.x) - (x0 * cos(a) + z0 * sin(a))) < 0.5, "yaw \(angle): \(yawed)")
                #expect(abs(Double(yawed.y) - y0) < 0.5, "yaw \(angle): \(yawed)")
                let pitched = face(FacePose(pitch: angle), size: CGFloat(size)).wings(center: .zero).first { $0.side == wing.side }!.joint
                #expect(abs(Double(pitched.x) - x0) < 0.5, "pitch \(angle): \(pitched)")
                #expect(abs(Double(pitched.y) - (y0 * cos(a) - z0 * sin(a))) < 0.5, "pitch \(angle): \(pitched)")
            }
        }
    }

    /// At rest his wings are behind his head; turning, the one that comes round to the front
    /// passes before his face and the other goes behind.
    @Test func aWingComesRoundInFrontAsHeTurns() {
        #expect(face(.resting).wings(center: .zero).allSatisfy { !$0.inFront })
        #expect(face(.upright).wings(center: .zero).allSatisfy { !$0.inFront })
        let turned = face(FacePose(yaw: 42)).wings(center: .zero)
        #expect(turned.first { $0.side < 0 }?.inFront == true)
        #expect(turned.first { $0.side > 0 }?.inFront == false)
        let other = face(FacePose(yaw: -42)).wings(center: .zero)
        #expect(other.first { $0.side > 0 }?.inFront == true)
    }

    /// He stays round whichever way he turns, as the main bot's face always has.
    @Test func heIsABallNotACoin() {
        let square = face(.upright).solid(center: .zero).0
        for angle in stride(from: 0.0, through: 360, by: 30) {
            #expect(face(FacePose(yaw: angle)).solid(center: .zero).0 == square)
            #expect(face(FacePose(pitch: angle)).solid(center: .zero).0 == square)
        }
    }

    /// His wings lift a little as he stands, and flutter as he is pleased, and are otherwise
    /// still.
    @Test func hisWingsMoveOnlyWhenTheyShould() {
        #expect(face(.resting).wingLift == 0)
        #expect(face(.upright).wingLift == FaceDrawing.perk)
        let flutter = (0...24).map { FaceReel.done.pose(at: Double($0) / 60).wing }
        #expect(flutter.contains { $0 > 5 } && flutter.contains { $0 < -5 })
        #expect(abs(FaceReel.done.pose(at: FaceReel.flutter + 0.01).wing) < 0.0001)
        var chance = FaceChance(1)
        for shot in FaceShot.allCases {
            let reel = shot.reel(&chance)
            #expect((0...Int(reel.end * 20)).allSatisfy { reel.pose(at: Double($0) / 20).wing == 0 }, "\(shot)")
        }
    }
}

/// The main bot's face is a ball: turned either way it keeps its outline, and its eyes go
/// round the back of it. The others are flat, and narrow as they turn.
@Suite struct FaceTurnTests {
    private func face(_ shape: AvatarShape, _ pose: FacePose) -> FaceDrawing {
        FaceDrawing(look: AvatarLook(shape: shape, color: .teal), pose: pose, size: 100, scheme: .light)
    }

    @Test func aBallIsRoundWhicheverWayItTurns() {
        let square = face(.blob, .upright)
        for angle in stride(from: 0.0, through: 360, by: 15) {
            for pose in [FacePose(yaw: angle), FacePose(pitch: angle)] {
                let turned = face(.blob, pose)
                #expect(turned.solid(center: .zero).0 == square.solid(center: .zero).0)
                #expect(turned.eyes(center: .zero).count == (angle > 105 && angle < 255 ? 0 : angle < 60 || angle > 300 ? 2 : turned.eyes(center: .zero).count))
            }
        }
        #expect(face(.hex, FacePose(yaw: 60)).solid(center: .zero).0.boundingRect.width < face(.hex, .upright).solid(center: .zero).0.boundingRect.width * 0.8)
    }

    /// The eyes leave by one side and come back by the other.
    @Test func aBallsEyesGoRoundIt() throws {
        let leaving = try #require(face(.blob, FacePose(yaw: 60)).eyes(center: .zero).first)
        let coming = try #require(face(.blob, FacePose(yaw: 300)).eyes(center: .zero).first)
        #expect(leaving.boundingRect.midX > 20 && coming.boundingRect.midX < -20)
        let up = try #require(face(.blob, FacePose(pitch: 60)).eyes(center: .zero).first)
        #expect(up.boundingRect.midY < -20)
    }
}

@Suite struct FaceWorkTests {
    /// Two places showing a bot ask at the same moment, and are told the same.
    @Test func everyPlaceShowingABotIsToldTheSame() {
        let one = FaceWork(of: "garden", began: begun).turned(to: .working, at: begun + 1)
        let other = FaceWork(of: "garden", began: begun).turned(to: .working, at: begun + 1)
        #expect(one == other)
        for tenth in 0..<1500 {
            let date = begun + Double(tenth) / 10
            #expect(one.pose(at: date) == other.pose(at: date))
        }
        let another = FaceWork(of: "trips", began: begun).turned(to: .working, at: begun + 1)
        #expect((0..<1500).contains { one.pose(at: begun + Double($0) / 10) != another.pose(at: begun + Double($0) / 10) })
    }

    @Test func itArrivesWaitsAsDotsAndGetsToWork() {
        let sent = FaceWork(of: "garden", began: begun)
        #expect(near(sent.pose(at: begun), .resting))
        #expect(sent.pose(at: begun + 0.5).eyes == .round)
        #expect(sent.pose(at: begun + 1.5).dots == 1)
        #expect(sent.pose(at: begun + 60).dots == 1)
        let working = sent.turned(to: .working, at: begun + 2)
        #expect(working.pose(at: begun + 2.5).dots == 0)
        #expect(working.seed == sent.seed && working.began == sent.began)
        // Asked to wait again, it does not arrive again.
        #expect(working.turned(to: .waiting, at: begun + 5).pose(at: begun + 5.5).dots == 1)
        // Got to work at once, it has still arrived first.
        #expect(sent.turned(to: .working, at: begun + 0.1).pose(at: begun + 0.6).eyes == .round)
    }

    /// The round eyes it arrives with go straight into the dots, or turn to bars over a few
    /// frames where it has work to get on with: never at once.
    @Test func itsEyesDoNotSnapAsItLeavesOffArriving() {
        let sent = FaceWork(of: "garden", began: begun)
        for tick in 0..<120 {
            let pose = sent.pose(at: begun + 0.2 + Double(tick) / 60)
            #expect(pose.eyes == .round, "\(tick)")
        }
        for at in [0.1, 0.8, 0.95] {
            let working = sent.turned(to: .working, at: begun + at)
            // Got to work before it was dots, it never begins to be.
            if at < 0.9 { #expect((0..<90).allSatisfy { working.pose(at: begun + at + Double($0) / 60).dots == 0 }, "\(at)") }
            var before = working.pose(at: begun + 0.2).eyes
            for tick in 1..<66 {
                let now = working.pose(at: begun + 0.2 + Double(tick) / 60).eyes
                #expect(abs(now.leftWidth - before.leftWidth) < 0.02 && abs(now.leftHeight - before.leftHeight) < 0.04, "\(at), \(tick)")
                before = now
            }
        }
    }

    @Test func oneStageGoesSmoothlyIntoTheNext() {
        var work = FaceWork(of: "garden", began: begun)
        let turns: [(FaceWork.Stage, Double)] = [(.working, 3), (.writing, 21.3), (.working, 40.1), (.stopping, 47), (.settling, 48)]
        for (stage, at) in turns {
            let before = work.pose(at: begun + at)
            work = work.turned(to: stage, at: begun + at)
            #expect(near(before, work.pose(at: begun + at), within: 0.02), "\(stage)")
        }
    }

    @Test func itEndsAtRestAndSaysWhen() throws {
        let work = FaceWork(of: "garden", began: begun).turned(to: .working, at: begun + 2).turned(to: .writing, at: begun + 8)
        #expect(work.ends == nil && work.isAtWork)
        for stage in [FaceWork.Stage.done, .settling] {
            let over = work.turned(to: stage, at: begun + 20)
            let ends = try #require(over.ends)
            #expect(!over.isAtWork)
            #expect(ends > begun + 20 && ends < begun + 32)
            #expect(over.pose(at: ends) == .resting)
            #expect(over.nextMove(at: ends + 0.01) == nil, "at rest nothing is drawn again")
        }
    }

    @Test func aFaceAtWorkAlwaysHasSomethingToDo() {
        for stage in [FaceWork.Stage.working, .writing, .stopping] {
            let work = FaceWork(of: "garden", began: begun).turned(to: stage, at: begun + 2)
            var date = begun + 3, drawn = 0
            while date < begun + 203 {
                guard let next = work.nextMove(at: date) else { Issue.record("\(stage) stopped at \(date)"); return }
                #expect(next.timeIntervalSince(date) < 12, "\(stage)")
                date = max(next, date + 1.0 / 60)
                drawn += 1
            }
            #expect(drawn < 200 * 60 * 9 / 10, "\(stage) is drawn while it holds still")
        }
    }

    @Test func nothingMovesUnderReduceMotion() {
        let work = FaceWork(of: "garden", began: begun)
        for stage in [FaceWork.Stage.waiting, .working, .writing, .stopping, .done, .settling, .asking] {
            let now = work.turned(to: stage, at: begun + 2)
            #expect(BotAvatar.playing(now, reduceMotion: true) == nil, "\(stage)")
            #expect((BotAvatar.playing(now, reduceMotion: false) == nil) == (stage == .asking), "\(stage)")
        }
        #expect(BotAvatar.playing(nil, reduceMotion: false) == nil)
    }
}
