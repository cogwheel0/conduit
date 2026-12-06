import Combine
import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// The in-app host as the screen sees it: answers per method, calls it can
/// hold, and events it sends.
@MainActor
private final class FakeHost: ScreenHostClient {
  var state: HostConnectionState = .connected
  /// Each call, by method name and its params.
  private(set) var calls: [(method: String, params: Any)] = []
  /// Answers by method name: the next one each call takes; the last stays.
  var answers: [String: [Result<Any, Error>]] = [:]
  private var held: Set<String> = []
  private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]
  private var handlers: [(HostConnectionEvent) -> Void] = []
  private(set) var reconnects = 0
  /// The last token `watch` handed out, while its watcher keeps it.
  private(set) weak var token: AnyObject?

  func call<M: ConduitMethod>(_ method: M.Type, _ params: M.Params) async throws -> M.Result {
    calls.append((M.name, params))
    // Its answer is the one waiting when the call starts, whenever it lands.
    guard var queue = answers[M.name], let answer = queue.first else {
      throw RpcError(code: .methodNotFound, debugMessage: M.name)
    }
    if queue.count > 1 {
      queue.removeFirst()
      answers[M.name] = queue
    }
    if held.contains(M.name) {
      await withCheckedContinuation { waiting[M.name, default: []].append($0) }
    }
    return try answer.get() as! M.Result
  }

  func watch(_ handler: @escaping (HostConnectionEvent) -> Void) -> AnyObject {
    handlers.append(handler)
    let token = NSObject()
    self.token = token
    return token
  }

  func reconnect() { reconnects += 1 }

  func answer<M: ConduitMethod>(_ method: M.Type, _ results: M.Result...) {
    answers[M.name] = results.map { .success($0) }
  }

  func fail<M: ConduitMethod>(_ method: M.Type, _ code: ErrorCode) {
    answers[M.name] = [.failure(RpcError(code: code, debugMessage: "refused"))]
  }

  func hold<M: ConduitMethod>(_ method: M.Type) { held.insert(M.name) }

  /// Lets the oldest held call of `method` go on, or the `newest`.
  func release<M: ConduitMethod>(_ method: M.Type, newest: Bool = false) {
    guard var queue = waiting[M.name], !queue.isEmpty else { return }
    let first = newest ? queue.removeLast() : queue.removeFirst()
    waiting[M.name] = queue
    if queue.isEmpty { held.remove(M.name) }
    first.resume()
  }

  func emit(_ event: HostConnectionEvent) {
    handlers.forEach { $0(event) }
  }

  func send(_ event: ConduitEvent, named name: String) {
    emit(.event(EventEnvelope(event: name, seq: 1), .success(event)))
  }

  func count<M: ConduitMethod>(_ method: M.Type) -> Int {
    calls.filter { $0.method == M.name }.count
  }

  func params<M: ConduitMethod>(_ method: M.Type) -> [M.Params] {
    calls.filter { $0.method == M.name }.compactMap { $0.params as? M.Params }
  }
}

private func chat(
  _ id: String,
  archived: Bool = true,
  pinned: Bool = false,
  folderId: String? = nil,
  unread: Bool = false,
  menu: ChatMenuAbilities = ChatMenuAbilities()
) -> ChatSummary {
  ChatSummary(
    id: id, title: "Tide tables \(id)", updatedAtMs: 1, pinned: pinned, archived: archived,
    folderId: folderId, unread: unread, menu: menu)
}

private func list(
  _ chats: [ChatSummary],
  count: Int? = nil,
  visible: Bool = true,
  folders: [FolderSummary] = []
) -> ChatList {
  ChatList(
    chats: chats,
    archivedCount: count ?? chats.filter { $0.archived && !$0.pinned }.count,
    archivedVisible: visible,
    folders: folders)
}

@MainActor
final class ArchivedChatsModelTests: XCTestCase {
  private var host: FakeHost!

  override func setUp() async throws {
    host = FakeHost()
    host.answer(Methods.SystemCapabilities.self, Capabilities())
    host.answer(Methods.SettingsGetApp.self, AppPreferences())
  }

  /// Lets the model's own tasks run to where they wait.
  private func settle() async {
    for _ in 0..<50 { await Task.yield() }
  }

  private func opened(_ first: ChatList) async -> ArchivedChatsModel {
    host.answer(Methods.ChatsSetArchivedVisible.self, first)
    let model = ArchivedChatsModel(client: host)
    await settle()
    return model
  }

  func testListsTheArchivedChatsNotPinnedAndIncludesThemFirst() async {
    let model = await opened(
      list([chat("a"), chat("b", pinned: true), chat("c", archived: false), chat("d")]))

    XCTAssertEqual(model.chats?.map(\.id), ["a", "d"])
    XCTAssertEqual(model.content, .rows)
    XCTAssertEqual(host.params(Methods.ChatsSetArchivedVisible.self).map(\.visible), [true])
  }

  func testLoadingUntilTheListArrives() async {
    host.hold(Methods.ChatsSetArchivedVisible.self)
    let model = await opened(list([chat("a")]))
    XCTAssertEqual(model.content, .loading)

    host.release(Methods.ChatsSetArchivedVisible.self)
    await settle()
    XCTAssertEqual(model.content, .rows)
  }

  func testChangesDuringAListAskOnceMoreAfterItAndOnlyTheNewestIsShown() async {
    host.hold(Methods.ChatsSetArchivedVisible.self)
    host.answer(
      Methods.ChatsSetArchivedVisible.self, list([chat("old")]), list([chat("new")]))
    let model = ArchivedChatsModel(client: host)
    await settle()
    for _ in 0..<3 { host.send(.chatsChanged(ChatsChanged()), named: "chats.changed") }
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsSetArchivedVisible.self), 1, "one on its way")

    // An action answers meanwhile: the list on its way is older.
    host.answer(Methods.ChatsRename.self, list([chat("renamed")]))
    await model.rename("renamed", to: "Ferry times")
    host.release(Methods.ChatsSetArchivedVisible.self)
    await settle()

    XCTAssertEqual(host.count(Methods.ChatsSetArchivedVisible.self), 2, "once more, not thrice")
    XCTAssertEqual(model.chats?.map(\.id), ["new"])
  }

  func testAListRepeatingWhatIsShownChangesNothing() async {
    let folders = [FolderSummary(id: "f1", name: "Sailing")]
    let model = await opened(list([chat("a"), chat("b")], count: 3, folders: folders))
    var changes = 0
    let counting = model.objectWillChange.sink { changes += 1 }
    defer { counting.cancel() }

    host.answer(
      Methods.ChatsSetArchivedVisible.self,
      list([chat("a"), chat("b"), chat("c", archived: false)], count: 3, folders: folders))
    host.send(.chatsChanged(ChatsChanged()), named: "chats.changed")
    host.send(.settingsChanged, named: "settings.changed")
    host.send(.capabilitiesChanged, named: "capabilities.changed")
    await settle()
    XCTAssertEqual(changes, 0)

    host.answer(
      Methods.ChatsSetArchivedVisible.self,
      list([chat("a"), chat("b", unread: true)], count: 3, folders: folders))
    host.send(.chatsChanged(ChatsChanged()), named: "chats.changed")
    await settle()
    XCTAssertEqual(changes, 1)
    XCTAssertEqual(model.chats?.map(\.unread), [false, true])
  }

  func testTheModelAndItsWatchGoWithTheScreen() async {
    host.answer(Methods.ChatsLoadMoreArchived.self, list([chat("a"), chat("b")]))
    weak var gone: ArchivedChatsModel?
    do {
      let model = await opened(list([chat("a")], count: 2))
      var exits: [ArchivedChatsModel.Exit] = []
      model.onExit = { exits.append($0) }
      model.onAppearance = { [weak model] _ in _ = model?.chats }
      host.send(.chatsChanged(ChatsChanged()), named: "chats.changed")
      host.send(.settingsChanged, named: "settings.changed")
      await model.rowAppeared("a")
      await model.refresh()
      await settle()
      gone = model
    }
    await settle()

    XCTAssertNil(gone)
    XCTAssertNil(host.token, "no longer watching the host")
  }

  func testPagesInTheNextArchivedChatsWhenTheLastRowShows() async {
    let model = await opened(list([chat("a"), chat("b")], count: 3))
    XCTAssertTrue(model.hasMore)
    host.answer(Methods.ChatsLoadMoreArchived.self, list([chat("a"), chat("b"), chat("c")]))

    await model.rowAppeared("a")
    XCTAssertEqual(host.count(Methods.ChatsLoadMoreArchived.self), 0, "not the last row")

    await model.rowAppeared("b")
    XCTAssertEqual(model.chats?.map(\.id), ["a", "b", "c"])
    XCTAssertFalse(model.hasMore)

    await model.rowAppeared("c")
    XCTAssertEqual(host.count(Methods.ChatsLoadMoreArchived.self), 1, "nothing more")
  }

  func testPullToRefreshRefreshesAndShowsTheAnswer() async {
    let model = await opened(list([chat("a"), chat("b")]))
    host.answer(Methods.ChatsRefresh.self, list([chat("a")]))

    await model.refresh()

    XCTAssertEqual(host.count(Methods.ChatsRefresh.self), 1)
    XCTAssertEqual(model.chats?.map(\.id), ["a"])

    // One that fails keeps the rows, and says so over them.
    host.fail(Methods.ChatsRefresh.self, .internal)
    await model.refresh()
    XCTAssertEqual(model.chats?.map(\.id), ["a"])
    XCTAssertEqual(model.failure, .refresh)
  }

  func testEachRowActionSendsItsCallAndTheRowsItTakesOffLeaveAtOnce() async {
    let model = await opened(list([chat("a"), chat("b"), chat("c"), chat("d")]))
    // The host answers with the list as it was: the row leaves all the same.
    let stale = list([chat("a"), chat("b"), chat("c"), chat("d")])
    host.answer(Methods.ChatsSetArchived.self, stale)
    host.answer(Methods.ChatsSetPinned.self, stale)
    host.answer(Methods.ChatsDelete.self, stale)

    await model.unarchive("a")
    await model.pin("b")
    await model.delete("c")

    XCTAssertEqual(model.chats?.map(\.id), ["d"])
    XCTAssertEqual(
      host.params(Methods.ChatsSetArchived.self).map { [$0.id: $0.value] }, [["a": false]])
    XCTAssertEqual(
      host.params(Methods.ChatsSetPinned.self).map { [$0.id: $0.value] }, [["b": true]])
    XCTAssertEqual(host.params(Methods.ChatsDelete.self).map(\.id), ["c"])
    XCTAssertNil(model.failure)

    // Once a list no longer holds one as archived, it is shown again when
    // it is archived again elsewhere.
    host.answer(
      Methods.ChatsSetArchivedVisible.self,
      list([chat("a", archived: false), chat("d")]),
      list([chat("a"), chat("d")]))
    host.send(.chatsChanged(ChatsChanged()), named: "chats.changed")
    await settle()
    XCTAssertEqual(model.chats?.map(\.id), ["d"])
    host.send(.chatsChanged(ChatsChanged()), named: "chats.changed")
    await settle()
    XCTAssertEqual(model.chats?.map(\.id), ["a", "d"], "archived again elsewhere")
  }

  func testRenameMarkUnreadAndMoveKeepTheRow() async {
    let folders = [
      FolderSummary(id: "f1", name: "Sailing"),
      FolderSummary(id: "f2", name: "Charts", parentId: "f1"),
    ]
    let model = await opened(list([chat("a")], folders: folders))
    let renamed = ChatSummary(id: "a", title: "Ferry times", updatedAtMs: 2, archived: true)
    host.answer(Methods.ChatsRename.self, list([renamed], folders: folders))
    host.answer(Methods.ChatsMarkUnread.self, list([renamed], folders: folders))
    host.answer(Methods.ChatsMove.self, list([renamed], folders: folders))

    await model.rename("a", to: "  Ferry times ")
    await model.rename("a", to: "   ")
    await model.markUnread("a")
    await model.move("a", to: "f2")
    await model.move("a", to: nil)

    XCTAssertEqual(host.params(Methods.ChatsRename.self).map(\.title), ["Ferry times"])
    XCTAssertEqual(host.params(Methods.ChatsMarkUnread.self).map(\.unread), [true])
    XCTAssertEqual(host.params(Methods.ChatsMove.self).map(\.folderId), ["f2", nil])
    XCTAssertEqual(model.chats?.map(\.title), ["Ferry times"])
  }

  func testMovingIntoANewFolderMakesItThenMoves() async {
    let model = await opened(list([chat("a")]))
    host.answer(
      Methods.FoldersCreate.self,
      FolderCreated(folder: FolderSummary(id: "made", name: "Logbook"), list: list([chat("a")])))
    host.answer(Methods.ChatsMove.self, list([chat("a", folderId: "made")]))

    await model.moveToNewFolder("a", named: " Logbook ")

    XCTAssertEqual(host.params(Methods.FoldersCreate.self).map(\.name), ["Logbook"])
    XCTAssertEqual(host.params(Methods.ChatsMove.self).map(\.folderId), ["made"])

    host.fail(Methods.FoldersCreate.self, .serverError)
    await model.moveToNewFolder("a", named: "Spares")
    XCTAssertEqual(model.failure, .createFolder)
    XCTAssertEqual(host.count(Methods.ChatsMove.self), 1)
  }

  func testMoveTargetsAreWritableFoldersParentsFirstWithoutTheChatsOwn() async {
    let model = await opened(
      list(
        [chat("a", folderId: "f2")],
        folders: [
          FolderSummary(id: "f2", name: "Charts", parentId: "f1"),
          FolderSummary(id: "f1", name: "Sailing"),
          FolderSummary(id: "f3", name: "Theirs", shared: true, canWrite: false),
          FolderSummary(id: "f4", name: "Tides", parentId: "f2"),
        ]))

    let targets = ArchivedChatsModel.moveTargets(for: model.chats![0], in: model.folders)

    XCTAssertEqual(targets.map(\.id), ["f1", "f4"])
    XCTAssertEqual(targets.map(\.path), [["Sailing"], ["Sailing", "Charts", "Tides"]])
  }

  func testOpenShareAndDuplicateHandTheChatBack() async {
    let model = await opened(list([chat("a")]))
    var exits: [ArchivedChatsModel.Exit] = []
    model.onExit = { exits.append($0) }
    host.answer(Methods.ChatsClone.self, ChatForked(chatId: "copy"))

    model.open("a")
    model.share("a")
    await model.duplicate("a")

    XCTAssertEqual(exits, [.openChat("a"), .shareChat("a"), .openChat("copy")])
  }

  func testGeneratedTitleSaysWhenTheModelWroteNone() async {
    let model = await opened(list([chat("a")]))
    host.answer(Methods.ChatsGenerateTitle.self, GeneratedTitle(outcome: .none))
    await model.generateTitle("a")
    XCTAssertEqual(model.failure, .generateTitleNone)

    model.failure = nil
    host.answer(Methods.ChatsGenerateTitle.self, GeneratedTitle(outcome: .saved, title: "Ferry times"))
    await model.generateTitle("a")
    XCTAssertNil(model.failure)
  }

  func testAFailedActionSaysSoAndKeepsTheRow() async {
    let model = await opened(list([chat("a")]))
    host.fail(Methods.ChatsSetArchived.self, .serverError)
    host.fail(Methods.ChatsDelete.self, .serverError)
    host.fail(Methods.ChatsClone.self, .serverError)

    await model.unarchive("a")
    XCTAssertEqual(model.failure, .unarchive)
    await model.delete("a")
    XCTAssertEqual(model.failure, .delete)
    await model.duplicate("a")
    XCTAssertEqual(model.failure, .duplicate)
    XCTAssertEqual(model.chats?.map(\.id), ["a"])
  }

  func testAListThatFailsCanBeTriedAgain() async {
    host.fail(Methods.ChatsSetArchivedVisible.self, .serverError)
    let model = ArchivedChatsModel(client: host)
    await settle()
    XCTAssertEqual(model.content, .failed(.serverError))

    host.answer(Methods.ChatsSetArchivedVisible.self, list([chat("a")]))
    await model.retry()
    XCTAssertEqual(model.content, .rows)
  }

  func testARefusedConnectionIsRetriedByReconnecting() async {
    host.state = .disconnected(.refused(.unavailable))
    let model = ArchivedChatsModel(client: host)
    host.emit(.disconnected(.refused(.unavailable)))
    XCTAssertEqual(model.content, .unreachable(canRetry: true))

    await model.retry()
    XCTAssertEqual(host.reconnects, 1)
    XCTAssertEqual(host.count(Methods.ChatsSetArchivedVisible.self), 0)

    // With rows already shown they stay, and pulling the list down is the
    // way to a session again: a refused one is never retried by itself.
    host.state = .connected
    let shown = await opened(list([chat("a")]))
    host.state = .disconnected(.refused(.unavailable))
    host.emit(.disconnected(.refused(.unavailable)))
    XCTAssertEqual(shown.content, .rows)

    await shown.refresh()
    XCTAssertEqual(host.reconnects, 2)
    XCTAssertEqual(host.count(Methods.ChatsRefresh.self), 0)
  }

  func testWithoutAClientItSaysItCannotReachTheApp() {
    XCTAssertEqual(ArchivedChatsModel(client: nil).content, .unreachable(canRetry: false))
  }

  func testRowsStayWhileTheConnectionOpensAgainThenAreReadAgain() async {
    let model = await opened(list([chat("a")]))
    host.state = .disconnected(.closedByHost)
    host.emit(.disconnected(.closedByHost))
    XCTAssertEqual(model.content, .rows)

    host.answer(Methods.ChatsSetArchivedVisible.self, list([chat("a"), chat("b")]))
    host.state = .connected
    host.emit(.connected(Self.handshake))
    await settle()
    XCTAssertEqual(model.chats?.map(\.id), ["a", "b"])
  }

  func testHermesOnlyRowsDoNotOpen() async {
    host.answer(Methods.SystemCapabilities.self, Capabilities(hermesOnly: true))
    let model = await opened(list([chat("a")]))
    var exits: [ArchivedChatsModel.Exit] = []
    model.onExit = { exits.append($0) }

    model.open("a")

    XCTAssertFalse(model.canOpen)
    XCTAssertTrue(exits.isEmpty)
  }

  func testFollowsTheAppsLookAndLanguageAsTheyChange() async {
    let model = await opened(list([chat("a")]))
    var told: [ScreenAppearance] = []
    model.onAppearance = { told.append($0) }
    host.answer(
      Methods.SettingsGetApp.self,
      AppPreferences(themeMode: .dark, themePaletteId: "t3_chat", localeCode: "de"))

    host.send(.settingsChanged, named: "settings.changed")
    await settle()

    XCTAssertEqual(told, [ScreenAppearance(paletteID: "t3_chat", style: .dark, languageTag: "de")])
    XCTAssertEqual(model.strings.localization, "de")
    XCTAssertEqual(model.strings.archived, "Archiviert")
    XCTAssertFalse(model.strings.rightToLeft)
  }

  func testCapabilitiesChangedIsReadAgain() async {
    let model = await opened(list([chat("a")]))
    host.answer(Methods.SystemCapabilities.self, Capabilities(hermesOnly: true))

    host.send(.capabilitiesChanged, named: "capabilities.changed")
    await settle()

    XCTAssertTrue(model.hermesOnly)
  }

  func testNoArchivedChatsIsEmpty() async {
    let model = await opened(list([chat("a", archived: false)]))
    XCTAssertEqual(model.content, .empty)

    // The last one unarchived from here.
    let one = await opened(list([chat("a")]))
    host.answer(Methods.ChatsSetArchived.self, list([chat("a", archived: false)]))
    await one.unarchive("a")
    XCTAssertEqual(one.content, .empty)
  }

  private static let handshake = HandshakeResponse(
    protocolVersion: protocolVersion,
    daemonVersion: "0.0.0",
    sessionId: "s",
    capabilities: Capabilities(),
    paths: DaemonPaths(userData: "", database: "", cache: "", logs: "", staging: ""),
    platform: "ios")
}
