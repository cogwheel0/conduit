/// Display frames counted by how late each came, for measuring: an interval
/// over 24, 33 or 50 ms between two frames is a long frame (two, three or
/// five or more 120 Hz frames missed). Counted per phase of what the screen
/// was doing, and in a window the monitor logs and empties each second.
public struct FrameCounter: Equatable, Sendable {
  public enum Phase: String, CaseIterable, Sendable {
    /// The native screen is not up (Flutter's page, or another screen).
    case away = "-"
    case idle
    /// An answer is streaming in the screen's chat.
    case stream
    /// A finger is on the list, or it is decelerating.
    case fling
    case streamFling = "stream+fling"
  }

  public struct Tally: Equatable, Sendable {
    public var seconds = 0.0
    public var frames = 0
    /// Frames over each of `FrameCounter.thresholds`, in order.
    public var over = [0, 0, 0]

    /// Long frames over threshold number `threshold` a second.
    public func perSecond(_ threshold: Int) -> Double {
      seconds > 0 ? Double(over[threshold]) / seconds : 0
    }

    mutating func add(_ interval: Double) {
      seconds += interval
      frames += 1
      for (k, threshold) in FrameCounter.thresholds.enumerated() where interval > threshold {
        over[k] += 1
      }
    }
  }

  public static let thresholds = [0.024, 0.033, 0.050]
  public private(set) var totals: [Phase: Tally] = [:]
  /// What came since the windows were last taken, by phase.
  public private(set) var windows: [Phase: Tally] = [:]
  private var last: Double?

  public init() {}

  /// A frame shown at `timestamp` (seconds), in `phase`: the interval since
  /// the last one counts toward the phase it ends in.
  public mutating func frame(at timestamp: Double, phase: Phase) {
    defer { last = timestamp }
    guard let last else { return }
    let interval = timestamp - last
    guard interval > 0 else { return }
    totals[phase, default: Tally()].add(interval)
    windows[phase, default: Tally()].add(interval)
  }

  /// The display link stopped (the monitor stopped, the app went to the
  /// background): the next frame starts counting afresh, so the time it was
  /// off is no frame. Every other interval counts, however long: a stall of
  /// a second or more in front of the person is the worst frame there is.
  public mutating func pause() {
    last = nil
  }

  /// What came since the windows were last taken, by phase; they start
  /// again empty.
  public mutating func takeWindows() -> [Phase: Tally] {
    defer { windows = [:] }
    return windows
  }
}
