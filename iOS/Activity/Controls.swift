import AppIntents
import HermesBotUI
import SwiftUI
import WidgetKit

@main
struct HermieWidgets: WidgetBundle {
    var body: some Widget {
        LiveWork()
        FavoritesWidget()
        CatchUpWidget()
        SingleBotWidget()
        TalkControl()
        OpenControl()
    }
}

struct ChooseConversation: ControlConfigurationIntent {
    static let title: LocalizedStringResource = "Choose a bot or group"
    @Parameter(title: "Bot or group") var recipient: ControlDestination?
}

struct ConversationProvider: AppIntentControlValueProvider {
    func previewValue(configuration: ChooseConversation) -> ControlDestination? { configuration.recipient }

    func currentValue(configuration: ChooseConversation) async throws -> ControlDestination? {
        #if HERMIE_CUSTOM_CONTROL_SYMBOLS
        guard let selected = configuration.recipient else { return nil }
        return ControlDestination.read().first { $0.id == selected.id } ?? selected
        #else
        configuration.recipient
        #endif
    }
}

// The iOS 27.2 Control Center host can draw a blank button even when UIKit
// resolves a valid symbol in this extension. Keep the native action glyphs
// until the custom artwork can be verified on a device in both system hosts.
private extension ControlDestination {
    var controlShape: AvatarShape? {
        #if HERMIE_CUSTOM_CONTROL_SYMBOLS
        faces?.first?.shape
        #else
        nil
        #endif
    }
}

struct TalkControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        AppIntentControlConfiguration(kind: "Hermie.Talk", provider: ConversationProvider()) { recipient in
            ControlWidgetButton(action: UseHermieControl(recipient, record: true)) {
                if let shape = recipient?.controlShape {
                    Label("Talk to Bot", image: "Talk-\(shape.rawValue)")
                } else {
                    Label("Talk to Bot", systemImage: "mic.fill")
                }
            }
        }
        .displayName("Talk to Bot")
        .description("Record a voice message to review before sending.")
        .promptsForUserConfiguration()
    }
}

struct OpenControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        AppIntentControlConfiguration(kind: "Hermie.Open", provider: ConversationProvider()) { recipient in
            ControlWidgetButton(action: UseHermieControl(recipient, record: false)) {
                if let shape = recipient?.controlShape {
                    Label("Open Bot", image: "Open-\(shape.rawValue)")
                } else {
                    Label("Open Bot", systemImage: "bubble.left.fill")
                }
            }
        }
        .displayName("Open Bot")
        .description("Go straight to a bot or group chat.")
        .promptsForUserConfiguration()
    }
}
