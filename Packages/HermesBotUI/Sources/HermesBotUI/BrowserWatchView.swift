import HermesKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// Display size of the live browser watch surface.
public enum BrowserWatchDisplay: Equatable, Sendable {
    case collapsed, inline, fullScreen
}

/// Pure, value-typed snapshot of a chat's live browser watch state for rendering in `HermesBotUI`.
/// Carries only the latest in-memory JPEG bytes and safe display metadata (origin/title).
public struct BrowserWatchSnapshot: Equatable, Sendable {
    public let state: BrowserWatchState
    public let display: BrowserWatchDisplay
    public let origin: String
    public let title: String
    public let canTakeControl: Bool
    public let controlling: Bool
    public let frameID: String?
    public let jpegData: Data?
    public let viewportWidth: Int
    public let viewportHeight: Int
    public let isReconnecting: Bool
    public let isBusyAction: Bool
    public let inputError: String?

    public init(
        state: BrowserWatchState,
        display: BrowserWatchDisplay,
        origin: String = "",
        title: String = "",
        canTakeControl: Bool = false,
        controlling: Bool = false,
        frameID: String? = nil,
        jpegData: Data? = nil,
        viewportWidth: Int = 0,
        viewportHeight: Int = 0,
        isReconnecting: Bool = false,
        isBusyAction: Bool = false,
        inputError: String? = nil
    ) {
        self.state = state
        self.display = display
        self.origin = origin
        self.title = title
        self.canTakeControl = canTakeControl
        self.controlling = controlling
        self.frameID = frameID
        self.jpegData = jpegData
        self.viewportWidth = viewportWidth
        self.viewportHeight = viewportHeight
        self.isReconnecting = isReconnecting
        self.isBusyAction = isBusyAction
        self.inputError = inputError
    }

    public var isVisible: Bool { state != .idle && state != .unavailable }

    public var isLiveFrame: Bool {
        (state == .watching || state == .taking) && !isReconnecting && jpegData != nil
    }

    /// Clean host label from `origin` (e.g. `https://shop.example:8443` -> `shop.example`), or nil.
    public var hostLabel: String? {
        let trimmed = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed), let host = url.host, !host.isEmpty else {
            return nil
        }
        return host
    }

    /// Quiet primary heading shown in the pill and viewer header.
    public var heading: String {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanTitle.isEmpty { return cleanTitle }
        if let host = hostLabel { return host }
        return "Browser"
    }

    /// Secondary subtitle (host domain when distinct from heading, or current status).
    public var subtitle: String? {
        if controlling { return hostLabel.map { "\($0) · In control" } ?? "In control" }
        if state == .private { return "Private step" }
        if state == .busy { return "Browser is busy" }
        if isReconnecting { return "Reconnecting…" }
        if let host = hostLabel, host.caseInsensitiveCompare(heading) != .orderedSame { return host }
        return nil
    }

    /// Aspect ratio preserved across loading, private, busy, and live frames so chat never jumps.
    public var aspectRatio: CGFloat {
        guard viewportWidth > 0, viewportHeight > 0 else { return 4.0 / 3.0 }
        let ratio = CGFloat(viewportWidth) / CGFloat(viewportHeight)
        return min(max(ratio, 0.6), 2.2)
    }
}

/// Actions invoked by `BrowserWatchView`.
public struct BrowserWatchActions: Sendable {
    public let setDisplay: @MainActor @Sendable (BrowserWatchDisplay) -> Void
    public let takeControl: @MainActor @Sendable (_ force: Bool) -> Void
    public let handBack: @MainActor @Sendable () -> Void
    public let sendInput: @MainActor @Sendable (BrowserWatchInput) -> Void
    public let submitText: @MainActor @Sendable (_ text: String, _ pressEnter: Bool) async -> Bool
    public let back: @MainActor @Sendable () -> Void
    public let reload: @MainActor @Sendable () -> Void

    public init(
        setDisplay: @escaping @MainActor @Sendable (BrowserWatchDisplay) -> Void,
        takeControl: @escaping @MainActor @Sendable (_ force: Bool) -> Void,
        handBack: @escaping @MainActor @Sendable () -> Void,
        sendInput: @escaping @MainActor @Sendable (BrowserWatchInput) -> Void,
        submitText: @escaping @MainActor @Sendable (_ text: String, _ pressEnter: Bool) async -> Bool = { _, _ in true },
        back: @escaping @MainActor @Sendable () -> Void,
        reload: @escaping @MainActor @Sendable () -> Void
    ) {
        self.setDisplay = setDisplay
        self.takeControl = takeControl
        self.handBack = handBack
        self.sendInput = sendInput
        self.submitText = submitText
        self.back = back
        self.reload = reload
    }
}

/// Live narration and timing shown attached beneath `BrowserWatchView` while the bot works.
public struct BrowserWatchActivity: Equatable, Sendable {
    public let began: Date
    public let notes: [String]
    public let stopping: Bool

    public var latest: String? { notes.last }
    public var hasEarlier: Bool { notes.count > 1 }

    public init(began: Date, notes: [String] = [], stopping: Bool = false) {
        self.began = began
        self.notes = notes
        self.stopping = stopping
    }
}

/// Shared live browser watch and takeover surface for iPhone, iPad, and Mac.
/// Collapses to a quiet pill by default, expands inline inside the chat, and opens
/// full screen (`.fullScreenCover` on iOS, `.sheet` on Mac) for interactive takeover.
public struct BrowserWatchView: View {
    let snapshot: BrowserWatchSnapshot
    let actions: BrowserWatchActions
    let activity: BrowserWatchActivity?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tapPulse: (point: CGPoint, id: UUID)?

    public init(snapshot: BrowserWatchSnapshot, actions: BrowserWatchActions, activity: BrowserWatchActivity? = nil) {
        self.snapshot = snapshot
        self.actions = actions
        self.activity = activity
    }

    private var isFullScreen: Binding<Bool> {
        Binding(
            get: { snapshot.display == .fullScreen },
            set: { open in
                if !open && snapshot.display == .fullScreen {
                    actions.setDisplay(.inline)
                }
            }
        )
    }

    public var body: some View {
        let theme = Theme(scheme)
        // Keep a stable host container while fullScreen is open so a transient status dip never
        // tears down and re-presents the cover mid-takeover.
        VStack(alignment: .leading, spacing: 0) {
            if snapshot.isVisible {
                if snapshot.display == .inline || snapshot.display == .fullScreen {
                    inlineCard(theme)
                } else {
                    compactPill(theme)
                }
            }
        }
        #if os(iOS)
        .fullScreenCover(isPresented: isFullScreen) {
            BrowserWatchFullScreen(snapshot: snapshot, actions: actions, activity: activity)
        }
        #else
        .sheet(isPresented: isFullScreen) {
            BrowserWatchFullScreen(snapshot: snapshot, actions: actions, activity: activity)
                .frame(minWidth: 780, idealWidth: 960, minHeight: 620, idealHeight: 740)
        }
        #endif
    }

    private func compactPill(_ theme: Theme) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.25)) {
                actions.setDisplay(.inline)
            }
        } label: {
            HStack(spacing: 10) {
                statusDot(theme)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: snapshot.heading)
                        .font(.system(size: 14, weight: .medium))
                        .lineLimit(1)
                    if let subtitle = snapshot.subtitle {
                        Text(verbatim: subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(theme.secondaryText)
                            .lineLimit(1)
                    }
                }
                Text(snapshot.controlling ? "Control" : "Watch")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(snapshot.controlling ? Color.white : theme.text)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(snapshot.controlling ? theme.unread : theme.raised, in: Capsule())
                    .overlay {
                        if !snapshot.controlling {
                            Capsule().strokeBorder(theme.hairline, lineWidth: 1)
                        }
                    }
            }
            .padding(.leading, 14)
            .padding(.trailing, 7)
            .padding(.vertical, 7)
            .frame(minHeight: 44)
            .foregroundStyle(theme.text)
            .background(theme.bubble, in: RoundedRectangle(cornerRadius: 22))
            .overlay {
                RoundedRectangle(cornerRadius: 22).strokeBorder(theme.bubbleEdge, lineWidth: 1)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(snapshot.controlling ? "Open browser control for \(snapshot.heading)" : "Watch \(snapshot.heading)")
    }

    private func inlineCard(_ theme: Theme) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 7) {
                    statusDot(theme)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: snapshot.heading)
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(1)
                        if let subtitle = snapshot.subtitle {
                            Text(verbatim: subtitle)
                                .font(.system(size: 12))
                                .foregroundStyle(theme.secondaryText)
                                .lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 4)
                if snapshot.controlling {
                    actionPill("Hand back", prominent: true, theme: theme) {
                        actions.handBack()
                    }
                } else if snapshot.canTakeControl && snapshot.state != .busy && snapshot.state != .private {
                    actionPill("Take over", prominent: false, theme: theme) {
                        actions.takeControl(false)
                    }
                }
                iconControl("Minimize browser", "chevron.up", theme: theme) {
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.22)) {
                        actions.setDisplay(.collapsed)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            // Only tap-to-expand on the live frame (never wrap busy/private placeholder buttons).
            BrowserViewport(
                snapshot: snapshot,
                theme: theme,
                interactive: false,
                onTapLiveFrame: { actions.setDisplay(.fullScreen) },
                actions: actions,
                tapPulse: $tapPulse
            )
            .padding(.horizontal, 8)
            .padding(.bottom, 8)

            if let activity, !snapshot.controlling {
                BrowserWatchFooter(activity: activity, theme: theme)
            }
        }
        .foregroundStyle(theme.text)
        .background(theme.bubble, in: RoundedRectangle(cornerRadius: 20))
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .overlay {
            RoundedRectangle(cornerRadius: 20).strokeBorder(theme.bubbleEdge, lineWidth: 1)
        }
    }

    @ViewBuilder
    private func statusDot(_ theme: Theme) -> some View {
        if snapshot.controlling {
            Circle().fill(theme.unread).frame(width: 8, height: 8)
                .accessibilityLabel("In control")
        } else if snapshot.state == .private {
            Image(systemName: "lock.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.secondaryText)
        } else if snapshot.state == .busy {
            Image(systemName: "eye.slash")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(theme.secondaryText)
        } else if snapshot.isLiveFrame {
            Circle().fill(Color.green).frame(width: 8, height: 8)
                .accessibilityLabel("Live")
        } else {
            Image(systemName: "globe")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(theme.secondaryText)
        }
    }

    private func actionPill(_ title: String, prominent: Bool, theme: Theme, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(prominent ? Color.white : theme.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(prominent ? theme.unread : theme.raised, in: Capsule())
                .overlay {
                    if !prominent {
                        Capsule().strokeBorder(theme.hairline, lineWidth: 1)
                    }
                }
        }
        .buttonStyle(.plain)
        .disabled(snapshot.isBusyAction)
    }

    private func iconControl(_ label: String, _ icon: String, theme: Theme, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 30, height: 30)
                .background(theme.raised, in: Circle())
                .overlay { Circle().strokeBorder(theme.hairline, lineWidth: 1) }
                .frame(minWidth: 36, minHeight: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Attached live narration and elapsed clock rendered directly below the browser frame.
private struct BrowserWatchFooter: View {
    let activity: BrowserWatchActivity
    let theme: Theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false

    private var caption: String? {
        if activity.stopping { return "Stopping…" }
        return activity.latest
    }

    private var canExpand: Bool {
        guard !activity.stopping else { return false }
        if activity.hasEarlier { return true }
        guard let latest = activity.latest else { return false }
        return latest.count > 90 || latest.components(separatedBy: .newlines).count > 3
    }

    var body: some View {
        TimelineView(.periodic(from: activity.began, by: 1)) { tick in
            let seconds = max(0, Int(tick.date.timeIntervalSince(activity.began)))
            VStack(alignment: .leading, spacing: 8) {
                if canExpand {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) { expanded.toggle() }
                    } label: {
                        row(seconds: seconds, showChevron: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                } else {
                    row(seconds: seconds, showChevron: false)
                }

                if expanded, activity.hasEarlier {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(activity.notes.dropLast().enumerated()), id: \.offset) { _, note in
                            HStack(alignment: .top, spacing: 8) {
                                Circle()
                                    .fill(theme.secondaryText.opacity(0.45))
                                    .frame(width: 4, height: 4)
                                    .padding(.top, 6)
                                Text(verbatim: note)
                                    .font(.system(size: 12))
                                    .foregroundStyle(theme.secondaryText.opacity(0.85))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.top, 6)
                    .overlay(alignment: .top) {
                        Rectangle().fill(theme.hairline.opacity(0.6)).frame(height: 0.5)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.canvas.opacity(0.22))
            .overlay(alignment: .top) {
                Rectangle().fill(theme.hairline).frame(height: 0.5)
            }
        }
        .onChange(of: activity.began) { expanded = false }
    }

    private func row(seconds: Int, showChevron: Bool) -> some View {
        HStack(alignment: .top, spacing: 9) {
            if !activity.stopping {
                FaceAttention { active in
                    TypingDots(moving: active && !reduceMotion)
                }
                .padding(.top, 5)
            }
            if let caption {
                Text(verbatim: caption)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondaryText)
                    .lineLimit(expanded ? nil : 3)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 0)
            }
            if seconds >= 5 || showChevron {
                HStack(spacing: 4) {
                    if seconds >= 5 && !activity.stopping {
                        Text(verbatim: WorkProgress.elapsed(seconds))
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundStyle(theme.secondaryText.opacity(0.8))
                    }
                    if showChevron {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(theme.secondaryText.opacity(0.8))
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                    }
                }
                .padding(.top, 2)
            }
        }
        .contentShape(Rectangle())
    }
}

/// Full-screen interactive watch & takeover sheet/cover.
private struct BrowserWatchFullScreen: View {
    let snapshot: BrowserWatchSnapshot
    let actions: BrowserWatchActions
    let activity: BrowserWatchActivity?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draftText = ""
    @State private var sendingText = false
    @State private var tapPulse: (point: CGPoint, id: UUID)?
    @FocusState private var typingFocused: Bool
    #if os(macOS)
    @FocusState private var viewportFocused: Bool
    #endif

    var body: some View {
        let theme = Theme(scheme)
        VStack(spacing: 10) {
            header(theme)
            if let activity, !snapshot.controlling, (activity.stopping || activity.latest != nil) {
                HStack(spacing: 8) {
                    if !activity.stopping {
                        FaceAttention { active in
                            TypingDots(moving: active && !reduceMotion)
                        }
                    }
                    Text(verbatim: activity.stopping ? "Stopping…" : (activity.latest ?? ""))
                        .font(.system(size: 12.5))
                        .foregroundStyle(theme.secondaryText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(theme.bubble, in: RoundedRectangle(cornerRadius: 12))
            }
            Spacer(minLength: 0)
            viewportContent(theme)
                .layoutPriority(1)
            Spacer(minLength: 0)
            if snapshot.controlling {
                inputBar(theme)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(theme.text)
        .background(theme.canvas.ignoresSafeArea())
    }

    @ViewBuilder
    private func viewportContent(_ theme: Theme) -> some View {
        let view = BrowserViewport(
            snapshot: snapshot,
            theme: theme,
            interactive: snapshot.controlling,
            onTapLiveFrame: nil,
            actions: actions,
            tapPulse: $tapPulse
        )
        #if os(macOS)
        view
            .focusable()
            .focused($viewportFocused)
            .focusEffectDisabled()
            .onTapGesture {
                if snapshot.controlling { viewportFocused = true }
            }
            .onKeyPress { press in
                guard snapshot.controlling, !typingFocused else { return .ignored }
                if let mapped = Self.mapKey(press.key) {
                    actions.sendInput(.key(mapped))
                    return .handled
                }
                return .ignored
            }
        #else
        view
        #endif
    }

    private func header(_ theme: Theme) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                if snapshot.controlling {
                    Circle().fill(theme.unread).frame(width: 8, height: 8)
                } else if snapshot.isLiveFrame {
                    Circle().fill(Color.green).frame(width: 8, height: 8)
                } else {
                    Image(systemName: snapshot.state == .private ? "lock.fill" : "globe")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.secondaryText)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: snapshot.heading)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                    if let subtitle = snapshot.subtitle {
                        Text(verbatim: subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(theme.secondaryText)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 6)

            #if os(macOS)
            if snapshot.controlling {
                navIcon("Back", "chevron.left", theme: theme) { actions.back() }
                navIcon("Reload", "arrow.clockwise", theme: theme) { actions.reload() }
            }
            #endif

            if snapshot.controlling {
                Button {
                    typingFocused = false
                    actions.handBack()
                } label: {
                    Text("Hand back")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(theme.unread, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(snapshot.isBusyAction)
            } else if snapshot.canTakeControl && snapshot.state != .busy && snapshot.state != .private {
                Button {
                    actions.takeControl(false)
                } label: {
                    Text("Take over")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.text)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(theme.raised, in: Capsule())
                        .overlay { Capsule().strokeBorder(theme.hairline, lineWidth: 1) }
                }
                .buttonStyle(.plain)
                .disabled(snapshot.isBusyAction)
            }

            Button {
                typingFocused = false
                actions.setDisplay(.inline)
            } label: {
                Text("Done")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.text)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(theme.raised, in: Capsule())
                    .overlay { Capsule().strokeBorder(theme.hairline, lineWidth: 1) }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Return to chat")
        }
    }

    private func navIcon(_ label: String, _ icon: String, theme: Theme, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 32, height: 32)
                .background(theme.raised, in: Circle())
                .overlay { Circle().strokeBorder(theme.hairline, lineWidth: 1) }
                .frame(minWidth: 36, minHeight: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(snapshot.isBusyAction)
        .accessibilityLabel(label)
    }

    private func inputBar(_ theme: Theme) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = snapshot.inputError, !error.isEmpty {
                Text(verbatim: error)
                    .font(.system(size: 12))
                    .foregroundStyle(theme.secondaryText)
            }
            HStack(spacing: 8) {
                TextField("Type into page…", text: $draftText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($typingFocused)
                    .autocorrectionDisabled(true)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(theme.composer, in: RoundedRectangle(cornerRadius: 12))
                    .overlay {
                        RoundedRectangle(cornerRadius: 12).strokeBorder(theme.hairline, lineWidth: 1)
                    }
                    .onSubmit { sendDraft(pressEnter: true) }

                Button {
                    sendDraft(pressEnter: false)
                } label: {
                    Text("Type")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(draftText.isEmpty ? theme.secondaryText : Color.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(draftText.isEmpty ? theme.raised : theme.unread, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(draftText.isEmpty || sendingText || snapshot.isBusyAction)
            }

            HStack(spacing: 6) {
                #if os(iOS)
                navIcon("Back", "chevron.left", theme: theme) { actions.back() }
                navIcon("Reload", "arrow.clockwise", theme: theme) { actions.reload() }
                #endif
                keyButton("Return", key: .enter, theme: theme)
                keyButton("Tab", key: .tab, theme: theme)
                keyButton("⌫", key: .backspace, theme: theme, accessibility: "Backspace")
                keyButton("Esc", key: .escape, theme: theme, accessibility: "Escape")
                Spacer(minLength: 4)
                keyButton("↑", key: .arrowUp, theme: theme, accessibility: "Up")
                keyButton("↓", key: .arrowDown, theme: theme, accessibility: "Down")
            }
        }
        .padding(.top, 4)
    }

    private func sendDraft(pressEnter: Bool) {
        let text = draftText
        guard !text.isEmpty || pressEnter, !sendingText else { return }
        sendingText = true
        Task {
            let ok = await actions.submitText(text, pressEnter)
            sendingText = false
            if ok && draftText == text {
                draftText = ""
            }
        }
    }

    private func keyButton(_ label: String, key: BrowserWatchKey, theme: Theme, accessibility: String? = nil) -> some View {
        Button {
            actions.sendInput(.key(key))
        } label: {
            Text(label)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(theme.text)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(theme.raised, in: Capsule())
                .overlay { Capsule().strokeBorder(theme.hairline, lineWidth: 1) }
        }
        .buttonStyle(.plain)
        .disabled(snapshot.isBusyAction)
        .accessibilityLabel(accessibility ?? label)
    }

    #if os(macOS)
    private static func mapKey(_ key: KeyEquivalent) -> BrowserWatchKey? {
        switch key {
        case .return: return .enter
        case .delete: return .backspace
        case .tab: return .tab
        case .escape: return .escape
        case .upArrow: return .arrowUp
        case .downArrow: return .arrowDown
        case .leftArrow: return .arrowLeft
        case .rightArrow: return .arrowRight
        default: return nil
        }
    }
    #endif
}

/// Renders the live JPEG frame or quiet privacy/busy/reconnecting placeholder at a stable aspect ratio.
private struct BrowserViewport: View {
    let snapshot: BrowserWatchSnapshot
    let theme: Theme
    let interactive: Bool
    let onTapLiveFrame: (() -> Void)?
    let actions: BrowserWatchActions
    @Binding var tapPulse: (point: CGPoint, id: UUID)?
    @State private var lastScrollTranslation: CGSize = .zero
    @State private var lastScrollAt: ContinuousClock.Instant = .now - .seconds(1)

    var body: some View {
        Group {
            if snapshot.isLiveFrame, let data = snapshot.jpegData, let image = Self.decodeImage(data) {
                image
                    .resizable()
                    .aspectRatio(snapshot.aspectRatio, contentMode: .fit)
                    .overlay {
                        if interactive {
                            GeometryReader { proxy in
                                let size = proxy.size
                                Color.clear
                                    .contentShape(Rectangle())
                                    .gesture(
                                        SpatialTapGesture()
                                            .onEnded { value in
                                                guard size.width > 1, size.height > 1 else { return }
                                                let nx = min(max(Double(value.location.x / size.width), 0), 1)
                                                let ny = min(max(Double(value.location.y / size.height), 0), 1)
                                                actions.sendInput(.tap(x: nx, y: ny))
                                                let id = UUID()
                                                tapPulse = (value.location, id)
                                                Task {
                                                    try? await Task.sleep(for: .milliseconds(320))
                                                    if tapPulse?.id == id { tapPulse = nil }
                                                }
                                            }
                                    )
                                    .simultaneousGesture(
                                        DragGesture(minimumDistance: 18)
                                            .onChanged { value in
                                                guard size.width > 1, size.height > 1 else { return }
                                                let dx = value.translation.width - lastScrollTranslation.width
                                                let dy = value.translation.height - lastScrollTranslation.height
                                                let now = ContinuousClock.now
                                                guard (abs(dx) >= 20 || abs(dy) >= 20),
                                                      now - lastScrollAt >= .milliseconds(80) else { return }
                                                lastScrollTranslation = value.translation
                                                lastScrollAt = now
                                                let scale: Double = if snapshot.viewportWidth > 0 {
                                                    min(max(Double(snapshot.viewportWidth) / Double(size.width), 0.5), 4.0)
                                                } else {
                                                    2.0
                                                }
                                                let nx = min(max(Double(value.startLocation.x / size.width), 0), 1)
                                                let ny = min(max(Double(value.startLocation.y / size.height), 0), 1)
                                                // Natural scrolling scaled to page pixels.
                                                actions.sendInput(.scroll(
                                                    x: nx, y: ny,
                                                    dx: Double(-dx) * scale,
                                                    dy: Double(-dy) * scale
                                                ))
                                            }
                                            .onEnded { _ in
                                                lastScrollTranslation = .zero
                                            }
                                    )
                                if let pulse = tapPulse {
                                    Circle()
                                        .strokeBorder(theme.unread, lineWidth: 2)
                                        .background(Circle().fill(theme.unread.opacity(0.18)))
                                        .frame(width: 26, height: 26)
                                        .position(pulse.point)
                                        .allowsHitTesting(false)
                                }
                            }
                        } else if let onTapLiveFrame {
                            Button(action: onTapLiveFrame) {
                                Color.clear.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Open full screen browser viewer")
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 13))
                    .overlay {
                        RoundedRectangle(cornerRadius: 13)
                            .strokeBorder(interactive ? theme.unread.opacity(0.55) : theme.bubbleEdge, lineWidth: interactive ? 1.5 : 1)
                    }
            } else {
                RoundedRectangle(cornerRadius: 13)
                    .fill(theme.raised)
                    .aspectRatio(snapshot.aspectRatio, contentMode: .fit)
                    .overlay {
                        VStack(spacing: 8) {
                            if snapshot.state == .private {
                                Image(systemName: "lock.fill")
                                    .font(.title2)
                                    .foregroundStyle(theme.secondaryText)
                                if snapshot.canTakeControl {
                                    Text("Private step")
                                        .font(.system(size: 14, weight: .semibold))
                                    Button {
                                        actions.takeControl(false)
                                    } label: {
                                        Text("Take over")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(Color.white)
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 7)
                                            .background(theme.unread, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(snapshot.isBusyAction)
                                    .padding(.top, 2)
                                } else {
                                    Text("Private step in progress")
                                        .font(.system(size: 14, weight: .semibold))
                                    Text("Preview resumes automatically")
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(theme.secondaryText)
                                }
                            } else if snapshot.state == .busy {
                                Image(systemName: "eye.slash")
                                    .font(.title2)
                                    .foregroundStyle(theme.secondaryText)
                                Text("Browser is busy")
                                    .font(.system(size: 14, weight: .semibold))
                                if snapshot.canTakeControl {
                                    Button {
                                        actions.takeControl(true)
                                    } label: {
                                        Text("Take over here")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(Color.white)
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 7)
                                            .background(theme.unread, in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(snapshot.isBusyAction)
                                    .padding(.top, 2)
                                }
                            } else if snapshot.isReconnecting {
                                Image(systemName: "wifi.slash")
                                    .font(.title2)
                                    .foregroundStyle(theme.secondaryText)
                                Text("Reconnecting…")
                                    .font(.system(size: 14, weight: .medium))
                            } else {
                                ProgressView()
                                Text("Opening preview…")
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(theme.secondaryText)
                            }
                        }
                        .multilineTextAlignment(.center)
                        .padding(16)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 13).strokeBorder(theme.bubbleEdge, lineWidth: 1)
                    }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private static func decodeImage(_ data: Data) -> Image? {
        #if canImport(UIKit)
        guard let uiImage = UIImage(data: data) else { return nil }
        return Image(uiImage: uiImage)
        #elseif canImport(AppKit)
        guard let nsImage = NSImage(data: data) else { return nil }
        return Image(nsImage: nsImage)
        #else
        return nil
        #endif
    }
}
