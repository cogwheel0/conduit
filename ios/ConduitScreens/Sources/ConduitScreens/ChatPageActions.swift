import ConduitProtocol
import Foundation

/// What the native chat page's More menu calls for the chat it shows: the
/// sidebar's chat actions (`ChatRowActing`), each over the protocol, bound to
/// the chat, the transcript's chat counter and the account the menu was
/// built for. A pick whose chat has gone (another opened, the account
/// changed) calls nothing, and an action that waits checks again before it
/// goes on; one already sent finishes, and says its failure unless the
/// account it was for has gone.
@MainActor
public final class ChatPageActions: ChatRowActing {
  private let client: ScreenHostClient
  /// The chat the page shows now, and its counter (`TranscriptModel`'s
  /// `chatId` and `conversation`).
  private let current: () -> (chatId: String?, conversation: Int)
  private let accounts: AccountChanges
  /// What the menu was built for.
  private var bound: Owner?

  /// Says an action that did not happen, in the sidebar's words.
  public var onFailure: ((ChatActionFailure) -> Void)?
  /// Opens a copy the page made (Duplicate), as the sidebar opens a chat.
  public var onOpenChat: ((String) -> Void)?
  /// Shares the chat (the page's own sheet).
  public var onShare: ((String) -> Void)?

  /// The folders Move offers, read when the menu was built: none until a
  /// read for the account now answers.
  public private(set) var folders: [FolderSummary] = []

  public init(client: ScreenHostClient, current: @escaping () -> (chatId: String?, conversation: Int)) {
    self.client = client
    self.current = current
    accounts = AccountChanges(client)
  }

  /// The menu is built for `chatId` as the page shows it now.
  public func bind(_ chatId: String) {
    bound = owner(of: chatId)
  }

  /// Reads the folders Move offers: the account's, as the list gives them.
  public func readFolders() async {
    let account = accounts.count
    folders = []
    guard let list = try? await client.call(Methods.ChatsList.self), accounts.count == account else { return }
    folders = list.folders
  }

  /// What a pick for `id` acts for: the menu's binding as it stands when
  /// the pick begins, nil once the page shows another chat or account. An
  /// action that waits compares with this, not with a binding made since.
  func pick(_ id: String) -> Owner? {
    guard let bound, bound.chatId == id, stillOwns(bound) else { return nil }
    return bound
  }

  public func setPinned(_ id: String, _ pinned: Bool) async {
    await run(id, failing: .pin) {
      _ = try await $0.call(Methods.ChatsSetPinned.self, SetChatFlag(id: id, value: pinned))
    }
  }

  public func setArchived(_ id: String, _ archived: Bool) async {
    await run(id, failing: archived ? .archive : .unarchive) {
      _ = try await $0.call(Methods.ChatsSetArchived.self, SetChatFlag(id: id, value: archived))
    }
  }

  public func delete(_ id: String) async {
    await run(id, failing: .delete) {
      _ = try await $0.call(Methods.ChatsDelete.self, ChatRef(id: id))
    }
  }

  public func rename(_ id: String, to title: String) async {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    await run(id, failing: .rename) {
      _ = try await $0.call(Methods.ChatsRename.self, RenameChat(id: id, title: trimmed))
    }
  }

  /// Never offered on the chat being read.
  public func markUnread(_ id: String) async {}

  /// A copy on its server, which opens unless another chat has meanwhile.
  public func duplicate(_ id: String) async {
    guard let owner = pick(id) else { return }
    do {
      let copy = try await client.call(Methods.ChatsClone.self, ChatRef(id: id))
      if stillOwns(owner) { onOpenChat?(copy.chatId) }
    } catch {
      say(ChatActionFailure.duplicate(error), error, owner)
    }
  }

  public func move(_ id: String, to folderId: String?) async {
    await run(id, failing: .move) {
      _ = try await $0.call(Methods.ChatsMove.self, MoveChat(chatId: id, folderId: folderId))
    }
  }

  public func moveToNewFolder(_ id: String, named name: String) async {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let owner = pick(id), !trimmed.isEmpty else { return }
    let created: FolderCreated
    do {
      created = try await client.call(Methods.FoldersCreate.self, CreateFolder(name: trimmed))
    } catch {
      say(.createFolder, error, owner)
      return
    }
    // Another chat or account by now: the folder was made, nothing moves.
    guard stillOwns(owner) else { return }
    folders = created.list.folders
    do {
      _ = try await client.call(
        Methods.ChatsMove.self, MoveChat(chatId: id, folderId: created.folder.id))
    } catch {
      say(.move, error, owner)
    }
  }

  public func generateTitle(_ id: String) async {
    guard let owner = pick(id) else { return }
    do {
      let generated = try await client.call(Methods.ChatsGenerateTitle.self, ChatRef(id: id))
      if case .none = generated.outcome, accounts.count == owner.accounts { onFailure?(.generateTitleNone) }
    } catch {
      say(.generateTitle, error, owner)
    }
  }

  public func share(_ id: String) async {
    guard pick(id) != nil else { return }
    onShare?(id)
  }

  // MARK: Share Chat

  /// What a pick or a sheet acts for: the chat, the transcript's counter
  /// (which changes whenever the page shows another chat, as when the
  /// account changes and the app's open chat with it) and the account
  /// changes the host announced.
  public struct Owner: Equatable, Sendable {
    public var chatId: String
    public var conversation: Int
    public var accounts: Int
  }

  /// What a sheet opened now for chat `id` acts for; nil when the page does
  /// not show it.
  public func owner(of id: String) -> Owner? {
    let now = current()
    guard now.chatId == id else { return nil }
    return Owner(chatId: id, conversation: now.conversation, accounts: accounts.count)
  }

  /// Whether `owner` is still the chat and account the page shows: checked
  /// before each request, and before a link is copied or handed on.
  public func stillOwns(_ owner: Owner) -> Bool {
    let now = current()
    return now.chatId == owner.chatId && now.conversation == owner.conversation
      && accounts.count == owner.accounts
  }

  /// Whether the account `owner` was for is still the one in use.
  func sameAccount(as owner: Owner) -> Bool { accounts.count == owner.accounts }

  /// What the chat's server holds for its link (`chats.share`, read); nil
  /// once the page shows another chat or account.
  public func readShare(_ owner: Owner) async throws -> ChatShare? {
    guard stillOwns(owner) else { return nil }
    let share = try await client.call(
      Methods.ChatsShare.self, ShareChat(id: owner.chatId, publish: false))
    return stillOwns(owner) ? share : nil
  }

  /// Makes or updates the link of `share`'s chat; after a read the server
  /// did not confirm, the link that read showed goes back with it. Nil when
  /// nothing was sent, or the page shows another chat or account by the
  /// answer: the link is then neither copied nor handed on.
  public func publish(_ share: ChatShare, _ owner: Owner) async throws -> ChatShare? {
    guard stillOwns(owner) else { return nil }
    let made = try await client.call(
      Methods.ChatsShare.self,
      ShareChat(
        id: owner.chatId, publish: true,
        unconfirmedShareId: share.confirmed ? nil : (share.shareId ?? "")))
    return stillOwns(owner) ? made : nil
  }

  /// Deletes the link: false when nothing was sent, or the page shows
  /// another chat or account by the answer.
  public func unshare(_ owner: Owner) async throws -> Bool {
    guard stillOwns(owner) else { return false }
    _ = try await client.call(Methods.ChatsUnshare.self, ChatRef(id: owner.chatId))
    return stillOwns(owner)
  }

  /// Who may open the link, chosen: nil when nothing was sent, or the page
  /// shows another chat or account by the answer.
  public func setAudience(_ audience: ShareAudience, _ owner: Owner) async throws -> ChatShare? {
    guard stillOwns(owner) else { return nil }
    let now = try await client.call(
      Methods.ChatsShare.self, ShareChat(id: owner.chatId, publish: false, audience: audience))
    return stillOwns(owner) ? now : nil
  }

  /// Runs `call` for chat `id` while the page still shows it.
  private func run(
    _ id: String, failing: ChatActionFailure, _ call: (ScreenHostClient) async throws -> Void
  ) async {
    guard let owner = pick(id) else { return }
    do {
      try await call(client)
    } catch {
      say(failing, error, owner)
    }
  }

  /// A failure is said, unless the account it was for has gone: nothing of
  /// it is the next account's. Another chat of the same account still hears
  /// it. A refusal for Always says so, as the lists' menus do.
  private func say(_ failure: ChatActionFailure, _ error: Error, _ owner: Owner) {
    if (error as? RpcError)?.code == .sessionExpired || !sameAccount(as: owner) { return }
    onFailure?(.failed(failure, error))
  }
}
