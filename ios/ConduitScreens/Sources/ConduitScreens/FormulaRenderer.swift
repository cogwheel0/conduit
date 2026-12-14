import Foundation
import ImageIO
import WebKit

/// Draws display formulas as pictures with the MathJax the app already
/// ships (Flutter's `flutter_tex` bundle), in one web view for the whole
/// chat page that is never put on screen.
///
/// - **Nothing but the bundle loads.** The page, MathJax and the one script
///   that calls it are served by a scheme handler of its own
///   (`conduit-math:`) that answers three fixed paths and refuses the rest.
///   A content rule list blocks every load but that scheme's (and the
///   `data:` picture the script draws), and the navigation policy allows
///   the first load of the page and refuses every navigation after it. The
///   page's content security policy allows scripts from the scheme only.
///   The store is not persistent.
/// - **A formula is data.** Its source is an argument to a fixed function
///   (`callAsyncJavaScript`'s `arguments`), never built into HTML or script
///   text, and what comes back is a PNG and its size, never markup.
/// - **One at a time, bounded.** Requests queue; the same one asked twice
///   waits for the first. A picture that would pass `maxPixels` on a side
///   is drawn at fewer pixels a point, at the size asked. A source past
///   `maxLength`, a picture past `maxPixels` even at `minScale`, or a
///   render past `limit` fails (the view is dropped at the limit). A failed
///   formula keeps its source and the way to the standard page.
/// - **Dropped** when the page leaves (`drop()`), under memory pressure, and
///   when its web process ends. Pictures are kept by source, size, scale and
///   colour (up to `keptBytes` of PNG), so a formula scrolled back to costs
///   nothing; memory pressure lets go of them too.
@MainActor
final class FormulaRenderer: NSObject {
  struct Key: Hashable, Sendable {
    var tex: String
    /// Points per em: the text size the formula is drawn at.
    var size: Double
    /// Pixels per point.
    var scale: Double
    /// CSS colour, made here from the text colour's components.
    var color: String
    /// A display formula, or maths inside a sentence (smaller limits and
    /// fractions, as TeX sets it in a line).
    var display = true

    /// Whether a picture made for `other` looks right where this key is
    /// asked for: the same ink, size and scale. One that does not (the look
    /// changed while it was on screen) is asked for again.
    func sameLook(as other: Key) -> Bool {
      color == other.color && size == other.size && scale == other.scale
    }
  }

  struct Picture: Equatable, Sendable {
    var png: Data
    /// In points.
    var width: Double
    var height: Double
    /// How far it rises above its baseline, in points: the rest is below.
    var ascent: Double = 0
    /// Pixels a point: the key's, or fewer for a formula too large to draw
    /// at the key's.
    var scale: Double = 1
  }

  enum Outcome: Equatable, Sendable {
    case picture(Picture)
    case failed
  }

  nonisolated static let scheme = "conduit-math"
  static let maxLength = 4_000
  static let maxPixels = 4_096
  /// The fewest pixels a point a formula is drawn at, when the key's would
  /// pass `maxPixels`: below this it blurs, and fails instead.
  static let minScale = 1.0
  static let keptBytes = 8 * 1024 * 1024

  /// Whether a formula shown as its source offers the standard page: only
  /// once it was drawn and failed, never while its part of the answer is
  /// still arriving (it was not asked for).
  nonisolated static func offersStandardPage(_ outcome: Outcome?, settled: Bool) -> Bool {
    settled && outcome == .failed
  }

  /// What a picture costs decoded, for the page's picture cache: its
  /// pixels, read from the PNG's header, at four bytes each.
  nonisolated static func decodedCost(png: Data) -> Int {
    guard let source = CGImageSourceCreateWithData(png as CFData, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int
    else { return png.count * 4 }
    return width * height * 4
  }

  /// Where the app keeps `flutter_tex`'s MathJax, if it does.
  nonisolated static var bundledScript: URL? {
    let url = Bundle.main.bundleURL
      .appendingPathComponent("Frameworks/App.framework/flutter_assets/packages/flutter_tex/core/mathjax_core.js")
    return FileManager.default.fileExists(atPath: url.path) ? url : nil
  }

  private let script: URL?
  private let limit: Duration
  /// Waits out `limit` (a test's own clock in a test).
  private let sleep: @Sendable (Duration) async -> Void
  private(set) var webView: WKWebView?
  private var ready: Task<WKWebView?, Never>?
  private var loaded: CheckedContinuation<Bool, Never>?
  private var pageLoaded = false
  private var pictures: [Key: Picture] = [:]
  /// Formulas MathJax could not draw, or that took too long: not asked
  /// again. A formula that waited while the view was dropped is not here.
  private var refused: Set<Key> = []
  private var order: [Key] = []
  private var bytes = 0
  private var waiting: [Key: [CheckedContinuation<Outcome, Never>]] = [:]
  private var queue: [Key] = []
  private var running = false
  /// The formula the web view is drawing: its waiters are told when it ends.
  private var current: Key?
  private nonisolated(unsafe) var pressure: DispatchSourceMemoryPressure?
  /// Renders done by the web view: what a cached request does not add to.
  private(set) var rendered = 0

  init(
    script: URL? = FormulaRenderer.bundledScript, limit: Duration = .seconds(3),
    sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
  ) {
    self.script = script
    self.limit = limit
    self.sleep = sleep
    super.init()
    let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    source.setEventHandler { [weak self] in
      MainActor.assumeIsolated { self?.relieve() }
    }
    source.resume()
    pressure = source
  }

  deinit { pressure?.cancel() }

  /// Memory is short: pictures and refusals go, and the view with them.
  func relieve() {
    pictures = [:]
    refused = []
    order = []
    bytes = 0
    drop()
  }

  /// The picture to show once `render(key)` answered `outcome`.
  func shown(after outcome: Outcome, for key: Key) -> Picture? {
    // Its own picture, not the cache's: memory may have run short since.
    if case .picture(let picture) = outcome { return picture }
    return nil
  }

  /// What is already known of `key`: its picture, or that it fails.
  func known(_ key: Key) -> Outcome? {
    if let picture = pictures[key] { return .picture(picture) }
    return refused.contains(key) ? .failed : nil
  }

  func render(_ key: Key) async -> Outcome {
    if let known = known(key) { return known }
    guard script != nil, !key.tex.isEmpty, key.tex.count <= Self.maxLength else { return .failed }
    return await withCheckedContinuation { continuation in
      if waiting[key] != nil {
        waiting[key]?.append(continuation)
        return
      }
      waiting[key] = [continuation]
      queue.append(key)
      next()
    }
  }

  /// The web view goes, and its process with it; what waits fails, and is
  /// asked again when it shows again.
  func drop() {
    ready?.cancel()
    ready = nil
    loaded?.resume(returning: false)
    loaded = nil
    webView?.stopLoading()
    webView?.navigationDelegate = nil
    webView = nil
    pageLoaded = false
    // What waits is told it failed; it is not remembered as refused, so it
    // is asked again when it shows again.
    let left = waiting.filter { key, _ in !(running && key == current) }
    for key in left.keys { waiting[key] = nil }
    queue = []
    for continuations in left.values { continuations.forEach { $0.resume(returning: .failed) } }
  }

  private func next() {
    guard !running, !queue.isEmpty else { return }
    running = true
    let key = queue.removeFirst()
    current = key
    Task { [weak self] in
      guard let self else { return }
      let drawn = await self.draw(key)
      self.running = false
      let outcome: Outcome
      switch drawn {
      case .picture(let picture):
        self.keep(picture, for: key)
        outcome = .picture(picture)
      case .refused:
        if self.refused.count > 512 { self.refused = [] }
        self.refused.insert(key)
        outcome = .failed
      case .lost:
        outcome = .failed
      }
      for continuation in self.waiting.removeValue(forKey: key) ?? [] { continuation.resume(returning: outcome) }
      self.next()
    }
  }

  private func keep(_ picture: Picture, for key: Key) {
    pictures[key] = picture
    order.append(key)
    bytes += picture.png.count
    while bytes > Self.keptBytes, let oldest = order.first {
      order.removeFirst()
      bytes -= pictures.removeValue(forKey: oldest)?.png.count ?? 0
    }
  }

  private enum Drawn {
    case picture(Picture)
    /// MathJax could not draw it, or it took too long: it is not asked again.
    case refused
    /// The view went (dropped, its process ended, it would not load).
    case lost
  }

  /// Tells the page to settle the call still out. Not awaited: a page whose
  /// thread is blocked never answers, and nothing may wait on it.
  private static func abort(_ webView: WKWebView) {
    webView.evaluateJavaScript("window.conduitAbort(); 1", completionHandler: nil)
  }

  private func draw(_ key: Key) async -> Drawn {
    guard let webView = await view() else { return .lost }
    let pxPerEm = key.size * key.scale
    // The call and the deadline race; whichever ends first settles it.
    // Cancelling does not stop WebKit's call, so the deadline must end the
    // wait itself, and an answer after it is dropped with the view.
    let settled = Settled()
    let outcome: Result<Any?, Error>? = await withCheckedContinuation { continuation in
      // The completion form: nothing waits on WebKit holding the view, so
      // once it is dropped nothing keeps it, or its process, alive, even
      // when the page's thread never comes back to answer.
      webView.callAsyncJavaScript(
        "return await Promise.race([conduitRender(tex, display, pxPerEm, minPxPerEm, maxPixels, color), window.conduitAborted]);",
        arguments: [
          "tex": key.tex, "display": key.display, "pxPerEm": pxPerEm, "minPxPerEm": key.size * Self.minScale,
          "maxPixels": Double(Self.maxPixels), "color": key.color,
        ],
        in: nil, in: .page
      ) { result in
        MainActor.assumeIsolated {
          if settled.settle() { continuation.resume(returning: result.map { $0 as Any? }) }
        }
      }
      Task { @MainActor [limit, sleep] in
        await sleep(limit)
        if settled.settle() { continuation.resume(returning: nil) }
      }
    }
    guard let outcome else {
      // Past the limit: the formula is refused at once, whether or not the
      // page ever answers, and the view is dropped. The page is told to
      // settle the call; one whose thread is blocked never hears it, and
      // goes with the view.
      // A view already dropped (memory short) failed nothing: the formula
      // is asked again, not refused.
      guard self.webView === webView else {
        Self.abort(webView)
        return .lost
      }
      drop()
      Self.abort(webView)
      return .refused
    }
    let reply: Any?
    switch outcome {
    case .success(let value): reply = value
    case .failure:
      // The page throwing is not the formula's fault (a TeX error answers
      // null): it is tried again when it shows again.
      return .lost
    }
    guard self.webView === webView else { return .lost }
    rendered += 1
    guard let reply = reply as? [String: Any], let png = reply["png"] as? String,
      let comma = png.firstIndex(of: ","), png.hasPrefix("data:image/png;base64"),
      let data = Data(base64Encoded: String(png[png.index(after: comma)...])),
      let width = reply["width"] as? Double, let height = reply["height"] as? Double
    else { return .refused }
    let ascent = reply["ascent"] as? Double ?? height
    let scale = (reply["pxPerEm"] as? Double).map { $0 / key.size } ?? key.scale
    guard scale.isFinite, scale > 0 else { return .refused }
    return .picture(
      Picture(png: data, width: width / scale, height: height / scale, ascent: ascent / scale, scale: scale))
  }

  // MARK: The web view

  private func view() async -> WKWebView? {
    if let ready { return await ready.value }
    let task = Task { @MainActor [weak self] () -> WKWebView? in
      guard let self, let script = self.script else { return nil }
      return await self.build(script)
    }
    ready = task
    let view = await task.value
    if view == nil, ready == task { ready = nil }
    return view
  }

  private func build(_ script: URL) async -> WKWebView? {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.setURLSchemeHandler(BundleSchemeHandler(script: script), forURLScheme: Self.scheme)
    configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
    configuration.suppressesIncrementalRendering = true
    guard
      let rules = try? await WKContentRuleListStore.default().compileContentRuleList(
        forIdentifier: "conduit-math-only", encodedContentRuleList: Self.rules),
      !Task.isCancelled
    else { return nil }
    configuration.userContentController.add(rules)
    // Never added to a window: nothing of it is seen, touched or read by
    // VoiceOver.
    let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: configuration)
    view.navigationDelegate = self
    webView = view
    let ok = await withCheckedContinuation { continuation in
      loaded = continuation
      view.load(URLRequest(url: Self.page))
    }
    guard ok, webView === view else { return nil }
    return view
  }

  nonisolated static let page = URL(string: "\(scheme)://local/page.html")!

  /// Every load blocked but the scheme's own and the `data:` picture the
  /// script draws.
  static let rules = """
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^\(scheme):"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^data:image/svg\\\\+xml"},"action":{"type":"ignore-previous-rules"}}]
    """
}

extension FormulaRenderer: WKNavigationDelegate {
  func webView(
    _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
    decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
  ) {
    let first = !pageLoaded && navigationAction.request.url == Self.page && navigationAction.targetFrame?.isMainFrame == true
    decisionHandler(first ? .allow : .cancel)
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    guard webView === self.webView, !pageLoaded else { return }
    pageLoaded = true
    loaded?.resume(returning: true)
    loaded = nil
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    guard webView === self.webView else { return }
    drop()
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
    guard webView === self.webView else { return }
    drop()
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    guard webView === self.webView else { return }
    drop()
  }
}

/// Which of a call and its deadline ended first.
@MainActor
private final class Settled {
  private var done = false
  /// True the first time only.
  func settle() -> Bool {
    guard !done else { return false }
    done = true
    return true
  }
}

/// Answers `conduit-math://local/` with the page, MathJax and the script
/// that calls it, and nothing else.
private final class BundleSchemeHandler: NSObject, WKURLSchemeHandler {
  let script: URL
  init(script: URL) { self.script = script }

  func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
    let body: Data?
    let type: String
    switch task.request.url?.absoluteString {
    case FormulaRenderer.page.absoluteString:
      body = Data(FormulaPage.html.utf8)
      type = "text/html"
    case "\(FormulaRenderer.scheme)://local/mathjax.js":
      body = try? Data(contentsOf: script)
      type = "text/javascript"
    case "\(FormulaRenderer.scheme)://local/render.js":
      body = Data(FormulaPage.render.utf8)
      type = "text/javascript"
    default:
      body = nil
      type = ""
    }
    guard let body, let url = task.request.url else {
      task.didFailWithError(URLError(.fileDoesNotExist))
      return
    }
    task.didReceive(
      URLResponse(url: url, mimeType: type, expectedContentLength: body.count, textEncodingName: "utf-8"))
    task.didReceive(body)
    task.didFinish()
  }

  func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}

/// The renderer's page and its one function.
enum FormulaPage {
  static let html = """
    <!DOCTYPE html>
    <html><head><meta charset="utf-8">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; \
    script-src \(FormulaRenderer.scheme):; img-src data:; style-src 'unsafe-inline'">
    <script src="\(FormulaRenderer.scheme)://local/mathjax.js"></script>
    <script src="\(FormulaRenderer.scheme)://local/render.js"></script>
    </head><body></body></html>
    """

  /// `tex` arrives as a string argument. MathJax's lite DOM turns it into
  /// SVG text, which is parsed as SVG (never as HTML), sized from its view
  /// box (in thousandths of an em), coloured, and drawn onto a canvas whose
  /// PNG is what goes back.
  static let render = """
    "use strict";
    // MathJax breaks maths inside a sentence at its relations into several
    // pictures, for the browser to wrap: one picture is wanted here.
    (function () {
      const output = window.MathJax && window.MathJax.flutterTeXLiteDOM && window.MathJax.flutterTeXLiteDOM.outputJax;
      if (output && output.options && output.options.linebreaks) output.options.linebreaks.inline = false;
    })();
    // What every call races against: settled when Swift gives a formula up
    // at its deadline, so a call that would never end does end.
    (function () {
      let abort;
      window.conduitAborted = new Promise((settle) => { abort = settle; });
      window.conduitAbort = function () { abort(null); };
    })();
    window.conduitRender = async function (tex, display, pxPerEm, minPxPerEm, maxPixels, color) {
      if (typeof tex !== "string") return null;
      const text = window.MathJax.flutterTeXLiteDOM.math2SVG(tex, "teX", { display: display === true });
      if (!text || text.indexOf('data-mml-node="merror"') >= 0) return null;
      const svg = new DOMParser().parseFromString(text, "image/svg+xml").documentElement;
      if (!svg || svg.nodeName !== "svg") return null;
      const box = (svg.getAttribute("viewBox") || "").trim().split(/\\s+/).map(Number);
      if (box.length !== 4 || box.some((n) => !Number.isFinite(n))) return null;
      const ems = box[2] / 1000, emsHigh = box[3] / 1000;
      if (!(ems > 0 && emsHigh > 0)) return null;
      // At the size asked, with fewer pixels an em (down to minPxPerEm) when
      // the screen's would pass maxPixels on a side; in hundredths, down,
      // so its pixels never round up past it.
      const perEm = Math.floor(Math.min(pxPerEm, maxPixels / ems, maxPixels / emsHigh) * 100) / 100;
      if (!(perEm >= minPxPerEm)) return null;
      const width = ems * perEm, height = emsHigh * perEm;
      svg.setAttribute("width", String(width));
      svg.setAttribute("height", String(height));
      svg.setAttribute("color", color);
      svg.removeAttribute("style");
      const image = new Image();
      image.src = "data:image/svg+xml;charset=utf-8," + encodeURIComponent(new XMLSerializer().serializeToString(svg));
      await image.decode();
      const canvas = document.createElement("canvas");
      canvas.width = Math.ceil(width);
      canvas.height = Math.ceil(height);
      canvas.getContext("2d").drawImage(image, 0, 0, canvas.width, canvas.height);
      // The baseline is the view box's y = 0: what is above it rises.
      const ascent = Math.max(0, Math.min(canvas.height, -box[1] / 1000 * perEm));
      return { png: canvas.toDataURL("image/png"), width: canvas.width, height: canvas.height, ascent: ascent, pxPerEm: perEm };
    };
    """
}
