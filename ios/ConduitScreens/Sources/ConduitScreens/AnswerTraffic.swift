import ConduitProtocol

/// Each answer's frames per run, for the measuring screen's `answer` line:
/// the meter counts an answer's frames by its id from the session's start,
/// and an answer resumed under the same id (a queued one going out) is a
/// second run whose line must not carry the first's. A run begins at the
/// answer's start, which the model tells once per run (a `turn.started`
/// the host replays on a new subscription is not a new run).
public struct AnswerTraffic: Sendable {
  private var baselines: [String: [String: WireMeter.Count]] = [:]

  public init() {}

  /// A run of answer `id` begins; `counts` are its frames so far.
  public mutating func started(_ id: String, counts: [String: WireMeter.Count]) {
    baselines[id] = counts
  }

  /// The run of answer `id` ended with `counts` so far: its own frames, by
  /// event name; nil when no run of it began (an end replayed after a new
  /// subscription, or an answer whose start was never heard), which has no
  /// run to report.
  public mutating func ended(_ id: String, counts: [String: WireMeter.Count])
    -> [String: WireMeter.Count]?
  {
    guard let base = baselines.removeValue(forKey: id) else { return nil }
    var run: [String: WireMeter.Count] = [:]
    for (event, count) in counts {
      let before = base[event] ?? WireMeter.Count()
      let frames = count.frames - before.frames
      guard frames > 0 else { continue }
      run[event] = WireMeter.Count(frames: frames, bytes: count.bytes - before.bytes)
    }
    return run
  }
}
