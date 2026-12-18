import SwiftUI

/// One optional, local diagnostic for a study session. Only categories and
/// counts can reach the report. There are no event payloads or identifiers.
public enum ReplyKind: Equatable, Sendable {
    case card(ReplyPresentation), gallery, image, pdf

    var name: String {
        switch self {
        case .card(let format): format.rawValue
        case .gallery: "gallery"
        case .image: "image"
        case .pdf: "pdf"
        }
    }
}

#if DEBUG
@MainActor
final class ReplyUsage {
    struct Tally: Codable, Equatable {
        var shown = 0
        var interacted = 0
    }

    static let session: ReplyUsage? = {
        guard ProcessInfo.processInfo.arguments.contains("-HermieCardUsage"),
              let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let output = cache.appendingPathComponent("HermieCardUsage.json")
        let writer = DispatchQueue(label: "Hermie.CardUsage", qos: .utility)
        return ReplyUsage { report in
            writer.async {
                let encoder = JSONEncoder()
                encoder.outputFormatting = .sortedKeys
                try? encoder.encode(report).write(to: output, options: .atomic)
            }
        }
    }()

    private(set) var totals = [String: Tally]()
    private let write: ([String: Tally]) -> Void

    init(write: @escaping ([String: Tally]) -> Void) {
        self.write = write
    }

    fileprivate func record(_ kind: ReplyKind, firstView: Bool, interaction: Bool) {
        if firstView { totals[kind.name, default: Tally()].shown += 1 }
        if interaction { totals[kind.name, default: Tally()].interacted += 1 }
        write(totals)
    }
}
#endif

/// One view lifetime, including scrolling away and back. The first deliberate
/// action also counts as a view if it precedes the dwell threshold.
@MainActor public final class ReplyVisit {
    #if DEBUG
    private let kind: ReplyKind
    private let usage: ReplyUsage
    private var seen = false
    private var engaged = false

    init(_ kind: ReplyKind, usage: ReplyUsage) {
        self.kind = kind
        self.usage = usage
    }

    func shown() {
        guard !seen else { return }
        seen = true
        usage.record(kind, firstView: true, interaction: false)
    }
    #endif

    public func interact() {
        #if DEBUG
        guard !engaged else { return }
        engaged = true
        usage.record(kind, firstView: !seen, interaction: true)
        seen = true
        #endif
    }
}

public extension EnvironmentValues {
    @Entry var replyVisit: ReplyVisit? = nil
}

#if DEBUG
private struct MeasureReply: ViewModifier {
    @State var visit: ReplyVisit
    @State private var visible = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL

    func body(content: Content) -> some View {
        let showing = visible && phase == .active
        content.environment(\.replyVisit, visit)
            .environment(\.openURL, OpenURLAction { url in
                // Count a Maps activation without storing the destination.
                visit.interact()
                openURL(url)
                return .handled
            })
            .onScrollVisibilityChange(threshold: 0.25) { visible = $0 }
            .task(id: showing) {
                guard showing else { return }
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                visit.shown()
            }
    }
}
#endif

public extension View {
    /// Omit monitoring entirely in release builds and ordinary debug sessions.
    @ViewBuilder @MainActor func measureReply(_ kind: ReplyKind?) -> some View {
        #if DEBUG
        if let usage = ReplyUsage.session, let kind {
            modifier(MeasureReply(visit: ReplyVisit(kind, usage: usage)))
        } else { self }
        #else
        self
        #endif
    }
}
