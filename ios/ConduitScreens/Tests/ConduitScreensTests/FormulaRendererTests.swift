import ImageIO
import Network
import WebKit
import XCTest

@testable import ConduitScreens

/// The formula renderer on the Mac's WebKit, over the MathJax the app
/// ships (`flutter_tex`'s, from the pub cache the app builds from): skipped
/// where that file is not.
@MainActor
final class FormulaRendererTests: XCTestCase {
  private static var mathJax: URL? {
    let cache = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".pub-cache/hosted/pub.dev/flutter_tex-5.3.0/lib/core/mathjax_core.js")
    return FileManager.default.fileExists(atPath: cache.path) ? cache : nil
  }

  private func renderer() throws -> FormulaRenderer {
    guard let script = Self.mathJax else { throw XCTSkip("flutter_tex's MathJax is not in the pub cache") }
    return FormulaRenderer(script: script)
  }

  private func key(_ tex: String) -> FormulaRenderer.Key {
    FormulaRenderer.Key(tex: tex, size: 18, scale: 2, color: "rgba(10,20,30,1)")
  }

  private static let pngSignature = Data([0x89, 0x50, 0x4E, 0x47])

  /// A formula comes back as a PNG and its size in points; asked again, it
  /// is not drawn again.
  func testAFormulaIsAPictureAndIsKept() async throws {
    let renderer = try renderer()
    defer { renderer.drop() }
    guard case .picture(let picture) = await renderer.render(key("\\frac{a}{b} + \\sqrt{x^2}")) else {
      return XCTFail("no picture")
    }
    XCTAssertEqual(picture.png.prefix(4), Self.pngSignature)
    XCTAssertGreaterThan(picture.width, 10)
    XCTAssertGreaterThan(picture.height, 10)
    let again = await renderer.render(key("\\frac{a}{b} + \\sqrt{x^2}"))
    XCTAssertEqual(again, .picture(picture))
    XCTAssertEqual(renderer.rendered, 1)
    XCTAssertEqual(renderer.known(key("\\frac{a}{b} + \\sqrt{x^2}")), .picture(picture))
  }

  /// Maths inside a sentence is drawn smaller than the same formula on its
  /// own, and says where its baseline is: part above, part below.
  func testInlineMathKnowsItsBaseline() async throws {
    let renderer = try renderer()
    defer { renderer.drop() }
    var inline = key("\\frac{a}{b}")
    inline.display = false
    guard case .picture(let line) = await renderer.render(inline),
      case .picture(let alone) = await renderer.render(key("\\frac{a}{b}"))
    else { return XCTFail("no pictures") }
    XCTAssertLessThan(line.height, alone.height)
    XCTAssertGreaterThan(line.ascent, 0)
    XCTAssertLessThan(line.ascent, line.height)
  }

  /// Maths inside a sentence with a relation in it (`=`, where MathJax
  /// would break a line) is one picture, as each formula of this answer is.
  func testEveryInlineFormulaOfAnAnswerIsAPicture() async throws {
    let renderer = try renderer()
    defer { renderer.drop() }
    for tex in ["v = \\sqrt{GM/r}", "r", "T", "2\\sqrt{2}", "a + b = c"] {
      var inline = key(tex)
      inline.display = false
      let outcome = await renderer.render(inline)
      guard case .picture(let picture) = outcome else { return XCTFail("\(tex): \(outcome)") }
      XCTAssertGreaterThan(picture.width, 0, tex)
    }
  }

  /// A picture drawn in one look is not the one to show in another: dark
  /// ink on a dark page, or the text size before a change.
  func testAPictureIsForTheLookItWasDrawnIn() {
    let light = key("x^2")
    XCTAssertTrue(light.sameLook(as: key("y")))
    var dark = light
    dark.color = "rgba(255,255,255,1)"
    XCTAssertFalse(dark.sameLook(as: light))
    var larger = light
    larger.size = 28
    XCTAssertFalse(larger.sameLook(as: light))
    var sharper = light
    sharper.scale = 3
    XCTAssertFalse(sharper.sameLook(as: light))
  }

  /// A formula that never settles is given up at the deadline: the view
  /// goes, a late answer from it is ignored, and the next formula draws.
  func testAFormulaThatNeverSettlesDoesNotHoldTheNext() async throws {
    guard let script = Self.mathJax else { throw XCTSkip("flutter_tex's MathJax is not in the pub cache") }
    let deadline = Deadline()
    let renderer = FormulaRenderer(script: script, limit: .seconds(3)) { _ in await deadline.wait() }
    defer { renderer.drop() }
    _ = await renderer.render(key("a"))
    weak var timedOut: WKWebView?
    do {
      let view = try XCTUnwrap(renderer.webView)
      timedOut = view
      _ = try await view.evaluateJavaScript("window.conduitRender = () => new Promise(() => {}); 1")
    }
    var hung: FormulaRenderer.Outcome?
    Task { hung = await renderer.render(key("b")) }
    for _ in 0..<1_000 where deadline.waiting < 2 { await Task.yield() }
    XCTAssertEqual(deadline.waiting, 2)
    deadline.pass()
    for _ in 0..<1_000 where hung == nil { await Task.yield() }
    guard hung != nil else { return XCTFail("the formula past its deadline was never given up") }
    XCTAssertEqual(hung, .failed)
    XCTAssertNil(renderer.webView)
    guard case .picture = await renderer.render(key("c")) else { return XCTFail("the next formula did not draw") }
    // The timed-out view goes too: nothing of it, nor its process, is kept.
    for _ in 0..<1_000 where timedOut != nil { await Task.yield() }
    XCTAssertNil(timedOut, "the view past its deadline is still alive")
  }

  /// A formula that blocks the page's thread (a loop that never ends, not
  /// a promise that never settles) is given up at the deadline all the
  /// same: the page cannot answer, so nothing waits on it. The next formula
  /// draws in a new view, and the blocked view is freed.
  func testAFormulaThatBlocksThePageIsGivenUp() async throws {
    guard let script = Self.mathJax else { throw XCTSkip("flutter_tex's MathJax is not in the pub cache") }
    let deadline = Deadline()
    let renderer = FormulaRenderer(script: script, limit: .seconds(3)) { _ in await deadline.wait() }
    defer { renderer.drop() }
    _ = await renderer.render(key("a"))
    weak var blocked: WKWebView?
    do {
      let view = try XCTUnwrap(renderer.webView)
      blocked = view
      _ = try await view.evaluateJavaScript("window.conduitRender = () => { while (true) {} }; 1")
    }
    var hung: FormulaRenderer.Outcome?
    Task { hung = await renderer.render(key("b")) }
    for _ in 0..<1_000 where deadline.waiting < 2 { await Task.yield() }
    XCTAssertEqual(deadline.waiting, 2)
    deadline.pass()
    for _ in 0..<1_000 where hung == nil { await Task.yield() }
    guard hung != nil else { return XCTFail("the formula blocking the page was never given up") }
    XCTAssertEqual(hung, .failed)
    XCTAssertNil(renderer.webView)
    var next: FormulaRenderer.Outcome?
    Task { next = await renderer.render(key("c")) }
    for _ in 0..<20_000 where next == nil { await Task.yield() }
    guard case .picture? = next else { return XCTFail("the next formula did not draw: \(String(describing: next))") }
    for _ in 0..<1_000 where blocked != nil { await Task.yield() }
    XCTAssertNil(blocked, "the blocked view is still alive")
  }

  /// A view dropped while its formula draws (memory short) leaves that
  /// formula unanswered, not refused: the deadline coming after does not
  /// mark it, and it draws when asked again.
  func testAFormulaWhoseViewWasDroppedIsAskedAgain() async throws {
    guard let script = Self.mathJax else { throw XCTSkip("flutter_tex's MathJax is not in the pub cache") }
    let deadline = Deadline()
    let renderer = FormulaRenderer(script: script, limit: .seconds(3)) { _ in await deadline.wait() }
    defer { renderer.drop() }
    _ = await renderer.render(key("a"))
    let view = try XCTUnwrap(renderer.webView)
    _ = try await view.evaluateJavaScript("window.conduitRender = () => new Promise(() => {}); 1")
    var hung: FormulaRenderer.Outcome?
    Task { hung = await renderer.render(key("b")) }
    for _ in 0..<1_000 where deadline.waiting < 2 { await Task.yield() }
    XCTAssertEqual(deadline.waiting, 2)
    renderer.relieve()
    deadline.pass()
    for _ in 0..<1_000 where hung == nil { await Task.yield() }
    XCTAssertEqual(hung, .failed)
    XCTAssertNil(renderer.known(key("b")))
    guard case .picture = await renderer.render(key("b")) else { return XCTFail("it was not drawn when asked again") }
  }

  /// The picture `render` answered is the one shown, even when memory ran
  /// short between its answer and the view reading it.
  func testThePictureShownIsTheOneDrawn() async throws {
    let renderer = try renderer()
    defer { renderer.drop() }
    let outcome = await renderer.render(key("x^2"))
    guard case .picture(let drawn) = outcome else { return XCTFail("no picture") }
    renderer.relieve()
    XCTAssertEqual(renderer.shown(after: outcome, for: key("x^2")), drawn)
  }

  /// A picture is charged at its decoded size: a sparse formula compresses
  /// to little and decodes to a lot.
  func testAPictureIsChargedItsDecodedSize() throws {
    let context = try XCTUnwrap(
      CGContext(
        data: nil, width: 2_000, height: 1_000, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let image = try XCTUnwrap(context.makeImage())
    let png = NSMutableData()
    let destination = try XCTUnwrap(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    XCTAssertLessThan(png.length, 100_000)
    XCTAssertEqual(FormulaRenderer.decodedCost(png: png as Data), 2_000 * 1_000 * 4)
  }

  /// Only a formula that was drawn and failed offers the standard page.
  func testOnlyAFailedFormulaOffersTheStandardPage() {
    XCTAssertFalse(FormulaRenderer.offersStandardPage(nil, settled: false))
    XCTAssertFalse(FormulaRenderer.offersStandardPage(nil, settled: true))
    XCTAssertTrue(FormulaRenderer.offersStandardPage(.failed, settled: true))
  }

  /// TeX that MathJax cannot read fails, and is not drawn again.
  func testTeXItCannotReadFails() async throws {
    let renderer = try renderer()
    defer { renderer.drop() }
    let first = await renderer.render(key("\\frac{a}{"))
    XCTAssertEqual(first, .failed)
    let again = await renderer.render(key("\\frac{a}{"))
    XCTAssertEqual(again, .failed)
    XCTAssertEqual(renderer.rendered, 1)
  }

  /// At the largest text size (58 points an em on a 3× screen) a wide
  /// formula that draws at the default size is drawn at fewer pixels a
  /// point, within 4,096 on a side, at the size asked; one too wide even
  /// at one pixel a point fails.
  func testAWideFormulaAtTheLargestTextSizeIsDrawnAtFewerPixels() async throws {
    let renderer = try renderer()
    defer { renderer.drop() }
    let terms = (1...18).map { "a_{\($0)} x^{\($0)}" }.joined(separator: " + ")
    let large = FormulaRenderer.Key(tex: "P(x) = \(terms)", size: 58.3, scale: 3, color: "rgba(10,20,30,1)")
    guard case .picture(let picture) = await renderer.render(large) else {
      return XCTFail("the wide formula is not drawn at the largest text size")
    }
    XCTAssertLessThan(picture.scale, 3)
    XCTAssertGreaterThanOrEqual(picture.scale, 1)
    XCTAssertLessThanOrEqual(picture.width * picture.scale, 4_096)
    var normal = large
    normal.size = 18.7
    guard case .picture(let small) = await renderer.render(normal) else { return XCTFail("not drawn at default") }
    XCTAssertEqual(picture.width / small.width, 58.3 / 18.7, accuracy: 0.05)
    let longest = (1...200).map { "a_{\($0)} x^{\($0)}" }.joined(separator: " + ")
    let tooWide = FormulaRenderer.Key(tex: longest, size: 58.3, scale: 3, color: "rgba(10,20,30,1)")
    let outcome = await renderer.render(tooWide)
    XCTAssertEqual(outcome, .failed)
  }

  /// A source that would be markup or script, were it built into the page,
  /// is only ever a formula's text: nothing in it runs.
  func testASourceIsDataNotScript() async throws {
    let renderer = try renderer()
    defer { renderer.drop() }
    for tex in [
      "\" + (window.ran = 1) + \"",
      "\"); window.ran = 1; (\"",
      "`; window.ran = 1; `",
      "</script><script>window.ran = 1</script>",
      "<img src=x onerror=\"window.ran = 1\">",
      "\\text{<svg onload=\"window.ran=1\">}",
    ] {
      _ = await renderer.render(key(tex))
    }
    let view = try XCTUnwrap(renderer.webView)
    let ran = try await view.evaluateJavaScript("typeof window.ran")
    XCTAssertEqual(ran as? String, "undefined")
  }

  /// The web view is never in a window, and nothing reaches the network:
  /// a fetch or picture from a listener on this Mac never arrives, nor does
  /// a fetch of another path of the bundle's scheme, and a navigation away
  /// is refused.
  func testNoNetworkAndNoWindow() async throws {
    let renderer = try renderer()
    defer { renderer.drop() }
    _ = await renderer.render(key("x"))
    let view = try XCTUnwrap(renderer.webView)
    XCTAssertNil(view.window)
    XCTAssertNil(view.superview)

    let listener = try NWListener(using: .tcp, on: .any)
    let arrived = Arrivals()
    listener.newConnectionHandler = { connection in
      arrived.add()
      connection.cancel()
    }
    let started = AsyncStream<UInt16> { continuation in
      listener.stateUpdateHandler = { state in
        if case .ready = state, let port = listener.port?.rawValue { continuation.yield(port) }
      }
    }
    listener.start(queue: .main)
    defer { listener.cancel() }
    var ports = started.makeAsyncIterator()
    let next = await ports.next()
    let port = try XCTUnwrap(next)

    let outcomes = try await view.callAsyncJavaScript(
      """
      const tries = [
        fetch(local).then(() => "loaded", () => "refused"),
        new Promise((done) => { const image = new Image(); image.onload = () => done("loaded");
          image.onerror = () => done("refused"); image.src = local + "/picture.png"; }),
        fetch("\(FormulaRenderer.scheme)://local/secret").then(() => "loaded", () => "refused"),
        // What the page did load: the one function, and nothing else.
        Promise.resolve(typeof window.conduitRender),
      ];
      return await Promise.all(tries);
      """, arguments: ["local": "http://127.0.0.1:\(port)"], in: nil, contentWorld: .page)
    XCTAssertEqual(outcomes as? [String], ["refused", "refused", "refused", "function"])
    XCTAssertEqual(arrived.count, 0)

    _ = try await view.evaluateJavaScript("location.href = 'http://127.0.0.1:\(port)/'; 1")
    let still = try await view.evaluateJavaScript("location.href")
    XCTAssertEqual(still as? String, FormulaRenderer.page.absoluteString)
    XCTAssertEqual(arrived.count, 0)
  }

  /// Dropped (the page left): the web view goes, and the next formula
  /// makes a new one; pictures made before are still there.
  func testDroppedAndBuiltAgain() async throws {
    let renderer = try renderer()
    defer { renderer.drop() }
    _ = await renderer.render(key("a"))
    let first = try XCTUnwrap(renderer.webView)
    renderer.drop()
    XCTAssertNil(renderer.webView)
    XCTAssertNotNil(renderer.known(key("a")))
    _ = await renderer.render(key("b"))
    XCTAssertNotNil(renderer.webView)
    XCTAssertFalse(renderer.webView === first)
  }

  /// Too long a source is refused without the web view.
  func testTooLongASourceIsRefusedUnasked() async {
    let renderer = FormulaRenderer(script: URL(fileURLWithPath: "/nonexistent"))
    let outcome = await renderer.render(key(String(repeating: "x", count: FormulaRenderer.maxLength + 1)))
    XCTAssertEqual(outcome, .failed)
    XCTAssertNil(renderer.webView)
  }

  /// Forty formulas, as a long maths chat holds: how long they take and
  /// what the pictures weigh. Measured only when asked
  /// (`CONDUIT_FORMULA_BENCH=1`), since it measures this machine.
  func testFortyFormulasCost() async throws {
    guard ProcessInfo.processInfo.environment["CONDUIT_FORMULA_BENCH"] == "1" else {
      throw XCTSkip("set CONDUIT_FORMULA_BENCH=1 to measure")
    }
    let renderer = try renderer()
    defer { renderer.drop() }
    let clock = ContinuousClock()
    let start = clock.now
    _ = await renderer.render(key("x"))
    let ready = clock.now - start
    var bytes = 0
    let formulas = (0..<40).map { "\\sum_{k=0}^{\($0 + 2)} \\binom{n}{k} x^k = \\int_0^{\($0)} e^{-t^2}\\,dt" }
    let drawStart = clock.now
    for tex in formulas {
      if case .picture(let picture) = await renderer.render(key(tex)) { bytes += picture.png.count }
    }
    let drawn = clock.now - drawStart
    let againStart = clock.now
    for tex in formulas { _ = await renderer.render(key(tex)) }
    let again = clock.now - againStart
    print("FORMULA-BENCH ready=\(ready) forty=\(drawn) again=\(again) png=\(bytes) bytes rendered=\(renderer.rendered)")
  }
}

/// Connections a listener took, from its queue.
private final class Arrivals: @unchecked Sendable {
  private let lock = NSLock()
  private var taken = 0
  var count: Int { lock.withLock { taken } }
  func add() { lock.withLock { taken += 1 } }
}

/// A deadline the test passes when it chooses: no test waits on real time.
@MainActor
private final class Deadline {
  private var waiters: [CheckedContinuation<Void, Never>] = []
  var waiting: Int { waiters.count }
  func wait() async { await withCheckedContinuation { waiters.append($0) } }
  func pass() {
    let all = waiters
    waiters = []
    all.forEach { $0.resume() }
  }
}
