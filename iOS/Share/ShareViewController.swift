import Intents
import SwiftUI
import UIKit

/// Use a system sheet over the source app. Only the explicit Send action
/// creates a durable draft, so swiping away has the same effect as Cancel.
final class ShareViewController: UIViewController, UIAdaptivePresentationControllerDelegate {
    private var started = false
    private var finished = false
    private let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !started else { return }
        started = true
        view.backgroundColor = .clear
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        let launch = ShareLaunch(intent: extensionContext?.intent)
        let sheet = HermieShareSheet(items: items, folder: folder, launch: launch) { [weak self] in self?.finish($0) }
        let host = UIHostingController(rootView: sheet)
        host.modalPresentationStyle = .pageSheet
        host.sheetPresentationController?.detents = [.custom { context in
            min(context.maximumDetentValue, 354)
        }, .large()]
        host.sheetPresentationController?.prefersGrabberVisible = true
        host.presentationController?.delegate = self
        present(host, animated: true)
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { finish(false) }

    private func finish(_ accepted: Bool) {
        guard !finished else { return }
        finished = true
        try? FileManager.default.removeItem(at: folder)
        if accepted {
            extensionContext?.completeRequest(returningItems: nil)
        } else {
            extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
        }
    }
}
