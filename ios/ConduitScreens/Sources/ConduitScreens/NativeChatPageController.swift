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
      /// Open Computer: Flutter's page over the chat, which the page leaves
      /// the screen to while it is up.
      case openComputer
      /// Open the chat (a copy the page made) as the sidebar does, or the
      /// Hermes session (a branch) as its list does, with this id.
      case openChat(String), openHermesSession(String)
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
      /// Attach the images pasted into the field, copied and shown as `names`,
      /// for the app's attach generation `owner` they were pasted in.
      case pasteImages(paths: [String], names: [String], owner: Int)
      /// Take the tray item `key` out of the composer's tray.
      case removeAttachment(String)
      /// Read the answer `messageIds` names aloud (a response's in order),
      /// or the version `version` shown in its place; the page stays.
      case readAloud(messageIds: [String], version: Int?)
      /// Stop reading aloud; the page stays.
      case stopReadAloud
      /// The person pressed the action the composer's notice `revision`
      /// offered (Retry, Open Settings).
      case composerNoticeAction(Int)
      /// Start a voice call, as the round button does; its screen is the
      /// standard page's.
      case voiceCall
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
    let page: ChatPageContentController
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
        .sendSettled, .attachAction, .attachFiles, .pasteImages, .removeAttachment, .composerNoticeAction:
        break
      case .dictate:
        // The field takes no typing while dictation writes the draft.
        view.endEditing(true)
      case .stepAside, .attach, .openComputer:
        page.cancelEdit()
        view.endEditing(true)
      case .sidebar, .pickModel, .newChat, .openSettings, .openChat, .openHermesSession, .voiceCall:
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
  final class ChatPageContentController: UIViewController {
    var handOff: ((NativeChatPageController.HandOff) -> Void)? {
      didSet { transcript?.handOff = handOff }
    }
    weak var panelSource: ChatAttachmentPanelSource?
    /// The app's own hand-off, past the page: a send's answer reaches the
    /// app even when the page has gone meanwhile.
    var appHandOff: ((NativeChatPageController.HandOff) -> Void)?
    var onAttachWebPage: ((String, Int, @escaping (Result<WebPageRefusal?, Error>) -> Void) -> Void)?
    private let picks = NativePicks()

    let model: TranscriptModel?
    /// The app's client of the in-app host, for the page's own sheets.
    let client: ScreenHostClient?
    /// The sheets the page opened over itself, which close with it.
    private weak var toolSettings: ToolSettingsSheet?
    private weak var mcpContent: McpContentSheet?
    let transcript: ChatTranscriptController?
    /// The way back from sub-agent chats reports' Threads opened.
    var threadTrail = ThreadTrail()
    let noticeBar = ChatNoticeCapsule()
    /// When the passing notice goes, and the words VoiceOver last heard.
    var noticeTimer: Timer?
    var noticeHeard: String?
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
    private(set) var edits = ComposerEditing()
    var editingQuestion: ComposerEditing.Edit? { edits.current }
    let composer = ChatComposerView()
    let stack = UIStackView()
    private let titleButton = UIButton(type: .system)
    var facts = ChatPageFacts()
    var strings: ConduitStrings
    var draft = SharedDraft()
    private var ink: UIColor = .label
    private var paper: UIColor = .systemBackground
    /// Under 26, the page's colour under the stack, so text that scrolls
    /// under it does not show between the pill and the screen's edge.
    private let fade = StackFade()
    /// The services refused a send because a reply runs, while neither the
    /// app nor the page knew of one: the button is Stop until they agree
    /// again, so the person can end whatever the services see running.
    var refusedAsRunning = false
    /// A refused send's text on its way back into the field, kept until
    /// Flutter's composer, which keeps the draft, has taken it.
    var heldText: SendRecovery.HeldText?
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
    var notices = PageNotices()
    /// The messages queued behind the answer, their line and their sheet.
    lazy var queue: ChatQueueModel? = client.map { client in
      ChatQueueModel(client: client) { [weak self] in (self?.model?.chatId, self?.model?.conversation ?? -1) }
    }
    /// A Hermes Desktop Gateway's queue, in the same line and sheet.
    lazy var hermesQueue: HermesQueueModel? = client.map { client in
      HermesQueueModel(client: client) { [weak self] in (self?.model?.chatId, self?.model?.conversation ?? -1) }
    }
    let queueRow = ChatQueueRow()
    weak var queueSheet: ChatQueueSheet?
    /// The draft's saved recordings and their line (`ChatPageRecordings.swift`).
    lazy var recordings: ChatRecordingsModel? = client.map { client in
      // The app's open chat as the app says it, known before the transcript
      // has opened it: what `openChat` is checked against.
      ChatRecordingsModel(client: client) { [weak self] in (self?.facts.chatId, self?.model?.conversation ?? -1) }
        temporary: { [weak self] in self?.facts.temporary ?? false }
    }
    let recordingsRow = ChatRecordingsRow()
    /// The question or approval Open WebUI waits on (`ChatPagePrompt.swift`).
    lazy var prompt: ChatPromptModel? = client.map { ChatPromptModel(client: $0) { [weak self] in self?.model?.chatId } }
    /// The Hermes approval waiting in the chat shown (`ChatPageApproval.swift`).
    lazy var approval: ChatApprovalModel? = client.map { ChatApprovalModel(client: $0) { [weak self] in self?.model?.chatId } }
    let promptCard = ChatPromptCard()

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
        transcript.onOpenThread = { [weak self] chat, top, open in
          guard let self, let from = self.facts.chatId else { return }
          self.threadTrail.opened(chat, from: from, topRow: top, open: open)
          self.handOff?(.openChat(chat))
        }
        transcript.answering = { [weak self] in self?.answering ?? false }
        transcript.temporaryChat = { [weak self] in self?.facts.temporary ?? false }
        transcript.queuedActions = client.map { client in
          QueuedAnswerActions(client: client) { [weak self] in (self?.model?.chatId, self?.model?.conversation ?? -1) }
        }
        transcript.embedDocuments = EmbedDocuments(client: client) { [weak self] in
          (self?.model?.chatId, self?.model?.conversation ?? -1)
        }
        transcript.say = { [weak self] in self?.say($0) }
        transcript.workingDirectory = { [weak self] in self?.hermesQueue?.workingDirectory }
        transcript.dressSheet = { [weak self] in self?.dress($0) }
        transcript.onCompare = { [weak self] in self?.compare($0) }
      }
      model?.onMergeFailed = { [weak self] in self?.mergeFailed($0) }
      model?.onTextBack = { [weak self] text, chatId in self?.putBack(text, chatId: chatId) }
      noticeBar.onAction = { [weak self] in self?.noticeActed() }

      composer.onEdit = { [weak self] text in self?.edited(text) }
      composer.onPrimary = { [weak self] in self?.primary() }
      composer.onReturnKey = { [weak self] in self?.primary(returnKey: true) }
      composer.onStop = { [weak self] in self?.act(.stop) }
      composer.onSteer = { [weak self] in self?.steerTapped() }
      wireQueue()
      wireRecordings()
      composer.onDictate = { [weak self] in self?.handOff?(.dictate) }
      composer.onStopDictation = { [weak self] in self?.handOff?(.stopDictation) }
      composer.onCancelDictation = { [weak self] in self?.handOff?(.cancelDictation) }
      composer.onAttach = { [weak self] in self?.togglePanel() }
      composer.onRemoveAttachment = { [weak self] key in self?.handOff?(.removeAttachment(key)) }
      composer.onSwitchOff = { [weak self] id in self?.handOff?(.attachAction(id)) }
      composer.onShowAttachmentError = { [weak self] words in self?.say(words) }
      composer.onPasteImages = { [weak self] in self?.pasteImages($0) ?? false }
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
      stack.addArrangedSubview(recordingsRow)
      stack.addArrangedSubview(queueRow)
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
        queueRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        recordingsRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        noticeBar.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
        // At most a third of the page's height, whatever it becomes (a turn
        // to landscape, Split View), so the message box stays in sight.
        noticeBar.heightAnchor.constraint(lessThanOrEqualTo: view.heightAnchor, multiplier: 1.0 / 3),
        stopReading.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
      ])
      wirePrompt()
      titleButton.titleLabel?.adjustsFontForContentSizeCategory = true
      titleButton.addAction(
        UIAction { [weak self] _ in self?.handOff?(.pickModel) }, for: .primaryActionTriggered)
      navigationItem.titleView = titleButton
    }

    func stop() {
      cancelEdit()
      hermesQueue?.stop()
      transcript?.stop()
      recordingClock?.invalidate()
      recordingClock = nil
      stopNoticeClock()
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
      // Rename, Delete and Move's prompts in the app's language.
      rowMenus?.strings = strings
      hermesMenus?.strings = strings
      view.backgroundColor = page
      ink = text
      paper = page
      fade.color = page
      noticeBar.label.textColor = text.withAlphaComponent(0.7)
      status = content.status
      // A chat shared by another user, or another app's Hermes session:
      // nothing can be sent, as Flutter's composer becomes a notice.
      composer.isHidden = facts.readOnly || promptCard.typing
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
      // Another chat: what More opened was the last one's.
      if facts.chatId != self.facts.chatId { chatOpened.close(from: self) }
      recordingsFollow(from: self.facts, to: facts)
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
      showQueue()
      showRecordings()
      showPrompt()
      showDictation()
      showTray()
      sayNotice()
    }

    // MARK: Attach

    /// The composer's plus, its panel's switches that are on, its tray and
    /// an image's paste, as the app says; none of it while a question is
    /// edited (the app's edit takes no attachments).
    private func showTray() {
      let editing = editingQuestion != nil
      composer.attachOffered = ComposerRules.plusShown(attachOffered: facts.attachOffered) && !editing
      composer.pastesImages = facts.pasteOwner != nil && !editing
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
      if id == ComparisonSetup.panelAction { return startCompare() }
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
    func dress(_ sheet: UINavigationController) {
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
      if let queueSheet { dress(queueSheet) }
      sheets.shown.forEach(dress)
      if let diffSheet = transcript?.diffSheet { dress(diffSheet) }
      if let embedSheet = transcript?.embedSheet { dress(embedSheet) }
      if let editing = promptCard.editing { dress(editing) }
    }

    /// Presents `alert` over what is presented over the window now, or over
    /// the page.
    func presentOnTop(_ alert: UIViewController) {
      var top: UIViewController = self
      while let presented = top.presentedViewController, !presented.isBeingDismissed { top = presented }
      recordOpened(alert)
      top.present(alert, animated: true)
    }

    /// Says `message` in an alert with OK, once it can be seen.
    func say(_ message: String, conversation: Int? = nil) {
      notices.page(message, conversation: conversation)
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
      guard settled, let notice = notices.next(canPresent: true, conversation: model?.conversation) else {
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
      composer.dictationOffered = offersDictation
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

    /// The capsule: the composer's passing notice, else the dictation's
    /// state while it runs, else the chat's state (`PageNotices.capsule`).
    func showStatus() {
      let dictating: String?
      switch DictationFace(facts.dictation).status {
      case .recording:
        let elapsed = DictationFace.elapsed(Date().timeIntervalSince(recordingSince ?? Date()))
        dictating = "\(strings.recordingAudio) \(elapsed)"
      case .transcribing:
        dictating = strings.transcribingAudio
      case nil:
        dictating = nil
      }
      let says = notices.capsule(dictation: dictating, status: status)
      let said = says.text
      noticeBar.show(said, action: says.action, wide: says.wide)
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
        facts.composerNotice, action: facts.composerNoticeAction, revision: facts.composerNoticeRevision,
        chat: facts.chatId, conversation: model?.conversation)
      guard notices != before else { return }
      PageLog.log.notice("composer-notice")
      sayPassing()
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
      showRecordings()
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
      showRecordings()
      composer.dictationOffered = offersDictation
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
    /// standard page would not get (`TranscriptWords.editRefusal`). Said once
    /// nothing over the page moves, over a sheet opened meanwhile.
    private func editRefused(_ reason: NotSent) {
      guard let message = TranscriptWords(strings).editRefusal(reason) else { return }
      say(message, conversation: model?.conversation)
    }

    /// Puts a refused send's `text` back into the field of the chat
    /// `chatId` (nil: a new chat), once Flutter's composer holds that chat's
    /// draft, and again until the composer has taken it.
    /// A reply runs: the app says so (its own transcript, by the core's
    /// rule), or the services refused a send for one the app does not show.
    var answering: Bool {
      facts.answering || refusedAsRunning
    }

    func showButton() {
      composer.show(
        face: editingQuestion != nil
          ? ComposerFace(disc: .send(enabled: editSendable))
          : busyFace,
        strings: strings, ink: ink, paper: paper)
    }

    /// The person typed: Flutter's composer, which keeps the draft, has it.
    /// The edit's number.
    @discardableResult
    func edited(_ text: String) -> Int {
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

    /// The round button, or a Return that sends: what the busy rule says.
    private func primary(returnKey: Bool = false) {
      if !ComposerRules.sends(dictation: facts.dictation) { return }
      if editingQuestion != nil {
        sendEdit()
        return
      }
      let actions = busyActions
      act(
        returnKey
          ? ComposerRules.returnTap(actions, text: composer.text, callOut: wordsOut)
          : ComposerRules.tap(actions, text: composer.text, callOut: wordsOut))
    }

    /// Sends `words` in the app's open chat. `typed` is the composer's text
    /// when it sent them (a follow-up sends none): cleared at once, as
    /// Flutter's composer clears, and put back if the send is refused.
    func send(_ words: String, typed: String?, compare: [String] = []) {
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
      // the files drawn with its question, and what it names; a follow-up
      // takes nothing and leaves the tray as it is (`followUp`).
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
            words, typed: typed, files: files, shownTray: shown, followUp: typed == nil, compare: compare)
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
          if same { self.compareRefused(reason, sent: compare, conversation) }
        }
      }
    }

    func showBar(_ content: ChatPageContent, strings: ConduitStrings, text: UIColor) {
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
      // Back to the chat a report's Thread was opened from, at its row.
      if threadTrail.shows(facts.chatId) { transcript?.landAt = nil }
      if threadTrail.backShows(on: facts.chatId) {
        let back = UIBarButtonItem(
          title: nil, image: UIImage(systemName: "chevron.backward"),
          primaryAction: UIAction { [weak self] _ in
            // Kept until the chat it goes to shows: a cancelled open keeps Back.
            guard let self, let step = self.threadTrail.back() else { return }
            self.transcript?.landAt = (step.from, step.topRow, step.open)
            self.handOff?(.openChat(step.from))
          }, menu: nil)
        back.accessibilityLabel = strings.back
        navigationItem.leftBarButtonItem = back
      } else {
        navigationItem.leftBarButtonItem = sidebar
      }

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
    var lastBarWidth = 0.0
    /// What the bar last showed, to show again when its room changes.
    var lastBar: (content: ChatPageContent, strings: ConduitStrings, text: UIColor)?
    /// Save Chat is on its way.
    var saving = false
    lazy var temporarySwitch = client.map(ChatTemporarySwitch.init)
    /// The bar's More button, where what its menu opens comes from.
    weak var moreButton: UIBarButtonItem?
    /// What More opened for the chat (Share Chat's sheets, the chat
    /// actions' prompts), which closes when the page's chat changes.
    let chatOpened = OpenedPresentations()
    /// Chat Settings, Context & Usage and Merge Responses, while one is up.
    let sheets = ChatPageSheets()
    lazy var compareActions: ChatCompareActions? = client.map { client in
      ChatCompareActions(client: client) { [weak self] in (self?.model?.chatId, self?.model?.conversation ?? -1) }
    }
    lazy var compareStart: ChatCompareStart? = client.map { client in
      ChatCompareStart(client: client) { [weak self] in self?.model?.conversation ?? -1 }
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

    // MARK: More

    lazy var pageActions: ChatPageActions? = client.map { client in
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

    lazy var rowMenus: ChatRowMenus? = pageActions.map { actions in
      let menus = ChatRowMenus(target: actions, presenter: self)
      menus.strings = strings
      menus.presentOnTop = { [weak self] in
        self?.chatOpened.add($0)
        self?.anchorToMore($0)
        self?.presentOnTop($0)
      }
      return menus
    }

    lazy var hermesActions: ChatPageHermesActions? = client.flatMap { client in
      guard let page = pageActions else { return nil }
      let actions = ChatPageHermesActions(client: client, page: page)
      actions.onFailure = { [weak self] failure in
        guard let self else { return }
        self.say(HermesRowMenus.message(failure, self.strings))
      }
      return actions
    }

    lazy var hermesMenus: HermesRowMenus? = hermesActions.map { actions in
      let menus = HermesRowMenus(target: actions, presenter: self)
      menus.strings = strings
      menus.presentOnTop = rowMenus?.presentOnTop
      return menus
    }

  }
#endif
