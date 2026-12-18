import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

struct CatchUpButton: View {
    let roster: RosterModel
    var compact = false
    let open: () -> Void
    @Environment(\.isWide) private var isWide
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        // Don't shift the sidebar when work starts in the pane right beside it.
        let items = roster.catchUp.filter { item in
            guard isWide, item.section != .update else { return true }
            if let group = roster.showingGroup { return item.id != .group(group.id) }
            return item.id != roster.selectedID.map(PushTarget.bot)
        }
        if !items.isEmpty {
            let decision = items.contains { $0.section == .decision }
            if compact {
                RailButton(symbol: "checklist", label: "Catch up", metrics: .touch, action: open)
                    .overlay(alignment: .topTrailing) {
                        if decision { dot.offset(x: -5, y: 7).allowsHitTesting(false) }
                    }
                    .accessibilityValue(decision ? "Waiting for you" : "")
            } else {
                Button(action: open) {
                    HStack(spacing: 10) {
                        Image(systemName: "checklist")
                        Text("Catch up").font(.subheadline.weight(.medium))
                        Spacer()
                        if decision { dot }
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 46)
                    .background(.quinary, in: RoundedRectangle(cornerRadius: 16))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Catch up")
                .accessibilityValue(decision ? "Waiting for you" : "")
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }
        }
    }

    private var dot: some View {
        Circle().fill(Theme(scheme).unread).frame(width: compact ? 7 : 8, height: compact ? 7 : 8)
    }
}

struct CatchUpScreen: View {
    let roster: RosterModel
    let open: (Route) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let items = roster.catchUp
        let theme = Theme(scheme)
        let load = roster.loadCount
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(CatchUpItem.Section.allCases, id: \.self) { section in
                        let rows = items.filter { $0.section == section }
                        if !rows.isEmpty {
                            if section != .update || rows.count != items.count {
                                Text(section.title)
                                    .font(.headline)
                                    .padding(.horizontal, 20)
                                    .padding(.top, 20)
                                    .padding(.bottom, 4)
                                    .accessibilityAddTraits(.isHeader)
                            }
                            ForEach(rows) { item in
                                row(item, load: load, theme: theme)
                            }
                        }
                    }
                }
                .padding(.bottom, 20)
            }
            .overlay {
                if items.isEmpty {
                    Text("All caught up").foregroundStyle(.secondary)
                }
            }
            .background(theme.canvas)
            .navigationTitle("Catch up")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
            }
        }
        .onChange(of: load) { dismiss() }
    }

    private func row(_ item: CatchUpItem, load: Int, theme: Theme) -> some View {
        Button {
            // A tap arriving after a refresh must not select a replacement
            // conversation or fall back to the main bot.
            guard load == roster.loadCount, let current = roster.catchUp.first(where: { $0.id == item.id }) else { return }
            let notifications = PhoneNotifications.shared
            switch current.conversation {
            case .bot(let bot):
                if current.section == .update {
                    // Always wait for a fresh gateway read (`chat.shows > afterShow`) before
                    // resolving the newest settled card against the pre-open read mark, so stale
                    // cached receipts never preempt a newer cross-device receipt.
                    let afterShow = roster.openChat(for: ChatTarget(bot))?.shows ?? 0
                    notifications.pendingDecision = .init(
                        target: .bot(bot.id),
                        latestSettledCardSince: roster.readMark(of: bot.id),
                        afterShow: afterShow
                    )
                } else {
                    notifications.pendingDecision = nil
                }
                open(.bot(bot.id))
            case .group(let group):
                notifications.pendingDecision = nil
                open(.group(group.id))
            }
        } label: {
            HStack(spacing: 12) {
                switch item.conversation {
                case .bot(let bot):
                    BotAvatar(roster.look(for: bot), size: 40, work: roster.work(of: bot))
                case .group(let group):
                    let looks = group.members.compactMap { roster.look(ofMember: $0.id, in: group) }
                    GroupCluster(looks: looks, ground: theme.canvas, side: 40)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title(item)).font(.body.weight(.medium)).lineLimit(1)
                    Text(verbatim: ShownText.visible(roster.catchUpPreview(for: item), oneLine: false, prose: true))
                        .font(.subheadline)
                        .foregroundStyle(theme.secondaryText)
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(ListRowStyle())
        .accessibilityElement(children: .combine)
    }

    private func title(_ item: CatchUpItem) -> String {
        switch item.conversation {
        case .bot(let bot): ShownText.visible(bot.title, oneLine: true)
        case .group(let group): group.name.isEmpty ? roster.memberNames(of: group) : ShownText.visible(group.name, oneLine: true)
        }
    }
}

private extension CatchUpItem.Section {
    var title: String {
        switch self {
        case .decision: "Needs you"
        case .update: "Updates"
        case .working: "In progress"
        }
    }
}
