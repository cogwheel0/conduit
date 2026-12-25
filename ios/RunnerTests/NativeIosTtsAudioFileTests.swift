import AVFoundation
import Flutter
import XCTest

@testable import Runner

/// When a sentence rendered to a file is whole. The synthesizer is not started:
/// the buffers and its word that it is done are given by hand, in the orders
/// systems send them.
@MainActor
final class NativeIosTtsAudioFileTests: XCTestCase {
  private var results: [Any?] = []
  private let format = AVAudioFormat(standardFormatWithSampleRate: 22050, channels: 1)!

  private func makeFile(_ done: XCTestExpectation) -> NativeIosTtsAudioFile {
    NativeIosTtsAudioFile(utterance: AVSpeechUtterance(string: "Two herons.")) { [self] value in
      results.append(value)
      if let path = (value as? [String: Any])?["path"] as? String {
        addTeardownBlock { try? FileManager.default.removeItem(atPath: path) }
      }
      done.fulfill()
    }
  }

  private func buffer(seconds: Double) throws -> AVAudioPCMBuffer {
    let frames = AVAudioFrameCount(seconds * format.sampleRate)
    let buffer = try XCTUnwrap(
      AVAudioPCMBuffer(pcmFormat: format, frameCapacity: max(frames, 1)))
    buffer.frameLength = frames
    return buffer
  }

  private func milliseconds() throws -> Double {
    try XCTUnwrap((results.first as? [String: Any])?["durationMs"] as? Double)
  }

  func testEndsWithoutAnEndMarkOnceTheSynthesizerIsDone() async throws {
    let done = expectation(description: "done")
    let file = makeFile(done)
    file.append(try buffer(seconds: 1))
    file.append(try buffer(seconds: 0.5))
    XCTAssertTrue(results.isEmpty)
    file.noteSpeechEnded()
    await fulfillment(of: [done], timeout: 5)
    XCTAssertEqual(try milliseconds(), 1500, accuracy: 1)
  }

  func testWaitsForBuffersThatComeAfterTheSynthesizerIsDone() async throws {
    let done = expectation(description: "done")
    let file = makeFile(done)
    file.append(try buffer(seconds: 1))
    file.noteSpeechEnded()
    file.append(try buffer(seconds: 1))
    file.append(try buffer(seconds: 1))
    await fulfillment(of: [done], timeout: 5)
    XCTAssertEqual(try milliseconds(), 3000, accuracy: 1)
  }

  func testAnEndMarkEndsItAtOnceAndOnlyOnce() async throws {
    let done = expectation(description: "done")
    done.assertForOverFulfill = true
    let file = makeFile(done)
    file.append(try buffer(seconds: 1))
    file.append(try buffer(seconds: 0))
    XCTAssertEqual(results.count, 1)
    file.noteSpeechEnded()
    file.append(try buffer(seconds: 1))
    await fulfillment(of: [done], timeout: 5)
    XCTAssertEqual(try milliseconds(), 1000, accuracy: 1)
  }

  func testSpeechWithoutAnySoundFails() async throws {
    let done = expectation(description: "done")
    let file = makeFile(done)
    file.noteSpeechEnded()
    await fulfillment(of: [done], timeout: 5)
    XCTAssertEqual((results.first as? FlutterError)?.code, "SYNTHESIS_FAILED")
  }
}
