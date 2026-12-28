import ConduitProtocol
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

  func testHermesToolStatusesMoveOntoTheFirstToolRow() throws {
    let url = TranscriptGroupingTests.fixture.deletingLastPathComponent()
      .appendingPathComponent("hermes_tool_statuses.json")
    let file = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    let cases = file["cases"] as! [[String: Any]]
    XCTAssertEqual(cases.count, 4)
    // A line is given by its action alone, or whole.
    func line(_ value: Any) -> MessageStatusDto {
      if let action = value as? String { return MessageStatusDto(description: "", action: action) }
      let whole = value as! [String: Any]
      return MessageStatusDto(
        description: whole["description"] as? String ?? "", action: whole["action"] as? String,
        done: whole["done"] as? Bool ?? false)
    }
    for testCase in cases {
      let name = testCase["name"] as! String
      let histories = (testCase["histories"] as! [[Any]]).map { $0.map(line) }
      let expected = (testCase["expected"] as! [[Any]]).map { $0.map(line) }
      let grouped = TranscriptRules.groupHermesToolStatuses(histories, isTool: TranscriptRules.isHermesTool)
      XCTAssertEqual(grouped ?? histories, expected, name)
      XCTAssertEqual(grouped == nil, testCase["unchanged"] as? Bool ?? false, name)
    }
  }

  func testAnEmptiedGroupedRowCollapses() throws {
    let url = TranscriptGroupingTests.fixture.deletingLastPathComponent()
      .appendingPathComponent("hermes_tool_statuses.json")
    let file = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    let cases = file["collapse"] as! [[String: Any]]
    XCTAssertEqual(cases.count, 16)
    for testCase in cases {
      let name = testCase["name"] as! String
      let message = testCase["message"] as! [String: Any]
      let metadata = message["metadata"] as? [String: Any]
      let thoughts = (metadata?["hermesThoughts"] as? [Any])?.count ?? 0
      func count(_ key: String) -> Int { message[key] as? Int ?? 0 }
      // The wire has no raw output items, thoughts or attachment ids: they
      // reach a row as other blocks and as files.
      XCTAssertEqual(
        TranscriptRules.collapsesGroupedRow(
          header: testCase["showModelHeader"] as! Bool, bar: testCase["showActionBar"] as! Bool,
          content: message["content"] as? String ?? "", statuses: count("statusCount"),
          files: count("fileCount") + count("attachmentIdCount"), followUps: count("followUpCount"),
          error: message.keys.contains("errorContent"), sources: count("sourceCount"),
          codeExecutions: count("codeExecutionCount"), other: count("outputCount") + thoughts,
          embeds: count("embedCount")),
        testCase["expected"] as! Bool, name)
    }
  }

  func testAHermesToolRunIsSummedUpByTool() {
    let lines = [
      MessageStatusDto(description: "terminal", action: "hermes_tool_terminal"),
      MessageStatusDto(description: "web_search", action: "hermes_tool_web_search"),
      MessageStatusDto(description: "terminal", action: "hermes_tool_terminal"),
      MessageStatusDto(description: "Tide lookup · 2s", action: "hermes_tool_opaque_1"),
      MessageStatusDto(description: "", action: "hermes_tool_opaque_2"),
    ]
    XCTAssertEqual(
      TranscriptRules.hermesToolSummary(lines, unnamedTool: "tool"),
      "terminal (2), web_search, Tide lookup, tool",
      "the wire's empty description stands for none")
  }

  func testAnAnswerIsNamedByItsListedModelThenItsKeptName() {
    let models = ModelList(
      models: [ModelSummary(id: "hermes:agent:default", name: "Harbour host")],
      agentNames: ["agent:t1:codex:gpt-5-1": "Codex · gpt-5.1"])
    XCTAssertEqual(
      TranscriptRules.answerName(model: "hermes:agent:default", modelName: nil, models: models, botTitle: nil),
      "Harbour host")
    XCTAssertEqual(
      TranscriptRules.answerName(
        model: "hermes:agent:default", modelName: " Orchard host ", models: models, botTitle: nil),
      "Orchard host", "another connection's agent has the same id")
    XCTAssertEqual(
      TranscriptRules.answerName(
        model: "hermes:agent:default", modelName: "hermes:agent:default", models: models, botTitle: nil),
      "Harbour host", "it kept only the id")
    XCTAssertEqual(
      TranscriptRules.answerName(model: "agent:t1:codex:gpt-5-1", modelName: nil, models: models, botTitle: nil),
      "Codex · gpt-5.1")
    XCTAssertEqual(
      TranscriptRules.answerName(model: "tide-model", modelName: "Tide Model", models: models, botTitle: nil),
      "Tide Model", "not listed: the name it kept")
    XCTAssertEqual(
      TranscriptRules.answerName(model: "tide-model", modelName: nil, models: nil, botTitle: nil), "tide-model")
    XCTAssertEqual(
      TranscriptRules.answerName(model: "hermes:agent:default", modelName: nil, models: models, botTitle: "Pilot"),
      "Pilot", "a bot chat names every answer by its bot")
  }

  func testACitationNamesOnlyASourceTheAnswerHas() {
    func cited(_ link: String, _ count: Int = 2) -> Int? {
      TranscriptRules.citedSource(URL(string: link)!, sources: count)
    }
    XCTAssertEqual(cited("conduit-cite:1"), 0)
    XCTAssertEqual(cited("conduit-cite:2"), 1)
    XCTAssertNil(cited("conduit-cite:3"))
    XCTAssertNil(cited("conduit-cite:0"))
    XCTAssertNil(cited("conduit-cite:-1"))
    XCTAssertNil(cited("conduit-cite:tide"))
    XCTAssertNil(cited("conduit-cite:9223372036854775807"))
    XCTAssertNil(cited("conduit-cite:-9223372036854775808"), "model text: no arithmetic before the check")
    XCTAssertNil(cited("https://tides.invalid/1"))
  }

  func testAGroupedCitationNamesEachOfItsSources() {
    func cited(_ link: String, _ count: Int = 3) -> [Int] {
      TranscriptRules.citedSources(URL(string: link)!, sources: count)
    }
    XCTAssertEqual(cited("conduit-cite:1,2"), [0, 1])
    XCTAssertEqual(cited("conduit-cite:3"), [2])
    XCTAssertEqual(cited("conduit-cite:2,2,1"), [1, 0], "once each")
    XCTAssertEqual(cited("conduit-cite:1,-9223372036854775808,9"), [0], "out of range: left out")
    XCTAssertEqual(cited("conduit-cite:,"), [])
  }

  func testContentLooksLikeError() throws {
    let url = TranscriptGroupingTests.fixture.deletingLastPathComponent()
      .appendingPathComponent("error_wording.json")
    let file = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    let cases = file["looksLikeError"] as! [[String: Any]]
    XCTAssertEqual(cases.count, 8)
    for testCase in cases {
      XCTAssertEqual(
        TranscriptRules.contentLooksLikeError(testCase["content"] as! String),
        testCase["expected"] as! Bool, testCase["name"] as! String)
    }
  }
}
