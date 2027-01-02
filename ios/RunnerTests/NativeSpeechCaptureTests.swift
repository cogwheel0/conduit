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
  private var due: [() -> Void] = []

  private lazy var capture = NativeSpeechCapture(
    notificationCenter: center,
    queue: queue,
    later: { [unowned self] wait, work in
      waits.append(wait)
      due.append(work)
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
    wait(times: 2)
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
    wait()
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

  /// A car that needs longer than the first wait is not begun with again and again, and a
  /// new engine is looked after without any more changes.
  func testEachDeafEngineInARowIsGivenLongerUntilTheMicrophoneCountsAsGone() throws {
    try capture.start()
    change(engines[0])
    wait(times: 3)
    XCTAssertEqual(waits, [1, 2, 4, 4])
    XCTAssertEqual(engines.count, 4)
    XCTAssertTrue(failures.isEmpty)
    wait()
    XCTAssertEqual(failures.count, 1)
    XCTAssertEqual(engines.count, 4)
    XCTAssertFalse(engines[3].isRunning)
  }

  func testTheWaitIsShortAgainOnceThereWasAudio() throws {
    try capture.start()
    change(engines[0])
    wait(times: 2)
    engines[2].hear()
    drain()
    wait()
    XCTAssertEqual(engines.count, 3)
    change(engines[2])
    XCTAssertEqual(waits.last, 1)
  }

  func testMoreChangesDoNotBeginTheWaitAgain() throws {
    try capture.start()
    for _ in 0..<5 { change(engines[0]) }
    XCTAssertEqual(waits, [1])
  }

  /// The new engine runs, and nothing more is said of it.
  func testANewEngineThatGivesNoAudioIsReplacedWithoutAnotherChange() throws {
    try capture.start()
    engines[0].hear()
    lose(engines[0])
    XCTAssertEqual(engines.count, 2)
    wait()
    XCTAssertEqual(engines.count, 3)
    engines[2].hear()
    drain()
    XCTAssertEqual(moving.last, false)
    wait()
    XCTAssertEqual(engines.count, 3)
    XCTAssertTrue(failures.isEmpty)
  }

  func testAtTheLimitAnEngineThatStaysAndGivesNoAudioIsSaid() throws {
    try capture.start()
    for _ in 0...NativeSpeechCapture.mostChanges { capture.audioActivated() }
    drain()
    XCTAssertEqual(engines.count, NativeSpeechCapture.mostChanges + 1)
    wait(times: 4)
    XCTAssertEqual(engines.count, NativeSpeechCapture.mostChanges + 1)
    XCTAssertEqual(failures.count, 1)
    XCTAssertEqual(moving.last, true)
  }

  func testNothingIsSaidOfTheAudioOnceItIsStopped() throws {
    try capture.start()
    lose(engines[0])
    capture.stop()
    wait(times: 4)
    XCTAssertEqual(engines.count, 2)
    XCTAssertTrue(failures.isEmpty)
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
    wait()
    XCTAssertEqual(engines.count, 2)
    // What the one before still says is not about this one.
    change(engines[0])
    XCTAssertEqual(engines.count, 2)
  }

  func testAtTheLimitAnEngineThatRunsStays() throws {
    try capture.start()
    for _ in 0...NativeSpeechCapture.mostChanges { capture.audioActivated() }
    drain()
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
    wait(times: 2)

    XCTAssertEqual(engines.count, 4)
    XCTAssertTrue(engines[3].isRunning)
    XCTAssertTrue(failures.isEmpty)
  }

  func testAnInputThatNeverComesIsSaidOnce() throws {
    inputs = [.init(rate: 48_000), .init(rate: 0)]
    try capture.start()
    lose(engines[0])
    wait(times: 3)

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

  private func drain() {
    for _ in 0..<4 { queue.sync {} }
  }

  /// All that waits for its time by now gets it, as often as [times].
  private func wait(times: Int = 1) {
    for _ in 0..<times {
      drain()
      let now = due
      due = []
      for work in now { queue.sync(execute: work) }
      drain()
    }
  }
}

/// What keeps a call alive while it waits for an answer or speaks one.
final class NativeResponseWaitSessionTests: XCTestCase {
  private let center = NotificationCenter()
  private let queue = DispatchQueue(label: "response-wait-tests")
  private var engines: [TestEngine] = []
  private var inputs: [TestEngine.Input] = [.init(rate: 48_000)]
  private var due: [() -> Void] = []
  private var failures = 0
  private var mayRecord = true

  private lazy var session: NativeResponseWaitAudioEngineSession = {
    let session = NativeResponseWaitAudioEngineSession(
      mayRecord: { [unowned self] in mayRecord },
      makeCapture: { [unowned self] onFailure in
        NativeSpeechCapture(
          notificationCenter: center,
          queue: queue,
          later: { [unowned self] _, work in due.append(work) },
          makeEngine: { [unowned self] in
            let engine = TestEngine(inputs.count > 1 ? inputs.removeFirst() : inputs[0])
            engines.append(engine)
            return engine
          },
          makeSink: { _ in { _ in { _ in } } },
          onFailure: onFailure
        )
      }
    )
    session.setTerminalFailureHandler { [unowned self] _ in failures += 1 }
    return session
  }()

  func testAnInputThatIsStillMovingIsTriedAgain() throws {
    inputs = [.init(rate: 48_000), .init(rate: 0), .init(rate: 16_000)]
    try session.startCapture()
    lose(engines[0])
    wait()
    XCTAssertEqual(engines.count, 3)
    XCTAssertTrue(engines[2].isRunning)
    XCTAssertEqual(failures, 0)
  }

  func testAnInputThatNeverComesIsSaidOnce() throws {
    inputs = [.init(rate: 48_000), .init(rate: 0)]
    try session.startCapture()
    lose(engines[0])
    for _ in 0..<5 { wait() }
    XCTAssertEqual(failures, 1)
    XCTAssertThrowsError(try session.startCapture())
  }

  func testASuspendedOneTriesNothingAndStartsAgain() throws {
    inputs = [.init(rate: 48_000), .init(rate: 0), .init(rate: 16_000)]
    try session.startCapture()
    try session.startCapture()
    XCTAssertEqual(engines.count, 1)
    lose(engines[0])
    session.suspendCapture()
    wait()
    XCTAssertEqual(engines.count, 2)
    try session.startCapture()
    XCTAssertTrue(engines[2].isRunning)
    XCTAssertEqual(failures, 0)
  }

  func testWithoutTheMicrophoneNothingStarts() {
    mayRecord = false
    XCTAssertThrowsError(try session.startCapture())
    XCTAssertTrue(engines.isEmpty)
  }

  private func lose(_ engine: TestEngine) {
    engine.isRunning = false
    center.post(name: .AVAudioEngineConfigurationChange, object: engine)
    drain()
  }

  private func wait() {
    drain()
    let now = due
    due = []
    for work in now { queue.sync(execute: work) }
    drain()
  }

  private func drain() {
    for _ in 0..<4 { queue.sync {} }
  }
}

/// A realtime call's engine whose input changes.
final class RealtimeInputWatchTests: XCTestCase {
  private var isRunning = true
  private var starts = 0
  private var refusals = 0
  private var failures = 0
  private var waits: [TimeInterval] = []
  private var due: [() -> Void] = []

  private lazy var watch = RealtimeInputWatch(
    isRunning: { [unowned self] in isRunning },
    startAgain: { [unowned self] in
      starts += 1
      isRunning = refusals == 0
      if refusals > 0 {
        refusals -= 1
        throw NSError(domain: "TestEngine", code: 1)
      }
    },
    onFailure: { [unowned self] in failures += 1 },
    later: { [unowned self] wait, work in
      waits.append(wait)
      due.append(work)
    }
  )

  private func pass() {
    let now = due
    due = []
    now.forEach { $0() }
  }

  func testAnInputThatIsStillMovingIsTriedAgain() {
    isRunning = false
    refusals = 2
    watch.inputChanged()
    pass()
    pass()
    XCTAssertEqual(starts, 3)
    watch.heard()
    pass()
    XCTAssertEqual(starts, 3)
    XCTAssertEqual(failures, 0)
  }

  func testAnInputThatNeverComesIsSaidOnce() {
    isRunning = false
    refusals = 9
    watch.inputChanged()
    for _ in 0..<6 { pass() }
    XCTAssertEqual(starts, 4)
    XCTAssertEqual(failures, 1)
  }

  func testAnEngineThatHearsIsLeftAlone() {
    watch.inputChanged()
    watch.heard()
    pass()
    XCTAssertEqual(starts, 0)
  }

  func testOneThatRunsAndGivesNoAudioIsStartedAgainAndThenSaid() {
    watch.inputChanged()
    watch.inputChanged()
    XCTAssertEqual(due.count, 1)
    for _ in 0..<6 { pass() }
    XCTAssertEqual(waits, [1, 2, 4, 4])
    XCTAssertEqual(starts, 3)
    XCTAssertEqual(failures, 1)
  }

  func testNothingHappensOnceItIsStopped() {
    watch.inputChanged()
    watch.stop()
    pass()
    watch.inputChanged()
    XCTAssertEqual(starts, 0)
    XCTAssertEqual(failures, 0)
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
