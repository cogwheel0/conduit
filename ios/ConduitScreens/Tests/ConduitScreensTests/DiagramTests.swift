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
