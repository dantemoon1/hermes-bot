import SwiftUI

/// Everything a working face does, for looking at in development: opened with `--faces`, and
/// drawn frame by frame with `--write-faces <folder>`.
public enum FaceSample: Hashable, Sendable, Identifiable {
    case arrival, dots, shot(String), writing, done, settling, minute
    /// A slow turn right round each way, to see a face from every side.
    case turn

    public static let all: [FaceSample] = [.arrival, .dots] + FaceShot.allCases.map { .shot($0.rawValue) } + [.writing, .done, .settling, .turn]

    public var id: String { name }

    public var name: String {
        switch self {
        case .arrival: "arrival"
        case .dots: "dots"
        case .shot(let name): name
        case .writing: "writing"
        case .done: "done"
        case .settling: "settling"
        case .minute: "minute"
        case .turn: "turn"
        }
    }

    var reel: FaceReel {
        switch self {
        case .arrival: return .arrival
        case .dots:
            var reel = FaceReel()
            reel.hold(0.1)
            reel.becomeDots(for: 1.8)
            return reel
        case .shot(let name):
            var chance = FaceChance(7)
            return FaceShot(rawValue: name)?.reel(&chance) ?? FaceReel()
        case .writing: return .writing(seed: 3)
        case .done: return .done
        case .settling: return .settling
        case .minute: return .working(seed: 11)
        case .turn:
            var reel = FaceReel()
            reel.go(FacePose(yaw: 360), over: 2.4, .linear, hold: 0.2)
            reel.go(FacePose(pitch: 360), over: 2.4, .linear)
            return reel
        }
    }

    /// How long it goes on for.
    public var length: Double { self == .writing ? 12 : self == .minute ? FaceReel.workingLength : reel.end }
}

private struct SampleFace: View {
    let pose: FacePose
    let look: AvatarLook
    let size: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Canvas { context, space in
            FaceDrawing(look: look, pose: pose, size: size, scheme: scheme)
                .draw(in: context, center: CGPoint(x: space.width / 2, y: space.height / 2))
        }
        .frame(width: size * 1.5, height: size * 1.5)
    }
}

/// All of them at once, over and over, on a few different faces.
public struct FaceGallery: View {
    @Environment(\.colorScheme) private var scheme
    private static let looks = [
        AvatarLook(shape: .clover, color: .orange), AvatarLook(shape: .hex, color: .gray), AvatarLook(shape: .house, color: .teal),
        AvatarLook(shape: .star, color: .violet), AvatarLook.main,
    ]

    public init() {}

    public var body: some View {
        let theme = Theme(scheme)
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: 20)], spacing: 14) {
                ForEach(FaceSample.all) { sample in
                    let reel = sample.reel
                    VStack(spacing: 2) {
                        TimelineView(.animation) { timeline in
                            let at = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: sample.length + 0.7)
                            HStack(spacing: -6) {
                                ForEach(Self.looks, id: \.self) { SampleFace(pose: reel.pose(at: at), look: $0, size: 36) }
                            }
                        }
                        Text(sample.name).font(.system(size: 12)).foregroundStyle(theme.secondaryText)
                    }
                }
            }
            .padding(30)
        }
        .background(theme.canvas)
    }
}

/// One of them as frames, left to right and then down.
public struct FaceStrip: View {
    let sample: FaceSample
    let look: AvatarLook
    let rate: Double
    let columns: Int
    let size: CGFloat
    @Environment(\.colorScheme) private var scheme

    public init(_ sample: FaceSample, look: AvatarLook, rate: Double = 30, columns: Int = 20, size: CGFloat = 40) {
        (self.sample, self.look, self.rate, self.columns, self.size) = (sample, look, rate, columns, size)
    }

    public var body: some View {
        let reel = sample.reel, count = Int(sample.length * rate) + 2
        VStack(alignment: .leading, spacing: 2) {
            ForEach(0..<(count + columns - 1) / columns, id: \.self) { row in
                HStack(spacing: 2) {
                    ForEach(row * columns..<min(count, (row + 1) * columns), id: \.self) { frame in
                        SampleFace(pose: reel.pose(at: Double(frame) / rate), look: look, size: size)
                    }
                }
            }
        }
        .padding(6)
        .background(Theme(scheme).canvas)
    }
}
