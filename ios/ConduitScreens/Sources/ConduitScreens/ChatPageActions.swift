import ConduitProtocol
import Foundation

/// What the native chat page's More menu calls for the chat it shows: the
/// sidebar's chat actions (`ChatRowActing`), each over the protocol, bound to
/// the chat and the transcript's chat counter the menu was built for. A pick
/// whose chat has gone (another opened, the account changed) calls nothing;
/// one already sent finishes, and says its failure unless the account it
/// was for has gone.
@MainActor
public final class ChatPageActions: ChatRowActing {
  private let client: ScreenHostClient
  /// The chat the page shows now, and its counter (`TranscriptModel`'s
  /// `chatId` and `conversation`).
  private let current: () -> (chatId: String?, conversation: Int)
  /// The chat and counter the menu was built for.
  private var bound: (chatId: String, conversation: Int)?

  /// Says an action that did not happen, in the sidebar's words.
  public var onFailure: ((ChatActionFailure) -> Void)?
  /// Opens a copy the page made (Duplicate), as the sidebar opens a chat.
  public var onOpenChat: ((String) -> Void)?
  /// Shares the chat (the page's own sheet).
  public var onShare: ((String) -> Void)?

  /// The folders Move offers, read when the menu was built.
  public private(set) var folders: [FolderSummary] = []

  public init(client: ScreenHostClient, current: @escaping () -> (chatId: String?, conversation: Int)) {
    self.client = client
    self.current = current
  }

  /// The menu is built for `chatId` as the page shows it now.
  public func bind(_ chatId: String) {
    bound = (chatId, current().conversation)
  }

  /// Reads the folders Move offers: the account's, as the list gives them.
  public func readFolders() async {
    guard let list = try? await client.call(Methods.ChatsList.self) else { return }
    folders = list.folders
  }

  /// Whether a pick for `id` still acts on the chat the page shows.
  func owns(_ id: String) -> Bool {
    guard let bound else { return false }
    let now = current()
    return bound.chatId == id && now.chatId == id && now.conversation == bound.conversation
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
    guard owns(id) else { return }
    do {
      let copy = try await client.call(Methods.ChatsClone.self, ChatRef(id: id))
      if owns(id) { onOpenChat?(copy.chatId) }
    } catch {
      say(ChatActionFailure.duplicate(error), error)
    }
  }

  public func move(_ id: String, to folderId: String?) async {
    await run(id, failing: .move) {
      _ = try await $0.call(Methods.ChatsMove.self, MoveChat(chatId: id, folderId: folderId))
    }
  }

  public func moveToNewFolder(_ id: String, named name: String) async {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard owns(id), !trimmed.isEmpty else { return }
    let created: FolderCreated
    do {
      created = try await client.call(Methods.FoldersCreate.self, CreateFolder(name: trimmed))
    } catch {
      say(.createFolder, error)
      return
    }
    folders = created.list.folders
    do {
      _ = try await client.call(
        Methods.ChatsMove.self, MoveChat(chatId: id, folderId: created.folder.id))
    } catch {
      say(.move, error)
    }
  }

  public func generateTitle(_ id: String) async {
    guard owns(id) else { return }
    do {
      let generated = try await client.call(Methods.ChatsGenerateTitle.self, ChatRef(id: id))
      if case .none = generated.outcome { onFailure?(.generateTitleNone) }
    } catch {
      say(.generateTitle, error)
    }
  }

  public func share(_ id: String) async {
    guard owns(id) else { return }
    onShare?(id)
  }

  /// Runs `call` for chat `id` while the page still shows it.
  private func run(
    _ id: String, failing: ChatActionFailure, _ call: (ScreenHostClient) async throws -> Void
  ) async {
    guard owns(id) else { return }
    do {
      try await call(client)
    } catch {
      say(failing, error)
    }
  }

  /// A failure is said, unless the account it was for has gone: nothing of
  /// it is the next account's.
  private func say(_ failure: ChatActionFailure, _ error: Error) {
    if (error as? RpcError)?.code == .sessionExpired { return }
    onFailure?(failure)
  }
}
