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
    guard let append = delta.append else {
      answers[id, default: Answer()].text = delta.text
      answers[id, default: Answer()].textLength = delta.text.utf16.count
      return .applied
    }
    var answer = answers[id] ?? Answer()
    guard let (text, length) = Self.continued(answer.text, answer.textLength, append) else {
      answers[id] = nil
      return .outOfStep
    }
    answer.text = text
    answer.textLength = length
    answers[id] = answer
    return .applied
  }

  public mutating func apply(_ frame: TurnBlocks) -> Outcome {
    let id = frame.messageId
    guard let change = frame.change else {
      answers[id, default: Answer()].blocks = frame.blocks
      answers[id, default: Answer()].markdownLengths = frame.blocks.map(Self.length)
      return .applied
    }
    var answer = answers[id] ?? Answer()
    var blocks: [MessageBlockDto] = []
    var lengths: [Int] = []
    if change.from != 0 || change.grow != nil {
      guard let held = answer.blocks, change.from >= 0, change.from <= held.count else {
        answers[id] = nil
        return .outOfStep
      }
      blocks = Array(held[..<change.from])
      lengths = Array(answer.markdownLengths[..<change.from])
      if let grow = change.grow {
        guard change.from < held.count, held[change.from].kind == .text,
          let markdown = held[change.from].markdown,
          let (text, length) = Self.continued(
            markdown, answer.markdownLengths[change.from], grow)
        else {
          answers[id] = nil
          return .outOfStep
        }
        var grown = held[change.from]
        grown.markdown = text
        blocks.append(grown)
        lengths.append(length)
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

  /// `held` (`length` UTF-16 code units) continued as `append` says, with
  /// its new length; nil when `append` does not continue it. Offset 0
  /// without `held` is a reset. Otherwise what is held must be exactly
  /// `append.held` (a cut) or `append.offset` (an append) long.
  private static func continued(
    _ held: String?, _ length: Int, _ append: TextAppend
  ) -> (String, Int)? {
    let added = append.text.utf16.count
    if append.offset == 0 && append.held == nil { return (append.text, added) }
    guard let held, length == (append.held ?? append.offset), append.offset <= length else {
      return nil
    }
    if append.offset == length { return (held + append.text, length + added) }
    // A cut on a Unicode scalar boundary: String itself would round it down
    // to a whole character, dropping a base letter with its combining mark.
    let scalars = held.unicodeScalars
    guard
      let cut = held.utf16.index(
        held.utf16.startIndex, offsetBy: append.offset, limitedBy: held.utf16.endIndex),
      let at = cut.samePosition(in: scalars)
    else { return nil }
    return (String(scalars[..<at]) + append.text, append.offset + added)
  }
}
