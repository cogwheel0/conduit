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

  private let client: ScreenHostClient?
  /// The chat the page shows now, and its counter (`TranscriptModel`'s
  /// `chatId` and `conversation`). A new chat getting its id is the same
  /// conversation.
  private let current: () -> (chatId: String?, conversation: Int)
  private let accounts: AccountChanges
  private var watching: AnyObject?
  /// Any account change (another account, a session gone), heard while the
  /// sheet is up: the page it shows was the earlier account's.
  var onAccountsChanged: (() -> Void)?

  public init(client: ScreenHostClient?, current: @escaping () -> (chatId: String?, conversation: Int)) {
    self.client = client
    self.current = current
    accounts = AccountChanges(client)
    watching = client?.watch { [weak self] event in
      if case .event(_, .success(.accountsChanged)) = event { self?.onAccountsChanged?() }
    }
  }

  public func document(_ embed: EmbedDto) async -> Outcome {
    guard let client else { return .failed }
    let conversation = current().conversation
    let account = accounts.count
    let outcome: Outcome
    do {
      outcome = .page(try await client.call(Methods.EmbedsDocument.self, EmbedDocumentQuery(embed: embed)))
    } catch {
      outcome = .failed
    }
    guard current().conversation == conversation, accounts.count == account else { return .ignored }
    return outcome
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

  mutating func documentRefused() { shown = .failed(.refused) }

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

  /// Retry: true when the web view starts again now; false when the core is
  /// to be asked again (`hasDocument` is false) or the device is offline.
  mutating func retry() -> Bool {
    shown = .loading
    started = false
    answered = false
    heard = false
    return start()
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
  final class ChatEmbedSheet: UIViewController, WKNavigationDelegate, WKUIDelegate {
    static func presented(
      embed: EmbedDto, tool: Bool, documents: EmbedDocuments?, strings: ConduitStrings
    ) -> UINavigationController {
      let sheet = ChatEmbedSheet(embed: embed, tool: tool, documents: documents, strings: strings)
      let navigation = UINavigationController(rootViewController: sheet)
      navigation.modalPresentationStyle = .pageSheet
      if let presentation = navigation.sheetPresentationController {
        presentation.detents = [.large()]
        presentation.prefersGrabberVisible = true
      }
      return navigation
    }

    private let embed: EmbedDto
    private let tool: Bool
    private let documents: EmbedDocuments?
    private let strings: ConduitStrings
    private var document: EmbedDocument?
    private var load: EmbedLoad
    private var webView: WKWebView?
    private var asking: Task<Void, Never>?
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

    private init(embed: EmbedDto, tool: Bool, documents: EmbedDocuments?, strings: ConduitStrings) {
      self.embed = embed
      self.tool = tool
      self.documents = documents
      self.strings = strings
      load = EmbedLoad(webPage: embed.kind == .url)
      super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
      super.viewDidLoad()
      view.backgroundColor = .systemBackground
      let name = tool ? strings.toolCallEmbeddedOutput : strings.embedPreviewTitle
      navigationItem.title = embed.kind == .url ? EmbedAddress.host(embed.source ?? "") ?? name : name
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
      documents?.onAccountsChanged = { [weak self] in self?.presentingViewController?.dismiss(animated: false) }
      if embed.kind == .url {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
          DispatchQueue.main.async { self?.pathChanged(online: path.status == .satisfied) }
        }
        monitor.start(queue: .global(qos: .utility))
        path = monitor
      }
      ask()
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
      address.text = EmbedAddress.full(embed.source ?? "")
      address.isHidden = embed.kind != .url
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

    /// Done or a swipe closed the sheet: its web view, and the process
    /// WebKit ran it in, go now.
    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      guard navigationController?.isBeingDismissed ?? isBeingDismissed else { return }
      asking?.cancel()
      dropWebView()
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
      }
    }

    private func retried() {
      if load.retry() {
        startPage()
      } else if !load.hasDocument {
        ask()
      } else {
        show()
      }
    }

    /// The page, from the core.
    private func ask() {
      show()
      asking?.cancel()
      asking = Task { [weak self, documents, embed] in
        let outcome = await documents?.document(embed) ?? .failed
        guard let self, !Task.isCancelled else { return }
        switch outcome {
        case .page(let page):
          self.document = page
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
      let configuration = WKWebViewConfiguration()
      // The host gives a store of its own the web views' Tailscale rule.
      configuration.websiteDataStore = .nonPersistent()
      configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
      if !document.pageScript.isEmpty {
        configuration.userContentController.addUserScript(
          WKUserScript(
            source: document.pageScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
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
        web.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      ])
      webView = web
      web.loadHTMLString(document.html, baseURL: base)
    }

    private func dropWebView() {
      guard let web = webView else { return }
      webView = nil
      web.stopLoading()
      web.navigationDelegate = nil
      web.uiDelegate = nil
      web.removeFromSuperview()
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
#endif
