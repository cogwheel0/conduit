import ConduitProtocol
import Foundation

extension ChatApprovalModel {
  /// A LibreChat run's tool call waiting on the person (`libreChatToolCall`):
  /// answered with one of the decisions the server allows, `approve`,
  /// `reject`, `edit` (with the arguments, a JSON object) or `respond` (with
  /// what the tool returns instead).
  public struct LibreChatTool: Equatable, Sendable {
    public var requestId: String
    public var chatId: String
    /// The tool's name; empty when the server gave none.
    public var tool: String
    public var description: String
    /// The arguments as shown, untrusted text; empty when there are none.
    public var arguments: String
    /// What an edit starts from: the arguments as JSON.
    public var editable: String
    /// The decisions it may be answered with, in the server's order.
    public var decisions: [String]
    /// The last answer could not be sent: answer again.
    public var failed: Bool
    /// Set with `failed` when Tailscale held it back.
    public var heldBack: AlwaysRefusal?
    /// Why the services did not take the last answer (`invalidArguments`,
    /// `empty`, `notAllowed`).
    public var refusal: String?
    /// The last answer, to put back where it was typed.
    public var again: LibreChatAgain?

    /// The arguments as the card shows them, cut past
    /// [McpApproval.argumentsLimit] characters.
    public var shownArguments: String {
      arguments.count > McpApproval.argumentsLimit
        ? String(arguments.prefix(McpApproval.argumentsLimit)) + "…" : arguments
    }

    static let known: Set<String> = ["approve", "reject", "edit", "respond"]
  }

  /// What a LibreChat question card says beyond its one question.
  public struct LibreChatAsk: Equatable, Sendable {
    public struct Progress: Equatable, Sendable {
      public var current: Int
      public var total: Int
    }

    /// The question.
    public var title: String
    /// Its place among the questions the run asked, when there are several.
    public var progress: Progress?
    public var failed: Bool
    public var heldBack: AlwaysRefusal?
    public var refusal: String?
    public var again: LibreChatAgain?
  }

  /// An answer to put back on a card the services put again: the choice it
  /// went with, and its text (the arguments, the response, the places picked
  /// as a JSON list, or the words).
  public struct LibreChatAgain: Equatable, Sendable {
    public var choice: String
    public var text: String
  }

  /// A LibreChat tool call for the app's open chat, as the request puts it.
  static func libreChatTool(_ request: UiRequest) -> LibreChatTool? {
    guard request.kind == .libreChatToolCall, let chatId = chat(of: request) else { return nil }
    var decisions: [String] = []
    if case .array(let list) = request.detail["allowedDecisions"] {
      for case .string(let name) in list where LibreChatTool.known.contains(name) && !decisions.contains(name) {
        decisions.append(name)
      }
    }
    let marks = Marks(request)
    var again: LibreChatAgain?
    if let typed = marks.typed {
      switch marks.refusal {
      case "invalidArguments": again = LibreChatAgain(choice: "edit", text: typed)
      case "empty": again = LibreChatAgain(choice: "respond", text: typed)
      default: break
      }
    }
    return LibreChatTool(
      requestId: request.requestId, chatId: chatId, tool: request.messageArgs["title"] ?? "",
      description: (request.messageArgs["message"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
      arguments: marks.text("arguments"), editable: marks.text("editableArguments"), decisions: decisions,
      failed: marks.failed, heldBack: marks.heldBack, refusal: marks.refusal, again: again)
  }

  /// A LibreChat question for the app's open chat, as the request puts it:
  /// one question whose choices' values are their places in
  /// `detail.options`, which is how the page answers them (the services send
  /// the options' own values).
  static func libreChatQuestion(_ request: UiRequest) -> Question? {
    guard request.kind == .libreChatQuestion, let chatId = chat(of: request) else { return nil }
    let marks = Marks(request)
    var choices: [ClarifyChoice] = []
    if case .array(let options) = request.detail["options"] {
      for (place, option) in options.enumerated() {
        guard case .object(let fields) = option, case .string(let label) = fields["label"] else { continue }
        choices.append(ClarifyChoice(value: String(place), label: label, recommended: false))
      }
    }
    var multiSelect = false
    if case .bool(let flag) = request.detail["multiSelect"] { multiSelect = flag }
    let text = marks.text("question").isEmpty ? (request.messageArgs["title"] ?? "") : marks.text("question")
    var progress: LibreChatAsk.Progress?
    if let raw = request.messageArgs["progress"] {
      let parts = raw.split(separator: "/").compactMap { Int($0) }
      if parts.count == 2, parts[0] >= 1, parts[0] <= parts[1], parts[1] > 1 {
        progress = LibreChatAsk.Progress(current: parts[0], total: parts[1])
      }
    }
    // What was sent comes back as typed: the places picked, as a list, or
    // the words.
    var again: LibreChatAgain?
    if let typed = marks.typed, marks.refusal == "empty" {
      let places = (try? JSONDecoder().decode([Int].self, from: Data(typed.utf8))) != nil
      again = LibreChatAgain(choice: places ? "options" : "answer", text: typed)
    }
    return Question(
      requestId: request.requestId, chatId: chatId, prompt: marks.text("description"),
      kind: .clarify([
        ClarifyQuestion(
          id: request.requestId, text: text, choices: choices, multiSelect: multiSelect, locked: false,
          lockedAnswer: nil)
      ]),
      libreChat: LibreChatAsk(
        title: text, progress: progress, failed: marks.failed, heldBack: marks.heldBack, refusal: marks.refusal,
        again: again))
  }

  /// The chat a LibreChat request is for: `messageArgs.chatId`, or the
  /// `detail.chatId` the other kinds name it by.
  private static func chat(of request: UiRequest) -> String? {
    if let chatId = request.messageArgs["chatId"], !chatId.isEmpty { return chatId }
    if case .string(let chatId) = request.detail["chatId"], !chatId.isEmpty { return chatId }
    return nil
  }

  /// Why a LibreChat card is put again, and what was typed, as the request
  /// marks it.
  private struct Marks {
    let detail: [String: JSONValue]
    init(_ request: UiRequest) { detail = request.detail }

    func text(_ key: String) -> String {
      if case .string(let value) = detail[key] { return value }
      return ""
    }

    var failed: Bool { detail["failed"] == .bool(true) }
    var heldBack: AlwaysRefusal? { AlwaysRefusal(heldBack: detail) }
    var refusal: String? { text("refusal").isEmpty ? nil : text("refusal") }
    var typed: String? {
      if case .string(let value) = detail["typed"] { return value }
      return nil
    }
  }
}

/// A card's controls taking its kept answer ([ChatApprovalModel.LibreChatAgain]):
/// once for each answer that comes, and only into controls the person has
/// not touched since. One may come to a card already shown, when its failed
/// call returns after a new session put the card again.
struct LibreChatAgainFill: Equatable {
  private var taken: ChatApprovalModel.LibreChatAgain?

  /// The answer to put in the controls now, if any.
  mutating func take(_ again: ChatApprovalModel.LibreChatAgain?, touched: Bool) -> ChatApprovalModel.LibreChatAgain? {
    guard let again, again != taken else { return nil }
    taken = again
    return touched ? nil : again
  }
}

/// Whether text typed for a LibreChat tool call's Edit is a JSON object,
/// the only arguments LibreChat runs a tool with, exactly as the core's
/// `LibreChatPauseController.editedArguments` (Dart's `jsonDecode`) decides:
/// checked while the person edits, so a refusal needs no round trip. Held
/// to the core's cases (`librechat_edited_arguments.json`). Foundation's
/// parsers differ from Dart's there (they take trailing commas and a
/// leading byte-order mark, and refuse a lone surrogate escape and a number
/// past a double), so this reads the grammar itself.
enum LibreChatEditedArguments {
  static func isObject(_ text: String) -> Bool {
    var reader = Reader(Array(text.utf8))
    reader.space()
    guard reader.peek == UInt8(ascii: "{"), reader.value() else { return false }
    reader.space()
    return reader.atEnd
  }

  private struct Reader {
    let bytes: [UInt8]
    var at = 0
    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var atEnd: Bool { at == bytes.count }
    var peek: UInt8? { at < bytes.count ? bytes[at] : nil }

    /// JSON's whitespace only: space, tab, line feed, carriage return.
    mutating func space() {
      while let byte = peek, byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D { at += 1 }
    }

    mutating func take(_ byte: UInt8) -> Bool {
      guard peek == byte else { return false }
      at += 1
      return true
    }

    mutating func word(_ word: String) -> Bool {
      let expected = Array(word.utf8)
      guard bytes.count - at >= expected.count, Array(bytes[at..<at + expected.count]) == expected else { return false }
      at += expected.count
      return true
    }

    mutating func value(depth: Int = 0) -> Bool {
      guard depth < 512 else { return false }
      space()
      switch peek {
      case UInt8(ascii: "{"):
        at += 1
        space()
        if take(UInt8(ascii: "}")) { return true }
        repeat {
          space()
          guard string() else { return false }
          space()
          guard take(UInt8(ascii: ":")), value(depth: depth + 1) else { return false }
          space()
        } while take(UInt8(ascii: ","))
        return take(UInt8(ascii: "}"))
      case UInt8(ascii: "["):
        at += 1
        space()
        if take(UInt8(ascii: "]")) { return true }
        repeat {
          guard value(depth: depth + 1) else { return false }
          space()
        } while take(UInt8(ascii: ","))
        return take(UInt8(ascii: "]"))
      case UInt8(ascii: "\""): return string()
      case UInt8(ascii: "t"): return word("true")
      case UInt8(ascii: "f"): return word("false")
      case UInt8(ascii: "n"): return word("null")
      default: return number()
      }
    }

    mutating func string() -> Bool {
      guard take(UInt8(ascii: "\"")) else { return false }
      while let byte = peek {
        at += 1
        switch byte {
        case UInt8(ascii: "\""): return true
        case UInt8(ascii: "\\"):
          guard let escaped = peek else { return false }
          at += 1
          switch escaped {
          case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"), UInt8(ascii: "b"), UInt8(ascii: "f"),
            UInt8(ascii: "n"), UInt8(ascii: "r"), UInt8(ascii: "t"):
            continue
          case UInt8(ascii: "u"):
            // Any four hex digits: Dart takes a lone surrogate too.
            for _ in 0..<4 {
              guard let digit = peek, Self.isHex(digit) else { return false }
              at += 1
            }
          default: return false
          }
        default:
          if byte < 0x20 { return false }
        }
      }
      return false
    }

    /// `-?(0|[1-9][0-9]*)(.[0-9]+)?([eE][+-]?[0-9]+)?`, of any size.
    mutating func number() -> Bool {
      _ = take(UInt8(ascii: "-"))
      if take(UInt8(ascii: "0")) {
        if let byte = peek, Self.isDigit(byte) { return false }
      } else {
        guard digits() else { return false }
      }
      if take(UInt8(ascii: ".")), !digits() { return false }
      if take(UInt8(ascii: "e")) || take(UInt8(ascii: "E")) {
        if !take(UInt8(ascii: "+")) { _ = take(UInt8(ascii: "-")) }
        guard digits() else { return false }
      }
      return true
    }

    mutating func digits() -> Bool {
      let start = at
      while let byte = peek, Self.isDigit(byte) { at += 1 }
      return at > start
    }

    static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }
    static func isHex(_ byte: UInt8) -> Bool {
      isDigit(byte) || (byte >= 0x41 && byte <= 0x46) || (byte >= 0x61 && byte <= 0x66)
    }
  }
}
