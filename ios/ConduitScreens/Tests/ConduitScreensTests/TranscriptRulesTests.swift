import XCTest

@testable import ConduitScreens

/// The core's transcript rules the native chat page applies, held to the
/// core's own cases (`packages/conduit_core/test/fixtures/transcript/`).
final class TranscriptRulesTests: XCTestCase {
  static func fixture(_ name: String) throws -> [[String: Any]] {
    let url = TranscriptGroupingTests.fixture
      .deletingLastPathComponent()
      .appendingPathComponent("\(name).json")
    let file = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    return file["cases"] as! [[String: Any]]
  }

  func testVersionPager() throws {
    let cases = try Self.fixture("version_pager")
    XCTAssertEqual(cases.count, 8)
    for testCase in cases {
      let name = testCase["name"] as! String
      let message = testCase["message"] as! [String: Any]
      let versions = (message["versions"] as! [[String: Any]]).map {
        (id: $0["id"] as! String, slot: $0["modelIdx"] as? Int)
      }
      let active = testCase["activeVersionIndex"] as! Int
      let expected = testCase["expected"] as! [String: Any]
      let indices = TranscriptRules.pagerIndices(
        messageId: message["id"] as! String, slot: message["modelIdx"] as? Int, versions: versions,
        active: active)
      XCTAssertEqual(indices, expected["indices"] as! [Int], name)
      XCTAssertEqual(
        TranscriptRules.pagerPosition(indices, active: active), expected["position"] as! Int, name)
    }
  }

  func testFollowUps() throws {
    let cases = try Self.fixture("follow_ups")
    XCTAssertEqual(cases.count, 8)
    for testCase in cases {
      let name = testCase["name"] as! String
      let input = testCase["input"] as! [String: Any]
      let expected = testCase["expected"] as! [String: Any]
      let view = TranscriptRules.followUps(
        rowShowsFollowUps: input["rowShowsFollowUps"] as! Bool,
        footerShown: input["footerShown"] as! Bool,
        responseCompleted: input["responseCompleted"] as! Bool,
        readOnly: input["readOnly"] as! Bool, followUps: input["followUps"] as! [String])
      XCTAssertEqual(view.shown, expected["shown"] as! Bool, name)
      XCTAssertEqual(view.offered, expected["offered"] as! [String], name)
    }
  }

  func testThinkingLabel() throws {
    let cases = try Self.fixture("thinking_label")
    XCTAssertEqual(cases.count, 9)
    for testCase in cases {
      let name = testCase["name"] as! String
      let message = testCase["message"] as! [String: Any]
      let statuses = message["statusHistory"] as? [[String: Any]] ?? []
      XCTAssertEqual(
        TranscriptRules.showsThinking(
          content: message["content"] as? String ?? "",
          hasStreamedContent: testCase["hasStreamedContent"] as! Bool,
          visibleStatuses: statuses.filter { $0["hidden"] as? Bool != true }.count,
          files: message["fileCount"] as? Int ?? 0,
          codeExecutions: message["codeExecutionCount"] as? Int ?? 0),
        testCase["expected"] as! Bool, name)
    }
  }
}
