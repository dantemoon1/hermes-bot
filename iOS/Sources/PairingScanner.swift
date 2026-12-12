import HermesBotUI
import HermesKit
import SwiftUI
import VisionKit

/// The camera, looking for the code the Mac app shows under Pair with iPhone. Anything
/// else it sees is passed over.
struct PairingScanner: View {
    let found: (PairingCode) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    /// This device has a camera that can read codes, and may use it.
    @MainActor static var isOffered: Bool { DataScannerViewController.isSupported }

    var body: some View {
        let theme = Theme(scheme)
        NavigationStack {
            VStack(spacing: 16) {
                CodeCamera { text in
                    guard let code = PairingCode(text: text) else { return }
                    dismiss()
                    found(code)
                }
                .clipShape(RoundedRectangle(cornerRadius: 20))
                .padding(.horizontal, 16)
                Text("On your Mac, open Hermie's Settings and choose Pair with iPhone.")
                    .font(.system(size: 15))
                    .foregroundStyle(theme.secondaryText)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
            }
            .background(theme.canvas)
            .navigationTitle("Scan Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}

private struct CodeCamera: UIViewControllerRepresentable {
    let read: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(read: read) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced,
            recognizesMultipleItems: false, isHighFrameRateTrackingEnabled: false, isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let read: (String) -> Void

        init(read: @escaping (String) -> Void) { self.read = read }

        func dataScanner(_ scanner: DataScannerViewController, didAdd added: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in added {
                if case .barcode(let code) = item, let text = code.payloadStringValue { read(text) }
            }
        }
    }
}
