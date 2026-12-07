import Combine
import ConduitProtocol
import XCTest

@testable import ConduitScreens

private func chat(
  _ id: String,
  pinned: Bool = false,
  folderId: String? = nil,
  unread: Bool = false
) -> ChatSummary {
  ChatSummary(
    id: id, title: "Kite knots \(id)", updatedAtMs: 1, pinned: pinned, folderId: folderId,
    unread: unread)
}

private func list(
  _ chats: [ChatSummary],
  hasMore: Bool = false,
  archived: Int = 0,
  folders: [FolderSummary] = []
) -> ChatList {
  ChatList(chats: chats, hasMore: hasMore, archivedCount: archived, folders: folders)
}

/// Runs the shared cases of the core's section rule
/// (`packages/conduit_core/test/fixtures/sidebar_sections.json`), the file
/// the core's own test reads.
final class SidebarSectionsFixtureTests: XCTestCase {
  static let fixture = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()  // ConduitScreensTests
    .deletingLastPathComponent()  // Tests
    .deletingLastPathComponent()  // ConduitScreens
    .deletingLastPathComponent()  // ios
    .deletingLastPathComponent()  // the repository
    .appendingPathComponent("packages/conduit_core/test/fixtures/sidebar_sections.json")

  func testTheSharedCases() throws {
    let file = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixture))
    let cases = try XCTUnwrap((file as? [String: Any])?["cases"] as? [[String: Any]])
    XCTAssertGreaterThan(cases.count, 5, "only \(cases.count) cases")
    for testCase in cases {
      let name = testCase["name"] as? String ?? "?"
      let sections = sidebarChatSections(
        chats: try (testCase["chats"] as? [[String: Any]] ?? []).map {
          // The fixture gives only what the rule reads; the protocol
          // requires a title and a time.
          try Self.decode(ChatSummary.self, ["title": "", "updatedAtMs": 0].merging($0) { $1 })
        },
        folders: try (testCase["folders"] as? [[String: Any]] ?? []).map {
          try Self.decode(FolderSummary.self, $0)
        },
        foldersEnabled: testCase["foldersEnabled"] as? Bool ?? true
      )
      let described = try JSONSerialization.data(
        withJSONObject: Self.describe(sections), options: .sortedKeys)
      let expected = try JSONSerialization.data(
        withJSONObject: XCTUnwrap(testCase["expected"]), options: .sortedKeys)
      XCTAssertEqual(
        String(decoding: described, as: UTF8.self), String(decoding: expected, as: UTF8.self),
        name)
    }
  }

  private static func decode<T: Decodable>(_ type: T.Type, _ object: [String: Any]) throws -> T {
    try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: object))
  }

  private static func describe(_ sections: SidebarChatSections) -> [String: Any] {
    [
      "pinned": sections.pinned.map(\.id),
      "folders": sections.folders.map(describe),
      "recent": sections.recent.map(\.id),
      "archived": sections.archived.map(\.id),
    ]
  }

  private static func describe(_ node: SidebarFolderNode) -> [String: Any] {
    ["id": node.folder.id, "chats": node.chats.map(\.id), "children": node.children.map(describe)]
  }
}

@MainActor
final class ChatListModelTests: XCTestCase {
  private var host: FakeHost!

  override func setUp() async throws {
    host = FakeHost()
  }

  /// Lets the model's own tasks run to where they wait.
  private func settle() async {
    for _ in 0..<50 { await Task.yield() }
  }

  private func opened(_ first: ChatList) async -> ChatListModel {
    host.answer(Methods.ChatsList.self, first)
    let model = ChatListModel(client: host)
    await settle()
    return model
  }

  private func changed() {
    host.send(.chatsChanged(ChatsChanged()), named: "chats.changed")
  }

  private func ids(_ model: ChatListModel) -> [String] {
    model.sections.flatMap { $0.rows.map(\.id) }
  }

  func testRowsFollowTheSectionsWithOpenFoldersAndTheArchivedRow() async {
    let model = await opened(
      list(
        [
          chat("p", pinned: true), chat("r"), chat("f", folderId: "outer"),
          chat("g", folderId: "in"),
        ],
        archived: 4,
        folders: [
          FolderSummary(id: "outer", name: "Outer", expanded: true),
          FolderSummary(id: "in", name: "Inner", parentId: "outer"),
        ]))

    XCTAssertEqual(model.sections.map(\.kind), [.pinned, .folders, .recent, .archived])
    // An open folder shows its subfolders, then its chats; a closed one
    // shows neither.
    XCTAssertEqual(
      ids(model), ["chat:p", "folder:outer", "folder:in", "chat:f", "chat:r", "archived"])
    XCTAssertEqual(
      model.sections[1].rows[1],
      .folder(FolderSummary(id: "in", name: "Inner", parentId: "outer"), depth: 1, open: false))

    model.toggleFolder("in")
    XCTAssertEqual(
      ids(model),
      ["chat:p", "folder:outer", "folder:in", "chat:g", "chat:f", "chat:r", "archived"])
    model.toggleFolder("outer")
    XCTAssertEqual(ids(model), ["chat:p", "folder:outer", "chat:r", "archived"])
  }

  func testABurstOfChangesListsOnce() async {
    let model = await opened(list([chat("a")]))
    XCTAssertEqual(host.count(Methods.ChatsList.self), 1)

    host.answer(Methods.ChatsList.self, list([chat("a"), chat("b")]))
    for _ in 0..<20 { changed() }
    await model.settled()
    // Anything else the burst started has run by now.
    await settle()
    await model.settled()

    XCTAssertEqual(host.count(Methods.ChatsList.self), 2, "one list for the burst")
    XCTAssertEqual(ids(model), ["chat:a", "chat:b"])
  }

  func testChangesWhileAListIsOnItsWayAskOnceMoreAfterIt() async {
    let model = await opened(list([chat("a")]))
    host.hold(Methods.ChatsList.self)
    host.answer(Methods.ChatsList.self, list([chat("old")]), list([chat("new")]))
    changed()
    await settle()
    for _ in 0..<5 { changed() }
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsList.self), 2, "one on its way")

    host.release(Methods.ChatsList.self)
    await settle()
    host.release(Methods.ChatsList.self)
    await model.settled()

    XCTAssertEqual(host.count(Methods.ChatsList.self), 3, "once more, not five times")
    XCTAssertEqual(ids(model), ["chat:new"])
  }

  func testALateOlderAnswerDoesNotReplaceANewerList() async {
    let model = await opened(list([chat("a"), chat("b")], hasMore: true))

    // The next page is asked for, and answers late with the list as it
    // stood then.
    host.hold(Methods.ChatsLoadMore.self)
    host.answer(
      Methods.ChatsLoadMore.self, list([chat("a"), chat("b"), chat("c")], hasMore: true))
    let paging = Task { await model.rowAppeared("chat:b") }
    await settle()

    // A change lists meanwhile, and that answer lands first.
    host.answer(Methods.ChatsList.self, list([chat("z"), chat("a"), chat("b"), chat("c")]))
    changed()
    await model.settled()
    XCTAssertEqual(ids(model), ["chat:z", "chat:a", "chat:b", "chat:c"])

    host.release(Methods.ChatsLoadMore.self)
    await paging.value

    XCTAssertEqual(ids(model), ["chat:z", "chat:a", "chat:b", "chat:c"])
    XCTAssertFalse(model.hasMore)
    XCTAssertFalse(model.loadingMore)
  }

  func testPagingAppendsAtTheEndAndStopsWhenThereIsNoMore() async {
    let model = await opened(list([chat("a"), chat("b")], hasMore: true))
    host.answer(Methods.ChatsLoadMore.self, list([chat("a"), chat("b"), chat("c")]))

    // A row far from the end asks for nothing.
    await model.rowAppeared("chat:nowhere")
    XCTAssertEqual(host.count(Methods.ChatsLoadMore.self), 0)

    await model.rowAppeared("chat:b")
    XCTAssertEqual(ids(model), ["chat:a", "chat:b", "chat:c"])
    XCTAssertFalse(model.hasMore)

    await model.rowAppeared("chat:c")
    XCTAssertEqual(host.count(Methods.ChatsLoadMore.self), 1, "nothing more to page")
  }

  func testPagesThatAddOnlyHiddenChatsAskForTheNextPage() async {
    let closed = [FolderSummary(id: "f", name: "Kites")]
    let model = await opened(list([chat("a", folderId: "f")], hasMore: true, folders: closed))
    // Two pages of chats in the closed folder show nothing new, then one
    // that does.
    host.answer(
      Methods.ChatsLoadMore.self,
      list([chat("a", folderId: "f"), chat("b", folderId: "f")], hasMore: true, folders: closed),
      list(
        [chat("a", folderId: "f"), chat("b", folderId: "f"), chat("c", folderId: "f")],
        hasMore: true, folders: closed),
      list(
        [chat("a", folderId: "f"), chat("b", folderId: "f"), chat("c", folderId: "f"), chat("d")],
        folders: closed))

    await model.rowAppeared("folder:f")

    XCTAssertEqual(host.count(Methods.ChatsLoadMore.self), 3)
    XCTAssertEqual(ids(model), ["folder:f", "chat:d"])
  }

  func testAHostThatAlwaysHasMoreHiddenChatsStopsAfterALimit() async {
    let closed = [FolderSummary(id: "f", name: "Kites")]
    let hidden = list([chat("a", folderId: "f")], hasMore: true, folders: closed)
    let model = await opened(hidden)
    host.answer(Methods.ChatsLoadMore.self, hidden)

    await model.rowAppeared("folder:f")

    XCTAssertEqual(host.count(Methods.ChatsLoadMore.self), ChatListModel.hiddenPageLimit)
    XCTAssertFalse(model.loadingMore)
  }

  func testHiddenPagesStopWhenTheScreenGoes() async {
    let closed = [FolderSummary(id: "f", name: "Kites")]
    let hidden = list([chat("a", folderId: "f")], hasMore: true, folders: closed)
    let model = await opened(hidden)
    host.answer(Methods.ChatsLoadMore.self, hidden)
    host.hold(Methods.ChatsLoadMore.self)
    let paging = Task { await model.rowAppeared("folder:f") }
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsLoadMore.self), 1, "the first hidden page on its way")

    model.stopPaging()
    host.release(Methods.ChatsLoadMore.self)
    await paging.value

    XCTAssertEqual(host.count(Methods.ChatsLoadMore.self), 1, "none after the screen went")
    XCTAssertFalse(model.loadingMore)
  }

  func testRelistingStopsWhenCancelled() async {
    let model = await opened(list([chat("a")]))
    host.hold(Methods.ChatsList.self)
    let relisting = Task { await model.relist(times: 20) }
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsList.self), 2, "the first of twenty on its way")

    relisting.cancel()
    host.release(Methods.ChatsList.self)
    await relisting.value
    await model.settled()

    XCTAssertEqual(host.count(Methods.ChatsList.self), 2, "none after the cancel")
  }

  func testAnUnchangedRowKeepsItsIdentityAcrossARefetch() async {
    let model = await opened(list([chat("a"), chat("b"), chat("c")]))
    let before = model.sections
    var changes = 0
    let counting = model.objectWillChange.sink { changes += 1 }
    defer { counting.cancel() }

    // The same list again publishes nothing.
    host.answer(Methods.ChatsList.self, list([chat("a"), chat("b"), chat("c")]))
    changed()
    await model.settled()
    XCTAssertEqual(changes, 0)

    host.answer(Methods.ChatsList.self, list([chat("a"), chat("b", unread: true), chat("c")]))
    changed()
    await model.settled()

    XCTAssertEqual(changes, 1)
    XCTAssertEqual(ids(model), ["chat:a", "chat:b", "chat:c"])
    XCTAssertEqual(model.changedRows, ["chat:b"], "only the row that changed is redrawn")
    XCTAssertEqual(model.sections[0].rows[0], before[0].rows[0])
    XCTAssertEqual(model.sections[0].rows[2], before[0].rows[2])
  }
}
