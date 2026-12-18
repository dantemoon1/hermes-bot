#if DEBUG && targetEnvironment(simulator)
import Foundation
import HermesBotCore
import HermesBotUI
import SwiftUI

/// The sample is attached to one stored reply. Neither the bot's words nor a
/// URL supplied by the gateway can create a sign-in form.
struct SignInFixture {
    let url: URL

    @MainActor init?(roster: RosterModel, target: ChatTarget) {
        let defaults = UserDefaults.standard
        self.init(enabled: defaults.bool(forKey: "HermieSignInFixture"), port: defaults.integer(forKey: "pretendPort"),
                  fixed: roster.gatewayIsFixed, address: roster.gatewayAddress,
                  profile: target.bot?.id, session: target.bot?.chat?.liveID)
    }

    init?(enabled: Bool, port: Int, fixed: Bool, address: String?, profile: String?, session: String?) {
        guard enabled, fixed, (1024...65535).contains(port), address == "127.0.0.1:\(port)",
              profile == "trips", session == "chat-northstar",
              let endpoint = URL(string: "http://127.0.0.1:\(port)/fixture/northstar") else { return nil }
        url = endpoint
    }

    struct Snapshot: Decodable {
        enum State: String, Decodable { case waiting, completed, skipped, expired, elsewhere }
        let request: UUID
        let state: State
        let profile: String
        let session: String
        let row: Int
        let seconds: Double
    }

    /// The entire POST vocabulary. No form values or chat text.
    struct Decision: Encodable, Equatable {
        enum Action: String, Encodable { case complete, skip }
        let request: UUID
        let action: Action
    }

    func request(_ decision: Decision?) throws -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        if let decision {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(decision)
        }
        return request
    }

    private final class LocalOnly: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    private static let client: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
    }()

    func read(_ decision: Decision?) async throws -> Snapshot {
        let (data, response) = try await Self.client.data(for: request(decision))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        guard snapshot.profile == "trips", snapshot.session == "chat-northstar", snapshot.row == 2,
              (0...180).contains(snapshot.seconds), decision == nil || decision?.request == snapshot.request
        else { throw URLError(.badServerResponse) }
        return snapshot
    }
}

struct SignInSampleState {
    private(set) var request: UUID?
    private(set) var state: SignInFixture.Snapshot.State?
    private(set) var deadline: ContinuousClock.Instant?
    private(set) var sending: SignInFixture.Decision?
    private(set) var expanded = false
    private(set) var password = ""

    private(set) var unavailable = false
    var settled: Bool { state != nil && state != .waiting }
    var canContinue: Bool { expanded && password == "demo" }

    mutating func update(_ snapshot: SignInFixture.Snapshot, since start: ContinuousClock.Instant) {
        unavailable = false
        sending = nil
        if request != snapshot.request || snapshot.state != .waiting { cancel() }
        request = snapshot.request
        state = snapshot.state
        deadline = state == .waiting ? start.advanced(by: .seconds(snapshot.seconds)) : nil
    }

    mutating func open() {
        guard let deadline, deadline > .now, sending == nil else { return }
        expanded = true
    }

    // A password manager or paste can't turn the demo into a real login.
    mutating func type(_ text: String) {
        guard expanded, "demo".hasPrefix(text) else { return }
        password = text
    }

    mutating func cancel() {
        expanded = false
        password = ""
    }

    mutating func submit(_ action: SignInFixture.Decision.Action) {
        guard let request, let deadline, deadline > .now, sending == nil,
              action == .skip || canContinue else { return }
        cancel()
        sending = .init(request: request, action: action)
    }

    /// After losing a response or leaving the chat, only a fresh GET can
    /// re-enable either action. Never replay the decision on reappearance.
    mutating func lostConnection() {
        pause()
        unavailable = !settled
    }

    mutating func pause() {
        cancel()
        sending = nil
        deadline = nil
    }
}

struct SignInSample: View {
    let fixture: SignInFixture
    let theme: Theme
    @State private var card = SignInSampleState()
    @State private var refresh = 0
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var size
    @FocusState private var typing: Bool

    var body: some View {
        let decision = card.sending
        Card(theme) {
            if let state = card.state, state != .waiting {
                fare(state)
            } else {
                header
                if card.unavailable {
                    Text("Couldn’t check sign-in.").font(.subheadline).foregroundStyle(theme.text)
                    action("Check again", primary: true) { refresh += 1 }
                } else if card.deadline == nil || decision != nil {
                    Text(decision?.action == .skip ? "Skipping…" : "Checking sign-in…")
                        .font(.subheadline).foregroundStyle(theme.secondaryText)
                } else {
                    if card.expanded { fields }
                    actions
                }
            }
        }
        .bubbleWidth()
        .task(id: phase == .active ? decision.map { $0.action.rawValue } ?? "watch-\(refresh)" : "paused") {
            guard phase == .active, !Task.isCancelled, decision == card.sending else { return }
            var delay = 1
            repeat {
                let start = ContinuousClock.now
                do {
                    let snapshot = try await fixture.read(decision)
                    guard !Task.isCancelled, decision == card.sending else { return }
                    card.update(snapshot, since: start)
                    delay = 1
                } catch {
                    guard !Task.isCancelled, decision == card.sending else { return }
                    card.lostConnection()
                    delay = min(30, delay * 2)
                }
                // A submission changes the task back to GET. A settled card
                // needs no more work until the next visit or foreground.
                if decision != nil || card.settled { return }
                try? await Task.sleep(for: .seconds(delay))
            } while !Task.isCancelled
        }
        .task(id: card.deadline) {
            guard let deadline = card.deadline else { return }
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            if card.deadline == deadline, card.sending == nil { card.pause() }
        }
        .onChange(of: phase) { if phase != .active { card.pause() } }
        .onDisappear { card.pause() }
    }

    // The fare belongs to this fictional Denver conversation only.
    private func fare(_ state: SignInFixture.Snapshot.State) -> some View {
        let member = state == .completed || state == .elsewhere
        let status = switch state {
        case .completed: "Signed in"
        case .elsewhere: "Signed in on another device"
        case .skipped: "Sign-in skipped"
        case .expired: "Sign-in expired"
        case .waiting: ""
        }
        return VStack(alignment: .leading, spacing: 6) {
            Label("Chicago to Denver", systemImage: "airplane")
                .font(.subheadline.weight(.medium))
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(member ? "$208" : "$248").font(.title.bold()).fixedSize()
                Text(member ? "Member fare" : "Public fare").font(.subheadline)
            }
            if member {
                Text("You save $40 on the same nonstop flight.").font(.body)
            }
            Text("Northstar · \(status) · Sample")
                .font(.footnote).foregroundStyle(theme.secondaryText)
        }
        .foregroundStyle(theme.text)
        .accessibilityElement(children: .combine)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "lock.fill").foregroundStyle(theme.secondaryText)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Sign in to Northstar").font(.headline).foregroundStyle(theme.text)
                Text(card.expanded ? "northstar.example · Sample account" : "northstar.example · Sample").font(.footnote).foregroundStyle(theme.secondaryText)
            }
            .accessibilityElement(children: .combine)
            if card.expanded {
                Spacer(minLength: 0)
                Button { card.cancel() } label: {
                    Image(systemName: "xmark").font(.subheadline.weight(.medium))
                        .foregroundStyle(theme.secondaryText)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cancel")
                .accessibilityHint("Closes the form without skipping sign-in")
            }
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 8) {
            SecureField("Sample password", text: Binding(get: { card.password }, set: { card.type($0) }),
                        prompt: Text("Type “demo”").foregroundStyle(theme.secondaryText))
                .textContentType(nil)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityLabel("Sample password. Type demo")
                .focused($typing)
                .submitLabel(.continue)
                .onSubmit { card.submit(.complete) }
                .font(.body).foregroundStyle(theme.text)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .background(theme.raised, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.hairline))
                .onAppear { typing = true }
        }
    }

    private func action(_ label: String, primary: Bool = false, enabled: Bool = true,
                        perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Text(label).font(.subheadline.weight(.medium))
                .foregroundStyle(primary && enabled ? theme.canvas : theme.text)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(primary && enabled ? theme.text : theme.raised, in: Capsule())
                .overlay(Capsule().strokeBorder(theme.hairline.opacity(primary && enabled ? 0 : 1)))
        }
        .buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.8)
    }

    private var actions: some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            if card.expanded {
                action("Continue", primary: true, enabled: card.canContinue) { card.submit(.complete) }
            } else {
                action("Skip") { card.submit(.skip) }
                action("Sign in", primary: true) { card.open() }
            }
        }
    }
}
#endif
