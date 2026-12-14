import XCTest

@testable import ConduitScreens

final class FrameCounterTests: XCTestCase {
  /// Frames at `intervals` (seconds) from 10 s, in `phase`.
  private func counted(_ intervals: [Double], _ phase: FrameCounter.Phase = .stream) -> FrameCounter {
    var counter = FrameCounter()
    var t = 10.0
    counter.frame(at: t, phase: phase)
    for interval in intervals {
      t += interval
      counter.frame(at: t, phase: phase)
    }
    return counter
  }

  func testEachIntervalCountsOverEveryThresholdItPasses() {
    let fine = Array(repeating: 1.0 / 120, count: 100)
    let counter = counted(fine + [0.030, 0.040, 0.060, 0.024])
    let tally = counter.totals[.stream]
    XCTAssertEqual(tally?.frames, 104)
    // 30 ms passes 24; 40 ms passes 24 and 33; 60 ms passes all three;
    // exactly 24 ms is not over.
    XCTAssertEqual(tally?.over, [3, 2, 1])
    XCTAssertEqual(tally?.seconds ?? 0, 100.0 / 120 + 0.154, accuracy: 1e-9)
  }

  /// Exactly 24 ms is not over 24 ms.
  func testAnIntervalOfExactlyTheThresholdIsNotOverIt() {
    var counter = FrameCounter()
    counter.frame(at: 0, phase: .stream)
    counter.frame(at: 0.024, phase: .stream)
    XCTAssertEqual(counter.totals[.stream]?.over, [0, 0, 0])
  }

  func testRatesAreLongFramesPerSecondOfThePhase() {
    let counter = counted(Array(repeating: 0.040, count: 25))
    let tally = counter.totals[.stream]!
    XCTAssertEqual(tally.seconds, 1.0, accuracy: 1e-9)
    XCTAssertEqual(tally.perSecond(0), 25, accuracy: 1e-9)
    XCTAssertEqual(tally.perSecond(2), 0, accuracy: 1e-9)
    XCTAssertEqual(FrameCounter.Tally().perSecond(0), 0)
  }

  /// A stall of more than a second while the app is in front is the
  /// longest frame there is: only a pause (the monitor stopped, the app in
  /// the background) is left out.
  func testALongStallIsCountedAndOnlyAPauseIsNot() {
    let counter = counted([1.0 / 120, 1.2, 1.0 / 120])
    XCTAssertEqual(counter.totals[.stream]?.frames, 3)
    XCTAssertEqual(counter.totals[.stream]?.over, [1, 1, 1])
  }

  /// An end with no start this run (replayed after a new subscription, or
  /// an answer whose start was never heard) is no run: it has no line.
  func testAnEndWithNoStartIsNoRun() {
    var traffic = AnswerTraffic()
    XCTAssertNil(traffic.ended("a9", counts: ["turn.delta": .init(frames: 40, bytes: 4_000)]))
    traffic.started("a9", counts: [:])
    XCTAssertNotNil(traffic.ended("a9", counts: ["turn.delta": .init(frames: 41, bytes: 4_100)]))
    XCTAssertNil(traffic.ended("a9", counts: ["turn.delta": .init(frames: 41, bytes: 4_100)]), "one end per start")
  }

  /// An answer resumed under the same id (a queued one) is a run of its
  /// own: its line does not carry the first run's frames.
  func testEachRunOfAnAnswerCountsItsOwnFrames() {
    var traffic = AnswerTraffic()
    traffic.started("a1", counts: [:])
    XCTAssertEqual(
      traffic.ended("a1", counts: ["turn.delta": .init(frames: 3, bytes: 300)]),
      ["turn.delta": .init(frames: 3, bytes: 300)])
    traffic.started("a1", counts: ["turn.delta": .init(frames: 3, bytes: 300)])
    XCTAssertEqual(
      traffic.ended(
        "a1",
        counts: ["turn.delta": .init(frames: 5, bytes: 500), "turn.blocks": .init(frames: 1, bytes: 40)]),
      ["turn.delta": .init(frames: 2, bytes: 200), "turn.blocks": .init(frames: 1, bytes: 40)])
  }

  func testEachFrameGoesToThePhaseItEndsIn() {
    var counter = FrameCounter()
    counter.frame(at: 0, phase: .idle)
    counter.frame(at: 0.040, phase: .fling)
    counter.frame(at: 0.048, phase: .streamFling)
    XCTAssertEqual(counter.totals[.fling]?.over, [1, 1, 0])
    XCTAssertEqual(counter.totals[.streamFling]?.frames, 1)
    XCTAssertNil(counter.totals[.idle])
  }

  func testTheWindowsHoldWhatCameSinceTheyWereLastTaken() {
    var counter = counted([0.030, 1.0 / 120])
    let window = counter.takeWindows()[.stream]
    XCTAssertEqual(window?.frames, 2)
    XCTAssertEqual(window?.over, [1, 0, 0])
    XCTAssertEqual(window?.seconds ?? 0, 0.030 + 1.0 / 120, accuracy: 1e-9)
    XCTAssertEqual(counter.takeWindows(), [:])
    counter.frame(at: 10.05, phase: .idle)
    XCTAssertEqual(counter.windows[.idle]?.frames, 1)
    XCTAssertEqual(counter.totals[.stream]?.frames, 2, "the totals are kept")
  }

  /// A second's line is per phase: a fling starting near its end does not
  /// take the second's earlier stalls.
  func testTheWindowIsKeptPerPhase() {
    var counter = FrameCounter()
    counter.frame(at: 0, phase: .stream)
    counter.frame(at: 0.040, phase: .stream)
    counter.frame(at: 0.070, phase: .fling)
    let windows = counter.takeWindows()
    XCTAssertEqual(windows[.stream]?.over, [1, 1, 0])
    XCTAssertEqual(windows[.fling]?.over, [1, 0, 0])
    XCTAssertEqual(counter.takeWindows(), [:])
  }

  /// A pause (the monitor stopped) leaves no frame behind: the first frame
  /// after it starts counting afresh.
  func testAPauseCountsNoFrameAcrossIt() {
    var counter = FrameCounter()
    counter.frame(at: 10, phase: .idle)
    counter.pause()
    counter.frame(at: 10.5, phase: .idle)
    counter.frame(at: 10.5 + 1.0 / 120, phase: .idle)
    XCTAssertEqual(counter.totals[.idle]?.frames, 1)
    XCTAssertEqual(counter.totals[.idle]?.over, [0, 0, 0])
  }
}
