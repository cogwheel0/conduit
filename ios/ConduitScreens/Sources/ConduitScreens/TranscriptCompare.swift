import ConduitProtocol

/// A Compare Models answer's columns as its row draws them, or, while a
/// run's answers are still rows of their own, a running one's own Stop.
public struct TranscriptColumns: Equatable, Sendable {
  public enum Status: Equatable, Sendable { case responding, failed }

  public struct Column: Equatable, Sendable {
    /// The answer the column shows (its latest).
    public var answerId: String
    /// Its model's name as the header gives it; empty when it has none.
    public var name: String
    /// Its column, from 1: said beside a name another column shares.
    public var number: Int
    public var status: Status?
  }

  /// Empty while the run's answers are rows of their own.
  public var columns: [Column] = []
  /// The column the row draws.
  public var shown = 0
  /// The answer Stop This Response stops: the one drawn, while it runs.
  public var stop: String?
}

/// A merged response (Merge Responses) on the answer a row draws: saved, or
/// streaming in.
public struct TranscriptMerged: Equatable, Sendable {
  public var text: String
  public var running: Bool
}

/// What a row of a Compare Models answer shows, from the stored message,
/// the version chosen, and a merge the chat streams.
enum TranscriptCompare {
  /// The answer drawn: the version chosen, or the message itself.
  static func shownId(_ message: ChatMessageDto, version: Int?) -> String {
    guard let version, message.versions.indices.contains(version) else { return message.id }
    return message.versions[version].id
  }

  /// The row's columns; for an answer of a run still streaming as its own
  /// row (`inRun`), its Stop alone. With `cutShort` none is being written,
  /// whatever the message says. Stop is offered (`stops`) on the
  /// answer the chat itself runs, as Flutter's page offers it: never on a
  /// version, whose task is not this page's to read.
  static func columns(
    _ message: ChatMessageDto?, id: String, version: Int?, running: Bool, inRun: Bool, cutShort: Bool = false, stops: Bool,
    name: (String?, String?) -> String?
  ) -> TranscriptColumns? {
    guard let message, !message.comparison.isEmpty else {
      return inRun && running && stops ? TranscriptColumns(stop: id) : nil
    }
    let shown = shownId(message, version: version)
    var strip = TranscriptColumns()
    for slot in message.comparison {
      let answerId = slot.answerIds.last ?? ""
      let version = message.versions.first { $0.id == answerId }
      let isMessage = answerId == message.id
      let failed = isMessage ? message.errorCode != nil : version?.errorCode != nil
      let streaming = !cutShort && (isMessage ? message.streaming : version?.streaming == true)
      if slot.answerIds.contains(shown) { strip.shown = strip.columns.count }
      strip.columns.append(
        .init(
          answerId: answerId,
          name: (isMessage ? name(message.model, message.modelName) : name(version?.model ?? slot.model, version?.modelName)) ?? "",
          number: slot.index + 1, status: failed ? .failed : streaming ? .responding : nil))
    }
    if stops, running, shown == message.id { strip.stop = message.id }
    return strip
  }

  /// The merged response on the answer drawn: the one streaming for it,
  /// else the one saved on it.
  static func merged(_ message: ChatMessageDto, version: Int?, merge: MergeProgress?) -> TranscriptMerged? {
    let shown = shownId(message, version: version)
    if let merge, merge.targetId == shown { return TranscriptMerged(text: merge.text, running: merge.running) }
    let saved = shown == message.id ? message.merged : message.versions.first { $0.id == shown }?.merged
    guard let saved, !saved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return TranscriptMerged(text: saved, running: false)
  }

  /// Merge and Stop Merging in the bar: Stop while a merge runs onto the
  /// answer drawn; Merge where the chat allows it and the answer drawn is
  /// one of two or more a merge may read (the core's `mergeableIds`).
  static func mergeFacts(
    _ message: ChatMessageDto, version: Int?, merge: MergeProgress?, allowed: Bool
  ) -> (offered: Bool, running: Bool) {
    let shown = shownId(message, version: version)
    let running = merge?.running == true && merge?.targetId == shown
    let offered =
      allowed && !message.comparison.isEmpty && message.mergeableIds.count >= 2
      && message.mergeableIds.contains(shown)
    return (offered, running)
  }

  /// The answers a merge may read, in column order, each with its column
  /// and its text, for the sheet that picks them.
  static func candidates(
    _ message: ChatMessageDto, columns: TranscriptColumns
  ) -> [(column: TranscriptColumns.Column, text: String)] {
    message.mergeableIds.compactMap { id in
      guard let column = columns.columns.first(where: { $0.answerId == id }) else { return nil }
      let text = id == message.id ? message.content : message.versions.first { $0.id == id }?.content ?? ""
      return (column, text)
    }
  }
}
