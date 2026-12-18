import CryptoKit
import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI
import WidgetKit

extension ShareDirectory {
    func control(for recipient: ShareRecipient) -> ControlDestination? {
        let id: String
        if recipient.isGroup {
            // Group IDs are permanent. A cold start may publish bots before groups arrive.
            let data = Data((scope.uuidString + recipient.id).utf8)
            id = "group:" + Data(SHA256.hash(data: data)).base64EncodedString()
        } else {
            guard let token = conversations?[recipient.id] else { return nil }
            id = token.uuidString
        }
        return ControlDestination(id: id, name: recipient.name, group: recipient.isGroup,
                                  faces: Array(recipient.faces.prefix(recipient.isGroup ? 2 : 1)))
    }

    func resolveControl(_ token: String) -> ShareRecipient? {
        recipients.first { control(for: $0)?.id == token }
    }
}

/// The app is the only writer of the directory. Sharing and Shortcuts use
/// the same scoped IDs, even across a cold launch.
@MainActor @Observable
final class ShareBridge {
    static let shared = ShareBridge()

    struct Snapshot: Equatable {
        let phase: RosterModel.Phase
        let client: ObjectIdentifier?
        let load: Int
        let needsSetup: Bool
        let active: Bool
        let recipients: [ShareRecipient]
        let pendingDeletion: Set<String>
        let picturePending: Bool
        let revision: Int

        @MainActor init(_ roster: RosterModel, active: Bool) {
            load = roster.loadCount
            revision = roster.shareRevision
            phase = roster.phase
            client = roster.connectionID
            needsSetup = roster.showsSetup || roster.signInHasEnded
            self.active = active
            picturePending = roster.hasPendingPictureUpload
            let bots = [roster.mainBot].compactMap { $0 } + roster.otherBots
            pendingDeletion = roster.deleting.intersection(roster.bots.map(\.id))
            var list = bots.filter { !roster.deleting.contains($0.id) }.map {
                ShareRecipient(id: $0.id, name: $0.title, faces: [roster.look(for: $0)])
            }
            if roster.runsGroups {
                list += roster.groups.map { group in
                    let looks = group.members.compactMap { roster.look(ofMember: $0.id, in: group) }
                    return ShareRecipient(id: "group:" + group.id,
                                          name: group.name.isEmpty ? roster.memberNames(of: group) : ShownText.visible(group.name, oneLine: true),
                                          faces: Array(looks.prefix(2)), takesFiles: roster.groupState.support?.takesFiles == true)
                }
            }
            recipients = list
        }
    }

    struct Request: Equatable {
        enum Destination: Equatable {
            case shortcut(String)
            case control(String)
        }
        let destination: Destination
        let record: Bool
        let created: ContinuousClock.Instant

        init(destination: Destination, record: Bool, created: ContinuousClock.Instant = .now) {
            self.destination = destination
            self.record = record
            self.created = created
        }

        // Navigation gets a little longer than the 15-second recording window.
        var expires: ContinuousClock.Instant { created + .seconds(25) }

        func waitingForGroup(in directory: ShareDirectory, awaitingList: Bool) -> Bool {
            guard awaitingList else { return false }
            switch destination {
            case .shortcut(let id): return id.hasPrefix(directory.scope.uuidString + ":group:")
            case .control(let token): return token.hasPrefix("group:")
            }
        }
    }

    private(set) var request: Request?
    private(set) var directory: ShareDirectory?
    private(set) var published: Snapshot?
    private(set) var pending = [ShareBox.Draft]()
    private(set) var arrival: UUID?
    var unavailable = false

    func request(_ id: String, record: Bool) {
        PhoneNotifications.shared.catchUpRequested = nil
        VoiceShortcut.shared.cancel()
        request = Request(destination: .shortcut(id), record: record)
    }

    func requestControl(_ token: String, record: Bool) {
        PhoneNotifications.shared.catchUpRequested = nil
        VoiceShortcut.shared.cancel()
        request = Request(destination: .control(token), record: record)
    }

    func cancelShortcut() {
        request = nil
        VoiceShortcut.shared.cancel()
    }

    private func reloadBotWidgets() {
        WidgetCenter.shared.reloadTimelines(ofKind: FavoriteBot.favoritesKind)
        WidgetCenter.shared.reloadTimelines(ofKind: FavoriteBot.singleKind)
    }

    func disconnect() {
        BotSuggestion.retire(ShareBox.shared?.directory ?? directory)
        ShareBox.shared?.forget()
        ControlDestination.publish([])
        PhoneNotifications.shared.catchUpRequested = nil
        CatchUpCounts.publish(nil)
        reloadBotWidgets()
        VoiceShortcut.shared.cancel()
        directory = nil
        published = nil
        pending = []
        request = nil
        HermieActions.updateAppShortcutParameters()
    }

    func refresh(_ snapshot: Snapshot, roster: RosterModel) async {
        guard let box = ShareBox.shared, !Task.isCancelled else { return }
        if snapshot.needsSetup {
            disconnect()
            return
        }
        guard snapshot.phase == .loaded else { published = nil; directory = nil; pending = []; return }
        guard let access = await roster.shareAccess(), !Task.isCancelled,
              snapshot == Snapshot(roster, active: snapshot.active) else { return }
        do {
            let previous = box.directory
            let list = try box.publish(access, recipients: snapshot.recipients, picturePending: snapshot.picturePending,
                                       pendingDeletion: snapshot.pendingDeletion)
            BotSuggestion.retire(previous, keeping: list)
            ControlDestination.publish(list.recipients.compactMap(list.control))
            let changed = directory?.recipients != list.recipients || directory?.scope != list.scope || directory?.conversations != list.conversations
            published = snapshot
            directory = list
            if changed {
                HermieActions.updateAppShortcutParameters()
                reloadBotWidgets()
            }
            if snapshot.active {
                let saved = box.pending(in: list.scope)
                let fresh = saved.contains { !pending.contains($0) }
                pending = saved
                if fresh { arrival = UUID() }
            }
        } catch {
            published = nil
            directory = nil
        }
    }

    func sent(to bot: String) {
        guard let directory else { return }
        Task { await BotSuggestion.sent(to: bot, in: directory) }
    }

    func openShortcut(on roster: RosterModel, now: ContinuousClock.Instant = .now) {
        guard let request else { return }
        guard now < request.expires else { cancelShortcut(); return }
        guard let directory, roster.phase == .loaded, !roster.setupCoversWindow,
              published == Snapshot(roster, active: true) else { return }
        let match: ShareRecipient?
        switch request.destination {
        case .shortcut(let id):
            match = directory.recipients.first { HermieRecipient($0, scope: directory.scope).id == id }
        case .control(let token):
            match = directory.resolveControl(token)
        }
        if match == nil, request.waitingForGroup(in: directory, awaitingList: roster.groupState.awaitingGroupList) { return }
        self.request = nil
        guard let match else { unavailable = true; return }
        open(match, recordingRequestedAt: request.record ? request.created : nil, roster: roster)
    }

    func open(_ recipient: ShareRecipient, recordingRequestedAt: ContinuousClock.Instant? = nil, roster: RosterModel) {
        cancelShortcut()
        let notices = PhoneNotifications.shared
        notices.pendingDecision = nil
        notices.tapped = recipient.target
        if let start = recordingRequestedAt, ContinuousClock.now < start + .seconds(15) {
            VoiceShortcut.shared.request(recipient.id, in: roster, now: start)
        }
    }

    func remove(_ draft: ShareBox.Draft) throws {
        guard let box = ShareBox.shared, draft.scope == directory?.scope else { throw CocoaError(.userCancelled) }
        try box.remove(draft)
        pending.removeAll { $0.id == draft.id }
    }

    /// Move the complete draft into an empty composer for review. Reading the
    /// files can take a moment, so check the gateway and composer afterwards.
    func restore(_ draft: ShareBox.Draft, to recipient: ShareRecipient, on roster: RosterModel) async throws -> Bool {
        guard let box = ShareBox.shared else { return false }
        let lease = try box.reserve(draft)
        let epoch = roster.loadCount
        let files = try await Task.detached { try PickedFile.readShare(box.files(draft)) }.value
        guard !Task.isCancelled, roster.phase == .loaded, roster.loadCount == epoch,
              draft.scope == directory?.scope, let recipient = directory?.recipients.first(where: { $0.id == recipient.id }),
              pending.contains(draft) else { throw CocoaError(.userCancelled) }
        let destination = ShareBox.Draft(id: draft.id, scope: draft.scope, recipient: recipient,
                                         text: draft.text, names: draft.names, date: draft.date, uncertain: draft.uncertain)
        let review = ShareReview(begin: {
            try box.markSubmitting(destination, inApp: true)
        }, finish: { accepted in
            withExtendedLifetime(lease) { box.finishReview(destination, accepted: accepted) }
        })
        switch recipient.target {
        case .bot(let id):
            guard let bot = roster.bots.first(where: { $0.id == id }),
                  roster.chat(for: bot).acceptShare(draft.text, files: files, review: review) else { return false }
        case .group(let id):
            guard let group = roster.listedGroup(id), !roster.isDeleting(group), roster.runsGroups,
                  files.isEmpty || recipient.takesFiles, files.count <= GroupFile.mostPerMessage,
                  files.allSatisfy({ $0.data.count <= GroupFile.mostBytes }),
                  files.reduce(0, { $0 + $1.data.count }) <= GroupFile.mostBytesPerMessage else { return false }
            let room = roster.room(for: group)
            guard room.draft.isEmpty, room.attachments.isEmpty, room.filesBeingRead == 0 else { return false }
            room.draft = draft.text
            room.attachments = files
            room.shareReview = review
        case .chat: return false
        }
        pending.removeAll { $0.id == draft.id }
        return true
    }
}

/// Keep the directory current even if the app has no chat open. Responding to
/// an approval takes precedence over offering an unsent draft.
struct ShareIntegration: ViewModifier {
    let roster: RosterModel
    let scene: ScenePhase
    private let bridge = ShareBridge.shared

    #if DEBUG && targetEnvironment(simulator)
    @State private var showTestHost = false
    @State private var fixtureStarted = false
    #endif
    private struct Routing: Equatable {
        let request: ShareBridge.Request?
        let directory: ShareDirectory?
        let active: Bool
        let ready: Bool
        let awaitingGroupList: Bool
    }

    func body(content: Content) -> some View {
        let snapshot = ShareBridge.Snapshot(roster, active: scene == .active)
        let route = Routing(request: bridge.request, directory: bridge.directory, active: snapshot.active,
                            ready: !roster.setupCoversWindow && roster.phase == .loaded && bridge.published == snapshot,
                            awaitingGroupList: roster.groupState.awaitingGroupList)
        content
            .modifier(CatchUpWidgetSync(roster: roster))
            #if DEBUG && targetEnvironment(simulator)
            .onChange(of: bridge.directory) {
                guard roster.gatewayIsFixed, let directory = bridge.directory, !fixtureStarted else { return }
                fixtureStarted = true
                let args = ProcessInfo.processInfo.arguments
                if args.contains("-HermieShareFixture") || args.contains("-HermieSuggestionFixture") { showTestHost = true }
                if args.contains("-HermieControlFixture"), let bot = directory.recipients.first(where: { $0.name == "Trips" }) {
                    Task {
                        let intent = UseHermieControl(directory.control(for: bot), record: !args.contains("-OpenOnly"))
                        _ = try? await intent.perform()
                    }
                }
                if args.contains("-HermieShortcutFixture"), let bot = directory.recipients.first(where: { $0.name == "Trips" }) {
                    Task {
                        let intent = OpenHermieBot()
                        intent.bot = HermieRecipient(bot, scope: directory.scope)
                        intent.record = true
                        _ = try? await intent.perform()
                    }
                }
            }
            .sheet(isPresented: $showTestHost) {
                if ProcessInfo.processInfo.arguments.contains("-HermieSuggestionFixture"),
                   let directory = bridge.directory, let trips = directory.recipients.first(where: { $0.name == "Trips" }) {
                    // Feed a real message intent to the same sheet without relying on iOS ranking.
                    let intent = BotSuggestion.interaction(for: trips, in: directory)?.intent
                    let launch = ProcessInfo.processInfo.arguments.contains("-StaleBot")
                        ? ShareLaunch.suggestion(UUID()) : ShareLaunch(intent: intent)
                    HermieShareSheet(items: [ShareTestHost.linkItem()], folder: FileManager.default.temporaryDirectory,
                                     launch: launch) { _ in showTestHost = false }
                        .presentationDetents([.height(354), .large]).presentationDragIndicator(.visible)
                } else { ShareTestHost() }
            }
            #endif
            .task(id: snapshot) { await bridge.refresh(snapshot, roster: roster) }
            .task(id: route) {
                guard let pending = route.request, bridge.request == pending else { return }
                if route.active, route.ready {
                    bridge.openShortcut(on: roster)
                }
                guard bridge.request == pending else { return }
                do { try await Task.sleep(until: pending.expires, clock: .continuous) } catch { return }
                if bridge.request == pending { bridge.cancelShortcut() }
            }
            .onChange(of: scene) {
                if scene == .background { bridge.cancelShortcut() }
            }
            .alert("This bot or group is no longer available.", isPresented: Bindable(bridge).unavailable) {
                Button("OK", role: .cancel) {}
            }
    }
}

struct SavedSharesButton: View {
    let open: () -> Void
    private var drafts: [ShareBox.Draft] { ShareBridge.shared.pending }

    var body: some View {
        if !drafts.isEmpty {
            Button(action: open) {
                HStack(spacing: 10) {
                    Image(systemName: "tray")
                    Text(drafts.count == 1 ? "1 saved share" : "\(drafts.count) saved shares")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14).frame(minHeight: 46)
                .background(.quinary, in: RoundedRectangle(cornerRadius: 16))
            }.buttonStyle(.plain).padding(.horizontal, 16).padding(.vertical, 6)
        }
    }
}

struct SavedShares: View {
    let roster: RosterModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    private let bridge = ShareBridge.shared
    @State private var note: String?
    @State private var working = false
    @State private var deleting: ShareBox.Draft?

    var body: some View {
        NavigationStack {
            List {
                ForEach(bridge.pending) { draft in
                    Section {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                ShareFace(recipient: draft.recipient)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: draft.recipient.name).font(.headline)
                                    Text(draft.uncertain ? "Delivery unconfirmed" : "Not sent")
                                        .foregroundStyle(.secondary).font(.subheadline)
                                }
                            }
                            if !draft.text.isEmpty { Text(verbatim: draft.text).lineLimit(5).textSelection(.enabled) }
                            if let box = ShareBox.shared {
                                ForEach(box.files(draft), id: \.self) { file in
                                    if let thumbnail = ShareInput.File(url: file, bytes: 0).thumbnail() {
                                        Image(decorative: thumbnail, scale: 1).resizable().scaledToFill()
                                            .frame(width: 74, height: 74).clipShape(.rect(cornerRadius: 14))
                                            .accessibilityLabel(file.lastPathComponent)
                                    } else {
                                        Label(file.lastPathComponent, systemImage: "paperclip").font(.subheadline)
                                            .lineLimit(1).truncationMode(.middle)
                                    }
                                }
                            }
                            actions(for: draft)
                        }
                    }
                }
            }
            .disabled(working)
            .navigationTitle("Saved shares")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() }.disabled(working) }
            .confirmationDialog("Remove this saved share?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { draft in
                Button("Remove", role: .destructive) {
                    do {
                        try bridge.remove(draft)
                        if bridge.pending.isEmpty { dismiss() }
                    } catch { note = "Couldn’t remove this share." }
                }
            }
            .alert(note ?? "", isPresented: Binding(get: { note != nil }, set: { if !$0 { note = nil } })) {
                Button("OK", role: .cancel) {}
            }
        }.interactiveDismissDisabled(working)
    }

    @ViewBuilder
    private func actions(for draft: ShareBox.Draft) -> some View {
        let recipients = bridge.directory?.recipients ?? []
        let current = recipients.first { $0.id == draft.recipient.id }
        let compatible = recipients.filter { draft.names.isEmpty || $0.takesFiles }
        let others = compatible.filter { $0.id != draft.recipient.id }
        if current == nil {
            Text("This chat is no longer available.").font(.subheadline).foregroundStyle(.secondary)
        } else if !draft.names.isEmpty && current?.takesFiles == false {
            Text("This group can’t receive files.").font(.subheadline).foregroundStyle(.secondary)
        } else if draft.uncertain {
            Text("Check the chat before sending again.").foregroundStyle(.secondary).font(.subheadline)
        }
        HStack {
            if let current, draft.uncertain {
                Button("Check chat") {
                    dismiss()
                    bridge.open(current, roster: roster)
                }.buttonStyle(.borderedProminent).foregroundStyle(Theme(scheme).canvas)
            } else if let current, compatible.contains(current) {
                Button("Review in chat") { review(draft, current) }.buttonStyle(.borderedProminent).foregroundStyle(Theme(scheme).canvas)
            }
            if !others.isEmpty || draft.uncertain && !compatible.isEmpty {
                Menu(draft.uncertain ? "Restore draft" : "Other chat") {
                    if draft.uncertain, let current, compatible.contains(current) {
                        Button(current.name) { review(draft, current) }
                    }
                    ForEach(others) { recipient in
                        Button(recipient.name) { review(draft, recipient) }
                    }
                }.buttonStyle(.borderless)
            }
            Spacer(minLength: 0)
            Button("Remove", systemImage: "trash", role: .destructive) { deleting = draft }
                .labelStyle(.iconOnly).buttonStyle(.borderless).frame(minWidth: 40, minHeight: 44)
        }
    }

    private func review(_ draft: ShareBox.Draft, _ recipient: ShareRecipient) {
        guard !working else { return }
        working = true
        Task {
            defer { working = false }
            do {
                guard try await bridge.restore(draft, to: recipient, on: roster) else {
                    note = "Finish the message in that chat first, or choose another chat."
                    return
                }
                dismiss()
                bridge.open(recipient, roster: roster)
            } catch { note = "Couldn’t open this share." }
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Exercises the real system activity picker and extension using the pretend gateway.
private struct ShareTestHost: UIViewControllerRepresentable {
    static let url = URL(string: "https://example.org/stays/lisbon-garden-apartment")!
    static func linkItem() -> NSExtensionItem {
        let item = NSExtensionItem()
        item.attachments = [NSItemProvider(object: url as NSURL)]
        return item
    }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        if ProcessInfo.processInfo.arguments.contains("-SharePhoto") {
            let picture = UIGraphicsImageRenderer(size: CGSize(width: 240, height: 240)).image { ctx in
                UIColor.systemIndigo.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 240, height: 240))
                UIImage(systemName: "airplane")?.withTintColor(.white, renderingMode: .alwaysOriginal)
                    .draw(in: CGRect(x: 40, y: 40, width: 160, height: 160))
            }
            return UIActivityViewController(activityItems: [picture], applicationActivities: nil)
        }
        return UIActivityViewController(activityItems: [Self.url], applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif
