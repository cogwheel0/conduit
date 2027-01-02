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
}
