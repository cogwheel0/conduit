#if os(iOS)
  import UIKit

  /// The window's root, as a native screen sees it: Flutter's view sits in
  /// `contentView`, and screens are laid over it in a fixed order.
  @MainActor
  public protocol NativeScreenRoot: AnyObject {
    /// Holds Flutter's view: what a pushed screen moves aside.
    var contentView: UIView { get }
    /// Lays `stack` over `contentView`, and hides `contentView` from
    /// VoiceOver while it is there.
    func addStack(_ stack: UIViewController)
    func removeStack(_ stack: UIViewController)
  }

  /// A native screen pushed over the app's live view. The stack's first page
  /// is clear and has no bar, so the screen slides in over Flutter's page as
  /// a pushed one does, with the system's back button and back swipe, and
  /// going back reveals Flutter's page as it is. `contentView` follows the
  /// first page's motion, so Flutter's page moves as a page under a push
  /// does.
  public final class PushedScreenStack: UINavigationController,
    UINavigationControllerDelegate
  {
    private let underneath: Underneath
    private var screen: UIViewController?
    private weak var root: NativeScreenRoot?
    private var life = PushedScreenLife()
    private var onGone: ((PushedScreenExit) -> Void)?

    /// `statusBarUnder` gives the status bar while the first page shows;
    /// `onGone` runs once, after the stack has gone.
    public init(
      screen: UIViewController,
      root: NativeScreenRoot,
      statusBarUnder: UIViewController?,
      onGone: @escaping (PushedScreenExit) -> Void
    ) {
      underneath = Underneath(statusBarSource: statusBarUnder)
      self.screen = screen
      self.root = root
      self.onGone = onGone
      super.init(nibName: nil, bundle: nil)
      viewControllers = [underneath]
      isNavigationBarHidden = true
      delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override public var childForStatusBarStyle: UIViewController? { topViewController }
    override public var childForStatusBarHidden: UIViewController? { topViewController }

    override public func viewDidLoad() {
      super.viewDidLoad()
      view.accessibilityViewIsModal = true
    }

    /// Lays the stack over the root; the screen is pushed once it shows.
    public func show() {
      root?.addStack(self)
    }

    /// The screen hands a chat back: the stack goes, then Flutter acts.
    public func handBack(_ exit: PushedScreenExit) {
      perform(life.handBack(exit))
    }

    /// Takes the screen away without the slide.
    public func close() {
      perform(life.close())
    }

    /// Gone with its window.
    public func end() {
      perform(life.ended())
    }

    override public func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      perform(life.appeared())
    }

    // Said here rather than left to UIKit: VoiceOver's escape has to reach a
    // navigation controller that is a child, not a presentation.
    override public func accessibilityPerformEscape() -> Bool {
      guard viewControllers.count > 1 else { return false }
      popViewController(animated: true)
      return true
    }

    public func navigationController(
      _ navigationController: UINavigationController,
      willShow viewController: UIViewController,
      animated: Bool
    ) {
      guard let content = root?.contentView else { return }
      guard animated, let coordinator = transitionCoordinator else {
        if viewController === underneath { restore(content) }
        return
      }
      let before = (transform: content.transform, alpha: content.alpha)
      // UIKit has set the first page's end state by the time this runs:
      // Flutter's page takes the same one, on UIKit's curve, a back swipe
      // included.
      coordinator.animateAlongsideTransition(
        in: content,
        animation: { [weak self] _ in self?.followFirstPage(content) },
        completion: { context in
          guard context.isCancelled else { return }
          content.transform = before.transform
          content.alpha = before.alpha
        })
    }

    public func navigationController(
      _ navigationController: UINavigationController,
      didShow viewController: UIViewController,
      animated: Bool
    ) {
      perform(
        viewController === underneath ? life.backAtFirstPage() : life.screenShown())
    }

    private func followFirstPage(_ content: UIView) {
      guard let page = underneath.viewIfLoaded, let window = page.window else { return }
      var alpha: CGFloat = 1
      var layer: UIView? = page
      while let current = layer, current !== view {
        alpha *= current.alpha
        layer = current.superview
      }
      let offset = page.convert(page.bounds, to: window).minX
      content.transform = CGAffineTransform(translationX: offset, y: 0)
      content.alpha = alpha
    }

    private func restore(_ content: UIView) {
      content.transform = .identity
      content.alpha = 1
    }

    private func perform(_ action: PushedScreenLife.Action) {
      switch action {
      case .nothing:
        break
      case .push:
        guard let screen else { return }
        self.screen = nil
        // A screen may have learnt the app's light or dark choice before it
        // had a bar to give it to.
        overrideUserInterfaceStyle = screen.overrideUserInterfaceStyle
        pushViewController(screen, animated: true)
      case .popAnimated:
        popToRootViewController(animated: true)
      case .popAtOnce:
        popToRootViewController(animated: false)
      case .remove(let exit):
        screen = nil
        if let content = root?.contentView { restore(content) }
        root?.removeStack(self)
        let gone = onGone
        onGone = nil
        gone?(exit)
      }
    }
  }

  /// The stack's first page: clear, so Flutter's page shows through it. It
  /// hides the bar while it shows, so the bar comes and goes with the
  /// screen, an interrupted back swipe included.
  private final class Underneath: UIViewController {
    private weak var statusBarSource: UIViewController?

    init(statusBarSource: UIViewController?) {
      self.statusBarSource = statusBarSource
      super.init(nibName: nil, bundle: nil)
      navigationItem.backButtonDisplayMode = .minimal
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var preferredStatusBarStyle: UIStatusBarStyle {
      statusBarSource?.preferredStatusBarStyle ?? .default
    }

    override var prefersStatusBarHidden: Bool {
      statusBarSource?.prefersStatusBarHidden ?? false
    }

    override func loadView() {
      let view = UIView()
      view.backgroundColor = nil
      view.isOpaque = false
      view.accessibilityElementsHidden = true
      self.view = view
    }

    override func viewWillAppear(_ animated: Bool) {
      super.viewWillAppear(animated)
      navigationController?.setNavigationBarHidden(true, animated: animated)
    }

    override func viewWillDisappear(_ animated: Bool) {
      super.viewWillDisappear(animated)
      navigationController?.setNavigationBarHidden(false, animated: animated)
    }
  }
#endif
