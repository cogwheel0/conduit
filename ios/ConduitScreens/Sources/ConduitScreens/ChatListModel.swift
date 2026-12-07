import Combine
import ConduitProtocol
import ConduitStrings
import ConduitTheme
import Foundation
import os

/// The tree's guide lines beside a row in a folder, as the Flutter sidebar
/// draws them (`folder_tree_guides.dart`): a rail for each enclosing level
/// that has rows after this one, then the row's own branch, running on
/// down when more rows follow under the same folder.
public struct TreeGuides: Equatable, Sendable {
  /// One per enclosing folder, outermost first: whether rows follow it under
  /// its own parent. The outermost never draws a rail.
  public let ancestorsContinue: [Bool]
  /// Whether more rows follow this one under the same folder.
  public let continues: Bool

  public init(ancestorsContinue: [Bool], continues: Bool) {
    self.ancestorsContinue = ancestorsContinue
    self.continues = continues
  }
}

/// A straight guide line, in the guide column's own points.
public struct TreeGuideLine: Equatable, Sendable {
  public let x1: Double, y1: Double, x2: Double, y2: Double

  public init(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) {
    (self.x1, self.y1, self.x2, self.y2) = (x1, y1, x2, y2)
  }
}

extension TreeGuides {
  /// Points per nesting level, and the lines' stroke
  /// (`folderTreeSegmentWidth`, `folderTreeGuideStrokeWidth`).
  public static let segmentWidth = 15.0
  public static let strokeWidth = 1.25

  /// The guide column's width: one segment per enclosing level and one for
  /// the row's branch. A row's content starts this much further in.
  public var width: Double { Double(ancestorsContinue.count + 1) * Self.segmentWidth }

  /// The lines beside a row `height` points tall, as the core's
  /// `folderTreeHierarchyLines` draws them: a rail for each enclosing level
  /// after the outermost that has rows below, then the branch down to the
  /// row's middle, across to the row, and on down when rows follow.
  public func lines(height: Double) -> [TreeGuideLine] {
    let segment = Self.segmentWidth
    var lines: [TreeGuideLine] = []
    for (index, more) in ancestorsContinue.enumerated() where index > 0 && more {
      let x = Double(index) * segment + segment / 2
      lines.append(TreeGuideLine(x, 0, x, height))
    }
    let joint = height / 2
    let branch = Double(ancestorsContinue.count) * segment + segment / 2
    lines.append(TreeGuideLine(branch, 0, branch, joint))
    lines.append(TreeGuideLine(branch, joint, width, joint))
    if continues { lines.append(TreeGuideLine(branch, joint, branch, height)) }
    return lines
  }
}

/// A chat as a row draws it: the chat, how deep in the folder tree, and the
/// marks that depend on what Flutter shows.
public struct ChatLine: Equatable, Sendable {
  public let chat: ChatSummary
  /// Folders deep, 0 outside any.
  public let depth: Int
  /// The chat Flutter shows under the drawer: tinted, and never unread.
  public let selected: Bool
  /// Picked here, and Flutter has not yet said how its opening went.
  public let opening: Bool
  /// Pinned, in a section other than Pinned.
  public let showsPin: Bool
  /// The open folder it is listed under, or nil in Pinned or Recent: a
  /// chat may show in both, as in the Flutter sidebar.
  public let folderId: String?
  /// Its guide lines in a folder; nil outside the tree.
  public var guides: TreeGuides? = nil

  /// The dot and the bold title: as the host lists it, but never on the
  /// chat Flutter shows or one answering (the core's `isConversationUnread`).
  public var unread: Bool { chat.unread && !selected && !chat.answering }
}

/// One row of the chat list.
public enum ChatListRow: Equatable, Identifiable, Sendable {
  /// A sidebar destination that opens as Flutter's full page: `hermes`,
  /// `notes`, `terminal` or `channels`.
  case destination(String, selected: Bool)
  /// A section's header, which opens and closes it.
  case header(ChatListSection.Kind, open: Bool)
  /// `selected` while Flutter shows its folder page; `guides` nil at the
  /// top of the tree.
  case folder(FolderSummary, depth: Int, open: Bool, selected: Bool, guides: TreeGuides?)
  /// An open folder whose chats are on their way, with none to show yet.
  case folderLoading(folderId: String, depth: Int)
  case chat(ChatLine)
  /// No chat to list.
  case empty

  public var id: String {
    switch self {
    case .destination(let name, _): "destination:\(name)"
    case .header(let kind, _): "header:\(kind.rawValue)"
    case .folder(let folder, _, _, _, _): "folder:\(folder.id)"
    case .folderLoading(let id, _): "loading:\(id)"
    case .chat(let line): line.folderId.map { "chat:\($0)/\(line.chat.id)" } ?? "chat:\(line.chat.id)"
    case .empty: "empty"
    }
  }
}

/// A section of the chat list, in the sidebar's order.
public struct ChatListSection: Equatable, Identifiable, Sendable {
  public enum Kind: String, Hashable, Sendable {
    case destinations, pinned, folders, recent, empty

    /// Whether it has a header that opens and closes it.
    public var collapsible: Bool { self == .pinned || self == .folders || self == .recent }
  }

  public let kind: Kind
  public let rows: [ChatListRow]

  public var id: Kind { kind }
}

/// The sidebar's Chats history as the native drawer shows it: the other
/// destinations, Pinned, the folder tree and Recent, from the shared list
/// the host keeps (`chats.list`), paged in as the list nears its end and
/// listed again on `chats.changed`. An open folder's chats are asked for as
/// it opens (`chats.folder`), as the Flutter sidebar does. Picking something
/// hands it to Flutter (`handOff`).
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
  @Published public private(set) var connection: HostConnectionState
  @Published public private(set) var loadError: ErrorCode?
  /// The sync engine as the host last reported it.
  @Published public private(set) var sync: SyncState?
  @Published public private(set) var appearance = ScreenAppearance()
  @Published public private(set) var palette = ConduitPalette.named(nil)
  @Published public private(set) var strings = ConduitStrings(languageTag: nil)
  /// The rows, by id, whose content differs from the last publish, for a
  /// view that redraws rows itself. New and removed rows are not in it.
  public private(set) var changedRows: Set<String> = []
  public private(set) var hasMore = false

  /// What Flutter shows under the drawer, as it reports it.
  public var shown: DrawerShown {
    didSet {
      if shown.profileImage != profileImage { profileImage = shown.profileImage }
      if shown != oldValue { republish() }
    }
  }

  /// The profile button's image, as Flutter's own button draws it.
  @Published public private(set) var profileImage: Data?

  /// Asks Flutter to do what a tap asks for, and says how it went. Set by
  /// the screen, to the drawer's `perform`.
  public var handOff: ((DrawerHandOff) async -> DrawerHandOffOutcome)?

  /// Told the app's look and language each time they are read.
  public var onAppearance: ((ScreenAppearance) -> Void)?

  /// How many rows from the end a shown row asks for the next page.
  static let pagingDistance = 10
  /// How many pages in a row that show no new row are asked for before
  /// waiting for the next row to show: a host that always says there is
  /// more cannot keep the list paging.
  static let hiddenPageLimit = 20

  private let client: ScreenHostClient?
  private let signposter: OSSignposter
  private var watching: AnyObject?

  /// The last answer shown, for what changes here after it.
  private var list: ChatList?
  /// Folders opened or closed here that the host has not yet listed so.
  private var folderOpen: [String: Bool] = [:]
  /// Pinned, Folders and Recent, open or closed (`AppPreferences`).
  private var sectionOpen: [ChatListSection.Kind: Bool] = [:]
  /// An open folder's chats as `chats.folder` answered them since it
  /// opened; none until the first answer.
  private var folderContents: [String: [ChatSummary]] = [:]
  /// Numbers each folder's requests: only the newest answer counts, and
  /// none once the folder closed.
  private var folderRequests: [String: Int] = [:]
  private var folderLoading: Set<String> = []
  /// The listed chats filed in each folder, by the last list: a change asks
  /// an open folder for its chats again.
  private var filed: [String: Set<String>] = [:]
  /// The chat picked here that Flutter is opening.
  private var opening: String?
  private var rowsByID: [String: ChatListRow] = [:]
  private var pagingRows: Set<String> = []

  /// Numbers each request as it is sent; `shown` is the newest whose
  /// answer is shown.
  private var sent = 0
  private var shownAnswer = 0
  private var listing: Task<Void, Never>?
  private var listAgain = false
  /// Whether a page is on its way.
  public private(set) var loadingMore = false

  public init(
    client: ScreenHostClient?,
    shown: DrawerShown = DrawerShown(),
    signposter: OSSignposter = .disabled
  ) {
    self.client = client
    self.shown = shown
    profileImage = shown.profileImage
    self.signposter = signposter
    connection = client?.state ?? .idle
    watching = client?.watch { [weak self] event in self?.take(event) }
    if connection == .connected { load() }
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
    // A new session numbers its events afresh: everything is read again.
    case .connected:
      load()
    case .event(_, .success(.chatsChanged)):
      signposter.emitEvent("chats.changed")
      relist()
    case .event(_, .success(.settingsChanged)):
      Task { await loadPreferences() }
    case .event(_, .success(.syncStatus(let state))):
      if sync != state { sync = state }
    default:
      break
    }
  }

  /// The app's look and the sections' state, then the list and the sync
  /// state: a list shown before the preferences would open sections that
  /// then close.
  private func load() {
    Task {
      await loadPreferences()
      relist()
      await loadSync()
    }
  }

  /// Retry: a session again where the host refused one, else the list.
  public func retry() {
    switch connection {
    case .disconnected(.refused), .disconnected(.handshakeFailed):
      client?.reconnect()
    default:
      load()
    }
  }

  private func loadPreferences() async {
    guard let client, let app = try? await client.call(Methods.SettingsGetApp.self) else { return }
    let read = ScreenAppearance(app)
    if read != appearance {
      appearance = read
      palette = read.palette
      strings = read.strings
    }
    onAppearance?(read)
    let open: [ChatListSection.Kind: Bool] = [
      .pinned: app.drawerShowPinned, .folders: app.drawerShowFolders, .recent: app.drawerShowRecent,
    ]
    if open != sectionOpen {
      sectionOpen = open
      republish()
    }
  }

  private func loadSync() async {
    guard let client, let state = try? await client.call(Methods.SyncGet.self) else { return }
    if sync != state { sync = state }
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

  private func listOnce() async {
    guard let client else { return }
    sent += 1
    let request = sent
    do {
      let answer = try await client.call(Methods.ChatsList.self)
      show(answer, answering: request)
      if request >= shownAnswer, loadError != nil { loadError = nil }
    } catch {
      guard request > shownAnswer else { return }
      loadError = (error as? RpcError)?.code ?? .internal
    }
  }

  /// Pull to refresh: the chats pulled now and those deleted elsewhere
  /// gone (`chats.refresh`), and each open folder's chats asked for again.
  /// Offline, or with no account, the list comes back as this device has it.
  public func refresh() async {
    guard let client else { return }
    switch connection {
    case .disconnected(.refused), .disconnected(.handshakeFailed):
      client.reconnect()
      return
    default:
      break
    }
    sent += 1
    let request = sent
    guard let answer = try? await client.call(Methods.ChatsRefresh.self) else { return }
    // Asked once the pull has removed what was deleted elsewhere: a read
    // beside it could answer from the store as it was, and a chat past the
    // listed page leaves the list's own chats unchanged to ask again by.
    // A folder whose first answer is still out is asked again too; one the
    // new list already asked again is not.
    let open = Set(folderContents.keys).union(folderLoading)
    let asked = folderRequests
    show(answer, answering: request)
    for id in open where folderRequests[id] == asked[id] { loadContents(of: id) }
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

  // MARK: Sections and folders

  /// Opens or closes Pinned, Folders or Recent, and keeps it in the app's
  /// preferences, which the Flutter sidebar shares.
  public func toggleSection(_ kind: ChatListSection.Kind) {
    guard kind.collapsible else { return }
    let open = !(sectionOpen[kind] ?? true)
    sectionOpen[kind] = open
    republish()
    guard let client else { return }
    let patch =
      switch kind {
      case .pinned: AppPreferencesPatch(drawerShowPinned: open)
      case .folders: AppPreferencesPatch(drawerShowFolders: open)
      default: AppPreferencesPatch(drawerShowRecent: open)
      }
    Task { _ = try? await client.call(Methods.SettingsSetApp.self, patch) }
  }

  /// Opens or closes a folder at once, and keeps that on the server for
  /// the next launch and the account's other clients (`folders.setExpanded`);
  /// where that fails it stays so on this device, as in the Flutter sidebar.
  public func toggleFolder(_ id: String) {
    guard let list, let folder = list.folders.first(where: { $0.id == id }) else { return }
    let open = !(folderOpen[id] ?? folder.expanded)
    folderOpen[id] = open
    if !open { forgetContents(of: id) }
    republish()
    guard let client else { return }
    sent += 1
    let request = sent
    Task {
      guard
        let answer = try? await client.call(
          Methods.FoldersSetExpanded.self, SetFolderExpanded(id: id, expanded: open))
      else { return }
      show(answer, answering: request)
    }
  }

  /// Asks for an open folder's chats; the newest answer counts.
  private func loadContents(of id: String) {
    guard let client else { return }
    let request = (folderRequests[id] ?? 0) + 1
    folderRequests[id] = request
    folderLoading.insert(id)
    Task {
      let answer = try? await client.call(Methods.ChatsFolder.self, FolderRef(folderId: id))
      guard folderRequests[id] == request else { return }
      folderLoading.remove(id)
      // A failed answer leaves the chats the list has filed in it, as the
      // Flutter sidebar does: an owned folder's from this device, a shared
      // folder's none.
      folderContents[id] = answer?.chats ?? folderContents[id] ?? []
      republish()
    }
  }

  /// A closed folder asks afresh when it opens again.
  private func forgetContents(of id: String) {
    folderContents[id] = nil
    folderLoading.remove(id)
    folderRequests[id] = (folderRequests[id] ?? 0) + 1
  }

  // MARK: Hand-offs

  /// Hands a chat to Flutter to open; its row spins until Flutter says how
  /// it went.
  public func open(chat id: String) async {
    opening = id
    republish()
    _ = await perform(.openChat(id))
    guard opening == id else { return }
    opening = nil
    republish()
  }

  public func openFolder(_ id: String) async { _ = await perform(.openFolder(id)) }

  public func openDestination(_ name: String) async { _ = await perform(.openDestination(name)) }

  public func newChat() async { _ = await perform(.newChat) }

  public func openSettings() async { _ = await perform(.openSettings) }

  private func perform(_ request: DrawerHandOff) async -> DrawerHandOffOutcome {
    await handOff?(request) ?? .failed
  }

  // MARK: Publishing

  /// Shows `answer` unless a newer one is shown; says whether it did.
  @discardableResult
  private func show(_ answer: ChatList, answering request: Int) -> Bool {
    guard request > shownAnswer else { return false }
    shownAnswer = request
    list = answer
    // What the host now lists as asked here needs no keeping.
    for folder in answer.folders where folderOpen[folder.id] == folder.expanded {
      folderOpen[folder.id] = nil
    }
    var nowFiled: [String: Set<String>] = [:]
    let known = Set(answer.folders.map(\.id))
    for chat in answer.chats where !chat.pinned && !chat.archived {
      guard let folderId = chat.folderId, known.contains(folderId) else { continue }
      nowFiled[folderId, default: []].insert(chat.id)
    }
    let refiled = folderContents.keys.filter { (filed[$0] ?? []) != (nowFiled[$0] ?? []) }
    filed = nowFiled
    publish(answer)
    for id in refiled { loadContents(of: id) }
    return true
  }

  private func republish() {
    guard let list else { return }
    publish(list)
  }

  /// Sets only what changed: a list that repeats the rows publishes nothing.
  private func publish(_ answer: ChatList) {
    let state = signposter.beginInterval("model.apply", id: signposter.makeSignpostID())
    var (next, openFolders) = rows(of: answer)
    // A folder out of sight (its parent or the Folders section closed)
    // forgets its answer, and asks again when it shows again, as one that
    // reopens does: a shared folder's new chats come by no other way.
    let visible = Set(openFolders)
    for id in Set(folderContents.keys).union(folderLoading) where !visible.contains(id) {
      forgetContents(of: id)
    }
    // An open folder shown without its chats asks for them, and shows that
    // they are on their way.
    let unasked = openFolders.filter { folderContents[$0] == nil && !folderLoading.contains($0) }
    if !unasked.isEmpty {
      unasked.forEach(loadContents(of:))
      (next, openFolders) = rows(of: answer)
    }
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

  /// The rows, and the open folders they show.
  private func rows(of answer: ChatList) -> ([ChatListSection], [String]) {
    let sorted = sidebarChatSections(
      chats: answer.chats, folders: answer.folders, foldersEnabled: answer.foldersEnabled)
    var seen: Set<String> = []
    var openFolders: [String] = []
    func line(
      _ chat: ChatSummary, depth: Int, inPinned: Bool = false, folderId: String? = nil,
      guides: TreeGuides? = nil
    ) -> ChatListRow? {
      let row = ChatListRow.chat(
        ChatLine(
          chat: chat, depth: depth, selected: chat.id == shown.chatId, opening: chat.id == opening,
          showsPin: chat.pinned && !inPinned, folderId: folderId, guides: guides))
      return seen.insert(row.id).inserted ? row : nil
    }
    func isOpen(_ kind: ChatListSection.Kind) -> Bool { sectionOpen[kind] ?? true }
    func section(_ kind: ChatListSection.Kind, _ rows: [ChatListRow]) -> ChatListSection {
      ChatListSection(kind: kind, rows: [.header(kind, open: isOpen(kind))] + rows)
    }

    var sections: [ChatListSection] = []
    let destinations = shown.destinations.map {
      ChatListRow.destination($0, selected: $0 == shown.destination)
    }
    if !destinations.isEmpty {
      sections.append(ChatListSection(kind: .destinations, rows: destinations))
    }
    if !sorted.pinned.isEmpty {
      let rows = isOpen(.pinned) ? sorted.pinned.compactMap { line($0, depth: 0, inPinned: true) } : []
      sections.append(section(.pinned, rows))
    }
    if !sorted.folders.isEmpty {
      let listed = Dictionary(answer.chats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      var tree: [ChatListRow] = []
      // As `_buildFolderBranchSlivers` in chats_drawer.dart: `ancestors`
      // says, per enclosing folder, whether rows follow it; a subfolder
      // continues while siblings or its parent's chats follow it.
      func add(_ node: SidebarFolderNode, ancestors: [Bool], continues: Bool) {
        let id = node.folder.id
        let depth = ancestors.count
        let open = folderOpen[id] ?? node.folder.expanded
        let guides = depth == 0 ? nil : TreeGuides(ancestorsContinue: ancestors, continues: continues)
        tree.append(
          .folder(node.folder, depth: depth, open: open, selected: id == shown.folderId, guides: guides))
        guard open else { return }
        openFolders.append(id)
        let inside = ancestors + [continues]
        let chats = folderChats(filed: node.chats, answered: folderContents[id], listed: listed)
        let loading = chats.isEmpty && folderLoading.contains(id)
        for (index, child) in node.children.enumerated() {
          let more = index < node.children.count - 1 || !chats.isEmpty || loading
          add(child, ancestors: inside, continues: more)
        }
        if loading {
          tree.append(.folderLoading(folderId: id, depth: depth + 1))
        }
        for (index, chat) in chats.enumerated() {
          let guides = TreeGuides(ancestorsContinue: inside, continues: index < chats.count - 1)
          if let row = line(chat, depth: depth + 1, folderId: id, guides: guides) { tree.append(row) }
        }
      }
      if isOpen(.folders) {
        for (index, node) in sorted.folders.enumerated() {
          add(node, ancestors: [], continues: index < sorted.folders.count - 1)
        }
      }
      sections.append(section(.folders, tree))
    }
    if !sorted.recent.isEmpty {
      let rows = isOpen(.recent) ? sorted.recent.compactMap { line($0, depth: 0) } : []
      sections.append(section(.recent, rows))
    }
    if sorted.pinned.isEmpty, sorted.folders.isEmpty, sorted.recent.isEmpty {
      sections.append(ChatListSection(kind: .empty, rows: [.empty]))
    }
    return (sections, openFolders)
  }
}

/// An open folder's chats, by the Flutter sidebar's rule
/// (`chats_drawer.dart`, over `folderConversationSummariesProvider`): the
/// folder's own answer (`chats.folder`, this device's rows in it and the
/// server's) whenever it has any, in its order, whatever the list files
/// elsewhere; until it answers, or when it answers none, the chats the list
/// files in it. A chat the list holds is drawn as the list has it, whose
/// marks (answering, unread) stay current.
func folderChats(
  filed: [ChatSummary],
  answered: [ChatSummary]?,
  listed: [String: ChatSummary]
) -> [ChatSummary] {
  guard let answered, !answered.isEmpty else { return filed }
  var seen: Set<String> = []
  return answered.compactMap { chat in
    seen.insert(chat.id).inserted ? listed[chat.id] ?? chat : nil
  }
}
