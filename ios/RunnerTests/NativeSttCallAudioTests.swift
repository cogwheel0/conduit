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
    // A language, a format, a converter or buffers that SpeechAnalyzer doesn't have.
    for code in [1, 9, 10, 11] {
      XCTAssertEqual(NativeSttRecognitionFailed.code(of: bridge(code)), "IOS_SPEECH_FAILED")
    }
    // Speech recognition or the microphone is not allowed, as either recognizer says it.
    for code in [2, 5, 7, 8] {
      XCTAssertNil(NativeSttRecognitionFailed.code(of: bridge(code)))
    }
  }

  func testOnlyNoSpeechIsSilence() {
    let error = { NSError(domain: "kAFAssistantErrorDomain", code: $0) }
    XCTAssertTrue(SFSpeechNativeSttSession.isSilence(error(1110)))
    XCTAssertFalse(SFSpeechNativeSttSession.isSilence(error(1101)))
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
