import XCTest

@testable import ConduitScreens

/// The core's grouped-response rule, mirrored for the measuring transcript,
/// held to the core's own cases
/// (`packages/conduit_core/test/fixtures/transcript/row_layout.json`): the
/// header, the action bar and the rows it acts on.
final class TranscriptGroupingTests: XCTestCase {
  static let fixture = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("packages/conduit_core/test/fixtures/transcript/row_layout.json")

  func testTheCoresCasesHold() throws {
    let file = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixture)) as! [String: Any]
    let cases = file["cases"] as! [[String: Any]]
    XCTAssertEqual(cases.count, 16)
    for testCase in cases {
      let name = testCase["name"] as! String
      let rows = (testCase["messages"] as! [[String: Any]]).map { message in
        TranscriptGrouping.Row(
          isUser: message["role"] as? String == "user",
          isSkipped: message["role"] as? String != "user"
            && (message["archivedVariant"] as? Bool == true
              || message["restoredDecision"] as? Bool == true),
          hasVersions: message["role"] as? String != "user"
            && (message["versionCount"] as? Int ?? 0) > 0,
          displayModelName: message["displayModelName"] as? String)
      }
      let expected = (testCase["expected"] as! [[String: Any]]).map {
        TranscriptGrouping.Placement(
          header: $0["header"] as! Bool, bar: $0["bar"] as! Bool, group: $0["group"] as! [Int])
      }
      let placements = TranscriptGrouping.resolve(
        rows, followsUnloadedRows: testCase["followsUnloadedRows"] as? Bool ?? false)
      XCTAssertEqual(placements, expected, name)
    }
  }
}
