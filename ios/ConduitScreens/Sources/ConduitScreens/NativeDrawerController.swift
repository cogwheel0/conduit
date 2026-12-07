#if os(iOS)
  import os
  import UIKit

  /// A drawer over the live Flutter view: presented over full screen, so the
  /// view under it stays in the window and keeps drawing, its panel slides
  /// in from the leading edge (the trailing one right to left) with a dimmed
  /// strip of the page beside it.
  ///
  /// Flutter recognises the opening drag and streams it here
  /// (`beginFlutterDrag`, `flutterDragMoved`, `flutterDragEnded`); the
  /// drawer's own pan and a tap on the strip close it. Any movement can be
  /// caught by a finger and follows it from where it stands. Once closed it
  /// dismisses itself and calls `onGone`.
  @MainActor
  public final class NativeDrawerController: UIViewController {
    /// Asks the app to do something for the drawer. Set by the host.
    public var handOff: ((DrawerHandOff) async -> DrawerHandOffOutcome)?

    /// Called once, when the drawer has gone.
    public var onGone: (() -> Void)?

    private var content: UIViewController?
    private let dim = UIView()
    private let panel = UIView()
    private var motion: DrawerMotion
    /// Where the drawer is, or is heading while it animates.
    private var progress = 0.0
    private var animator: UIViewPropertyAnimator?
    /// Where the running animation takes the drawer: open or not.
    private var heading: Bool?
    /// Flutter's view, hidden from VoiceOver while the drawer is up: it is
    /// not a sibling of the drawer, so the drawer being modal alone does not
    /// hide it.
    private weak var under: UIView?
    private var tookKeys = false
    private var presentation = DrawerPresentation()
    /// Where the drawer stood when the drag driving it began: Flutter's
    /// drag, or this drawer's own pan.
    private var flutterDragStart: Double?
    private var panStart: Double?
    private var gone = false

    private static let signposter = OSSignposter(
      subsystem: "app.cogwheel.conduit", category: "NativeDrawer")

    /// `makeContent` makes what the panel shows, given this drawer to hand
    /// off and close through.
    public init(
      windowWidth: CGFloat,
      rightToLeft: Bool,
      makeContent: (NativeDrawerController) -> UIViewController
    ) {
      motion = DrawerMotion(
        width: DrawerMotion.panelWidth(windowWidth: windowWidth), rightToLeft: rightToLeft)
      super.init(nibName: nil, bundle: nil)
      modalPresentationStyle = .overFullScreen
      content = makeContent(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    public override func loadView() {
      let root = DrawerRootView()
      root.onEscape = { [weak self] in self?.close() }
      root.semanticContentAttribute = motion.rightToLeft ? .forceRightToLeft : .forceLeftToRight
      view = root
    }

    public override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .clear
      dim.backgroundColor = UIColor.black.withAlphaComponent(0.3)
      dim.accessibilityElementsHidden = true
      dim.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapStrip)))
      view.addSubview(dim)
      panel.backgroundColor = .systemBackground
      panel.clipsToBounds = true
      view.addSubview(panel)
      if let content {
        addChild(content)
        panel.addSubview(content.view)
        content.didMove(toParent: self)
      }
      let pan = UIPanGestureRecognizer(target: self, action: #selector(pan(_:)))
      pan.delegate = self
      view.addGestureRecognizer(pan)
      apply()
    }

    public override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      motion.width = DrawerMotion.panelWidth(windowWidth: view.bounds.width)
      dim.frame = view.bounds
      let width = CGFloat(motion.width)
      let x = motion.rightToLeft ? view.bounds.width - width : 0
      // The frame is set without the slide, which lives in the transform.
      let slide = panel.transform
      panel.transform = .identity
      panel.frame = CGRect(x: x, y: 0, width: width, height: view.bounds.height)
      panel.transform = slide
      content?.view.frame = panel.bounds
      if animator == nil { apply() }
    }

    public override func viewWillAppear(_ animated: Bool) {
      super.viewWillAppear(animated)
      under = presentingViewController?.view
      under?.accessibilityElementsHidden = true
    }

    public override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      under?.accessibilityElementsHidden = false
    }

    public override var canBecomeFirstResponder: Bool { true }

    public override var keyCommands: [UIKeyCommand]? {
      [UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escape))]
    }

    // MARK: What the host asks

    /// UIKit has presented the drawer, for the button (`opening`) or for a
    /// drag. A close asked for before this stands.
    public func didPresent(opening: Bool) {
      switch presentation.didPresent(opening: opening) {
      case .open: open()
      case .dismiss: leaveScreen()
      case .stay: break
      }
    }

    /// Slides the drawer in, as the bar button does.
    public func open() {
      guard !gone, heading != true, presentation.mayOpen else { return }
      settle(open: true, springVelocity: 0, interactive: false)
    }

    /// Slides the drawer away. Asked again on its way, it keeps going.
    public func close() {
      presentation.askClose()
      guard !gone, heading != false else { return }
      flutterDragStart = nil
      panStart = nil
      settle(open: false, springVelocity: 0, interactive: false)
    }

    public func beginFlutterDrag() {
      guard !gone else { return }
      flutterDragStart = interrupt()
    }

    /// Flutter's drag moved `offset` points toward open. `touchMicros`, the
    /// touch's time on iOS's touch clock (0 in a release build), measures
    /// how far the drawer lags the finger: see the `NativeDrawer` signposts.
    public func flutterDragMoved(_ offset: Double, touchMicros: Int64) {
      guard let start = flutterDragStart else { return }
      progress = motion.progress(from: start, translation: offset)
      apply()
      if touchMicros > 0 {
        let age = (CACurrentMediaTime() - Double(touchMicros) / 1_000_000) * 1000
        Self.signposter.emitEvent("moved", "touch age \(age, format: .fixed(precision: 2)) ms")
      }
    }

    public func flutterDragEnded(velocity: Double) {
      guard flutterDragStart != nil else { return }
      flutterDragStart = nil
      let settle = presentation.release(motion.settle(from: progress, velocity: velocity))
      self.settle(open: settle.open, springVelocity: settle.springVelocity, interactive: true)
    }

    /// Asks the app to do `request`; the drawer goes when that is done or
    /// failed, and stays otherwise.
    @discardableResult
    public func perform(_ request: DrawerHandOff) async -> DrawerHandOffOutcome {
      guard let handOff, !gone else { return .failed }
      let outcome = await handOff(request)
      if outcome.closesDrawer { close() }
      return outcome
    }

    // MARK: Movement

    /// Puts the panel and the dim where `progress` says, without animating.
    private func apply() {
      panel.transform = CGAffineTransform(translationX: CGFloat(motion.offset(at: progress)), y: 0)
      dim.alpha = CGFloat(progress)
    }

    /// Stops any animation where it stands on screen and returns that place.
    private func interrupt() -> Double {
      guard let animator else { return progress }
      let shown = panel.layer.presentation()?.affineTransform().tx ?? panel.transform.tx
      animator.stopAnimation(true)
      self.animator = nil
      heading = nil
      progress = motion.progress(atOffset: Double(shown))
      apply()
      // A fade caught half way shows the drawer whole under the finger.
      view.alpha = 1
      return progress
    }

    private func settle(open: Bool, springVelocity: Double, interactive: Bool) {
      _ = interrupt()
      let animator: UIViewPropertyAnimator
      if UIAccessibility.isReduceMotionEnabled, !interactive {
        // No slide: the drawer fades in where it rests, or fades away. A
        // released drag is not faded: it carries on the finger's own
        // movement to rest, as a released back swipe does.
        if open {
          progress = 1
          apply()
          view.alpha = 0
        }
        animator = UIViewPropertyAnimator(duration: 0.2, curve: .easeInOut) { [weak self] in
          self?.view.alpha = open ? 1 : 0
        }
      } else {
        progress = open ? 1 : 0
        animator = UIViewPropertyAnimator(
          duration: 0,
          timingParameters: UISpringTimingParameters(
            mass: 1, stiffness: 600, damping: 44,
            initialVelocity: CGVector(dx: springVelocity, dy: 0)))
        animator.addAnimations { [weak self] in self?.apply() }
      }
      animator.addCompletion { [weak self] position in
        guard let self, position == .end, self.animator === animator else { return }
        self.animator = nil
        self.heading = nil
        open ? self.didOpen() : self.didClose()
      }
      self.animator = animator
      heading = open
      animator.startAnimation()
    }

    private func didOpen() {
      // Escape reaches the drawer, not the app's shortcuts under it.
      tookKeys = becomeFirstResponder()
      UIAccessibility.post(notification: .screenChanged, argument: content?.view)
    }

    private func didClose() {
      guard !gone else { return }
      gone = true
      if presentation.didClose() { leaveScreen() }
    }

    private func leaveScreen() {
      let presenting = presentingViewController
      let tookKeys = tookKeys
      let finish = { [weak self] in
        // The keys go back to the app's shortcuts.
        if tookKeys { presenting?.becomeFirstResponder() }
        UIAccessibility.post(notification: .screenChanged, argument: nil)
        let onGone = self?.onGone
        self?.onGone = nil
        onGone?()
      }
      if let presenting {
        presenting.dismiss(animated: false, completion: finish)
      } else {
        finish()
      }
    }

    // MARK: Gestures

    @objc private func tapStrip() { close() }

    @objc private func escape() { close() }

    @objc private func pan(_ recognizer: UIPanGestureRecognizer) {
      switch recognizer.state {
      case .began:
        flutterDragStart = nil
        panStart = interrupt()
      case .changed:
        guard let start = panStart else { return }
        let dx = Double(recognizer.translation(in: view).x)
        progress = motion.progress(from: start, translation: motion.towardOpen(dx))
        apply()
      case .ended, .cancelled, .failed:
        guard panStart != nil else { return }
        panStart = nil
        let velocity = motion.towardOpen(Double(recognizer.velocity(in: view).x))
        let settle = presentation.release(motion.settle(from: progress, velocity: velocity))
        self.settle(open: settle.open, springVelocity: settle.springVelocity, interactive: true)
      default:
        break
      }
    }
  }

  extension NativeDrawerController: UIGestureRecognizerDelegate {
    /// Only a sideways drag moves the drawer; an upright one scrolls what it
    /// shows.
    public func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
      guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
      let velocity = pan.velocity(in: view)
      return abs(velocity.x) > abs(velocity.y)
    }
  }

  /// The drawer's root: modal for VoiceOver, and closed by its escape
  /// gesture.
  private final class DrawerRootView: UIView {
    var onEscape: (() -> Void)?

    override init(frame: CGRect) {
      super.init(frame: frame)
      accessibilityViewIsModal = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func accessibilityPerformEscape() -> Bool {
      onEscape?()
      return true
    }
  }
#endif
