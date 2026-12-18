import SwiftUI

/// One quiet incoming bubble for a conversation, including a whole room.
/// Only the dots redraw every frame. The clock updates once a second.
public struct WorkingMark: View {
    let progress: WorkProgress
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false

    public init(_ progress: WorkProgress) { self.progress = progress }

    public var body: some View {
        let theme = Theme(scheme)
        TimelineView(.periodic(from: progress.began, by: 1)) { tick in
            let seconds = max(0, Int(tick.date.timeIntervalSince(progress.began)))
            let details = seconds >= 5 || progress.steps.count > 1
            let canOpen = !progress.stopping && !progress.steps.isEmpty && (details || progress.team != nil)
            VStack(alignment: .leading, spacing: 0) {
                if canOpen {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { expanded.toggle() }
                    } label: {
                        label(theme, seconds: seconds, details: details, canOpen: true)
                            .frame(minHeight: 38)
                            .contentShape(.interaction, Rectangle().inset(by: -3))
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                    if expanded {
                        WorkSteps(steps: progress.steps)
                            .padding(.horizontal, 15).padding(.bottom, 13)
                    }
                } else {
                    label(theme, seconds: seconds, details: details, canOpen: false)
                        .frame(minHeight: 38)
                }
            }
            .background(theme.bubble, in: RoundedRectangle(cornerRadius: 20))
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: details)
        }
        .onChange(of: progress.began) { expanded = false }
    }

    private func label(_ theme: Theme, seconds: Int, details: Bool, canOpen: Bool) -> some View {
        let step = progress.steps.last
        let title = progress.team ?? step?.title ?? "Working"
        return HStack(spacing: 9) {
            if progress.stopping {
                Text("Stopping…")
            } else {
                if let emoji = step?.emoji, progress.team == nil {
                    Text(verbatim: emoji).font(.system(size: 15))
                }
                if !progress.queued {
                    FaceAttention { active in
                        TypingDots(moving: active && !reduceMotion)
                    }
                }
                if details || progress.team != nil {
                    Text(verbatim: title).lineLimit(1).truncationMode(.tail)
                }
                if seconds >= 5, !progress.queued {
                    Text(verbatim: WorkProgress.elapsed(seconds))
                        .monospacedDigit().fixedSize().foregroundStyle(theme.secondaryText)
                }
                if canOpen {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                        .foregroundStyle(theme.secondaryText)
                }
            }
        }
        .font(.system(size: 14))
        .foregroundStyle(theme.text)
        .padding(.horizontal, 15)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: progress.stopping ? "Stopping" : title))
    }
}

struct TypingDots: View {
    let moving: Bool

    static func lift(_ index: Int, at time: TimeInterval) -> Double {
        let phase = (time + 1.2 - Double(index) * 0.16).truncatingRemainder(dividingBy: 1.2)
        guard phase < 0.56 else { return 0 }
        return (1 - cos(phase / 0.56 * 2 * .pi)) / 2
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !moving)) { tick in
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { index in
                    let lift = moving ? Self.lift(index, at: tick.date.timeIntervalSinceReferenceDate) : 0.25
                    Circle().frame(width: 6.5, height: 6.5)
                        .opacity(0.35 + 0.48 * lift)
                        .offset(y: moving ? 1 - lift * 3 : 0)
                }
            }
            .environment(\.layoutDirection, .leftToRight)
        }
        .fixedSize()
    }
}

private struct WorkSteps: View {
    let steps: [WorkStep]

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(steps.indices, id: \.self) { index in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    let step = steps[index]
                    if let member = step.member {
                        Text(verbatim: member).foregroundStyle(step.queued ? .secondary : .primary)
                        Text("· " + step.title).foregroundStyle(.secondary)
                    } else {
                        Text(verbatim: String(index + 1)).monospacedDigit().foregroundStyle(.secondary)
                        Text(verbatim: step.title).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .font(.system(size: 13))
    }
}

/// Retain the familiar one-line summary after the answer, with the same
/// sequence of observed actions available on demand.
public struct CompletedWork: View {
    let tools: [String]
    @State private var expanded = false
    @Environment(\.colorScheme) private var scheme

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(_ tools: [String]) { self.tools = tools }

    public var body: some View {
        let summary = Text(verbatim: ToolSummary.text(for: tools)).lineLimit(1)
        VStack(alignment: .leading, spacing: 7) {
            if tools.count > 1 {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        summary
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                    }
                    .padding(.vertical, 4).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                if expanded { WorkSteps(steps: tools.map(WorkStep.init(tool:))) }
            } else {
                summary
            }
        }
        .font(.system(size: 13)).foregroundStyle(Theme(scheme).secondaryText)
    }
}

/// A few grey words with a lighter band passing over them from left to right.
public struct SweptText: View {
    let text: String
    let theme: Theme
    let size: CGFloat
    let isMoving: Bool

    public init(_ text: String, theme: Theme, size: CGFloat = 13, isMoving: Bool) {
        self.text = text
        self.theme = theme
        self.size = size
        self.isMoving = isMoving
    }

    public var body: some View {
        let words = Text(text).font(.system(size: size)).lineLimit(1)
        words
            .foregroundStyle(theme.secondaryText)
            .overlay {
                if isMoving {
                    // A soft edge passing over: half as often looks the same and costs half.
                    TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
                        // From before the first letter to past the last, then a short rest.
                        let turn = (timeline.date.timeIntervalSinceReferenceDate / 1.7).truncatingRemainder(dividingBy: 1)
                        let along = min(turn / 0.75, 1)
                        words
                            .foregroundStyle(theme.text)
                            .mask {
                                GeometryReader { space in
                                    // From wholly before the words to wholly past them,
                                    // however few the words.
                                    let band = max(space.size.width * 0.45, 40)
                                    LinearGradient(colors: [.clear, .white, .clear], startPoint: .leading, endPoint: .trailing)
                                        .frame(width: band)
                                        .offset(x: -band + (space.size.width + band) * along)
                                }
                            }
                    }
                }
            }
    }
}
