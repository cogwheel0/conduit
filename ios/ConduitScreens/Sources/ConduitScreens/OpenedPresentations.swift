#if os(iOS)
  import UIKit

  /// What a native screen opened over the window (its pickers, alerts and
  /// sheets), which the window's root presents for it, so they would outlive
  /// the screen: they close when it goes. What the app presents (its own
  /// sheets) is not among them and stays.
  @MainActor
  final class OpenedPresentations {
    private let opened = NSHashTable<UIViewController>.weakObjects()

    func add(_ controller: UIViewController) { opened.add(controller) }

    /// Dismisses the lowest of them still presented over the window, from
    /// its presenter, which takes whatever lies over it too. `screen` is a
    /// child of the root, so it sees the root's presented chain.
    func close(from screen: UIViewController) {
      var next = screen.presentedViewController
      while let current = next {
        if opened.contains(current) {
          if !current.isBeingDismissed { current.presentingViewController?.dismiss(animated: false) }
          break
        }
        next = current.presentedViewController
      }
      opened.removeAllObjects()
    }
  }

  /// A native screen that closes what it opened when it goes.
  @MainActor
  protocol OpensPresentations: UIViewController {
    var opened: OpenedPresentations { get }
  }

  extension UIViewController {
    /// Counts `presented` among what the native screen holding this
    /// controller opened. UIKit presents a child's presentation from the
    /// root without asking the child's parents, so each controller that
    /// presents says so here.
    func recordOpened(_ presented: UIViewController) {
      var current: UIViewController? = self
      while let controller = current {
        if let screen = controller as? OpensPresentations {
          screen.opened.add(presented)
          return
        }
        current = controller.parent
      }
    }
  }
#endif
