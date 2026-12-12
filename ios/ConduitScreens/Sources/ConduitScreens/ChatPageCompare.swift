import ConduitProtocol
import Foundation

/// A Compare Models answer's own calls, for the chat the page shows: Stop
/// This Response (`turns.stop` with the answer's id), Merge Responses and
/// Stop Merging (`turns.merge`). One call per answer at a time; a reply once
/// the page shows another chat or account does nothing there. The answers
/// themselves are read again on `chats.changed`, and a merge streams in on
/// `messages.merge`.
@MainActor
public final class ChatCompareActions {
  public enum Failure: Equatable, Sendable {
    /// The server did not stop the answer, which still runs.
    case stop
    /// The server has no merge.
    case unavailable
    /// An answer to merge is unfinished, failed, or without text, or one
    /// already runs.
    case notMergeable
    /// The account or the chat changed while it merged.
    case ownerChanged
    case failed
  }

  public enum Outcome: Equatable, Sendable {
    case done
    /// Not sent, nothing to stop, or answered for a chat or account the
    /// page no longer shows.
    case ignored
    case failed(Failure)
  }

  private let client: ScreenHostClient
  /// The chat the page shows now, and its counter (`TranscriptModel`'s
  /// `chatId` and `conversation`).
  private let current: () -> (chatId: String?, conversation: Int)
  private let accounts: AccountChanges
  /// The calls out, by answer for a Stop and by message for a merge.
  private var busy: Set<String> = []

  /// The chat and account a control acts for, taken as it is used: a call
  /// goes, and its answer counts, only while the page still shows them.
  public struct Owner: Equatable, Sendable {
    var chatId: String
    var conversation: Int
    var accounts: Int
  }

  public init(client: ScreenHostClient, current: @escaping () -> (chatId: String?, conversation: Int)) {
    self.client = client
    self.current = current
    accounts = AccountChanges(client)
  }

  /// What a control used now acts for; nil on a new chat.
  public func owner() -> Owner? {
    let now = current()
    return now.chatId.map { Owner(chatId: $0, conversation: now.conversation, accounts: accounts.count) }
  }

  private func owns(_ owner: Owner) -> Bool {
    let now = current()
    return now.chatId == owner.chatId && now.conversation == owner.conversation && accounts.count == owner.accounts
  }

  /// Stops one answer of a run, the others running on.
  public func stop(_ answerId: String, for owner: Owner) async -> Outcome {
    await run(answerId, owner) { chatId in
      try await self.client.call(Methods.TurnsStop.self, StopTurn(chatId: chatId, messageId: answerId)).stopped
        ? .done : .ignored
    } failing: { _ in .stop }
  }

  /// Merges `sources`, in column order, onto `target`, the answer shown of
  /// `messageId`.
  public func merge(_ messageId: String, target: String, sources: [String], for owner: Owner) async -> Outcome {
    await run("merge/\(messageId)", owner) { chatId in
      _ = try await self.client.call(
        Methods.TurnsMerge.self, MergeTurn(chatId: chatId, messageId: messageId, targetId: target, sourceIds: sources))
      return .done
    } failing: { code in
      code == .invalidParams || code == .conflict || code == .notFound ? .notMergeable : .failed
    }
  }

  /// Stops the merge running onto `target`; what arrived is kept.
  public func stopMerge(_ messageId: String, target: String, for owner: Owner) async -> Outcome {
    await run("stop-merge/\(messageId)", owner) { chatId in
      _ = try await self.client.call(
        Methods.TurnsMerge.self, MergeTurn(chatId: chatId, messageId: messageId, targetId: target, stop: true))
      return .done
    } failing: { _ in .failed }
  }

  /// Why a merge ended without one (`MergeProgress.error`).
  public static func failure(merge error: String) -> Failure {
    switch error {
    case "unavailable": .unavailable
    case "notMergeable", "busy": .notMergeable
    case "ownerChanged": .ownerChanged
    default: .failed
    }
  }

  private func run(
    _ key: String, _ owner: Owner, _ call: (String) async throws -> Outcome, failing: (ErrorCode?) -> Failure
  ) async -> Outcome {
    guard owns(owner), !busy.contains(key) else { return .ignored }
    busy.insert(key)
    defer { busy.remove(key) }
    var outcome: Outcome
    do {
      outcome = try await call(owner.chatId)
    } catch {
      let code = (error as? RpcError)?.code
      // Signed out meanwhile: nothing of it to say.
      outcome = code == .sessionExpired ? .ignored : .failed(failing(code))
    }
    return owns(owner) ? outcome : .ignored
  }
}

#if os(iOS)
  import ConduitStrings
  import UIKit

  /// What a Compare Models answer's controls ask the page for.
  enum CompareAsk {
    /// Stop This Response, for the answer drawn.
    case stop(String)
    /// Merge Responses, or Stop Merging, on a row.
    case merge(String)
    case stopMerge(String)
  }

  /// The page's side of a Compare Models answer: each call for the chat the
  /// page shows as it is asked, the merge sheet among what closes with that
  /// chat (`chatOpened`), and every refusal said through the notices.
  extension ChatPageContentController {
    func compare(_ ask: CompareAsk) {
      guard let actions = compareActions, let model, let owner = actions.owner() else { return }
      let conversation = owner.conversation
      switch ask {
      case .stop(let answerId):
        Task { [weak self] in self?.said(await actions.stop(answerId, for: owner), conversation) }
      case .stopMerge(let rowId):
        guard let message = model.stored.first(where: { $0.id == rowId }) else { return }
        let target = TranscriptCompare.shownId(message, version: model.activeVersions[rowId])
        Task { [weak self] in self?.said(await actions.stopMerge(rowId, target: target, for: owner), conversation) }
      case .merge(let rowId):
        guard let message = model.stored.first(where: { $0.id == rowId }),
          let columns = model.rows.first(where: { $0.id == rowId })?.columns
        else { return }
        let target = TranscriptCompare.shownId(message, version: model.activeVersions[rowId])
        let candidates = TranscriptCompare.candidates(message, columns: columns)
        let merge: ([String]) -> Void = { [weak self] sources in
          Task { [weak self] in
            self?.said(await actions.merge(rowId, target: target, sources: sources, for: owner), conversation)
          }
        }
        // Two answers are all there is to choose; with more, the person
        // picks, as Flutter's page asks.
        guard candidates.count > 2 else { return merge(candidates.map(\.column.answerId)) }
        let words = TranscriptWords(strings)
        let sheet = ChatMergeSheet(
          candidates: candidates.map { (id: $0.column.answerId, title: words.column($0.column, of: columns.columns), text: $0.text) },
          strings: strings, merge: merge)
        composer.endEditing()
        dress(sheet)
        sheets.merge = sheet
        chatOpened.add(sheet)
        presentOnTop(sheet)
      }
    }

    /// Says a merge's end without one, while its chat shows.
    func mergeFailed(_ error: String) {
      say(Self.words(ChatCompareActions.failure(merge: error), strings), conversation: model?.conversation)
    }

    private func said(_ outcome: ChatCompareActions.Outcome, _ conversation: Int) {
      guard case .failed(let failure) = outcome else { return }
      say(Self.words(failure, strings), conversation: conversation)
    }

    static func words(_ failure: ChatCompareActions.Failure, _ strings: ConduitStrings) -> String {
      switch failure {
      case .stop: strings.chatStopResponseFailed
      case .unavailable: strings.chatMergeErrorUnavailable
      case .notMergeable: strings.chatMergeErrorNotMergeable
      case .ownerChanged: strings.chatMergeErrorOwnerChanged
      case .failed: strings.chatMergeErrorFailed
      }
    }
  }
#endif
