import Foundation

/// What a dictation recognised in the recognition tasks before the current one.
struct NativeSttFinishedTasks {
  private var heard = ""

  mutating func add(_ text: String) { heard = self.text(with: text) }

  func text(with current: String) -> String {
    [heard, current].filter { !$0.isEmpty }.joined(separator: " ")
  }
}

/// What a session has to do with what its task said.
enum NativeSttTaskStep: Equatable {
  case tell(String, isFinal: Bool)
  /// The task is over, and the microphone is still open.
  case startNextTask
  /// The task is over, and nobody had spoken.
  case heardNothing
}

/// What SFSpeechRecognizer's tasks recognised, and how much of it is out as final. A task
/// tells its text from its beginning each time.
struct NativeSttTaskWords {
  /// A dictation tells all it recognised each time; a call, what came since the last final.
  let accumulates: Bool

  /// Not out as final yet.
  private(set) var pending = ""
  private var pendingFormatted = ""
  private var committedFormatted = ""
  private var finished = NativeSttFinishedTasks()

  /// A call's words of an input that was lost in the middle of them.
  private var begun = NativeSttFinishedTasks()

  init(accumulates: Bool) { self.accumulates = accumulates }

  /// The task's text is [formatted] now, and the task over where that [isFinal]: it hears
  /// nothing more then, also where its words are out already or it had none.
  mutating func take(_ formatted: String, isFinal: Bool) -> [NativeSttTaskStep] {
    var steps: [NativeSttTaskStep] = []
    if let text = recognised(formatted) {
      steps.append(.tell(text, isFinal: isFinal))
      if isFinal { commit() }
    }
    guard isFinal else { return steps }
    // No more words, but a full stop perhaps. A call would send that by itself.
    if accumulates, pending.isEmpty, !formatted.isEmpty, formatted != committedFormatted {
      committedFormatted = formatted
      steps.append(.tell(finished.text(with: formatted), isFinal: true))
    }
    let heardWords = !(pending.isEmpty && committedFormatted.isEmpty)
    endTask()
    steps.append(accumulates || heardWords ? .startNextTask : .heardNothing)
    return steps
  }

  /// What to tell now that the task's text is [formatted]; null where that is nothing new.
  mutating func recognised(_ formatted: String) -> String? {
    let segment = uncommitted(from: formatted)
    guard !segment.isEmpty else { return nil }
    pending = accumulates ? finished.text(with: formatted) : begun.text(with: segment)
    pendingFormatted = formatted
    return pending
  }

  /// [pending] is out as final.
  mutating func commit() {
    if !pendingFormatted.isEmpty { committedFormatted = pendingFormatted }
    pending = ""
    pendingFormatted = ""
    begun = NativeSttFinishedTasks()
  }

  /// The task gets no more audio, and another one goes on. What was not final stays
  /// [pending], and begins what the next one recognises.
  mutating func endTask() {
    if accumulates {
      finished.add(pendingFormatted.isEmpty ? committedFormatted : pendingFormatted)
    } else if !pending.isEmpty {
      begun = NativeSttFinishedTasks()
      begun.add(pending)
    }
    committedFormatted = ""
    pendingFormatted = ""
  }

  private func uncommitted(from formatted: String) -> String {
    guard !formatted.isEmpty, !committedFormatted.isEmpty else { return formatted }
    if formatted == committedFormatted { return "" }
    let prefix = formatted.range(
      of: committedFormatted,
      options: [.anchored, .caseInsensitive]
    )
    guard let prefix else {
      // SFSpeech can reset its formatted string between utterances. Treat a
      // non-prefixed result as a fresh turn instead of blocking future finals.
      return formatted
    }
    return String(formatted[prefix.upperBound...])
      .trimmingCharacters(
        in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
      )
  }
}

/// Tells when nobody has spoken for a while. That time stands still while the
/// microphone's input moves, and starts anew with the first audio after it. Used on one
/// queue only.
final class NativeSttSilence {
  private let schedule: (DispatchWorkItem) -> Void
  private let onSilence: () -> Void
  private var waits = false
  private var moving = false
  private var end: DispatchWorkItem?

  /// [schedule] runs what it is given once the time is over, on the same queue.
  init(
    schedule: @escaping (DispatchWorkItem) -> Void,
    onSilence: @escaping () -> Void
  ) {
    self.schedule = schedule
    self.onSilence = onSilence
  }

  /// Words came: the time starts anew.
  func begin() {
    waits = true
    startAnew()
  }

  func cancel() {
    waits = false
    end?.cancel()
  }

  func input(isMoving: Bool) {
    guard moving != isMoving else { return }
    moving = isMoving
    startAnew()
  }

  private func startAnew() {
    end?.cancel()
    guard waits, !moving else { return }
    let end = DispatchWorkItem { [weak self] in
      self?.waits = false
      self?.onSilence()
    }
    self.end = end
    schedule(end)
  }
}

/// Holds back that a task is over while the microphone's input moves: the next input
/// begins a task of its own. Where the same input goes on, it is told after all. Used on
/// one queue only.
final class NativeSttTaskEnd {
  private var moving = false
  private var held: (() -> Void)?

  func input(isMoving: Bool) {
    moving = isMoving
    guard !isMoving, let held else { return }
    self.held = nil
    held()
  }

  /// The task is over, which [tell] says.
  func reached(_ tell: @escaping () -> Void) {
    moving ? held = tell : tell()
  }

  /// Another task runs: nobody is told of the one before.
  func startedNext() { held = nil }
}
