import SwiftUI

/// A bot's face. It rests leaning to one side. While the pointer is inside an enclosing
/// `avatarsFollowPointer()` area it swings upright and its eyes follow the pointer, like a
/// head turning to look. While its bot is at work it stands upright and keeps itself busy,
/// whatever the pointer does (`FaceWork`).
public struct BotAvatar: View {
    private let look: AvatarLook
    private let size: CGFloat
    private let work: FaceWork?
    /// At work at something there is no more to say about.
    private let isBusy: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.avatarIsWatched) private var isWatched
    /// For a face that is only told it is busy: its work, from when it was first seen to be.
    @State private var ownWork: FaceWork?

    /// `work` is what the bot is up to; nil is at rest.
    public init(_ look: AvatarLook, size: CGFloat, work: FaceWork? = nil) {
        (self.look, self.size, self.work, isBusy) = (look, size, work, false)
    }

    /// A face that stands for something going on, where it is not one bot's answer.
    public init(_ look: AvatarLook, size: CGFloat, isWorking: Bool) {
        (self.look, self.size, work, isBusy) = (look, size, nil, isWorking)
    }

    public var body: some View {
        let playing = Self.playing(isBusy ? ownWork : work, reduceMotion: reduceMotion)
        let isWaiting = !isBusy && work?.stage == .asking && !reduceMotion
        // Out of sight it stands as the working face will leave off, for when it takes over.
        let isUpright = playing.map(\.isAtWork) ?? ((isWatched && !reduceMotion) || isWaiting)
        ZStack {
            // A waiting face blinks only where a working one would move.
            FaceAttention { mayMove in
                RestingFace(look: look, size: size, isUpright: isUpright, blinks: isWaiting && mayMove)
            }
            .opacity(playing == nil ? 1 : 0)
            .animation(nil, value: playing == nil)
            // Each begins and ends as the other stands, so one takes the other's place at
            // once. One cut short fades from over the face at rest, which is already whole:
            // two half-seen at once would let what is behind them through.
            if let playing {
                WorkingFace(look: look, size: size, work: playing)
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: playing == nil)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .onChange(of: isBusy, initial: true) { ownWork = isBusy ? FaceWork(of: "busy", stage: .working, hasDots: false) : nil }
    }

    /// The moves a face makes by itself. None with Reduce Motion; and none for a bot waiting
    /// on the person, which is awake and looks at the pointer.
    nonisolated static func playing(_ work: FaceWork?, reduceMotion: Bool) -> FaceWork? {
        reduceMotion || work?.stage == .asking ? nil : work
    }
}

/// A face at work, drawn from what the work says of each moment. It draws only while it is
/// moving and can be seen: between moves, in a window behind others, scrolled out of sight
/// or in Low Power Mode nothing is done at all.
private struct WorkingFace: View {
    let look: AvatarLook
    let size: CGFloat
    let work: FaceWork

    @Environment(\.colorScheme) private var scheme
    @State private var isInSight = true

    /// How much wider than the face the drawing is, for what tilts and hops past its edges.
    private static let room: CGFloat = 1.5

    var body: some View {
        FaceAttention { mayMove in
            if mayMove, isInSight {
                TimelineView(FaceSchedule(work: work)) { timeline in
                    face(work.pose(at: timeline.date))
                }
            } else {
                face(work.isAtWork ? .upright : .resting)
            }
        }
        .frame(width: size * Self.room, height: size * Self.room)
        .onScrollVisibilityChange(threshold: 0.01) { isInSight = $0 }
        .padding(size * (1 - Self.room) / 2)
        .allowsHitTesting(false)
    }

    private func face(_ pose: FacePose) -> some View {
        Canvas { context, space in
            FaceDrawing(look: look, pose: pose, size: size, scheme: scheme)
                .draw(in: context, center: CGPoint(x: space.width / 2, y: space.height / 2))
        }
    }
}

/// When a working face is drawn: every sixtieth of a second while it moves, and not at all
/// while it holds still.
private struct FaceSchedule: TimelineSchedule {
    let work: FaceWork

    private static let beat = 1.0 / 60

    /// All faces are drawn on the same beat, so that several moving at once are drawn together.
    private static func onBeat(_ date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / beat - 0.01).rounded(.up) * beat)
    }

    func entries(from start: Date, mode: TimelineScheduleMode) -> AnyIterator<Date> {
        var next: Date? = start
        return AnyIterator {
            guard let date = next else { return nil }
            // Once more when a move has just ended, so it is seen to end.
            next = mode == .lowFrequency ? nil
                : work.nextMove(at: date).map { Self.onBeat(max($0, date + Self.beat / 2)) }
            return date
        }
    }
}

/// Whether anything that moves by itself should: the window is in front, and the machine is
/// not saving its power.
struct FaceAttention<Content: View>: View {
    @ViewBuilder let content: (Bool) -> Content
    #if os(macOS)
    @Environment(\.appearsActive) private var isActive
    #else
    @Environment(\.scenePhase) private var phase
    private var isActive: Bool { phase == .active }
    #endif

    var body: some View { content((isActive || PowerSaving.ignored) && (!PowerSaving.shared.isOn || PowerSaving.ignored)) }
}

/// Low Power Mode, as it comes and goes.
@MainActor @Observable
final class PowerSaving {
    static let shared = PowerSaving()
    /// For recording a window that is not in front, in development; never in a phone's
    /// release build.
    #if DEBUG || os(macOS)
    static let ignored = ProcessInfo.processInfo.environment["HERMES_BOT_FACE"] != nil
    #else
    static let ignored = false
    #endif
    private(set) var isOn = ProcessInfo.processInfo.isLowPowerModeEnabled

    private init() {
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PowerSaving.shared.isOn = ProcessInfo.processInfo.isLowPowerModeEnabled }
        }
    }
}

/// A face at rest: leaning, or upright and looking at the pointer.
private struct RestingFace: View {
    let look: AvatarLook
    let size: CGFloat
    let isUpright: Bool
    let blinks: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            // Out of its lean and back into it, Hermie's wings lifting as he stands.
            RestingBody(look: look, size: size, upright: isUpright ? 1 : 0)
            // The eyes are their own view so that pointer movement redraws only them.
            AvatarEyes(look: look, size: size, isUpright: isUpright, blinks: blinks)
                .padding(size * 0.035)
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.22), value: isUpright)
    }
}

/// The body of a face at rest, with its shading and wings: drawn once, and again only while
/// it swings upright or back.
private struct RestingBody: View, @preconcurrency Animatable {
    let look: AvatarLook
    let size: CGFloat
    /// How far upright: 0 leaning, 1 upright.
    var upright: Double

    @Environment(\.colorScheme) private var scheme

    var animatableData: Double {
        get { upright }
        set { upright = newValue }
    }

    /// How much wider than the face the drawing is, for wings and edges past its frame.
    private static let room: CGFloat = 1.3

    var body: some View {
        Canvas { context, space in
            FaceDrawing(look: look, pose: FacePose(lean: 1 - upright), size: size, scheme: scheme)
                .drawBody(in: context, center: CGPoint(x: space.width / 2, y: space.height / 2))
        }
        .frame(width: size * Self.room, height: size * Self.room)
        .frame(width: size, height: size)
        .allowsHitTesting(false)
    }
}

private struct AvatarEyes: View {
    let look: AvatarLook
    let size: CGFloat
    /// The face has swung upright, to look at the pointer or because it is waiting.
    let isUpright: Bool
    let blinks: Bool

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.avatarPointer) private var pointer
    @State private var isShut = false
    @State private var center: CGPoint = .zero

    var body: some View {
        HStack(spacing: size * ((isSmall ? EyeMetrics.smallGap : EyeMetrics.width + EyeMetrics.spacing) - width)) {
            eye
            eye
        }
        .rotationEffect(.degrees(isUpright ? 0 : EyeMetrics.tilt))
        .offset(offset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGPoint.self) { proxy in
            let frame = proxy.frame(in: .named(AvatarPointerSpace.name))
            return CGPoint(x: frame.midX, y: frame.midY)
        } action: { center = $0 }
        // The same spring as the body's swing, so face and eyes turn as one.
        .animation(reduceMotion ? nil : .spring(duration: 0.32, bounce: 0.22), value: offset)
        .task(id: blinks) { await blinkNowAndThen() }
    }

    private var isSmall: Bool { size < EyeMetrics.small }
    private var width: CGFloat { EyeMetrics.width * (isSmall ? EyeMetrics.smallScale(width: true) : 1) }
    private var height: CGFloat { EyeMetrics.height * (isSmall ? EyeMetrics.smallScale(width: false) : 1) }

    private var eye: some View {
        Capsule()
            .fill(look.eyes(scheme))
            .frame(width: size * width, height: size * height * (isShut ? 0.22 : 1))
            .frame(height: size * height)
    }

    /// Where the eyes sit, from the avatar's centre.
    private var offset: CGSize {
        // Upright, the eyes sit in the middle of the face; leaning, up and to one side.
        let rest = isUpright ? CGSize(width: 0, height: 0.02) : look.shape.eyeAnchor
        var x = rest.width, y = rest.height
        let reach = look.shape.eyeReach
        if let pointer, !reduceMotion {
            let dx = pointer.x - center.x, dy = pointer.y - center.y
            let distance = hypot(dx, dy)
            if distance > 0.5 {
                // Nothing when the pointer is on the face itself, the full look a little
                // way off, so the eyes never jump as the pointer crosses the avatar.
                let follow = min(1, distance / (size * 1.2))
                x += (dx / distance * reach - x) * follow
                y += (dy / distance * reach - y) * follow
            }
        }
        return CGSize(width: x * size, height: y * size)
    }

    private func blinkNowAndThen() async {
        guard blinks, !reduceMotion else {
            isShut = false
            return
        }
        do {
            while true {
                try await Task.sleep(for: .milliseconds(Int.random(in: 3000...8000)))
                withAnimation(.easeOut(duration: 0.07)) { isShut = true }
                try await Task.sleep(for: .milliseconds(110))
                withAnimation(.easeOut(duration: 0.09)) { isShut = false }
            }
        } catch {
            // Cancelled: the task that replaces this one opens them.
        }
    }
}

enum AvatarPointerSpace {
    static let name = "HermesBotUI.avatarPointer"
}

extension EnvironmentValues {
    /// The pointer's position in the enclosing `avatarsFollowPointer()` area, or nil when it
    /// is outside.
    @Entry var avatarPointer: CGPoint?
    /// Whether the pointer is in that area at all. Kept apart from where it is, so that the
    /// body of an avatar is redrawn when the pointer comes and goes and not as it moves.
    @Entry var avatarIsWatched = false
}

extension View {
    /// Avatars inside this view watch the pointer while it is over the view. Put it on each
    /// bot's own row, so a bot looks only when it is the one being hovered.
    public func avatarsFollowPointer() -> some View {
        modifier(AvatarPointerArea())
    }

    /// Faces inside stand upright as if the pointer were on them, for galleries of faces.
    public func avatarsStandUpright(_ isUpright: Bool = true) -> some View {
        environment(\.avatarIsWatched, isUpright)
    }
}

private struct AvatarPointerArea: ViewModifier {
    @State private var pointer: CGPoint?

    func body(content: Content) -> some View {
        content
            .environment(\.avatarPointer, pointer)
            .environment(\.avatarIsWatched, pointer != nil)
            // The hover is read in this view's own space, and the same space is then named
            // for the avatars inside, so both measure from the same corner.
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let location): pointer = location
                case .ended: pointer = nil
                }
            }
            .coordinateSpace(.named(AvatarPointerSpace.name))
    }
}
