import HermesBotCore
import HermesKit
import SwiftUI

struct RequestLabel: View {
    let request: ChatRequest
    let title: String
    var edit: (() -> Void)?
    var remove: (() -> Void)?

    var body: some View {
        HStack(spacing: 6) {
            if let edit {
                Button(action: edit) { Label(title, systemImage: request.symbol).lineLimit(1).frame(minHeight: 44) }
            } else {
                Image(systemName: request.symbol)
                Text(verbatim: title).lineLimit(1)
            }
            if let remove {
                Spacer()
                Button(action: remove) {
                    Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                }.accessibilityLabel(request.clearLabel)
            }
        }
        .font(.subheadline.weight(.medium)).foregroundStyle(.secondary).buttonStyle(.plain)
    }
}
