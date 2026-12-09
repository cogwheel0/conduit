#if os(iOS)
  import Foundation
  import QuartzCore
  import UIKit

  /// Debug and profile builds only (the Runner reaches it under DEBUG or
  /// CONDUIT_PROFILE): long frames and the footprint, for measuring the
  /// native chat page against Flutter's in one process. A display link on
  /// the main run loop counts how late each frame came (`FrameCounter`),
  /// and each second one `[chat-measure] tick` line goes to the device log.
  /// It keeps running while Flutter's page shows, where a long Dart frame
  /// (Dart runs on the main thread on iOS) shows as a late tick; a
  /// raster-thread stall does not. Counts, MB and ms only.
  @MainActor
  public final class MeasureMonitor {
    public static let shared = MeasureMonitor()

    /// What the screen on top is doing; `.away` when no measuring screen
    /// says otherwise.
    public var phase: () -> FrameCounter.Phase = { .away }
    /// Told every display frame with its timestamp (seconds), after
    /// counting: the measuring screen's pace steps on it.
    public var onFrame: ((Double) -> Void)?
    /// Told each second's line, for a readout.
    public var onSecond: ((String) -> Void)?
    /// More for each second's line (the measuring screen's text views).
    public var extra: () -> String = { "" }
    public private(set) var counter = FrameCounter()
    public var isRunning: Bool { link != nil }

    private var link: CADisplayLink?
    private var secondStarted: Double?
    private var backgroundObserver: NSObjectProtocol?

    /// Logs `line` to the device log under the fixed prefix.
    public nonisolated static func log(_ line: String) {
      NSLog("[chat-measure] %@", line)
    }

    /// The process's physical footprint (what iOS counts against it), MB.
    public nonisolated static func footprintMB() -> Double {
      var info = task_vm_info_data_t()
      var count = mach_msg_type_number_t(
        MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
      let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
          task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
      }
      return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }

    public nonisolated static func footprintLine(_ moment: String) -> String {
      String(format: "footprint moment=%@ mb=%.1f", moment, footprintMB())
    }

    public func start() {
      guard link == nil else { return }
      let link = CADisplayLink(target: Ticker(self), selector: #selector(Ticker.tick(_:)))
      // The panel's top rate, as Flutter's DisplayBoost holds it while a
      // finger is down (Info.plist has CADisableMinimumFrameDurationOnPhone).
      link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
      link.add(to: .main, forMode: .common)
      self.link = link
      // In the background the link does not fire: the time away is a pause,
      // not one long frame.
      backgroundObserver = NotificationCenter.default.addObserver(
        forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
      ) { [weak self] _ in
        MainActor.assumeIsolated {
          self?.counter.pause()
          self?.secondStarted = nil
        }
      }
      Self.log("monitor on")
    }

    public func stop() {
      link?.invalidate()
      link = nil
      secondStarted = nil
      counter.pause()
      backgroundObserver.map(NotificationCenter.default.removeObserver)
      backgroundObserver = nil
      Self.log("monitor off")
    }

    /// One line per phase with everything counted since `start`'s first
    /// frame, then the counts start again.
    public func logTotals() {
      for phase in FrameCounter.Phase.allCases {
        guard let tally = counter.totals[phase] else { continue }
        Self.log("frames " + Self.describe(tally, phase: phase))
      }
      counter = FrameCounter()
    }

    static func describe(_ tally: FrameCounter.Tally, phase: FrameCounter.Phase) -> String {
      String(
        format: "phase=%@ secs=%.2f frames=%d over24=%d over33=%d over50=%d per-s=%.2f/%.2f/%.2f",
        phase.rawValue, tally.seconds, tally.frames, tally.over[0], tally.over[1], tally.over[2],
        tally.perSecond(0), tally.perSecond(1), tally.perSecond(2))
    }

    fileprivate func tick(_ link: CADisplayLink) {
      let now = link.timestamp
      let phase = phase()
      counter.frame(at: now, phase: phase)
      if let started = secondStarted, now - started >= 1 {
        // One line for each phase the second held, each with its own
        // frames: a fling that starts late in a second takes none of the
        // stalls before it.
        let windows = counter.takeWindows()
        var tail = String(format: " mb=%.1f", Self.footprintMB())
        let more = extra()
        if !more.isEmpty { tail += " " + more }
        let lines = FrameCounter.Phase.allCases.compactMap { phase in
          windows[phase].map { "tick " + Self.describe($0, phase: phase) + tail }
        }
        lines.forEach(Self.log)
        if !lines.isEmpty { onSecond?(lines.joined(separator: "\n")) }
        secondStarted = now
      } else if secondStarted == nil {
        secondStarted = now
        _ = counter.takeWindows()
      }
      onFrame?(now)
    }

    /// The display link holds its target strongly: this breaks the cycle.
    private final class Ticker {
      weak var monitor: MeasureMonitor?
      init(_ monitor: MeasureMonitor) { self.monitor = monitor }
      @objc func tick(_ link: CADisplayLink) {
        MainActor.assumeIsolated { monitor?.tick(link) }
      }
    }
  }
#endif
