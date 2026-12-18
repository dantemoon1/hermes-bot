import CoreImage.CIFilterBuiltins
import HermesBotCore
import HermesBotUI
import HermesKit
import SwiftUI

/// The code an iPhone scans to connect to this gateway, in plain view.
struct PairingCodeView: View {
    let code: PairingCode
    let roster: RosterModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let theme = Theme(scheme)
        VStack(spacing: 12) {
            if let image = Self.image(for: code.text) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 220, height: 220)
                    // Black on white in dark too: scanners read it best so.
                    .padding(10)
                    .background(.white, in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel("Pairing code")
            }
            Text(caption)
                .font(.system(size: 12))
                .foregroundStyle(theme.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if NearbySharing.ownAddress(code.address) != nil {
                NearbySharing(roster: roster, address: code.address)
            }
        }
        .padding(18)
        .frame(width: 276)
    }

    private var caption: String {
        switch code.way {
        case .token: "Scan with Hermie on your iPhone. The code holds this gateway's token."
        case .password(let username): "Scan with Hermie on your iPhone, then type the password for \(username)."
        }
    }

    /// The text as a QR code, one point a module, to be scaled up without smoothing.
    static func image(for text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage,
              let made = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: made, size: NSSize(width: output.extent.width, height: output.extent.height))
    }
}
