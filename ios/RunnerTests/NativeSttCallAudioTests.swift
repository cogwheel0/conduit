import XCTest

@testable import Runner

/// When a call's recognizer may open the microphone (#1725).
final class NativeSttCallAudioTests: XCTestCase {
  func testRecognizerOpensTheMicrophoneOnlyOnceCallKitHasActivatedAudio() async throws {
    let owner = NativeResponseWaitCaptureOwner(lifecycle: NativeSttLifecycleState())
    let recognizer = TestRecognizerSession()
    let start = Task {
      try await recognizer.start { ready in
        await owner.waitForCallKitAudio(ready, timeoutNanoseconds: 5_000_000_000)
      }
    }
    await recognizer.prepared.wait()

    let startedEarly = await recognizer.captureStarted.wait(timeoutNanoseconds: 100_000_000)
    XCTAssertFalse(startedEarly)

    owner.callKitDidActivate()
    try await start.value
    XCTAssertTrue(recognizer.captureStarted.isCompleted)
  }

  func testRecognizerDoesNotWaitWhileTheCallsAudioIsActive() async throws {
    let owner = NativeResponseWaitCaptureOwner(lifecycle: NativeSttLifecycleState())
    owner.callKitDidActivate()
    let recognizer = TestRecognizerSession()
    let start = Task {
      try await recognizer.start { ready in
        await owner.waitForCallKitAudio(ready, timeoutNanoseconds: 60_000_000_000)
      }
    }

    let started = await recognizer.captureStarted.wait(timeoutNanoseconds: 5_000_000_000)
    XCTAssertTrue(started)
    recognizer.callAudioReady.complete()
    try await start.value
  }

  func testRecognizerStartsAnywayWhenCallKitNeverActivatesAudio() async throws {
    let owner = NativeResponseWaitCaptureOwner(lifecycle: NativeSttLifecycleState())
    let recognizer = TestRecognizerSession()

    try await recognizer.start { ready in
      await owner.waitForCallKitAudio(ready, timeoutNanoseconds: 20_000_000)
    }

    XCTAssertTrue(recognizer.captureStarted.isCompleted)
  }

  func testWhatTheCoreIsToldOfAStartThatFailed() {
    let bridge = { NSError(domain: "NativeSttBridge", code: $0) }
    XCTAssertEqual(
      NativeSttRecognitionFailed.code(of: NativeSttRecognizerUnavailable()), "IOS_SPEECH_UNAVAILABLE")
    XCTAssertEqual(NativeSttRecognitionFailed.code(of: bridge(6)), "IOS_SPEECH_FAILED")
    XCTAssertEqual(
      NativeSttRecognitionFailed.code(of: NSError(domain: "com.apple.coreaudio.avfaudio", code: -10868)),
      "IOS_SPEECH_FAILED")
    // Speech recognition or the microphone is not allowed.
    XCTAssertNil(NativeSttRecognitionFailed.code(of: bridge(2)))
    XCTAssertNil(NativeSttRecognitionFailed.code(of: bridge(7)))
  }

  func testOnlyNoSpeechIsSilence() {
    let error = { NSError(domain: "kAFAssistantErrorDomain", code: $0) }
    XCTAssertTrue(SFSpeechNativeSttSession.isSilence(error(1110)))
    XCTAssertFalse(SFSpeechNativeSttSession.isSilence(error(1101)))
  }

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
}

private final class TestRecognizerSession: NativeSttRecognizerSession {
  let startupCompletion = NativeSttShutdownCompletion()
  let callAudioReady = NativeSttShutdownCompletion()
  let prepared = NativeSttShutdownCompletion()
  let captureStarted = NativeSttShutdownCompletion()

  func prepare() async throws { prepared.complete() }
  func startCapture(_ preparation: Void) async throws { captureStarted.complete() }
  func stop() async { callAudioReady.complete() }
}
