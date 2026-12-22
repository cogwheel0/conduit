#if os(iOS)
  import os
  import UIKit

  /// A drawer over the live Flutter view, moving as the sliding Flutter
  /// sidebar does: the top child of the window's root, so the view under it
  /// stays in the window and keeps drawing, its panel slides in from the
  /// leading edge (the trailing one right to left) and pushes Flutter's page
  /// aside, whose corners round to the screen's while a grey veil and a
  /// hairline edge come up on it. Nothing dims it. A light tap marks coming
  /// to rest.
  ///
  /// The panel and the page are moved together, in one animation, by this
  /// controller: the root's content view (Flutter's view, and the native chat
  /// page over it) is the page, moved by its layer, and the veil and edge
  /// are drawn over it here, so the two cannot drift apart.
  ///
  /// Flutter recognises the opening drag and streams it here
  /// (`beginFlutterDrag`, `flutterDragMoved`, `flutterDragEnded`); the
  /// drawer's own pan and a tap on the page beside it close it. Any
  /// movement can be caught by a finger and follows it from where it stands.
  /// Once closed it puts the page back, closes what it opened, leaves the
  /// root and calls `onGone`.
  @MainActor
  public final class NativeDrawerController: UIViewController {
    /// Asks the app to do something for the drawer. Set by the host.
    public var handOff: ((DrawerHandOff) async -> DrawerHandOffOutcome)?

    /// Called once, when the drawer has gone.
    public var onGone: (() -> Void)?

    /// Told whether the archived chats show in the panel: they page into
    /// the list the app's sidebar shares, which the app leaves to them
    /// meanwhile and sets back after. Set by the host.
    public var onArchivedShown: ((Bool) -> Void)?

    /// Told the history the switcher picked, `chats` or `hermes`: the
    /// choice is Flutter's sidebar's, which it keeps. Set by the host.
    public var onHistoryChosen: ((String) -> Void)?

    /// Told what Flutter shows each time it changes. Set by the content.
    public var onShown: ((DrawerShown) -> Void)?

    /// What Flutter shows under the drawer, and how its page looks.
    public var shown = DrawerShown() {
      didSet {
        guard shown != oldValue else { return }
        onShown?(shown)
        lookChanged()
      }
    }

    private var content: UIViewController?
    /// Takes the taps on the page beside the panel; draws nothing.
    private let strip = UIView()
    private let panel = UIView()
    /// The veil and the edge over the pushed page, moved with it.
    private let pageVeil = UIView()
    private let pageEdge = UIView()
    private var motion: DrawerMotion
    /// Where the drawer is, or is heading while it animates.
    private var progress = 0.0
    private var animator: UIViewPropertyAnimator?
    /// Where the running animation takes the drawer: open or not.
    private var heading: Bool?
    /// Follows a settle frame by frame, for the landing tap.
    private var landing: CADisplayLink?
    private var feedback = DrawerSettleFeedback()
    private let tap = UIImpactFeedbackGenerator(style: .light)
    private weak var root: NativeScreenRoot?
    /// The root's content view: the page this drawer pushes aside, hidden
    /// from VoiceOver while the drawer is up (the drawer being modal hides
    /// its siblings too; this stays as a second hold).
    private weak var under: UIView?
    /// The window's own colour, shown at the page's rounded corners while
    /// the drawer is up, and put back after.
    private var windowColor: UIColor??
    /// The page's scroll views a tap on the status bar would scroll, told
    /// not to while the drawer is up: UIKit scrolls none while more than one
    /// on screen allows it, and Flutter's view keeps one of its own.
    private var pageScrollViews: [UIScrollView] = []
    private var tookKeys = false
    private var presentation = DrawerPresentation()
    let opened = OpenedPresentations()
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
      root: NativeScreenRoot,
      rightToLeft: Bool,
      shown: DrawerShown,
      makeContent: (NativeDrawerController) -> UIViewController
    ) {
      self.root = root
      under = root.contentView
      motion = DrawerMotion(
        width: DrawerMotion.panelWidth(windowWidth: root.contentView.bounds.width),
        rightToLeft: rightToLeft)
      self.shown = shown
      super.init(nibName: nil, bundle: nil)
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
      for cover in [pageVeil, pageEdge] {
        cover.isUserInteractionEnabled = false
        cover.accessibilityElementsHidden = true
        cover.layer.cornerCurve = .continuous
        view.addSubview(cover)
      }
      pageEdge.layer.borderWidth = DrawerMotion.pageEdgeWidth
      strip.backgroundColor = .clear
      strip.accessibilityElementsHidden = true
      strip.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapStrip)))
      view.addSubview(strip)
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
      lookChanged()
      apply()
    }

    public override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      motion.width = DrawerMotion.panelWidth(windowWidth: view.bounds.width)
      strip.frame = view.bounds
      let width = CGFloat(motion.width)
      let x = motion.rightToLeft ? view.bounds.width - width : 0
      // Frames are set without the slide, which lives in the transforms.
      for (moved, frame) in [
        (panel, CGRect(x: x, y: 0, width: width, height: view.bounds.height)),
        (pageVeil, view.bounds), (pageEdge, view.bounds),
      ] {
        let slide = moved.transform
        moved.transform = .identity
        moved.frame = frame
        moved.transform = slide
      }
      content?.view.frame = panel.bounds
      if animator == nil { apply() }
    }

    public override func viewWillAppear(_ animated: Bool) {
      super.viewWillAppear(animated)
      under?.accessibilityElementsHidden = true
      if let under, pageScrollViews.isEmpty {
        pageScrollViews = Self.scrollingToTop(in: under)
        for scrollView in pageScrollViews { scrollView.scrollsToTop = false }
      }
      if let window = under?.window, windowColor == nil {
        windowColor = .some(window.backgroundColor)
        window.backgroundColor = Self.color(shown.pageColor)
      }
      apply()
    }

    public override var canBecomeFirstResponder: Bool { true }

    /// Escape, while the content has not taken the keys for its own.
    public override var keyCommands: [UIKeyCommand]? {
      guard isFirstResponder else { return nil }
      return [UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escape))]
    }

    // MARK: What the host asks

    /// Lays the drawer over the root, sliding in for the button
    /// (`opening`); a drag moves it otherwise.
    public func show(opening: Bool) {
      root?.addDrawer(self)
      view.layoutIfNeeded()
      if opening { open() }
    }

    /// Gone with its window, without the slide.
    public func end() {
      _ = interrupt()
      didClose()
    }

    /// Slides the drawer in, as the bar button does.
    public func open() {
      guard !gone, heading != true, presentation.mayOpen else { return }
      settle(open: true, springVelocity: 0)
    }

    /// Slides the drawer away. Asked again on its way, it keeps going.
    public func close() {
      presentation.askClose()
      guard !gone, heading != false else { return }
      flutterDragStart = nil
      panStart = nil
      settle(open: false, springVelocity: 0)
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
      self.settle(open: settle.open, springVelocity: settle.springVelocity)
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

    /// The content shows the archived chats, or no longer does.
    public func archivedShown(_ shown: Bool) { onArchivedShown?(shown) }

    /// The switcher picked history `history`.
    public func historyChosen(_ history: String) { onHistoryChosen?(history) }

    // MARK: Movement

    /// Puts the panel, the page and its veil and edge where `progress`
    /// says. Inside an animation block, they animate together.
    private func apply() {
      let panelShift = CGAffineTransform(translationX: CGFloat(motion.offset(at: progress)), y: 0)
      let pageShift = CGAffineTransform(translationX: CGFloat(motion.pageOffset(at: progress)), y: 0)
      let frame = DrawerMotion.pageFrame(at: progress, cornerRadius: shown.pageCornerRadius)
      panel.transform = panelShift
      for page in [pageVeil, pageEdge] {
        page.transform = pageShift
        page.layer.cornerRadius = CGFloat(frame.cornerRadius)
      }
      pageVeil.alpha = CGFloat(frame.veilAlpha)
      pageEdge.alpha = CGFloat(frame.edgeAlpha)
      if let under {
        under.transform = pageShift
        under.layer.cornerCurve = .continuous
        under.layer.cornerRadius = CGFloat(frame.cornerRadius)
        // Clipped from the first frame until the page is put back: the flag
        // does not animate, so following `progress`, which a close sets to
        // its end before the spring runs, would square the corners at once.
        under.layer.masksToBounds = true
      }
    }

    /// The page as it was: in place, square, its window's own colour, and
    /// in reach of VoiceOver.
    private func restorePage() {
      for scrollView in pageScrollViews { scrollView.scrollsToTop = true }
      pageScrollViews = []
      if let under {
        under.accessibilityElementsHidden = false
        under.transform = .identity
        under.layer.cornerRadius = 0
        under.layer.masksToBounds = false
      }
      if let windowColor {
        under?.window?.backgroundColor = windowColor
        self.windowColor = nil
      }
    }

    /// The page's colours changed: the veil greys toward its text, and its
    /// edge is drawn in it.
    private func lookChanged() {
      guard isViewLoaded else { return }
      let page = Self.color(shown.pageColor)
      let text = Self.color(shown.pageTextColor)
      pageVeil.backgroundColor = Self.mix(page, text, DrawerMotion.pageVeilTone)
      pageEdge.layer.borderColor = text.cgColor
      if windowColor != nil { under?.window?.backgroundColor = page }
      apply()
    }

    /// Stops any animation where it stands on screen and returns that place.
    private func interrupt() -> Double {
      feedback.interrupted()
      stopFollowingLanding()
      guard let animator else { return progress }
      let shown = panel.layer.presentation()?.affineTransform().tx ?? panel.transform.tx
      animator.stopAnimation(true)
      self.animator = nil
      heading = nil
      progress = motion.progress(atOffset: Double(shown))
      apply()
      return progress
    }

    /// Settles open or closed on Flutter's spring (mass 1, stiffness 600,
    /// damping 44). Under Reduce Motion it is there at once, as Flutter's
    /// drawer jumps when animations are off.
    private func settle(open: Bool, springVelocity: Double) {
      _ = interrupt()
      feedback.settling(open: open)
      // The search's keyboard goes with the drawer, not after it.
      if !open { content?.view.endEditing(true) }
      progress = open ? 1 : 0
      heading = open
      if UIAccessibility.isReduceMotionEnabled {
        apply()
        landed(distance: 0)
        heading = nil
        open ? didOpen() : didClose()
        return
      }
      let animator = UIViewPropertyAnimator(
        duration: 0,
        timingParameters: UISpringTimingParameters(
          mass: 1, stiffness: 600, damping: 44,
          initialVelocity: CGVector(dx: springVelocity, dy: 0)))
      animator.addAnimations { [weak self] in self?.apply() }
      animator.addCompletion { [weak self] position in
        guard let self, position == .end, self.animator === animator else { return }
        self.animator = nil
        // Layout skips the page while the spring runs: a width change on the
        // way (a rotation) is put right where it comes to rest.
        self.apply()
        self.heading = nil
        self.landed(distance: 0)
        self.stopFollowingLanding()
        open ? self.didOpen() : self.didClose()
      }
      self.animator = animator
      tap.prepare()
      followLanding()
      animator.startAnimation()
    }

    /// Watches the settle each frame: it taps once it lands within a point
    /// of its end, before the spring comes to rest.
    private func followLanding() {
      stopFollowingLanding()
      let link = CADisplayLink(target: LandingTarget(self), selector: #selector(LandingTarget.step))
      link.add(to: .main, forMode: .common)
      landing = link
    }

    private func stopFollowingLanding() {
      landing?.invalidate()
      landing = nil
    }

    fileprivate func stepLanding() {
      guard let heading else { return stopFollowingLanding() }
      let shown = Double(panel.layer.presentation()?.affineTransform().tx ?? panel.transform.tx)
      landed(distance: abs(shown - motion.offset(at: heading ? 1 : 0)))
    }

    private func landed(distance: Double) {
      if feedback.moved(distanceToTarget: distance) { tap.impactOccurred() }
    }

    private func didOpen() {
      // The keys reach the drawer's shortcuts (its content's, where it has
      // them), not the page's under it. Once: settling open again leaves
      // them where they are, the search field's caret included.
      if !tookKeys { tookKeys = content?.becomeFirstResponder() == true || becomeFirstResponder() }
      UIAccessibility.post(notification: .screenChanged, argument: content?.view)
    }

    private func didClose() {
      guard presentation.leave() else { return }
      gone = true
      opened.close(from: self)
      restorePage()
      root?.removeDrawer(self)
      UIAccessibility.post(notification: .screenChanged, argument: nil)
      let onGone = self.onGone
      self.onGone = nil
      onGone?()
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
        self.settle(open: settle.open, springVelocity: settle.springVelocity)
      default:
        break
      }
    }

    #if DEBUG
      private static let keysLog = Logger(
        subsystem: "app.cogwheel.conduit", category: "NativeDrawer")

      /// Says what holds the keys as a row's menu shows or goes: a keyboard
      /// once rose under one.
      func logKeys(menuShown: Bool) {
        let moment = menuShown ? "row-menu-shown" : "row-menu-ended"
        let holder = keysHolder()
        Self.keysLog.notice("\(moment, privacy: .public) keys=\(holder, privacy: .public)")
      }

      private func keysHolder() -> String {
        KeysProbe.found = nil
        UIApplication.shared.sendAction(
          #selector(UIResponder.conduitReportKeys(_:)), to: nil, from: nil, for: nil)
        guard let holder = KeysProbe.found, !(holder is UIWindow), !(holder is UIApplication),
          holder !== UIApplication.shared.delegate
        else { return "none" }
        let field = holder is UITextInput
        let chain = sequence(first: holder, next: \.next)
        if chain.contains(where: { $0 === self }) { return field ? "drawer-field" : "drawer" }
        if chain.contains(where: { $0 is NativeChatPageController }) {
          return field ? "page-field" : "page"
        }
        if let under, chain.contains(where: { $0 === under }) {
          return field ? "flutter-text-input" : "flutter"
        }
        return "other"
      }
    #endif

    /// Every scroller under `view` that answers a tap on the status bar.
    static func scrollingToTop(in view: UIView) -> [UIScrollView] {
      var found = view.subviews.flatMap(scrollingToTop(in:))
      if let scrollView = view as? UIScrollView, scrollView.scrollsToTop { found.append(scrollView) }
      return found
    }

    // MARK: Colours

    static func color(_ argb: UInt32) -> UIColor {
      UIColor(
        red: CGFloat((argb >> 16) & 0xFF) / 255, green: CGFloat((argb >> 8) & 0xFF) / 255,
        blue: CGFloat(argb & 0xFF) / 255, alpha: CGFloat((argb >> 24) & 0xFF) / 255)
    }

    /// `amount` of the way from `from` to `to`, as Flutter's `Color.lerp`.
    static func mix(_ from: UIColor, _ to: UIColor, _ amount: Double) -> UIColor {
      var a = (r: CGFloat(0), g: CGFloat(0), b: CGFloat(0), al: CGFloat(0))
      var b = a
      from.getRed(&a.r, green: &a.g, blue: &a.b, alpha: &a.al)
      to.getRed(&b.r, green: &b.g, blue: &b.b, alpha: &b.al)
      let t = CGFloat(amount)
      return UIColor(
        red: a.r + (b.r - a.r) * t, green: a.g + (b.g - a.g) * t, blue: a.b + (b.b - a.b) * t,
        alpha: a.al + (b.al - a.al) * t)
    }
  }

  /// The display link's target, holding the drawer weakly: a link retains
  /// its target, and the drawer owns the link.
  private final class LandingTarget: NSObject {
    weak var drawer: NativeDrawerController?

    init(_ drawer: NativeDrawerController) { self.drawer = drawer }

    @objc func step() {
      MainActor.assumeIsolated { drawer?.stepLanding() }
    }
  }

  extension NativeDrawerController: OpensPresentations {}

  #if DEBUG
    @MainActor
    private enum KeysProbe {
      static weak var found: UIResponder?
    }

    extension UIResponder {
      @objc fileprivate func conduitReportKeys(_ sender: Any?) {
        KeysProbe.found = self
      }
    }
  #endif

  extension NativeDrawerController: UIGestureRecognizerDelegate {
    /// Only a sideways drag moves the drawer; an upright one scrolls what it
    /// shows.
    public func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
      guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
      let velocity = pan.velocity(in: view)
      return abs(velocity.x) > abs(velocity.y)
    }

    /// A drag in a text field (the search field) moves its cursor and
    /// selection, as a Flutter text field keeps its drags from the sidebar.
    public func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
      var view = touch.view
      while let current = view, current !== self.view {
        if current is UITextField { return false }
        view = current.superview
      }
      return true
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
