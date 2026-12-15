import XCTest

@testable import ConduitScreens

/// Where a Hermes question card puts its title, prompt and hint, from the
/// sizes the card measures. The sizes are about the card's at the largest
/// text size on a 375-point-wide iPhone.
final class HermesQuestionLayoutTests: XCTestCase {
  func testTheTitlePromptAndHintScrollOnlyWhenTheyAndTheFirstPartDoNotFit() {
    let cases: [(name: String, room: Double, outside: Double, must: Double, inWindow: Bool?)] = [
      ("a secret with room for all of it", 400, 206, 70, false),
      ("a secret at the largest size", 90, 228, 70, true),
      ("a form whose first question fits under its title", 520, 228, 260, false),
      ("a form at the largest size", 168, 228, 260, true),
      // An MCP set-up has no first part: its prompt alone decides.
      ("a set-up whose words fit", 300, 280, 0, false),
      ("a set-up whose words are taller than the room", 160, 610, 0, true),
      ("exactly the room", 298, 228, 70, false),
      ("half a point over, read as fitting", 298, 228.4, 70, false),
      ("a point over", 298, 229, 70, true),
      // Nothing to decide: before the first layout, or nothing to place.
      ("no room yet", 0, 228, 70, nil),
      ("no size at all", 0, 0, 0, nil),
      ("nothing to place", 250, 0, 0, nil),
    ]
    for c in cases {
      let first = HermesQuestionLayout.inWindow(room: c.room, outside: c.outside, must: c.must)
      XCTAssertEqual(first, c.inWindow, c.name)
      // The same sizes, measured again after the card moved them, give the
      // same answer: nothing flips back on the next pass.
      XCTAssertEqual(HermesQuestionLayout.inWindow(room: c.room, outside: c.outside, must: c.must), first, c.name)
    }
  }
}
