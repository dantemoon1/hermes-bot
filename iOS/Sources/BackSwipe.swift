import SwiftUI
import UIKit

/// The system's swipe back from the left edge, put behind what a stack is pushed. Every
/// screen draws its own bar and hides the system's, and UIKit then refuses the swipe.
struct BackSwipe: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Finder { Finder() }
    func updateUIViewController(_ finder: Finder, context: Context) {}

    /// Finds the stack it is in, and stands between its swipes and their delegate for as long
    /// as the stack lasts: the one from the very edge of the screen, and the one iOS takes
    /// from anywhere on it.
    final class Finder: UIViewController {
        override func viewDidLoad() {
            super.viewDidLoad()
            view.isUserInteractionEnabled = false
        }

        override func viewIsAppearing(_ animated: Bool) {
            super.viewIsAppearing(animated)
            guard let stack = navigationController else { return }
            for swipe in [stack.interactivePopGestureRecognizer, stack.interactiveContentPopGestureRecognizer] {
                guard let swipe, let system = swipe.delegate, !(system is Delegate) else { continue }
                let delegate = Delegate(stack: stack, system: system)
                swipe.delegate = delegate
                // A swipe does not keep its delegate.
                objc_setAssociatedObject(swipe, &Self.kept, delegate, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            }
        }

        private static var kept: UInt8 = 0
    }

    /// Says itself whether there is somewhere to go back to, as UIKit does where the bar
    /// shows; everything else (how the swipe gets on with what scrolls under it) is asked of
    /// UIKit's own delegate.
    final class Delegate: NSObject, UIGestureRecognizerDelegate {
        private weak var stack: UINavigationController?
        /// Kept by the stack, as its swipes' own.
        nonisolated(unsafe) private(set) weak var system: (any UIGestureRecognizerDelegate)?
        /// A swipe is from the edge when it begins in the margin beside the messages. Farther
        /// in, what is swiped is the chat's: a wide code block, a page, words being selected.
        private static let margin: CGFloat = 16

        init(stack: UINavigationController, system: any UIGestureRecognizerDelegate) {
            self.stack = stack
            self.system = system
        }

        /// Never on the first screen, where the stack would freeze, nor while another is
        /// coming or going. Where Back is not to be had (beside the sidebar, or while what
        /// details are of is being deleted) the screen hides the system's Back too.
        var canGoBack: Bool {
            guard let stack, stack.viewControllers.count > 1, stack.transitionCoordinator == nil else { return false }
            return stack.topViewController?.navigationItem.hidesBackButton == false
        }

        func gestureRecognizer(_ swipe: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool { canGoBack }

        func gestureRecognizer(_ swipe: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            canGoBack && (swipe === stack?.interactivePopGestureRecognizer || touch.location(in: stack?.view).x < Self.margin)
        }

        func gestureRecognizerShouldBegin(_ swipe: UIGestureRecognizer) -> Bool {
            canGoBack && system?.gestureRecognizerShouldBegin?(swipe) != false
        }

        /// Where UIKit's delegate says no for a hidden bar, under a name it does not publish
        /// (iOS 27.2). Not passed on: the answer is the one above.
        nonisolated static let refusal = "_gestureRecognizer:shouldReceiveEvent:"

        override nonisolated func responds(to selector: Selector!) -> Bool {
            if super.responds(to: selector) { return true }
            return NSStringFromSelector(selector) != Self.refusal && system?.responds(to: selector) == true
        }

        override nonisolated func forwardingTarget(for selector: Selector!) -> Any? { system }
    }
}
