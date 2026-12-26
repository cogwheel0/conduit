import ConduitProtocol
import Foundation

/// The page an HTML or web page embed is shown as, from the core
/// (`embeds.document`), for the chat and account the page shows: a reply
/// once another chat opened or another account signed in is not shown.
@MainActor
public final class EmbedDocuments {
  public enum Outcome: Equatable, Sendable {
    case page(EmbedDocument)
    /// Refused (an embed with nothing to show, a session gone) or no host.
    case failed
    /// Answered for a chat or account the page no longer shows.
    case ignored
  }

  let client: ScreenHostClient?
  /// The chat the page shows now, and its counter (`TranscriptModel`'s
  /// `chatId` and `conversation`). A new chat getting its id is the same
  /// conversation.
  private let current: () -> (chatId: String?, conversation: Int)
  private let accounts: AccountChanges
  private var watching: AnyObject?
  /// Another account in charge, or a session gone, heard while the
  /// sheet is up: the page it shows was the earlier account's. True where that
  /// is certain (`AccountChanges.certain`).
  var onAccountsChanged: ((Bool) -> Void)?

  public init(client: ScreenHostClient?, current: @escaping () -> (chatId: String?, conversation: Int)) {
    self.client = client
    self.current = current
    accounts = AccountChanges(client)
    watching = AccountChanges(client) { [weak self] in
      guard let self else { return }
      self.onAccountsChanged?(self.accounts.certain)
    }
  }

  /// The chat and the account now.
  struct Moment: Equatable {
    var conversation: Int
    var account: Int
  }

  var moment: Moment { Moment(conversation: current().conversation, account: accounts.count) }

  public func document(_ embed: EmbedDto) async -> Outcome {
    guard let client else { return .failed }
    let asked = moment
    let outcome: Outcome
    do {
      outcome = .page(try await client.call(Methods.EmbedsDocument.self, EmbedDocumentQuery(embed: embed)))
    } catch {
      outcome = .failed
    }
    return asked == moment ? outcome : .ignored
  }
}

/// What the embed sheet shows while its page loads, from what the core,
/// the network and WebKit tell it. A web page loads in a frame inside the
/// core's page, and WebKit reports no failure of a frame (a name, a
/// connection, TLS, an address it blocks), only of the page around it,
/// which finishes only once its frames have. So a web page starts only once
/// the network's state is known, fails when the device goes offline before
/// its document answers, and counts as shown only when its document
/// answered before the page around it finished.
struct EmbedLoad: Equatable {
  enum Shown: Equatable {
    case loading
    case page
    case failed(Failure)
  }

  enum Failure: Equatable {
    /// The core gave no page.
    case refused
    case offline
    /// The web page's document never answered.
    case notAnswered
    /// The web page's document answered an HTTP error.
    case status(Int)
    /// The web page's document is not one a web view shows, or there is
    /// none (204, 205).
    case cannotShow
    /// The page around it failed, in the web view's words.
    case said(String)
    /// The server did not open the artifact.
    case artifact(ArtifactRefusal)
  }

  let webPage: Bool
  private(set) var shown = Shown.loading
  private(set) var hasDocument = false
  private var online: Bool?
  private var started = false
  private var answered = false
  /// A frame's web document has answered since the page started.
  private var heard = false

  init(webPage: Bool) { self.webPage = webPage }

  /// The core's page arrived; true when the web view starts now.
  mutating func documentArrived() -> Bool {
    hasDocument = true
    return start()
  }

  mutating func documentRefused(_ why: Failure = .refused) { shown = .failed(why) }

  /// True when the web view starts now.
  mutating func pathChanged(online: Bool) -> Bool {
    self.online = online
    guard webPage else { return false }
    if !started { return start() }
    if !online, shown == .loading, !answered { shown = .failed(.offline) }
    return false
  }

  private mutating func start() -> Bool {
    guard hasDocument, !started, shown == .loading else { return false }
    if webPage {
      guard let online else { return false }
      guard online else {
        shown = .failed(.offline)
        return false
      }
    }
    started = true
    return true
  }

  /// A frame's document answered (`decidePolicyFor navigationResponse`,
  /// not for the main frame). WebKit names no frame for a response, follows
  /// a frame's redirects without asking, and gives no public way to tell a
  /// frame inside the web page from the page's own frame. The core's page
  /// holds one frame, the web page's, and frames the web page holds load
  /// only after its document answered: so the first web response is the
  /// page's own, at whatever address its redirects ended, and decides the
  /// preview. Nothing later does: a frame inside the page failing, or the
  /// page's own frame moving on to an error page, shows in the page.
  mutating func frameAnswered(url: String, status: Int, canShow: Bool) {
    let scheme = URLComponents(string: url)?.scheme?.lowercased()
    guard webPage, started, !heard, scheme == "http" || scheme == "https" else { return }
    heard = true
    if status >= 400 {
      failed(.status(status))
    } else if !canShow || status == 204 || status == 205 {
      // Cancelled, as anything a web view cannot show is: nothing is saved.
      failed(.cannotShow)
    } else {
      answered = true
    }
  }

  /// The core's page finished, and with it every frame in it.
  mutating func wrapperFinished() {
    guard started, shown == .loading else { return }
    shown = !webPage || answered ? .page : .failed(.notAnswered)
  }

  mutating func failed(_ failure: Failure) {
    if case .failed = shown { return }
    shown = .failed(failure)
  }

  /// Retry asks the core again: what the page may do (`pageScript`) is as
  /// old as the document.
  mutating func retry() {
    shown = .loading
    hasDocument = false
    started = false
    answered = false
    heard = false
  }
}

/// A web page embed's address as the card and the sheet show it.
enum EmbedAddress {
  /// As written, with `//` taken as https, as the core reads it.
  static func full(_ source: String) -> String {
    let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.hasPrefix("//") ? "https:\(trimmed)" : trimmed
  }

  /// Host first: the address without its scheme or any user name, so what
  /// will load is read before the rest. As written when it names no host.
  static func shown(_ source: String) -> String {
    let full = full(source)
    guard let components = URLComponents(string: full), let host = host(source) else { return full }
    let port = components.port.map { ":\($0)" } ?? ""
    let query = components.percentEncodedQuery.map { "?\($0)" } ?? ""
    return "\(host)\(port)\(components.percentEncodedPath)\(query)"
  }

  static func host(_ source: String) -> String? {
    guard let host = URLComponents(string: full(source))?.host, !host.isEmpty else { return nil }
    return host
  }
}

#if os(iOS)
  import ConduitStrings
  import Network
  import SafariServices
  import UIKit
  import WebKit

  /// An HTML or web page embed, shown full height in a sheet over the chat:
  /// the core's page (`embeds.document`) in a web view made when the sheet
  /// opens and let go when it closes, so at most one is alive. The page is a
  /// tool's or a model's, so the web view keeps nothing (a non-persistent
  /// store), offers the page no way to the app (no script handlers), refuses
  /// the camera and microphone, saves nothing it cannot show, and takes
  /// every navigation through the core's rules (`EmbedPolicy`): a tapped
  /// web link opens in Safari's in-app view, a mail link in Mail, nothing
  /// else anywhere.
  ///
  /// An artifact (`embeds.artifact`) shows in it the same way, with more to
  /// it: the core's scripts and rules hold its page, which can ask the app to
  /// save, once the person allows it, and a link asks before it opens.
  final class ChatEmbedSheet: UIViewController, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    static func presented(
      embed: SheetEmbed, documents: EmbedDocuments?, strings: ConduitStrings, say: ((String) -> Void)?
    ) -> UINavigationController {
      let sheet = ChatEmbedSheet(embed: embed, documents: documents, strings: strings, say: say)
      let navigation = UINavigationController(rootViewController: sheet)
      navigation.modalPresentationStyle = .pageSheet
      if let presentation = navigation.sheetPresentationController {
        presentation.detents = [.large()]
        presentation.prefersGrabberVisible = true
      }
      return navigation
    }

    private let embed: SheetEmbed
    private let documents: EmbedDocuments?
    private let strings: ConduitStrings
    /// Says something once the sheet is gone.
    private let say: ((String) -> Void)?
    /// The page to load. Not as its type: an artifact's is to print nowhere.
    private var document: (html: String, baseUrl: String, pageScript: String)?
    private var artifact: ArtifactDocument?
    private var saves = UnsettledSaves()
    /// Says that parts of an artifact may be missing.
    private let missing = PageItemCell.label(.footnote, .secondaryLabel)
    private var load: EmbedLoad
    private var webView: WKWebView?
    private var asking: Task<Void, Never>?
    /// A question that waits for the one on screen.
    private var waiting: (() -> Void)?
    /// Whether the device has a way out: a web page waits for the first
    /// answer, and fails when the way goes before its document answers.
    private var path: NWPathMonitor?
    private let spinner = UIActivityIndicatorView(style: .large)
    private let failure = UIStackView()
    private let message = PageItemCell.label(.body, .secondaryLabel)
    private let address = UITextView()
    /// The whole address while it fits; at large text sizes it scrolls in
    /// what the message and Retry leave.
    private lazy var addressHeight = address.heightAnchor.constraint(equalToConstant: 0)
    private let retry = UIButton(configuration: .gray())

    private init(
      embed: SheetEmbed, documents: EmbedDocuments?, strings: ConduitStrings, say: ((String) -> Void)?
    ) {
      self.embed = embed
      self.documents = documents
      self.strings = strings
      self.say = say
      load = EmbedLoad(webPage: embed.address != nil)
      super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .systemBackground
      navigationItem.title = title(of: embed)
      navigationItem.rightBarButtonItem = UIBarButtonItem(
        title: strings.done, primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) })
      spinner.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(spinner)
      setUpFailure()
      NSLayoutConstraint.activate([
        spinner.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
        spinner.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
        failure.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
        failure.topAnchor.constraint(greaterThanOrEqualTo: view.layoutMarginsGuide.topAnchor),
        failure.bottomAnchor.constraint(lessThanOrEqualTo: view.layoutMarginsGuide.bottomAnchor),
        failure.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
        failure.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
      ])
      documents?.onAccountsChanged = { [weak self] certain in
        guard let self else { return }
        guard case .artifact = self.embed, !certain else { return self.leave() }
        // Heard for a lost connection as well, which a page outlives.
        if let page = self.artifact { self.tell(ArtifactPageMessage(pageId: page.pageId)) }
      }
      if embed.address != nil {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
          DispatchQueue.main.async { self?.pathChanged(online: path.status == .satisfied) }
        }
        monitor.start(queue: .global(qos: .utility))
        path = monitor
      }
      if case .embed = embed { ask() }
    }

    /// An artifact's page is made light or dark, which is known only here.
    override func viewIsAppearing(_ animated: Bool) {
      super.viewIsAppearing(animated)
      if case .artifact = embed, asking == nil { ask() }
    }

    private func title(of embed: SheetEmbed) -> String {
      switch embed {
      case .artifact(let artifact): return artifact.title.isEmpty ? strings.artifactUntitled : artifact.title
      case .embed(_, let tool):
        let name = tool ? strings.toolCallEmbeddedOutput : strings.embedPreviewTitle
        return embed.address.flatMap(EmbedAddress.host) ?? name
      }
    }

    private func setUpFailure() {
      message.textAlignment = .center
      address.isEditable = false
      address.isSelectable = true
      address.isScrollEnabled = true
      address.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
      // Below the message's and Retry's hold, so the address gives way first.
      addressHeight.priority = .defaultHigh - 1
      address.dataDetectorTypes = []
      address.backgroundColor = .clear
      address.textAlignment = .center
      address.font = UIFont.preferredFont(forTextStyle: .footnote).monospaced()
      address.adjustsFontForContentSizeCategory = true
      address.textColor = .label
      address.scrollsToTop = false
      address.text = EmbedAddress.full(embed.address ?? "")
      address.isHidden = embed.address == nil
      retry.configuration?.title = strings.retry
      retry.addAction(UIAction { [weak self] _ in self?.retried() }, for: .primaryActionTriggered)
      for view in [message, address, retry] as [UIView] { failure.addArrangedSubview(view) }
      failure.axis = .vertical
      failure.alignment = .center
      failure.spacing = 12
      failure.translatesAutoresizingMaskIntoConstraints = false
      failure.isHidden = true
      view.addSubview(failure)
      NSLayoutConstraint.activate([address.widthAnchor.constraint(equalTo: failure.widthAnchor), addressHeight])
    }

    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      guard failure.bounds.width > 0 else { return }
      let fits = address.sizeThatFits(CGSize(width: failure.bounds.width, height: .greatestFiniteMagnitude)).height
      if addressHeight.constant != fits { addressHeight.constant = fits }
    }

    /// Nothing more is saved from when the sheet is sure to close, not only
    /// once it has moved out: at once by Done, and by a swipe as the finger
    /// lets go of it.
    override func viewWillDisappear(_ animated: Bool) {
      super.viewWillDisappear(animated)
      guard navigationController?.isBeingDismissed ?? isBeingDismissed else { return }
      guard let transition = transitionCoordinator, transition.isInteractive else { return closeArtifact() }
      transition.notifyWhenInteractionChanges { [weak self] in
        if !$0.isCancelled { self?.closeArtifact() }
      }
    }

    /// Done or a swipe closed the sheet: its web view, and the process
    /// WebKit ran it in, go now.
    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      guard navigationController?.isBeingDismissed ?? isBeingDismissed else { return }
      asking?.cancel()
      dropWebView()
      closeArtifact()
      path?.cancel()
      path = nil
    }

    private func pathChanged(online: Bool) {
      if load.pathChanged(online: online) { startPage() } else { show() }
    }

    /// Draws what `load` says now.
    private func show() {
      let shown = load.shown
      spinner.isHidden = shown != .loading
      if shown == .loading { spinner.startAnimating() } else { spinner.stopAnimating() }
      webView?.isHidden = shown != .page
      guard case .failed(let why) = shown else {
        failure.isHidden = true
        return
      }
      dropWebView()
      message.text = words(why)
      if case .artifact(let refusal) = why { retry.isHidden = !refusal.canRetry } else { retry.isHidden = false }
      guard failure.isHidden else { return }
      failure.isHidden = false
      UIAccessibility.post(notification: .layoutChanged, argument: message)
    }

    private func words(_ failure: EmbedLoad.Failure) -> String {
      switch failure {
      case .refused, .notAnswered, .cannotShow: strings.embedLoadFailed
      // In the system's words, as a page's own failure is said.
      case .offline: URLError(.notConnectedToInternet).localizedDescription
      case .status(let status): strings.embedLoadFailedWithStatus(status: status)
      case .said(let words): words.isEmpty ? strings.embedLoadFailed : words
      case .artifact(let refusal):
        switch refusal.reason {
        case .offline: strings.artifactOffline
        case .signedOut: strings.artifactSignedOut
        case .notAllowed: strings.artifactNotAllowed
        case .gone: strings.artifactGone
        case .tooLarge: strings.artifactTooLarge
        case .failed: strings.artifactNotOpened
        }
      }
    }

    private func retried() {
      if case .artifact = embed {
        // Opened anew, with what it saved by now.
        closeArtifact()
        load = EmbedLoad(webPage: false)
        return ask()
      }
      load.retry()
      ask()
    }

    /// The page, from the core.
    private func ask() {
      show()
      asking?.cancel()
      switch embed {
      case .embed(let embed, _): ask(for: embed)
      case .artifact(let artifact): ask(for: artifact)
      }
    }

    private func ask(for artifact: MadeArtifactDto) {
      let dark = traitCollection.userInterfaceStyle == .dark
      let locale = strings.localization
      asking = Task { [weak self, documents] in
        let outcome = await documents?.artifact(artifact, dark: dark, locale: locale) ?? .ignored
        guard let self, !Task.isCancelled else {
          // The sheet went meanwhile: so does the page.
          if case .page(let page) = outcome { documents?.giveBack(page) }
          return
        }
        switch outcome {
        case .page(let page):
          self.artifact = page
          self.document = (page.html, page.baseUrl, "")
          self.offerBrowser(page.webAddress)
          if self.load.documentArrived() { self.startPage() } else { self.show() }
        case .refused(let refusal):
          self.offerBrowser(refusal.webAddress)
          self.load.documentRefused(.artifact(refusal))
          self.show()
        case .ignored: self.presentingViewController?.dismiss(animated: false)
        }
      }
    }

    private func ask(for embed: EmbedDto) {
      asking = Task { [weak self, documents] in
        let outcome = await documents?.document(embed) ?? .failed
        guard let self, !Task.isCancelled else { return }
        switch outcome {
        case .page(let page):
          self.document = (page.html, page.baseUrl, page.pageScript)
          if self.load.documentArrived() { self.startPage() } else { self.show() }
        case .failed:
          self.load.documentRefused()
          self.show()
        // Another chat or account: the sheet was for the one before.
        case .ignored: self.presentingViewController?.dismiss(animated: false)
        }
      }
    }

    /// A new web view, given the page at the core's address.
    private func startPage() {
      guard let document, let base = URL(string: document.baseUrl) else {
        load.failed(.refused)
        return show()
      }
      dropWebView()
      show()
      guard let rules = artifact?.contentRules else { return load(document.html, at: base, rules: nil) }
      // The page loads only once the rules that hold it are set.
      asking = Task { [weak self] in
        let list = try? await WKContentRuleListStore.default().compileContentRuleList(
          forIdentifier: Self.rulesName, encodedContentRuleList: rules)
        guard let self, !Task.isCancelled else { return }
        guard let list else { return self.failed(.refused) }
        self.load(document.html, at: base, rules: list)
      }
    }

    private static let rulesName = "conduit-artifact"

    private func load(_ html: String, at base: URL, rules: WKContentRuleList?) {
      let configuration = WKWebViewConfiguration()
      if let artifact {
        let content = configuration.userContentController
        content.addUserScript(
          WKUserScript(source: artifact.frameScripts, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        content.add(WeakScriptHandler(self), name: "conduitHost")
        if let rules { content.add(rules) }
      }
      // The host gives a store of its own the web views' Tailscale rule.
      configuration.websiteDataStore = .nonPersistent()
      configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
      // An artifact's is among its own scripts.
      if let script = document?.pageScript, !script.isEmpty {
        configuration.userContentController.addUserScript(
          WKUserScript(
            source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false))
      }
      let web = WKWebView(frame: view.bounds, configuration: configuration)
      web.navigationDelegate = self
      web.uiDelegate = self
      // A link's preview would load it outside these rules.
      web.allowsLinkPreview = false
      web.isOpaque = false
      web.backgroundColor = .clear
      web.isHidden = true
      web.translatesAutoresizingMaskIntoConstraints = false
      view.insertSubview(web, at: 0)
      NSLayoutConstraint.activate([
        web.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
        web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      ])
      if artifact?.loadsOtherSites == true {
        missing.text = strings.htmlFileMissingParts
        missing.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(missing)
        NSLayoutConstraint.activate([
          missing.topAnchor.constraint(equalTo: web.bottomAnchor, constant: 8),
          missing.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
          missing.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
          missing.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
        ])
      } else {
        // Its own line about saving stands at the page's end, clear of the
        // home indicator.
        let end = artifact == nil ? view.bottomAnchor : view.safeAreaLayoutGuide.bottomAnchor
        web.bottomAnchor.constraint(equalTo: end).isActive = true
      }
      webView = web
      web.loadHTMLString(html, baseURL: base)
    }

    private func dropWebView() {
      guard let web = webView else { return }
      webView = nil
      web.stopLoading()
      web.navigationDelegate = nil
      web.uiDelegate = nil
      web.configuration.userContentController.removeScriptMessageHandler(forName: "conduitHost")
      web.removeFromSuperview()
      missing.removeFromSuperview()
    }

    // MARK: An artifact's page and the app

    /// Open in Browser, by the page's address there or the one a refusal has.
    private func offerBrowser(_ address: String?) {
      navigationItem.leftBarButtonItem = address.flatMap(URL.init).map { url in
        let button = UIBarButtonItem(
          image: UIImage(systemName: "safari"),
          primaryAction: UIAction { _ in UIApplication.shared.open(url) })
        button.accessibilityLabel = strings.terminalOpenInBrowserAction
        return button
      }
    }

    private func closeArtifact() {
      guard let page = artifact else { return }
      artifact = nil
      // The rules name the server, and the store keeps them in a file.
      if page.contentRules != nil {
        WKContentRuleListStore.default().removeContentRuleList(forIdentifier: Self.rulesName) { _ in }
      }
      documents?.giveBack(page)
    }

    func userContentController(_ content: WKUserContentController, didReceive message: WKScriptMessage) {
      guard message.webView === webView, message.frameInfo.isMainFrame, let payload = message.body as? String,
        let page = artifact
      else { return }
      tell(ArtifactPageMessage(pageId: page.pageId, payload: payload))
    }

    private func tell(_ message: ArtifactPageMessage) {
      saves.sent(message)
      Task { [weak self, documents] in
        let reply = await documents?.send(message)
        guard let self else { return }
        // Counted for a page that Retry has replaced, too.
        if let reply { self.saves.answered(message, reply) }
        let shown = { [weak self] in self?.artifact?.pageId == message.pageId }
        guard shown() else { return }
        let answer = reply ?? self.saves.failed(message, words: self.strings.artifactSaveUnknown)
        if answer.closed { return self.leave() }
        await answer.handOver { [weak self] in _ = try? await self?.webView?.evaluateJavaScript($0) }
        guard shown() else { return }
        if let title = answer.ask { self.askToSave(title, page: message.pageId) }
        if let link = answer.link { self.askToOpen(link) }
      }
    }

    /// The app takes the sheet away, for another account or chat: a change that
    /// may be lost is said then. After Done or a swipe nothing is.
    func leave() {
      let words = artifact == nil || saves.isEmpty ? nil : strings.artifactSaveUnknown
      closeArtifact()
      let tell = { [say] in if let words { say?(words) } }
      let go = { [weak self] in self?.presentingViewController?.dismiss(animated: false, completion: tell) ?? () }
      guard navigationController?.isBeingDismissed == true else { return go() }
      // Being dragged away: only the going waits for the end of that. Back up,
      // it would stay over the other chat.
      guard let transition = transitionCoordinator else { return tell() }
      transition.animate(alongsideTransition: nil) { $0.isCancelled ? go() : tell() }
    }

    private func askToSave(_ title: String, page: String) {
      // Over a link's question, once that is answered: this one comes once.
      if presentedViewController != nil {
        waiting = { [weak self] in self?.askToSave(title, page: page) }
        return
      }
      let answer = { [weak self] (allow: Bool) in
        self?.tell(ArtifactPageMessage(pageId: page, allow: allow)) ?? ()
      }
      question(
        strings.artifactSaveTitle(title: title.isEmpty ? self.title(of: embed) : title), strings.artifactSaveMessage,
        no: strings.directMcpApprovalDeny, yes: strings.mcpAppToolCallAllow, answer: answer)
    }

    private func askToOpen(_ link: String) {
      guard presentedViewController == nil, let url = EmbedPolicy.allowedExternalLink(link) else { return }
      question(strings.mcpAppOpenLinkTitle, link, no: strings.cancel, yes: strings.mcpAppOpenLinkConfirm) {
        if $0 { UIApplication.shared.open(url) }
      }
    }

    private func question(_ title: String, _ words: String, no: String, yes: String, answer: @escaping (Bool) -> Void) {
      let alert = UIAlertController(title: title, message: words, preferredStyle: .alert)
      for (name, style, allow) in [(no, UIAlertAction.Style.cancel, false), (yes, .default, true)] {
        alert.addAction(
          UIAlertAction(title: name, style: style) { [weak self] _ in
            answer(allow)
            let next = self?.waiting
            self?.waiting = nil
            // The alert is gone only after its action has run.
            DispatchQueue.main.async { next?() }
          })
      }
      present(alert, animated: true)
    }

    private func failed(_ failure: EmbedLoad.Failure) {
      load.failed(failure)
      show()
    }

    // MARK: Navigation, by the core's rules

    func webView(
      _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
      decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
      guard webView === self.webView, let target = action.request.url?.absoluteString else {
        return decisionHandler(.cancel)
      }
      // The document of the frame that navigates: a web page's own frame,
      // not the core's page around it.
      let frame = action.targetFrame ?? action.sourceFrame
      switch EmbedPolicy.navigation(
        target, frameUrl: frame.request.url?.absoluteString, linkActivated: action.navigationType == .linkActivated,
        isForMainFrame: action.targetFrame?.isMainFrame ?? false)
      {
      case .allow: decisionHandler(.allow)
      case .cancel: decisionHandler(.cancel)
      case .openOutside:
        openOutside(target)
        decisionHandler(.cancel)
      }
    }

    func webView(
      _ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
      decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
      // A frame's document answering is the one word the sheet has of the
      // web page's frame.
      if webView === self.webView, !response.isForMainFrame, let url = response.response.url?.absoluteString {
        let status = (response.response as? HTTPURLResponse)?.statusCode ?? 200
        load.frameAnswered(url: url, status: status, canShow: response.canShowMIMEType)
        if case .failed = load.shown {
          decisionHandler(.cancel)
          return show()
        }
      }
      // Nothing the page links to is saved: what a web view cannot show is
      // not downloaded, as on Flutter's page.
      decisionHandler(response.canShowMIMEType ? .allow : .cancel)
    }

    /// An artifact may load from sites that are slow: it shows as it comes.
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
      guard webView === self.webView, artifact != nil else { return }
      load.wrapperFinished()
      show()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
      guard webView === self.webView else { return }
      load.wrapperFinished()
      show()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
      surface(error, from: webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
      surface(error, from: webView)
    }

    /// The page's own document failed: the web view's words for it, as
    /// Flutter's page says them. A navigation the rules cancelled is not a
    /// failure.
    private func surface(_ error: Error, from webView: WKWebView) {
      let error = error as NSError
      guard webView === self.webView,
        !(error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled),
        // WebKit's "frame load interrupted", for a navigation cancelled.
        !(error.domain == "WebKitErrorDomain" && error.code == 102)
      else { return }
      failed(.said(error.localizedDescription))
    }

    /// WebKit ended the page's process (memory, or long in the background):
    /// it says so, and Retry makes the page again.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
      guard webView === self.webView else { return }
      failed(.said(""))
    }

    // MARK: What the page asks of the app

    /// A popup opens outside the app when the rules say, never as a window.
    func webView(
      _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
      windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
      let target = action.request.url?.absoluteString
      if EmbedPolicy.opensWindowOutside(requestIsCurrent: webView === self.webView, targetUrl: target), let target {
        openOutside(target)
      }
      return nil
    }

    func webView(
      _ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
      initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
      decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
      decisionHandler(.deny)
    }

    /// As the page's own links open: the web in Safari's view over the
    /// sheet (no app a link would claim), mail in Mail.
    private func openOutside(_ target: String) {
      if let page = artifact {
        return tell(ArtifactPageMessage(pageId: page.pageId, link: target))
      }
      guard let url = EmbedPolicy.allowedExternalLink(target) else { return }
      switch url.scheme?.lowercased() {
      case "http", "https":
        let presenter = navigationController ?? self
        guard presenter.presentedViewController == nil else { return }
        let safari = SFSafariViewController(url: url)
        safari.modalPresentationStyle = .overFullScreen
        presenter.present(safari, animated: true)
      default:
        UIApplication.shared.open(url)
      }
    }
  }

  /// WebKit holds its message handlers, and with them the sheet.
  private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) { self.target = target }

    func userContentController(_ content: WKUserContentController, didReceive message: WKScriptMessage) {
      target?.userContentController(content, didReceive: message)
    }
  }
#endif
