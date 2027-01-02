import XCTest
@testable import Runner

final class NativeSheetProfileTests: XCTestCase {
  private func profile(_ fields: [String: Any] = [:]) -> NativeSheetProfile {
    NativeSheetProfile(
      payload: [
        "displayName": "Grace", "bio": "Herons", "gender": " female ",
        "dateOfBirth": "1990-01-01",
      ].merging(fields) { $1 })
  }

  private let unchanged = [
    "name": "Grace", "bio": "Herons", "gender": "female", "dateOfBirth": "1990-01-01",
  ]

  func testAnEditorSendsTheFieldsThatAreOthersByThen() {
    let opened = profile()
    XCTAssertEqual(opened.changes(unchanged, now: opened), [:])
    XCTAssertEqual(
      opened.changes(["gender": "", "dateOfBirth": "1990-01-01"], now: opened), ["gender": ""])
    // Changed elsewhere while it was open: that stays.
    XCTAssertEqual(opened.changes(unchanged, now: profile(["bio": "Owls"])), [:])
  }

  func testAnEditorSendsAFieldThatWasRefusedAsItStands() {
    let refusals: [(String, String)] = [
      ("name", "refusedName"), ("bio", "refusedBio"), ("gender", "refusedGender"),
      ("dateOfBirth", "refusedDateOfBirth"),
    ]
    for (field, refusal) in refusals {
      let refused = profile([refusal: "Lost"])
      let sent = [field: unchanged[field]!]
      XCTAssertEqual(refused.changes(unchanged, now: refused), sent, "before: \(field)")
      // Saved and on its way as the editor opened, and refused since.
      XCTAssertEqual(profile().changes(unchanged, now: refused), sent, "since: \(field)")
    }
  }
}
