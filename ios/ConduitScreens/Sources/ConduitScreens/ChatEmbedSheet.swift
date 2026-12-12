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

  public init(client: ScreenHostClient?, current: @escaping () -> (chatId: String?, conversation: Int)) {
    self.client = client
    self.current = current
    accounts = AccountChanges(client)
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

    private enum State: Equatable {
      case loading
      case shown
      case failed(String)
    }

    private let embed: EmbedDto
    private let tool: Bool
    private let documents: EmbedDocuments?
    private let strings: ConduitStrings
    private var document: EmbedDocument?
    private var webView: WKWebView?
    /// The web page's own documents, whose failures the sheet says
    /// (`webEmbedShouldSurfaceLoadFailure`); its other loads' it does not.
    private var pageDocuments: [String] = []
    private var asking: Task<Void, Never>?
    /// Whether the device has a way out, once known: a web page cannot load
    /// without one, and its frame's failure is not reported to the app.
    private var path: NWPathMonitor?
    private var online: Bool?
    private var state = State.loading
    private let spinner = UIActivityIndicatorView(style: .large)
    private let failure = UIStackView()
    private let message = PageItemCell.label(.body, .secondaryLabel)
    private let address = UITextView()
    private let retry = UIButton(configuration: .gray())

    private init(embed: EmbedDto, tool: Bool, documents: EmbedDocuments?, strings: ConduitStrings) {
      self.embed = embed
      self.tool = tool
      self.documents = documents
      self.strings = strings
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
        failure.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
        failure.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
      ])
      if embed.kind == .url {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
          DispatchQueue.main.async { self?.online = path.status == .satisfied }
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
      address.isScrollEnabled = false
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

    private func show(_ next: State) {
      state = next
      spinner.isHidden = next != .loading
      if next == .loading { spinner.startAnimating() } else { spinner.stopAnimating() }
      webView?.isHidden = next != .shown
      failure.isHidden = true
      guard case .failed(let words) = next else { return }
      dropWebView()
      message.text = words
      failure.isHidden = false
      UIAccessibility.post(notification: .layoutChanged, argument: message)
    }

    private func retried() {
      if document == nil { ask() } else { load() }
    }

    /// The page, from the core.
    private func ask() {
      show(.loading)
      asking?.cancel()
      asking = Task { [weak self, documents, embed] in
        let outcome = await documents?.document(embed) ?? .failed
        guard let self, !Task.isCancelled else { return }
        switch outcome {
        case .page(let page):
          self.document = page
          self.load()
        case .failed: self.show(.failed(self.strings.embedLoadFailed))
        // Another chat or account: the sheet was for the one before.
        case .ignored: self.presentingViewController?.dismiss(animated: false)
        }
      }
    }

    /// A new web view, given the page at the core's address.
    private func load() {
      guard let document, let base = URL(string: document.baseUrl) else {
        show(.failed(strings.embedLoadFailed))
        return
      }
      // In the system's words, as a page's own failure is said.
      if embed.kind == .url, online == false {
        show(.failed(URLError(.notConnectedToInternet).localizedDescription))
        return
      }
      dropWebView()
      show(.loading)
      let configuration = WKWebViewConfiguration()
      configuration.websiteDataStore = .nonPersistent()
      configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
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
      pageDocuments = embed.kind == .url ? [EmbedAddress.full(embed.source ?? "")] : []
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

    private func failed(_ words: String) { show(.failed(words)) }

    // MARK: Navigation, by the core's rules

    func webView(
      _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
      decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
      guard webView === self.webView, let target = action.request.url?.absoluteString, !target.isEmpty else {
        return decisionHandler(.cancel)
      }
      let frame = action.targetFrame?.isMainFrame ?? true
      if !EmbedPolicy.hasUserActivation(hasGesture: nil, linkActivated: action.navigationType == .linkActivated) {
        guard EmbedPolicy.allowsAutomaticNavigation(target) else { return decisionHandler(.cancel) }
        remember(target, mainFrame: frame)
        return decisionHandler(.allow)
      }
      if EmbedPolicy.allowsInlineFragmentNavigation(target) { return decisionHandler(.allow) }
      guard EmbedPolicy.allowedExternalLink(target) != nil else { return decisionHandler(.cancel) }
      guard
        EmbedPolicy.opensExternally(targetUrl: target, currentUrl: webView.url?.absoluteString, userActivated: true)
      else {
        remember(target, mainFrame: frame)
        return decisionHandler(.allow)
      }
      openOutside(target)
      decisionHandler(.cancel)
    }

    private func remember(_ target: String, mainFrame: Bool) {
      if embed.kind == .url, !mainFrame { pageDocuments.append(target) }
    }

    func webView(
      _ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
      decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
      if webView === self.webView, let http = response.response as? HTTPURLResponse, http.statusCode >= 400,
        let url = http.url?.absoluteString,
        EmbedPolicy.surfacesLoadFailure(
          isForMainFrame: response.isForMainFrame, remoteEmbedUrls: pageDocuments, requestUrl: url)
      {
        decisionHandler(.cancel)
        failed(strings.embedLoadFailedWithStatus(status: http.statusCode))
        return
      }
      // Nothing the page links to is saved: what a web view cannot show is
      // not downloaded, as on Flutter's page.
      decisionHandler(response.canShowMIMEType ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
      guard webView === self.webView, state == .loading else { return }
      show(.shown)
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
      failed(error.localizedDescription.isEmpty ? strings.embedLoadFailed : error.localizedDescription)
    }

    /// WebKit ended the page's process (memory, or long in the background):
    /// it says so, and Retry makes the page again.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
      guard webView === self.webView else { return }
      failed(strings.embedLoadFailed)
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
