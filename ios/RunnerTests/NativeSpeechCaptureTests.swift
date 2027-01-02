import AVFoundation
import XCTest

@testable import Runner

/// A recognizer's microphone whose input changes, as when a car takes the call over
/// (#3783). The engines are stand-ins: nothing here opens a microphone.
final class NativeSpeechCaptureTests: XCTestCase {
  private let center = NotificationCenter()
  private let queue = DispatchQueue(label: "speech-capture-tests")
  private var engines: [TestEngine] = []

  /// What the next engines do; the last one stays.
  private var inputs: [TestEngine.Input] = [.init(rate: 48_000)]
  private var sinks: [(rate: Double, again: Bool)] = []
  private var heard: [Double] = []
  private var failures: [Error] = []
  private var onFailure: () -> Void = {}

  private lazy var capture = NativeSpeechCapture(
    notificationCenter: center,
    retryDelays: [0, 0, 0],
    queue: queue,
    makeEngine: { [unowned self] in
      // Never two at once.
      XCTAssertFalse(engines.contains { $0.isRunning || $0.tap != nil })
      let engine = TestEngine(inputs.count > 1 ? inputs.removeFirst() : inputs[0])
      engines.append(engine)
      return engine
    },
    makeSink: { [unowned self] format, again in
      sinks.append((format.sampleRate, again))
      return { [unowned self] buffer in heard.append(buffer.format.sampleRate) }
    },
    onFailure: { [unowned self] error in
      failures.append(error)
      onFailure()
    }
  )

  func testAnotherInputGoesOnWithANewEngineInItsFormat() throws {
    inputs = [.init(rate: 48_000), .init(rate: 16_000)]
    XCTAssertEqual(try capture.open().sampleRate, 48_000)
    try capture.start()
    engines[0].hear()

    engines[0].isRunning = false
    change(engines[0])

    XCTAssertEqual(engines.count, 2)
    XCTAssertTrue(engines[1].isRunning)
    engines[1].hear()
    XCTAssertEqual(heard, [48_000, 16_000])
    XCTAssertEqual(sinks.map(\.again), [false, true])
    XCTAssertTrue(failures.isEmpty)
  }

  func testAnInputThatChangedBeforeTheStartIsReadAnew() throws {
    _ = try capture.open()
    engines[0].input = .init(rate: 16_000)
    try capture.start()
    XCTAssertEqual(sinks.map(\.rate), [16_000])
  }

  func testAChangeThatLeavesTheInputAsItIsStartsNothing() throws {
    try capture.start()
    change(engines[0])
    XCTAssertEqual(engines.count, 1)

    engines[0].input = .init(rate: 16_000)
    change(engines[0])
    XCTAssertEqual(engines.count, 2)
    // What the one before still says is not about this one.
    change(engines[0])
    XCTAssertEqual(engines.count, 2)
  }

  func testNothingStartsOnceItIsStopped() throws {
    try capture.start()
    let engine = engines[0]
    engine.isRunning = false
    // The change is on its way as the call ends.
    queue.suspend()
    center.post(name: .AVAudioEngineConfigurationChange, object: engine)
    capture.stop()
    capture.audioActivated()
    queue.resume()
    change(engine)

    XCTAssertEqual(engines.count, 1)
    XCTAssertNil(engine.tap)
    XCTAssertThrowsError(try capture.start())
    XCTAssertTrue(failures.isEmpty)
  }

  func testAnInputWithoutAFormatYetIsTriedAgain() throws {
    inputs = [.init(rate: 48_000), .init(rate: 0), .init(rate: 16_000, refuses: true), .init(rate: 16_000)]
    try capture.start()
    let started = expectation(description: "started")
    TestEngine.onStart = { started.fulfill() }
    defer { TestEngine.onStart = {} }
    engines[0].isRunning = false
    change(engines[0])
    wait(for: [started], timeout: 5)
    queue.sync {}

    XCTAssertEqual(engines.count, 4)
    XCTAssertTrue(engines[3].isRunning)
    XCTAssertTrue(failures.isEmpty)
  }

  func testAnInputThatNeverComesIsSaidOnce() throws {
    inputs = [.init(rate: 48_000), .init(rate: 0)]
    try capture.start()
    let failed = expectation(description: "failed")
    onFailure = { failed.fulfill() }
    engines[0].isRunning = false
    change(engines[0])
    wait(for: [failed], timeout: 5)
    queue.sync {}

    XCTAssertEqual(engines.count, 5)
    XCTAssertEqual(failures.count, 1)
    XCTAssertThrowsError(try capture.start())
  }

  func testAnInputThatNeverSettlesIsSaidOnce() throws {
    try capture.start()
    for _ in 0...NativeSpeechCapture.mostChanges {
      engines.last?.isRunning = false
      change(engines.last!)
    }
    XCTAssertEqual(failures.count, 1)
    XCTAssertEqual(engines.count, NativeSpeechCapture.mostChanges + 1)
    XCTAssertFalse(engines.last!.isRunning)
  }

  func testAudioThatIsActivatedLateIsHeardByANewEngine() throws {
    capture.audioActivated()
    queue.sync {}
    XCTAssertTrue(engines.isEmpty)

    try capture.start()
    capture.audioActivated()
    queue.sync {}
    XCTAssertEqual(engines.count, 2)
    XCTAssertTrue(engines[1].isRunning)
  }

  func testAStartThatFailsLeavesNothingOpen() {
    inputs = [.init(rate: 48_000, refuses: true)]
    XCTAssertThrowsError(try capture.start())
    XCTAssertNil(engines[0].tap)
    change(engines[0])
    XCTAssertEqual(engines.count, 1)
    XCTAssertTrue(failures.isEmpty)
  }

  private func change(_ engine: TestEngine) {
    center.post(name: .AVAudioEngineConfigurationChange, object: engine)
    queue.sync {}
  }
}

private final class TestEngine: NativeSpeechEngine {
  struct Input {
    var rate: Double
    var refuses = false
  }

  static var onStart: () -> Void = {}

  var input: Input
  var isRunning = false
  var tap: ((AVAudioPCMBuffer) -> Void)?
  private var format: AVAudioFormat?

  init(_ input: Input) { self.input = input }

  var changesOf: AnyObject { self }

  func inputFormat() -> AVAudioFormat {
    var stream = AudioStreamBasicDescription(
      mSampleRate: input.rate,
      mFormatID: kAudioFormatLinearPCM,
      mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
      mBytesPerPacket: 4,
      mFramesPerPacket: 1,
      mBytesPerFrame: 4,
      mChannelsPerFrame: 1,
      mBitsPerChannel: 32,
      mReserved: 0
    )
    return AVAudioFormat(streamDescription: &stream)!
  }

  func start(
    format: AVAudioFormat,
    onBuffer: @escaping (AVAudioPCMBuffer) -> Void
  ) throws {
    tap = onBuffer
    self.format = format
    if input.refuses { throw NSError(domain: "TestEngine", code: 1) }
    isRunning = true
    Self.onStart()
  }

  func stop() {
    tap = nil
    isRunning = false
  }

  func hear() {
    tap?(AVAudioPCMBuffer(pcmFormat: format!, frameCapacity: 1)!)
  }
}
