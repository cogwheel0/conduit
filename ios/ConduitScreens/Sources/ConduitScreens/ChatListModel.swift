import Combine
import ConduitProtocol
import Foundation
import os

/// One row of the chat list.
public enum ChatListRow: Equatable, Identifiable, Sendable {
  /// A chat, `depth` folders deep (0 outside any).
  case chat(ChatSummary, depth: Int)
  case folder(FolderSummary, depth: Int, open: Bool)
  /// The Archived row, with the number of archived chats.
  case archived(count: Int)

  public var id: String {
    switch self {
    case .chat(let chat, _): "chat:\(chat.id)"
    case .folder(let folder, _, _): "folder:\(folder.id)"
    case .archived: "archived"
    }
  }
}

/// A section of the chat list, in the sidebar's order.
public struct ChatListSection: Equatable, Identifiable, Sendable {
  public enum Kind: String, Hashable, Sendable {
    case pinned, folders, recent, archived
  }

  public let kind: Kind
  public let rows: [ChatListRow]

  public var id: Kind { kind }
}

/// The sidebar's Chats history as a native list shows it: Pinned, the
/// folder tree, Recent and the Archived row, from the shared list the host
/// keeps (`chats.list`), paged in as the list nears its end and listed
/// again on `chats.changed`.
///
/// Only the newest answer is shown: an answer to a request sent before
/// one whose answer is already shown is dropped. Changes that arrive
/// together cost one list, and changes while a list is on its way one more
/// after it. A list that changes nothing publishes nothing, and
/// `changedRows` names the rows whose content changed, so a view redraws
/// only those.
@MainActor
public final class ChatListModel: ObservableObject {
  public enum Content: Equatable, Sendable {
    case loading
    case failed(ErrorCode)
    /// The host would not open a session: Retry reconnects when `canRetry`.
    case unreachable(canRetry: Bool)
    case rows
  }

  @Published public private(set) var sections: [ChatListSection] = []
  /// Whether a list has arrived.
  @Published public private(set) var loaded = false
  @Published public private(set) var loadingMore = false
  @Published public private(set) var connection: HostConnectionState
  @Published public private(set) var loadError: ErrorCode?
  /// The rows, by id, whose content differs from the last publish, for a
  /// view that redraws rows itself. New and removed rows are not in it.
  public private(set) var changedRows: Set<String> = []
  public private(set) var hasMore = false

  /// How many rows from the end a shown row asks for the next page.
  static let pagingDistance = 10
  /// How many pages in a row that show no new row are asked for before
  /// waiting for the next row to show: a host that always says there is
  /// more cannot keep the list paging.
  static let hiddenPageLimit = 20

  private let client: ScreenHostClient?
  private let signposter: OSSignposter
  private var watching: AnyObject?

  /// The last answer shown, for folders opened and closed after it.
  private var list: ChatList?
  /// Folders opened or closed here; any other is as the host lists it.
  private var folderOpen: [String: Bool] = [:]
  private var rowsByID: [String: ChatListRow] = [:]
  private var pagingRows: Set<String> = []

  /// Numbers each request as it is sent; `shown` is the newest whose
  /// answer is shown.
  private var sent = 0
  private var shown = 0
  private var listing: Task<Void, Never>?
  private var listAgain = false

  public init(client: ScreenHostClient?, signposter: OSSignposter = .disabled) {
    self.client = client
    self.signposter = signposter
    connection = client?.state ?? .idle
    watching = client?.watch { [weak self] event in self?.take(event) }
    if connection == .connected { relist() }
  }

  public var content: Content {
    if loaded { return .rows }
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

  /// A row by its id, as last published.
  public func row(_ id: String) -> ChatListRow? { rowsByID[id] }

  private func take(_ event: HostConnectionEvent) {
    guard let client else { return }
    if connection != client.state { connection = client.state }
    switch event {
    case .connected:
      relist()
    case .event(_, .success(.chatsChanged)):
      signposter.emitEvent("chats.changed")
      relist()
    default:
      break
    }
  }

  /// Retry: a session again where the host refused one, else the list.
  public func retry() {
    switch connection {
    case .disconnected(.refused), .disconnected(.handshakeFailed):
      client?.reconnect()
    default:
      relist()
    }
  }

  // MARK: Listing

  /// Lists once the changes that arrive now have all arrived, or once more
  /// after the list on its way.
  private func relist() {
    guard client != nil else { return }
    listAgain = true
    guard listing == nil else { return }
    listing = Task {
      while listAgain {
        listAgain = false
        await listOnce()
      }
      listing = nil
    }
  }

  /// Waits for the list on its way, and any it asks for after it.
  public func settled() async {
    while let listing { await listing.value }
  }

  /// Lists `times` times, one after another: the cost of that many
  /// `chats.changed`, for measuring. Stops when its task is cancelled.
  public func relist(times: Int) async {
    for _ in 0..<times {
      guard !Task.isCancelled else { return }
      relist()
      await settled()
    }
  }

  private func listOnce() async {
    guard let client else { return }
    sent += 1
    let request = sent
    do {
      let answer = try await client.call(Methods.ChatsList.self)
      show(answer, answering: request)
      if request >= shown, loadError != nil { loadError = nil }
    } catch {
      guard request > shown else { return }
      loadError = (error as? RpcError)?.code ?? .internal
    }
  }

  /// The next page, when a row near the end shows. A page whose chats
  /// are all in closed folders shows no new row to ask for the one after
  /// it, so the next is asked for at once, up to `hiddenPageLimit` in a row.
  public func rowAppeared(_ id: String) async {
    guard let client, hasMore, !loadingMore, pagingRows.contains(id) else { return }
    loadingMore = true
    defer { loadingMore = false }
    let run = pagingRun
    for _ in 0..<Self.hiddenPageLimit {
      // The screen went, or the row that asked did: no page after this one.
      guard run == pagingRun, !Task.isCancelled else { return }
      let before = shownRowIDs
      sent += 1
      let request = sent
      guard let answer = try? await client.call(Methods.ChatsLoadMore.self),
        show(answer, answering: request), hasMore,
        shownRowIDs == before
      else { return }
    }
  }

  private var pagingRun = 0

  /// The screen went: a run of hidden pages under way asks for no more.
  public func stopPaging() { pagingRun += 1 }

  private var shownRowIDs: [String] { sections.flatMap { $0.rows.map(\.id) } }

  // MARK: Folders

  public func toggleFolder(_ id: String) {
    guard let list, let folder = list.folders.first(where: { $0.id == id }) else { return }
    folderOpen[id] = !(folderOpen[id] ?? folder.expanded)
    publish(list)
  }

  // MARK: Publishing

  /// Shows `answer` unless a newer one is shown; says whether it did.
  @discardableResult
  private func show(_ answer: ChatList, answering request: Int) -> Bool {
    guard request > shown else { return false }
    shown = request
    list = answer
    publish(answer)
    return true
  }

  /// Sets only what changed: a list that repeats the rows publishes nothing.
  private func publish(_ answer: ChatList) {
    let state = signposter.beginInterval("model.apply", id: signposter.makeSignpostID())
    let next = rows(of: answer)
    var byID: [String: ChatListRow] = [:]
    var changed: Set<String> = []
    for section in next {
      for row in section.rows {
        byID[row.id] = row
        if let old = rowsByID[row.id], old != row { changed.insert(row.id) }
      }
    }
    let ordered = next.flatMap(\.rows)
    pagingRows = Set(ordered.suffix(Self.pagingDistance).map(\.id))
    if hasMore != answer.hasMore { hasMore = answer.hasMore }
    if sections != next {
      changedRows = changed
      rowsByID = byID
      sections = next
    }
    if !loaded { loaded = true }
    signposter.endInterval("model.apply", state, "\(ordered.count) rows")
  }

  private func rows(of answer: ChatList) -> [ChatListSection] {
    let sorted = sidebarChatSections(
      chats: answer.chats, folders: answer.folders, foldersEnabled: answer.foldersEnabled)
    var sections: [ChatListSection] = []
    if !sorted.pinned.isEmpty {
      sections.append(.init(kind: .pinned, rows: sorted.pinned.map { .chat($0, depth: 0) }))
    }
    var tree: [ChatListRow] = []
    func add(_ node: SidebarFolderNode, depth: Int) {
      let open = folderOpen[node.folder.id] ?? node.folder.expanded
      tree.append(.folder(node.folder, depth: depth, open: open))
      guard open else { return }
      for child in node.children { add(child, depth: depth + 1) }
      tree += node.chats.map { .chat($0, depth: depth + 1) }
    }
    for node in sorted.folders { add(node, depth: 0) }
    if !tree.isEmpty { sections.append(.init(kind: .folders, rows: tree)) }
    if !sorted.recent.isEmpty {
      sections.append(.init(kind: .recent, rows: sorted.recent.map { .chat($0, depth: 0) }))
    }
    if answer.archivedCount > 0 {
      sections.append(.init(kind: .archived, rows: [.archived(count: answer.archivedCount)]))
    }
    return sections
  }
}
