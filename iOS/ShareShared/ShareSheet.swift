import HermesBotUI
import HermesKit
import SwiftUI

struct HermieShareSheet: View {
    let items: [NSExtensionItem]
    let folder: URL
    let launch: ShareLaunch
    let finish: (Bool) -> Void
    @State private var list: ShareDirectory?
    @State private var selected: ShareRecipient?
    @State private var payload: ShareInput?
    @State private var instruction = ""
    @State private var problem: String?
    @State private var sending = false
    @State private var saved: String?
    @State private var unconfirmed = false
    @State private var showAll = false
    @State private var search = ""
    @Environment(\.colorScheme) private var scheme
    private var theme: Theme { Theme(scheme) }

    var body: some View {
        NavigationStack {
            Group {
                if let saved {
                    ContentUnavailableView(unconfirmed ? "Delivery unconfirmed" : "Saved in Hermie",
                                           systemImage: unconfirmed ? "questionmark.circle" : "tray",
                                           description: Text(saved))
                } else if let problem, payload == nil {
                    ContentUnavailableView("Can’t share yet", systemImage: "square.and.arrow.up", description: Text(problem))
                } else if let payload, let list {
                    composer(payload, list, selected)
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.canvas)
            .navigationTitle(saved == nil && payload != nil ? "Send to" : "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if saved == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { finish(false) }.tint(theme.text).disabled(sending)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saved != nil {
                        Button("Done") { finish(true) }
                    } else if sending {
                        ProgressView().accessibilityLabel("Sending")
                    } else if let payload, let list {
                        Button("Send") {
                            if let selected { submit(payload, to: selected, in: list) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(selected == nil || selected.flatMap { reason(payload, $0) } != nil)
                    }
                }
            }
            .navigationDestination(isPresented: $showAll) { destinations }
        }
        .tint(theme.unread)
        .interactiveDismissDisabled(sending)
        .task {
            guard payload == nil, problem == nil else { return }
            guard let box = ShareBox.shared, let current = box.directory, let first = box.recent(in: current) else {
                problem = "Open Hermie and connect to your bots, then share again."
                return
            }
            list = current
            selected = launch.initialRecipient(in: current, recent: first)
            do { payload = try await ShareInput.load(items, into: folder) }
            catch { problem = (error as? ShareInput.Problem)?.errorDescription ?? "This item couldn’t be read." }
        }
    }

    private func reason(_ input: ShareInput, _ recipient: ShareRecipient) -> String? {
        if !recipient.takesFiles && !input.files.isEmpty { return "This group can’t receive files." }
        if input.message(instruction).utf8.count > ShareDelivery.maxTextBytes { return "Shorten the message to send it." }
        return nil
    }

    private func submit(_ input: ShareInput, to recipient: ShareRecipient, in list: ShareDirectory) {
        guard !sending, let box = ShareBox.shared else { return }
        sending = true
        problem = nil
        Task {
            defer { sending = false }
            do {
                let result = try await box.deliver(to: recipient, scope: list.scope, text: input.message(instruction),
                                                   urls: input.files.map(\.url), conversation: list.conversations?[recipient.id])
                switch result {
                case .sent:
                    await BotSuggestion.sent(to: recipient.id, in: list)
                    finish(true)
                case .unsent: saved = "Not sent to \(recipient.name). Open Hermie to review your draft."
                case .uncertain:
                    unconfirmed = true
                    saved = "Check \(recipient.name) in Hermie before sending again."
                }
            } catch { problem = "Couldn’t save this share. Open Hermie and check your connection." }
        }
    }

    private func composer(_ input: ShareInput, _ list: ShareDirectory, _ current: ShareRecipient?) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 4) {
                        ForEach(choices(list, current)) { recipient in
                            let chosen = current == recipient
                            Button { selected = recipient } label: {
                                VStack(spacing: 6) {
                                    ShareFace(recipient: recipient)
                                        .overlay { Circle().strokeBorder(chosen ? theme.unread : .clear, lineWidth: 2.5) }
                                    Text(verbatim: recipient.name).lineLimit(1).font(.subheadline).minimumScaleFactor(0.8)
                                        .fontWeight(chosen ? .semibold : .regular)
                                        .foregroundStyle(chosen ? theme.unread : theme.text)
                                }.frame(width: 85)
                            }
                            .accessibilityAddTraits(chosen ? .isSelected : [])
                        }
                        if list.recipients.count > 6 {
                            Button { showAll = true } label: {
                                VStack(spacing: 6) {
                                    Image(systemName: "ellipsis").frame(width: 60, height: 60)
                                        .background(.quinary, in: Circle())
                                    Text("All").font(.subheadline)
                                }.frame(width: 85).foregroundStyle(theme.text)
                            }
                        }
                    }.padding(.horizontal, 8)
                }.scrollIndicators(.hidden)
                VStack(alignment: .leading, spacing: 14) {
                    if current == nil {
                        Text("That bot is unavailable. Choose another recipient.")
                            .font(.subheadline).foregroundStyle(theme.text)
                    }
                    if !input.files.isEmpty {
                        ScrollView(.horizontal) {
                            HStack(spacing: 10) {
                                ForEach(input.files) { file in
                                    fileTile(file, removable: input.files.count > 1 || !input.words.isEmpty)
                                }
                            }
                        }.scrollIndicators(.hidden)
                    }
                    if !input.words.isEmpty { preview(input) }
                    TextField("Message", text: $instruction,
                              prompt: Text(current.map { $0.isGroup ? "Message \($0.name)…" : "Ask \($0.name) about this…" } ?? "Add a message…")
                                .foregroundStyle(theme.secondaryText), axis: .vertical)
                        .lineLimit(1...4).padding(.horizontal, 16).padding(.vertical, 13)
                        .glassEffect(.regular, in: .rect(cornerRadius: 24))
                    if let note = current.flatMap({ reason(input, $0) }) ?? problem {
                        Text(note).font(.footnote).foregroundStyle(.secondary)
                    }
                }.padding(.horizontal, 18)
            }.padding(.vertical, 12)
        }
        .scrollDismissesKeyboard(.interactively)
        .disabled(sending)
    }

    private func choices(_ list: ShareDirectory, _ current: ShareRecipient?) -> [ShareRecipient] {
        var first = Array(list.recipients.prefix(6))
        // Keep the tapped face visible on narrow screens, even for a long roster.
        if let bot = launch.initialRecipient(in: list, recent: nil) {
            first.removeAll { $0.id == bot.id }
            first.insert(bot, at: 0)
            first = Array(first.prefix(6))
        }
        if let current, !first.contains(current) { return [current] + first.dropLast() }
        return first
    }

    private var destinations: some View {
        List((list?.recipients ?? []).filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }) { recipient in
            Button {
                selected = recipient
                showAll = false
            } label: {
                HStack {
                    ShareFace(recipient: recipient)
                    Text(verbatim: recipient.name).foregroundStyle(theme.text)
                    Spacer()
                    if selected == recipient { Image(systemName: "checkmark") }
                }
            }
        }.searchable(text: $search, prompt: "Bots and groups").navigationTitle(saved == nil && payload != nil ? "Send to" : "")
    }

    private func preview(_ input: ShareInput) -> some View {
        HStack(spacing: 12) {
            if let link = input.link {
                Image(systemName: "link").font(.title3)
                    .frame(width: 44, height: 44).background(theme.canvas, in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: input.title.isEmpty ? link.host() ?? input.words : input.title)
                        .font(.subheadline.weight(.medium)).lineLimit(2)
                    Text(verbatim: input.words).font(.footnote).foregroundStyle(theme.secondaryText).lineLimit(1).truncationMode(.middle)
                }
            } else {
                Text(verbatim: input.words).lineLimit(4).font(.subheadline)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quinary, in: RoundedRectangle(cornerRadius: 18))
    }

    private func fileTile(_ file: ShareInput.File, removable: Bool) -> some View {
        let picture = file.thumbnail()
        let single = picture != nil && !removable
        return HStack(spacing: 8) {
            if let image = picture {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
                    .frame(width: single ? 96 : 72, height: single ? 96 : 72).clipShape(.rect(cornerRadius: 14))
                    .accessibilityLabel(file.url.lastPathComponent)
            } else {
                Image(systemName: "doc").font(.title2)
                VStack(alignment: .leading) {
                    Text(verbatim: file.url.lastPathComponent).lineLimit(1).truncationMode(.middle).frame(maxWidth: 176)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(file.bytes), countStyle: .file)).font(.caption).foregroundStyle(.secondary)
                }
            }
            if removable {
                Button("Remove \(file.url.lastPathComponent)", systemImage: "xmark.circle.fill") {
                    payload?.files.removeAll { $0.id == file.id }
                }.labelStyle(.iconOnly).tint(theme.secondaryText).frame(minWidth: 40, minHeight: 44)
            }
        }.padding(single ? 0 : 8).background(.quinary.opacity(single ? 0 : 1), in: RoundedRectangle(cornerRadius: 18))
    }
}

struct ShareFace: View {
    let recipient: ShareRecipient
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Group {
            if recipient.isGroup {
                GroupFaces(looks: Array(recipient.faces.prefix(2)), size: 30, ground: Theme(scheme).canvas)
            } else {
                BotAvatar(recipient.faces.first ?? .main, size: 46)
            }
        }.frame(width: 60, height: 60).accessibilityHidden(true)
    }
}
