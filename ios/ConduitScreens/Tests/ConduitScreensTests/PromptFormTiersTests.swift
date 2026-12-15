import XCTest

@testable import ConduitScreens

/// Where an MCP form card's heading and the server's words sit is decided
/// from sizes alone: whichever tier the card is in now, the room it measures
/// leads to the same tier, so a layout never keeps moving them.
final class PromptFormTiersTests: XCTestCase {
  private typealias Tier = PromptFormTiers.Tier

  /// The column's spacing and the window's, as the card lays them out.
  private let gap = 4.0
  private let windowGap = 12.0

  private struct Sizes {
    var heading: Double
    var message: Double
    /// The fields together, as the window holds them.
    var fields: Double
    /// The first field, which the window must show whole.
    var first: Double
    /// The height the page leaves the card above its line; nil for a card
    /// as tall as what it holds.
    var available: Double?
  }

  /// The room the card measures (its window's bottom in the column) with the
  /// heading and words placed as `tier` places them.
  private func room(_ sizes: Sizes, _ tier: Tier) -> Double {
    if let available = sizes.available { return available }
    let words = sizes.message > 0
    switch tier {
    case .fields:
      return sizes.heading + gap + (words ? sizes.message + gap : 0) + sizes.fields
    case .message:
      return sizes.heading + gap + (words ? sizes.message + windowGap : 0) + sizes.fields
    case .all:
      return sizes.heading + windowGap + (words ? sizes.message + windowGap : 0) + sizes.fields
    }
  }

  private func decide(_ sizes: Sizes, from tier: Tier) -> Tier? {
    PromptFormTiers.tier(
      room: room(sizes, tier), heading: sizes.heading, message: sizes.message, must: sizes.first, gap: gap)
  }

  private let table: [Sizes] = [
    // The usual sizes, as tall as it holds, and capped by the page.
    Sizes(heading: 22, message: 18, fields: 600, first: 70, available: nil),
    Sizes(heading: 22, message: 18, fields: 600, first: 70, available: 400),
    // The largest text: the room holds the heading and a field, not the words.
    Sizes(heading: 60, message: 120, fields: 1800, first: 200, available: 300),
    // Not even the heading and a field.
    Sizes(heading: 60, message: 120, fields: 1800, first: 200, available: 180),
    // No words from the server.
    Sizes(heading: 22, message: 0, fields: 300, first: 70, available: 120),
    Sizes(heading: 22, message: 0, fields: 300, first: 70, available: nil),
    // Exactly on each edge.
    Sizes(heading: 22, message: 18, fields: 600, first: 70, available: 22 + 4 + 18 + 4 + 70),
    Sizes(heading: 22, message: 18, fields: 600, first: 70, available: 22 + 4 + 70),
    // Nothing laid out yet, and nothing at all.
    Sizes(heading: 0, message: 0, fields: 0, first: 0, available: 600),
    Sizes(heading: 22, message: 18, fields: 600, first: 70, available: 0),
    Sizes(heading: 0, message: 0, fields: 0, first: 0, available: nil),
    Sizes(heading: 22, message: 0, fields: 0, first: 0, available: nil),
  ]

  func testTheSameSizesGiveTheSameTierWhereverTheHeadingSitsNow() {
    for (row, sizes) in table.enumerated() {
      for current in Tier.allCases {
        let first = decide(sizes, from: current)
        XCTAssertEqual(first, decide(sizes, from: current), "row \(row): deciding twice from \(current)")
        guard let first else { continue }
        // Moved there, the card measures again and stays.
        XCTAssertEqual(decide(sizes, from: first), first, "row \(row): from \(current), then \(first)")
      }
    }
  }

  func testACardThatFitsKeepsEverythingAboveTheWindowAndTheTiersGiveWayInOrder() {
    XCTAssertEqual(decide(table[0], from: .all), .fields)
    XCTAssertEqual(decide(table[1], from: .all), .fields)
    XCTAssertEqual(decide(table[2], from: .fields), .message)
    XCTAssertEqual(decide(table[3], from: .fields), .all)
    XCTAssertEqual(decide(table[4], from: .all), .fields)
    XCTAssertEqual(decide(table[6], from: .all), .fields)
    XCTAssertEqual(decide(table[7], from: .fields), .message)
  }

  func testNothingIsDecidedBeforeAnythingIsLaidOut() {
    for sizes in table[8...] {
      for current in Tier.allCases where sizes.heading == 0 || room(sizes, current) == 0 {
        XCTAssertNil(decide(sizes, from: current))
      }
    }
    XCTAssertNil(PromptFormTiers.tier(room: 0, heading: 22, message: 18, must: 70, gap: 4))
    XCTAssertNil(PromptFormTiers.tier(room: 400, heading: 0, message: 0, must: 0, gap: 4))
  }
}
