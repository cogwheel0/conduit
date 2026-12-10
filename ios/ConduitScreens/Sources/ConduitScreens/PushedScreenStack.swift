#if os(iOS)
  import UIKit

  /// The window's root, as a native screen sees it: Flutter's view sits in
  /// `contentView`, and screens are laid over it in a fixed order: the chat
  /// page in `contentView` above Flutter's view, then a pushed screen's
  /// stack, then the drawer.
  @MainActor
  public protocol NativeScreenRoot: AnyObject {
    /// Holds Flutter's view and the chat page: what a pushed screen and the
    /// drawer move aside.
    var contentView: UIView { get }
    /// Which children are up now.
    var slots: RootSlots { get }
    /// Lays `stack` over `contentView`, and hides `contentView` from
    /// VoiceOver while it is there.
    func addStack(_ stack: UIViewController)
    func removeStack(_ stack: UIViewController)
    /// Lays the chat page in `contentView` over Flutter's view, once
    /// Flutter's text field has let go of the keys.
    func addPage(_ page: UIViewController)
    func removePage(_ page: UIViewController)
    /// Lays the drawer over everything, once the text field under it has
    /// let go of the keys.
    func addDrawer(_ drawer: UIViewController)
    func removeDrawer(_ drawer: UIViewController)
  }

  /// A native screen pushed over the app's live view. The stack's first page
  /// is clear and has no bar, so the screen slides in over Flutter's page as
  /// a pushed one does, with the system's back button and back swipe, and
  /// going back reveals Flutter's page as it is. `contentView` moves as a
  /// page under a push does.
  public final class PushedScreenStack: UINavigationController,
    UINavigationControllerDelegate
  {
    private let underneath: Underneath
    private var screen: UIViewController?
    private weak var root: NativeScreenRoot?
    private var life = PushedScreenLife()
    private var onGone: ((PushedScreenExit) -> Void)?
    /// A push or a pop moves `contentView`; a rotation leaves it to them.
    private var moving = false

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
      let toScreen = viewController !== underneath
      guard animated, let coordinator = transitionCoordinator else {
        if !toScreen { restore(content) }
        return
      }
      let swipe = !toScreen && coordinator.isInteractive
      if swipe { perform(life.backSwipeBegan()) }
      moving = true
      // UIKit dims a page a push covers with a view of its own, over
      // Flutter's page already; the slide is not, as Flutter's page is not
      // in the stack. Alongside, in Flutter's view, so it runs on UIKit's
      // curve, and a back swipe drives it and takes it back when cancelled.
      let covered = coveredTransform(width: view.bounds.width)
      coordinator.animateAlongsideTransition(
        in: content,
        animation: { _ in content.transform = toScreen ? covered : .identity },
        completion: { [weak self] context in
          guard let self else { return }
          self.moving = false
          // Covered at the width it has now: a rotation may have come while
          // it moved, and skipped it.
          guard context.isCancelled || toScreen else { return }
          content.transform = self.coveredTransform(width: self.view.bounds.width)
          guard context.isCancelled else { return }
          guard swipe else { return }
          // UIKit is still settling the cancelled pop: what was asked for
          // during the swipe goes on the next turn.
          DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.perform(self.life.backSwipeCancelled())
          }
        })
    }

    override public func viewWillTransition(
      to size: CGSize,
      with coordinator: UIViewControllerTransitionCoordinator
    ) {
      super.viewWillTransition(to: size, with: coordinator)
      // Covered, Flutter's page rests back by a share of the new width.
      coordinator.animate(alongsideTransition: { [weak self] _ in
        guard let self, !self.moving, self.topViewController !== self.underneath,
          let content = self.root?.contentView
        else { return }
        content.transform = self.coveredTransform(width: size.width)
      })
    }

    private func coveredTransform(width: CGFloat) -> CGAffineTransform {
      CGAffineTransform(
        translationX: PushedScreenLife.coveredOffset(
          width: width,
          rightToLeft: view.effectiveUserInterfaceLayoutDirection == .rightToLeft),
        y: 0)
    }

    public func navigationController(
      _ navigationController: UINavigationController,
      didShow viewController: UIViewController,
      animated: Bool
    ) {
      perform(
        viewController === underneath ? life.backAtFirstPage() : life.screenShown())
    }

    private func restore(_ content: UIView) {
      content.transform = .identity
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
