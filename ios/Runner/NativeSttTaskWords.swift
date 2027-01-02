import Foundation

/// What a dictation recognised in the recognition tasks before the current one.
struct NativeSttFinishedTasks {
  private var heard = ""

  mutating func add(_ text: String) { heard = self.text(with: text) }

  func text(with current: String) -> String {
    [heard, current].filter { !$0.isEmpty }.joined(separator: " ")
  }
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

  /// A dictation's task ended with [formatted]: the next one begins its text anew.
  mutating func endTask(_ formatted: String) {
    finished.add(formatted)
    committedFormatted = ""
  }

  /// The task gets no more audio, and another one goes on. What was not final stays
  /// [pending], and begins what the next one recognises.
  mutating func loseInput() {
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
