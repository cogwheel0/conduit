import CoreGraphics
import XCTest

#if canImport(UIKit)
import UIKit
#endif

@testable import ConduitTheme

final class ConduitPaletteTests: XCTestCase {
  func testEveryPaletteIdHasOnePaletteWithEveryRoleInBothModes() {
    XCTAssertEqual(ConduitPalette.all.map(\.id), ConduitPaletteID.allCases)
    for palette in ConduitPalette.all {
      XCTAssertEqual(ConduitPalette.named(palette.id.rawValue).id, palette.id)
      XCTAssertEqual(Set(palette.light.keys), Set(ConduitColorRole.allCases), "\(palette.id)")
      XCTAssertEqual(Set(palette.dark.keys), Set(ConduitColorRole.allCases), "\(palette.id)")
    }
  }

  func testAnUnknownOrMissingIdFallsBackToConduit() {
    XCTAssertEqual(ConduitPaletteID.fallback, .conduit)
    XCTAssertEqual(ConduitPalette.named(nil).id, .conduit)
    XCTAssertEqual(ConduitPalette.named("zai").id, .conduit)
  }

  /// T3 Chat's primary as `packages/conduit_theme/lib/src/registry.dart`
  /// declares it: 0xFFA84370 light, 0xFFA3004C dark.
  func testAKnownRoleHasTheExactComponentsInEachMode() {
    let palette = ConduitPalette.named("t3_chat")
    XCTAssertEqual(palette.id, .t3Chat)

    let light = palette.rgba(.primary, dark: false)
    XCTAssertEqual([light.red, light.green, light.blue, light.alpha], [0xA8, 0x43, 0x70, 0xFF])
    let dark = palette.rgba(.primary, dark: true)
    XCTAssertEqual([dark.red, dark.green, dark.blue, dark.alpha], [0xA3, 0x00, 0x4C, 0xFF])
  }

  func testTheSRGBColourRoundTripsToTheSameComponents() {
    let rgba = ConduitRGBA(argb: 0x80A3004C)
    let color = rgba.cgColor
    XCTAssertEqual(color.colorSpace?.name, CGColorSpace.sRGB)
    XCTAssertEqual(color.components?.map { UInt8(($0 * 255).rounded()) }, [0xA3, 0x00, 0x4C, 0x80])
  }

  #if canImport(UIKit)
  func testTheUIColorResolvesForEachAppearance() {
    let color = ConduitPalette.named("t3_chat").uiColor(.primary)
    for (style, expected) in [
      (UIUserInterfaceStyle.light, [0xA8, 0x43, 0x70, 0xFF]),
      (.dark, [0xA3, 0x00, 0x4C, 0xFF]),
      (.unspecified, [0xA8, 0x43, 0x70, 0xFF]),
    ] {
      let resolved = color.resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
      var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
      XCTAssertTrue(resolved.getRed(&red, green: &green, blue: &blue, alpha: &alpha))
      XCTAssertEqual([red, green, blue, alpha].map { Int(($0 * 255).rounded()) }, expected, "\(style)")
    }
  }
  #endif
}
