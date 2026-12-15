import ConduitProtocol
import Foundation
import XCTest

@testable import ConduitScreens

/// A Hermes clarify form's answers, copied from the core's
/// `HermesClarifyDraft` and held to its own cases
/// (`packages/conduit_core/test/fixtures/hermes_clarify_answers.json`): what
/// each open question sends, whether it settles, and when the form may be
/// sent.
final class HermesClarifyDraftTests: XCTestCase {
  static let fixture = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("packages/conduit_core/test/fixtures/hermes_clarify_answers.json")

  func testTheCoresCasesHold() throws {
    let file = try XCTUnwrap(
      JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixture)) as? [String: Any])
    let cases = try XCTUnwrap(file["cases"] as? [[String: Any]])
    XCTAssertEqual(cases.count, 16)
    for testCase in cases {
      let name = try XCTUnwrap(testCase["name"] as? String)
      let questions = try XCTUnwrap(testCase["questions"] as? [[String: Any]]).map { raw in
        ChatApprovalModel.ClarifyQuestion(
          id: raw["id"] as! String, text: raw["id"] as! String,
          choices: (raw["choices"] as! [String]).map { .init(value: $0, label: $0, recommended: false) },
          multiSelect: raw["multiSelect"] as! Bool, locked: raw["locked"] as! Bool, lockedAnswer: nil)
      }
      let drafts = try XCTUnwrap(testCase["drafts"] as? [String: [String: Any]]).mapValues { raw in
        HermesClarifyDraft(
          choices: raw["choices"] as! [String], text: raw["text"] as! String, skipped: raw["skipped"] as! Bool)
      }
      let expected = try XCTUnwrap(testCase["expected"] as? [String: Any])
      let answers = HermesClarifyDraft.answers(questions, drafts)
      let sent = Dictionary(uniqueKeysWithValues: answers.map { ($0.questionId, $0.answer) })
      let wanted = try XCTUnwrap(expected["answers"] as? [String: Any]).mapValues { $0 as? String }
      XCTAssertEqual(sent, wanted, name)
      XCTAssertEqual(answers.map(\.questionId), questions.filter { !$0.locked }.map(\.id), "\(name): in order")
      let settles = Dictionary(
        uniqueKeysWithValues: questions.filter { !$0.locked }.map {
          ($0.id, (drafts[$0.id] ?? HermesClarifyDraft()).settles(multiSelect: $0.multiSelect))
        })
      XCTAssertEqual(settles, try XCTUnwrap(expected["settles"] as? [String: Bool]), name)
      XCTAssertEqual(HermesClarifyDraft.ready(questions, drafts), expected["ready"] as? Bool, name)
    }
  }
}
