import ConduitProtocol
import ConduitStrings
import Foundation

extension TranscriptModel {
  /// Runs the turn of `messageId`'s answer again, from where the core says it
  /// is written again (`ChatMessageDto.regenerateFrom`, none: from itself); the
  /// answer it replaces stays as a version. Without reasoning effort (Retry Without Reasoning
  /// Effort), the chat's saved effort and the picker's pick go back to
  /// automatic first, and the turn goes only once both have.
  public func regenerate(_ messageId: String, withoutReasoningEffort: Bool = false) async throws {
    guard let chatId else { return }
    let from =
      if let message = stored.first(where: { $0.id == messageId }) {
        message.regenerateFrom ?? messageId
      } else {
        rows.first { $0.id == messageId }?.group.first ?? messageId
      }
    _ = try await client.call(
      Methods.TurnsRegenerate.self,
      RegenerateTurn(chatId: chatId, messageId: from, withoutReasoningEffort: withoutReasoningEffort))
  }

  /// `held` with an older page before it. The page has held messages again when
  /// their answer starts further up now: only that start is taken from it, as
  /// the message itself can have been read anew since.
  static func joined(_ older: [ChatMessageDto], before held: [ChatMessageDto]) -> [ChatMessageDto] {
    let have = Set(held.map(\.id))
    let starts = Dictionary(
      older.filter { have.contains($0.id) }.map { ($0.id, $0.regenerateFrom) }, uniquingKeysWith: { $1 })
    return older.filter { !have.contains($0.id) }
      + held.map { message in
        guard let start = starts[message.id] ?? nil else { return message }
        var message = message
        message.regenerateFrom = start
        return message
      }
  }

  /// Fork, Branch from Here and Undo Last Turn on an answer's bar, as the
  /// core offered them for `message` when the chat was read
  /// (`ChatMessageDto.answer`: the chat's abilities, whose answer it is,
  /// whether it is the last), while nothing runs in the chat now (`idle`).
  /// With a version shown, Fork starts from that version, and only where
  /// the server keeps it as an alternative.
  static func offerHistory(_ facts: inout FooterFacts, _ message: ChatMessageDto?, version: Int?, idle: Bool) {
    guard idle, let message else { return }
    let offered = Set(message.answer?.footerActions.map(\.id) ?? [])
    facts.canFork = offered.contains(AnswerAction.fork.rawValue) && forkTarget(message, version: version) != nil
    facts.hermesBranch = offered.contains(AnswerAction.hermesBranch.rawValue)
    facts.hermesUndo = offered.contains(AnswerAction.hermesUndo.rawValue)
  }

  /// The message Fork starts from: the answer, or the version shown when
  /// it is one of the answer's stored alternatives (`siblingIds`), as
  /// Flutter's bar forks; nil for any other version.
  static func forkTarget(_ message: ChatMessageDto, version: Int?) -> String? {
    guard let version else { return message.id }
    guard message.versions.indices.contains(version) else { return nil }
    let id = message.versions[version].id
    return message.siblingIds.contains(id) ? id : nil
  }

  /// The message Fork on row `rowId`'s bar starts from now.
  public func forkTarget(of rowId: String) -> String? {
    guard let message = stored.first(where: { $0.id == rowId }) else { return nil }
    return Self.forkTarget(message, version: activeVersions[rowId])
  }
}

/// Fork, Branch from Here and Undo Last Turn on an answer's bar, for the
/// chat the page shows (`chats.fork`, `hermes.history.branch`,
/// `hermes.history.undo`). One call at a time: a second pick while one is
/// out sends nothing, and neither does a pick for a chat the page no longer
/// shows. What a call opens opens only while the page still shows the chat
/// it came from; what it says is said while the account is the same, as
/// Flutter's page says it from wherever the person went. Nothing of it
/// reaches another account.
@MainActor
public final class AnswerHistoryActions {
  public enum Outcome: Equatable, Sendable {
    /// Nothing sent; or answered for an account the page left, or with a
    /// chat to open once the page shows another.
    case ignored
    /// The fork, to open in the page's place (the app has not opened it).
    case openChat(String)
    /// The fork, which the app has opened already: the phone's host opens
    /// it where its chat was open, as Flutter's page does.
    case forkOpened
    /// A branch's new Hermes session, to open.
    case openSession(String)
    case undone
    /// Nothing to undo: nothing to say.
    case nothingUndone
    case failed(Failure)
  }

  public enum Failure: Equatable, Sendable {
    /// The core's reason for refusing a fork (`ChatBranchFailure`'s name);
    /// nil where the server gave none. `openWebUi`: an Open WebUI chat's
    /// fork, not a LibreChat copy.
    case fork(reason: String?, openWebUi: Bool)
    case branch
    case undo
    /// The server is set to Always use Tailscale, which isn't on.
    case refused(AlwaysRefusal)
  }

  private let client: ScreenHostClient
  /// The chat the page shows now, and its counter (`TranscriptModel`'s
  /// `chatId` and `conversation`).
  private let current: () -> (chatId: String?, conversation: Int)
  private let accounts: AccountChanges
  /// A call is out.
  public private(set) var acting = false

  public init(client: ScreenHostClient, current: @escaping () -> (chatId: String?, conversation: Int)) {
    self.client = client
    self.current = current
    accounts = AccountChanges(client)
  }

  /// Fork on answer `messageId` (the version shown, by `forkTarget`) of
  /// chat `chatId`. `openWebUi` says whose words a refusal takes.
  public func fork(_ messageId: String, of chatId: String, openWebUi: Bool) async -> Outcome {
    await run(chatId, failing: { .fork(reason: ($0 as? RpcError)?.args["reason"], openWebUi: openWebUi) }) { asked in
      let forked = try await self.client.call(Methods.ChatsFork.self, ForkChat(chatId: chatId, messageId: messageId))
      let now = self.current()
      if now.chatId == forked.chatId { return .forkOpened }
      return now.chatId == chatId && now.conversation == asked ? .openChat(forked.chatId) : .ignored
    }
  }

  /// Branch from Here on reply `messageId` of Hermes chat `chatId`.
  public func branch(_ messageId: String, of chatId: String) async -> Outcome {
    await run(chatId, failing: { _ in .branch }) { asked in
      let session = try await self.client.call(
        Methods.HermesHistoryBranch.self, HermesBranch(chatId: chatId, messageId: messageId))
      let now = self.current()
      return now.chatId == chatId && now.conversation == asked ? .openSession(session.id) : .ignored
    }
  }

  /// Undo Last Turn of Hermes chat `chatId`; the chat is read again when
  /// the host says it changed.
  public func undo(_ chatId: String) async -> Outcome {
    await run(chatId, failing: { _ in .undo }) { _ in
      try await self.client.call(Methods.HermesHistoryUndo.self, ChatRef(id: chatId)).ok ? .undone : .nothingUndone
    }
  }

  /// Runs `call` for chat `chatId` while the page shows it, with the
  /// page's counter as it was asked.
  private func run(
    _ chatId: String, failing failure: (Error) -> Failure, _ call: (Int) async throws -> Outcome
  ) async -> Outcome {
    let shown = current()
    guard !acting, shown.chatId == chatId else { return .ignored }
    let account = accounts.count
    acting = true
    defer { acting = false }
    let outcome: Outcome
    do {
      outcome = try await call(shown.conversation)
    } catch {
      // Signed out meanwhile: nothing of it is the next account's.
      if (error as? RpcError)?.code == .sessionExpired { return .ignored }
      outcome = .failed(AlwaysRefusal(error).map { .refused($0) } ?? failure(error))
    }
    return accounts.count == account ? outcome : .ignored
  }

  /// What the page says for `outcome`, in Flutter's words; nil for nothing.
  public static func words(_ outcome: Outcome, strings: ConduitStrings) -> String? {
    switch outcome {
    case .openChat, .forkOpened: strings.chatBranchForkOpened
    case .undone: strings.hermesUndoLastTurnDone
    case .failed(.branch): strings.hermesBranchFailed
    case .failed(.undo): strings.hermesUndoLastTurnFailed
    case .failed(.refused(let refusal)): refusal.words(strings)
    case .failed(.fork(let reason, let openWebUi)): forkRefusal(reason, openWebUi: openWebUi, strings: strings)
    case .ignored, .openSession, .nothingUndone: nil
    }
  }

  /// Flutter's `chatBranchFailureMessage`, by the core's reason.
  private static func forkRefusal(_ reason: String?, openWebUi: Bool, strings: ConduitStrings) -> String {
    switch reason {
    case "responseRunning", "forkConflict": strings.chatBranchWaitForResponse
    case "responseWaiting": strings.chatBranchWaitForSend
    case "unavailable": strings.chatBranchUnavailable
    case "messageNotFound", "notAnAlternative": strings.chatBranchMessageMissing
    case "offline": strings.chatForkOffline
    case "forkForbidden": strings.chatForkForbidden
    case "forkSourceMissing": strings.chatForkSourceMissing
    case "forkUnsupported": strings.chatForkUnsupported
    default: openWebUi ? strings.chatForkFailed : strings.libreChatCopyFailed
    }
  }
}

extension PageNotices {
  /// What the page says when the app could not open what it handed over
  /// under the transcript's chat counter `asked`: a notice about that chat
  /// only, dropped once the page shows another; nothing without a counter.
  public static func cannotOpen(_ text: String, asked conversation: Int?) -> Notice? {
    conversation.map { Notice(text: text, conversation: $0) }
  }
}

#if os(iOS)
  extension NativeChatPageController {
    /// The transcript's chat counter now: what a hand-off whose outcome
    /// comes back later (`sayCannotOpen(asked:)`) belongs to.
    public var conversation: Int? { page.model?.conversation }

    /// The app could not open what the page handed it (a branch's Hermes
    /// session): said while the page still shows the chat it was asked from.
    /// Flutter says why under the page, where it is not seen.
    public func sayCannotOpen(asked conversation: Int?) {
      guard let notice = PageNotices.cannotOpen(page.strings.errorMessage, asked: conversation) else { return }
      page.say(notice.text, conversation: notice.conversation)
    }
  }
#endif
