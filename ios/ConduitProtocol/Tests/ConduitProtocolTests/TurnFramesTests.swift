import XCTest

@testable import ConduitProtocol

/// `TurnFrames` against the cases the host's own test checks it sends
/// (`packages/conduit_protocol/test/fixtures/turn_frames.json`, read by
/// `packages/conduit_services/test/turn_frames_test.dart`).
final class TurnFramesTests: XCTestCase {
  static let fixture = Goldens.directory
    .deletingLastPathComponent()  // conduit_protocol
    .appendingPathComponent("test/fixtures/turn_frames.json")

  private static func blocks(_ value: Any?) throws -> [MessageBlockDto] {
    let data = try JSONSerialization.data(withJSONObject: value ?? [])
    return try JSONDecoder().decode([MessageBlockDto].self, from: data)
  }

  private static func decode<T: Decodable>(_ type: T.Type, _ value: Any?) throws -> T {
    let data = try JSONSerialization.data(withJSONObject: value ?? [:])
    return try JSONDecoder().decode(T.self, from: data)
  }

  func testTheSharedCases() throws {
    let file = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixture))
    let cases = try XCTUnwrap((file as? [String: Any])?["cases"] as? [[String: Any]])
    XCTAssertGreaterThan(cases.count, 5, "only \(cases.count) cases")
    for testCase in cases {
      let name = testCase["name"] as? String ?? "?"
      var frames = TurnFrames()
      for step in try XCTUnwrap(testCase["steps"] as? [[String: Any]]) {
        let event = try XCTUnwrap(step["event"] as? String)
        let id = step["messageId"] as? String ?? ""
        switch event {
        case "turn.delta":
          let append = try Self.decode(TextAppend.self, step["wire"])
          let outcome = frames.apply(
            TurnDelta(chatId: "chat-kettle", messageId: id, text: "", append: append))
          XCTAssertEqual(outcome, .applied, name)
          let held = try XCTUnwrap((step["held"] ?? step["whole"]) as? String, name)
          XCTAssertEqual(frames.text(id), held, name)
          XCTAssertEqual(frames.textLength(id), held.utf16.count, name)
        case "turn.blocks":
          let change = try Self.decode(BlocksChange.self, step["wire"])
          let outcome = frames.apply(
            TurnBlocks(chatId: "chat-kettle", messageId: id, change: change))
          XCTAssertEqual(outcome, .applied, name)
          XCTAssertEqual(frames.blocks(id), try Self.blocks(step["whole"]), name)
        case "turn.started":
          frames.forget([id] + (step["companionIds"] as? [String] ?? []))
        default:
          // The host forgets; the client's next frame is a reset it takes.
          break
        }
      }
    }
  }

  func testWholeFramesAreHeldAsTheyCome() {
    var frames = TurnFrames()
    XCTAssertEqual(
      frames.apply(TurnDelta(chatId: "c", messageId: "a", text: "Whole kettle")), .applied)
    XCTAssertEqual(frames.text("a"), "Whole kettle")
    let block = MessageBlockDto(kind: .text, markdown: "Whole kettle")
    XCTAssertEqual(
      frames.apply(TurnBlocks(chatId: "c", messageId: "a", blocks: [block])), .applied)
    XCTAssertEqual(frames.blocks("a"), [block])
  }

  func testAFrameThatDoesNotContinueWhatIsHeldIsRefusedUntilAReset() {
    var frames = TurnFrames()
    func delta(_ offset: Int, _ text: String) -> TurnFrames.Outcome {
      frames.apply(
        TurnDelta(
          chatId: "c", messageId: "a", text: "", append: TextAppend(offset: offset, text: text)))
    }
    // Holding nothing, only a reset applies.
    XCTAssertEqual(delta(3, "pot"), .outOfStep)
    XCTAssertEqual(delta(0, "Tea"), .applied)
    // A gap, then a frame that would have fitted before it: both refused.
    XCTAssertEqual(delta(5, " pot"), .outOfStep)
    XCTAssertNil(frames.text("a"))
    XCTAssertEqual(delta(3, " pot"), .outOfStep)
    XCTAssertEqual(delta(0, "Tea pot"), .applied)
    XCTAssertEqual(delta(7, "s"), .applied)
    XCTAssertEqual(frames.text("a"), "Tea pots")
    // A cut names how much is held, which must match too.
    func cut(_ offset: Int, _ text: String, held: Int) -> TurnFrames.Outcome {
      frames.apply(
        TurnDelta(
          chatId: "c", messageId: "a", text: "",
          append: TextAppend(offset: offset, text: text, held: held)))
    }
    XCTAssertEqual(cut(4, "cup", held: 9), .outOfStep)
    XCTAssertEqual(delta(0, "Tea pots"), .applied)
    XCTAssertEqual(cut(9, "!", held: 8), .outOfStep)
    XCTAssertEqual(delta(0, "Tea pots"), .applied)
    XCTAssertEqual(cut(4, "cup", held: 8), .applied)
    XCTAssertEqual(frames.text("a"), "Tea cup")
    XCTAssertEqual(frames.textLength("a"), 7)
  }

  func testACutKeepsWholeCharactersAndCombiningMarks() {
    var frames = TurnFrames()
    func send(_ append: TextAppend) -> TurnFrames.Outcome {
      frames.apply(TurnDelta(chatId: "c", messageId: "a", text: "", append: append))
    }
    XCTAssertEqual(send(TextAppend(offset: 0, text: "Cafe\u{301} 🫖")), .applied)
    // Cut between the letter and its combining mark: the mark goes, the
    // letter stays.
    XCTAssertEqual(send(TextAppend(offset: 4, text: "s 🍵", held: 8)), .applied)
    XCTAssertEqual(frames.text("a"), "Cafes 🍵")
    XCTAssertEqual(frames.textLength("a"), 8)
    // A cut that would split a surrogate pair is out of step.
    XCTAssertEqual(send(TextAppend(offset: 7, text: "x", held: 8)), .outOfStep)
  }

  /// A frame no host sends, which the decoder still takes: refused, not a
  /// trap on an index before the text's start.
  func testANegativeOffsetIsRefused() {
    var frames = TurnFrames()
    func delta(_ append: TextAppend) -> TurnDelta {
      TurnDelta(chatId: "chat-kettle", messageId: "answer-1", text: "", append: append)
    }
    XCTAssertEqual(frames.apply(delta(TextAppend(offset: 0, text: "Tea"))), .applied)
    XCTAssertEqual(frames.apply(delta(TextAppend(offset: -1, text: "x", held: 3))), .outOfStep)
    XCTAssertNil(frames.text("answer-1"))

    func blocks(_ change: BlocksChange) -> TurnBlocks {
      TurnBlocks(chatId: "chat-kettle", messageId: "answer-1", change: change)
    }
    XCTAssertEqual(
      frames.apply(
        blocks(BlocksChange(from: 0, blocks: [MessageBlockDto(kind: .text, markdown: "Tea")]))),
      .applied)
    XCTAssertEqual(
      frames.apply(
        blocks(BlocksChange(from: 0, grow: TextAppend(offset: -1, text: "x", held: 3)))),
      .outOfStep)
    XCTAssertNil(frames.blocks("answer-1"))
  }

  func testABlocksChangeThatDoesNotFitWhatIsHeldIsRefused() {
    var frames = TurnFrames()
    func change(_ change: BlocksChange) -> TurnFrames.Outcome {
      frames.apply(TurnBlocks(chatId: "c", messageId: "a", change: change))
    }
    let status = MessageBlockDto(kind: .status, summary: "Boiling")
    let text = MessageBlockDto(kind: .text, markdown: "Pour")
    // Holding nothing: only a reset.
    XCTAssertEqual(change(BlocksChange(from: 1, blocks: [text])), .outOfStep)
    XCTAssertEqual(change(BlocksChange(from: 0, blocks: [status, text])), .applied)
    // Past the end of what is held.
    XCTAssertEqual(change(BlocksChange(from: 3, blocks: [])), .outOfStep)
    XCTAssertNil(frames.blocks("a"))
    XCTAssertEqual(change(BlocksChange(from: 0, blocks: [status, text])), .applied)
    // A grow on a block that is not text, or at the wrong length.
    XCTAssertEqual(
      change(BlocksChange(from: 0, grow: TextAppend(offset: 7, text: "!"))), .outOfStep)
    XCTAssertEqual(change(BlocksChange(from: 0, blocks: [status, text])), .applied)
    XCTAssertEqual(
      change(BlocksChange(from: 1, grow: TextAppend(offset: 3, text: "ed"))), .outOfStep)
    XCTAssertEqual(change(BlocksChange(from: 0, blocks: [status, text])), .applied)
    // Growing past the last block held.
    XCTAssertEqual(
      change(BlocksChange(from: 2, grow: TextAppend(offset: 0, text: "x"))), .outOfStep)
    XCTAssertEqual(change(BlocksChange(from: 0, blocks: [status, text])), .applied)
    XCTAssertEqual(
      change(BlocksChange(from: 1, grow: TextAppend(offset: 4, text: " it"))), .applied)
    XCTAssertEqual(
      frames.blocks("a"), [status, MessageBlockDto(kind: .text, markdown: "Pour it")])
  }
}
