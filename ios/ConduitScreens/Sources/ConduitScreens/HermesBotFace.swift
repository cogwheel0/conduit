import CoreGraphics
import Foundation
import ImageIO

/// The shapes a bot's face is drawn as when it has no picture: the core's
/// `HermesBotFace`.
public enum HermesBotFaceShape: String, Equatable, Sendable {
  case circle, squircle, pill, triangle, hexagon, cloud, drop
}

/// The bots' violet, for a colour Hermes does not give as `#rrggbb`.
let hermesBotDefaultFaceColor: UInt32 = 0x8b5cf6

/// The face drawn for `shape` as Hermes names it: the core's
/// `hermesBotFace`, mirrored, and kept in step with it by the shared cases
/// in `packages/conduit_core/test/fixtures/hermes_bot_faces.json`.
func hermesBotFace(_ shape: String) -> HermesBotFaceShape {
  guard shape.hasPrefix("blobatar") else { return HermesBotFaceShape(rawValue: shape) ?? .circle }
  switch shape.split(separator: ":", omittingEmptySubsequences: false).last ?? "" {
  case "capsule": return .pill
  case "cloud": return .cloud
  case "droplet": return .drop
  case "hexagon": return .hexagon
  case "triangle": return .triangle
  case "round", "sun": return .circle
  default: return .squircle
  }
}

/// `hex`, `#rrggbb`, as `0xrrggbb`; the bots' violet for anything else
/// (the core's `hermesBotFaceColor`).
func hermesBotFaceColor(_ hex: String) -> UInt32 {
  let digits = hex.dropFirst()
  guard hex.hasPrefix("#"), digits.count == 6, digits.allSatisfy({ $0.isASCII && $0.isHexDigit }),
    let value = UInt32(digits, radix: 16)
  else { return hermesBotDefaultFaceColor }
  return value
}

/// Whether a face of colour `rgb` is dark enough for light eyes: its
/// relative luminance, as Flutter's `Color.computeLuminance` gives it,
/// under 0.22 (the core's `hermesBotFaceIsDark`).
func hermesBotFaceIsDark(_ rgb: UInt32) -> Bool {
  func linear(_ channel: UInt32) -> Double {
    let c = Double(channel) / 255
    return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
  }
  let luminance =
    0.2126 * linear((rgb >> 16) & 0xff) + 0.7152 * linear((rgb >> 8) & 0xff)
    + 0.0722 * linear(rgb & 0xff)
  return luminance < 0.22
}

/// The colour of room member `profile`'s face when the roster has no bot for
/// it, a squircle: the core's `hermesRoomMemberFaceColor`, by the sum of its
/// UTF-16 code units, kept in step by the `members` cases in
/// `hermes_bot_faces.json`.
func hermesRoomMemberFaceColor(_ profile: String) -> UInt32 {
  let colors: [UInt32] = [0x8b5cf6, 0x0ea5e9, 0xf97316, 0x10b981, 0xec4899, 0xeab308]
  return colors[profile.utf16.reduce(0) { $0 + Int($1) } % colors.count]
}

/// A face as a row draws it: a shape in a colour, or the picture of the bot
/// named `picture` once it is read.
public struct HermesFace: Equatable, Sendable {
  public let shape: HermesBotFaceShape
  /// `0xrrggbb`.
  public let color: UInt32
  public let picture: String?

  public init(shape: HermesBotFaceShape, color: UInt32, picture: String? = nil) {
    self.shape = shape
    self.color = color
    self.picture = picture
  }
}

/// How a room's row says when it was last active: the core's
/// `HermesRoomActivity`.
public enum HermesRoomActivity: String, Equatable, Sendable {
  /// The time: it was today.
  case time
  /// Yesterday, as a chat's row says it.
  case yesterday
  /// The weekday: less than six whole days before today began.
  case weekday
  /// The date: longer ago.
  case date
}

/// How a room last active `at` is dated `now`, in `calendar`'s time zone: the
/// core's `hermesRoomActivity`, mirrored, and kept in step with it by the
/// shared cases in `hermes_room_activity.json`.
func hermesRoomActivity(_ at: Date, now: Date, calendar: Calendar = .current) -> HermesRoomActivity {
  let today = calendar.startOfDay(for: now)
  if at >= today { return .time }
  if let yesterday = calendar.date(byAdding: .day, value: -1, to: today), at >= yesterday {
    return .yesterday
  }
  return today.timeIntervalSince(at) < 6 * 24 * 60 * 60 ? .weekday : .date
}

/// The largest side a bot's picture is decoded at, in pixels: its 32 pt
/// face at 3×, so a large picture costs no more than a small one.
let hermesBotPicturePixels = 96

/// A bot's picture from the `data:image/…;base64,` URL `hermes.bots.avatar`
/// gives (the core gives none over 3 MB), decoded small; nil for anything
/// that is not one, whose face is then its shape.
func hermesBotPicture(_ dataURL: String) -> CGImage? {
  guard dataURL.hasPrefix("data:image/"), let comma = dataURL.firstIndex(of: ","),
    dataURL[..<comma].hasSuffix(";base64"),
    let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])),
    let source = CGImageSourceCreateWithData(data as CFData, nil)
  else { return nil }
  let options: [CFString: Any] = [
    kCGImageSourceCreateThumbnailFromImageAlways: true,
    kCGImageSourceCreateThumbnailWithTransform: true,
    kCGImageSourceThumbnailMaxPixelSize: hermesBotPicturePixels,
    kCGImageSourceShouldCacheImmediately: true,
  ]
  return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
}

/// A face's body in a square of side `size`, as `hermes_bot_avatar.dart`
/// draws it.
func hermesBotFaceBody(_ face: HermesBotFaceShape, size: CGFloat) -> CGPath {
  let w = size
  let h = size
  func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: w * x, y: h * y) }
  let path = CGMutablePath()
  switch face {
  case .squircle:
    path.addRoundedRect(
      in: CGRect(x: w * 0.075, y: h * 0.075, width: w * 0.85, height: h * 0.85),
      cornerWidth: w * 0.275, cornerHeight: w * 0.275)
  case .pill:
    path.addRoundedRect(
      in: CGRect(x: w * 0.05, y: h * 0.175, width: w * 0.9, height: h * 0.65),
      cornerWidth: h * 0.325, cornerHeight: h * 0.325)
  case .triangle:
    path.addLines(between: [p(0.5, 0.06), p(0.93, 0.87), p(0.07, 0.87)])
    path.closeSubpath()
  case .hexagon:
    path.addLines(between: [
      p(0.5, 0.04), p(0.87, 0.25), p(0.87, 0.75), p(0.5, 0.96), p(0.13, 0.75), p(0.13, 0.25),
    ])
    path.closeSubpath()
  case .cloud:
    path.move(to: p(0.27, 0.8))
    path.addCurve(to: p(0.25, 0.43), control1: p(0.02, 0.8), control2: p(0.02, 0.45))
    path.addCurve(to: p(0.75, 0.38), control1: p(0.3, 0.12), control2: p(0.72, 0.14))
    path.addCurve(to: p(0.73, 0.8), control1: p(0.98, 0.36), control2: p(1, 0.8))
    path.closeSubpath()
  case .drop:
    path.move(to: p(0.5, 0.04))
    path.addCurve(to: p(0.15, 0.68), control1: p(0.5, 0.04), control2: p(0.15, 0.5))
    path.addCurve(to: p(0.85, 0.68), control1: p(0.15, 1), control2: p(0.85, 1))
    path.addCurve(to: p(0.5, 0.04), control1: p(0.85, 0.5), control2: p(0.5, 0.04))
    path.closeSubpath()
  case .circle:
    path.addEllipse(in: CGRect(x: w * 0.06, y: h * 0.06, width: w * 0.88, height: h * 0.88))
  }
  return path
}

/// A face's two eyes and the shine on each, in a square of side `size`.
func hermesBotFaceEyes(_ face: HermesBotFaceShape, size: CGFloat) -> (eyes: CGPath, shines: CGPath) {
  let eyes = CGMutablePath()
  let shines = CGMutablePath()
  let y = size * (face == .cloud ? 0.55 : 0.43)
  for x in [0.385, 0.615] {
    let centre = CGPoint(x: size * x, y: y)
    let eye = CGSize(width: size * 0.11, height: size * 0.125)
    eyes.addEllipse(
      in: CGRect(
        x: centre.x - eye.width / 2, y: centre.y - eye.height / 2, width: eye.width,
        height: eye.height))
    let radius = size * 0.016
    shines.addEllipse(
      in: CGRect(
        x: centre.x - size * 0.014 - radius, y: centre.y - size * 0.018 - radius,
        width: radius * 2, height: radius * 2))
  }
  return (eyes, shines)
}
