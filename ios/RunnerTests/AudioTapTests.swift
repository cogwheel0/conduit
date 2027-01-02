import AVFoundation
import XCTest

@testable import Runner

final class AudioTapTests: XCTestCase {
  /// An engine that renders by hand and has no device: nothing here opens a microphone.
  func testATapThatIsRefusedThrowsAndTheAppGoesOn() throws {
    guard #available(iOS 27.0, macOS 27.0, *) else {
      throw XCTSkip("Before iOS 27 this ends the app")
    }
    let engine = AVAudioEngine()
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
    try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
    let source = AVAudioSourceNode(format: format) { _, _, _, _ in noErr }
    engine.attach(source)
    engine.connect(source, to: engine.mainMixerNode, format: format)
    let heard = expectation(description: "audio")
    heard.assertForOverFulfill = false
    try source.tap(format: nil) { _, _ in heard.fulfill() }

    // A node takes one tap only.
    XCTAssertThrowsError(try source.tap(format: nil) { _, _ in })

    // The first one goes on.
    try engine.start()
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096))
    for _ in 0..<12 { _ = try engine.renderOffline(4096, to: buffer) }
    wait(for: [heard], timeout: 5)
    engine.stop()
  }

  /// A realtime call's microphone: the input has another format after a route change, in the
  /// middle of one tap, too. What is heard stays as long and as loud.
  func testACallsMicrophoneFollowsTheFormatOfEachBuffer() throws {
    let wire = try XCTUnwrap(
      AVAudioFormat(
        commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true))
    let converter = RealtimeInputConverter(to: wire)
    for (rate, channels) in [(48_000.0, 1), (16_000, 1), (44_100, 2), (48_000, 1)] {
      let format = try XCTUnwrap(
        AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels)))
      var samples: [Int16] = []
      // Half a second of 440 Hz at half the level, in buffers of a tap's size.
      for start in stride(from: 0, to: Int(rate / 2), by: 1024) {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        buffer.frameLength = 1024
        for channel in 0..<channels {
          let data = try XCTUnwrap(buffer.floatChannelData?[channel])
          for frame in 0..<1024 {
            data[frame] = 0.5 * Float(sin(2 * .pi * 440 * Double(start + frame) / rate))
          }
        }
        samples += try XCTUnwrap(converter.samples(of: buffer))
      }
      let about = "\(rate) Hz, \(channels) channels"
      XCTAssertEqual(Double(samples.count), 12_000, accuracy: 800, about)
      XCTAssertEqual(Double(samples.map(abs).max() ?? 0), 16_384, accuracy: 1_000, about)
    }
  }
}
