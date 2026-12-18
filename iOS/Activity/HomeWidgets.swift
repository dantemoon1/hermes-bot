import AppIntents
import HermesBotUI
import SwiftUI
import WidgetKit

protocol BotSelection: WidgetConfigurationIntent {
    var selectedIDs: [String] { get }
    static var limit: Int { get }
}

struct ChooseFavorites: BotSelection {
    static let title: LocalizedStringResource = "Choose favorite bots"
    @Parameter(title: "Bots", size: .init(min: 0, max: 3)) var bots: [FavoriteBot]?
    var selectedIDs: [String] { (bots ?? []).map(\.id) }
    static let limit = 3
}

struct ChooseBot: BotSelection {
    static let title: LocalizedStringResource = "Choose a bot"
    @Parameter(title: "Bot") var bot: FavoriteBot?
    var selectedIDs: [String] { [bot?.id].compactMap { $0 } }
    static let limit = 1
}

private struct FavoritesEntry: TimelineEntry {
    let date = Date.now
    let bots: [ControlDestination]
    let hasDirectory: Bool
}

private struct FavoritesProvider<Selection: BotSelection>: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> FavoritesEntry {
        let samples: [ControlDestination] = [
            .init(id: "sample-trips", name: "Trips", group: false, faces: [.init(shape: .wedge, color: .orange)]),
            .init(id: "sample-books", name: "Reading List", group: false, faces: [.init(shape: .tablet, color: .violet)]),
            .init(id: "sample-garden", name: "Garden", group: false, faces: [.init(shape: .flower, color: .green)])
        ]
        return FavoritesEntry(bots: Array(samples.prefix(Selection.limit)), hasDirectory: true)
    }

    func snapshot(for configuration: Selection, in context: Context) async -> FavoritesEntry {
        if context.isPreview { return placeholder(in: context) }
        let directory = ControlDestination.read()
        let bots = FavoriteBot.resolve(configuration.selectedIDs, in: directory)
        return FavoritesEntry(bots: Array(bots.prefix(Selection.limit)), hasDirectory: directory.contains { !$0.group })
    }

    func timeline(for configuration: Selection, in context: Context) async -> Timeline<FavoritesEntry> {
        let entry = await snapshot(for: configuration, in: context)
        // The protected directory can be temporarily unavailable while locked.
        let unavailable = !entry.hasDirectory && !configuration.selectedIDs.isEmpty
        return Timeline(entries: [entry], policy: unavailable ? .after(.now.addingTimeInterval(30 * 60)) : .never)
    }
}

struct FavoritesWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: FavoriteBot.favoritesKind, intent: ChooseFavorites.self,
                               provider: FavoritesProvider<ChooseFavorites>()) { entry in
            HStack(spacing: 2) {
                if entry.bots.isEmpty {
                    ChooseHint(available: entry.hasDirectory, single: false)
                } else {
                    ForEach(entry.bots, id: \.id) { bot in
                        Button(intent: UseHermieControl(bot, record: false)) {
                            CloseUp(bot: bot)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open \(bot.name)")
                        .privacySensitive()
                    }
                }
            }
            .containerBackground(.background, for: .widget)
        }
        .contentMarginsDisabled()
        .configurationDisplayName("Favorites")
        .description("Open a chat with one of your favorite bots.")
        .supportedFamilies([.systemMedium])
    }
}

private struct CloseUp: View {
    let bot: ControlDestination
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var mode

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let look = bot.faces?.first ?? .main
            let scale = size.height / 164
            let top: CGFloat = switch look.shape {
            case .tablet: 34
            case .wedge: 43
            case .flower: 46
            case .hermie: 47
            default: 40
            }
            let side = (look.shape == .hermie ? 154 : 180) * scale
            ZStack(alignment: .top) {
                if mode == .fullColor {
                    look.color.fill(scheme).opacity(scheme == .dark ? 0.32 : 0.21)
                } else {
                    Color.primary.opacity(0.1)
                }
                WidgetFace(look: look, side: side)
                    .offset(x: look.shape == .wedge ? -4 * scale : 0, y: top * scale)
                Text(verbatim: bot.name)
                    .font(.system(size: 14.5 * scale, weight: .semibold))
                    .lineLimit(1).minimumScaleFactor(0.74)
                    .padding(.horizontal, 6)
                    .padding(.top, 17 * scale)
                    .frame(width: size.width)
            }
            .frame(width: size.width, height: size.height, alignment: .top)
            .clipped()
            .contentShape(Rectangle())
        }
    }
}

struct SingleBotWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: FavoriteBot.singleKind, intent: ChooseBot.self,
                               provider: FavoritesProvider<ChooseBot>()) { entry in
            Group {
                if let bot = entry.bots.first {
                    SingleBotTile(bot: bot).privacySensitive()
                } else {
                    ChooseHint(available: entry.hasDirectory, single: true)
                }
            }
            .containerBackground(.background, for: .widget)
        }
        .contentMarginsDisabled()
        .configurationDisplayName("Favorite bot")
        .description("Open a chat or start a voice message to review before sending.")
        .supportedFamilies([.systemSmall])
    }
}

private struct SingleBotTile: View {
    let bot: ControlDestination

    var body: some View {
        GeometryReader { proxy in
            let height = proxy.size.height
            VStack(spacing: 0) {
                Button(intent: UseHermieControl(bot, record: false)) {
                    VStack(spacing: 0) {
                        WidgetFace(look: bot.faces?.first ?? .main, side: height * 0.47)
                        Text(verbatim: bot.name).font(.system(size: 16, weight: .semibold))
                            .lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Open \(bot.name)")
                Button(intent: UseHermieControl(bot, record: true)) {
                    HStack(spacing: 4) {
                        Image(systemName: "mic.fill")
                        Text("Talk")
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .frame(maxWidth: .infinity).frame(height: 35)
                    .background(.primary.opacity(0.08), in: Capsule())
                    .frame(height: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Talk to \(bot.name)")
                .accessibilityHint("Starts a voice message to review before sending.")
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 14)
            .padding(.bottom, 9)
        }
    }
}

private struct ChooseHint: View {
    let available: Bool
    let single: Bool

    var body: some View {
        VStack(spacing: 6) {
            WidgetFace(look: .main, side: 52)
            Text(available ? (single ? "Edit the widget to choose a bot." : "Edit the widget to choose up to 3 bots.")
                           : "Open Hermie to set up your bots.")
                .font(.subheadline.weight(.medium)).multilineTextAlignment(.center)
                .minimumScaleFactor(0.8)
        }
        .padding(12)
    }
}

/// WidgetKit archives an image, without any Canvas or animation in the host.
struct WidgetFace: View {
    let look: AvatarLook
    let side: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.widgetRenderingMode) private var mode
    @Environment(\.displayScale) private var scale

    // Reuse repeated timeline and layout draws, with a small extension-only
    // budget. The key contains only appearance and pixel dimensions.
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 5 * 1024 * 1024
        return cache
    }()

    private func portrait(template: Bool) -> Image {
        let pixels = Int((side * min(scale, 3)).rounded(.up))
        let key = "\(look.shape.rawValue).\(look.color.rawValue).\(scheme == .dark).\(template).\(pixels)" as NSString
        if let image = Self.cache.object(forKey: key) { return Image(uiImage: image) }
        let renderer = ImageRenderer(content: AvatarPortrait(look, template: template)
            .frame(width: side, height: side).environment(\.colorScheme, scheme))
        renderer.scale = min(scale, 3)
        guard let image = renderer.uiImage else { return Image("HermieMark") }
        Self.cache.setObject(image, forKey: key, cost: pixels * pixels * 4)
        return Image(uiImage: image)
    }

    var body: some View {
        let template = mode != .fullColor
        return portrait(template: template)
            .renderingMode(template ? .template : .original)
            .resizable().frame(width: side, height: side)
            .widgetAccentable(template)
            .accessibilityHidden(true)
    }
}

private struct CatchUpEntry: TimelineEntry {
    let date: Date
    let counts: CatchUpCounts?
}

private struct CatchUpProvider: TimelineProvider {
    func placeholder(in context: Context) -> CatchUpEntry {
        CatchUpEntry(date: .now, counts: .init(decisions: 1, updates: 2, working: 0, lead: .init(shape: .wedge, color: .orange)))
    }

    func getSnapshot(in context: Context, completion: @escaping (CatchUpEntry) -> Void) {
        let now = Date.now
        completion(context.isPreview ? placeholder(in: context) : CatchUpEntry(date: now, counts: CatchUpCounts.read(now: now)?.counts))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CatchUpEntry>) -> Void) {
        let now = Date.now
        let snapshot = CatchUpCounts.read(now: now)
        var entries = [CatchUpEntry(date: now, counts: snapshot?.counts)]
        // A widget has no gateway connection. Stop reporting old counts even
        // if the app hasn't been launched again since the last refresh.
        guard let snapshot else {
            // Unreadable (e.g. before first unlock) or absent: look again later rather than
            // waiting for the app, as the notification extension may write counts meanwhile.
            return completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(30 * 60))))
        }
        entries.append(CatchUpEntry(date: snapshot.expires, counts: nil))
        completion(Timeline(entries: entries, policy: .never))
    }
}

struct CatchUpWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: CatchUpCounts.kind, provider: CatchUpProvider()) { entry in
            CatchUpTile(counts: entry.counts)
                .privacySensitive()
                .containerBackground(.background, for: .widget)
                .widgetURL(URL(string: "hermie-work://catch-up"))
        }
        .contentMarginsDisabled()
        .configurationDisplayName("Catch up")
        .description("See what needs you, what’s new and what’s in progress.")
        .supportedFamilies([.systemSmall])
    }
}

private struct CatchUpTile: View {
    let counts: CatchUpCounts?

    var body: some View {
        GeometryReader { proxy in
            let lines = counts?.lines ?? ["Open Hermie"]
            let fraction = lines.count == 3 ? 0.43 : 0.55
            VStack(spacing: 3) {
                WidgetFace(look: counts?.lead ?? .main, side: proxy.size.height * fraction)
                ForEach(lines.indices, id: \.self) { index in
                    HStack(spacing: 6) {
                        if index == 0 && (counts?.decisions ?? 0) > 0 {
                            Circle().fill(.blue).frame(width: 8, height: 8).accessibilityHidden(true)
                        }
                        Text(verbatim: lines[index])
                            .font(index == 0 ? .system(size: 18, weight: .bold) : .system(size: 14, weight: .medium))
                            .foregroundStyle(index == 0 ? .primary : .secondary)
                            .lineLimit(1).minimumScaleFactor(0.72)
                    }
                }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
