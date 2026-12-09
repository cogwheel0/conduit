import ConduitProtocol
import Foundation

/// The core's transcript rules the native chat page applies to what the wire
/// gives, each mirrored from
/// `packages/conduit_core/lib/features/chat/views/transcript_rows.dart` and
/// held to the core's own cases in `test/fixtures/transcript/`.
public enum TranscriptRules {
  /// Whether the transcript leaves `message` out, as Flutter's page does
  /// for the answer a Regenerate is replacing and for a restored Hermes
  /// decision (whose card, while pending, is drawn over Flutter's composer,
  /// which steps the page aside). The core's verdict is coming as
  /// `ChatMessageDto.hidden`; until this build has the field, nothing is
  /// left out. The one place that decides it.
  public static func hidden(_ message: ChatMessageDto) -> Bool { false }

  // MARK: Versions (`version_pager.json`)

  /// The answers an answer's version pager steps through, as indexes into
  /// its versions with -1 for the message itself, oldest first, while
  /// `active` is on screen (-1 for the message). In a comparison, the shown
  /// column's answers only. Empty without versions.
  /// (`assistantVersionPagerIndices`)
  public static func pagerIndices(
    messageId: String, slot: Int?, versions: [(id: String, slot: Int?)], active: Int
  ) -> [Int] {
    guard !versions.isEmpty else { return [] }
    // Columns by their model index, as `ChatComparisonGroup.fromMessage`
    // forms them: the versions in order, then the message in its own.
    let own = slot ?? 0
    let columns = Set(versions.map { $0.slot ?? 0 } + [own])
    guard columns.count > 1 else { return Array(versions.indices) + [-1] }
    let activeId = versions.indices.contains(active) ? versions[active].id : messageId
    let activeSlot = activeId == messageId ? own : versions.first { $0.id == activeId }?.slot ?? 0
    var indices = versions.indices.filter { (versions[$0].slot ?? 0) == activeSlot }
    if own == activeSlot { indices.append(-1) }
    return indices
  }

  /// Where `active` stands among the pager's `indices`: the last one when it
  /// is not among them. (`assistantVersionPagerPosition`)
  public static func pagerPosition(_ indices: [Int], active: Int) -> Int {
    indices.firstIndex(of: active) ?? indices.count - 1
  }

  // MARK: Follow-ups (`follow_ups.json`)

  /// The follow-ups an answer shows: `shown` makes room for them, `offered`
  /// are those drawn. (`assistantFollowUpsView`)
  public static func followUps(
    rowShowsFollowUps: Bool, footerShown: Bool, responseCompleted: Bool, readOnly: Bool,
    followUps: [String]
  ) -> (shown: Bool, offered: [String]) {
    let shown = footerShown && rowShowsFollowUps && !followUps.isEmpty && responseCompleted
    guard shown, !readOnly else { return (shown, []) }
    // `visibleFollowUps`: trimmed, blanks left out, at most three.
    let visible = followUps.lazy
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .prefix(3)
    return (shown, Array(visible))
  }

  // MARK: Thinking (`thinking_label.json`)

  /// Whether a running answer says "Thinking…": only while nothing else of
  /// it is on screen. (`assistantShowsThinkingLabel`)
  public static func showsThinking(
    content: String, hasStreamedContent: Bool, visibleStatuses: Int, files: Int,
    codeExecutions: Int
  ) -> Bool {
    guard !hasStreamedContent,
      content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    else { return false }
    return visibleStatuses == 0 && files == 0 && codeExecutions == 0
  }
}
