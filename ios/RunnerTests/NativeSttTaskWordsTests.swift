import XCTest

@testable import Runner

/// What SFSpeechRecognizer's tasks recognised, told once and whole.
final class NativeSttTaskWordsTests: XCTestCase {
  func testADictationKeepsWhatEarlierRecognitionTasksHeard() {
    var finished = NativeSttFinishedTasks()
    XCTAssertEqual(finished.text(with: "Two herons"), "Two herons")
    finished.add("Two herons")
    finished.add("")
    XCTAssertEqual(finished.text(with: "and"), "Two herons and")
    XCTAssertEqual(finished.text(with: "and an egret"), "Two herons and an egret")
    finished.add("and an egret")
    XCTAssertEqual(finished.text(with: ""), "Two herons and an egret")
  }

  func testACallTellsWhatCameSinceTheLastFinal() {
    var words = NativeSttTaskWords(accumulates: false)
    XCTAssertEqual(words.recognised("Two herons"), "Two herons")
    words.commit()
    XCTAssertEqual(words.pending, "")
    XCTAssertNil(words.recognised("Two herons"))
    XCTAssertEqual(words.recognised("Two herons, and an egret"), "and an egret")
  }

  /// A final is a turn of its own: half a question must not be sent.
  func testInACallAnUnfinishedSentenceGoesOnWithTheNextInput() {
    var words = NativeSttTaskWords(accumulates: false)
    _ = words.recognised("Hello")
    words.commit()
    XCTAssertEqual(words.recognised("Hello what is the weather in"), "what is the weather in")
    words.loseInput()
    // A second try to open the next input.
    words.loseInput()
    XCTAssertEqual(words.pending, "what is the weather in")

    XCTAssertEqual(words.recognised("Hamburg"), "what is the weather in Hamburg")
    XCTAssertEqual(words.recognised("Hamburg tomorrow"), "what is the weather in Hamburg tomorrow")
    words.commit()
    XCTAssertEqual(words.recognised("Hamburg tomorrow and on Sunday"), "and on Sunday")
  }

  func testInACallNothingIsLeftOfWordsThatWereFinal() {
    var words = NativeSttTaskWords(accumulates: false)
    _ = words.recognised("Two herons")
    words.commit()
    words.loseInput()
    XCTAssertEqual(words.pending, "")
    XCTAssertEqual(words.recognised("Two herons"), "Two herons")
  }

  func testADictationIsWholeOverTheInputsItWentThrough() {
    var words = NativeSttTaskWords(accumulates: true)
    _ = words.recognised("Two herons")
    words.commit()
    _ = words.recognised("Two herons and")
    words.loseInput()
    words.loseInput()
    XCTAssertEqual(words.pending, "Two herons and")
    XCTAssertEqual(words.recognised("an egret"), "Two herons and an egret")
    words.commit()
    words.loseInput()
    XCTAssertEqual(words.pending, "")
    XCTAssertEqual(words.recognised("flew"), "Two herons and an egret flew")
  }
}
