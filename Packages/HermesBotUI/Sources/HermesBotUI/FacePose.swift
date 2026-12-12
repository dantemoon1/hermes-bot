import SwiftUI

/// How a face stands at one moment, as fractions of its size from its middle. Everything a
/// working face does is this and nothing else, so any two moments can be blended.
struct FacePose: Equatable {
    /// How far into its resting lean: 1 at rest, with the eyes up and to one side; 0 upright.
    var lean = 0.0
    /// Turned in the plane, in degrees, clockwise.
    var roll = 0.0
    /// Turned about the upright axis and about the level one, in degrees.
    var yaw = 0.0
    var pitch = 0.0
    var x = 0.0
    var y = 0.0
    var scale = 1.0
    /// Stretched tall (above 1) or squashed wide (below), keeping about the same area.
    var stretch = 1.0
    var eyes = Eyes()
    /// How far the face has shrunk into the middle of three dots.
    var dots = 0.0
    /// Which of the dots is the large one, going round: 0 to 3.
    var wave = 1.0
    /// Hermie's wings lifted beyond how they stand, in degrees: a flutter.
    var wing = 0.0

    /// Two eyes: each a rounded bar, or bent into an arch as `arch` goes to 1, when `width` is
    /// the arch's and `height` how thick it is drawn.
    struct Eyes: Equatable {
        var leftWidth = Double(EyeMetrics.width)
        var leftHeight = Double(EyeMetrics.height)
        var rightWidth = Double(EyeMetrics.width)
        var rightHeight = Double(EyeMetrics.height)
        var gap = Double(EyeMetrics.width + EyeMetrics.spacing)
        /// Where the pair looks, as parts of how far the shape lets its eyes travel.
        var x = 0.0
        var y = 0.0
        var arch = 0.0

        static func both(_ width: Double, _ height: Double, gap: Double, x: Double = 0, y: Double = 0, arch: Double = 0) -> Eyes {
            Eyes(leftWidth: width, leftHeight: height, rightWidth: width, rightHeight: height, gap: gap, x: x, y: y, arch: arch)
        }

        static func mix(_ a: Eyes, _ b: Eyes, _ t: Double) -> Eyes {
            func m(_ key: KeyPath<Eyes, Double>) -> Double { a[keyPath: key] + (b[keyPath: key] - a[keyPath: key]) * t }
            return Eyes(
                leftWidth: m(\.leftWidth), leftHeight: m(\.leftHeight), rightWidth: m(\.rightWidth), rightHeight: m(\.rightHeight),
                gap: m(\.gap), x: m(\.x), y: m(\.y), arch: m(\.arch))
        }

        /// The eyes part of the way through a blink: squashed to lines, a little wider.
        func shut(_ amount: Double) -> Eyes {
            guard amount > 0 else { return self }
            var eyes = self
            eyes.leftHeight += (0.05 - leftHeight) * amount
            eyes.rightHeight += (0.05 - rightHeight) * amount
            eyes.leftWidth *= 1 + 0.25 * amount
            eyes.rightWidth *= 1 + 0.25 * amount
            return eyes
        }
    }

    static let upright = FacePose()
    static let resting = FacePose(lean: 1)

    /// The same pose with its turns counted from the nearest whole one, so that what comes
    /// after a spin does not unwind it.
    var unwound: FacePose {
        var pose = self
        pose.yaw = yaw - 360 * (yaw / 360).rounded()
        pose.pitch = pitch - 360 * (pitch / 360).rounded()
        return pose
    }

    static func mix(_ a: FacePose, _ b: FacePose, _ t: Double) -> FacePose {
        func m(_ key: KeyPath<FacePose, Double>) -> Double { a[keyPath: key] + (b[keyPath: key] - a[keyPath: key]) * t }
        return FacePose(
            lean: m(\.lean), roll: m(\.roll), yaw: m(\.yaw), pitch: m(\.pitch), x: m(\.x), y: m(\.y), scale: m(\.scale), stretch: m(\.stretch),
            eyes: .mix(a.eyes, b.eyes, t), dots: m(\.dots), wave: t < 0.5 ? a.wave : b.wave, wing: m(\.wing))
    }
}

/// Draws a face in a pose, about the middle of `rect`, `size` across: its body in enamel,
/// a hard band of shade along its bottom and a comma of light at its top left, its eyes,
/// and Hermie's wings.
struct FaceDrawing {
    let look: AvatarLook
    let pose: FacePose
    let size: CGFloat
    let fill: Color
    let eyeColor: Color
    let shade: Color
    let wingColor: Color
    let highlightOpacity: Double

    init(look: AvatarLook, pose: FacePose, size: CGFloat, scheme: ColorScheme) {
        (self.look, self.pose, self.size) = (look, pose, size)
        fill = look.color.fill(scheme)
        eyeColor = look.eyes(scheme)
        shade = look.color.crescentFill(scheme)
        wingColor = look.color.wingFill(scheme)
        highlightOpacity = look.color.highlightOpacity(scheme)
    }

    /// How thick the face is when it turns edge-on, like a bar of soap rather than a sheet
    /// of paper, as a part of its size.
    static let thickness = 0.19
    /// How far round a ball's middle its eyes go, as a part of the face's size: a little
    /// within its side, so that they never seem to bite a piece out of it.
    static let ball = 0.37
    /// How far Hermie's wings lift as he stands up, in degrees.
    static let perk = 3.0
    /// How far into the dots the shading and the wings have gone.
    static let tucked = 0.45

    func draw(in context: GraphicsContext, center: CGPoint) {
        if pose.dots > 0.999 {
            dots(in: context, center: center, showing: 1)
            return
        }
        guard pose.dots > 0.001 else {
            body(in: context, center: center)
            return
        }
        // On its way into the dots: the outer two come out from behind it.
        dots(in: context, center: center, showing: pose.dots)
        body(in: context, center: center)
    }

    /// The face without its eyes, for a face at rest that draws its eyes on their own.
    func drawBody(in context: GraphicsContext, center: CGPoint) {
        body(in: context, center: center, withEyes: false)
    }

    private func body(in context: GraphicsContext, center: CGPoint, withEyes: Bool = true) {
        let wings = look.shape.hasWings ? self.wings(center: center) : []
        for wing in wings where !wing.inFront { draw(wing, in: context) }

        let (solid, edge) = solid(center: center)
        let face: Path
        if isFlatTurning {
            // Edge-on it shows its sides, in shade, with its face in front of them.
            face = frontFace(center: center)
            context.fill(solid, with: .color(shade))
            context.stroke(solid, with: .color(shade), style: StrokeStyle(lineWidth: edge, lineJoin: .round))
            context.fill(face, with: .color(fill))
            context.stroke(face, with: .color(fill), style: StrokeStyle(lineWidth: edge, lineJoin: .round))
        } else {
            face = solid
            context.fill(solid, with: .color(fill))
            context.stroke(solid, with: .color(fill), style: StrokeStyle(lineWidth: edge, lineJoin: .round))
        }
        shading(in: context, face: face, edge: edge, center: center)

        if withEyes, shrunk < 0.75 {
            var onFace = context
            // Going round the edge, the eyes go no further than the edge.
            if isTurning {
                // On a ball, round to its back and no further than its outline.
                if look.shape.isBall { onFace.clip(to: ball(center)) }
                onFace.clip(to: face)
            }
            for eye in eyes(center: center) { onFace.fill(eye, with: .color(eyeColor)) }
        }

        for wing in wings where wing.inFront { draw(wing, in: context) }
    }

    /// The band of shade and the comma of light, cut to the face. They hold still on a ball
    /// as it turns, as light on a ball would, and go round with a flat face.
    private func shading(in context: GraphicsContext, face: Path, edge: Double, center: CGPoint) {
        let tucking = max(0, 1 - shrunk / Self.tucked)
        guard tucking > 0 else { return }
        let s = Double(size)
        let rect = CGRect(x: -s * 0.465, y: -s * 0.465, width: s * 0.93, height: s * 0.93)
        let place = CGAffineTransform(rotationAngle: look.shape.lean * pose.lean * .pi / 180)
            .concatenating(isFlatTurning ? turned.concatenating(CGAffineTransform(translationX: front.dx, y: front.dy)) : .identity)
            .concatenating(frame(center))
        var shaded = context
        shaded.opacity = tucking
        shaded.clipToLayer { mask in
            mask.fill(face, with: .color(.black))
            mask.stroke(face, with: .color(.black), style: StrokeStyle(lineWidth: edge, lineJoin: .round))
        }
        shaded.fill(AvatarSilhouette.fit(FaceParts.crescent(for: look.shape), in: rect).applying(place), with: .color(shade))
        guard size >= EyeMetrics.small else { return }
        // A flat face turned aside catches no light.
        let turn = isFlatTurning ? max(abs(sin(yaw)), abs(sin(pitch))) : 0
        let light = min(1, max(0, (0.35 - turn) / 0.15))
        guard light > 0 else { return }
        shaded.stroke(
            AvatarSilhouette.fit(FaceParts.highlight(for: look.shape), in: rect).applying(place),
            with: .color(.white.opacity(highlightOpacity * light)),
            style: StrokeStyle(lineWidth: FaceParts.highlightWidth * s * pose.scale, lineCap: .round))
    }

    private var shrunk: Double { min(max(pose.dots, 0), 1) }
    /// Shrinking into a dot it also turns a little aside, as if rolling itself up.
    private var yaw: Double { (pose.yaw + 55 * sin(.pi * shrunk)) * .pi / 180 }
    private var pitch: Double { pose.pitch * .pi / 180 }
    var isTurning: Bool { abs(sin(yaw)) > 0.03 || abs(sin(pitch)) > 0.03 }
    /// Turned, and flat: showing its sides.
    private var isFlatTurning: Bool { isTurning && !look.shape.isBall }

    /// Where the face is drawn: moved, turned in the plane, squashed.
    private func frame(_ center: CGPoint) -> CGAffineTransform {
        CGAffineTransform(translationX: center.x + pose.x * size, y: center.y + pose.y * size)
            .rotated(by: pose.roll * .pi / 180)
            .scaledBy(x: pose.scale * (2 - pose.stretch), y: pose.scale * pose.stretch)
    }

    /// Out of the lean it rests in, as far as it is upright.
    private var unlean: CGAffineTransform { CGAffineTransform(rotationAngle: -look.shape.lean * (1 - pose.lean) * .pi / 180) }
    /// A flat face narrowed by its turn.
    private var turned: CGAffineTransform { isFlatTurning ? CGAffineTransform(scaleX: cos(yaw), y: cos(pitch)) : .identity }

    private var outline: Path {
        let inset = Double(size) * 0.93 * (1 - shrunk)
        return AvatarSilhouette(look.shape).path(in: CGRect(x: -inset / 2, y: -inset / 2, width: inset, height: inset))
    }

    /// How far its sides reach, edge-on, either way from its middle.
    private var side: CGVector {
        let depth = isFlatTurning ? Self.thickness / 2 * Double(size) * (1 - shrunk) : 0
        return CGVector(dx: sin(yaw) * depth, dy: -sin(pitch) * depth)
    }

    /// Where the face it shows is: the side it is turned towards. There is a face on both.
    private var front: CGVector {
        CGVector(dx: side.dx * (cos(yaw) < 0 ? -1 : 1), dy: side.dy * (cos(pitch) < 0 ? -1 : 1))
    }

    /// The face it shows, on the front of its sides.
    private func frontFace(center: CGPoint) -> Path {
        outline.applying(unlean.concatenating(turned).concatenating(CGAffineTransform(translationX: front.dx, y: front.dy)).concatenating(frame(center)))
    }

    /// All of the face but its eyes, and how wide a line goes round it to soften its corners.
    func solid(center: CGPoint) -> (Path, edge: Double) {
        let s = Double(size), p = shrunk
        // The outline shrinks to nothing as its rounded edge grows to the dot's own size, so
        // any shape goes smoothly into a circle.
        let edge = 0.07 * s * (1 - p) + 2 * dotRadius(1) * p
        let outline = outline, frame = frame(center), base = unlean.concatenating(turned)

        // Edge-on the face has sides: its outline carried from its back to its front.
        let side = side
        let reach = abs(side.dx) + abs(side.dy)
        // Near enough together that the line round each covers the gap to the next.
        let layers = reach == 0 ? 1 : max(3, Int((reach * 2 / max(edge * 0.4, 1)).rounded(.up)) + 1)
        var solid = Path()
        for layer in 0..<layers {
            let at = layers == 1 ? 0 : Double(layer) / Double(layers - 1) * 2 - 1
            solid.addPath(outline.applying(base.concatenating(CGAffineTransform(translationX: side.dx * at, y: side.dy * at)).concatenating(frame)))
        }
        return (solid, edge * pose.scale)
    }

    // MARK: Wings

    /// One of Hermie's wings as it is to be drawn, and whether it is in front of his head.
    struct Wing {
        let side: Double
        let shape: Path
        let rib: Path?
        /// How much of the rib shows: it fades as the wing tucks in.
        let ribShows: Double
        /// Where it joins his head, as drawn.
        let joint: CGPoint
        let inFront: Bool
    }

    private func draw(_ wing: Wing, in context: GraphicsContext) {
        context.fill(wing.shape, with: .color(wingColor))
        if let rib = wing.rib {
            // Kept to the wing, so its tip never shows past the feathers, nor as a line where
            // the wing has turned edge-on.
            var onWing = context
            onWing.clip(to: wing.shape)
            onWing.stroke(rib, with: .color(.white.opacity(0.45 * wing.ribShows)), style: StrokeStyle(lineWidth: FaceParts.ribWidth * Double(size) * pose.scale, lineCap: .round))
        }
    }

    /// How far each wing is lifted about where it joins the head, in degrees: a little as he
    /// stands up, and more as he flutters them.
    var wingLift: Double { Self.perk * (1 - pose.lean) + pose.wing }

    /// Hermie's two wings. They are fixed to his head, which is a ball: as it turns they go
    /// round with it, each foreshortened by where it then is, and one that comes round to
    /// the front passes before his face. Going into the dots they tuck into the middle.
    static let wingScale = 1.1

    func wings(center: CGPoint) -> [Wing] {
        let s = Double(size)
        let tuck = max(0, 1 - shrunk / Self.tucked)
        guard tuck > 0 else { return [] }
        // The body is drawn with a soft line round it, 0.07 of its size, that makes it about a
        // tenth larger than its outline; the wings are as much larger, so they keep to it as drawn.
        let half = s * 0.465 * Self.wingScale
        let rect = CGRect(x: -half, y: -half, width: half * 2, height: half * 2)
        let tilt = AvatarSilhouette.tilt(of: look.shape)
        let place = CGAffineTransform(scaleX: half, y: half)
            .concatenating(CGAffineTransform(rotationAngle: tilt * .pi / 180))
            .concatenating(unlean)
        let frame = frame(center)
        return [-1.0, 1.0].map { side in
            let pivot = FaceParts.pivot(side).applying(place)
            // Lifted about where it joins, then tucked towards the middle.
            let lift = CGAffineTransform(translationX: -pivot.x, y: -pivot.y)
                .concatenating(CGAffineTransform(rotationAngle: -side * wingLift * .pi / 180))
                .concatenating(CGAffineTransform(translationX: pivot.x, y: pivot.y))
                .concatenating(CGAffineTransform(scaleX: tuck, y: tuck))
            // Every turn, even one right round to upside down, where nothing seems turned.
            let (round, inFront) = pose.yaw == 0 && pose.pitch == 0 && shrunk == 0
                ? (.identity, false) : roundTheBall(side: side, joint: pivot.applying(CGAffineTransform(scaleX: tuck, y: tuck)))
            let whole = lift.concatenating(round).concatenating(frame)
            let shape = AvatarSilhouette.fit(FaceParts.wing(side), in: rect, tilt: tilt).applying(unlean).applying(whole)
            let rib = size >= EyeMetrics.small
                ? AvatarSilhouette.fit(FaceParts.rib(side), in: rect, tilt: tilt).applying(unlean).applying(whole) : nil
            return Wing(side: side, shape: shape, rib: rib, ribShows: tuck, joint: pivot.applying(whole), inFront: inFront)
        }
    }

    /// Where a wing goes as the ball it is fixed to turns. It is joined to the ball's surface
    /// where it meets the head, and stands out from it sideways and a little forward, upright:
    /// so it is carried round as the head yaws and pitches, narrowing as it comes edge-on.
    /// Returns the turn as it shows flat, and whether the wing has come round to pass in
    /// front of the face, where it was tucked behind the head's edge at rest.
    private func roundTheBall(side: Double, joint: CGPoint) -> (CGAffineTransform, Bool) {
        let s = Double(size)
        let r = radius * s
        let z = max(0, r * r - joint.x * joint.x - joint.y * joint.y).squareRoot()
        func turn(_ x: Double, _ y: Double, _ z: Double) -> (x: Double, y: Double, z: Double) {
            let x1 = x * cos(yaw) + z * sin(yaw), z1 = z * cos(yaw) - x * sin(yaw)
            return (x1, y * cos(pitch) - z1 * sin(pitch), z1 * cos(pitch) + y * sin(pitch))
        }
        // Out from the head (sideways, and a little towards whoever looks at it at rest).
        let out = (x: 1.0, y: 0.0, z: 0.5 * side)
        let at = turn(joint.x, joint.y, z), across = turn(out.x, out.y, out.z), up = turn(0, 1, 0)
        let flat = CGAffineTransform(
            a: across.x, b: across.y, c: up.x, d: up.y,
            tx: at.x - across.x * joint.x - up.x * joint.y, ty: at.y - across.y * joint.x - up.y * joint.y)
        // Its middle, a little out and up from the joint: in front once it is well nearer
        // than it was at rest.
        let middle = (x: 0.07 * s * side, y: -0.088 * s)
        let restDepth = z + middle.x * out.z
        let depth = turn(joint.x + middle.x, joint.y + middle.y, z + middle.x * out.z).z
        return (flat, depth > restDepth + 0.08 * s)
    }

    /// Where the middle of the eyes is on a face seen square: up and to one side at rest, in
    /// the middle when upright, and from there wherever they look.
    private var gaze: CGPoint {
        let eyes = pose.eyes, shape = look.shape, reach = Double(shape.eyeReach)
        return CGPoint(
            x: Double(shape.eyeAnchor.width) * pose.lean + eyes.x * reach,
            y: Double(shape.eyeAnchor.height) * pose.lean + 0.02 * (1 - pose.lean) + eyes.y * reach)
    }

    /// The eyes as drawn at this size: a little wider on a small face.
    private var shownEyes: FacePose.Eyes {
        guard size < EyeMetrics.small else { return pose.eyes }
        var eyes = pose.eyes
        let wider = Double(EyeMetrics.smallScale(width: true)), taller = Double(EyeMetrics.smallScale(width: false))
        eyes.leftWidth *= wider
        eyes.rightWidth *= wider
        eyes.leftHeight *= taller
        eyes.rightHeight *= taller
        eyes.gap *= Double(EyeMetrics.smallGap) / Double(EyeMetrics.width + EyeMetrics.spacing)
        return eyes
    }

    /// One eye of the pair, where it is and how it lies on a face seen square.
    private func eye(_ side: Double) -> Path {
        let s = Double(size), eyes = shownEyes
        return Self.eye(
            width: (side < 0 ? eyes.leftWidth : eyes.rightWidth) * s, height: (side < 0 ? eyes.leftHeight : eyes.rightHeight) * s,
            arch: eyes.arch, rise: 0.1 * s)
    }

    /// The two eyes; none while the face is edge-on.
    func eyes(center: CGPoint) -> [Path] {
        if look.shape.isBall { return ballEyes(center: center) }
        let s = Double(size)
        // There is a face on both sides, so a turn past the edge brings the eyes back round
        // from the other.
        func wrapped(_ angle: Double) -> Double { angle - .pi * (angle / .pi).rounded() }
        let turn = wrapped(yaw), tip = wrapped(pitch)
        let across = cos(turn), down = cos(tip), shown = max(0, 1 - shrunk / 0.75)
        guard across > 0.03, down > 0.03, shown > 0 else { return [] }

        // Turned, they slide to the edge and narrow with it.
        let slide = 0.29
        let at = CGPoint(x: (gaze.x * across + sin(turn) * slide) * s, y: (gaze.y * down - sin(tip) * slide) * s)
        let place = CGAffineTransform(rotationAngle: EyeMetrics.tilt * pose.lean * .pi / 180)
            .concatenating(CGAffineTransform(scaleX: across * shown, y: down * shown))
            .concatenating(CGAffineTransform(translationX: at.x, y: at.y))
            .concatenating(frame(center))
        return [-1.0, 1.0].map { side in
            eye(side).applying(CGAffineTransform(translationX: side * shownEyes.gap / 2 * s, y: 0)).applying(place)
        }
    }

    /// The same as it shrinks into a dot.
    private var radius: Double { Self.ball * (1 - shrunk) + dotRadius(1) / Double(size) * shrunk }

    func ball(_ center: CGPoint) -> Path {
        let r = radius * Double(size)
        return Path(ellipseIn: CGRect(x: -r, y: -r, width: r * 2, height: r * 2)).applying(frame(center))
    }

    /// A ball's eyes, carried round it as it turns: out of sight while they are on its far
    /// side, as there is nothing on its back.
    private func ballEyes(center: CGPoint) -> [Path] {
        let s = Double(size), r = Self.ball, tilt = EyeMetrics.tilt * pose.lean * .pi / 180
        let shown = max(0, 1 - shrunk / 0.75)
        guard shown > 0 else { return [] }
        return [-1.0, 1.0].compactMap { side in
            let out = side * shownEyes.gap / 2
            let x = gaze.x + out * cos(tilt), y = gaze.y + out * sin(tilt)
            let z = max(0.0001, r * r - x * x - y * y).squareRoot()
            let turnedX = x * cos(yaw) + z * sin(yaw), turnedZ = z * cos(yaw) - x * sin(yaw)
            let turnedY = y * cos(pitch) - turnedZ * sin(pitch)
            guard turnedZ * cos(pitch) + y * sin(pitch) > 0.02 else { return nil }
            // It narrows to nothing as it nears the side, from how it looks seen square.
            let across = max(0, turnedZ / z), down = max(0, cos(pitch) + y / z * cos(yaw) * sin(pitch))
            return eye(side).applying(
                CGAffineTransform(rotationAngle: tilt)
                    .concatenating(CGAffineTransform(scaleX: across * shown, y: down * shown))
                    .concatenating(CGAffineTransform(translationX: turnedX * s * radius / r, y: turnedY * s * radius / r))
                    .concatenating(frame(center)))
        }
    }

    /// One eye about the origin: a bar with round ends, or an arch.
    static func eye(width: Double, height: Double, arch: Double, rise: Double) -> Path {
        guard arch > 0.02, width > height else {
            let round = min(width, height) / 2
            return Path(roundedRect: CGRect(x: -width / 2, y: -height / 2, width: width, height: height), cornerRadius: round)
        }
        let half = (width - height) / 2
        var line = Path()
        for step in 0...14 {
            let along = Double(step) / 14 * 2 - 1
            let point = CGPoint(x: half * along, y: -rise * arch * ((1 - along * along).squareRoot() - 0.5))
            if step == 0 { line.move(to: point) } else { line.addLine(to: point) }
        }
        return line.strokedPath(StrokeStyle(lineWidth: height, lineCap: .round, lineJoin: .round))
    }

    /// How big a dot is, from the smallest (0) to the large one (1).
    private func dotRadius(_ near: Double) -> Double { (0.115 + 0.035 * near) * Double(size) }

    /// Three dots, one of them larger, brighter and a little higher, that one going along and
    /// round again. Less than all the way, only the outer two, not yet out to their places.
    private func dots(in context: GraphicsContext, center: CGPoint, showing: Double) {
        let s = Double(size)
        for index in 0..<3 where showing > 0.999 || index != 1 {
            let apart = min(abs(pose.wave - Double(index)), 3 - abs(pose.wave - Double(index)))
            let near = max(0, 1 - apart)
            let radius = dotRadius(near)
            let at = CGPoint(x: center.x + Double(index - 1) * 0.39 * s * showing, y: center.y - 0.03 * near * s)
            let dot = Path(ellipseIn: CGRect(x: at.x - radius, y: at.y - radius, width: radius * 2, height: radius * 2))
            context.fill(dot, with: .color(fill.opacity((0.45 + 0.55 * near) * showing)))
        }
    }
}
