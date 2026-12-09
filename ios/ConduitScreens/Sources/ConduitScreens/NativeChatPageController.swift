#if os(iOS)
  import ConduitStrings
  import UIKit

  /// The native chat page: a page that owns the screen over the live Flutter
  /// view, presented over full screen so Flutter keeps drawing under it (a
  /// plain page meanwhile), and showing the app's open chat: a bar with the
  /// sidebar, the chat's title and model, New Chat and More; the chat's
  /// transcript, for reading (`ChatTranscriptController`); and a way to the
  /// standard chat page, where everything else, sending first, happens.
  ///
  /// The page asks the app for everything through `onHandOff`. Its own
  /// sideways drag, from anywhere a scroller does not keep it
  /// (`ChatPagePanGate`), goes to `onPan`, which the host turns into the
  /// drawer's opening drag; the drawer is presented from this page and moves
  /// its view as it moves Flutter's.
  @MainActor
  public final class NativeChatPageController: UINavigationController {
    /// What the page asks the app to do.
    public enum HandOff: Equatable, Sendable {
      case sidebar
      case pickModel
      case newChat
      case openSettings
      case moreItem(index: Int, revision: Int)
      case stepAside
    }

    /// The page's own drag toward the drawer, in points toward open.
    public enum Pan: Equatable, Sendable {
      case began
      case moved(Double)
      case ended(velocity: Double)
    }

    public var onHandOff: ((HandOff) -> Void)?
    public var onPan: ((Pan) -> Void)?

    /// Called once the page has left the screen for good: dismissed, or gone
    /// with its window.
    public var onGone: (() -> Void)?

    public private(set) var facts: ChatPageFacts
    private let page: ChatPageContentController
    /// The app's open chat, from the page's first view until it has gone.
    private let model: TranscriptModel?
    private var dragging = false
    private var stopped = false
    /// Flutter's scrollers that answer the status bar (its hidden one): off
    /// while the page is up, so the transcript is the only one and UIKit
    /// gives it the tap (with two it gives neither).
    private var underScrollers: [UIScrollView] = []

    /// `client` is the app's client of the in-app host; without one the
    /// page shows no transcript.
    public init(facts: ChatPageFacts, client: ScreenHostClient?) {
      self.facts = facts
      let strings = ChatPageContentController.strings(facts)
      model = client.map {
        TranscriptModel(
          client: $0, namesModels: true, unnamedTool: strings.markdownDetailsGroupUnnamedTool)
      }
      page = ChatPageContentController(model: model, strings: strings)
      super.init(nibName: nil, bundle: nil)
      viewControllers = [page]
      modalPresentationStyle = .overFullScreen
      // The page's bar and its colours decide the status bar, not Flutter.
      modalPresentationCapturesStatusBarAppearance = true
      isToolbarHidden = false
      page.handOff = { [weak self] in self?.onHandOff?($0) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    public override func viewDidLoad() {
      super.viewDidLoad()
      // The navigation controller's own view lays out its bars and content,
      // so it stays. Modal for VoiceOver: the Flutter view under the page is
      // out of reach.
      view.accessibilityViewIsModal = true
      let pan = UIPanGestureRecognizer(target: self, action: #selector(pan(_:)))
      pan.delegate = self
      view.addGestureRecognizer(pan)
      apply()
      if let model { Task { await model.start() } }
    }

    public override func viewWillAppear(_ animated: Bool) {
      super.viewWillAppear(animated)
      if underScrollers.isEmpty, let under = presentingViewController?.view {
        underScrollers = NativeDrawerController.scrollingToTop(in: under)
        for scrollView in underScrollers { scrollView.scrollsToTop = false }
      }
    }

    public override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      // Its keys, not the app's under it.
      becomeFirstResponder()
      UIAccessibility.post(notification: .screenChanged, argument: nil)
    }

    public override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      // A cover presented over it takes it out of the window for a while; it
      // is gone only once dismissed, or with no presenter left.
      guard isBeingDismissed || presentingViewController == nil else { return }
      stop()
      let onGone = self.onGone
      self.onGone = nil
      onGone?()
    }

    /// Lets go of the chat: no frame runs and nothing is followed for the
    /// page any more, and Flutter's scrollers answer the status bar again.
    /// Once; the bridge calls it too when the page goes with its window,
    /// where no disappearance comes.
    public func stop() {
      guard !stopped else { return }
      stopped = true
      page.stop()
      for scrollView in underScrollers { scrollView.scrollsToTop = true }
      underScrollers = []
      if let model { Task { await model.stop() } }
    }

    public override var canBecomeFirstResponder: Bool { true }

    /// The escape gesture opens the sidebar, as back does on Flutter's chat
    /// page.
    public override func accessibilityPerformEscape() -> Bool {
      onHandOff?(.sidebar)
      return true
    }

    public override var keyCommands: [UIKeyCommand]? {
      let strings = ChatPageContentController.strings(facts)
      return [
        UIKeyCommand(
          title: strings.newChat, action: #selector(newChat), input: "n", modifierFlags: .command),
        UIKeyCommand(
          title: strings.settingsTitle, action: #selector(openSettings), input: ",",
          modifierFlags: .command),
      ]
    }

    public override var childForStatusBarStyle: UIViewController? { nil }

    public override var preferredStatusBarStyle: UIStatusBarStyle {
      ChatPageContent(facts, strings: ChatPageContentController.strings(facts)).dark
        ? .lightContent : .darkContent
    }

    /// Shows what the app now tells of its open chat.
    public func show(_ facts: ChatPageFacts) {
      guard facts != self.facts else { return }
      self.facts = facts
      apply()
    }

    private func apply() {
      guard isViewLoaded else { return }
      let content = ChatPageContent(facts, strings: ChatPageContentController.strings(facts))
      let direction: UISemanticContentAttribute =
        content.rightToLeft ? .forceRightToLeft : .forceLeftToRight
      for directed in [view, navigationBar, toolbar] as [UIView?] {
        directed?.semanticContentAttribute = direction
      }
      overrideUserInterfaceStyle = content.dark ? .dark : .light
      let text = Self.color(facts.pageTextColor)
      view.tintColor = text
      page.show(facts, content: content, page: Self.color(facts.pageColor), text: text)
      setNeedsStatusBarAppearanceUpdate()
    }

    // MARK: Leaving

    /// Slides the page out toward the trailing edge, as a page popped does,
    /// or fades it under Reduce Motion, then calls `done`.
    public func slideAway(done: @escaping () -> Void) {
      let rightToLeft = facts.rightToLeft
      let width = view.bounds.width
      let reduce = UIAccessibility.isReduceMotionEnabled
      UIView.animate(
        withDuration: reduce ? 0.2 : 0.3, delay: 0,
        options: [.curveEaseInOut, .beginFromCurrentState],
        animations: { [weak self] in
          guard let self else { return }
          if reduce {
            self.view.alpha = 0
          } else {
            self.view.transform = CGAffineTransform(
              translationX: rightToLeft ? -width : width, y: 0)
          }
        },
        completion: { _ in done() })
    }

    // MARK: Gestures and keys

    @objc private func newChat() { onHandOff?(.newChat) }
    @objc private func openSettings() { onHandOff?(.openSettings) }

    @objc private func pan(_ recognizer: UIPanGestureRecognizer) {
      let towardOpen = { (dx: CGFloat) in Double(self.facts.rightToLeft ? -dx : dx) }
      switch recognizer.state {
      case .began:
        dragging = true
        onPan?(.began)
        onPan?(.moved(towardOpen(recognizer.translation(in: view).x)))
      case .changed:
        guard dragging else { return }
        onPan?(.moved(towardOpen(recognizer.translation(in: view).x)))
      case .ended, .cancelled, .failed:
        guard dragging else { return }
        dragging = false
        let velocity =
          recognizer.state == .ended ? towardOpen(recognizer.velocity(in: view).x) : 0
        onPan?(.ended(velocity: velocity))
      default:
        break
      }
    }

    static func color(_ argb: UInt32) -> UIColor {
      UIColor(
        red: CGFloat((argb >> 16) & 0xFF) / 255, green: CGFloat((argb >> 8) & 0xFF) / 255,
        blue: CGFloat(argb & 0xFF) / 255, alpha: CGFloat((argb >> 24) & 0xFF) / 255)
    }
  }

  extension NativeChatPageController: UIGestureRecognizerDelegate {
    public func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
      guard let pan = recognizer as? UIPanGestureRecognizer else { return true }
      let velocity = pan.velocity(in: view)
      var inTextField = false
      var scrollers: [ChatPagePanGate.Scroller] = []
      var touched = view.hitTest(pan.location(in: view), with: nil)
      while let current = touched, current !== view {
        if current is UITextField || (current as? UITextView)?.isEditable == true {
          inTextField = true
        }
        if let scroller = current as? UIScrollView, let room = Self.sidewaysRoom(scroller) {
          scrollers.append(room)
        }
        touched = current.superview
      }
      return ChatPagePanGate.opensDrawer(
        velocityX: Double(velocity.x), velocityY: Double(velocity.y),
        rightToLeft: facts.rightToLeft, inTextField: inTextField, scrollers: scrollers)
    }

    /// A scroller inside the page waits to see whether the page's drag takes
    /// the touch: the gate has already left it every drag it can scroll.
    public func gestureRecognizer(
      _ recognizer: UIGestureRecognizer,
      shouldBeRequiredToFailBy other: UIGestureRecognizer
    ) -> Bool {
      guard let scroller = other.view as? UIScrollView else { return false }
      return other === scroller.panGestureRecognizer && scroller.isDescendant(of: view)
    }

    /// How far `scroller` can still scroll sideways each way; nil for one
    /// that does not scroll sideways.
    static func sidewaysRoom(_ scroller: UIScrollView) -> ChatPagePanGate.Scroller? {
      let inset = scroller.adjustedContentInset
      let span = scroller.contentSize.width + inset.left + inset.right - scroller.bounds.width
      guard scroller.isScrollEnabled, span > ChatPagePanGate.room else { return nil }
      let fromStart = scroller.contentOffset.x + inset.left
      return ChatPagePanGate.Scroller(
        fingerRight: Double(max(fromStart, 0)), fingerLeft: Double(max(span - fromStart, 0)))
    }
  }

  /// The page's content under its bar: the transcript, the chat's state in
  /// a line over the toolbar, and the toolbar's way to the standard chat
  /// page.
  private final class ChatPageContentController: UIViewController {
    var handOff: ((NativeChatPageController.HandOff) -> Void)? {
      didSet { transcript?.handOff = handOff }
    }

    private let transcript: ChatTranscriptController?
    private let notice = UILabel()
    private let noticeBar = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    private let titleButton = UIButton(type: .system)

    init(model: TranscriptModel?, strings: ConduitStrings) {
      transcript = model.map { ChatTranscriptController(model: $0, strings: strings) }
      super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    static func strings(_ facts: ChatPageFacts) -> ConduitStrings {
      ConduitStrings(languageTag: facts.languageTag)
    }

    override func viewDidLoad() {
      super.viewDidLoad()
      if let transcript {
        addChild(transcript)
        transcript.view.frame = view.bounds
        transcript.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(transcript.view)
        transcript.didMove(toParent: self)
      }
      notice.numberOfLines = 0
      notice.textAlignment = .center
      notice.font = .preferredFont(forTextStyle: .footnote)
      notice.adjustsFontForContentSizeCategory = true
      noticeBar.layer.cornerRadius = 14
      noticeBar.layer.cornerCurve = .continuous
      noticeBar.clipsToBounds = true
      noticeBar.translatesAutoresizingMaskIntoConstraints = false
      notice.translatesAutoresizingMaskIntoConstraints = false
      noticeBar.contentView.addSubview(notice)
      view.addSubview(noticeBar)
      NSLayoutConstraint.activate([
        noticeBar.centerXAnchor.constraint(equalTo: view.centerXAnchor),
        noticeBar.leadingAnchor.constraint(greaterThanOrEqualTo: view.layoutMarginsGuide.leadingAnchor),
        noticeBar.trailingAnchor.constraint(lessThanOrEqualTo: view.layoutMarginsGuide.trailingAnchor),
        noticeBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
        notice.topAnchor.constraint(equalTo: noticeBar.contentView.topAnchor, constant: 6),
        notice.bottomAnchor.constraint(equalTo: noticeBar.contentView.bottomAnchor, constant: -6),
        notice.leadingAnchor.constraint(equalTo: noticeBar.contentView.leadingAnchor, constant: 12),
        notice.trailingAnchor.constraint(equalTo: noticeBar.contentView.trailingAnchor, constant: -12),
      ])
      titleButton.titleLabel?.adjustsFontForContentSizeCategory = true
      titleButton.addAction(
        UIAction { [weak self] _ in self?.handOff?(.pickModel) }, for: .primaryActionTriggered)
      navigationItem.titleView = titleButton
    }

    func stop() { transcript?.stop() }

    /// While the notice shows, the transcript's safe area ends above it, so
    /// the list's last row and its jump button clear it at any text size.
    /// The list's own layout keeps its end in view through the change while
    /// it follows the end.
    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      guard let transcript else { return }
      let clearance =
        noticeBar.isHidden ? 0 : view.safeAreaLayoutGuide.layoutFrame.maxY - noticeBar.frame.minY
      if transcript.additionalSafeAreaInsets.bottom != clearance {
        transcript.additionalSafeAreaInsets.bottom = clearance
      }
    }

    func show(_ facts: ChatPageFacts, content: ChatPageContent, page: UIColor, text: UIColor) {
      loadViewIfNeeded()
      view.backgroundColor = page
      notice.textColor = text.withAlphaComponent(0.7)
      notice.text = content.status
      noticeBar.isHidden = content.status == nil
      view.setNeedsLayout()
      transcript?.show(strings: Self.strings(facts))
      showBar(content, strings: Self.strings(facts), text: text)
    }
    private func showBar(_ content: ChatPageContent, strings: ConduitStrings, text: UIColor) {
      // The title, and under it the model, which picks another.
      var configuration = UIButton.Configuration.plain()
      configuration.titleAlignment = .center
      // One line each, as Flutter's title has: a long title would wrap and
      // push the model out of the bar.
      configuration.titleLineBreakMode = .byTruncatingTail
      configuration.subtitleLineBreakMode = .byTruncatingTail
      configuration.baseForegroundColor = text
      configuration.attributedTitle = AttributedString(
        content.title,
        attributes: AttributeContainer([.font: UIFont.preferredFont(forTextStyle: .headline)]))
      configuration.image = nil
      if let model = content.model {
        configuration.image = UIImage(
          systemName: "chevron.down",
          withConfiguration: UIImage.SymbolConfiguration(textStyle: .caption2))
        configuration.imagePlacement = .trailing
        configuration.imagePadding = 4
        configuration.attributedSubtitle = AttributedString(
          model,
          attributes: AttributeContainer([
            .font: UIFont.preferredFont(forTextStyle: .caption1),
            .foregroundColor: text.withAlphaComponent(0.6),
          ]))
      }
      titleButton.configuration = configuration
      // The app's direction, as the bar has, not the system's.
      titleButton.semanticContentAttribute =
        content.rightToLeft ? .forceRightToLeft : .forceLeftToRight
      titleButton.isUserInteractionEnabled = content.model != nil
      titleButton.accessibilityLabel = content.title
      titleButton.accessibilityValue = content.model
      titleButton.accessibilityHint = content.model == nil ? nil : strings.chooseModel
      titleButton.accessibilityTraits = content.model == nil ? [.header, .staticText] : [.header, .button]
      titleButton.sizeToFit()

      let sidebar = UIBarButtonItem(
        title: nil, image: UIImage(systemName: "sidebar.left"),
        primaryAction: UIAction { [weak self] _ in self?.handOff?(.sidebar) }, menu: nil)
      sidebar.accessibilityLabel = strings.sidebarButtonLabel
      navigationItem.leftBarButtonItem = sidebar

      let newChat = UIBarButtonItem(
        title: nil, image: UIImage(systemName: "square.and.pencil"),
        primaryAction: UIAction { [weak self] _ in self?.handOff?(.newChat) }, menu: nil)
      newChat.accessibilityLabel = strings.newChat
      var trailing = [newChat]
      if !content.moreItems.isEmpty {
        let revision = content.moreRevision
        let actions = content.moreItems.enumerated().map { index, item in
          let action = UIAction(
            title: item.label, image: item.symbol.flatMap { UIImage(systemName: $0) }
          ) { [weak self] _ in self?.handOff?(.moreItem(index: index, revision: revision)) }
          if item.destructive { action.attributes.insert(.destructive) }
          if !item.enabled { action.attributes.insert(.disabled) }
          return action
        }
        let more = UIBarButtonItem(
          title: nil, image: UIImage(systemName: "ellipsis.circle"), primaryAction: nil,
          menu: UIMenu(children: actions))
        more.accessibilityLabel = strings.more
        trailing.insert(more, at: 0)
      }
      navigationItem.rightBarButtonItems = trailing

      let stepAside = UIBarButtonItem(
        title: content.stepAside, image: nil,
        primaryAction: UIAction { [weak self] _ in self?.handOff?(.stepAside) }, menu: nil)
      toolbarItems = [
        UIBarButtonItem(systemItem: .flexibleSpace), stepAside,
        UIBarButtonItem(systemItem: .flexibleSpace),
      ]
    }
  }
#endif
