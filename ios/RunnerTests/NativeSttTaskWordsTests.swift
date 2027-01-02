import AVFoundation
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

  /// The request of the input that is gone fails, while the next one has no format yet.
  func testTheEndOfATaskIsNotToldOnceTheNextInputHasItsOwn() {
    let end = NativeSttTaskEnd()
    var told: [String] = []
    end.input(isMoving: true)
    end.reached { told.append("old") }
    XCTAssertEqual(told, [])
    end.startedNext()
    end.input(isMoving: false)
    XCTAssertEqual(told, [])
    end.reached { told.append("new") }
    XCTAssertEqual(told, ["new"])
  }

  /// A change that the engine ran through: nothing else would listen on.
  func testTheEndOfATaskIsToldWhereTheSameInputGoesOn() {
    let end = NativeSttTaskEnd()
    var told = 0
    end.input(isMoving: true)
    end.reached { told += 1 }
    end.input(isMoving: false)
    end.input(isMoving: true)
    end.input(isMoving: false)
    XCTAssertEqual(told, 1)
  }

  /// "Done" closes the way for audio: all of it has to be out by then.
  func testTheRecordingIsClosedOnlyOnceItsLastInputIsOut() throws {
    let log = Log()
    let isClosing = DispatchSemaphore(value: 0), mayClose = DispatchSemaphore(value: 0)
    let audio = NativeSttSavedAudio { _ in
      SavedInput {
        isClosing.signal()
        mayClose.wait()
        log.add("audio")
      }
    }
    _ = try audio.beginInput(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!)
    let all = DispatchGroup()
    DispatchQueue.global().async(group: all) { audio.endInput() }
    isClosing.wait()
    let closed = DispatchSemaphore(value: 0)
    DispatchQueue.global().async(group: all) {
      audio.close()
      log.add("done")
      closed.signal()
    }
    // Long enough for a close that doesn't wait.
    _ = closed.wait(timeout: .now() + 0.1)
    mayClose.signal()
    XCTAssertEqual(all.wait(timeout: .now() + 5), .success)
    XCTAssertEqual(log.lines, ["audio", "done"])
    XCTAssertNil(try audio.beginInput(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!))
  }
}

private final class SavedInput: NativeSttSavedInput {
  private let onClose: () -> Void
  init(onClose: @escaping () -> Void) { self.onClose = onClose }
  func append(_ source: AVAudioPCMBuffer) {}
  func close() { onClose() }
}

private final class Log {
  private let lock = NSLock()
  private var all: [String] = []
  var lines: [String] { lock.withLock { all } }
  func add(_ line: String) { lock.withLock { all.append(line) } }
}
