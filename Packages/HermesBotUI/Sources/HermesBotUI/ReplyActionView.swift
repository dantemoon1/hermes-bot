import SwiftUI
import HermesKit

public enum ActionStatus: Equatable, Sendable {
    case working, checking, confirmed, failed, changed, needsInput, unknown

    public var canCheck: Bool { self == .unknown || self == .needsInput }
    public var isTerminal: Bool { self == .confirmed || self == .failed || self == .changed }
}

/// Optional follow-through controls shown on a confirmed action card.
/// Callers own all side effects (EventKit, Spaces) and inject state plus callbacks.
public struct ReplyFollowThrough {
    public enum CalendarState: Equatable, Sendable {
        case ready
        case saving
        case added(canUndo: Bool)
        case alreadyInCalendar
        case failed(String)
    }

    public enum SpaceState: Equatable, Sendable {
        case ready
        case building
        case saved
    }

    public let calendar: CalendarState?
    public let onAddToCalendar: (() -> Void)?
    public let onUndoCalendar: (() -> Void)?
    public let space: SpaceState?
    public let onKeepInSpaces: (() -> Void)?
    public let onOpenSpace: (() -> Void)?

    public init(
        calendar: CalendarState? = nil,
        onAddToCalendar: (() -> Void)? = nil,
        onUndoCalendar: (() -> Void)? = nil,
        space: SpaceState? = nil,
        onKeepInSpaces: (() -> Void)? = nil,
        onOpenSpace: (() -> Void)? = nil
    ) {
        self.calendar = calendar
        self.onAddToCalendar = onAddToCalendar
        self.onUndoCalendar = onUndoCalendar
        self.space = space
        self.onKeepInSpaces = onKeepInSpaces
        self.onOpenSpace = onOpenSpace
    }

    public var hasContent: Bool { calendar != nil || space != nil }

    public func isVisible(for status: ActionStatus?) -> Bool {
        status == .confirmed && hasContent
    }
}

/// The chat owns the result. Displaying or revising a proposal never submits it.
public struct ReplyActionView: View {
    @Environment(\.replyVisit) private var visit
    let format: ReplyPresentation
    let values: [String]
    let status: ActionStatus?
    let wallet: WalletAccess?
    @State private var choosing: Selection?
    private struct Selection: Identifiable {
        let access: WalletAccess
        let kind: WalletKind
        var id: UUID { access.id }
    }
    let updated: Bool
    let enabled: Bool
    let theme: Theme
    let followThrough: ReplyFollowThrough?
    let submit: (Bool) -> Bool
    @State private var problem = false
    @State private var verifying = false
    @State private var stale = false
    @State private var expanded = false

    public init(format: ReplyPresentation, values: [String], status: ActionStatus?, wallet: WalletAccess? = nil, updated: Bool, enabled: Bool,
                theme: Theme, followThrough: ReplyFollowThrough? = nil, submit: @escaping (Bool) -> Bool) {
        self.wallet = wallet
        self.format = format
        self.values = values
        self.status = status
        self.updated = updated
        self.enabled = enabled
        self.theme = theme
        self.followThrough = followThrough
        self.submit = submit
    }

    nonisolated static func showsFollowThrough(status: ActionStatus?, followThrough: ReplyFollowThrough?) -> Bool {
        followThrough?.isVisible(for: status) == true
    }

    private var title: String {
        switch status {
        case .confirmed:
            switch format {
            case .email: return "Sent"
            case .schedule: return "Scheduled"
            case .reservation: return "Reserved"
            default: return "Purchased"
            }
        case .unknown, .checking: return "Not confirmed"
        case .needsInput: return "Your help is needed"
        case .failed: return "Not completed"
        case .changed: return "Details changed"
        default: return updated && status == nil ? format.preview + " updated" : format.preview
        }
    }

    private var progress: String {
        if status == .checking { return "Checking…" }
        switch format {
        case .schedule: return "Scheduling…"
        case .reservation: return "Reserving…"
        case .purchase: return "Purchasing…"
        default: return "Sending…"
        }
    }

    private var buttonTitle: String {
        switch format {
        case .purchase: "Place order · " + values[5]
        case .schedule: "Add to calendar"
        case .reservation: "Request reservation"
        default: "Send email"
        }
    }

    private var detail: String {
        if format == .purchase { return values[0] }
        if format == .email { return "To " + values[0] }
        if format == .schedule { return values[2] + " min" }
        return values[2] + (values[2] == "1" ? " guest" : " guests") + " · No fees authorized"
    }

    // Display the proposed wall time in the supplied offset, even when travelling.
    private var when: String {
        let raw = values[1]
        guard let (instant, offset, _) = ReplyPresentation.start(raw) else { return raw }
        let zone = raw.hasSuffix("Z") ? "UTC" : "UTC" + raw.suffix(6)
        return instant.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: offset)) + " · " + zone
    }

    public var body: some View {
        if format.isAction && values.count == (format == .purchase ? 6 : 3) {
            card.sheet(item: $choosing) { selection in
                WalletSheet(access: selection.access, kind: selection.kind)
            }
        }
    }

    @ViewBuilder private func choice(_ kind: WalletKind, _ value: String) -> some View {
        if let wallet, status == nil {
            Button {
                visit?.interact()
                choosing = Selection(access: wallet, kind: kind)
            } label: {
                HStack(spacing: 8) {
                    Text(kind == .address ? "Ship to" : "Pay with")
                        .font(.subheadline).foregroundStyle(theme.secondaryText)
                    Spacer(minLength: 4)
                    Text(verbatim: value).multilineTextAlignment(.trailing)
                    Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(theme.secondaryText)
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(!enabled || verifying).padding(.vertical, -5)
        } else { Text(verbatim: value) }
    }

    private var retired: Bool { status == .changed || status == .failed }

    @ViewBuilder private var indicator: some View {
        switch status {
        case .confirmed: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .unknown, .checking: Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange)
        case .needsInput, .changed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(theme.secondaryText)
        default: EmptyView()
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: format.actionSymbol).foregroundStyle(retired ? theme.secondaryText : theme.unread)
                    .frame(width: 36, height: 36).background(theme.raised, in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        indicator.accessibilityHidden(true)
                        Text(verbatim: title)
                    }.font(.headline)
                    Text(verbatim: detail).font(.footnote).foregroundStyle(theme.secondaryText)
                        .textSelection(.enabled)
                }
            }
            Divider()
            Group {
                Text(verbatim: format == .email || format == .purchase ? values[1] : values[0]).fontWeight(.semibold)
                if format == .purchase {
                    choice(.address, values[2])
                    choice(.card, ReplyPresentation.maskedPayment(values[3]))
                    Text(verbatim: values[4]).foregroundStyle(theme.secondaryText)
                    Divider()
                    HStack {
                        Text("Total").fontWeight(.medium)
                        Spacer()
                        Text(verbatim: values[5]).fontWeight(.semibold).monospacedDigit()
                    }
                } else if format != .email {
                    Text(verbatim: when)
                } else if status != .confirmed || expanded {
                    Text(verbatim: values[2]).textSelection(.enabled)
                }
            }.foregroundStyle(retired ? theme.secondaryText : theme.text)
            if status == .confirmed && format == .email {
                Button { visit?.interact(); expanded.toggle() } label: {
                    HStack(spacing: 6) {
                        Text(expanded ? "Hide email" : "View email")
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption.bold())
                    }
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).padding(.vertical, -5)
            } else if status?.isTerminal != true {
                if stale {
                    Text("Your saved details changed. Choose again to refresh the total.").font(.footnote)
                } else if problem {
                    Text("Couldn’t start the request. Check the latest details and your connection.").font(.footnote)
                }
                HStack {
                    Spacer()
                    if status == .working || status == .checking || verifying {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small).tint(theme.text)
                            Text(verbatim: verifying ? "Checking…" : progress)
                        }
                        .foregroundStyle(theme.text).padding(.horizontal, 16).frame(minHeight: 44)
                        .background(theme.raised, in: Capsule())
                        .accessibilityElement(children: .combine)
                    } else if status != .needsInput || enabled {
                        let check = status?.canCheck == true
                        Button {
                            visit?.interact()
                            Telemetry.shared.record(.replyCardTap(kind: format.telemetryKind))
                            if !check, let authorize = wallet?.authorize {
                                // The host's grant is the only authority to order: spend it
                                // before anything is handed on, and never on a status check.
                                verifying = true
                                Task {
                                    defer { verifying = false }
                                    switch await authorize() {
                                    case .proceed:
                                        problem = !submit(false)
                                        if problem { await wallet?.revoke?() }
                                    case .stale: stale = true
                                    case .unavailable: problem = true
                                    }
                                }
                                return
                            }
                            guard !check, let wallet,
                                  wallet.expectedRevision != nil || !wallet.expectedItemVersions.isEmpty else {
                                problem = !submit(check)
                                return
                            }
                            verifying = true
                            Task {
                                defer { verifying = false }
                                do {
                                    let current = try await wallet.request(.init(op: "list"))
                                    guard wallet.stillMatches(current) else { stale = true; return }
                                    problem = !submit(false)
                                } catch { problem = true }
                            }
                        } label: {
                            Label(check ? "Check status" : buttonTitle,
                                  systemImage: check ? "magnifyingglass" : format == .email ? "paperplane.fill" : format.actionSymbol)
                                .foregroundStyle(theme.canvas)
                                .padding(.horizontal, 16).frame(minHeight: 44)
                                .background(theme.text, in: Capsule())
                        }.buttonStyle(.plain).disabled(!enabled || stale)
                    }
                }.font(.subheadline.weight(.semibold))
            }
            if let followThrough, Self.showsFollowThrough(status: status, followThrough: followThrough) {
                followThroughSection(followThrough)
            }
        }.font(.subheadline)
            .foregroundStyle(theme.text)
            .frame(maxWidth: 480, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func followThroughSection(_ followThrough: ReplyFollowThrough) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            FollowThroughFlow(spacing: 8, lineSpacing: 8) {
                if let calendar = followThrough.calendar {
                    calendarFollowThrough(calendar, followThrough)
                }
                if let space = followThrough.space {
                    spaceFollowThrough(space, followThrough)
                }
            }
            if case .failed(let message) = followThrough.calendar {
                let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    Text(verbatim: trimmed)
                        .font(.footnote)
                        .foregroundStyle(theme.secondaryText)
                }
            }
        }
        .padding(.top, 2)
    }

    @ViewBuilder private func calendarFollowThrough(_ state: ReplyFollowThrough.CalendarState,
                                                    _ followThrough: ReplyFollowThrough) -> some View {
        switch state {
        case .ready:
            followThroughButton("Add to Calendar", symbol: "calendar.badge.plus", action: followThrough.onAddToCalendar)
        case .saving:
            followThroughMark("Adding…", loading: true)
        case .added(let canUndo):
            if canUndo {
                HStack(spacing: 6) {
                    followThroughMark("Added to Calendar", symbol: "checkmark")
                    followThroughButton("Undo", action: followThrough.onUndoCalendar)
                        .layoutPriority(1)
                }
            } else {
                followThroughMark("In Calendar", symbol: "checkmark")
            }
        case .alreadyInCalendar:
            followThroughMark("In Calendar", symbol: "checkmark")
        case .failed:
            followThroughButton("Try again", symbol: "arrow.clockwise", action: followThrough.onAddToCalendar)
        }
    }

    @ViewBuilder private func spaceFollowThrough(_ state: ReplyFollowThrough.SpaceState,
                                                 _ followThrough: ReplyFollowThrough) -> some View {
        switch state {
        case .ready:
            followThroughButton("Keep in Spaces", symbol: "square.grid.2x2", action: followThrough.onKeepInSpaces)
        case .building:
            followThroughMark("Keeping…", loading: true)
        case .saved:
            if let open = followThrough.onOpenSpace {
                followThroughButton("In Spaces", symbol: "checkmark", action: open)
            } else {
                followThroughMark("In Spaces", symbol: "checkmark")
            }
        }
    }

    private func followThroughButton(_ title: String, symbol: String? = nil, action: (() -> Void)?) -> some View {
        Button {
            visit?.interact()
            Telemetry.shared.record(.replyCardTap(kind: format.telemetryKind))
            action?()
        } label: {
            WhenHovered { hovered in
                HStack(spacing: 5) {
                    if let symbol {
                        Image(systemName: symbol)
                            .font(.footnote.weight(.medium))
                    }
                    Text(verbatim: title)
                        .font(.footnote.weight(.medium))
                }
                .foregroundStyle(theme.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(hovered ? theme.raisedHover : theme.raised, in: Capsule())
                .overlay(Capsule().strokeBorder(theme.hairline))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .disabled(action == nil)
        .opacity(action == nil ? 0.5 : 1)
        .padding(.vertical, -5)
    }

    private func followThroughMark(_ title: String, symbol: String? = nil, loading: Bool = false) -> some View {
        HStack(spacing: 6) {
            if loading {
                ProgressView().controlSize(.small).tint(theme.secondaryText)
            } else if let symbol {
                Image(systemName: symbol)
                    .font(.footnote.weight(.medium))
            }
            Text(verbatim: title)
                .font(.footnote.weight(.medium))
        }
        .foregroundStyle(theme.secondaryText)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .overlay(Capsule().strokeBorder(theme.hairline))
        .frame(minHeight: 34)
        .accessibilityElement(children: .combine)
    }
}

private struct FollowThroughFlow: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 6

    private struct Row {
        var items: [(index: Int, size: CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func rows(in maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        guard !subviews.isEmpty else { return [] }
        let limit = maxWidth.isFinite ? maxWidth : nil
        var result: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(ProposedViewSize(width: limit, height: nil))
            let proposedWidth = current.items.isEmpty ? size.width : current.width + spacing + size.width
            if !current.items.isEmpty && proposedWidth > maxWidth {
                result.append(current)
                current = Row(items: [(index, size)], width: size.width, height: size.height)
            } else {
                current.items.append((index, size))
                current.width = proposedWidth
                current.height = max(current.height, size.height)
            }
        }
        if !current.items.isEmpty { result.append(current) }
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let lines = rows(in: maxWidth, subviews: subviews)
        guard !lines.isEmpty else { return .zero }
        let width = lines.map(\.width).max() ?? 0
        let height = lines.reduce(CGFloat(0)) { $0 + $1.height } + CGFloat(lines.count - 1) * lineSpacing
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width > 0 ? bounds.width : (proposal.width ?? .infinity)
        let lines = rows(in: maxWidth, subviews: subviews)
        var y = bounds.minY
        for line in lines {
            var x = bounds.minX
            for item in line.items {
                let itemY = y + (line.height - item.size.height) / 2
                let placedWidth = maxWidth.isFinite ? min(item.size.width, maxWidth) : item.size.width
                subviews[item.index].place(
                    at: CGPoint(x: x, y: itemY),
                    proposal: ProposedViewSize(width: placedWidth, height: item.size.height)
                )
                x += item.size.width + spacing
            }
            y += line.height + lineSpacing
        }
    }
}
