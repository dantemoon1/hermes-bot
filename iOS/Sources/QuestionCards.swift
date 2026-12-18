import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// What a bot asks mid-answer, as a card in its chat: leave to run a command or reach a
/// folder or site, a secret, a password, or questions with choices. Nothing is answered
/// until the person taps.
struct QuestionCard: View {
    let asked: ChatQuestions.Asked
    let target: ChatTarget
    let chat: ChatModel
    let gatewayName: String
    /// The bot's face, for "Requested by"; none in a regular chat.
    var look: AvatarLook? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        Group {
            switch asked.question.kind {
            case .approval(let approval): approvalCard(approval, theme)
            case .secret(let name, let prompt): valueCard(symbol: "lock", title: "Secret value", subject: name.isEmpty ? "(no name given)" : name, says: prompt, field: "Value", theme)
            case .sudo(let command): valueCard(symbol: "key", title: "Admin password for \(gatewayName)", subject: command.isEmpty ? "(no command given)" : command, says: nil, field: "Password", theme)
            case .clarify(let clarify): ClarifyCard(asked: asked, clarify: clarify, target: target, questions: chat.questions)
            case .checkoutCVC(let origin, let label, let summary):
                CheckoutCVCCard(asked: asked, origin: origin, label: label, summary: summary) { answer($0) }
            case .vaultSaveLogin(let origin, let site):
                VaultSaveLoginCard(asked: asked, origin: origin, site: site) { answer($0) }
            case .vaultCode(let site, let hint):
                VaultCodeCard(asked: asked, site: site, hint: hint) { answer($0) }
            case .connection(let connection):
                ConnectionCard(asked: asked, connection: connection, target: target, look: look, gatewayName: gatewayName,
                               mayAct: { chat.questions.mayAct(asked.instance) },
                               retry: { chat.questions.retry(asked.instance, row: $0, for: target) },
                               opened: { chat.questions.opened(asked.instance, row: $0) },
                               askedFields: chat.questions.fields(of: connection.opID),
                               draft: { chat.questions.draft(of: connection.opID, row: $0, field: $1) },
                               setDraft: { chat.questions.setDraft($2, of: connection.opID, row: $0, field: $1) },
                               clearDrafts: { chat.questions.clearDrafts(of: connection.opID, row: $0) }) { chat.questions.respond(asked.instance, with: $0, for: target) }
            }
        }
        .onAppear { chat.questions.shown(asked.instance) }
        .disabled(asked.state != .open)
        .opacity(asked.state == .open ? 1 : 0.6)
    }

    // MARK: Leave

    private func approvalCard(_ approval: Approval, _ theme: Theme) -> some View {
        let subject = switch approval.subject {
        case .command(let command): command.isEmpty ? "(no command given)" : command
        case .folder(let path, _): path
        case .site(let host, _): host
        }
        let isCommand = if case .command = approval.subject { true } else { false }
        return Card(theme) {
            header(symbol(approval), title(approval), theme)
            well(subject, oneLine: !isCommand, theme)
            if let risk = approval.risk { note("exclamationmark.triangle", risk, theme) }
            if let description = approval.description, description != subject { says(description, theme) }
            if let problem = asked.problem { note("exclamationmark.circle", problem, theme) }
            HStack(spacing: 8) {
                if approval.choices.contains(.deny) {
                    CardButton("Deny", theme: theme) { answer(.approval(.deny)) }
                }
                if approval.choices.contains(.always) {
                    CardButton("Always", theme: theme) { answer(.approval(.always)) }
                }
                if approval.choices.contains(.once) {
                    CardButton("Allow once", isPrimary: true, theme: theme) { answer(.approval(.once)) }
                }
            }
            .padding(.top, 2)
        }
    }

    private func symbol(_ approval: Approval) -> String {
        switch approval.subject {
        case .command: "apple.terminal"
        case .folder: "folder"
        case .site: "globe"
        }
    }

    /// Said by the app, from what kind of request it is, never by the bot.
    private func title(_ approval: Approval) -> String {
        switch approval.subject {
        case .command: "Run a command"
        case .folder(_, let canWrite): canWrite == true ? "Read and write folder" : canWrite == false ? "Read folder" : "Use folder"
        case .site: "Connect to site"
        }
    }

    // MARK: A secret or a password

    private func valueCard(symbol: String, title: String, subject: String, says words: String?, field: String, _ theme: Theme) -> some View {
        ValueCard(asked: asked, symbol: symbol, title: title, subject: subject, says: words, field: field, speaker: target.speakerTitle, theme: theme) { answer($0) }
    }

    @discardableResult
    private func answer(_ answer: QuestionAnswer) -> Bool {
        chat.questions.answer(asked.instance, with: answer, for: target)
    }

    // MARK: Parts

    private func header(_ symbol: String, _ title: String, _ theme: Theme) -> some View {
        CardHeader(symbol: symbol, title: title, waits: asked.question.waits, since: asked.asked, theme: theme)
    }

    private func well(_ text: String, oneLine: Bool, _ theme: Theme) -> some View {
        CardWell(text: text, oneLine: oneLine, theme: theme)
    }

    private func note(_ symbol: String, _ text: String, _ theme: Theme) -> some View {
        Label { Text(verbatim: ShownText.visible(text, oneLine: false, prose: true)) } icon: { Image(systemName: symbol) }
            .font(.system(size: 14))
            .foregroundStyle(theme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func says(_ words: String, _ theme: Theme) -> some View {
        (Text(verbatim: "\(target.speakerTitle) says: ").fontWeight(.medium) + Text(verbatim: "“\(ShownText.visible(words, oneLine: false, prose: true))”"))
            .font(.system(size: 14))
            .foregroundStyle(theme.secondaryText)
            .lineLimit(4)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The frame every card shares: the bubble's look, at its width.
typealias Card<Content: View> = ReplySurface<Content>

struct CardHeader: View {
    let symbol: String
    let title: String
    let waits: Duration?
    let since: Date
    /// When the gateway stops waiting, where it says so outright (a connection card).
    var until: Date? = nil
    let theme: Theme

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(theme.secondaryText)
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(theme.text)
            Spacer(minLength: 8)
            if let until = until ?? waits.map({ since.addingTimeInterval(TimeInterval($0.components.seconds)) }) {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let seconds = until.timeIntervalSince(context.date).rounded(.up)
                    let left = seconds.isFinite ? Int(min(max(seconds, 0), 359_999)) : 0
                    Text(left >= 60 ? "\(left / 60)m \(left % 60)s" : "\(left)s")
                        .font(.system(size: 13).monospacedDigit())
                        .foregroundStyle(theme.secondaryText)
                }
            }
        }
    }
}

/// What a question is about, exactly as the gateway gave it, in code type.
struct CardWell: View {
    let text: String
    let oneLine: Bool
    let theme: Theme

    var body: some View {
        ScrollView(oneLine ? .horizontal : .vertical, showsIndicators: false) {
            Text(verbatim: ShownText.visible(text, oneLine: oneLine))
                .font(.system(size: 14, design: .monospaced))
                .foregroundStyle(theme.text)
                .textSelection(.enabled)
                .frame(maxWidth: oneLine ? nil : .infinity, alignment: .leading)
                .padding(10)
        }
        .frame(maxHeight: 180)
        .fixedSize(horizontal: false, vertical: true)
        .background(theme.codeBlock, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.bubbleEdge))
    }
}

struct CardButton: View {
    let title: String
    var isPrimary = false
    let theme: Theme
    let action: () -> Void

    init(_ title: String, isPrimary: Bool = false, theme: Theme, action: @escaping () -> Void) {
        self.title = title
        self.isPrimary = isPrimary
        self.theme = theme
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(isPrimary ? theme.canvas : theme.text)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .background(isPrimary ? theme.text : theme.raised, in: Capsule())
                .overlay(Capsule().strokeBorder(theme.hairline.opacity(isPrimary ? 0 : 1)))
        }
        .buttonStyle(.plain)
    }
}

/// A value typed for the bot: a secret for its settings, or the password for sudo. It is
/// kept only in this field, and emptied when it is sent, skipped or goes.
private struct ValueCard: View {
    let asked: ChatQuestions.Asked
    let symbol: String
    let title: String
    let subject: String
    let says: String?
    let field: String
    let speaker: String
    let theme: Theme
    let answer: (QuestionAnswer) -> Bool
    @State private var value = ""

    var body: some View {
        Card(theme) {
            CardHeader(symbol: symbol, title: title, waits: asked.question.waits, since: asked.asked, theme: theme)
            CardWell(text: subject, oneLine: symbol == "lock", theme: theme)
            if let says, !says.isEmpty {
                (Text(verbatim: "\(speaker) says: ").fontWeight(.medium) + Text(verbatim: "“\(ShownText.visible(says, oneLine: false, prose: true))”"))
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(4)
            }
            if let problem = asked.problem {
                Label(problem, systemImage: "exclamationmark.circle")
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondaryText)
            }
            // A key pasted may be looked at; a password may not.
            SecretField(placeholder: field, value: $value, canReveal: symbol == "lock", theme: theme)
                .padding(.horizontal, 12)
                .frame(height: 44)
                .background(theme.composer, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.hairline))
            HStack(spacing: 8) {
                CardButton("Skip", theme: theme) { if answer(.skipped) { value = "" } }
                CardButton("Submit", isPrimary: true, theme: theme) { if answer(.value(value)) { value = "" } }
                    .disabled(value.isEmpty)
                    .opacity(value.isEmpty ? 0.5 : 1)
            }
        }
        .onDisappear { value = "" }
    }
}

/// A one-time card security code the merchant asked for. The code is typed in a sheet and
/// goes straight into the answer: it is never kept, logged or shown again here.
private struct CheckoutCVCCard: View {
    let asked: ChatQuestions.Asked
    let origin: String
    let label: String
    let summary: String
    let answer: (QuestionAnswer) -> Bool
    @State private var entering = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        Card(theme) {
            CardHeader(symbol: "creditcard.and.123", title: "Security code needed",
                       waits: asked.question.waits, since: asked.asked, theme: theme)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: label)
                    .font(.system(size: 16))
                    .foregroundStyle(theme.text)
                Text(verbatim: ShownText.visible(summary, oneLine: true))
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondaryText)
                Text(verbatim: ShownText.visible(origin, oneLine: true))
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let problem = asked.problem {
                Label(problem, systemImage: "exclamationmark.circle")
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondaryText)
            }
            HStack(spacing: 8) {
                CardButton("Cancel", theme: theme) { _ = answer(.skipped) }
                CardButton("Enter code", isPrimary: true, theme: theme) { entering = true }
            }
        }
        .sheet(isPresented: $entering) {
            CheckoutCVCSheet(merchantOrigin: origin, cardLabel: label, cardSummary: summary,
                             onSubmit: { code in
                                 entering = false
                                 _ = answer(.value(code))
                             },
                             onCancel: { entering = false })
        }
    }
}

/// A login the browser vault will save for a site. It is typed in a sheet and goes straight
/// into the answer: it is never kept, logged or shown again here.
private struct VaultSaveLoginCard: View {
    let asked: ChatQuestions.Asked
    let origin: String
    let site: String
    let answer: (QuestionAnswer) -> Bool
    @State private var entering = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        Card(theme) {
            CardHeader(symbol: "key.fill", title: "Sign in",
                       waits: asked.question.waits, since: asked.asked, theme: theme)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: ShownText.visible(site, oneLine: true))
                    .font(.system(size: 16))
                    .foregroundStyle(theme.text)
                Text(verbatim: ShownText.visible(origin, oneLine: true))
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let problem = asked.problem {
                Label(problem, systemImage: "exclamationmark.circle")
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondaryText)
            }
            HStack(spacing: 8) {
                CardButton("Skip", theme: theme) { _ = answer(.vaultSaveLogin(nil)) }
                CardButton("Sign in", isPrimary: true, theme: theme) { entering = true }
            }
        }
        .sheet(isPresented: $entering) {
            VaultSaveLoginSheet(origin: origin, site: site,
                                onSubmit: { identifier, password in
                                    entering = false
                                    _ = answer(.vaultSaveLogin(VaultLoginCredentials(identifier: identifier,
                                                                                     password: password)))
                                },
                                onCancel: { entering = false })
        }
    }
}

/// A one-time code a site has just sent. It is typed in a sheet and goes straight into the
/// answer: it is never kept, logged or shown again here.
private struct VaultCodeCard: View {
    let asked: ChatQuestions.Asked
    let site: String
    let hint: String
    let answer: (QuestionAnswer) -> Bool
    @State private var entering = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        Card(theme) {
            CardHeader(symbol: "lock.shield", title: "Verification code",
                       waits: asked.question.waits, since: asked.asked, theme: theme)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: ShownText.visible(site, oneLine: true))
                    .font(.system(size: 16))
                    .foregroundStyle(theme.text)
                if !hint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(verbatim: ShownText.visible(hint, oneLine: true))
                        .font(.system(size: 14))
                        .foregroundStyle(theme.secondaryText)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let problem = asked.problem {
                Label(problem, systemImage: "exclamationmark.circle")
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondaryText)
            }
            HStack(spacing: 8) {
                CardButton("Skip", theme: theme) { _ = answer(.vaultCode(nil)) }
                CardButton("Enter code", isPrimary: true, theme: theme) { entering = true }
            }
        }
        .sheet(isPresented: $entering) {
            VaultCodeSheet(site: site, hint: hint,
                           onSubmit: { code in
                               entering = false
                               _ = answer(.vaultCode(code))
                           },
                           onCancel: { entering = false })
        }
    }
}

/// Questions with choices, one at a time, as the reference shows them: lettered rows in
/// a card. A tap answers a question that takes one answer; one that takes several has
/// Done. The message box takes a typed answer meanwhile.
private struct ClarifyCard: View {
    let asked: ChatQuestions.Asked
    let clarify: Clarify
    let target: ChatTarget
    let questions: ChatQuestions
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        let progress = questions.progress(of: asked)
        let place = min(progress.place, clarify.questions.count - 1)
        let question = clarify.questions[place]
        let picked = progress.picked[question.id, default: []]
        Card(theme) {
            HStack {
                Text(verbatim: "\(target.speakerTitle) asks")
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondaryText)
                Spacer()
                if clarify.questions.count > 1 {
                    Text("\(place + 1)/\(clarify.questions.count)")
                        .font(.system(size: 14).monospacedDigit())
                        .foregroundStyle(theme.secondaryText)
                }
            }
            Text(verbatim: ShownText.visible(question.text, oneLine: false, prose: true))
                .font(.system(size: 17))
                .foregroundStyle(theme.text)
                .fixedSize(horizontal: false, vertical: true)
            if !question.choices.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(question.choices.enumerated()), id: \.offset) { index, choice in
                        Button {
                            guard questions.toggle(index, in: asked.instance) else { return }
                            if !question.multiSelect { questions.answerShowing(with: "", for: target) }
                        } label: {
                            HStack(spacing: 12) {
                                Text(verbatim: letter(index))
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(picked.contains(index) ? theme.canvas : theme.secondaryText)
                                    .frame(width: 24, height: 24)
                                    .background(picked.contains(index) ? theme.text : theme.surface, in: RoundedRectangle(cornerRadius: 6))
                                Text(verbatim: ShownText.visible(choice, oneLine: false, prose: true))
                                    .font(.system(size: 17))
                                    .foregroundStyle(theme.text)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 12)
                            .frame(minHeight: 48)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(picked.contains(index) ? .isSelected : [])
                        if index < question.choices.count - 1 {
                            Rectangle().fill(theme.hairline).frame(height: 1)
                        }
                    }
                }
                .background(theme.raised, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.hairline))
            }
            if let problem = asked.problem {
                Label(problem, systemImage: "exclamationmark.circle")
                    .font(.system(size: 14))
                    .foregroundStyle(theme.secondaryText)
            }
            HStack(spacing: 8) {
                CardButton("Skip", theme: theme) { questions.answer(asked.instance, with: .skipped, for: target) }
                if question.multiSelect {
                    CardButton("Done", isPrimary: true, theme: theme) { questions.answerShowing(with: "", for: target) }
                        .disabled(picked.isEmpty)
                        .opacity(picked.isEmpty ? 0.5 : 1)
                }
            }
        }
    }

    private func letter(_ index: Int) -> String {
        index < 26 ? String(UnicodeScalar(UInt8(65 + index))) : "\(index + 1)"
    }
}

/// What is left of a question once it is over: one centred grey line among the messages.
struct QuestionLine: View {
    let asked: ChatQuestions.Asked
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if case .settled(let ending) = asked.state {
            HStack(spacing: 5) {
                switch ending.mark {
                case .allowed: Image(systemName: "checkmark")
                case .denied: Image(systemName: "xmark")
                case .timedOut: Image(systemName: "clock")
                case .none: EmptyView()
                }
                Text(verbatim: ShownText.visible(ending.text, oneLine: true, prose: true))
                    .lineLimit(1)
                if let detail = ending.detail {
                    Text("·")
                    Text(verbatim: ShownText.visible(detail, oneLine: true))
                        .font(.system(size: 12.5, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let quote = ending.quote {
                    Text(verbatim: "— “\(ShownText.visible(quote, oneLine: true, prose: true))”")
                        .lineLimit(1)
                }
            }
            .font(.system(size: 13))
            .foregroundStyle(Theme(scheme).secondaryText)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 2)
        }
    }
}
