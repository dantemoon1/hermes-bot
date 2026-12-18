import ActivityKit
import HermesBotUI
import SwiftUI
import WidgetKit

/// No message preview, tool name, command, or user-defined name leaves the app.
struct WorkDisplay {
    let attributes: HermieActivity
    let phase: HermieActivity.Phase
    let stale: Bool

    init(_ context: ActivityViewContext<HermieActivity>) {
        self.init(attributes: context.attributes, phase: context.state.phase, stale: context.isStale)
    }

    init(attributes: HermieActivity, phase: HermieActivity.Phase, stale: Bool) {
        self.attributes = attributes
        self.phase = phase
        self.stale = stale && (phase == .working || phase == .waiting)
    }

    var title: String {
        if stale { return "Open to check progress" }
        switch phase {
        case .working: return attributes.team ? "Team at work" : "Working"
        case .waiting: return "Needs your answer"
        case .finished: return "Work finished"
        case .failed: return "Couldn’t finish"
        case .stopped: return "Stopped"
        }
    }

    var symbol: String {
        if stale { return "arrow.clockwise" }
        switch phase {
        case .working: return "ellipsis"
        case .waiting: return "exclamationmark.circle.fill"
        case .finished: return "checkmark"
        case .failed: return "exclamationmark.circle"
        case .stopped: return "stop.fill"
        }
    }

    /// The bot's own anonymous face where it has one, so concurrent bots are told apart at a
    /// glance; Hermie's mark for groups and anything else.
    @MainActor @ViewBuilder func mark(_ size: CGFloat) -> some View {
        if let look = attributes.look, !attributes.team {
            WidgetFace(look: look, side: size)
        } else {
            Image("HermieMark").resizable().scaledToFit()
                .frame(width: size * 0.82, height: size * 0.82)
                .frame(width: size, height: size)
                .background(Color(red: 0.89, green: 0.93, blue: 1), in: Circle())
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder func trailing(compact: Bool = false) -> some View {
        if phase == .working && !stale {
            Text(timerInterval: attributes.started...attributes.started.addingTimeInterval(8 * 3600), countsDown: false)
                .monospacedDigit().multilineTextAlignment(.trailing)
                .font(compact ? .caption2 : .subheadline)
                .frame(width: compact ? 47 : 80)
                .minimumScaleFactor(0.75).lineLimit(1)
        } else if phase == .waiting && !stale && !compact {
            Text("Review").font(.subheadline.weight(.medium))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .foregroundStyle(.white).background(Color(red: 0.13, green: 0.32, blue: 0.84), in: Capsule())
        } else {
            Image(systemName: symbol)
                .foregroundStyle(phase == .waiting && !stale ? Color(red: 0.43, green: 0.66, blue: 1) : Color.primary)
                .accessibilityLabel(Text(verbatim: title))
        }
    }

    @MainActor var banner: some View {
        HStack(spacing: 12) {
            mark(40)
            VStack(alignment: .leading, spacing: 2) {
                Text("Hermie").font(.headline)
                Text(verbatim: title).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            trailing()
        }
        .padding(16)
        .widgetURL(attributes.url)
    }
}

struct LiveWork: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: HermieActivity.self) { context in
            WorkDisplay(context).banner
        } dynamicIsland: { context in
            let display = WorkDisplay(context)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack {
                        display.mark(28)
                        Text("Hermie").font(.headline)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) { display.trailing() }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(verbatim: display.title).font(.subheadline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 6).padding(.bottom, 5)
                }
            } compactLeading: {
                display.mark(20)
            } compactTrailing: {
                display.trailing(compact: true)
            } minimal: {
                if display.phase == .working && !display.stale { display.mark(20) }
                else { display.trailing(compact: true) }
            }
            .widgetURL(context.attributes.url)
        }
    }
}
