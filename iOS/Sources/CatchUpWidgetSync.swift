import HermesBotCore
import SwiftUI
import UserNotifications

extension CatchUpCounts {
    @MainActor init(items: [CatchUpItem], roster: RosterModel) {
        self.init(decisions: items.count { $0.section == .decision },
                  updates: items.count { $0.section == .update },
                  working: items.count { $0.section == .working })
        switch items.first?.conversation {
        case .bot(let bot):
            lead = roster.look(for: bot)
        case .group(let group):
            // Never attribute a group update to an arbitrary member.
            if let member = roster.groupState.rooms[group.id]?.status.approvals.first?.memberID {
                lead = roster.look(ofMember: member, in: group)
            }
        case nil: break
        }
    }
}

/// Refresh on a change of account, count, or foreground session. Only publish
/// once the same roster load has established the Controls directory, and only clear
/// counts and the app badge on sign-out/setup (never during transient background disconnects).
struct CatchUpWidgetSync: ViewModifier {
    let roster: RosterModel
    @Environment(\.scenePhase) private var scene

    private struct Snapshot: Equatable {
        let signedOut: Bool
        let scope: UUID?
        let counts: CatchUpCounts?
        let active: Bool
    }

    func body(content: Content) -> some View {
        let bridge = ShareBridge.shared
        let signedOut = roster.showsSetup || roster.phase == .needsSetup || roster.signInHasEnded
        let ready = roster.phase == .loaded && !signedOut && !roster.isSettlingIn
            && bridge.published?.load == roster.loadCount && bridge.published?.client == roster.connectionID
        let scope = ready ? bridge.directory?.scope : nil
        let snapshot = Snapshot(
            signedOut: signedOut,
            scope: scope,
            counts: scope == nil ? nil : CatchUpCounts(items: roster.catchUp, roster: roster),
            active: scene == .active)
        content.onChange(of: snapshot, initial: true) {
            if snapshot.signedOut {
                CatchUpCounts.publish(nil)
                Task { try? await UNUserNotificationCenter.current().setBadgeCount(0) }
                return
            }
            guard snapshot.active, let counts = snapshot.counts else { return }
            CatchUpCounts.publish(counts)
            let badge = counts.decisions + counts.updates
            Task { try? await UNUserNotificationCenter.current().setBadgeCount(badge) }
        }
    }
}
