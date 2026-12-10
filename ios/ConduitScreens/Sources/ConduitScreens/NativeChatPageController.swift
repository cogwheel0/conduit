#if os(iOS)
  import ConduitProtocol
  import ConduitStrings
  import UIKit
  import os

  /// The native chat page: a page that owns the screen over the live Flutter
  /// view, a child of the window's root laid over Flutter's view, which keeps
  /// drawing under it (a plain page meanwhile), and showing the app's open
  /// chat: a bar with the
  /// sidebar, the chat's title and model, New Chat and More; the chat's
  /// transcript (`ChatTranscriptController`); and under it one floating
  /// stack of the chat's state and the composer, which sends text. What the
  /// page has not got yet is in the standard chat page, one step aside.
  ///
  /// The page asks the app for everything through `onHandOff`. Its own
  /// sideways drag, from anywhere a scroller does not keep it
  /// (`ChatPagePanGate`), goes to `onPan`, which the host turns into the
  /// drawer's opening drag; the drawer moves this page with Flutter's view.
  /// The host lays it and takes it away (`stop` as it goes); what it opened
  /// over the window goes with it (`closeOpened`).
  @MainActor
  public final class NativeChatPageController: UINavigationController {
    /// What the page asks the app to do.
    public enum HandOff: Equatable, Sendable {
      case sidebar
      case pickModel
      case newChat
      case openSettings
      /// Turn the temporary chat switch on or off, as the top bar's does.
      case setTemporary(Bool)
      /// Open Computer: Flutter's page over the chat, which the page leaves
      /// the screen to while it is up.
      case openComputer
      /// Open the chat with this id (a copy the page made), as the sidebar
      /// does.
      case openChat(String)
      /// Flutter's Chat Settings sheet, and a Hermes chat's Context & Usage,
      /// which the page leaves the screen to while they are up.
      case chatSettings
      case hermesContext
      case stepAside
      /// The composer now holds `text` for the chat `chatId` (nil: a new
      /// chat); `revision` counts the page's edits.
      case draft(text: String, chatId: String?, revision: Int)
      /// Step aside, then open the composer's attach menu.
      case attach
      /// Start the app's dictation; the page stays and draws it.
      case dictate
      /// Stop dictating: the words so far stay.
      case stopDictation
      /// Stop dictating and keep nothing: no words, no audio sent, the draft
      /// as it was.
      case cancelDictation
      /// The page is about to send the draft as its send `number`.
      case sendStarted(Int)
      /// The page's send `number` was taken, or refused.
      case sendSettled(Int, accepted: Bool)
      /// Run the attach panel's action `id`, as the standard page's panel
      /// does; one the standard page draws steps aside first.
      case attachAction(String)
      /// Attach the files the page's pickers picked and copied, shown as
      /// `names`; photos when `images`.
      /// `token` is the one the app opened the picker with.
      case attachFiles(paths: [String], names: [String], images: Bool, token: Int)
      /// Take the tray item `key` out of the composer's tray.
      case removeAttachment(String)
      /// Read the answer `messageIds` names aloud (a response's in order),
      /// or the version `version` shown in its place; the page stays.
      case readAloud(messageIds: [String], version: Int?)
      /// Stop reading aloud; the page stays.
      case stopReadAloud
      /// The person pressed the action the composer's notice `revision`
      /// offered (Retry).
      case composerNoticeAction(Int)
    }

    /// The page's own drag toward the drawer, in points toward open.
    public enum Pan: Equatable, Sendable {
      case began
      case moved(Double)
      case ended(velocity: Double)
    }

    public var onHandOff: ((HandOff) -> Void)? {
      didSet { page.appHandOff = onHandOff }
    }

    /// The app's attach panel, which the page shows in place of its
    /// keyboard; without one, plus steps aside to the standard page's.
    public weak var panelSource: ChatAttachmentPanelSource? {
      didSet { page.panelSource = panelSource }
    }

    /// Reads a web page into the composer's context, for the picker token
    /// it was asked with: the answer is nil when it did, else why not.
    public var onAttachWebPage:
      ((String, Int, @escaping (Result<WebPageRefusal?, Error>) -> Void) -> Void)?
    {
      didSet { page.onAttachWebPage = onAttachWebPage }
    }
    public var onPan: ((Pan) -> Void)?

    /// Flutter's view under the page.
    public weak var flutterView: UIView?

    let opened = OpenedPresentations()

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
      page = ChatPageContentController(model: model, client: client, strings: strings)
      super.init(nibName: nil, bundle: nil)
      viewControllers = [page]
      isToolbarHidden = true
      page.handOff = { [weak self] in self?.handOff($0) }
    }

    /// Anything but a draft edit or read-aloud takes the page's keyboard
    /// away first: the drawer, a sheet or the standard page comes next. An
    /// edit in the composer does not go to the standard page: it ends.
    private func handOff(_ request: HandOff) {
      switch request {
      case .draft, .readAloud, .stopReadAloud, .stopDictation, .cancelDictation, .sendStarted,
        .sendSettled, .attachAction, .attachFiles, .removeAttachment, .composerNoticeAction,
        .setTemporary:
        break
      case .dictate:
        // The field takes no typing while dictation writes the draft.
        view.endEditing(true)
      case .stepAside, .attach, .openComputer, .chatSettings, .hermesContext:
        page.cancelEdit()
        view.endEditing(true)
      case .sidebar, .pickModel, .newChat, .openSettings, .openChat:
        view.endEditing(true)
      }
      onHandOff?(request)
    }

    /// How loud the app's dictation hears the person, 0 to 10.
    public func dictationLevel(_ level: Int) {
      guard isViewLoaded, UIApplication.shared.applicationState == .active else { return }
      page.dictationLevel(level)
    }

    /// Presents a system picker for the app's composer, which has checked
    /// the chat takes what it picks.
    /// `token` goes back with what it picks.
    public func presentPicker(_ picker: ChatPicker, token: Int) {
      guard isViewLoaded, presentedViewController == nil else { return }
      page.presentPicker(picker, token: token)
    }

    /// Asks for a web page's address for the app's composer; `token` goes
    /// back with it.
    public func askWebPage(token: Int) {
      guard isViewLoaded, presentedViewController == nil else { return }
      page.askWebPage(token: token)
    }

    /// Shows the personal settings of `targets` (the composer's tools,
    /// filters and pipe that have them), in the page's own sheet.
    public func presentToolSettings(_ targets: [ToolSettingsTarget]) {
      guard isViewLoaded, presentedViewController == nil, !targets.isEmpty else { return }
      page.presentToolSettings(targets)
    }

    /// Shows the person's MCP servers' prompts and resources, in the
    /// page's own sheet; Insert puts one at the composer's caret.
    public func presentMcpContent() {
      guard isViewLoaded, presentedViewController == nil else { return }
      page.presentMcpContent()
    }

    /// Where the person is reading, for the standard page to open there.
    public func readingPlace() -> ReadingPlace? {
      page.readingPlace()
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
      quietFlutterScrollers()
    }

    /// Flutter's scrollers under the page stop answering a tap on the status
    /// bar, which is the transcript's. Asked again once the drawer has gone:
    /// a drawer that was up as the page came had quieted them itself, and
    /// puts them back as it goes.
    public func quietFlutterScrollers() {
      guard !stopped, let under = flutterView else { return }
      let found = NativeDrawerController.scrollingToTop(in: under)
      for scrollView in found { scrollView.scrollsToTop = false }
      underScrollers += found
    }

    public override func viewDidAppear(_ animated: Bool) {
      super.viewDidAppear(animated)
      takeKeys()
      UIAccessibility.post(notification: .screenChanged, argument: nil)
    }

    /// Takes the keys from the app's view under it, but not from a field in
    /// a sheet over the window: UIKit gives them back to the page once that
    /// goes.
    public func takeKeys() {
      if presentedViewController == nil { becomeFirstResponder() }
    }

    /// Lets go of the chat: no frame runs and nothing is followed for the
    /// page any more, and Flutter's scrollers answer the status bar again.
    /// Once, as the page goes.
    public func stop() {
      guard !stopped else { return }
      stopped = true
      page.stop()
      for scrollView in underScrollers { scrollView.scrollsToTop = true }
      underScrollers = []
      if let model { Task { await model.stop() } }
    }

    /// Closes what the page opened over the window (its pickers, alerts and
    /// sheets): what they were for belongs to the page.
    public func closeOpened() {
      opened.close(from: self)
    }

    public override var canBecomeFirstResponder: Bool { true }

    /// The escape gesture opens the sidebar, as back does on Flutter's chat
    /// page.
    public override func accessibilityPerformEscape() -> Bool {
      handOff(.sidebar)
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
      let draftOnly = facts.withoutDraft == self.facts.withoutDraft
      self.facts = facts
      // Each edit typed here comes back counted: only the composer hears it,
      // the bar and the list are not drawn again for it.
      if draftOnly, isViewLoaded {
        page.showDraft(facts)
      } else {
        apply()
      }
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
      // The root answers the status bar with this page's.
      setNeedsStatusBarAppearanceUpdate()
      parent?.setNeedsStatusBarAppearanceUpdate()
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

    @objc private func newChat() { handOff(.newChat) }
    @objc private func openSettings() { handOff(.openSettings) }

    @objc private func pan(_ recognizer: UIPanGestureRecognizer) {
      let towardOpen = { (dx: CGFloat) in Double(self.facts.rightToLeft ? -dx : dx) }
      switch recognizer.state {
      case .began:
        dragging = true
        view.endEditing(true)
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

  extension NativeChatPageController: OpensPresentations {}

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

  /// The page's colour fading in from clear, under the floating stack.
  private final class StackFade: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    var color: UIColor = .systemBackground {
      didSet { update() }
    }

    private func update() {
      let gradient = layer as! CAGradientLayer
      let resolved = color.resolvedColor(with: traitCollection)
      gradient.colors = [resolved.withAlphaComponent(0).cgColor, resolved.cgColor]
      gradient.locations = [0, 0.45]
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      update()
    }
  }

  /// The page's content under its bar: the transcript, and under it one
  /// floating stack of the chat's state (a capsule) and the composer, which
  /// rides the keyboard. The transcript's end follows the stack.
  private final class ChatPageContentController: UIViewController {
    var handOff: ((NativeChatPageController.HandOff) -> Void)? {
      didSet { transcript?.handOff = handOff }
    }
    weak var panelSource: ChatAttachmentPanelSource?
    /// The app's own hand-off, past the page: a send's answer reaches the
    /// app even when the page has gone meanwhile.
    var appHandOff: ((NativeChatPageController.HandOff) -> Void)?
    var onAttachWebPage: ((String, Int, @escaping (Result<WebPageRefusal?, Error>) -> Void) -> Void)?
    private let picks = NativePicks()

    private let model: TranscriptModel?
    /// The app's client of the in-app host, for the page's own sheets.
    private let client: ScreenHostClient?
    /// The sheets the page opened over itself, which close with it.
    private weak var toolSettings: ToolSettingsSheet?
    private weak var mcpContent: McpContentSheet?
    private let transcript: ChatTranscriptController?
    private let notice = UILabel()
    private let noticeBar = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    /// Stops a reading of an answer the page does not show (another chat's,
    /// or one deleted): the answer's own Stop is out of reach.
    private let stopReading = UIButton(configuration: .gray())
    /// Over the composer while a question is edited in it: "Editing" and
    /// Cancel.
    private let editingBar = UIStackView()
    private let editingLabel = UILabel()
    private let editingCancel = UIButton(type: .system)
    /// The question edited in the composer, and its words when the edit
    /// began. The field is the edit's own meanwhile: nothing typed goes to
    /// Flutter's composer, whose draft comes back when the edit ends.
    private var edits = ComposerEditing()
    private var editingQuestion: ComposerEditing.Edit? { edits.current }
    private let composer = ChatComposerView()
    private let stack = UIStackView()
    private let titleButton = UIButton(type: .system)
    private var facts = ChatPageFacts()
    private var strings: ConduitStrings
    private var draft = SharedDraft()
    private var ink: UIColor = .label
    private var paper: UIColor = .systemBackground
    /// Under 26, the page's colour under the stack, so text that scrolls
    /// under it does not show between the pill and the screen's edge.
    private let fade = StackFade()
    /// The services refused a send because a reply runs, while neither the
    /// app nor the page knew of one: the button is Stop until they agree
    /// again, so the person can end whatever the services see running.
    private var refusedAsRunning = false
    /// A refused send's text on its way back into the field, kept until
    /// Flutter's composer, which keeps the draft, has taken it.
    private var heldText: SendRecovery.HeldText?
    /// Sends of the draft, counted for the app to note each one's saved
    /// recordings: across every page, as the app's composer outlives one.
    private static var sends = 0
    /// The chat's state the capsule shows when nothing is dictated.
    private var status: String?
    /// When the dictation began recording, and the capsule's clock.
    private var recordingSince: Date?
    private var recordingClock: Timer?
    /// The dictation's state VoiceOver last heard of.
    private var announced: DictationFace.Status?
    /// The notices to say here, each once it can be seen.
    private var notices = PageNotices()

    init(model: TranscriptModel?, client: ScreenHostClient?, strings: ConduitStrings) {
      self.model = model
      self.client = client
      self.strings = strings
      transcript = model.map { ChatTranscriptController(model: $0, strings: strings) }
      super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    static func strings(_ facts: ChatPageFacts) -> ConduitStrings {
      ConduitStrings(languageTag: facts.languageTag)
    }

    override func present(
      _ presented: UIViewController, animated: Bool, completion: (() -> Void)? = nil
    ) {
      recordOpened(presented)
      super.present(presented, animated: animated, completion: completion)
    }

    override func viewDidLoad() {
      super.viewDidLoad()
      if let transcript {
        addChild(transcript)
        transcript.view.frame = view.bounds
        transcript.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(transcript.view)
        transcript.didMove(toParent: self)
        transcript.onFollowUp = { [weak self] text in self?.send(text, typed: nil) }
        transcript.onTapList = { [weak self] in self?.composer.endEditing() }
        transcript.onEdit = { [weak self] id, text in self?.beginEdit(id, text: text) }
        transcript.answering = { [weak self] in self?.answering ?? false }
        transcript.temporaryChat = { [weak self] in self?.facts.temporary ?? false }
      }
      model?.onTextBack = { [weak self] text, chatId in self?.putBack(text, chatId: chatId) }
      notice.numberOfLines = 0
      notice.textAlignment = .center
      notice.font = .preferredFont(forTextStyle: .footnote)
      notice.adjustsFontForContentSizeCategory = true
      noticeBar.layer.cornerRadius = 14
      noticeBar.layer.cornerCurve = .continuous
      noticeBar.clipsToBounds = true
      notice.translatesAutoresizingMaskIntoConstraints = false
      noticeBar.contentView.addSubview(notice)
      NSLayoutConstraint.activate([
        notice.topAnchor.constraint(equalTo: noticeBar.contentView.topAnchor, constant: 6),
        notice.bottomAnchor.constraint(equalTo: noticeBar.contentView.bottomAnchor, constant: -6),
        notice.leadingAnchor.constraint(equalTo: noticeBar.contentView.leadingAnchor, constant: 12),
        notice.trailingAnchor.constraint(equalTo: noticeBar.contentView.trailingAnchor, constant: -12),
      ])

      composer.onEdit = { [weak self] text in self?.edited(text) }
      composer.onPrimary = { [weak self] in self?.primary() }
      composer.onDictate = { [weak self] in self?.handOff?(.dictate) }
      composer.onStopDictation = { [weak self] in self?.handOff?(.stopDictation) }
      composer.onCancelDictation = { [weak self] in self?.handOff?(.cancelDictation) }
      composer.onAttach = { [weak self] in self?.togglePanel() }
      composer.onRemoveAttachment = { [weak self] key in self?.handOff?(.removeAttachment(key)) }
      composer.onSwitchOff = { [weak self] id in self?.handOff?(.attachAction(id)) }
      composer.onShowAttachmentError = { [weak self] words in self?.say(words) }
      picks.onPicked = { [weak self] paths, names, images, token in
        self?.handOff?(.attachFiles(paths: paths, names: names, images: images, token: token))
      }
      picks.onNotCopied = { [weak self] count in
        guard let self else { return }
        PageLog.log.notice("pick-not-copied")
        self.notices.page(self.strings.nativeChatPagePicksNotCopied(count: count))
        self.sayWaiting()
      }

      stopReading.configuration?.image = UIImage(systemName: "speaker.wave.2")
      stopReading.configuration?.imagePadding = 6
      stopReading.configuration?.cornerStyle = .capsule
      stopReading.isHidden = true
      stopReading.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      stopReading.addAction(
        UIAction { [weak self] _ in self?.handOff?(.stopReadAloud) }, for: .primaryActionTriggered)

      editingLabel.font = .preferredFont(forTextStyle: .footnote)
      editingLabel.adjustsFontForContentSizeCategory = true
      editingLabel.numberOfLines = 0
      editingLabel.textColor = .secondaryLabel
      let pencil = UIImageView(image: UIImage(systemName: "pencil"))
      pencil.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .footnote)
      pencil.tintColor = .secondaryLabel
      pencil.setContentHuggingPriority(.required, for: .horizontal)
      pencil.isAccessibilityElement = false
      editingCancel.titleLabel?.font = .preferredFont(forTextStyle: .footnote)
      editingCancel.titleLabel?.adjustsFontForContentSizeCategory = true
      editingCancel.setContentHuggingPriority(.required, for: .horizontal)
      editingCancel.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      editingCancel.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
      editingCancel.addAction(UIAction { [weak self] _ in self?.cancelEdit() }, for: .primaryActionTriggered)
      for view in [pencil, editingLabel, editingCancel] as [UIView] { editingBar.addArrangedSubview(view) }
      editingBar.axis = .horizontal
      editingBar.spacing = 6
      editingBar.alignment = .center
      editingBar.isLayoutMarginsRelativeArrangement = true
      editingBar.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 8)
      editingBar.isHidden = true

      // One stack: the capsule over the composer. T3 Code's 12 points each
      // side and 6 above the keyboard or the home indicator.
      stack.axis = .vertical
      stack.alignment = .center
      stack.spacing = 8
      stack.addArrangedSubview(noticeBar)
      stack.addArrangedSubview(stopReading)
      stack.addArrangedSubview(editingBar)
      stack.addArrangedSubview(composer)
      stack.translatesAutoresizingMaskIntoConstraints = false
      fade.translatesAutoresizingMaskIntoConstraints = false
      fade.isUserInteractionEnabled = false
      if #available(iOS 26, *), let list = transcript?.scrollView {
        // The system's scroll edge effect under the stack, as the bar has at
        // the top.
        let edge = UIScrollEdgeElementContainerInteraction()
        edge.scrollView = list
        edge.edge = .bottom
        stack.addInteraction(edge)
        fade.isHidden = true
      }
      view.addSubview(fade)
      view.addSubview(stack)
      NSLayoutConstraint.activate([
        fade.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        fade.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        fade.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        fade.topAnchor.constraint(equalTo: stack.topAnchor, constant: -16),
      ])
      NSLayoutConstraint.activate([
        stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
        stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -12),
        stack.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -6),
        composer.widthAnchor.constraint(equalTo: stack.widthAnchor),
        editingBar.widthAnchor.constraint(equalTo: stack.widthAnchor),
        noticeBar.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
        stopReading.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
      ])
      titleButton.titleLabel?.adjustsFontForContentSizeCategory = true
      titleButton.addAction(
        UIAction { [weak self] _ in self?.handOff?(.pickModel) }, for: .primaryActionTriggered)
      navigationItem.titleView = titleButton
    }

    func stop() {
      cancelEdit()
      transcript?.stop()
      recordingClock?.invalidate()
      recordingClock = nil
    }

    func dictationLevel(_ level: Int) {
      guard facts.dictation == .listening else { return }
      composer.level(level)
    }

    func readingPlace() -> ReadingPlace? { transcript?.readingPlace() }

    /// The transcript's safe area ends above the stack, so its last row, its
    /// pinned turn and its jump button clear the capsule and the composer at
    /// any text size, with the keyboard up or down. The list's own layout
    /// keeps its end in view through the change while it follows the end.
    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      guard let transcript else { return }
      let clearance = max(0, view.bounds.maxY - stack.frame.minY + 8 - view.safeAreaInsets.bottom)
      transcript.clear(bottom: clearance)
    }

    func show(_ facts: ChatPageFacts, content: ChatPageContent, page: UIColor, text: UIColor) {
      loadViewIfNeeded()
      pageStyle = content.dark ? .dark : .light
      // `showDraft` takes the facts: it compares them with the last ones.
      strings = Self.strings(facts)
      view.backgroundColor = page
      ink = text
      paper = page
      fade.color = page
      notice.textColor = text.withAlphaComponent(0.7)
      status = content.status
      // A chat shared by another user, or another app's Hermes session:
      // nothing can be sent, as Flutter's composer becomes a notice.
      composer.isHidden = facts.readOnly
      composer.sendOnEnter = facts.sendOnEnter
      model?.regenerates = facts.regenerates
      editingLabel.text = strings.nativeChatPageEditing
      editingCancel.setTitle(strings.cancel, for: .normal)
      stopReading.configuration?.title = strings.ttsStop
      stopReading.accessibilityLabel = strings.ttsStop
      readAloudChanged(facts)
      showDraft(facts)
      tellModel()
      showReading()
      view.setNeedsLayout()
      transcript?.show(strings: strings)
      lastBar = (content, strings, text)
      showBar(content, strings: strings, text: text)
      dressOwnSheets()
    }

    /// What Flutter's composer holds, once it has every edit made here.
    /// While a question is edited the field is the edit's: the draft waits.
    func showDraft(_ facts: ChatPageFacts) {
      if facts.answering != self.facts.answering || facts.chatId != self.facts.chatId {
        refusedAsRunning = false
        if !facts.answering { model?.appIsIdle() }
      }
      self.facts = facts
      // Another chat: an edit of the last one's question ends.
      if let editingQuestion, editingQuestion.conversation != model?.conversation || draft.chatId != facts.chatId {
        cancelEdit()
      }
      if draft.show(chat: facts.chatId), editingQuestion == nil { composer.text = "" }
      if let shown = draft.told(
        draft: facts.draft, chatId: facts.draftChatId, revision: facts.draftRevision,
        read: facts.draftRead), editingQuestion == nil
      {
        composer.text = shown
      }
      showTyping()
      putHeldTextBack()
      showButton()
      showDictation()
      showTray()
      sayNotice()
    }

    // MARK: Attach

    /// The composer's plus, its panel's switches that are on, and its tray,
    /// as the app says; none of it while a question is edited (the app's
    /// edit takes no attachments).
    private func showTray() {
      let editing = editingQuestion != nil
      composer.attachOffered = ComposerRules.plusShown(attachOffered: facts.attachOffered) && !editing
      composer.show(
        tray: editing ? [] : facts.tray, switches: editing ? [] : facts.activeSwitches, strings: strings)
      if editing, composer.panelShown { composer.showPanel(nil) }
      if panelWaiting, facts.attachOffered != nil {
        panelWaiting = false
        if facts.attachOffered == true, !editing, !composer.panelShown { togglePanel() }
      }
    }

    /// Plus was tapped before the app had listed the panel's entries: it
    /// opens once they arrive, never empty.
    private var panelWaiting = false

    /// Plus: the app's panel in the keyboard's place, or the keyboard back.
    /// Without the app's panel, the standard page's plus.
    private func togglePanel() {
      if composer.panelShown {
        composer.showPanel(nil)
        return
      }
      guard let source = panelSource else {
        handOff?(.attach)
        return
      }
      guard composer.takesTyping else { return }
      guard
        let panel = source.panel(onSelect: { [weak self] id, dismisses in self?.panelPicked(id, dismisses) })
      else {
        panelWaiting = facts.attachOffered == nil
        return
      }
      composer.showPanel(panel)
    }

    private func panelPicked(_ id: String, _ dismisses: Bool) {
      if dismisses {
        composer.showPanel(nil)
        composer.endEditing()
      }
      handOff?(.attachAction(id))
    }

    func presentPicker(_ picker: ChatPicker, token: Int) {
      composer.endEditing()
      picks.present(picker, token: token, from: self)
    }

    /// The standard page's Web Page, asked here: the address, then the
    /// app reads the page; asked again with the app's words when it cannot.
    func askWebPage(token: Int, url: String = "", message: String? = nil) {
      composer.endEditing()
      let alert = UIAlertController(
        title: strings.webPage, message: message ?? strings.attachWebpageDescription, preferredStyle: .alert)
      alert.addTextField { field in
        field.placeholder = self.strings.webpageUrlLabel
        field.text = url
        field.keyboardType = .URL
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
        field.textContentType = .URL
      }
      alert.addAction(UIAlertAction(title: strings.cancel, style: .cancel))
      alert.addAction(
        UIAlertAction(title: strings.attach, style: .default) { [weak self, weak alert] _ in
          guard let self, let onAttachWebPage = self.onAttachWebPage else { return }
          let typed = alert?.textFields?.first?.text ?? ""
          onAttachWebPage(typed, token) { [weak self] result in
            guard let self else { return }
            switch WebPageRefusal.next(result, failed: self.strings.errorMessage) {
            case .done, .close(nil): break
            case .askAgain(let words): self.askWebPage(token: token, url: typed, message: words)
            // Its chat, account or model changed: that token never attaches.
            case .close(let words?): self.say(words)
            }
          }
        })
      presentOnTop(alert)
    }

    func presentToolSettings(_ targets: [ToolSettingsTarget]) {
      composer.endEditing()
      guard let client else {
        say(strings.errorMessage)
        return
      }
      let sheet = ToolSettingsSheet(
        model: ToolSettingsModel(client: client, targets: targets), strings: strings)
      sheet.onClosed = { [weak self] words in
        if let words { self?.say(words) }
      }
      dress(sheet)
      toolSettings = sheet
      present(sheet, animated: true)
    }

    func presentMcpContent() {
      guard let client else {
        say(strings.errorMessage)
        return
      }
      // Where the content goes: the caret as the person left it, in the
      // chat whose draft shows.
      let selection = composer.selection
      let place = McpInsertion.Place(
        chatId: draft.chatId, start: selection.location, end: selection.location + selection.length)
      composer.endEditing()
      let sheet = McpContentSheet(
        model: McpContentModel(client: client, strings: strings), strings: strings
      ) { [weak self] content in
        self?.insert(content, at: place)
      }
      dress(sheet)
      mcpContent = sheet
      present(sheet, animated: true)
    }

    /// Insert from the MCP Content sheet: at `place` on the field's text
    /// now, sent to the app's composer as the page's next draft edit, as
    /// typing is. Nil once the sheet may close, else why not.
    private func insert(_ content: String, at place: McpInsertion.Place) -> String? {
      let outcome = McpInsertion.outcome(
        content, at: place, chatId: draft.chatId, text: composer.text,
        takesTyping: composer.takesTyping && editingQuestion == nil)
      if outcome == .tooLarge { return strings.directMcpContentComposerTooLarge }
      mcpContent?.dismiss(animated: true)
      switch outcome {
      case .insert(let text, let caret):
        composer.text = text
        edited(text)
        composer.focus(at: caret)
      case .otherChat: say(strings.attachmentOwnerChanged)
      case .notTyping: say(strings.errorMessage)
      case .tooLarge: break
      }
      return nil
    }

    /// Light or dark as the app's theme has the page, which may not be the
    /// system's.
    private var pageStyle: UIUserInterfaceStyle = .unspecified

    /// A sheet of the page's own looks as the page does, its light or dark
    /// and its direction, for as long as it is up: the page's own style is
    /// an override, which a presented sheet does not take from it.
    private func dress(_ sheet: UINavigationController) {
      sheet.overrideUserInterfaceStyle = pageStyle
      let direction: UISemanticContentAttribute = facts.rightToLeft ? .forceRightToLeft : .forceLeftToRight
      for view in [sheet.view, sheet.navigationBar] as [UIView?] {
        if view?.semanticContentAttribute != direction { view?.semanticContentAttribute = direction }
      }
    }

    /// The page's look changed (the app's theme, the system's appearance
    /// it follows, the direction): its own sheets follow.
    private func dressOwnSheets() {
      if let toolSettings { dress(toolSettings) }
      if let mcpContent { dress(mcpContent) }
    }

    /// Presents `alert` over what is presented over the window now, or over
    /// the page.
    private func presentOnTop(_ alert: UIViewController) {
      var top: UIViewController = self
      while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
      recordOpened(alert)
      top.present(alert, animated: true)
    }

    /// Says `message` in an alert with OK, once it can be seen.
    private func say(_ message: String) {
      notices.page(message)
      sayWaiting()
    }

    /// Whether a notice can be shown now: nothing over the page is coming
    /// or going (UIKit presents nothing over a controller that is), and no
    /// alert is up (one at a time).
    private var settled: Bool {
      var top: UIViewController = self
      while let presented = top.presentedViewController {
        if presented.isBeingPresented || presented.isBeingDismissed || presented is UIAlertController {
          return false
        }
        top = presented
      }
      return true
    }

    /// Says the notices waiting, one at a time, each once nothing over the
    /// page moves: one that came while a picker or an alert went waits.
    private func sayWaiting() {
      guard !notices.isEmpty, isViewLoaded else { return }
      guard settled, let notice = notices.next(canPresent: true) else {
        guard !waitingToSay else { return }
        waitingToSay = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
          self?.waitingToSay = false
          self?.sayWaiting()
        }
        return
      }
      let alert = UIAlertController(title: nil, message: notice.text, preferredStyle: .alert)
      alert.addAction(
        UIAlertAction(title: strings.ok, style: .cancel) { [weak self] _ in self?.sayWaiting() })
      if let action = notice.action, let revision = notice.revision {
        alert.addAction(
          UIAlertAction(title: action, style: .default) { [weak self] _ in
            self?.handOff?(.composerNoticeAction(revision))
            self?.sayWaiting()
          })
      }
      presentOnTop(alert)
    }
    private var waitingToSay = false

    // MARK: Dictation

    /// The pill and the capsule as the app's dictation stands.
    private func showDictation() {
      let face = DictationFace(facts.dictation)
      composer.show(dictation: face)
      composer.dictationOffered = editingQuestion == nil
      switch face.status {
      case .recording:
        if recordingSince == nil {
          recordingSince = Date()
          let clock = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.showStatus() }
          }
          RunLoop.main.add(clock, forMode: .common)
          recordingClock = clock
        }
      case .transcribing, nil:
        recordingClock?.invalidate()
        recordingClock = nil
        recordingSince = nil
      }
      showStatus()
    }

    /// The capsule: the dictation's state while it runs, else the chat's.
    private func showStatus() {
      let said: String?
      switch DictationFace(facts.dictation).status {
      case .recording:
        let elapsed = DictationFace.elapsed(Date().timeIntervalSince(recordingSince ?? Date()))
        said = "\(strings.recordingAudio) \(elapsed)"
      case .transcribing:
        said = strings.transcribingAudio
      case nil:
        said = status
      }
      notice.text = said
      let hidden = said == nil
      if noticeBar.isHidden != hidden {
        noticeBar.isHidden = hidden
        view.setNeedsLayout()
      }
      // Each state VoiceOver hears once, not each tick of the clock.
      let state = DictationFace(facts.dictation).status
      if state != announced {
        announced = state
        if state != nil { UIAccessibility.post(notification: .layoutChanged, argument: noticeBar) }
      }
    }

    /// A passing notice from the app's composer, said once.
    private func sayNotice() {
      let before = notices
      notices.composer(
        facts.composerNotice, action: facts.composerNoticeAction, revision: facts.composerNoticeRevision)
      guard notices != before else { return }
      PageLog.log.notice("composer-notice")
      sayWaiting()
    }

    /// What the app says about acting on the messages, for the model's
    /// offers.
    private func tellModel() {
      model?.messageFacts = MessageFacts(
        deletes: facts.deletes, inlineActions: facts.inlineActions,
        readAloudMessageId: facts.readAloudMessageId, readAloud: facts.readAloud,
        readAloudUsable: facts.readAloudUsable, editing: editingQuestion?.messageId)
    }

    /// The reading the app says failed, for an answer here: said once.
    private var toldReadingFailed: String?

    private func readAloudChanged(_ facts: ChatPageFacts) {
      if facts.readAloud == .failed, let id = facts.readAloudMessageId, toldReadingFailed != id,
        transcript?.shows(id) == true, presentedViewController == nil
      {
        toldReadingFailed = id
        PageLog.log.notice("read-aloud-failed")
        let alert = UIAlertController(title: nil, message: strings.errorMessage, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: strings.ok, style: .cancel))
        present(alert, animated: true)
      } else if facts.readAloud != .failed {
        toldReadingFailed = nil
      }
    }

    /// The Stop over the composer: whenever the app reads aloud
    /// (`ReadingStop`), as Flutter's playback bar shows over its composer.
    private func showReading() {
      let hidden = !ReadingStop.showsOverComposer(facts.readAloud)
      guard stopReading.isHidden != hidden else { return }
      stopReading.isHidden = hidden
      view.setNeedsLayout()
    }

    // MARK: Edit in the composer

    /// Edit on the question `messageId`: its words go into the field, under
    /// an "Editing" line with Cancel. Flutter's composer keeps the draft.
    private func beginEdit(_ messageId: String, text: String) {
      // The field is dictation's until it is done.
      guard let model, !facts.readOnly, facts.dictation == .idle else { return }
      // The services keep a temporary chat's transcript and refuse to cut
      // it: the standard page edits there.
      // The app's edit also takes the tray's context with it, so the
      // services refuse a page's edit while the tray holds anything
      // (`composerHolds`): the standard page edits then.
      if facts.temporary || !facts.tray.isEmpty {
        handOff?(.stepAside)
        return
      }
      edits.begin(messageId, original: text, conversation: model.conversation)
      composer.text = text
      showTyping()
      editingBar.isHidden = false
      composer.dictationOffered = false
      showTray()
      tellModel()
      showButton()
      view.setNeedsLayout()
      composer.focus()
      UIAccessibility.post(notification: .layoutChanged, argument: composer.textField)
    }

    /// Ends an edit without sending it: the draft comes back.
    func cancelEdit() {
      guard editingQuestion != nil else { return }
      edits.end()
      closeEdit()
    }

    /// The edit has ended (cancelled, or accepted): the draft comes back.
    private func closeEdit() {
      editingBar.isHidden = true
      composer.dictationOffered = true
      showTray()
      composer.text = draft.text
      showTyping()
      tellModel()
      showButton()
      view.setNeedsLayout()
      UIAccessibility.post(notification: .layoutChanged, argument: nil)
    }

    /// Whether the field takes typing (`ComposerRules.takesTyping`): none
    /// while an edit is on its way, so nothing typed then is lost when the
    /// draft comes back.
    private func showTyping() {
      composer.takesTyping = ComposerRules.takesTyping(
        editing: edits.state, composerHolds: draft.composerHolds, dictation: facts.dictation)
    }

    /// Whether Send sends the edit: words that are not the question's own.
    private var editSendable: Bool {
      guard let editingQuestion, !editingQuestion.sending else { return false }
      let words = ComposerRules.trimmed(composer.text)
      return !words.isEmpty && words != ComposerRules.trimmed(editingQuestion.original)
    }

    /// Sends the edited question again through the app's own edit. Its
    /// answer acts only on the session that sent it (`ComposerEditing`).
    /// Refused, the edit stays open with its words, and the refusal says why.
    private func sendEdit() {
      guard let model, let current = editingQuestion, editSendable, let session = edits.send() else { return }
      let words = ComposerRules.trimmed(composer.text)
      showTyping()
      showButton()
      Task { [weak self] in
        do {
          try await model.edit(current.messageId, text: words)
          guard let self, self.edits.answered(session, accepted: true) == .accepted else { return }
          self.closeEdit()
          self.transcript?.followEnd()
        } catch {
          guard let self else { return }
          PageLog.refused("edit", error, answering: self.answering)
          guard self.edits.answered(session, accepted: false) == .refused else { return }
          self.showTyping()
          self.showButton()
          self.editRefused(NotSent(error))
        }
      }
    }

    /// Says why an edit did not go; it stays open with its words, which the
    /// standard page would not get (`TranscriptWords.editRefusal`).
    private func editRefused(_ reason: NotSent) {
      guard let message = TranscriptWords(strings).editRefusal(reason), presentedViewController == nil else {
        return
      }
      let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
      alert.addAction(UIAlertAction(title: strings.ok, style: .cancel))
      present(alert, animated: true)
    }

    /// Puts a refused send's `text` back into the field of the chat
    /// `chatId` (nil: a new chat), once Flutter's composer holds that chat's
    /// draft, and again until the composer has taken it.
    private func putBack(_ text: String, chatId: String?) {
      guard let model else { return }
      heldText = .init(text: text, chatId: chatId, conversation: model.conversation)
      putHeldTextBack()
    }

    private func putHeldTextBack() {
      // The field is the edit's: a refused message's text waits for it.
      guard editingQuestion == nil, var held = heldText, let model else { return }
      switch held.now(
        shownChat: draft.chatId, flutterChat: facts.draftChatId, flutterRead: facts.draftRead,
        flutterDraft: facts.draft,
        flutterRevision: facts.draftRevision, pageRevision: draft.revision,
        conversation: model.conversation, field: composer.text)
      {
      case .wait: return
      case .drop, .taken: heldText = nil
      case .put(let text):
        composer.text = text
        held.sentAt = edited(text)
        heldText = held
      }
    }

    /// A reply runs: the app says so (its own transcript, by the core's
    /// rule), or the services refused a send for one the app does not show.
    private var answering: Bool {
      facts.answering || refusedAsRunning
    }

    private func showButton() {
      composer.show(
        button: editingQuestion != nil
          ? .send(enabled: editSendable)
          : ComposerRules.button(text: composer.text, tray: facts.tray, answering: answering),
        strings: strings, ink: ink, paper: paper)
    }

    /// The person typed: Flutter's composer, which keeps the draft, has it.
    /// The edit's number.
    @discardableResult
    private func edited(_ text: String) -> Int {
      // An edit's words are the edit's own, not the draft's.
      if editingQuestion != nil {
        showButton()
        return draft.revision
      }
      let revision = draft.edit(text)
      handOff?(.draft(text: text, chatId: draft.chatId, revision: revision))
      showButton()
      return revision
    }

    private func primary() {
      if !ComposerRules.sends(dictation: facts.dictation) { return }
      if editingQuestion != nil {
        sendEdit()
        return
      }
      switch ComposerRules.tap(text: composer.text, tray: facts.tray, answering: answering) {
      case .none:
        break
      case .stop:
        Task { [weak self, model] in
          try? await model?.stopAnswering()
          self?.refusedAsRunning = false
          self?.showButton()
        }
      case .stepAside:
        // Queue, send next or steer: the standard page's, with the text.
        handOff?(.stepAside)
      case .send(let words):
        send(words, typed: composer.text)
      }
    }

    /// Sends `words` in the app's open chat. `typed` is the composer's text
    /// when it sent them (a follow-up sends none): cleared at once, as
    /// Flutter's composer clears, and put back if the send is refused.
    private func send(_ words: String, typed: String?) {
      guard let model, let transcript, ComposerRules.sends(dictation: facts.dictation) else { return }
      if typed != nil {
        composer.text = ""
        edited("")
      }
      composer.endEditing()
      transcript.pinSent()
      // The conversation the words were typed in: once another shows, a
      // refusal leaves its field and the standard page alone.
      let conversation = model.conversation
      // A send of the draft: the app notes its saved recordings, and
      // discards them once the send is taken, as its own send does.
      var number: Int?
      if typed != nil {
        Self.sends += 1
        number = Self.sends
        handOff?(.sendStarted(Self.sends))
      }
      // What the send takes of the tray, as the person saw it at the tap:
      // the files drawn with its question, and what it names.
      let taken = ComposerRules.sendTakes(facts.tray, draft: typed != nil)
      let files = taken.files.map { ChatFileDto(name: $0.name, image: $0.image) }
      let shown = taken.shown
      // Held for the life of the send, not the page's: an accepted send
      // whose page has gone still lets the app discard its recordings.
      let report = appHandOff
      let settle = { (accepted: Bool) in
        if let number { report?(.sendSettled(number, accepted: accepted)) }
      }
      Task { [weak self] in
        do {
          try await model.send(
            words, typed: typed, files: files, shownTray: shown)
          settle(true)
        } catch let held as RefusalHeldAside {
          settle(false)
          // Whose chat it was refused in cannot be told yet: the model holds
          // the text and gives it back once it can (`onTextBack`).
          if let self { PageLog.refused("send", held.refusal, answering: self.answering, heldAside: true) }
        } catch {
          settle(false)
          guard let self else { return }
          let reason = NotSent(error)
          PageLog.refused("send", error, answering: self.answering)
          if reason == .replyRunning, !self.answering, model.conversation == conversation {
            self.refusedAsRunning = true
            self.showButton()
          }
          let same = model.conversation == conversation
          if self.composer.text.isEmpty,
            let back = SendRecovery.textBack(
              reason, typed: typed, words: words, sameConversation: same)
          {
            self.putBack(back, chatId: model.chatId)
          }
          if SendRecovery.stepsAside(reason, sameConversation: same) { self.handOff?(.stepAside) }
        }
      }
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

      var trailing: [UIBarButtonItem] = []
      if facts.showsNewChat {
        let newChat = UIBarButtonItem(
          title: nil, image: UIImage(systemName: "square.and.pencil"),
          primaryAction: UIAction { [weak self] _ in self?.handOff?(.newChat) }, menu: nil)
        newChat.accessibilityLabel = strings.newChat
        trailing.append(newChat)
      }
      // Computer, then the temporary switch (or Save Chat) nearest the
      // title, as Flutter's bar reads from the title out; folded into More
      // when the title would run out of room.
      let extras = barExtras(strings)
      lastBarWidth = Double(navigationController?.navigationBar.bounds.width ?? view.bounds.width)
      let folds =
        !extras.isEmpty
        && ChatBarLayout.collapses(
          barWidth: lastBarWidth, buttons: 2 + trailing.count + extras.count,
          accessibilityText: traitCollection.preferredContentSizeCategory.isAccessibilityCategory)
      if !folds { trailing += extras.map(\.button) }
      let more = UIBarButtonItem(
        title: nil, image: UIImage(systemName: "ellipsis.circle"), primaryAction: nil,
        menu: moreMenu(content, extras: folds ? extras.map(\.action) : []))
      more.accessibilityLabel = strings.more
      moreButton = more
      navigationItem.rightBarButtonItems = [more] + trailing
    }

    // MARK: Bar buttons

    /// The bar's width the buttons were last laid out for.
    private var lastBarWidth = 0.0
    /// What the bar last showed, to show again when its room changes.
    private var lastBar: (content: ChatPageContent, strings: ConduitStrings, text: UIColor)?
    /// Save Chat is on its way.
    private var saving = false
    /// The bar's More button, where what its menu opens comes from.
    private weak var moreButton: UIBarButtonItem?

    /// What the More menu opens (Share Chat, Export, a prompt) comes from
    /// the More button, where the person's finger is, as a popover would.
    private func anchorToMore(_ controller: UIViewController) {
      guard let popover = controller.popoverPresentationController else { return }
      if let moreButton {
        popover.sourceItem = moreButton
      } else {
        popover.sourceView = view
      }
    }

    override func viewWillLayoutSubviews() {
      super.viewWillLayoutSubviews()
      let width = Double(navigationController?.navigationBar.bounds.width ?? view.bounds.width)
      if width != lastBarWidth, let lastBar {
        showBar(lastBar.content, strings: lastBar.strings, text: lastBar.text)
      }
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
      super.traitCollectionDidChange(previous)
      if previous?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory,
        let lastBar
      {
        showBar(lastBar.content, strings: lastBar.strings, text: lastBar.text)
      }
    }

    private func showBarAgain() {
      if let lastBar { showBar(lastBar.content, strings: lastBar.strings, text: lastBar.text) }
    }

    /// Computer and the temporary switch or Save Chat, as the app's bar
    /// offers them: each as a bar button, and as the same item in More.
    private func barExtras(_ strings: ConduitStrings) -> [(button: UIBarButtonItem, action: UIMenuElement)] {
      var extras: [(button: UIBarButtonItem, action: UIMenuElement)] = []
      switch facts.temporaryAction {
      case .none:
        break
      case .toggle:
        let on = facts.temporary
        let symbol = on ? "circle.dashed.inset.filled" : "circle.dashed"
        let enabled = facts.temporaryActionEnabled
        let toggle = { [weak self] in
          guard let self, self.facts.temporaryActionEnabled else { return }
          self.handOff?(.setTemporary(!self.facts.temporary))
        }
        let button = UIBarButtonItem(
          title: nil, image: UIImage(systemName: symbol),
          primaryAction: UIAction { _ in toggle() }, menu: nil)
        button.isEnabled = enabled
        button.accessibilityLabel = strings.temporaryChat
        button.accessibilityValue = on ? strings.enabled : nil
        button.accessibilityTraits = on ? [.button, .selected] : .button
        let action = UIAction(title: strings.temporaryChat, image: UIImage(systemName: symbol)) { _ in toggle() }
        action.state = on ? .on : .off
        if !enabled { action.attributes = .disabled }
        extras.append((button, action))
      case .save:
        let enabled = facts.temporaryActionEnabled && !saving
        let button = UIBarButtonItem(
          title: nil, image: UIImage(systemName: "arrow.down.doc"),
          primaryAction: UIAction { [weak self] _ in self?.saveChat() }, menu: nil)
        button.isEnabled = enabled
        button.accessibilityLabel = strings.saveChat
        let action = UIAction(title: strings.saveChat, image: UIImage(systemName: "arrow.down.doc")) {
          [weak self] _ in self?.saveChat()
        }
        if !enabled { action.attributes = .disabled }
        extras.append((button, action))
      }
      if facts.computer {
        let button = UIBarButtonItem(
          title: nil, image: UIImage(systemName: "display"),
          primaryAction: UIAction { [weak self] _ in self?.handOff?(.openComputer) }, menu: nil)
        button.accessibilityLabel = strings.computerTitle
        let action = UIAction(title: strings.computerTitle, image: UIImage(systemName: "display")) {
          [weak self] _ in self?.handOff?(.openComputer)
        }
        extras.append((button, action))
      }
      // From the edge inward: Computer, then the switch nearest the title.
      return extras.reversed()
    }

    /// Save Chat: the services save the app's temporary chat as the app does
    /// (`chats.saveTemporary`). The chat takes its server id, and the app's
    /// bar, which this one follows, drops the button.
    private func saveChat() {
      guard let client, let model, let chatId = model.chatId, !saving else { return }
      let conversation = model.conversation
      saving = true
      showBarAgain()
      Task { [weak self] in
        do {
          _ = try await client.call(Methods.ChatsSaveTemporary.self, ChatRef(id: chatId))
          guard let self else { return }
          UINotificationFeedbackGenerator().notificationOccurred(.success)
          UIAccessibility.post(notification: .announcement, argument: self.strings.chatSaved)
        } catch {
          PageLog.refused("save-chat", error, answering: self?.answering ?? false)
          if let self, model.conversation == conversation, (error as? RpcError)?.code != .sessionExpired {
            self.say(self.strings.chatSaveFailed)
          }
        }
        self?.saving = false
        self?.showBarAgain()
      }
    }

    // MARK: More

    private lazy var pageActions: ChatPageActions? = client.map { client in
      let actions = ChatPageActions(client: client) { [weak self] in
        (self?.model?.chatId, self?.model?.conversation ?? -1)
      }
      actions.onFailure = { [weak self] failure in
        guard let self else { return }
        self.say(ChatRowMenus.message(failure, self.strings))
      }
      actions.onOpenChat = { [weak self] chatId in self?.handOff?(.openChat(chatId)) }
      actions.onShare = { [weak self] chatId in self?.share(chatId) }
      return actions
    }

    private lazy var rowMenus: ChatRowMenus? = pageActions.map { actions in
      let menus = ChatRowMenus(target: actions, presenter: self)
      menus.presentOnTop = { [weak self] in
        self?.anchorToMore($0)
        self?.presentOnTop($0)
      }
      return menus
    }

    /// The More menu: what the app's bar folded into it, the chat's items
    /// (read when the menu opens, from what the core said of the chat), and
    /// the standard chat page.
    private func moreMenu(_ content: ChatPageContent, extras: [UIMenuElement]) -> UIMenu {
      let items = UIDeferredMenuElement.uncached { [weak self] done in
        guard let self else { return done([]) }
        Task { @MainActor in done(await self.moreElements()) }
      }
      // The standard chat page, for everything this page has not got yet.
      let stepAside = UIAction(
        title: content.stepAside, image: UIImage(systemName: "arrow.up.forward.app")
      ) { [weak self] _ in self?.handOff?(.stepAside) }
      var sections: [UIMenuElement] = []
      if !extras.isEmpty { sections.append(UIMenu(options: .displayInline, children: extras)) }
      sections.append(UIMenu(options: .displayInline, children: [items]))
      sections.append(UIMenu(options: .displayInline, children: [stepAside]))
      return UIMenu(children: sections)
    }

    /// The chat's items, in the core's order (`chatPageMoreItems`), bound to
    /// the chat shown as the menu opens: a pick once another chat shows does
    /// nothing.
    private func moreElements() async -> [UIMenuElement] {
      guard let model else { return [] }
      let conversation = model.conversation
      let chatId = model.chatId
      var entry = ChatSettingsEntry.none
      if let client {
        let query = ChatSettingsQuery(chatId: chatId)
        entry = (try? await client.call(Methods.ChatSettingsGet.self, query))?.entry ?? .none
      }
      guard model.conversation == conversation, model.chatId == chatId else { return [] }
      let facts = model.chatFacts
      let items = chatPageMoreItems(facts, chatSettings: entry)
      if items.contains(.move) { await pageActions?.readFolders() }
      guard model.conversation == conversation, model.chatId == chatId else { return [] }
      if let chatId { pageActions?.bind(chatId) }
      return items.compactMap { item -> UIMenuElement? in
        if let action = item.rowAction {
          guard let facts, let rowMenus else { return nil }
          return rowMenus.element(action, facts.summary)
        }
        switch item {
        case .chatSettings, .chatSettingsApplied:
          return UIAction(
            title: item == .chatSettings ? strings.chatSettingsTitle : strings.chatSettingsApplied,
            image: UIImage(systemName: "slider.horizontal.3")
          ) { [weak self] _ in self?.handOff?(.chatSettings) }
        case .hermesContext:
          return UIAction(
            title: strings.hermesContextUsage, image: UIImage(systemName: "gauge.with.dots.needle.33percent")
          ) { [weak self] _ in self?.handOff?(.hermesContext) }
        case .export:
          guard let chatId else { return nil }
          let json = UIAction(title: strings.chatExportJson, image: UIImage(systemName: "curlybraces")) {
            [weak self] _ in self?.export(chatId, .json, conversation: conversation)
          }
          // A Hermes chat exports its session's JSON only.
          if facts?.abilities.exportJsonOnly == true {
            json.title = strings.chatExportAction
            json.image = UIImage(systemName: "arrow.down.doc")
            return json
          }
          let markdown = UIAction(title: strings.chatExportMarkdown, image: UIImage(systemName: "doc.plaintext")) {
            [weak self] _ in self?.export(chatId, .markdown, conversation: conversation)
          }
          return UIMenu(
            title: strings.chatExportAction, image: UIImage(systemName: "arrow.down.doc"),
            children: [json, markdown])
        default:
          return nil
        }
      }
    }

    // MARK: Export

    /// Export: the core reads the chat's stored copy as a file, written here
    /// under a fresh folder and handed to the share sheet, then removed.
    private func export(_ chatId: String, _ format: ChatExportFormat, conversation: Int) {
      guard let client, let model, model.conversation == conversation else { return }
      Task { [weak self] in
        do {
          let file = try await client.call(
            Methods.ChatsExport.self, ExportChat(chatId: chatId, format: format))
          guard let self, model.conversation == conversation else { return }
          self.deliver(file)
        } catch {
          PageLog.refused("export", error, answering: self?.answering ?? false)
          guard let self, model.conversation == conversation, (error as? RpcError)?.code != .sessionExpired
          else { return }
          self.say(self.strings.chatExportFailed)
        }
      }
    }

    private func deliver(_ file: ChatExportFile) {
      guard let name = ExportFileName.safe(file.fileName) else {
        say(strings.chatExportFailed)
        return
      }
      let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("chat-export-\(UUID().uuidString)", isDirectory: true)
      let url = folder.appendingPathComponent(name)
      do {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(file.content.utf8).write(to: url, options: .completeFileProtection)
      } catch {
        try? FileManager.default.removeItem(at: folder)
        say(strings.chatExportFailed)
        return
      }
      let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
      sheet.completionWithItemsHandler = { _, _, _, _ in try? FileManager.default.removeItem(at: folder) }
      anchorToMore(sheet)
      presentOnTop(sheet)
      if file.hasUnsyncedChanges { say(strings.chatExportUnsentNote) }
    }

    // MARK: Share

    /// Share Chat: what the chat's server holds for its link and whether this
    /// account may make one (`chats.share`, read), then the sheet.
    private func share(_ chatId: String) {
      guard let client, let model else { return }
      let conversation = model.conversation
      Task { [weak self] in
        do {
          let share = try await client.call(
            Methods.ChatsShare.self, ShareChat(id: chatId, publish: false))
          guard let self, model.conversation == conversation else { return }
          self.showShareSheet(share, conversation: conversation)
        } catch {
          self?.shareFailed(error, conversation: conversation, words: \.chatShareFailed)
        }
      }
    }

    private func shareFailed(_ error: Error, conversation: Int, words: KeyPath<ConduitStrings, String>) {
      PageLog.refused("share", error, answering: answering)
      guard model?.conversation == conversation, (error as? RpcError)?.code != .sessionExpired else { return }
      say(strings[keyPath: words])
    }

    private func showShareSheet(_ share: ChatShare, conversation: Int, copied: Bool = false) {
      if let why = share.unavailable {
        let words: String =
          switch why {
          case .onDevice: strings.chatShareUnavailableOnDevice
          case .temporary: strings.chatShareUnavailableTemporary
          case .hermes: strings.chatShareUnavailableHermes
          case .readOnly: strings.chatShareUnavailableReadOnly
          case .unknown: strings.chatShareFailed
          }
        say(words)
        return
      }
      let rows = chatShareSheetRows(share)
      guard !rows.isEmpty else {
        say(strings.chatShareFailed)
        return
      }
      let linked = !(share.shareId ?? "").isEmpty
      let sheet = UIAlertController(
        title: strings.shareChat,
        message: copied ? strings.sharedChatCopied : linked ? strings.shareChatExisting : strings.shareChatDescription,
        preferredStyle: .actionSheet)
      for row in rows {
        sheet.addAction(shareAction(row, share, conversation: conversation))
      }
      sheet.addAction(UIAlertAction(title: strings.cancel, style: .cancel))
      anchorToMore(sheet)
      presentOnTop(sheet)
    }

    private func shareAction(_ row: ChatShareSheetRow, _ share: ChatShare, conversation: Int) -> UIAlertAction {
      let chatId = share.chatId
      switch row {
      case .copyLink, .updateAndCopyLink:
        return UIAlertAction(title: row == .copyLink ? strings.copyLink : strings.updateAndCopyLink, style: .default) {
          [weak self] _ in self?.publish(share, conversation: conversation, thenShare: false)
        }
      case .shareLink:
        return UIAlertAction(title: strings.shareSystemSheet, style: .default) { [weak self] _ in
          self?.publish(share, conversation: conversation, thenShare: true)
        }
      case .copyLinkAsIs:
        return UIAlertAction(title: strings.copyLink, style: .default) { [weak self] _ in
          guard let self, let url = share.url else { return }
          UIPasteboard.general.string = url
          self.copied()
        }
      case .shareLinkAsIs:
        return UIAlertAction(title: strings.shareSystemSheet, style: .default) { [weak self] _ in
          guard let self, let url = share.url else { return }
          self.systemShare(url)
        }
      case .audience:
        return UIAlertAction(title: strings.chatShareAudience, style: .default) { [weak self] _ in
          self?.chooseAudience(share, conversation: conversation)
        }
      case .deleteLink:
        return UIAlertAction(title: strings.shareChatDeleteLink, style: .destructive) { [weak self] _ in
          guard let self, let client = self.client else { return }
          Task { [weak self] in
            do {
              _ = try await client.call(Methods.ChatsUnshare.self, ChatRef(id: chatId))
              guard let self, self.model?.conversation == conversation else { return }
              UINotificationFeedbackGenerator().notificationOccurred(.success)
              UIAccessibility.post(notification: .announcement, argument: self.strings.sharedLinkDeleted)
            } catch {
              self?.shareFailed(error, conversation: conversation, words: \.deleteSharedLinkFailed)
            }
          }
        }
      }
    }

    /// Makes or updates the link, then copies it, or hands it to the share
    /// sheet. A first link whose audience can be chosen brings the sheet back,
    /// as the app's does, so who may open it can be chosen at once. After a
    /// read the server did not confirm, the link that read showed goes back
    /// with it: the server is asked again rather than a link the person never
    /// saw being updated.
    private func publish(_ share: ChatShare, conversation: Int, thenShare: Bool) {
      guard let client else { return }
      let first = (share.shareId ?? "").isEmpty
      let request = ShareChat(
        id: share.chatId, publish: true,
        unconfirmedShareId: share.confirmed ? nil : (share.shareId ?? ""))
      Task { [weak self] in
        do {
          let made = try await client.call(Methods.ChatsShare.self, request)
          guard let self, self.model?.conversation == conversation, let url = made.url else { return }
          if thenShare {
            self.systemShare(url)
          } else {
            UIPasteboard.general.string = url
            if first, made.audienceOffered {
              UINotificationFeedbackGenerator().notificationOccurred(.success)
              self.showShareSheet(made, conversation: conversation, copied: true)
            } else {
              self.copied()
            }
          }
        } catch {
          self?.shareFailed(error, conversation: conversation, words: \.chatShareFailed)
        }
      }
    }

    private func copied() {
      UINotificationFeedbackGenerator().notificationOccurred(.success)
      UIAccessibility.post(notification: .announcement, argument: strings.sharedChatCopied)
    }

    private func systemShare(_ link: String) {
      let item: Any = URL(string: link) ?? link
      let sheet = UIActivityViewController(activityItems: [item], applicationActivities: nil)
      anchorToMore(sheet)
      presentOnTop(sheet)
    }

    /// Who may open the link: the audience alone, as the Mac offers it.
    /// People and groups given access are kept.
    private func chooseAudience(_ share: ChatShare, conversation: Int) {
      let current = share.audience.map(audienceLabel) ?? strings.resourceSharingLoadFailed
      let sheet = UIAlertController(
        title: strings.chatShareAudience, message: current, preferredStyle: .actionSheet)
      for audience in [ShareAudience.private, .public, .open] {
        sheet.addAction(
          UIAlertAction(title: audienceLabel(audience), style: .default) { [weak self] _ in
            self?.setAudience(audience, of: share, conversation: conversation)
          })
      }
      sheet.addAction(UIAlertAction(title: strings.cancel, style: .cancel))
      anchorToMore(sheet)
      presentOnTop(sheet)
    }

    private func setAudience(_ audience: ShareAudience, of share: ChatShare, conversation: Int) {
      guard let client, share.audience != audience else { return }
      Task { [weak self] in
        do {
          let now = try await client.call(
            Methods.ChatsShare.self, ShareChat(id: share.chatId, publish: false, audience: audience))
          guard let self, self.model?.conversation == conversation else { return }
          UIAccessibility.post(
            notification: .announcement, argument: now.audience.map(self.audienceLabel) ?? "")
        } catch {
          self?.shareFailed(error, conversation: conversation, words: \.chatShareFailed)
        }
      }
    }

    /// The audience as the access sheet names it; never "only people added"
    /// for one that could not be read.
    private func audienceLabel(_ audience: ShareAudience) -> String {
      switch audience {
      case .private: strings.libraryAccessOnlyPeopleAdded
      case .public: strings.libraryAccessEveryoneOnServer
      case .open: strings.libraryAccessAnyoneWithLink
      case .unknown: strings.resourceSharingLoadFailed
      }
    }
  }
#endif
