// What a client holds of each answer from the `turn.delta` and `turn.blocks`
// frames it is sent: whole frames, or, for a session whose handshake asked
// for `TurnFrames.feature`, frames that carry only what is new
// (`TurnDelta.append`, `TurnBlocks.change`). The host's side is
// `packages/conduit_services/lib/src/turn_frames.dart`; both run the cases in
// `packages/conduit_protocol/test/fixtures/turn_frames.json`.

/// Each answer's text and blocks so far, put together from its frames.
///
/// Offsets count UTF-16 code units, as the host's do. A frame continues what
/// is held at its offset, or, naming how much is held (`TextAppend.held`),
/// after cutting it there. A frame that does not
/// continue what is held is refused (`Outcome.outOfStep`) and the answer is
/// dropped: its frames are refused until a reset (offset 0, or blocks from 0
/// without a grow). The way to ask for one is to send `events.subscribe`
/// again, which starts every answer the session watches from a reset.
public struct TurnFrames: Sendable {
  /// The handshake feature (`HandshakeRequest.features`).
  public static let feature = "turn.delta.append"

  public enum Outcome: Equatable, Sendable {
    case applied
    /// The frame does not continue what is held: the answer was dropped.
    case outOfStep
  }

  private struct Answer: Sendable {
    var text: String?
    var textLength = 0
    var blocks: [MessageBlockDto]?
    /// Each block's `markdown` in UTF-16 code units, so a grow is checked
    /// without counting a long string again.
    var markdownLengths: [Int] = []
  }

  private var answers: [String: Answer] = [:]

  public init() {}

  /// The answer's text so far; nil before its first frame.
  public func text(_ messageId: String) -> String? { answers[messageId]?.text }

  /// The answer's text so far, in UTF-16 code units.
  public func textLength(_ messageId: String) -> Int? {
    answers[messageId]?.text == nil ? nil : answers[messageId]?.textLength
  }

  /// The answer's blocks so far; nil before its first frame.
  public func blocks(_ messageId: String) -> [MessageBlockDto]? { answers[messageId]?.blocks }

  public mutating func apply(_ delta: TurnDelta) -> Outcome {
    let id = delta.messageId
    // Taken out while it changes: held by the dictionary too, its text
    // would be copied whole by every append. Left out when out of step.
    var answer = answers.removeValue(forKey: id) ?? Answer()
    if let append = delta.append {
      guard Self.continued(&answer.text, &answer.textLength, append) else { return .outOfStep }
    } else {
      answer.text = delta.text
      answer.textLength = delta.text.utf16.count
    }
    answers[id] = answer
    return .applied
  }

  public mutating func apply(_ frame: TurnBlocks) -> Outcome {
    let id = frame.messageId
    var answer = answers.removeValue(forKey: id) ?? Answer()
    guard let change = frame.change else {
      answer.blocks = frame.blocks
      answer.markdownLengths = frame.blocks.map(Self.length)
      answers[id] = answer
      return .applied
    }
    var blocks: [MessageBlockDto] = []
    var lengths: [Int] = []
    if change.from != 0 || change.grow != nil {
      // The block that grows is kept with those before it.
      let kept = change.from + (change.grow == nil ? 0 : 1)
      guard let count = answer.blocks?.count, change.from >= 0, kept <= count else {
        return .outOfStep
      }
      // Moved, not shared: a second holder would make the grow copy.
      blocks = answer.blocks ?? []
      answer.blocks = nil
      blocks.removeSubrange(kept...)
      lengths = Array(answer.markdownLengths[..<kept])
      if let grow = change.grow {
        guard blocks[change.from].kind == .text, blocks[change.from].markdown != nil else {
          return .outOfStep
        }
        // Out of its block while it grows, for the same reason.
        var markdown = blocks[change.from].markdown
        blocks[change.from].markdown = nil
        guard Self.continued(&markdown, &lengths[change.from], grow) else { return .outOfStep }
        blocks[change.from].markdown = markdown
      }
    }
    blocks += change.blocks
    lengths += change.blocks.map(Self.length)
    answer.blocks = blocks
    answer.markdownLengths = lengths
    answers[id] = answer
    return .applied
  }

  /// Drops these answers: what a `turn.started` naming them (or naming them
  /// as companions) means, as the host forgets them then too.
  public mutating func forget(_ messageIds: [String]) {
    for id in messageIds { answers[id] = nil }
  }

  /// Drops every answer: on a new session.
  public mutating func removeAll() { answers = [:] }

  private static func length(_ block: MessageBlockDto) -> Int { block.markdown?.utf16.count ?? 0 }

  /// Continues `held` (`length` UTF-16 code units) as `append` says, in
  /// place; false, with nothing changed, when `append` does not continue
  /// it. Offset 0 without `held` is a reset. Otherwise what is held must be
  /// exactly `append.held` (a cut) or `append.offset` (an append) long.
  private static func continued(
    _ held: inout String?, _ length: inout Int, _ append: TextAppend
  ) -> Bool {
    let added = append.text.utf16.count
    if append.offset == 0 && append.held == nil {
      held = append.text
      length = added
      return true
    }
    guard held != nil, append.offset >= 0, length == (append.held ?? append.offset),
      append.offset <= length
    else { return false }
    if append.offset < length, let text = held {
      // A cut on a Unicode scalar boundary: String itself would round it
      // down to a whole character, dropping a base letter with its
      // combining mark.
      let scalars = text.unicodeScalars
      guard
        let cut = text.utf16.index(
          text.utf16.startIndex, offsetBy: append.offset, limitedBy: text.utf16.endIndex),
        let at = cut.samePosition(in: scalars)
      else { return false }
      held = String(scalars[..<at])
    }
    held?.append(append.text)
    length = append.offset + added
    return true
  }
}
