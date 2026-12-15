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

  /// The file's shape. Read with `JSONDecoder`: `JSONSerialization` drops a
  /// byte-order mark at the start of a string, which one case is about.
  private struct File: Decodable {
    struct Question: Decodable {
      let id: String
      let choices: [String]
      let multiSelect: Bool
      let locked: Bool
    }
    struct Draft: Decodable {
      let choices: [String]
      let text: String
      let skipped: Bool
    }
    struct Expected: Decodable {
      let answers: [String: String?]
      let settles: [String: Bool]
      let ready: Bool
    }
    struct Case: Decodable {
      let name: String
      let questions: [Question]
      let drafts: [String: Draft]
      let expected: Expected
    }
    let cases: [Case]
  }

  /// A choice as Hermes wrote it, as the card is given it: the services
  /// send the core's `hermesClarifyBareChoice` of it, which takes the
  /// "(Recommended)" label off once, trimmed as Dart's `trim()` trims.
  static func sent(_ choice: String) -> String {
    let trimmed = choice.trimmingCharacters(in: HermesClarifyDraft.whitespace)
    let label = "(Recommended)"
    guard trimmed.lowercased().hasSuffix(label.lowercased()) else { return trimmed }
    return String(trimmed.dropLast(label.count)).trimmingCharacters(in: HermesClarifyDraft.whitespace)
  }

  func testTheCoresCasesHold() throws {
    let cases = try JSONDecoder().decode(File.self, from: Data(contentsOf: Self.fixture)).cases
    XCTAssertEqual(cases.count, 23)
    for testCase in cases {
      let name = testCase.name
      let questions = testCase.questions.map {
        ChatApprovalModel.ClarifyQuestion(
          id: $0.id, text: $0.id,
          choices: $0.choices.map { .init(value: Self.sent($0), label: $0, recommended: false) },
          multiSelect: $0.multiSelect, locked: $0.locked, lockedAnswer: nil)
      }
      let drafts = testCase.drafts.mapValues {
        HermesClarifyDraft(choices: $0.choices.map(Self.sent), text: $0.text, skipped: $0.skipped)
      }
      let answers = HermesClarifyDraft.answers(questions, drafts)
      let sent = Dictionary(uniqueKeysWithValues: answers.map { ($0.questionId, $0.answer) })
      XCTAssertEqual(sent, testCase.expected.answers, name)
      XCTAssertEqual(answers.map(\.questionId), questions.filter { !$0.locked }.map(\.id), "\(name): in order")
      let settles = Dictionary(
        uniqueKeysWithValues: questions.filter { !$0.locked }.map {
          ($0.id, (drafts[$0.id] ?? HermesClarifyDraft()).settles(multiSelect: $0.multiSelect))
        })
      XCTAssertEqual(settles, testCase.expected.settles, name)
      XCTAssertEqual(HermesClarifyDraft.ready(questions, drafts), testCase.expected.ready, name)
    }
  }

  /// Rows are picked as rows: Hermes can offer `Teal` and `Teal
  /// (Recommended)` in one question, which the services both send as `Teal`,
  /// and Flutter's form toggles each by the choice as Hermes wrote it.
  func testTwoRowsSentWithOneValueArePickedApart() {
    // Several: in the order picked, each its own.
    XCTAssertEqual(HermesClarifyDraft.picking([], 0, multiSelect: true), [0])
    XCTAssertEqual(HermesClarifyDraft.picking([0], 1, multiSelect: true), [0, 1])
    XCTAssertEqual(HermesClarifyDraft.picking([0, 1], 0, multiSelect: true), [1])
    // One: the row tapped, or none when it was the one picked.
    XCTAssertEqual(HermesClarifyDraft.picking([0], 1, multiSelect: false), [1])
    XCTAssertEqual(HermesClarifyDraft.picking([1], 1, multiSelect: false), [])
  }

  /// Typing replaces a single-select question's choice only with words
  /// Dart's `trim()` leaves, as Flutter's form has it: a pasted byte-order
  /// mark keeps the choice, a zero-width space replaces it.
  func testTypingReplacesAChoiceOnlyWithWordsTheTrimLeaves() {
    XCTAssertTrue(HermesClarifyDraft.typingReplacesChoice("Violet", multiSelect: false))
    XCTAssertTrue(HermesClarifyDraft.typingReplacesChoice("\u{200B}", multiSelect: false))
    XCTAssertFalse(HermesClarifyDraft.typingReplacesChoice("\u{FEFF}", multiSelect: false))
    XCTAssertFalse(HermesClarifyDraft.typingReplacesChoice(" \u{3000}", multiSelect: false))
    XCTAssertFalse(HermesClarifyDraft.typingReplacesChoice("Violet", multiSelect: true))
  }
}
