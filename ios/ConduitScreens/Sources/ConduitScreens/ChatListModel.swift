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
  /// A search hit's matching text, when it shows one.
  public var snippet: SearchSnippet? = nil
  /// A search hit, listed flat.
  public var inSearch = false
  /// False for a hit the host's list does not hold: it opens, but there
  /// are no menu rules for it.
  public var hasMenu = true

  /// What its menu, swipes and VoiceOver actions offer.
  public var actions: [ChatRowAction] {
    hasMenu ? chatRowActions(chat, shown: selected, searching: inSearch) : []
  }

  /// The dot and the bold title: as the host lists it, but never on the
  /// chat Flutter shows or one answering (the core's `isConversationUnread`).
  public var unread: Bool { chat.unread && !selected && !chat.answering }
}

/// One row of the chat list.
public enum ChatListRow: Equatable, Identifiable, Sendable {
  /// A sidebar destination that opens as Flutter's full page: `hermes`,
  /// `notes`, `terminal` or `channels`.
  case destination(String, selected: Bool)
  /// A section's header, which opens and closes it; `open` is nil while
  /// it has nothing to close (Folders with no folder yet).
  case header(ChatListSection.Kind, open: Bool?)
  /// `selected` while Flutter shows its folder page; `guides` nil at the
  /// top of the tree.
  case folder(FolderSummary, depth: Int, open: Bool, selected: Bool, guides: TreeGuides?)
  /// An open folder whose chats are on their way, with none to show yet.
  case folderLoading(folderId: String, depth: Int)
  case chat(ChatLine)
  /// No chat to list.
  case empty
  /// The archived chats, counted, at the end of the list: it opens them.
  case archived(count: Int)
  /// What a search has to say instead of hits: on its way, none, failed
  /// (with its refusal, so failing again for another reason draws it again).
  case searchStatus(ChatListModel.SearchState, refusal: AlwaysRefusal? = nil)

  public var id: String {
    switch self {
    case .destination(let name, _): "destination:\(name)"
    case .header(let kind, _): "header:\(kind.rawValue)"
    case .folder(let folder, _, _, _, _): "folder:\(folder.id)"
    case .folderLoading(let id, _): "loading:\(id)"
    case .chat(let line) where line.inSearch: "hit:\(line.chat.id)"
    case .chat(let line): line.folderId.map { "chat:\($0)/\(line.chat.id)" } ?? "chat:\(line.chat.id)"
    case .empty: "empty"
    case .archived: "archived"
    case .searchStatus: "search:status"
    }
  }
}

/// A section of the chat list, in the sidebar's order.
public struct ChatListSection: Equatable, Identifiable, Sendable {
  public enum Kind: String, Hashable, Sendable {
    case destinations, pinned, folders, recent, empty, archived, search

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
  /// Where a search stands: none typed, the first answer on its way, hits
  /// shown, none found, or the search failed.
  public enum SearchState: Equatable, Sendable { case idle, searching, results, empty, failed }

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
  /// Set with `loadError` when the list was refused by Always.
  @Published public private(set) var loadRefusal: AlwaysRefusal?
  /// The sync engine as the host last reported it.
  @Published public private(set) var sync: SyncState?
  /// While it is not idle, the rows are the search's.
  @Published public private(set) var searchState = SearchState.idle {
    didSet { if searchState != .failed { searchRefusal = nil } }
  }
  /// Why a `.failed` search failed, when Always refused it.
  @Published public private(set) var searchRefusal: AlwaysRefusal?
  /// The last action that did not happen; the screen clears it once said.
  @Published public var failure: ChatActionFailure?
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
      if hasChats != SidebarHistory.hasChats(oldValue) {
        if hasChats {
          if connection == .connected { load() }
        } else {
          dropChats()
        }
      } else if shown != oldValue {
        republish()
      }
    }
  }

  /// Whether there is a chats history: with Hermes as the only backend
  /// there is no chats list, and nothing here asks for one.
  private var hasChats: Bool { SidebarHistory.hasChats(shown) }

  /// The profile button's image, as Flutter's own button draws it.
  @Published public private(set) var profileImage: Data?

  /// Asks Flutter to do what a tap asks for, and says how it went. Set by
  /// the screen, to the drawer's `perform`.
  public var handOff: ((DrawerHandOff) async -> DrawerHandOffOutcome)?

  /// Told the app's look and language each time they are read.
  public var onAppearance: ((ScreenAppearance) -> Void)?

  /// How long typing must pause before a search is asked, as the Flutter
  /// sidebar's.
  static let searchDelay = Duration.milliseconds(250)

  /// How many rows from the end a shown row asks for the next page.
  static let pagingDistance = 10
  /// How many pages in a row that show no new row are asked for before
  /// waiting for the next row to show: a host that always says there is
  /// more cannot keep the list paging.
  static let hiddenPageLimit = 20

  private let client: ScreenHostClient?
  private let accountChanges: AccountChanges
  private let signposter: OSSignposter
  /// Waits out `searchDelay`; a test's clock in tests.
  private let wait: @MainActor (Duration) async -> Void
  private var watching: AnyObject?

  /// The last answer shown, for what changes here after it.
  private var list: ChatList?
  /// Folders opened or closed here that the host has not yet listed so.
  private var folderOpen: [String: Bool] = [:]
  /// The request each folder's last tap here sent.
  private var folderToggled: [String: Int] = [:]
  /// Pinned, Folders and Recent, open or closed (`AppPreferences`).
  private var sectionOpen: [ChatListSection.Kind: Bool] = [:]
  /// What `chats.folder` answered for each folder in view, and where its
  /// read stands. One rule keeps them (`settleFolders`, as the rows are
  /// built): an answer holds only while its folder stays in view and
  /// nothing has made it stale; a folder in view without a current answer
  /// is asked, once no pull is running; only the newest ask's reply counts;
  /// and a failed read is not an answer.
  private var reads: [String: FolderRead] = [:]
  /// Numbers every folder ask, so a reply to an older one is dropped.
  private var asks = 0
  /// A pull to refresh is running: folders are asked once it has finished.
  private var pulling = false
  /// Counts the times the chats history went (`dropChats`): an action or a
  /// pull begun before one was the gone account's, and says nothing after.
  private var chatsGone = 0
  /// Counts the pulls that have finished: each makes every answer stale,
  /// those kept aside for a delete in doubt too.
  private var pulls = 0
  /// The listed chats filed in each folder, by the last list: a change
  /// makes that folder's answer stale.
  private var filed: [String: Set<String>] = [:]
  /// Count each section's taps here and the sync events: a read that began
  /// before one holds the older state and must not put it back.
  private var sectionTaps: [ChatListSection.Kind: Int] = [:]
  private var syncEvents = 0
  /// The chat picked here that Flutter is opening, and the count of picks:
  /// only the last one's answer stops the row's spinner.
  private var opening: String?
  private var opens = 0
  private var rowsByID: [String: ChatListRow] = [:]
  private var pagingRows: Set<String> = []
  /// Chats an archive or delete from here takes off, kept off until it
  /// has answered: put back if it failed.
  private var departing: Set<String> = []
  /// Folders a delete from here takes off, with everything under them, kept
  /// off until it has answered: put back if it failed.
  private var departingFolders: Set<String> = []

  /// The search as typed, trimmed, its last answer's hits, and a count of
  /// the searches asked: only the newest one's answer is shown.
  private var query = ""
  private var hits: [ChatSearchHit] = []
  private var searches = 0
  private var searching: Task<Void, Never>?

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
    signposter: OSSignposter = .disabled,
    wait: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
  ) {
    self.client = client
    accountChanges = AccountChanges(client)
    self.shown = shown
    profileImage = shown.profileImage
    self.signposter = signposter
    self.wait = wait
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

  /// What a list that did not load says: the Always words when it refused.
  public var loadFailedWords: String {
    if case .failed = content, let loadRefusal { return loadRefusal.words(strings) }
    return strings.failedToLoadChats
  }

  /// What a `.failed` search says.
  public var searchFailedWords: String { searchRefusal?.words(strings) ?? strings.errorMessage }

  /// A row by its id, as last published.
  public func row(_ id: String) -> ChatListRow? { rowsByID[id] }

  /// The folders a chat can move into, as the list last gave them.
  public var folders: [FolderSummary] { list?.folders ?? [] }

  private func take(_ event: HostConnectionEvent) {
    guard let client else { return }
    if connection != client.state { connection = client.state }
    switch event {
    // A new session numbers its events afresh: everything is read again,
    // and a folder whose read failed meanwhile is asked again.
    case .connected:
      for (id, read) in reads where read.failed { makeStale(id) }
      load()
      searchAgainSoon()
    case .event(_, .success(.chatsChanged)):
      signposter.emitEvent("chats.changed")
      relist()
      searchAgainSoon()
    case .event(_, .success(.settingsChanged)):
      Task { await loadPreferences() }
    case .event(_, .success(.syncStatus(let state))):
      guard hasChats else { break }
      syncEvents += 1
      // A sync that has just ended may have filled what a search reads.
      if sync?.running == true, !state.running { searchAgainSoon() }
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
      guard hasChats else { return }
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
    let taps = sectionTaps
    guard let client, let app = try? await client.call(Methods.SettingsGetApp.self) else { return }
    let read = ScreenAppearance(app)
    if read != appearance {
      appearance = read
      palette = read.palette
      strings = read.strings
    }
    onAppearance?(read)
    let stored: [ChatListSection.Kind: Bool] = [
      .pinned: app.drawerShowPinned, .folders: app.drawerShowFolders, .recent: app.drawerShowRecent,
    ]
    // A section tapped since this read began keeps the tap; the others take
    // what was read.
    var open = sectionOpen
    for (kind, value) in stored where taps[kind] == sectionTaps[kind] { open[kind] = value }
    if open != sectionOpen {
      sectionOpen = open
      republish()
    }
  }

  private func loadSync() async {
    let events = syncEvents
    guard let client, hasChats, let state = try? await client.call(Methods.SyncGet.self) else { return }
    if events == syncEvents, sync != state { sync = state }
  }

  // MARK: Listing

  /// Lists once the changes that arrive now have all arrived, or once more
  /// after the list on its way.
  private func relist() {
    guard client != nil, hasChats else { return }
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
    guard let client, hasChats else { return }
    sent += 1
    let request = sent
    do {
      let answer = try await client.call(Methods.ChatsList.self)
      show(answer, answering: request)
      if request >= shownAnswer, loadError != nil {
        loadError = nil
        loadRefusal = nil
      }
    } catch {
      guard request > shownAnswer else { return }
      loadError = (error as? RpcError)?.code ?? .internal
      loadRefusal = AlwaysRefusal(error)
    }
  }

  /// Pull to refresh: the chats pulled now and those deleted elsewhere
  /// gone (`chats.refresh`), and each open folder's chats asked for again.
  /// Offline, or with no account, the list comes back as this device has it.
  public func refresh() async {
    guard let client, hasChats else { return }
    switch connection {
    case .disconnected(.refused), .disconnected(.handshakeFailed):
      client.reconnect()
      return
    default:
      break
    }
    // With a query, pulling down asks the search again, at once.
    guard query.isEmpty else { return await searchNow() }
    sent += 1
    let request = sent
    // Folders are asked once the pull has removed what was deleted
    // elsewhere: a read beside it could answer from the store as it was.
    pulling = true
    let gone = chatsGone
    let answer = try? await client.call(Methods.ChatsRefresh.self)
    guard gone == chatsGone else { return }
    pulling = false
    pulls += 1
    for id in reads.keys { makeStale(id) }
    if let answer, show(answer, answering: request) { return }
    republish()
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
      let before = listedRowIDs
      sent += 1
      let request = sent
      guard let answer = try? await client.call(Methods.ChatsLoadMore.self),
        show(answer, answering: request), hasMore,
        listedRowIDs == before
      else { return }
    }
  }

  private var pagingRun = 0

  /// The screen went: a run of hidden pages under way asks for no more.
  public func stopPaging() { pagingRun += 1 }

  /// The rows a page can add to: every row but the open folders' chats and
  /// loading rows, which a folder's own read changes while a page is out.
  private var listedRowIDs: [String] {
    sections.flatMap { section in
      section.rows.compactMap { row in
        switch row {
        case .folderLoading: nil
        case .chat(let line) where line.folderId != nil: nil
        default: row.id
        }
      }
    }
  }

  // MARK: Sections and folders

  /// Opens or closes Pinned, Folders or Recent, and keeps it in the app's
  /// preferences, which the Flutter sidebar shares.
  public func toggleSection(_ kind: ChatListSection.Kind) {
    guard kind.collapsible else { return }
    // Folders with no folder yet: nothing to close.
    if case .header(_, open: nil)? = rowsByID["header:\(kind.rawValue)"] { return }
    let open = !(sectionOpen[kind] ?? true)
    sectionOpen[kind] = open
    sectionTaps[kind, default: 0] += 1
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
    setFolder(id, open: !(folderOpen[id] ?? folder.expanded))
  }

  /// Opens folder `id` of `folders`, and each closed folder it is under,
  /// to show what was just put in it, as the Flutter sidebar does.
  private func expandFolder(_ id: String, of folders: [FolderSummary]) {
    let known = Dictionary(folders.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var seen: Set<String> = []
    var cursor: String? = id
    while let at = cursor, let folder = known[at], seen.insert(at).inserted {
      if !(folderOpen[at] ?? folder.expanded) { setFolder(at, open: true) }
      cursor = folderIsNested(folder) ? folder.parentId : nil
    }
  }

  private func setFolder(_ id: String, open: Bool) {
    folderOpen[id] = open
    republish()
    guard let client else { return }
    sent += 1
    let request = sent
    folderToggled[id] = request
    Task {
      guard
        let answer = try? await client.call(
          Methods.FoldersSetExpanded.self, SetFolderExpanded(id: id, expanded: open))
      else { return }
      show(answer, answering: request)
    }
  }

  /// Something changed that a folder's answer may not show (a pull, a
  /// change in its listed chats, a new session after a failed read): it is
  /// asked again, and a reply to the ask on its way is dropped. The answer
  /// stays shown meanwhile.
  private func makeStale(_ id: String) {
    reads[id]?.current = false
    reads[id]?.failed = false
    reads[id]?.ask = 0
  }

  /// The rule, applied each time the rows are built from `visible`, the
  /// open folders they show. A folder out of view (closed here or by the
  /// host, or under a closed folder or section) forgets its read, and a
  /// reply on its way with it; a folder in view without a current answer
  /// is asked, unless a read is out, the last one failed, or a pull runs.
  /// Says whether it asked.
  private func settleFolders(visible: [String]) -> Bool {
    let inView = Set(visible)
    for id in reads.keys where !inView.contains(id) { reads[id] = nil }
    guard let client, !pulling else { return false }
    var asked = false
    for id in visible {
      var read = reads[id] ?? FolderRead()
      guard !read.current, read.ask == 0, !read.failed else { continue }
      asks += 1
      read.ask = asks
      reads[id] = read
      asked = true
      let ask = asks
      Task {
        let answer = try? await client.call(Methods.ChatsFolder.self, FolderRef(folderId: id))
        guard reads[id]?.ask == ask else { return }
        reads[id]?.ask = 0
        if let answer {
          reads[id]?.answer = answer.chats
          reads[id]?.current = true
        } else {
          // Not an answer: the list's own chats show, as the Flutter
          // sidebar's do, until something changes (a new session included).
          reads[id]?.answer = nil
          reads[id]?.failed = true
        }
        republish()
      }
    }
    return asked
  }

  // MARK: Hand-offs

  /// Hands a chat to Flutter to open; its row spins until Flutter says how
  /// it went.
  public func open(chat id: String) async {
    opens += 1
    let pick = opens
    opening = id
    republish()
    _ = await perform(.openChat(id))
    guard opens == pick else { return }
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

  // MARK: Search

  /// Searches for `text` once typing pauses (`searchDelay`): the core's
  /// one search (`chats.search`), shown flat in place of the list. An empty
  /// query brings the list back.
  public func search(_ text: String) {
    guard hasChats else { return }
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed != query else { return }
    query = trimmed
    searches += 1
    searching?.cancel()
    guard !trimmed.isEmpty else {
      hits = []
      if searchState != .idle { searchState = .idle }
      republish()
      return
    }
    if searchState == .idle {
      searchState = .searching
      republish()
    }
    let asked = searches
    let wait = wait
    searching = Task { [weak self] in
      await wait(Self.searchDelay)
      guard let self, asked == self.searches else { return }
      await self.ask(asked)
    }
  }

  /// Asks the search again now: a pull, or an action that changed a hit.
  private func searchNow() async {
    searches += 1
    await ask(searches)
  }

  /// Asks the search showing again once the changes that arrive now have
  /// paused: a pull brings chats in, one is renamed or deleted elsewhere,
  /// the index is built after the first pull. The core's own search reruns
  /// on these too (`_rerunWhenChatsChange`).
  private func searchAgainSoon() {
    guard !query.isEmpty else { return }
    searches += 1
    searching?.cancel()
    let asked = searches
    let wait = wait
    searching = Task { [weak self] in
      await wait(Self.searchDelay)
      guard let self, asked == self.searches else { return }
      await self.ask(asked)
    }
  }

  private func ask(_ asked: Int) async {
    guard let client else { return }
    let next: SearchState
    do {
      let answer = try await client.call(Methods.ChatsSearch.self, ChatSearchQuery(query: query))
      guard asked == searches else { return }
      hits = answer.hits
      next = hits.isEmpty ? .empty : .results
    } catch {
      guard asked == searches else { return }
      hits = []
      next = .failed
      searchRefusal = AlwaysRefusal(error)
    }
    if searchState != next { searchState = next }
    republish()
  }

  // MARK: Actions

  /// What an action does to the folders showing its chat.
  private enum Effect {
    /// The chat stays where it is listed.
    case stays
    /// It leaves the list (archived, deleted): off at once, back if refused.
    case leaves
    /// It moves into the folder with this id, or out of any with nil.
    case moves(String?)
  }

  public func setPinned(_ id: String, _ pinned: Bool) async {
    await change(id, failing: .pin) {
      try await $0.call(Methods.ChatsSetPinned.self, SetChatFlag(id: id, value: pinned))
    }
  }

  public func setArchived(_ id: String, _ archived: Bool) async {
    await change(id, failing: archived ? .archive : .unarchive, archived ? .leaves : .stays) {
      try await $0.call(Methods.ChatsSetArchived.self, SetChatFlag(id: id, value: archived))
    }
  }

  /// Asked once the person has confirmed it.
  public func delete(_ id: String) async {
    await change(id, failing: .delete, .leaves) {
      try await $0.call(Methods.ChatsDelete.self, ChatRef(id: id))
    }
  }

  public func rename(_ id: String, to title: String) async {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    await change(id, failing: .rename) {
      try await $0.call(Methods.ChatsRename.self, RenameChat(id: id, title: trimmed))
    }
  }

  public func markUnread(_ id: String) async {
    await change(id, failing: .markUnread) {
      try await $0.call(Methods.ChatsMarkUnread.self, MarkUnread(chatId: id, unread: true))
    }
  }

  /// Into folder `folderId`, or out of any with nil.
  public func move(_ id: String, to folderId: String?) async {
    await change(id, failing: .move, .moves(folderId)) {
      try await $0.call(Methods.ChatsMove.self, MoveChat(chatId: id, folderId: folderId))
    }
  }

  /// Into a new top-level folder named `name`.
  public func moveToNewFolder(_ id: String, named name: String) async {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let client, !trimmed.isEmpty else { return }
    sent += 1
    let request = sent
    let gone = chatsGone
    let accounts = accountChanges.count
    do {
      let created = try await client.call(Methods.FoldersCreate.self, CreateFolder(name: trimmed))
      // Another account by now: its chats are not this one's to move.
      guard gone == chatsGone, accounts == accountChanges.count else { return }
      show(created.list, answering: request)
      await move(id, to: created.folder.id)
    } catch {
      fail(.failed(.createFolder, error), since: gone)
    }
  }

  // MARK: Folder actions

  /// A folder named `name` at the top level, or in `parentId`, which opens
  /// to show it.
  public func createFolder(named name: String, in parentId: String?) async {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let client, !trimmed.isEmpty else { return }
    sent += 1
    let request = sent
    let gone = chatsGone
    do {
      let created = try await client.call(
        Methods.FoldersCreate.self, CreateFolder(name: trimmed, parentId: parentId))
      show(created.list, answering: request)
    } catch {
      fail(.failed(.createFolder, error), since: gone)
      return
    }
    if let parentId, gone == chatsGone { expandFolder(parentId, of: folders) }
  }

  public func renameFolder(_ id: String, to name: String) async {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    await changeFolder(failing: .renameFolder) {
      try await $0.call(Methods.FoldersRename.self, RenameFolder(id: id, name: trimmed))
    }
  }

  /// Into folder `parentId`, which opens to show it, or to the top level
  /// with nil. It keeps its own open state, and its chats.
  public func moveFolder(_ id: String, to parentId: String?) async {
    let gone = chatsGone
    await changeFolder(failing: .moveFolder) { client in
      let answer = try await client.call(Methods.FoldersMove.self, MoveFolder(id: id, parentId: parentId))
      // Opened before the answer shows, so the folder never drops out of
      // view under a closed one, which would forget its chats' read.
      if let parentId, gone == chatsGone { expandFolder(parentId, of: answer.folders) }
      return answer
    }
  }

  /// Asked once the person has confirmed it. The folder and those under it
  /// leave at once, with the rows they show; their chats come back where
  /// the host lists them (out of any folder), or the folders come back if
  /// the delete is refused.
  public func deleteFolder(_ id: String) async {
    // Hiding them forgets their chats' reads: kept here for a refusal,
    // when the host may not be there to read them again.
    let kept = reads
    let filedThen = filed
    let pullsThen = pulls
    let gone = chatsGone
    departingFolders.insert(id)
    republish()
    let deleted = await changeFolder(failing: .deleteFolder) {
      try await $0.call(Methods.FoldersDelete.self, FolderRef(folderId: id))
    }
    // The chats went meanwhile: the reads kept here were theirs.
    guard gone == chatsGone else { return }
    departingFolders.remove(id)
    if !deleted {
      for (folder, var read) in kept where reads[folder] == nil {
        read.ask = 0
        // What a read in view would have gone stale on meanwhile, its
        // listed chats changing (one moved out, say) or a pull: it shows
        // again, and is asked again. The others stay as they were.
        if pulls != pullsThen || (filed[folder] ?? []) != (filedThen[folder] ?? []) {
          read.current = false
          read.failed = false
        }
        reads[folder] = read
      }
    }
    republish()
  }

  /// Runs a folder action and shows the list it answers with; says whether
  /// the host did it.
  @discardableResult
  private func changeFolder(
    failing: ChatActionFailure, _ call: (ScreenHostClient) async throws -> ChatList
  ) async -> Bool {
    guard let client else { return false }
    sent += 1
    let request = sent
    let gone = chatsGone
    do {
      show(try await call(client), answering: request)
      return true
    } catch {
      fail(.failed(failing, error), since: gone)
      return false
    }
  }

  /// A copy on its server, which then opens as a picked chat does.
  public func duplicate(_ id: String) async {
    guard let client else { return }
    let gone = chatsGone
    do {
      let copy = try await client.call(Methods.ChatsClone.self, ChatRef(id: id))
      guard gone == chatsGone else { return }
      await open(chat: copy.chatId)
    } catch {
      fail(.duplicate(error), since: gone)
    }
  }

  public func generateTitle(_ id: String) async {
    guard let client else { return }
    let showing = foldersShowing(id)
    let gone = chatsGone
    do {
      let generated = try await client.call(Methods.ChatsGenerateTitle.self, ChatRef(id: id))
      if case .none = generated.outcome { fail(.generateTitleNone, since: gone) }
    } catch {
      fail(.failed(.generateTitle, error), since: gone)
      return
    }
    guard gone == chatsGone else { return }
    // A chat the list does not hold changes title only in its folder's read.
    for folder in showing { makeStale(folder) }
    republish()
  }

  /// Flutter's share sheet, once the drawer has gone.
  public func share(_ id: String) async { _ = await perform(.shareChat(id)) }

  /// The open folders whose rows show chat `id`: by their reads, and the
  /// folder the list files it in.
  private func foldersShowing(_ id: String) -> Set<String> {
    var showing = Set(reads.compactMap { folder, read in
      read.answer?.contains { $0.id == id } == true ? folder : nil
    })
    if let filedIn = list?.chats.first(where: { $0.id == id })?.folderId { showing.insert(filedIn) }
    return showing
  }

  /// Runs an action on chat `id` and shows the list it answers with. A
  /// folder's read changes only when its listed chats do, which misses a
  /// chat the list has not paged in: the folders that showed the chat, and
  /// the one it moves into, are asked again, and one it left drops its row
  /// at once. A search showing it is asked again.
  private func change(
    _ id: String,
    failing: ChatActionFailure,
    _ effect: Effect = .stays,
    _ call: (ScreenHostClient) async throws -> ChatList
  ) async {
    guard let client else { return }
    let showing = foldersShowing(id)
    let leaves = if case .leaves = effect { true } else { false }
    if leaves {
      departing.insert(id)
      republish()
    }
    sent += 1
    let request = sent
    let gone = chatsGone
    let answer: ChatList
    do {
      answer = try await call(client)
    } catch {
      guard gone == chatsGone else { return }
      if leaves {
        departing.remove(id)
        republish()
      }
      failure = .failed(failing, error)
      return
    }
    // The chats went meanwhile: nothing of this action is theirs any more,
    // nor the next account's.
    guard gone == chatsGone else { return }
    var touched = showing
    if case .moves(let into?) = effect { touched.insert(into) }
    for folder in touched where reads[folder] != nil {
      let left =
        switch effect {
        case .stays: false
        case .leaves: true
        case .moves(let into): folder != into
        }
      if left { reads[folder]?.answer?.removeAll { $0.id == id } }
      makeStale(folder)
    }
    if !show(answer, answering: request) { republish() }
    if !query.isEmpty { await searchNow() }
    if leaves {
      // A deleted chat is off the hits too: a change may have overtaken the
      // search just asked. An archived one still matches, and stays.
      if case .delete = failing { hits.removeAll { $0.chatId == id } }
      departing.remove(id)
      republish()
    }
  }

  // MARK: Publishing

  /// The chats history went (the last account signed out): nothing of the
  /// list stays to show should it come back, and every answer on its way,
  /// a failure too, is dropped.
  private func dropChats() {
    chatsGone += 1
    pulling = false
    departing = []
    departingFolders = []
    sent += 1
    shownAnswer = sent
    syncEvents += 1
    searches += 1
    searching?.cancel()
    searching = nil
    pagingRun += 1
    list = nil
    reads = [:]
    filed = [:]
    folderOpen = [:]
    folderToggled = [:]
    opening = nil
    query = ""
    hits = []
    hasMore = false
    if searchState != .idle { searchState = .idle }
    if loadError != nil { loadError = nil }
    if loadRefusal != nil { loadRefusal = nil }
    if sync != nil { sync = nil }
    if !sections.isEmpty {
      changedRows = []
      rowsByID = [:]
      sections = []
    }
    if loaded { loaded = false }
  }

  /// Reports an action's failure, unless the chats it acted on have gone
  /// since it began (`gone` is `chatsGone` as it then stood).
  private func fail(_ failing: ChatActionFailure, since gone: Int) {
    if gone == chatsGone { failure = failing }
  }

  /// Shows `answer` unless a newer one is shown; says whether it did.
  @discardableResult
  private func show(_ answer: ChatList, answering request: Int) -> Bool {
    guard request > shownAnswer else { return false }
    shownAnswer = request
    list = answer
    // What the host now lists as asked here needs no keeping, unless the
    // answer is older than the last tap on the folder.
    for folder in answer.folders
    where folderOpen[folder.id] == folder.expanded && request >= (folderToggled[folder.id] ?? 0) {
      folderOpen[folder.id] = nil
      folderToggled[folder.id] = nil
    }
    var nowFiled: [String: Set<String>] = [:]
    let known = Set(answer.folders.map(\.id))
    // Pinned and archived chats too: the folder's own answer holds them.
    for chat in answer.chats {
      guard let folderId = chat.folderId, known.contains(folderId) else { continue }
      nowFiled[folderId, default: []].insert(chat.id)
    }
    for id in reads.keys where (filed[id] ?? []) != (nowFiled[id] ?? []) { makeStale(id) }
    filed = nowFiled
    publish(answer)
    return true
  }

  private func republish() {
    guard let list else { return }
    publish(list)
  }

  /// Sets only what changed: a list that repeats the rows publishes nothing.
  private func publish(_ answer: ChatList) {
    let state = signposter.beginInterval("model.apply", id: signposter.makeSignpostID())
    var next: [ChatListSection]
    if searchState != .idle {
      // The folders keep their reads for the list's return.
      next = searchRows(of: answer)
    } else {
      let openFolders: [String]
      (next, openFolders) = rows(of: answer)
      // Asks the folders in view that need it; drawn again to show the
      // ones on their way.
      if settleFolders(visible: openFolders) {
        (next, _) = rows(of: answer)
      }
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
    pagingRows = searchState == .idle ? Set(ordered.suffix(Self.pagingDistance).map(\.id)) : []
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
      guard !departing.contains(chat.id) else { return nil }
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
    // Hermes is the switcher's other history (`SidebarHistory`), not a row,
    // as in the sliding sidebar.
    let destinations = shown.destinations.filter { $0 != SidebarHistory.Kind.hermes.rawValue }.map {
      ChatListRow.destination($0, selected: $0 == shown.destination)
    }
    if !destinations.isEmpty {
      sections.append(ChatListSection(kind: .destinations, rows: destinations))
    }
    if !sorted.pinned.isEmpty {
      let rows = isOpen(.pinned) ? sorted.pinned.compactMap { line($0, depth: 0, inPinned: true) } : []
      sections.append(section(.pinned, rows))
    }
    let roots = sorted.folders.filter { !departingFolders.contains($0.folder.id) }
    let nothing = sorted.pinned.isEmpty && roots.isEmpty && sorted.recent.isEmpty
      && max(answer.archivedCount, sorted.archived.count) == 0
    // As the Flutter sidebar: where folders can be made, the header stays
    // while there are none, to offer New Folder, with nothing to close.
    if !roots.isEmpty || (answer.foldersEnabled && !nothing) {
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
        let chats = folderChats(filed: node.chats, answered: reads[id]?.answer, listed: listed)
        let loading = chats.isEmpty && (reads[id]?.ask ?? 0) != 0
        let children = node.children.filter { !departingFolders.contains($0.folder.id) }
        for (index, child) in children.enumerated() {
          let more = index < children.count - 1 || !chats.isEmpty || loading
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
        for (index, node) in roots.enumerated() {
          add(node, ancestors: [], continues: index < roots.count - 1)
        }
      }
      let open: Bool? = roots.isEmpty ? nil : isOpen(.folders)
      sections.append(ChatListSection(kind: .folders, rows: [.header(.folders, open: open)] + tree))
    }
    if !sorted.recent.isEmpty {
      let rows = isOpen(.recent) ? sorted.recent.compactMap { line($0, depth: 0) } : []
      sections.append(section(.recent, rows))
    }
    // As the Flutter sidebar counts them: those not paged in too.
    let archived = max(answer.archivedCount, sorted.archived.count)
    if nothing {
      sections.append(ChatListSection(kind: .empty, rows: [.empty]))
    }
    if archived > 0 {
      sections.append(ChatListSection(kind: .archived, rows: [.archived(count: archived)]))
    }
    return (sections, openFolders)
  }

  /// The search's hits, flat, each drawn as the list has the chat where it
  /// holds it (its marks stay current), else as the hit carries it.
  private func searchRows(of answer: ChatList) -> [ChatListSection] {
    var rows: [ChatListRow] = []
    if searchState == .results {
      let listed = Dictionary(answer.chats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      var seen: Set<String> = []
      for hit in hits where !departing.contains(hit.chatId) && seen.insert(hit.chatId).inserted {
        let known = listed[hit.chatId] ?? hit.summary
        let chat =
          known ?? ChatSummary(id: hit.chatId, title: hit.title, updatedAtMs: hit.updatedAtMs)
        var line = ChatLine(
          chat: chat, depth: 0, selected: chat.id == shown.chatId, opening: chat.id == opening,
          showsPin: chat.pinned, folderId: nil)
        line.snippet = SearchSnippet(hit.snippet, title: chat.title)
        line.inSearch = true
        line.hasMenu = known != nil
        rows.append(.chat(line))
      }
    }
    if rows.isEmpty {
      rows = [.searchStatus(searchState == .results ? .empty : searchState, refusal: searchRefusal)]
    }
    return [ChatListSection(kind: .search, rows: rows)]
  }
}

extension ChatListModel: ChatRowActing {}

/// A folder's read: its last answer, whether it still holds, and the ask
/// on its way (0 for none).
private struct FolderRead {
  var answer: [ChatSummary]?
  var current = false
  var ask = 0
  var failed = false
}

/// An open folder's chats, by the Flutter sidebar's rule
/// (`chats_drawer.dart`, over `folderConversationSummariesProvider`): the
/// folder's own answer (`chats.folder`, this device's rows in it and the
/// server's) whenever it has any, in its order, whatever the list files
/// elsewhere, then the chats the list files in it that the answer does not
/// hold yet (moved in since it was asked, as Flutter's local rows have
/// them); until it answers, or when it answers none, the chats the list
/// files in it. A chat the list holds is drawn as the list has it, whose
/// marks (answering, unread) stay current.
func folderChats(
  filed: [ChatSummary],
  answered: [ChatSummary]?,
  listed: [String: ChatSummary]
) -> [ChatSummary] {
  guard let answered, !answered.isEmpty else { return filed }
  var seen: Set<String> = []
  let shown = answered.compactMap { chat -> ChatSummary? in
    let shown = listed[chat.id] ?? chat
    // An archived chat is the Archived list's, by the core's section rule,
    // though this device's row may file it here until the next pull. The
    // list's word, where it holds the chat, is newer than this answer's.
    guard !shown.archived, seen.insert(chat.id).inserted else { return nil }
    return shown
  }
  return shown + filed.filter { seen.insert($0.id).inserted }
}
