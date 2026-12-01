import CoreGraphics

#if canImport(UIKit)
import SwiftUI
import UIKit
#endif

/// One sRGB colour with alpha, as the Dart palettes declare it: `0xAARRGGBB`.
public struct ConduitRGBA: Hashable, Sendable {
  public let argb: UInt32

  public init(argb: UInt32) {
    self.argb = argb
  }

  public var alpha: UInt8 { UInt8(truncatingIfNeeded: argb >> 24) }
  public var red: UInt8 { UInt8(truncatingIfNeeded: argb >> 16) }
  public var green: UInt8 { UInt8(truncatingIfNeeded: argb >> 8) }
  public var blue: UInt8 { UInt8(truncatingIfNeeded: argb) }

  /// This colour in the sRGB colour space.
  public var cgColor: CGColor {
    CGColor(
      srgbRed: CGFloat(red) / 255,
      green: CGFloat(green) / 255,
      blue: CGFloat(blue) / 255,
      alpha: CGFloat(alpha) / 255
    )
  }
}

/// A palette with both appearances. `ConduitPalette.all` lists them.
public struct ConduitPalette: Sendable {
  public let id: ConduitPaletteID
  let light: [ConduitColorRole: UInt32]
  let dark: [ConduitColorRole: UInt32]

  /// The palette a stored id names; an unknown or missing id gives
  /// `ConduitPaletteID.fallback`'s, as it does in the app.
  public static func named(_ id: String?) -> ConduitPalette {
    let wanted = id.flatMap(ConduitPaletteID.init(rawValue:)) ?? .fallback
    return all.first { $0.id == wanted }!
  }

  /// `role` in the dark or the light appearance.
  public func rgba(_ role: ConduitColorRole, dark: Bool) -> ConduitRGBA {
    ConduitRGBA(argb: (dark ? self.dark : light)[role]!)
  }
}

#if canImport(UIKit)
extension ConduitPalette {
  /// `role`, resolving to its light or dark value for the traits it is
  /// drawn with.
  public func uiColor(_ role: ConduitColorRole) -> UIColor {
    UIColor { traits in
      UIColor(cgColor: rgba(role, dark: traits.userInterfaceStyle == .dark).cgColor)
    }
  }

  /// `role` for SwiftUI, following the appearance as `uiColor(_:)` does.
  public func color(_ role: ConduitColorRole) -> Color {
    Color(uiColor: uiColor(role))
  }
}
#endif
