import ConduitProtocol
import Foundation

/// What the native chat page's composer does, by the send table in the
/// stage's design note: Send, Stop, or the standard chat page, which holds
/// the choices this composer does not have yet.
public enum ComposerRules {
  /// The round button at the composer's end.
  public enum Button: Equatable, Sendable {
    case send(enabled: Bool)
    /// An answer runs and nothing is typed.
    case stop
  }

  /// What a tap on the button, or a key that sends, does.
  public enum Tap: Equatable, Sendable {
    case none
    /// The text as it goes out: trimmed.
    case send(String)
    case stop
    /// An answer runs and something is typed: queueing it, sending it
    /// next or steering are the standard page's, which gets the text.
    case stepAside
  }

  public static func button(text: String, answering: Bool) -> Button {
    let typed = !trimmed(text).isEmpty
    if answering, !typed { return .stop }
    return .send(enabled: typed)
  }

  public static func tap(text: String, answering: Bool) -> Tap {
    let words = trimmed(text)
    if words.isEmpty { return answering ? .stop : .none }
    return answering ? .stepAside : .send(words)
  }

  /// Return on a hardware keyboard, with what was held.
  public enum Key: Sendable {
    case plain
    case shift
    case command
  }

  /// Whether a Return sends: ⌘↩ always, ↩ with the app's Send on Enter,
  /// ⇧↩ never (a new line). The on-screen Return is always a new line.
  public static func sends(_ key: Key, sendOnEnter: Bool) -> Bool {
    switch key {
    case .command: true
    case .plain: sendOnEnter
    case .shift: false
    }
  }

  static func trimmed(_ text: String) -> String {
    text.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

/// Why a message sent from the page did not go.
public enum NotSent: Equatable, Sendable {
  /// No model to send with.
  case noModels
  /// A reply is still running in the chat.
  case replyRunning
  /// The chat's backend is signed out or not set up.
  case notReady
  /// Flutter's composer holds files or context for its next message: the
  /// standard page shows them, and the page steps aside with the text.
  case composerHolds
  /// The app opened another chat while it was on its way.
  case chatClosed
  case failed

  public init(_ error: Error) {
    guard let error = error as? RpcError else {
      self = .failed
      return
    }
    switch error.code {
    case .conflict:
      switch error.args["reason"] {
      case "composerHolds": self = .composerHolds
      case "closed": self = .chatClosed
      default: self = .replyRunning
      }
    case .unsupported: self = .noModels
    case .unauthenticated, .notFound, .sessionExpired: self = .notReady
    default: self = .failed
    }
  }
}

/// The draft the page shares with Flutter's composer, which keeps it: what
/// the page shows, for which chat, and its own edits counted. What Flutter
/// tells is taken only once Flutter has every edit typed here, so an older
/// echo never overwrites newer typing.
public struct SharedDraft: Equatable, Sendable {
  public private(set) var text = ""
  public private(set) var chatId: String?
  public private(set) var revision = 0

  public init() {}

  /// Another chat shows: nothing of the last one's draft stays in view.
  /// True when that cleared the text.
  public mutating func show(chat: String?) -> Bool {
    guard chat != chatId else { return false }
    chatId = chat
    let had = !text.isEmpty
    text = ""
    return had
  }

  /// The person changed the text: the edit's number, to send with it.
  public mutating func edit(_ text: String) -> Int {
    self.text = text
    revision += 1
    return revision
  }

  /// What Flutter's composer holds now. The text the page shows from now
  /// on, or nil to keep what it shows.
  public mutating func told(draft: String, chatId draftChat: String?, revision taken: Int) -> String? {
    guard taken == revision, draftChat == chatId, draft != text else { return nil }
    text = draft
    return draft
  }
}

/// Whether an answer's bar offers Regenerate (Retry on an error answer),
/// by the core's footer rule (`assistantFooterActions`, held to
/// `footer_actions.json`) for the facts the page has.
public enum RegenerateOffer: Equatable, Sendable {
  case hidden
  case offered(enabled: Bool, retry: Bool)

  public static func choose(
    readOnly: Bool, voiceReply: Bool = false, allowsRegenerate: Bool, regenerateAvailable: Bool,
    chatStreaming: Bool, rowStreaming: Bool, responseCompleted: Bool, isError: Bool
  ) -> Self {
    guard !readOnly, !voiceReply, allowsRegenerate else { return .hidden }
    let enabled =
      regenerateAvailable && (!chatStreaming || (rowStreaming && responseCompleted))
    return .offered(enabled: enabled, retry: isError)
  }

  /// Not in a coding agent's chat, nor on an answer a coding agent wrote
  /// (`assistantAllowsRegenerate`).
  public static func allows(chatRegenerates: Bool, answerModel: String?) -> Bool {
    chatRegenerates && !isTerminalAgentModelId(answerModel)
  }

  /// The core's `isTerminalAgentModelId`: `agent:<terminal>:<provider>:<model>`,
  /// the terminal and model percent-encoded, none of the three empty.
  static func isTerminalAgentModelId(_ id: String?) -> Bool {
    guard let id, id.hasPrefix("agent:") else { return false }
    let rest = Substring(id.dropFirst("agent:".count))
    guard let first = rest.firstIndex(of: ":"), first > rest.startIndex else { return false }
    let afterFirst = rest.index(after: first)
    guard let second = rest[afterFirst...].firstIndex(of: ":"), second > afterFirst,
      rest.index(after: second) < rest.endIndex
    else { return false }
    guard let terminal = String(rest[..<first]).removingPercentEncoding,
      let model = String(rest[rest.index(after: second)...]).removingPercentEncoding
    else { return false }
    return !terminal.isEmpty && !rest[afterFirst..<second].isEmpty && !model.isEmpty
  }
}

/// The room a list keeps under its end while the question sent from the
/// page is its last: enough for that question to sit at the list's top
/// (`visibleHeight` is what shows between the bars), none once what
/// follows it fills the view.
public enum PinnedTurn {
  public static func endSpace(visibleHeight: Double, questionTop: Double, contentEnd: Double) -> Double {
    max(0, visibleHeight - (contentEnd - questionTop))
  }
}
