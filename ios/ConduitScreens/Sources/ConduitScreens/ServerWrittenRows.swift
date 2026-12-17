import ConduitProtocol
import ConduitStrings

/// A message Open WebUI's server wrote into the chat (a sub-agent's report,
/// a timer that fired, a message another chat sent), as its web client draws
/// it: a quiet disclosure for each row, collapsed, that opens to what it
/// holds, never the user's bubble. Each rides as a `details` block whose
/// `type` names its kind and outcome, `name` its title and `summary` its
/// duration; `TranscriptWords.title` words its line.
enum ServerWrittenRows {
  static let typePrefix = "conduit-server-row:"

  /// The parts of `message`'s row; nil when the server did not write it.
  static func parts(_ message: ChatMessageDto) -> [TranscriptRow.Part]? {
    guard !message.serverRows.isEmpty else { return nil }
    return message.serverRows.map { row in
      .block(
        MessageBlockDto(
          kind: .details, summary: row.duration, done: true, body: row.body, name: row.title,
          type: typePrefix + row.kind.rawValue + ":" + (row.outcome?.rawValue ?? "")))
    }
  }

  /// Whether `block` is a timer's row: its body is the prompt as written,
  /// plain text, as the web draws it.
  static func isTimer(_ block: MessageBlockDto) -> Bool { block.type == typePrefix + "timer:" }

  /// The markdown bodies of `row`'s reports and messages that are open
  /// (`open` given an item's id), whose links VoiceOver reaches as actions.
  static func openedMarkdown(_ row: TranscriptRow, open: (String) -> Bool) -> [String] {
    row.parts.enumerated().compactMap { index, part in
      guard case .block(let block) = part, block.type?.hasPrefix(typePrefix) == true, !isTimer(block),
        open("\(row.id)/p\(index)")
      else { return nil }
      return block.body
    }
  }

  /// The line of a block [parts] made; nil for any other block.
  static func line(_ block: MessageBlockDto, _ strings: ConduitStrings) -> String? {
    guard let type = block.type, type.hasPrefix(typePrefix) else { return nil }
    let tag = type.dropFirst(typePrefix.count).split(separator: ":", omittingEmptySubsequences: false)
    let title = block.name ?? ""
    let body = (block.body ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    switch tag.first {
    case "subagent":
      let how =
        switch tag.dropFirst().first {
        case "finished": strings.subAgentFinished
        case "stopped": strings.subAgentStopped
        default: strings.subAgentFailed
        }
      return [how, title, block.summary ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    case "timer": return "\(strings.chatTimer) · \(body)"
    // A message, or a kind newer than this app: its title and text.
    default: return "\(title) · \(body)"
    }
  }
}
