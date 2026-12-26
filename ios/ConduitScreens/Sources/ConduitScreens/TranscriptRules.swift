import ConduitProtocol
import Foundation

/// The core's transcript rules the native chat page applies to what the wire
/// gives, each mirrored from
/// `packages/conduit_core/lib/features/chat/views/transcript_rows.dart` and
/// held to the core's own cases in `test/fixtures/transcript/`.
public enum TranscriptRules {
  /// Whether the transcript draws no row for `message`: the core's verdict
  /// (`ChatMessageDto.hidden`), for the answer a Regenerate is replacing and
  /// a restored Hermes decision (whose card, while pending, is drawn over
  /// Flutter's composer, which steps the page aside). The one place that
  /// decides it.
  public static func hidden(_ message: ChatMessageDto) -> Bool { message.hidden }

  // MARK: Citations

  /// Which of an answer's `count` sources a `conduit-cite:m` link names, as
  /// an index; nil when it names none. The number is model text.
  public static func citedSource(_ url: URL, sources count: Int) -> Int? {
    guard url.scheme == "conduit-cite" else { return nil }
    // In range before any arithmetic: `Int.min - 1` traps.
    guard let number = Int(url.absoluteString.dropFirst("conduit-cite:".count)), number >= 1,
      number <= count
    else { return nil }
    return number - 1
  }

  /// Every source a `conduit-cite:` link names, in order and once each: the
  /// wire groups citations as `conduit-cite:1,2`.
  public static func citedSources(_ url: URL, sources count: Int) -> [Int] {
    guard url.scheme == "conduit-cite" else { return [] }
    var seen = Set<Int>()
    var indices: [Int] = []
    for piece in url.absoluteString.dropFirst("conduit-cite:".count).split(separator: ",") {
      // In range before any arithmetic: the numbers are model text.
      guard let number = Int(piece.trimmingCharacters(in: .whitespaces)), number >= 1, number <= count,
        seen.insert(number).inserted
      else { continue }
      indices.append(number - 1)
    }
    return indices
  }

  // MARK: Model names

  /// The name an answer's header shows for `model`: in a Hermes bot chat
  /// the bot's title; for a Hermes agent the name the answer kept, unless it
  /// is only the id; else the model's name among the account's models
  /// (`models.list`), then a coding agent's name; else the name the answer
  /// kept; else the id. As the Mac names it (`answer_model_name`), which is
  /// what Flutter's `transcriptRowModelPresentation` shows for a listed
  /// model. Its own cases (`model_names.json`) need the app's model list and
  /// Direct profiles, which no native screen holds.
  public static func answerName(
    model: String?, modelName: String?, models: ModelList?, botTitle: String?
  ) -> String? {
    if let botTitle { return botTitle }
    // A Hermes agent's id is the same on every connection: the name the
    // answer kept says which, unless it is only the id.
    let kept = modelName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    if let model, model.hasPrefix("hermes:agent:"), !kept.isEmpty, kept != model { return kept }
    if let model, let models {
      if let listed = (models.models + models.agents).first(where: { $0.id == model }) {
        return listed.name
      }
      if let agent = models.agentNames[model] { return agent }
    }
    return kept.isEmpty ? model : kept
  }

  // MARK: Hermes tool statuses (`hermes_tool_statuses.json`)

  /// A grouped response's status lines, each row's, with the Hermes tool
  /// lines of all its rows moved onto the first row that has one, after
  /// that row's other lines; nil when nothing moves (fewer than two tool
  /// lines). (`groupHermesToolStatuses`)
  public static func groupHermesToolStatuses<S>(
    _ histories: [[S]], isTool: (S) -> Bool
  ) -> [[S]]? {
    var tools: [S] = []
    var owner: Int?
    for (index, lines) in histories.enumerated() {
      let rowTools = lines.filter(isTool)
      if owner == nil, !rowTools.isEmpty { owner = index }
      tools += rowTools
    }
    guard tools.count > 1, let owner else { return nil }
    return histories.enumerated().map { index, lines in
      let others = lines.filter { !isTool($0) }
      return index == owner ? others + tools : others
    }
  }

  /// Whether a row of a grouped response, its tool lines moved away, has
  /// nothing left to show and is drawn as nothing.
  /// (`canCollapseGroupedAssistantRow`; `other` counts what the wire turns
  /// a stored answer's output items into: reasoning, tool calls and other
  /// blocks.)
  public static func collapsesGroupedRow(
    header: Bool, bar: Bool, content: String, statuses: Int, files: Int, followUps: Int,
    error: Bool, sources: Int, codeExecutions: Int, other: Int, embeds: Int
  ) -> Bool {
    !header && !bar && content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && statuses == 0 && files == 0 && followUps == 0 && !error && sources == 0
      && codeExecutions == 0 && other == 0 && embeds == 0
  }

  /// What a run of Hermes tool lines did, as a status row names it: each
  /// tool once, with a count when it ran more than once (`terminal (2),
  /// web_search`). (`hermesToolGroupSummary`)
  public static func hermesToolSummary(_ statuses: [MessageStatusDto], unnamedTool: String) -> String {
    var order: [String] = []
    var counts: [String: Int] = [:]
    for status in statuses {
      let action = String((status.action ?? "").dropFirst("hermes_tool_".count))
      var name = action
      if action.hasPrefix("opaque") {
        // An opaque tool goes by the start of its description. The wire
        // sends an empty one where the core has none.
        var description = status.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cut = description.range(of: #"\s(?:·|failed)"#, options: .regularExpression) {
          description = String(description[..<cut.lowerBound])
        }
        description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        name = description.isEmpty ? unnamedTool : description
      }
      if counts[name] == nil { order.append(name) }
      counts[name, default: 0] += 1
    }
    return order.map { counts[$0]! > 1 ? "\($0) (\(counts[$0]!))" : $0 }.joined(separator: ", ")
  }

  static func isHermesTool(_ status: MessageStatusDto) -> Bool {
    status.action?.hasPrefix("hermes_tool_") ?? false
  }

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

  /// The core's `assistantContentLooksLikeError`: an answer's text that
  /// reads as an error names its Regenerate button Retry (held to
  /// `error_wording.json`'s `looksLikeError`).
  public static func contentLooksLikeError(_ content: String) -> Bool {
    content.contains("⚠️") || content.contains("Error") || content.contains("timeout")
      || content.contains("retry options")
  }
}
