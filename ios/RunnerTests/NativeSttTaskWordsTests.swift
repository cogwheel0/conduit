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
    words.endTask()
    // A second try to open the next input.
    words.endTask()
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
    words.endTask()
    XCTAssertEqual(words.pending, "")
    XCTAssertEqual(words.recognised("Two herons"), "Two herons")
  }

  func testADictationIsWholeOverTheInputsItWentThrough() {
    var words = NativeSttTaskWords(accumulates: true)
    _ = words.recognised("Two herons")
    words.commit()
    _ = words.recognised("Two herons and")
    words.endTask()
    words.endTask()
    XCTAssertEqual(words.pending, "Two herons and")
    XCTAssertEqual(words.recognised("an egret"), "Two herons and an egret")
    words.commit()
    words.endTask()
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
    // The close waits for the input, or is through without.
    let waitsOrIsDone = DispatchSemaphore(value: 0)
    let audio = NativeSttSavedAudio(
      makeInput: { _ in
        SavedInput {
          isClosing.signal()
          mayClose.wait()
          log.add("audio")
        }
      },
      onWait: { waitsOrIsDone.signal() }
    )
    _ = try audio.beginInput(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!)
    let all = DispatchGroup()
    DispatchQueue.global().async(group: all) { audio.endInput() }
    isClosing.wait()
    DispatchQueue.global().async(group: all) {
      audio.close()
      log.add("done")
      waitsOrIsDone.signal()
    }
    waitsOrIsDone.wait()
    mayClose.signal()
    all.wait()
    XCTAssertEqual(log.lines, ["audio", "done"])
    XCTAssertNil(try audio.beginInput(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!))
  }

  /// Its words went out after a silence, then its own end came: the next sentence is heard.
  func testACallHearsOnAfterATaskWhoseWordsAreOutAlready() {
    let call = Recognizer(accumulates: false)
    call.hears("Hm")
    call.silence()
    call.ends("Hm")
    call.hears("What is the weather")
    call.ends("What is the weather")
    XCTAssertEqual(call.finals, ["Hm", "What is the weather"])
    XCTAssertTrue(call.listens)
  }

  func testACallHearsTheSameAnswerTwice() {
    let call = Recognizer(accumulates: false)
    call.ends("Yes")
    call.hears("Yes")
    call.ends("Yes")
    call.ends("Yes, please")
    XCTAssertEqual(call.finals, ["Yes", "Yes", "Yes, please"])
  }

  /// A recognizer can take its text back as it ends.
  func testWordsOfATaskThatEndsEmptyStayToBeTold() {
    for accumulates in [false, true] {
      let session = Recognizer(accumulates: accumulates)
      session.hears("Two herons")
      session.ends("")
      XCTAssertEqual(session.finals, [])
      session.hears("flew")
      session.silence()
      XCTAssertEqual(session.finals, ["Two herons flew"])
      XCTAssertTrue(session.listens)
    }
  }

  /// The words went out after a silence. The task's own end adds the full stop.
  func testADictationHasThePunctuationThatATaskEndsWith() {
    let dictation = Recognizer(accumulates: true)
    dictation.hears("Two herons")
    dictation.silence()
    dictation.ends("Two herons.")
    XCTAssertEqual(dictation.finals, ["Two herons", "Two herons."])
    dictation.ends("They flew.")
    XCTAssertEqual(dictation.finals.last, "Two herons. They flew.")
  }

  func testACallSendsNoFullStopByItself() {
    let call = Recognizer(accumulates: false)
    call.hears("Two herons")
    call.silence()
    call.ends("Two herons.")
    call.ends("They flew.")
    XCTAssertEqual(call.finals, ["Two herons", "They flew."])
    XCTAssertTrue(call.listens)
  }

  func testATaskThatEndsAsItsWordsWentOutTellsNothingAgain() {
    let dictation = Recognizer(accumulates: true)
    dictation.hears("Two herons.")
    dictation.silence()
    dictation.ends("Two herons.")
    XCTAssertEqual(dictation.finals, ["Two herons."])
  }

  /// The listen ends, which the call answers by listening again a few times.
  func testACallIsToldOfATaskThatHeardNobody() {
    let call = Recognizer(accumulates: false)
    call.ends("Hello")
    call.ends("")
    XCTAssertTrue(call.isOver)
    XCTAssertEqual(call.finals, ["Hello"])
  }

  func testADictationListensOnThroughATaskThatHeardNobody() {
    let dictation = Recognizer(accumulates: true)
    dictation.ends("")
    dictation.ends("Two herons")
    dictation.ends("")
    dictation.ends("flew")
    XCTAssertEqual(dictation.finals, ["Two herons", "Two herons flew"])
    XCTAssertTrue(dictation.listens)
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

/// Stands for SFSpeechRecognizer and the session over it: a task that is over hears
/// nothing, until the next one is started.
private final class Recognizer {
  private var words: NativeSttTaskWords
  private(set) var finals: [String] = []
  private(set) var listens = true
  private(set) var isOver = false

  init(accumulates: Bool) { words = NativeSttTaskWords(accumulates: accumulates) }

  func hears(_ text: String) { take(text, isFinal: false) }
  func ends(_ text: String) { take(text, isFinal: true) }

  /// What is pending goes out after a while in which nobody speaks.
  func silence() {
    finals.append(words.pending)
    words.commit()
  }

  private func take(_ text: String, isFinal: Bool) {
    guard listens else { return }
    if isFinal { listens = false }
    for step in words.take(text, isFinal: isFinal) {
      switch step {
      case .tell(let text, isFinal: true): finals.append(text)
      case .tell: break
      case .startNextTask: listens = true
      case .heardNothing: isOver = true
      }
    }
  }
}
