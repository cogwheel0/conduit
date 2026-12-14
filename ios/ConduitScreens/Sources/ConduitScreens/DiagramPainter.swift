import ConduitProtocol
import CoreGraphics
import CoreText
import Foundation

/// Paints a scene the core laid out (`DiagramSceneDto`) into a context, in
/// the scene's own points, y down: what it is told and nothing more. Text
/// is wrapped to its box's width and centred in its box's height, in the
/// system font at the size and weight given.
enum DiagramPainter {
  static func paint(_ scene: DiagramSceneDto, in context: CGContext) {
    if let background = scene.background {
      context.setFillColor(color(background))
      context.fill(CGRect(x: 0, y: 0, width: scene.width, height: scene.height))
    }
    for op in scene.ops {
      context.saveGState()
      switch op.kind {
      case .rect, .ellipse, .path:
        guard let path = path(op) else { break }
        shape(path, op, in: context)
      case .text:
        text(op, in: context)
      case .unknown:
        // From a newer core: not drawn.
        break
      }
      context.restoreGState()
    }
  }

  /// The most a diagram's picture may be: 4,096 pixels on a side (the
  /// texture size every iPhone this runs on draws), and 4 million pixels
  /// in all, 16 MB at four bytes a pixel, which leaves the 24 MB picture
  /// cache room for others.
  static let maxSide: CGFloat = 4_096
  static let maxPixels: CGFloat = 4_000_000

  /// A picture's pixels a point and its size in pixels.
  struct Raster: Equatable {
    var density: CGFloat
    var pixels: CGSize
  }

  /// The fewest pixels a point a diagram is drawn at: below this its words
  /// blur.
  static let minDensity: CGFloat = 1

  /// The picture for `scene` points drawn at `scale` on a screen of
  /// `screen` pixels a point: at the screen's density, or fewer pixels a
  /// point (down to `minDensity`) so that it stays within `maxSide` and
  /// `maxPixels`. Nil past that: the diagram then shows as its code.
  /// Decided before anything is allocated.
  static func raster(scene: CGSize, scale: CGFloat, screen: CGFloat) -> Raster? {
    let width = scene.width * scale
    let height = scene.height * scale
    guard width.isFinite, height.isFinite, width > 0, height > 0, screen > 0 else { return nil }
    let most = min(screen, maxSide / width, maxSide / height, (maxPixels / (width * height)).squareRoot())
    // In hundredths, down: the pixels it makes never round up past the cap.
    let density = (most * 100).rounded(.down) / 100
    guard density >= minDensity else { return nil }
    return Raster(density: density, pixels: CGSize(width: ceil(width * density), height: ceil(height * density)))
  }

  /// The smallest a diagram is drawn: below this its words are too small
  /// to read, and it scrolls sideways instead.
  static let minScale: CGFloat = 0.6

  /// How a scene the core drew is shown at a width.
  enum Fit: Equatable {
    /// Drawn at `scale`, a picture of `raster`.
    case picture(scale: CGFloat, raster: Raster)
    /// Too large at this width: its code. The standard page is offered only
    /// when it fits at no width the page can have here (rotating or a
    /// narrower page would otherwise bring the picture back).
    case code(offersStandardPage: Bool)
  }

  /// The scale for `scene` at `width`: to fit, never larger, never below
  /// `minScale`.
  static func scale(scene: CGSize, width: CGFloat) -> CGFloat {
    guard scene.width > 0, width > 0 else { return 1 }
    return min(1, max(minScale, width / scene.width))
  }

  /// Picture or code for `scene` at `width`, decided each layout, with
  /// `narrowest` the narrowest the page can be on this device.
  static func fit(scene: CGSize, width: CGFloat, narrowest: CGFloat, screen: CGFloat) -> Fit {
    let size = scale(scene: scene, width: width)
    if let raster = raster(scene: scene, scale: size, screen: screen) { return .picture(scale: size, raster: raster) }
    let smallest = scale(scene: scene, width: min(width, narrowest))
    return .code(offersStandardPage: raster(scene: scene, scale: smallest, screen: screen) == nil)
  }

  /// `0xAARRGGBB` as a colour.
  static func color(_ argb: Int) -> CGColor {
    let value = UInt32(truncatingIfNeeded: argb)
    return CGColor(
      srgbRed: CGFloat(value >> 16 & 0xff) / 255, green: CGFloat(value >> 8 & 0xff) / 255,
      blue: CGFloat(value & 0xff) / 255, alpha: CGFloat(value >> 24 & 0xff) / 255)
  }

  static func path(_ op: DiagramOpDto) -> CGPath? {
    let box = CGRect(x: op.x ?? 0, y: op.y ?? 0, width: op.width ?? 0, height: op.height ?? 0)
    switch op.kind {
    case .rect:
      let rx = min(op.rx ?? 0, box.width / 2)
      let ry = min(op.ry ?? op.rx ?? 0, box.height / 2)
      return CGPath(roundedRect: box, cornerWidth: max(0, rx), cornerHeight: max(0, ry), transform: nil)
    case .ellipse:
      return CGPath(ellipseIn: box, transform: nil)
    case .path:
      return op.path.flatMap(svgPath)
    case .text, .unknown:
      return nil
    }
  }

  /// The core's path data: absolute `M`, `L`, `C`, `Q` and `Z`, numbers
  /// separated by spaces. Anything else makes no path.
  static func svgPath(_ data: String) -> CGPath? {
    let path = CGMutablePath()
    var tokens = data.split(separator: " ")[...]
    func number() -> CGFloat? {
      guard let token = tokens.popFirst(), let value = Double(token), value.isFinite else { return nil }
      return CGFloat(value)
    }
    func point() -> CGPoint? {
      guard let x = number(), let y = number() else { return nil }
      return CGPoint(x: x, y: y)
    }
    while let command = tokens.popFirst() {
      switch command {
      case "M":
        guard let p = point() else { return nil }
        path.move(to: p)
      case "L":
        guard let p = point(), !path.isEmpty else { return nil }
        path.addLine(to: p)
      case "C":
        guard let c1 = point(), let c2 = point(), let p = point(), !path.isEmpty else { return nil }
        path.addCurve(to: p, control1: c1, control2: c2)
      case "Q":
        guard let c = point(), let p = point(), !path.isEmpty else { return nil }
        path.addQuadCurve(to: p, control: c)
      case "Z":
        guard !path.isEmpty else { return nil }
        path.closeSubpath()
      default:
        return nil
      }
    }
    return path.isEmpty ? nil : path
  }

  private static func shape(_ path: CGPath, _ op: DiagramOpDto, in context: CGContext) {
    if let gradient = op.gradient, gradient.colors.count >= 2,
      let fill = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
        colors: gradient.colors.map(color) as CFArray, locations: nil)
    {
      context.saveGState()
      context.addPath(path)
      context.clip()
      context.drawLinearGradient(
        fill, start: CGPoint(x: gradient.x1, y: gradient.y1), end: CGPoint(x: gradient.x2, y: gradient.y2),
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
      context.restoreGState()
    } else if let fill = op.fill {
      context.addPath(path)
      context.setFillColor(color(fill))
      context.fillPath()
    }
    if let stroke = op.stroke {
      context.addPath(path)
      context.setStrokeColor(color(stroke))
      context.setLineWidth(max(0, op.strokeWidth ?? 1))
      if let dash = op.dash, !dash.isEmpty, dash.allSatisfy({ $0 >= 0 }), dash.contains(where: { $0 > 0 }) {
        context.setLineDash(phase: 0, lengths: dash.map { CGFloat($0) })
      }
      context.strokePath()
    }
  }

  /// A label's lines and size: the lines the core gave it (its line
  /// breaks, else as many lines as its box is tall), wrapped only between
  /// words, at `size`, or smaller when the real font is wider than the
  /// core's measure. Never larger, never broken inside a word. `width` is a
  /// line's width at `size`.
  static func label(
    _ text: String, box: CGSize, size: Double, width: (String) -> Double
  ) -> (lines: [String], size: Double) {
    let paragraphs = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    let lineHeight = size * 1.2
    let fits = max(paragraphs.count, Int((Double(box.height) / lineHeight).rounded()))
    let boxWidth = Double(box.width)
    var scale = 1.0
    var lines = paragraphs
    for _ in 0..<12 {
      lines = paragraphs.flatMap { wrap($0, width: boxWidth / scale, measure: width) }
      let widest = lines.map(width).max() ?? 0
      if lines.count <= fits, widest * scale <= boxWidth + 0.5 { break }
      // Too wide for one word, or more lines than the box holds: smaller.
      let next = lines.count > fits ? scale * 0.92 : min(scale * 0.98, boxWidth / max(widest, 1))
      scale = max(next, 0.4)
      if scale == 0.4 { break }
    }
    return (lines, size * scale)
  }

  /// `paragraph` in lines no wider than `width`, broken between words only.
  private static func wrap(_ paragraph: String, width: Double, measure: (String) -> Double) -> [String] {
    var lines: [String] = []
    var line = ""
    for word in paragraph.split(separator: " ") {
      let candidate = line.isEmpty ? String(word) : "\(line) \(word)"
      if !line.isEmpty, measure(candidate) > width {
        lines.append(line)
        line = String(word)
      } else {
        line = candidate
      }
    }
    lines.append(line)
    return lines
  }

  private static func text(_ op: DiagramOpDto, in context: CGContext) {
    guard let words = op.text, !words.isEmpty, let fill = op.fill else { return }
    let box = CGRect(x: op.x ?? 0, y: op.y ?? 0, width: op.width ?? 0, height: op.height ?? 0)
    guard box.width > 0 else { return }
    let given = CGFloat(op.fontSize ?? 14)
    func font(_ size: CGFloat) -> CTFont {
      var traits: CTFontSymbolicTraits = []
      if (op.fontWeight ?? 400) >= 600 { traits.insert(.traitBold) }
      if op.italic { traits.insert(.traitItalic) }
      let base = CTFontCreateUIFontForLanguage(.system, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
      return CTFontCreateCopyWithSymbolicTraits(base, size, nil, traits, traits) ?? base
    }
    func attributed(_ string: String, _ size: CGFloat) -> NSAttributedString {
      var attributes: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font(size),
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color(fill),
      ]
      if op.underline {
        attributes[NSAttributedString.Key(kCTUnderlineStyleAttributeName as String)] = CTUnderlineStyle.single.rawValue
      }
      return NSAttributedString(string: string, attributes: attributes)
    }
    let laid = label(words, box: box.size, size: Double(given)) { line in
      Double(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(attributed(line, given)), nil, nil, nil))
    }
    let size = CGFloat(laid.size)
    let lineHeight = size * 1.2
    if let degrees = op.rotation, degrees != 0 {
      context.translateBy(x: box.midX, y: box.midY)
      context.rotate(by: CGFloat(degrees) * .pi / 180)
      context.translateBy(x: -box.midX, y: -box.midY)
    }
    var top = box.midY - lineHeight * CGFloat(laid.lines.count) / 2
    for string in laid.lines {
      let line = CTLineCreateWithAttributedString(attributed(string, size))
      var ascent: CGFloat = 0
      var descent: CGFloat = 0
      let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
      let x: CGFloat =
        switch op.align ?? .center {
        case .left: box.minX
        case .right: box.maxX - width
        case .center, .unknown: box.midX - width / 2
        }
      // Core Text draws y up: each line is drawn flipped about its baseline.
      let baseline = top + (lineHeight + ascent - descent) / 2
      context.saveGState()
      context.translateBy(x: x, y: baseline)
      context.scaleBy(x: 1, y: -1)
      context.textPosition = .zero
      CTLineDraw(line, context)
      context.restoreGState()
      top += lineHeight
    }
  }
}
