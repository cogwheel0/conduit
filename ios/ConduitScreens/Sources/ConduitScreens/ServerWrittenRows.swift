import ConduitProtocol
import ConduitStrings

/// A message Open WebUI's server wrote into the chat (a sub-agent's report,
/// a timer that fired, a message another chat sent, a command's result), as
/// its web client draws it: a quiet disclosure for each row, collapsed, that opens to what it
/// holds, never the user's bubble. Each rides as a `details` block whose
/// `type` names its kind and outcome, `name` its title, `summary` its
/// duration or a failed command's exit code, and `id` a report's own chat;
/// `TranscriptWords.title` words its line.
enum ServerWrittenRows {
  static let typePrefix = "conduit-server-row:"

  /// The parts of `message`'s row; nil when the server did not write it.
  static func parts(_ message: ChatMessageDto) -> [TranscriptRow.Part]? {
    guard !message.serverRows.isEmpty else { return nil }
    return message.serverRows.map { row in
      .block(
        MessageBlockDto(
          kind: .details, summary: row.exitCode.map(String.init) ?? row.duration, done: true, body: row.body,
          id: row.chatId, name: row.title, type: typePrefix + row.kind.rawValue + ":" + (row.outcome?.rawValue ?? "")))
    }
  }

  /// The sub-agent chat an opened report's Thread opens; nil for any other
  /// block.
  static func threadChat(_ block: MessageBlockDto) -> String? {
    guard block.type?.hasPrefix(typePrefix + "subagent:") == true, let chat = block.id, !chat.isEmpty else {
      return nil
    }
    return chat
  }

  /// Whether `block` is a timer's row: its body is the prompt as written,
  /// plain text, as the web draws it.
  static func isTimer(_ block: MessageBlockDto) -> Bool { block.type == typePrefix + "timer:" }

  /// Whether `block` is a command's row: its body is the command's output,
  /// plain text in a fixed width, and it opens even with none.
  static func isCommand(_ block: MessageBlockDto) -> Bool {
    block.type?.hasPrefix(typePrefix + "process:") == true
  }

  /// A command's output up to this many characters is laid out whole and
  /// sized to fit its box; a longer one (up to 100,000 by the server's
  /// default) scrolls in a box of its own whose text is laid out where it
  /// shows.
  static let outputLaidOutWhole = 4_000

  /// Whether `output` takes the box whose text is laid out where it shows.
  static func outputScrollsLazily(_ output: String) -> Bool { output.utf16.count > outputLaidOutWhole }

  /// The markdown bodies of `row`'s reports and messages that are open
  /// (`open` given an item's id), whose links VoiceOver reaches as actions.
  static func openedMarkdown(_ row: TranscriptRow, open: (String) -> Bool) -> [String] {
    row.parts.enumerated().compactMap { index, part in
      guard case .block(let block) = part, block.type?.hasPrefix(typePrefix) == true, !isTimer(block),
        !isCommand(block), open("\(row.id)/\(row.piece(index))")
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
    case "process":
      let how =
        switch tag.dropFirst().first {
        case "finished": strings.commandFinished
        case "lost": strings.commandLost
        default: strings.commandFailed
        }
      let command = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
      return [how, command, block.summary ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    // A message, or a kind newer than this app: its title and text.
    default: return "\(title) · \(body)"
    }
  }
}
