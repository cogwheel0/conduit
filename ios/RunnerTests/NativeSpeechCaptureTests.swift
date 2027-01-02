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
  private var sinks: [Double] = []
  private var asked: [Bool] = []
  private var heard: [Double] = []
  private var failures: [Error] = []
  private var onFailure: () -> Void = {}
  private var refusesSink = false
  private var waits: [TimeInterval] = []
  private var moving: [Bool] = []

  private lazy var capture = NativeSpeechCapture(
    notificationCenter: center,
    queue: queue,
    later: { [unowned self] wait, work in
      waits.append(wait)
      queue.asyncAfter(deadline: .now(), execute: work)
    },
    makeEngine: { [unowned self] in
      // Never two at once.
      XCTAssertFalse(engines.contains { $0.isRunning || $0.tap != nil })
      let engine = TestEngine(inputs.count > 1 ? inputs.removeFirst() : inputs[0])
      engines.append(engine)
      return engine
    },
    makeSink: { [unowned self] again in
      asked.append(again)
      return { [unowned self] format in
        if refusesSink { throw NSError(domain: "TestSink", code: 1) }
        sinks.append(format.sampleRate)
        return { [unowned self] buffer in heard.append(buffer.format.sampleRate) }
      }
    },
    onMoving: { [unowned self] in
      moving.append($0)
      silence.input(isMoving: $0)
    },
    onFailure: { [unowned self] error in
      failures.append(error)
      onFailure()
    }
  )

  private var ends: [DispatchWorkItem] = []
  private var silences = 0
  private lazy var silence = NativeSttSilence(
    schedule: { [unowned self] in ends.append($0) },
    onSilence: { [unowned self] in silences += 1 }
  )

  /// The time that words have to go on is over, if it runs.
  private func letTimePass() {
    let due = ends
    ends = []
    due.forEach { $0.perform() }
  }

  /// Half a sentence is not over because its microphone is.
  func testSilenceIsNotCountedUntilTheNextInputGivesAudio() throws {
    inputs = [.init(rate: 48_000), .init(rate: 0), .init(rate: 0), .init(rate: 16_000)]
    try capture.start()
    engines[0].hear()
    drain()
    silence.begin()
    lose(engines[0])
    letTimePass()
    XCTAssertEqual(engines.count, 4)
    // The session takes up its words again as the new engine starts.
    silence.begin()
    letTimePass()
    XCTAssertEqual(silences, 0)

    engines[3].hear()
    drain()
    XCTAssertEqual(silences, 0)
    letTimePass()
    XCTAssertEqual(silences, 1)
  }

  func testSilenceIsNotCountedWhileARunningEngineIsDeaf() throws {
    try capture.start()
    engines[0].hear()
    drain()
    silence.begin()
    change(engines[0])
    letTimePass()
    XCTAssertEqual(silences, 0)
    engines[1].hear()
    drain()
    letTimePass()
    XCTAssertEqual(silences, 1)
  }

  func testWordsThatWereTakenBackLeaveNoSilence() {
    silence.begin()
    silence.cancel()
    silence.input(isMoving: true)
    silence.input(isMoving: false)
    letTimePass()
    XCTAssertEqual(silences, 0)
  }

  /// A car that needs longer than the first wait is not begun with again and again.
  func testEachDeafEngineInARowIsGivenLonger() throws {
    try capture.start()
    for _ in 0..<5 { change(engines.last!) }
    XCTAssertEqual(waits, [1, 2, 4, 4, 4])
    XCTAssertEqual(engines.count, 6)

    engines.last!.hear()
    drain()
    change(engines.last!)
    XCTAssertEqual(waits.last, 1)
  }

  func testAnotherInputGoesOnWithANewEngineInItsFormat() throws {
    inputs = [.init(rate: 48_000), .init(rate: 16_000)]
    try capture.start()
    engines[0].hear()
    lose(engines[0])

    XCTAssertEqual(engines.count, 2)
    XCTAssertTrue(engines[1].isRunning)
    engines[1].hear()
    XCTAssertEqual(heard, [48_000, 16_000])
    XCTAssertEqual(sinks, [48_000, 16_000])
    XCTAssertEqual(asked, [false, true])
    XCTAssertTrue(failures.isEmpty)
  }

  /// iOS can say this after each start with voice processing.
  func testAnEngineThatHearsIsLeftAloneWhateverFormatItNames() throws {
    try capture.start()
    for _ in 0...NativeSpeechCapture.mostChanges {
      engines[0].named = 24_000
      change(engines[0], hears: true)
    }
    XCTAssertEqual(engines.count, 1)
    XCTAssertTrue(engines[0].isRunning)
    XCTAssertEqual(moving.last, false)
    XCTAssertTrue(failures.isEmpty)
  }

  func testAnEngineThatRunsAndHearsNothingMoreIsMadeAnew() throws {
    try capture.start()
    engines[0].hear()
    change(engines[0])
    XCTAssertEqual(engines.count, 2)
    // What the one before still says is not about this one.
    change(engines[0])
    XCTAssertEqual(engines.count, 2)
  }

  func testAtTheLimitAnEngineThatRunsStays() throws {
    try capture.start()
    for _ in 0...NativeSpeechCapture.mostChanges { change(engines.last!) }
    XCTAssertEqual(engines.count, NativeSpeechCapture.mostChanges + 1)
    XCTAssertTrue(engines.last!.isRunning)
    engines.last!.hear()
    XCTAssertEqual(heard.count, 1)
    XCTAssertTrue(failures.isEmpty)
  }

  func testAtTheLimitAnInputThatIsGoneIsSaidOnce() throws {
    try capture.start()
    for _ in 0...NativeSpeechCapture.mostChanges { lose(engines.last!) }
    XCTAssertEqual(failures.count, 1)
    XCTAssertEqual(engines.count, NativeSpeechCapture.mostChanges + 1)
    XCTAssertFalse(engines.last!.isRunning)
  }

  /// The engine that was asked for the format goes on telling the one of then.
  func testTheStartTakesANewEngine() throws {
    inputs = [.init(rate: 48_000), .init(rate: 16_000)]
    XCTAssertEqual(try capture.inputFormat().sampleRate, 48_000)
    XCTAssertFalse(engines[0].isRunning)
    // The call's audio becomes active, late, before the start.
    capture.audioActivated()
    queue.sync {}
    XCTAssertEqual(engines.count, 1)

    try capture.start()
    XCTAssertEqual(engines.count, 2)
    XCTAssertTrue(engines[1].isRunning)
    engines[1].hear()
    XCTAssertEqual(sinks, [16_000])
  }

  func testTheAudioIsTakenInTheFormatItComesIn() throws {
    inputs = [.init(rate: 48_000, gives: 16_000)]
    try capture.start()
    engines[0].hear()
    XCTAssertEqual(sinks, [16_000])
    XCTAssertEqual(heard, [16_000])
  }

  func testAudioInAnotherFormatGetsANewEngineAndNeverTheOldSink() throws {
    try capture.start()
    engines[0].hear()
    engines[0].input.gives = 16_000
    engines[0].hear()
    engines[0].hear()
    queue.sync {}
    XCTAssertEqual(heard, [48_000])
    XCTAssertEqual(engines.count, 2)
    XCTAssertTrue(engines[1].isRunning)
  }

  func testAtTheLimitSilenceIsCountedAgainOnceTheEngineThatStaysGivesAudio() throws {
    try capture.start()
    for _ in 0...NativeSpeechCapture.mostChanges { capture.audioActivated() }
    drain()
    XCTAssertTrue(engines.last!.isRunning)
    engines.last!.hear()
    drain()
    capture.audioActivated()
    drain()
    XCTAssertEqual(moving.last, true)
    engines.last!.hear()
    drain()
    XCTAssertEqual(moving.last, false)
  }

  func testAtTheLimitAudioInAnotherFormatIsSaidOnce() throws {
    try capture.start()
    for _ in 0...NativeSpeechCapture.mostChanges {
      engines.last!.hear()
      engines.last!.input.gives = 16_000
      engines.last!.hear()
      drain()
    }
    XCTAssertEqual(engines.count, NativeSpeechCapture.mostChanges + 1)
    XCTAssertFalse(engines.last!.isRunning)
    XCTAssertEqual(failures.count, 1)
  }

  func testAudioThatCannotBeTakenIsSaidOnce() throws {
    refusesSink = true
    try capture.start()
    engines[0].hear()
    engines[0].hear()
    queue.sync {}
    XCTAssertEqual(failures.count, 1)
    XCTAssertNil(engines[0].tap)
  }

  func testNothingStartsOnceItIsStopped() throws {
    try capture.start()
    let engine = engines[0]
    engine.isRunning = false
    // The change is on its way as the call ends.
    queue.suspend()
    center.post(name: .AVAudioEngineConfigurationChange, object: engine)
    capture.audioActivated()
    capture.stop()
    queue.resume()
    change(engine)

    XCTAssertEqual(engines.count, 1)
    XCTAssertNil(engine.tap)
    XCTAssertThrowsError(try capture.start())
    XCTAssertThrowsError(try capture.inputFormat())
    XCTAssertTrue(failures.isEmpty)
  }

  func testAnInputWithoutAFormatYetIsTriedAgain() throws {
    inputs = [
      .init(rate: 48_000), .init(rate: 0), .init(rate: 16_000, refuses: true), .init(rate: 16_000),
    ]
    try capture.start()
    lose(engines[0])
    drain()

    XCTAssertEqual(engines.count, 4)
    XCTAssertTrue(engines[3].isRunning)
    XCTAssertTrue(failures.isEmpty)
  }

  func testAnInputThatNeverComesIsSaidOnce() throws {
    inputs = [.init(rate: 48_000), .init(rate: 0)]
    try capture.start()
    lose(engines[0])
    drain()

    XCTAssertEqual(engines.count, 5)
    XCTAssertEqual(failures.count, 1)
    XCTAssertThrowsError(try capture.start())
  }

  func testAudioThatIsActivatedLateIsHeardByANewEngine() throws {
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

  private func lose(_ engine: TestEngine) {
    engine.isRunning = false
    change(engine)
  }

  /// [hears]: a buffer comes after the change and before it is looked at again.
  private func change(_ engine: TestEngine, hears: Bool = false) {
    queue.suspend()
    center.post(name: .AVAudioEngineConfigurationChange, object: engine)
    if hears { engine.onAsked = { [unowned engine] in engine.hear() } }
    queue.resume()
    drain()
    engine.onAsked = {}
  }

  /// Lets everything that is due at once run, and what that makes due.
  private func drain() {
    for _ in 0..<8 {
      let done = expectation(description: "drained")
      queue.asyncAfter(deadline: .now()) { done.fulfill() }
      wait(for: [done], timeout: 5)
    }
  }
}

/// It goes on telling the format that it began with, as the real one can.
private final class TestEngine: NativeSpeechEngine {
  struct Input {
    var rate: Double
    /// The audio's own rate, where that is another.
    var gives: Double?
    var refuses = false
  }

  var input: Input
  var named: Double
  var isRunning = false
  var tap: ((AVAudioPCMBuffer) -> Void)?
  var onAsked: () -> Void = {}

  init(_ input: Input) {
    self.input = input
    named = input.rate
  }

  var changesOf: AnyObject { self }

  func inputFormat() -> AVAudioFormat {
    // The capture has counted what came by now.
    defer { DispatchQueue(label: "tap").sync(execute: onAsked) }
    return Self.format(named)
  }

  func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
    tap = onBuffer
    if input.refuses { throw NSError(domain: "TestEngine", code: 1) }
    isRunning = true
  }

  func stop() {
    tap = nil
    isRunning = false
  }

  func hear() {
    tap?(AVAudioPCMBuffer(pcmFormat: Self.format(input.gives ?? input.rate), frameCapacity: 1)!)
  }

  private static func format(_ rate: Double) -> AVAudioFormat {
    var stream = AudioStreamBasicDescription(
      mSampleRate: rate,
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
}
