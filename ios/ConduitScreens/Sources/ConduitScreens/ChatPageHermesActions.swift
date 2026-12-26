import ConduitProtocol
import Foundation

/// What the native chat page's More menu calls for a Hermes chat's session:
/// the calls the Hermes list makes (`hermes.sessions.update`,
/// `hermes.renameSession`, `hermes.deleteSession`), under the page's owner
/// rule (`ChatPageActions`). A pick once the page shows another chat or
/// account, or for another session than the menu's, sends nothing; so does
/// a second pick while one is out. Deleting the open session leaves its chat
/// (the core's `deleteHermesSessionLeavingIt`); archiving it keeps it open.
@MainActor
public final class ChatPageHermesActions: HermesRowActing {
  private let client: ScreenHostClient
  private let page: ChatPageActions
  /// What the menu was built for: the chat as the page showed it, and its
  /// session.
  private var bound: (owner: ChatPageActions.Owner, session: HermesSessionRef)?
  /// A call is out.
  private var acting = false

  /// Says an action that did not happen, in the Hermes list's words.
  public var onFailure: ((HermesActionFailure) -> Void)?

  public init(client: ScreenHostClient, page: ChatPageActions) {
    self.client = client
    self.page = page
  }

  /// Session `sessionId` of chat `chatId` as Hermes lists it, archived
  /// ones included: nil where no list holds it (a hidden session), the read
  /// failed, or the page shows another chat or account by its answer.
  public func session(_ sessionId: String, of chatId: String) async -> HermesSessionDto? {
    guard let owner = page.owner(of: chatId),
      let lists = try? await client.call(Methods.HermesSessions.self),
      page.stillOwns(owner)
    else { return nil }
    return (lists.sessions + lists.archived).first { $0.id == sessionId }
  }

  /// The menu is built for `chatId`, session `session`, as the page shows
  /// it now.
  public func bind(_ chatId: String, session: HermesSessionRef) {
    bound = page.owner(of: chatId).map { ($0, session) }
  }

  public func setPinned(_ session: HermesSessionRef, _ pinned: Bool) async {
    await update(session, session.update(pinned: pinned))
  }

  public func setArchived(_ session: HermesSessionRef, _ archived: Bool) async {
    await update(session, session.update(archived: archived))
  }

  /// Mark as Unread (true) or Mark as Read (false), kept on the gateway.
  public func setUnread(_ session: HermesSessionRef, _ unread: Bool) async {
    await update(session, session.update(unread: unread))
  }

  public func rename(_ session: HermesSessionRef, to title: String) async {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    await run(session, failing: .rename) {
      _ = try await $0.call(Methods.HermesRenameSession.self, session.rename(trimmed))
    }
  }

  public func delete(_ session: HermesSessionRef) async {
    await run(session, failing: .delete) {
      _ = try await $0.call(Methods.HermesDeleteSession.self, session)
    }
  }

  /// Never offered on the page.
  public func hide(_ session: HermesSessionRef) async {}
  public func fork(_ session: HermesSessionRef) async {}

  private func update(_ session: HermesSessionRef, _ change: HermesSessionUpdate) async {
    await run(session, failing: .update) {
      _ = try await $0.call(Methods.HermesSessionsUpdate.self, change)
    }
  }

  /// Runs `call` for `session` while the page still shows the chat the
  /// menu was built for, one at a time. A failure is said, unless the
  /// account it was for has gone. Another Hermes connection in use is said,
  /// too: the account is the same.
  private func run(
    _ session: HermesSessionRef, failing: HermesActionFailure, _ call: (ScreenHostClient) async throws -> Void
  ) async {
    guard !acting, let bound, bound.session == session, page.stillOwns(bound.owner) else { return }
    acting = true
    defer { acting = false }
    do {
      try await call(client)
    } catch {
      let refusal = error as? RpcError
      guard refusal?.code != .sessionExpired || refusal?.args["connection"] != nil,
        page.sameAccount(as: bound.owner)
      else { return }
      onFailure?(.failed(failing, error))
    }
  }
}
