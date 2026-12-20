import Combine
import ConduitProtocol
import ConduitStrings
import ConduitTheme
import Foundation

/// The archived chats, as the sidebar's Archived section shows them: the
/// account's and this device's chats that are archived and not pinned, newest
/// first, paged in as the list reaches its end, with the actions of the
/// sidebar's menu.
///
/// It pages them into the list the app's sidebar shares
/// (`chats.setArchivedVisible`); the app puts its own choice back once the
/// screen has gone, after it has looked up a chat the screen handed back.
@MainActor
public final class ArchivedChatsModel: ObservableObject {
  /// What the screen hands back to the app as it goes.
  public enum Exit: Equatable, Sendable {
    case openChat(String)
    case shareChat(String)
  }

  /// An action that did not happen, to say so.
  public typealias Failure = ChatActionFailure

  /// What the screen shows.
  public enum Content: Equatable, Sendable {
    case loading
    /// The list did not load; Retry loads it again.
    case failed(ErrorCode)
    /// The host would not open a session: Retry reconnects when
    /// `canRetry`, and nothing would where it is not.
    case unreachable(canRetry: Bool)
    case empty
    case rows
  }

  /// A folder a chat can move into: a writable one, with the names of the
  /// folders it is in, outermost first.
  public struct FolderTarget: Equatable, Sendable {
    public let id: String
    public let path: [String]
  }

  /// Nil until the first list; kept while the connection opens again.
  @Published public private(set) var chats: [ChatSummary]?
  @Published public private(set) var hasMore = false
  @Published public private(set) var loadingMore = false
  @Published public private(set) var connection: HostConnectionState
  @Published public private(set) var loadError: ErrorCode?
  /// Set with `loadError` when the list was refused by Always.
  @Published public private(set) var loadRefusal: AlwaysRefusal?
  /// Hermes is the only backend: the app shows no chat list, so a listed
  /// chat has nowhere to open (the core's `handedBackChat`).
  @Published public private(set) var hermesOnly = false
  @Published public private(set) var folders: [FolderSummary] = []
  @Published public private(set) var appearance = ScreenAppearance()
  @Published public private(set) var palette = ConduitPalette.named(nil)
  @Published public private(set) var strings = ConduitStrings(languageTag: nil)
  /// The last action that did not happen; the screen clears it once said.
  @Published public var failure: Failure?

  /// Takes what the screen hands back; the screen goes after it.
  public var onExit: ((Exit) -> Void)?
  /// Told the app's look and language each time they are read.
  public var onAppearance: ((ScreenAppearance) -> Void)?

  private let client: ScreenHostClient?
  private let accountChanges: AccountChanges
  private var watching: AnyObject?
  /// Counts the lists asked for: only the latest is shown.
  private var lists = 0
  /// The list on its way, which asks once more when `listAgain` is set
  /// meanwhile: a burst of changes costs two lists, not one each.
  private var listing: Task<Void, Never>?
  private var listAgain = false
  /// Chats this screen's own actions took off the list, kept off until a
  /// list no longer holds them as archived.
  private var departed: Set<String> = []

  public init(client: ScreenHostClient?) {
    self.client = client
    accountChanges = AccountChanges(client)
    connection = client?.state ?? .idle
    watching = client?.watch { [weak self] event in self?.take(event) }
    if connection == .connected { Task { await self.load() } }
  }

  public var content: Content {
    if let chats { return chats.isEmpty ? .empty : .rows }
    guard client != nil else { return .unreachable(canRetry: false) }
    switch connection {
    case .disconnected(.refused), .disconnected(.handshakeFailed):
      return .unreachable(canRetry: true)
    case .incompatible:
      return .unreachable(canRetry: false)
    default:
      break
    }
    if let loadError { return .failed(loadError) }
    return .loading
  }

  /// Whether a chat opens when picked.
  public var canOpen: Bool { !hermesOnly }

  // MARK: Loading

  private func take(_ event: HostConnectionEvent) {
    guard let client else { return }
    if connection != client.state { connection = client.state }
    switch event {
    // A new session numbers its events afresh: everything is read again.
    case .connected:
      Task { await self.load() }
    case .event(_, .success(.chatsChanged)):
      Task { await self.loadList() }
    case .event(_, .success(.capabilitiesChanged)):
      Task { await self.loadCapabilities() }
    case .event(_, .success(.settingsChanged)):
      Task { await self.loadAppearance() }
    default:
      break
    }
  }

  /// What the app offers, its look and language, then the chats.
  public func load() async {
    await loadCapabilities()
    await loadAppearance()
    await loadList()
  }

  /// Retry: a session again where the host refused one, else the list.
  public func retry() async {
    switch connection {
    case .disconnected(.refused), .disconnected(.handshakeFailed):
      client?.reconnect()
    default:
      await load()
    }
  }

  private func loadCapabilities() async {
    guard let client, let capabilities = try? await client.call(Methods.SystemCapabilities.self)
    else { return }
    if hermesOnly != capabilities.hermesOnly { hermesOnly = capabilities.hermesOnly }
  }

  private func loadAppearance() async {
    guard let client, let app = try? await client.call(Methods.SettingsGetApp.self) else { return }
    let read = ScreenAppearance(app)
    if read != appearance {
      appearance = read
      palette = read.palette
      strings = read.strings
    }
    onAppearance?(read)
  }

  private func loadList() async {
    guard client != nil else { return }
    if let listing {
      listAgain = true
      return await listing.value
    }
    let task = Task {
      repeat {
        listAgain = false
        await listOnce()
      } while listAgain
      listing = nil
    }
    listing = task
    await task.value
  }

  private func listOnce() async {
    guard let client else { return }
    lists += 1
    let list = lists
    do {
      let answer = try await client.call(
        Methods.ChatsSetArchivedVisible.self, ArchivedVisibility(visible: true))
      guard list == lists else { return }
      show(answer)
      if loadError != nil { loadError = nil }
      if loadRefusal != nil { loadRefusal = nil }
    } catch {
      guard list == lists else { return }
      loadError = Self.code(of: error)
      loadRefusal = AlwaysRefusal(error)
    }
  }

  /// The next page, when the last row shows.
  public func rowAppeared(_ id: String) async {
    guard let client, hasMore, !loadingMore, chats?.last?.id == id else { return }
    loadingMore = true
    defer { loadingMore = false }
    let list = lists
    guard let answer = try? await client.call(Methods.ChatsLoadMoreArchived.self),
      list == lists
    else { return }
    accept(answer)
  }

  /// Pull to refresh: the chats pulled now, and those deleted elsewhere
  /// gone, as the sidebar's refresh does.
  public func refresh() async {
    guard let client else { return }
    // A session the host refused is never opened again by itself. With rows
    // shown, pulling them down is the one way to ask: the new session reads
    // everything again.
    switch connection {
    case .disconnected(.refused), .disconnected(.handshakeFailed):
      client.reconnect()
      return
    default:
      break
    }
    lists += 1
    let list = lists
    do {
      let answer = try await client.call(Methods.ChatsRefresh.self)
      guard list == lists else { return }
      // Refreshing re-reads the list the sidebar shares, which may have had
      // archived chats paged out meanwhile.
      if answer.archivedVisible {
        show(answer)
      } else {
        await loadList()
      }
      if loadError != nil { loadError = nil }
      if loadRefusal != nil { loadRefusal = nil }
    } catch {
      // The refresh asked for failed, whatever list came meanwhile: rows
      // the device holds say nothing of the server. They stay, and hide the
      // list's own error, so it is said over them.
      if chats != nil { failure = .failed(.refresh, error) }
      guard list == lists else { return }
      loadError = Self.code(of: error)
      loadRefusal = AlwaysRefusal(error)
    }
  }

  /// A list an action answered with: newer than any list still on its way.
  private func accept(_ answer: ChatList) {
    lists += 1
    show(answer)
  }

  /// Sets only what changed: a list that repeats the rows redraws nothing.
  private func show(_ answer: ChatList) {
    let archived = answer.chats.filter { $0.archived && !$0.pinned }
    departed.formIntersection(archived.map(\.id))
    let shown = archived.filter { !departed.contains($0.id) }
    if chats != shown { chats = shown }
    if folders != answer.folders { folders = answer.folders }
    let more = answer.archivedVisible && answer.archivedCount > archived.count
    if hasMore != more { hasMore = more }
  }

  // MARK: Actions

  public func open(_ id: String) {
    guard canOpen else { return }
    onExit?(.openChat(id))
  }

  /// Hands the chat back for the app's share sheet.
  public func share(_ id: String) {
    onExit?(.shareChat(id))
  }

  public func unarchive(_ id: String) async {
    await change(id, failing: .unarchive, leaves: true) {
      try await $0.call(Methods.ChatsSetArchived.self, SetChatFlag(id: id, value: false))
    }
  }

  /// A pinned chat is listed with the pinned ones, so it leaves this list.
  public func pin(_ id: String) async {
    await change(id, failing: .pin, leaves: true) {
      try await $0.call(Methods.ChatsSetPinned.self, SetChatFlag(id: id, value: true))
    }
  }

  public func delete(_ id: String) async {
    await change(id, failing: .delete, leaves: true) {
      try await $0.call(Methods.ChatsDelete.self, ChatRef(id: id))
    }
  }

  public func rename(_ id: String, to title: String) async {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    await change(id, failing: .rename, leaves: false) {
      try await $0.call(Methods.ChatsRename.self, RenameChat(id: id, title: trimmed))
    }
  }

  public func markUnread(_ id: String) async {
    await change(id, failing: .markUnread, leaves: false) {
      try await $0.call(Methods.ChatsMarkUnread.self, MarkUnread(chatId: id, unread: true))
    }
  }

  /// Into folder `folderId`, or out of any with nil.
  public func move(_ id: String, to folderId: String?) async {
    await change(id, failing: .move, leaves: false) {
      try await $0.call(Methods.ChatsMove.self, MoveChat(chatId: id, folderId: folderId))
    }
  }

  /// Into a new top-level folder named `name`.
  public func moveToNewFolder(_ id: String, named name: String) async {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let client, !trimmed.isEmpty else { return }
    let created: FolderCreated
    let accounts = accountChanges.count
    do {
      created = try await client.call(Methods.FoldersCreate.self, CreateFolder(name: trimmed))
    } catch {
      failure = .failed(.createFolder, error)
      return
    }
    // Another account by now: its chats are not this one's to move.
    guard accounts == accountChanges.count else { return }
    accept(created.list)
    await move(id, to: created.folder.id)
  }

  /// A copy on its server, which then opens.
  public func duplicate(_ id: String) async {
    guard let client else { return }
    do {
      let copy = try await client.call(Methods.ChatsClone.self, ChatRef(id: id))
      onExit?(.openChat(copy.chatId))
    } catch {
      failure = .duplicate(error)
    }
  }

  public func generateTitle(_ id: String) async {
    guard let client else { return }
    do {
      let generated = try await client.call(Methods.ChatsGenerateTitle.self, ChatRef(id: id))
      if case .none = generated.outcome { failure = .generateTitleNone }
    } catch {
      failure = .failed(.generateTitle, error)
    }
  }

  private func change(
    _ id: String,
    failing: Failure,
    leaves: Bool,
    _ call: (ScreenHostClient) async throws -> ChatList
  ) async {
    guard let client else { return }
    do {
      let answer = try await call(client)
      if leaves { departed.insert(id) }
      accept(answer)
      if leaves { chats?.removeAll { $0.id == id } }
    } catch {
      failure = .failed(failing, error)
    }
  }

  // MARK: Folders

  /// Where `chat` can move among `folders`: writable ones, parents before
  /// children, the one it is in left out.
  public nonisolated static func moveTargets(
    for chat: ChatSummary, in folders: [FolderSummary]
  ) -> [FolderTarget] {
    let writable = folders.filter(\.canWrite)
    let known = Set(writable.map(\.id))
    var children: [String?: [FolderSummary]] = [:]
    for folder in writable {
      let parent = folder.parentId.flatMap { known.contains($0) ? $0 : nil }
      children[parent, default: []].append(folder)
    }
    var targets: [FolderTarget] = []
    var seen: Set<String> = []
    func walk(_ parent: String?, _ path: [String]) {
      for folder in children[parent] ?? [] where seen.insert(folder.id).inserted {
        let here = path + [folder.name]
        if folder.id != chat.folderId { targets.append(FolderTarget(id: folder.id, path: here)) }
        walk(folder.id, here)
      }
    }
    walk(nil, [])
    return targets
  }

  static func code(of error: Error) -> ErrorCode {
    (error as? RpcError)?.code ?? .internal
  }
}

extension ArchivedChatsModel: ChatRowActing {
  /// Its chats are archived and not pinned: pinning or unarchiving one takes
  /// it off this list, and nothing here asks the other way.
  public func setPinned(_ id: String, _ pinned: Bool) async {
    if pinned { await pin(id) }
  }

  public func setArchived(_ id: String, _ archived: Bool) async {
    if !archived { await unarchive(id) }
  }
}
