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

  private static func text(_ op: DiagramOpDto, in context: CGContext) {
    guard let words = op.text, !words.isEmpty, let fill = op.fill else { return }
    let box = CGRect(x: op.x ?? 0, y: op.y ?? 0, width: op.width ?? 0, height: op.height ?? 0)
    guard box.width > 0 else { return }
    let size = CGFloat(op.fontSize ?? 14)
    var traits: CTFontSymbolicTraits = []
    if (op.fontWeight ?? 400) >= 600 { traits.insert(.traitBold) }
    if op.italic { traits.insert(.traitItalic) }
    let base = CTFontCreateUIFontForLanguage(.system, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
    let font = CTFontCreateCopyWithSymbolicTraits(base, size, nil, traits, traits) ?? base
    var alignment: CTTextAlignment =
      switch op.align ?? .center {
      case .left: .left
      case .right: .right
      case .center, .unknown: .center
      }
    let paragraph = withUnsafeMutablePointer(to: &alignment) { pointer in
      var setting = CTParagraphStyleSetting(
        spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: UnsafeRawPointer(pointer))
      return CTParagraphStyleCreate(&setting, 1)
    }
    var attributes: [NSAttributedString.Key: Any] = [
      NSAttributedString.Key(kCTFontAttributeName as String): font,
      NSAttributedString.Key(kCTForegroundColorAttributeName as String): color(fill),
      NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph,
    ]
    if op.underline {
      attributes[NSAttributedString.Key(kCTUnderlineStyleAttributeName as String)] = CTUnderlineStyle.single.rawValue
    }
    let string = NSAttributedString(string: words, attributes: attributes)
    let setter = CTFramesetterCreateWithAttributedString(string)
    let fitted = CTFramesetterSuggestFrameSizeWithConstraints(
      setter, CFRange(location: 0, length: 0), nil, CGSize(width: box.width, height: .greatestFiniteMagnitude), nil)
    // Centred in its box's height; Core Text draws y up, so the frame is
    // drawn flipped about its own middle.
    let frameBox = CGRect(
      x: box.minX, y: box.midY - fitted.height / 2, width: box.width, height: ceil(fitted.height))
    let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0), CGPath(rect: frameBox, transform: nil), nil)
    if let degrees = op.rotation, degrees != 0 {
      context.translateBy(x: box.midX, y: box.midY)
      context.rotate(by: CGFloat(degrees) * .pi / 180)
      context.translateBy(x: -box.midX, y: -box.midY)
    }
    context.translateBy(x: 0, y: frameBox.midY)
    context.scaleBy(x: 1, y: -1)
    context.translateBy(x: 0, y: -frameBox.midY)
    context.textMatrix = .identity
    CTFrameDraw(frame, context)
  }
}
