import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// The question card's answers, copied from the core's
/// `OpenWebUiPromptAnswers`, held to the core's own cases
/// (`packages/conduit_core/test/fixtures/transcript/prompt_answers.json`):
/// which question shows, when Prev, Next and Submit may be pressed, and what
/// Submit sends.
final class PromptAnswersTests: XCTestCase {
  static let fixture = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("packages/conduit_core/test/fixtures/transcript/prompt_answers.json")

  /// The card's buttons fill as few rows as the width takes: one row at the
  /// usual sizes; at the largest, Cancel and Next share a row above Submit
  /// (the widths are about the largest text's), rather than one a row.
  func testTheButtonsFillAsFewRowsAsTheWidthTakes() {
    XCTAssertEqual(PromptButtonRows.pack([70, 50, 70], width: 354, spacing: 8), [[0, 1, 2]])
    XCTAssertEqual(PromptButtonRows.pack([180, 130, 185], width: 354, spacing: 8), [[0, 1], [2]])
    XCTAssertEqual(PromptButtonRows.pack([180, 120, 130, 185], width: 354, spacing: 8), [[0, 1], [2, 3]])
    // One wider than the row has a row of its own.
    XCTAssertEqual(PromptButtonRows.pack([400, 100], width: 354, spacing: 8), [[0], [1]])
    XCTAssertEqual(PromptButtonRows.pack([], width: 354, spacing: 8), [])
  }

  func testTheCoresCasesHold() throws {
    let file = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixture)) as! [String: Any]
    let cases = file["cases"] as! [[String: Any]]
    XCTAssertEqual(cases.count, 13)
    for testCase in cases {
      let name = testCase["name"] as! String
      let questions = (testCase["questions"] as! [[String: Any]]).map { question in
        ChatPromptQuestionDto(
          id: question["id"] as! String, header: question["id"] as! String, question: question["id"] as! String,
          options: (0..<(question["options"] as! Int)).map { ChatPromptOptionDto(label: "Option \($0)") },
          allowOther: question["allowOther"] as! Bool)
      }
      var answers = PromptAnswers(questions)
      for step in testCase["steps"] as! [[String: Any]] {
        let question = step["question"] as? String ?? ""
        switch step["do"] as! String {
        case "option": answers.selectOption(question, step["index"] as! Int)
        case "focusOther": answers.selectOther(question, step["text"] as! String)
        case "typeOther": answers.updateOther(question, step["text"] as! String)
        case "next": answers.next()
        case "previous": answers.previous()
        default: XCTFail("\(name): unknown step")
        }
      }
      let expected = testCase["expected"] as! [String: Any]
      XCTAssertEqual(answers.questionIndex, expected["questionIndex"] as! Int, name)
      XCTAssertEqual(answers.progress, expected["progress"] as? String, name)
      XCTAssertEqual(answers.canGoPrevious, expected["canGoPrevious"] as! Bool, name)
      XCTAssertEqual(answers.hasNext, expected["hasNext"] as! Bool, name)
      XCTAssertEqual(answers.canGoNext, expected["canGoNext"] as! Bool, name)
      XCTAssertEqual(answers.complete, expected["complete"] as! Bool, name)
      let submission = expected["submission"] as! [String: [String: Any]]
      let sent = Dictionary(uniqueKeysWithValues: answers.submission.map { ($0.questionId, $0) })
      XCTAssertEqual(Set(sent.keys), Set(submission.keys), name)
      for (id, wanted) in submission {
        XCTAssertEqual(sent[id]?.optionIndex, wanted["optionIndex"] as? Int, "\(name): \(id)")
        XCTAssertEqual(sent[id]?.text, wanted["text"] as? String, "\(name): \(id)")
      }
    }
  }
}
