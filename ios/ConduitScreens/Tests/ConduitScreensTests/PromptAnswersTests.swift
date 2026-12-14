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

  /// The card's buttons fill as few rows as the width takes, each title on
  /// one line as it measures at the current font, plus the button's own
  /// room. The widths are about the titles' at the largest text sizes, in
  /// the card's 354 points.
  func testTitlesThatDoNotFitOneRowAreNotPackedIntoOne() {
    // Cancel, Next and Submit at accessibility-extra-extra-extra-large:
    // Cancel and Next share a row, Submit has the next, none shrunk.
    let largest = PromptButtonRows.layout(textWidths: [155, 101, 158], width: 354, insets: 20, spacing: 8)
    XCTAssertEqual(largest.rows, [[0, 1], [2]])
    XCTAssertEqual(largest.scales, [1, 1, 1])
    // Three whose titles alone would fit one row, but whose buttons do not.
    XCTAssertEqual(PromptButtonRows.layout(textWidths: [150, 90, 80], width: 354, insets: 20, spacing: 8).rows, [[0, 1], [2]])
    // At accessibility-large they fit one row, unbroken.
    XCTAssertEqual(PromptButtonRows.layout(textWidths: [97, 63, 98], width: 354, insets: 20, spacing: 8).rows, [[0, 1, 2]])
    // At the usual sizes, one row.
    XCTAssertEqual(PromptButtonRows.layout(textWidths: [50, 32, 52], width: 354, insets: 20, spacing: 8).rows, [[0, 1, 2]])
  }

  /// Only a title wider than a whole row shrinks, on a row of its own, and
  /// not below the least scale; it is never broken.
  func testOnlyATitleWiderThanTheRowShrinks() {
    let wide = PromptButtonRows.layout(textWidths: [400, 60], width: 354, insets: 20, spacing: 8)
    XCTAssertEqual(wide.rows, [[0], [1]])
    XCTAssertEqual(wide.scales[0], (354 - 20) / 400, accuracy: 0.0001)
    XCTAssertEqual(wide.scales[1], 1)
    XCTAssertEqual(
      PromptButtonRows.layout(textWidths: [1000], width: 354, insets: 20, spacing: 8).scales, [PromptButtonRows.minimumScale])
    XCTAssertEqual(PromptButtonRows.layout(textWidths: [], width: 354, insets: 20, spacing: 8).rows, [])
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
