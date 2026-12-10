import XCTest

#if canImport(UIKit)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
#endif

/// The iPhone draws a Settings page's symbol by its name, so every name in
/// the core's table (`packages/conduit_core/test/fixtures/settings_symbols.json`)
/// must be a system symbol. On a Mac this asks AppKit, whose symbols are the
/// same set as the phone's for these names.
final class SettingsSymbolsTests: XCTestCase {
  func testEverySymbolInTheCoresTableIsASystemSymbol() throws {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("packages/conduit_core/test/fixtures/settings_symbols.json")
    let table = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    let symbols = table["symbols"] as! [String]
    XCTAssertFalse(symbols.isEmpty)
    for name in symbols {
      #if canImport(UIKit)
        let image: Any? = UIImage(systemName: name)
      #else
        let image: Any? = NSImage(systemSymbolName: name, accessibilityDescription: nil)
      #endif
      XCTAssertNotNil(image, "\(name) is not a system symbol")
    }
  }
}
