import XCTest

@testable import ConduitScreens

/// What a field for one emoji holds, held to the core's own cases
/// (`packages/conduit_core/test/fixtures/folder_emoji.json`).
final class OneEmojiTests: XCTestCase {
  private struct Cases: Decodable {
    struct Case: Decodable {
      let typed: String
      let emoji: String?
    }
    let last: [Case]
  }

  func testAFieldForOneEmojiHoldsTheLastOneTyped() throws {
    var core = URL(fileURLWithPath: #filePath)
    for _ in 0..<5 { core.deleteLastPathComponent() }
    core.appendPathComponent("packages/conduit_core/test/fixtures/folder_emoji.json")
    let cases = try JSONDecoder().decode(Cases.self, from: Data(contentsOf: core)).last
    XCTAssertFalse(cases.isEmpty)
    for one in cases {
      XCTAssertEqual(OneEmoji.last(in: one.typed), one.emoji, one.typed)
    }
  }
}
