import AppKit
import HermesBotUI
import SwiftUI

/// Asks, once, for a star on GitHub (after T3 Code's own prompt). After more than five
/// messages sent, at most once per run of the app, and only once the person has left the
/// app alone for 30 seconds while it is in front, so it never comes up mid-typing. Answered
/// either way, it never comes back. Kept on this Mac only: it is about the app, not a bot.
@MainActor
@Observable
final class StarPrompt {
    static let shared = StarPrompt(
        defaults: .standard,
        // Not in `swift test` or a plain `swift run`, whose sends would count on this Mac.
        // `HERMES_BOT_STAR_PROMPT=now` shows it at once, for screenshots.
        isEnabled: Bundle.main.bundleURL.pathExtension == "app" || ProcessInfo.processInfo.environment["HERMES_BOT_STAR_PROMPT"] != nil,
        showsNow: ProcessInfo.processInfo.environment["HERMES_BOT_STAR_PROMPT"] == "now"
    )

    static let repository = URL(string: "https://github.com/dantemoon1/hermes-bot")!
    static let sentKey = "starPrompt.sent"
    static let answeredKey = "starPrompt.answered"
    static let messagesBeforeAsking = 5

    /// The card is up.
    private(set) var isShowing = false

    private let defaults: UserDefaults
    private let isEnabled: Bool
    private let idle: Duration
    private let isInFront: @MainActor () -> Bool
    private var askedThisRun = false
    private var lastActivity = ContinuousClock.now
    private var monitor: Any?
    private var activation: (any NSObjectProtocol)?
    private var waiting: Task<Void, Never>?

    init(
        defaults: UserDefaults,
        isEnabled: Bool,
        showsNow: Bool = false,
        idle: Duration = .seconds(30),
        isInFront: @escaping @MainActor () -> Bool = { NSApp.isActive && NSApp.keyWindow != nil }
    ) {
        self.defaults = defaults
        self.isEnabled = isEnabled
        self.idle = showsNow ? .zero : idle
        self.isInFront = isInFront
        if showsNow {
            askedThisRun = true
            Task { @MainActor in self.waitForIdle() }
        }
    }

    /// A message of the person's has gone to a bot.
    func messageSent() {
        guard isEnabled, !askedThisRun, !defaults.bool(forKey: Self.answeredKey) else { return }
        let sent = defaults.integer(forKey: Self.sentKey) + 1
        defaults.set(sent, forKey: Self.sentKey)
        guard sent > Self.messagesBeforeAsking else { return }
        askedThisRun = true
        waitForIdle()
    }

    /// Star on GitHub: the repository opens in the browser, and the card goes for good.
    func star(opening open: (URL) -> Void) {
        answer()
        open(Self.repository)
    }

    /// No Thanks: the card goes for good.
    func answer() {
        defaults.set(true, forKey: Self.answeredKey)
        isShowing = false
        stopWaiting()
    }

    private func waitForIdle() {
        lastActivity = .now
        // Only what reaches this app counts: typing in another app is not using this one,
        // and bringing this one to the front starts the wait again.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]) { [weak self] event in
            // Local monitors are called on the main thread.
            MainActor.assumeIsolated { self?.lastActivity = .now }
            return event
        }
        // Coming back to the app starts the wait again, however briefly it was left.
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lastActivity = .now }
        }
        waiting = Task { [weak self] in
            var wasInFront = false
            while !Task.isCancelled {
                guard let self else { return }
                let inFront = self.isInFront()
                if inFront, !wasInFront { self.lastActivity = .now }
                wasInFront = inFront
                if inFront, ContinuousClock.now - self.lastActivity >= self.idle {
                    // Answered meanwhile, perhaps by another copy of the app.
                    if !self.defaults.bool(forKey: Self.answeredKey) || self.idle == .zero {
                        self.isShowing = true
                    }
                    self.stopWaiting()
                    return
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func stopWaiting() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let activation { NotificationCenter.default.removeObserver(activation) }
        activation = nil
        waiting?.cancel()
        waiting = nil
    }
}

/// The card itself, floating at the chat's top right.
struct StarPromptCard: View {
    static let width: CGFloat = 340

    let prompt: StarPrompt
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "star.fill")
                    .font(.system(size: 17))
                    .foregroundStyle(theme.star)
                    .padding(.top, 1)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Enjoying Hermes Bot?")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(theme.text)
                    Text("Give it a star on GitHub to let us know!")
                        .font(.system(size: 13))
                        .foregroundStyle(theme.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                button("No Thanks", filled: false, theme) { prompt.answer() }
                button("Star on GitHub", filled: true, theme) { prompt.star { openURL($0) } }
                    .help("Opens github.com/dantemoon1/hermes-bot in your browser")
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 16)
        .frame(width: Self.width)
        .background(theme.control, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(theme.hairline))
        .shadow(color: theme.floatShadow, radius: 8, y: 2)
        .accessibilityElement(children: .contain)
    }

    private func button(_ title: String, filled: Bool, _ theme: Theme, action: @escaping () -> Void) -> some View {
        WhenHovered { isHovered in
            Button(action: action) {
                Text(title)
                    .font(.system(size: 13, weight: filled ? .medium : .regular))
                    .foregroundStyle(filled ? theme.text : theme.secondaryText)
                    .padding(.horizontal, 14)
                    .frame(height: 30)
                    // On this card, white in light, a raised button would vanish: it takes the lit row's grey.
                    .background(filled ? (isHovered ? theme.raisedHover : theme.chosen) : theme.hover.opacity(isHovered ? 1 : 0), in: Capsule())
                    .overlay(Capsule().strokeBorder(filled ? theme.hairline : .clear))
                    .contentShape(Capsule())
            }
        }
        .buttonStyle(.plain)
        .fixedSize()
    }
}
