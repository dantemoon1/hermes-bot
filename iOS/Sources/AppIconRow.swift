import HermesBotUI
import SwiftUI
import UIKit

/// The icon on the home screen: the one that follows the home screen's own style, or one of
/// the three whatever it is (the asset catalog's alternate icons). iOS keeps the choice, on
/// this device, and says itself that the icon changed.
struct AppIconRow: View {
    @State private var chosen = AppIconChoice(alternateName: UIApplication.shared.alternateIconName)
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        VStack(alignment: .leading, spacing: 12) {
            Text(AppIconChoice.label)
                .foregroundStyle(theme.text)
            HStack(spacing: 0) {
                ForEach(AppIconChoice.allCases) { choice in
                    let isChosen = chosen == choice
                    Button { choose(choice) } label: {
                        VStack(spacing: 5) {
                            AppIconChoiceArt(choice, side: 52, cornerRadius: 12)
                                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(theme.hairline, lineWidth: 1))
                                .padding(3)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                                        .strokeBorder(isChosen ? theme.unread : .clear, lineWidth: 2))
                            Text(choice.name)
                                .font(.caption)
                                .fontWeight(isChosen ? .medium : .regular)
                                .foregroundStyle(isChosen ? theme.text : theme.secondaryText)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    // Plain, so a tap on one tile of the row is not a tap on all four.
                    .buttonStyle(.plain)
                    .accessibilityLabel(choice.spokenName)
                    .accessibilityAddTraits(isChosen ? .isSelected : [])
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(AppIconChoice.label)
        }
        .padding(.vertical, 4)
    }

    private func choose(_ choice: AppIconChoice) {
        // The one showing already: iOS would still say it changed.
        guard choice != chosen, UIApplication.shared.supportsAlternateIcons else { return }
        chosen = choice
        Task {
            try? await UIApplication.shared.setAlternateIconName(choice.alternateName)
            // What iOS now shows, whether or not it took the change.
            chosen = AppIconChoice(alternateName: UIApplication.shared.alternateIconName)
        }
    }
}
