import ConduitProtocol
import CoreGraphics
import XCTest

@testable import ConduitScreens

/// The page's diagrams: asking the core for each once, and painting what
/// it answers.
@MainActor
final class DiagramScenesTests: XCTestCase {
  private var host: FakeHost!

  override func setUp() async throws { host = FakeHost() }

  private let dock = DiagramScenes.Key(code: "graph TD; Dock --> Ferry", dark: false)
  private let scene = DiagramSceneDto(
    width: 80, height: 40, ops: [DiagramOpDto(kind: .text, x: 0, y: 0, width: 80, height: 20, fill: 0xFF00_0000, text: "Dock")])

  /// A scene is asked for once per source and theme; asked again, it is
  /// the one kept.
  func testASceneIsAskedForOncePerSourceAndTheme() async {
    host.answer(Methods.DiagramsRender.self, scene)
    let scenes = DiagramScenes(client: host)
    let first = await scenes.scene(dock)
    let again = await scenes.scene(dock)
    XCTAssertEqual(first, .scene(scene))
    XCTAssertEqual(again, .scene(scene))
    XCTAssertEqual(scenes.known(dock), .scene(scene))
    let dark = DiagramScenes.Key(code: dock.code, dark: true)
    _ = await scenes.scene(dark)
    XCTAssertEqual(
      host.params(Methods.DiagramsRender.self),
      [DiagramQuery(code: dock.code, dark: false), DiagramQuery(code: dock.code, dark: true)])
  }

  /// Two asks while the first is out make one call.
  func testTwoAsksAtOnceMakeOneCall() async {
    host.answer(Methods.DiagramsRender.self, scene)
    host.hold(Methods.DiagramsRender.self)
    let scenes = DiagramScenes(client: host)
    let first = Task { await scenes.scene(dock) }
    let held = await host.untilHeld(Methods.DiagramsRender.self)
    XCTAssertTrue(held)
    let second = Task { await scenes.scene(dock) }
    // The second waits on the first; letting the first go answers both.
    host.release(Methods.DiagramsRender.self)
    host.unhold(Methods.DiagramsRender.self)
    let answers = [await first.value, await second.value]
    XCTAssertEqual(answers, [.scene(scene), .scene(scene)])
    XCTAssertEqual(host.count(Methods.DiagramsRender.self), 1)
  }

  /// A diagram the core refuses (its source, its size, its time) is
  /// remembered as refused and not asked again.
  func testARefusalIsKept() async {
    for code in [ErrorCode.invalidParams, .timeout] {
      host = FakeHost()
      host.fail(Methods.DiagramsRender.self, code)
      let scenes = DiagramScenes(client: host)
      let first = await scenes.scene(dock)
      let again = await scenes.scene(dock)
      XCTAssertEqual(first, .refused)
      XCTAssertEqual(again, .refused)
      XCTAssertEqual(host.count(Methods.DiagramsRender.self), 1)
    }
  }

  /// A diagram offers the standard page only once the core refused it: not
  /// while its part of the answer is still arriving (it was never asked),
  /// not while it waits, and not when it could not be asked.
  func testOnlyARefusedDiagramOffersTheStandardPage() {
    XCTAssertFalse(DiagramScenes.offersStandardPage(nil, settled: false))
    XCTAssertFalse(DiagramScenes.offersStandardPage(nil, settled: true))
    XCTAssertFalse(DiagramScenes.offersStandardPage(.unanswered, settled: true))
    XCTAssertFalse(DiagramScenes.offersStandardPage(.scene(scene), settled: true))
    XCTAssertTrue(DiagramScenes.offersStandardPage(.refused, settled: true))
  }

  /// A refusal is kept for the page, however many scenes come after it.
  func testARefusalOutlivesTheScenesKept() async {
    host.fail(Methods.DiagramsRender.self, .invalidParams)
    let scenes = DiagramScenes(client: host)
    let refused = await scenes.scene(dock)
    XCTAssertEqual(refused, .refused)
    host.answer(Methods.DiagramsRender.self, scene)
    for index in 0...DiagramScenes.kept {
      _ = await scenes.scene(DiagramScenes.Key(code: "graph TD; Pier\(index)", dark: false))
    }
    let calls = host.count(Methods.DiagramsRender.self)
    let again = await scenes.scene(dock)
    XCTAssertEqual(again, .refused)
    XCTAssertEqual(host.count(Methods.DiagramsRender.self), calls)
  }

  /// Not answered (no host, the host not offering it, the connection down):
  /// it is asked again when it shows again.
  func testAnUnansweredDiagramIsAskedAgain() async {
    let none = await DiagramScenes(client: nil).scene(dock)
    XCTAssertEqual(none, .unanswered)
    host.fail(Methods.DiagramsRender.self, .daemonUnavailable)
    let scenes = DiagramScenes(client: host)
    let first = await scenes.scene(dock)
    XCTAssertEqual(first, .unanswered)
    XCTAssertNil(scenes.known(dock))
    host.answer(Methods.DiagramsRender.self, scene)
    let second = await scenes.scene(dock)
    XCTAssertEqual(second, .scene(scene))
  }
}

final class DiagramPainterTests: XCTestCase {
  /// The core's path data is read as given; anything else makes no path.
  func testPathDataIsReadAsTheCoreWritesIt() throws {
    let path = try XCTUnwrap(DiagramPainter.svgPath("M 0 0 L 10 0 C 10 5 5 10 0 10 Q -5 5 0 0 Z"))
    XCTAssertEqual(path.boundingBoxOfPath.maxX, 10, accuracy: 0.01)
    for bad in ["", "M 0", "L 1 1", "M 0 0 A 1 1 0 0 1 2 2", "M 0 0 L x 1", "M 0 0 L inf 1", "Z"] {
      XCTAssertNil(DiagramPainter.svgPath(bad), bad)
    }
  }

  /// A diagram's picture is sized before it is made: at the screen's
  /// density when that is within the budget (4,096 pixels on a side, 4
  /// million in all), else at fewer pixels a point, down to one; past that
  /// it is not made.
  func testAPictureIsBoundedBeforeItIsMade() {
    XCTAssertEqual(
      DiagramPainter.raster(scene: CGSize(width: 600, height: 400), scale: 1, screen: 3),
      DiagramPainter.Raster(density: 3, pixels: CGSize(width: 1_800, height: 1_200)))
    // A twenty-step `graph LR` at the smallest scale: 1,959 points wide,
    // drawn at a little over two pixels a point.
    let chain = DiagramPainter.raster(scene: CGSize(width: 3_265, height: 66), scale: 0.6, screen: 3)
    XCTAssertEqual(chain?.density ?? 0, 2.09, accuracy: 0.001)
    XCTAssertEqual(chain?.pixels, CGSize(width: 4_095, height: 83))
    // A tall chain: the side bounds it (1.63 pixels a point).
    XCTAssertEqual(
      DiagramPainter.raster(scene: CGSize(width: 300, height: 2_500), scale: 1, screen: 3)?.pixels.height, 4_075)
    // Each side within, the whole not: the area bounds it.
    let square = DiagramPainter.raster(scene: CGSize(width: 1_300, height: 1_300), scale: 1, screen: 3)
    XCTAssertLessThanOrEqual((square?.pixels.width ?? .infinity) * (square?.pixels.height ?? .infinity), 4_000_000)
    // Past the budget even at one pixel a point.
    XCTAssertNil(DiagramPainter.raster(scene: CGSize(width: 8_000, height: 100), scale: 0.6, screen: 3))
    XCTAssertNil(DiagramPainter.raster(scene: CGSize(width: 2_100, height: 2_100), scale: 1, screen: 3))
    XCTAssertNil(DiagramPainter.raster(scene: CGSize(width: CGFloat.infinity, height: 10), scale: 1, screen: 3))
  }

  /// Picture or code is chosen for the width each time: a scene too large
  /// at a wide page draws again at a narrow one; one too large at every
  /// width offers the standard page.
  func testADiagramIsFittedToTheWidthItHas() {
    // A twenty-step `graph LR` on a 393 pt iPhone: drawn at 60%, scrolling.
    guard
      case .picture(let scale, let raster) = DiagramPainter.fit(
        scene: CGSize(width: 3_265, height: 66), width: 361, narrowest: 361, screen: 3)
    else { return XCTFail("the wide diagram is not drawn") }
    XCTAssertEqual(scale, 0.6)
    XCTAssertEqual(raster.pixels, CGSize(width: 4_095, height: 83))
    XCTAssertEqual(
      DiagramPainter.fit(scene: CGSize(width: 300, height: 200), width: 393, narrowest: 393, screen: 3),
      .picture(scale: 1, raster: DiagramPainter.Raster(density: 3, pixels: CGSize(width: 900, height: 600))))
    // At full size on a wide page, too many pixels even at one a point; at
    // 60% on the narrowest page, within.
    let large = CGSize(width: 3_000, height: 2_000)
    XCTAssertEqual(
      DiagramPainter.fit(scene: large, width: 3_000, narrowest: 393, screen: 3), .code(offersStandardPage: false))
    XCTAssertEqual(
      DiagramPainter.fit(scene: CGSize(width: 8_000, height: 100), width: 393, narrowest: 393, screen: 3),
      .code(offersStandardPage: true))
  }

  /// A label keeps the lines the core gave it: wrapped only between words,
  /// never inside one, and smaller rather than wrapped or clipped when the
  /// real font is wider than the core's measure. Widths here are ten points
  /// a character at size 10.
  func testALabelKeepsItsLinesAndShrinksToFit() {
    let width: (String) -> Double = { Double($0.count) * 10 }
    // One line in the core's box, a little too narrow for "Question".
    let question = DiagramPainter.label("Question", box: CGSize(width: 70, height: 12), size: 10, width: width)
    XCTAssertEqual(question.lines, ["Question"])
    XCTAssertEqual(question.size, 70.0 / 80.0 * 10, accuracy: 0.01)
    // Two words on one line stay on one line.
    let model = DiagramPainter.label("Fake model", box: CGSize(width: 90, height: 12), size: 10, width: width)
    XCTAssertEqual(model.lines, ["Fake model"])
    XCTAssertLessThan(model.size, 10)
    // Two lines in the box: wrapped between words, at full size.
    let two = DiagramPainter.label("Harbour ferry", box: CGSize(width: 80, height: 24), size: 10, width: width)
    XCTAssertEqual(two.lines, ["Harbour", "ferry"])
    XCTAssertEqual(two.size, 10)
    // A line break the core kept is kept.
    let broken = DiagramPainter.label("Tide\nTable", box: CGSize(width: 60, height: 24), size: 10, width: width)
    XCTAssertEqual(broken.lines, ["Tide", "Table"])
    // Never larger than given.
    let small = DiagramPainter.label("Dock", box: CGSize(width: 400, height: 12), size: 10, width: width)
    XCTAssertEqual(small.size, 10)
  }

  /// A scene's background, box, ellipse, line and text land where it says,
  /// in the colours it gives.
  func testASceneIsPaintedWhereItSays() throws {
    let scene = DiagramSceneDto(
      width: 100, height: 60, background: 0xFF10_2030,
      ops: [
        DiagramOpDto(kind: .rect, x: 10, y: 10, width: 30, height: 20, rx: 3, ry: 3, fill: 0xFFFF_0000),
        DiagramOpDto(kind: .ellipse, x: 60, y: 10, width: 30, height: 30, fill: 0xFF00_FF00),
        DiagramOpDto(kind: .path, path: "M 10 50 L 90 50", stroke: 0xFF00_00FF, strokeWidth: 4),
        DiagramOpDto(kind: .text, x: 60, y: 40, width: 40, height: 20, fill: 0xFFFF_FFFF, text: "Dock", fontSize: 14),
      ])
    let pixels = try paint(scene)
    XCTAssertEqual(pixels.at(2, 2), [0x10, 0x20, 0x30])
    XCTAssertEqual(pixels.at(25, 20), [0xFF, 0, 0])
    XCTAssertEqual(pixels.at(75, 25), [0, 0xFF, 0])
    XCTAssertEqual(pixels.at(50, 50), [0, 0, 0xFF])
    // Text: somewhere in its box, white.
    let white = (60..<100).contains { x in (40..<60).contains { y in pixels.at(x, y) == [0xFF, 0xFF, 0xFF] } }
    XCTAssertTrue(white)
  }

  private struct Pixels {
    let bytes: [UInt8]
    let width: Int
    func at(_ x: Int, _ y: Int) -> [UInt8] {
      let i = (y * width + x) * 4
      return Array(bytes[i..<i + 3])
    }
  }

  /// Painted y down, as the page's image renderer is.
  private func paint(_ scene: DiagramSceneDto) throws -> Pixels {
    let width = Int(scene.width)
    let height = Int(scene.height)
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    try bytes.withUnsafeMutableBytes { buffer in
      let context = try XCTUnwrap(
        CGContext(
          data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
          space: CGColorSpace(name: CGColorSpace.sRGB)!,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      context.translateBy(x: 0, y: CGFloat(height))
      context.scaleBy(x: 1, y: -1)
      context.setShouldAntialias(false)
      DiagramPainter.paint(scene, in: context)
    }
    return Pixels(bytes: bytes, width: width)
  }
}

/// A host whose calls end when their task is cancelled, as `HostConnection`
/// does (`RpcClient.call`): `FakeHost` waits on regardless.
@MainActor
private final class CancellingHost: ScreenHostClient {
  var state: HostConnectionState = .connected
  private(set) var calls = 0
  private var waiting: [CheckedContinuation<Void, Never>] = []
  var answer: Any?

  func call<M: ConduitMethod>(_ method: M.Type, _ params: M.Params) async throws -> M.Result {
    calls += 1
    await withTaskCancellationHandler {
      await withCheckedContinuation { waiting.append($0) }
    } onCancel: {
      Task { @MainActor in self.releaseAll() }
    }
    try Task.checkCancellation()
    return answer as! M.Result
  }

  /// Lets every call waiting go on.
  func releaseAll() {
    let all = waiting
    waiting = []
    all.forEach { $0.resume() }
  }

  var holding: Bool { !waiting.isEmpty }
  func watch(_ handler: @escaping (HostConnectionEvent) -> Void) -> AnyObject { NSObject() }
  func reconnect() {}
  func fetch(_ path: String, query: [String: String], limit: Int) async throws -> FetchedBytes {
    throw CancellationError()
  }
}

@MainActor
final class DiagramScenesSharingTests: XCTestCase {
  /// Two views wait on one diagram; the first leaves (its task is
  /// cancelled): the second still gets the scene, from the one call.
  func testAViewLeavingDropsOnlyItsOwnWait() async {
    let host = CancellingHost()
    host.answer = DiagramSceneDto(width: 80, height: 40)
    let scenes = DiagramScenes(client: host)
    let key = DiagramScenes.Key(code: "graph TD; Dock --> Ferry", dark: false)
    let first = Task { await scenes.scene(key) }
    let second = Task { await scenes.scene(key) }
    for _ in 0..<1_000 where !host.holding { await Task.yield() }
    XCTAssertTrue(host.holding)
    first.cancel()
    let left = await first.value
    XCTAssertEqual(left, .unanswered)
    host.releaseAll()
    let stayed = await second.value
    XCTAssertEqual(stayed, .scene(DiagramSceneDto(width: 80, height: 40)))
    XCTAssertEqual(host.calls, 1)
  }
}
