import Combine
import ConduitProtocol
import XCTest

@testable import ConduitScreens

private func chat(
  _ id: String,
  pinned: Bool = false,
  archived: Bool = false,
  folderId: String? = nil,
  unread: Bool = false,
  answering: Bool = false,
  readOnly: Bool = false,
  updated: Int = 1,
  menu: ChatMenuAbilities = ChatMenuAbilities()
) -> ChatSummary {
  ChatSummary(
    id: id, title: "Kite knots \(id)", updatedAtMs: updated, pinned: pinned, archived: archived,
    folderId: folderId,
    readOnly: readOnly, unread: unread, answering: answering, menu: menu)
}

private func list(
  _ chats: [ChatSummary],
  hasMore: Bool = false,
  archived: Int = 0,
  folders: [FolderSummary] = [],
  foldersEnabled: Bool? = nil
) -> ChatList {
  // A list with no folders stands for an account without them, unless the
  // test says otherwise.
  ChatList(
    chats: chats, hasMore: hasMore, archivedCount: archived, folders: folders,
    foldersEnabled: foldersEnabled ?? !folders.isEmpty)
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

extension ChatListModelTests {
  static let handshake = HandshakeResponse(
    protocolVersion: protocolVersion,
    daemonVersion: "0.0.0",
    sessionId: "s",
    capabilities: Capabilities(),
    paths: DaemonPaths(userData: "", database: "", cache: "", logs: "", staging: ""),
    platform: "ios")
}

final class TreeGuidesTests: XCTestCase {
  func testTheLinesAreTheCoreRules() {
    // As folder_tree_guides_test.dart in the core: a chat two levels down,
    // its outer folder continuing, with rows after it.
    let guides = TreeGuides(ancestorsContinue: [true, true], continues: true)
    XCTAssertEqual(guides.width, 45)
    XCTAssertEqual(
      guides.lines(height: 40),
      [
        TreeGuideLine(22.5, 0, 22.5, 40),
        TreeGuideLine(37.5, 0, 37.5, 20), TreeGuideLine(37.5, 20, 45, 20),
        TreeGuideLine(37.5, 20, 37.5, 40),
      ])
    // The last row of a top-level folder: its branch stops at the middle.
    XCTAssertEqual(
      TreeGuides(ancestorsContinue: [false], continues: false).lines(height: 40),
      [TreeGuideLine(22.5, 0, 22.5, 20), TreeGuideLine(22.5, 20, 30, 20)])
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

  private func opened(_ first: ChatList, shown: DrawerShown = DrawerShown()) async
    -> ChatListModel
  {
    host.answer(Methods.ChatsList.self, first)
    let model = ChatListModel(client: host, shown: shown)
    await settle()
    return model
  }

  private func changed() {
    host.send(.chatsChanged(ChatsChanged()), named: "chats.changed")
  }

  private func ids(_ model: ChatListModel) -> [String] {
    model.sections.flatMap { $0.rows.map(\.id) }
  }

  private func line(_ model: ChatListModel, _ id: String) -> ChatLine? {
    guard case .chat(let line)? = model.row("chat:\(id)") else { return nil }
    return line
  }

  func testRowsFollowTheSectionsUnderTheirHeadersWithOpenFolders() async {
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
    // shows neither. Archived chats are counted on the last row.
    XCTAssertEqual(
      ids(model),
      [
        "header:pinned", "chat:p", "header:folders", "folder:outer", "folder:in",
        "chat:outer/f",
        "header:recent", "chat:r", "archived",
      ])
    // The tree's guide lines, as the Flutter sidebar draws them: a
    // subfolder and a chat under Outer branch off its spine, which runs on
    // past the subfolder to the chat after it and stops at the last row.
    XCTAssertEqual(
      model.row("folder:in"),
      .folder(
        FolderSummary(id: "in", name: "Inner", parentId: "outer"), depth: 1, open: false,
        selected: false, guides: TreeGuides(ancestorsContinue: [false], continues: true)))
    XCTAssertEqual(line(model, "outer/f")?.depth, 1)
    XCTAssertEqual(
      line(model, "outer/f")?.guides, TreeGuides(ancestorsContinue: [false], continues: false))
    XCTAssertNil(line(model, "r")?.guides, "no guides outside the tree")

    model.toggleFolder("in")
    XCTAssertEqual(
      ids(model),
      [
        "header:pinned", "chat:p", "header:folders", "folder:outer", "folder:in",
        "chat:in/g", "chat:outer/f", "header:recent", "chat:r", "archived",
      ])
    // Inner's own chat keeps Outer's spine running beside it.
    XCTAssertEqual(
      line(model, "in/g")?.guides, TreeGuides(ancestorsContinue: [false, true], continues: false))
    model.toggleFolder("outer")
    XCTAssertEqual(
      ids(model),
      ["header:pinned", "chat:p", "header:folders", "folder:outer", "header:recent", "chat:r", "archived"])
  }

  func testAClosedSectionShowsItsHeaderAloneAndTheChoiceIsKept() async {
    host.answer(Methods.SettingsGetApp.self, AppPreferences(drawerShowRecent: false))
    let model = await opened(list([chat("p", pinned: true), chat("r")]))
    XCTAssertEqual(ids(model), ["header:pinned", "chat:p", "header:recent"])
    XCTAssertEqual(model.row("header:recent"), .header(.recent, open: false))

    model.toggleSection(.recent)
    model.toggleSection(.pinned)
    await settle()

    XCTAssertEqual(ids(model), ["header:pinned", "header:recent", "chat:r"])
    XCTAssertEqual(
      host.params(Methods.SettingsSetApp.self),
      [AppPreferencesPatch(drawerShowRecent: true), AppPreferencesPatch(drawerShowPinned: false)])

    // Another window closed Recent: the app's preferences say so.
    host.answer(
      Methods.SettingsGetApp.self, AppPreferences(drawerShowPinned: false, drawerShowRecent: false))
    host.send(.settingsChanged, named: "settings.changed")
    await settle()
    XCTAssertEqual(ids(model), ["header:pinned", "header:recent"])

    // A read of the preferences that began before a tap here does not undo
    // the tap, and still opens the section it found open.
    host.answer(
      Methods.SettingsGetApp.self, AppPreferences(drawerShowPinned: false, drawerShowRecent: true))
    host.hold(Methods.SettingsGetApp.self)
    host.send(.settingsChanged, named: "settings.changed")
    await settle()
    model.toggleSection(.pinned)
    await settle()
    host.release(Methods.SettingsGetApp.self)
    await settle()
    XCTAssertEqual(ids(model), ["header:pinned", "chat:p", "header:recent", "chat:r"])
  }

  func testTheChatFlutterShowsIsSelectedAndNeverUnread() async {
    let model = await opened(
      list([chat("a", unread: true), chat("b", unread: true), chat("c", unread: true, answering: true)]),
      shown: DrawerShown(chatId: "a"))

    XCTAssertEqual(line(model, "a")?.selected, true)
    XCTAssertEqual(line(model, "a")?.unread, false, "the open chat")
    XCTAssertEqual(line(model, "b")?.unread, true)
    XCTAssertEqual(line(model, "c")?.unread, false, "an answering chat")

    model.shown = DrawerShown(chatId: "b")

    XCTAssertEqual(line(model, "a")?.selected, false)
    XCTAssertEqual(line(model, "a")?.unread, true)
    XCTAssertEqual(line(model, "b")?.selected, true)
    XCTAssertEqual(line(model, "b")?.unread, false)
    XCTAssertEqual(model.changedRows, ["chat:a", "chat:b"])
  }

  /// Hermes is the switcher's other history, as in the sliding sidebar,
  /// not a row.
  func testDestinationsComeFirstAndTheFolderPageShownIsSelected() async {
    let model = await opened(
      list([chat("r")], folders: [FolderSummary(id: "f", name: "Kites")]),
      shown: DrawerShown(folderId: "f", destination: "notes", destinations: ["hermes", "notes"]))

    XCTAssertEqual(
      ids(model),
      ["destination:notes", "header:folders", "folder:f", "header:recent", "chat:r"])
    XCTAssertEqual(model.row("destination:notes"), .destination("notes", selected: true))
    XCTAssertEqual(
      model.row("folder:f"),
      .folder(FolderSummary(id: "f", name: "Kites"), depth: 0, open: false, selected: true, guides: nil))

    model.shown = DrawerShown()
    XCTAssertEqual(ids(model), ["header:folders", "folder:f", "header:recent", "chat:r"])
  }

  func testNothingToListShowsTheEmptyRowUnderTheDestinations() async {
    let model = await opened(list([]), shown: DrawerShown(destinations: ["notes"]))
    XCTAssertEqual(model.sections.map(\.kind), [.destinations, .empty])
    XCTAssertEqual(ids(model), ["destination:notes", "empty"])

    // As the Flutter sidebar: archived chats are something to list.
    host.answer(Methods.ChatsList.self, list([], archived: 3))
    changed()
    await model.settled()
    XCTAssertEqual(ids(model), ["destination:notes", "archived"])
  }

  func testAFolderOpensAtOnceAndIsKeptOnTheServer() async {
    let closed = FolderSummary(id: "f", name: "Kites")
    let model = await opened(list([chat("a", folderId: "f")], folders: [closed]))
    var open = closed
    open.expanded = true
    host.hold(Methods.FoldersSetExpanded.self)
    host.answer(Methods.FoldersSetExpanded.self, list([chat("a", folderId: "f")], folders: [open]))

    model.toggleFolder("f")
    XCTAssertEqual(model.row("folder:f"), .folder(closed, depth: 0, open: true, selected: false, guides: nil))
    await settle()
    XCTAssertEqual(
      host.params(Methods.FoldersSetExpanded.self), [SetFolderExpanded(id: "f", expanded: true)])

    host.release(Methods.FoldersSetExpanded.self)
    await settle()
    XCTAssertEqual(model.row("folder:f"), .folder(open, depth: 0, open: true, selected: false, guides: nil))

    // The host lists it as asked, so another client closing it shows here.
    host.answer(Methods.ChatsList.self, list([chat("a", folderId: "f")], folders: [closed]))
    changed()
    await model.settled()
    XCTAssertEqual(ids(model), ["header:folders", "folder:f"])

    // Tapped open, closed and open again before any reply: the replies to
    // the first two taps do not close it under the third.
    host.hold(Methods.FoldersSetExpanded.self)
    host.answer(
      Methods.FoldersSetExpanded.self,
      list([chat("a", folderId: "f")], folders: [open]),
      list([chat("a", folderId: "f")], folders: [closed]),
      list([chat("a", folderId: "f")], folders: [open]))
    model.toggleFolder("f")
    model.toggleFolder("f")
    model.toggleFolder("f")
    await settle()
    host.release(Methods.FoldersSetExpanded.self)
    await settle()
    host.release(Methods.FoldersSetExpanded.self)
    await settle()
    XCTAssertEqual(model.row("folder:f"), .folder(closed, depth: 0, open: true, selected: false, guides: nil))
    host.release(Methods.FoldersSetExpanded.self)
    await settle()
    XCTAssertEqual(model.row("folder:f"), .folder(open, depth: 0, open: true, selected: false, guides: nil))
  }

  func testAnOpenFolderShowsItsChatsAsTheFolderAnswersThem() async {
    let kites = FolderSummary(id: "f", name: "Kites", expanded: true)
    let shared = FolderSummary(id: "s", name: "Tides", expanded: true, shared: true)
    host.hold(Methods.ChatsFolder.self)
    host.answer(
      Methods.ChatsFolder.self,
      FolderContents(
        folder: kites,
        chats: [
          // As the server has them, in its order, without marks: one the
          // list still has in no folder, one only the folder knows, and a
          // pinned one.
          chat("listed", folderId: "f", updated: 5), chat("deep", folderId: "f", updated: 9),
          chat("stale", folderId: "f", updated: 7), chat("pin", pinned: true, folderId: "f"),
        ]),
      FolderContents(
        folder: shared, chats: [chat("theirs", folderId: "s", readOnly: true, updated: 3)]))
    let model = await opened(
      list(
        [
          chat("listed", folderId: "f", answering: true, updated: 5), chat("stale", updated: 7),
          chat("pin", pinned: true, folderId: "f"),
        ],
        folders: [kites, shared]))

    // While they come: the list's own chats (a pinned one too), or a loading row without any.
    XCTAssertEqual(
      ids(model),
      [
        "header:pinned", "chat:pin", "header:folders", "folder:f", "chat:f/listed", "chat:f/pin",
        "folder:s", "loading:s", "header:recent", "chat:stale",
      ])
    XCTAssertEqual(host.params(Methods.ChatsFolder.self).map(\.folderId), ["f", "s"])

    host.release(Methods.ChatsFolder.self)
    host.release(Methods.ChatsFolder.self)
    await settle()

    // As the Flutter sidebar: the folder's own answer, whatever the list
    // files elsewhere, while the list's sections stay as they are.
    XCTAssertEqual(
      ids(model),
      [
        "header:pinned", "chat:pin", "header:folders", "folder:f", "chat:f/listed",
        "chat:f/deep", "chat:f/stale", "chat:f/pin", "folder:s", "chat:s/theirs",
        "header:recent", "chat:stale",
      ])
    XCTAssertEqual(line(model, "f/listed")?.chat.answering, true, "drawn as the list has it")
    XCTAssertEqual(line(model, "f/pin")?.showsPin, true)
    XCTAssertEqual(line(model, "pin")?.showsPin, false)
    XCTAssertEqual(line(model, "s/theirs")?.chat.readOnly, true)
    XCTAssertEqual(line(model, "f/deep")?.depth, 1)
  }

  func testAFolderAsksAgainWhenItOpensAgainOrItsListedChatsChange() async {
    let kites = FolderSummary(id: "f", name: "Kites", expanded: true)
    host.answer(Methods.ChatsFolder.self, FolderContents(folder: kites))
    let model = await opened(list([chat("a", folderId: "f")], folders: [kites]))
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 1)

    // A chat in it starts answering: nothing to ask the folder.
    host.answer(Methods.ChatsList.self, list([chat("a", folderId: "f", answering: true)], folders: [kites]))
    changed()
    await model.settled()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 1)

    // Chats moved into it, one of them pinned and one archived.
    host.answer(
      Methods.ChatsList.self,
      list(
        [
          chat("a", folderId: "f"), chat("b", folderId: "f"),
          chat("p", pinned: true, folderId: "f"), chat("z", archived: true, folderId: "f"),
        ],
        folders: [kites]))
    changed()
    await model.settled()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 2)

    // The pinned one, which the folder's answer holds too, is deleted; then
    // the archived one.
    host.answer(
      Methods.ChatsList.self,
      list(
        [
          chat("a", folderId: "f"), chat("b", folderId: "f"),
          chat("z", archived: true, folderId: "f"),
        ], folders: [kites]))
    changed()
    await model.settled()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 3, "a pinned chat left it")
    host.answer(
      Methods.ChatsList.self,
      list([chat("a", folderId: "f"), chat("b", folderId: "f")], folders: [kites]))
    changed()
    await model.settled()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 4, "an archived chat left it")

    model.toggleFolder("f")
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 4, "nothing for a closed folder")
    model.toggleFolder("f")
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 5, "asked afresh as it opens")
  }

  func testPullToRefreshAsksOpenFoldersAgainOnceItHasPulled() async {
    let kites = FolderSummary(id: "f", name: "Kites", expanded: true)
    // An older chat in the folder, past the listed page, was deleted
    // elsewhere: the list's own chats do not change.
    host.answer(
      Methods.ChatsFolder.self,
      FolderContents(folder: kites, chats: [chat("old", folderId: "f"), chat("gone", folderId: "f")]),
      FolderContents(folder: kites, chats: [chat("old", folderId: "f")]))
    let model = await opened(list([chat("a")], folders: [kites]))
    XCTAssertEqual(
      ids(model), ["header:folders", "folder:f", "chat:f/old", "chat:f/gone", "header:recent", "chat:a"])
    host.hold(Methods.ChatsRefresh.self)
    host.answer(Methods.ChatsRefresh.self, list([chat("a")], folders: [kites]))

    let refreshing = Task { await model.refresh() }
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 1, "not while the pull runs")
    host.release(Methods.ChatsRefresh.self)
    await refreshing.value
    await settle()

    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 2)
    XCTAssertEqual(ids(model), ["header:folders", "folder:f", "chat:f/old", "header:recent", "chat:a"])

    // A pull that fails still asks the folders again after it.
    host.fail(Methods.ChatsRefresh.self, .daemonUnavailable)
    await model.refresh()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 3)
  }

  func testPullToRefreshAsksAgainForAFolderWhoseFirstAnswerIsStillOut() async {
    let kites = FolderSummary(id: "f", name: "Kites", expanded: true)
    host.hold(Methods.ChatsFolder.self)
    host.answer(
      Methods.ChatsFolder.self,
      FolderContents(folder: kites, chats: [chat("gone", folderId: "f")]),
      FolderContents(folder: kites))
    let model = await opened(list([chat("a")], folders: [kites]))
    host.answer(Methods.ChatsRefresh.self, list([chat("a")], folders: [kites]))

    await model.refresh()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 2)
    // The answer read before the pull comes last of all, and is not shown.
    host.release(Methods.ChatsFolder.self, newest: true)
    await settle()
    host.release(Methods.ChatsFolder.self)
    await settle()

    XCTAssertEqual(ids(model), ["header:folders", "folder:f", "header:recent", "chat:a"])
  }

  func testAFolderOutOfSightIsAskedAgainWhenItShowsAgain() async {
    let outer = FolderSummary(id: "outer", name: "Outer", expanded: true)
    let inner = FolderSummary(id: "in", name: "Inner", parentId: "outer", expanded: true)
    host.answer(Methods.ChatsFolder.self, FolderContents(folder: inner))
    let model = await opened(list([chat("a")], folders: [outer, inner]))
    XCTAssertEqual(host.params(Methods.ChatsFolder.self).map(\.folderId), ["outer", "in"])

    // Its parent closes and opens: the child, still open, is asked afresh.
    model.toggleFolder("outer")
    model.toggleFolder("outer")
    await settle()
    XCTAssertEqual(
      host.params(Methods.ChatsFolder.self).map(\.folderId), ["outer", "in", "outer", "in"])

    // So it is when the Folders section closes and opens.
    model.toggleSection(.folders)
    model.toggleSection(.folders)
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 6)

    // And when another client closes the child and opens it again.
    var closedInner = inner
    closedInner.expanded = false
    for folders in [[outer, closedInner], [outer, inner]] {
      host.answer(Methods.ChatsList.self, list([chat("a")], folders: folders))
      changed()
      await model.settled()
      await settle()
    }
    XCTAssertEqual(host.params(Methods.ChatsFolder.self).last?.folderId, "in")
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 7)
  }

  func testAReplyToAnOlderAskNeverPutsAMovedChatBack() async {
    let kites = FolderSummary(id: "f", name: "Kites", expanded: true)
    host.hold(Methods.ChatsFolder.self)
    host.answer(
      Methods.ChatsFolder.self,
      FolderContents(folder: kites, chats: [chat("moved", folderId: "f")]),
      FolderContents(folder: kites))
    let model = await opened(list([chat("moved", folderId: "f")], folders: [kites]))

    // The chat moves out while the folder's first read is still out.
    host.answer(Methods.ChatsList.self, list([chat("moved")], folders: [kites]))
    changed()
    await model.settled()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 2, "asked again")
    // The newer ask is answered first, then the older one.
    host.release(Methods.ChatsFolder.self, newest: true)
    await settle()
    XCTAssertEqual(ids(model), ["header:folders", "folder:f", "header:recent", "chat:moved"])
    host.release(Methods.ChatsFolder.self)
    await settle()

    XCTAssertEqual(ids(model), ["header:folders", "folder:f", "header:recent", "chat:moved"])
  }

  func testAFailedReadIsNotAnAnswerAndIsAskedAgainInANewSession() async {
    let kites = FolderSummary(id: "f", name: "Kites", expanded: true)
    host.answers[Methods.ChatsFolder.name] = [
      .success(FolderContents(folder: kites, chats: [chat("a", folderId: "f")])),
      .failure(RpcError(code: .daemonUnavailable, debugMessage: "reconnecting")),
      .success(FolderContents(folder: kites, chats: [chat("b", folderId: "f")])),
    ]
    let model = await opened(list([chat("a", folderId: "f")], folders: [kites]))
    XCTAssertEqual(ids(model), ["header:folders", "folder:f", "chat:f/a"])

    // The list now files another chat there, and the read that follows fails:
    // the list's own chats show, not the old answer.
    host.answer(Methods.ChatsList.self, list([chat("b", folderId: "f")], folders: [kites]))
    changed()
    await model.settled()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 2)
    XCTAssertEqual(ids(model), ["header:folders", "folder:f", "chat:f/b"])

    // Not asked again on every list...
    changed()
    await model.settled()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 2)
    // ...but once a new session opens.
    host.emit(.connected(Self.handshake))
    await settle()
    await model.settled()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 3)
  }

  func testPickingAChatSpinsItsRowUntilFlutterAnswers() async {
    let model = await opened(list([chat("a")], folders: [FolderSummary(id: "f", name: "Kites")]))
    var asked: [DrawerHandOff] = []
    var answers: [CheckedContinuation<DrawerHandOffOutcome, Never>] = []
    // Tells the test once the stub holds the open's answer.
    let (holding, held) = AsyncStream<Void>.makeStream()
    model.handOff = { request in
      asked.append(request)
      guard case .openChat = request else { return .committed }
      return await withCheckedContinuation {
        answers.append($0)
        held.yield()
      }
    }

    // Tapped twice: the row spins until the second open is answered too.
    let opening = Task { await model.open(chat: "a") }
    var waiting = holding.makeAsyncIterator()
    _ = await waiting.next()
    let again = Task { await model.open(chat: "a") }
    _ = await waiting.next()
    XCTAssertEqual(line(model, "a")?.opening, true)
    answers[0].resume(returning: .cancelled)
    await opening.value
    XCTAssertEqual(line(model, "a")?.opening, true, "the second open is still out")
    answers[1].resume(returning: .cancelled)
    await again.value
    XCTAssertEqual(line(model, "a")?.opening, false)

    await model.openFolder("f")
    await model.openDestination("notes")
    await model.newChat()
    await model.openSettings()
    XCTAssertEqual(
      asked,
      [
        .openChat("a"), .openChat("a"), .openFolder("f"), .openDestination("notes"), .newChat,
        .openSettings,
      ])
  }

  func testTheSyncStateFollowsTheHost() async {
    host.answer(Methods.SyncGet.self, SyncState(running: true, progress: 0.25))
    let model = await opened(list([chat("a")]))
    XCTAssertEqual(model.sync, SyncState(running: true, progress: 0.25))

    host.send(.syncStatus(SyncState(everCompleted: true, online: false)), named: "sync.status")
    XCTAssertEqual(model.sync, SyncState(everCompleted: true, online: false))

    // A read of the state that began before an event does not put the older
    // state back.
    host.hold(Methods.SyncGet.self)
    host.emit(.connected(Self.handshake))
    await settle()
    host.send(.syncStatus(SyncState(everCompleted: true)), named: "sync.status")
    host.release(Methods.SyncGet.self)
    await settle()
    XCTAssertEqual(model.sync, SyncState(everCompleted: true))
  }

  func testWithHermesAloneTheChatsAreNeverAsked() async {
    let clock = FakeClock()
    host.answer(Methods.ChatsList.self, list([chat("a")]))
    host.answer(Methods.SyncGet.self, SyncState(running: true))
    let model = ChatListModel(
      client: host, shown: DrawerShown(destinations: ["hermes"], histories: ["hermes"]),
      wait: clock.wait)
    await settle()
    XCTAssertEqual(host.count(Methods.SettingsGetApp.self), 1, "the look and language still")

    changed()
    host.send(.syncStatus(SyncState(running: true)), named: "sync.status")
    host.emit(.connected(Self.handshake))
    model.search("kite")
    clock.advance()
    await model.refresh()
    await model.rowAppeared("chat:a")
    await settle()
    await model.settled()

    for method in [
      Methods.ChatsList.name, Methods.SyncGet.name, Methods.ChatsSearch.name,
      Methods.ChatsRefresh.name, Methods.ChatsLoadMore.name,
    ] {
      XCTAssertFalse(host.calls.contains { $0.method == method }, method)
    }
    XCTAssertNil(model.sync, "no sync bar")
    XCTAssertEqual(model.sections, [])
    XCTAssertNil(model.loadError)
  }

  func testTheChatsLoadWhenTheirHistoryComesAndAreDroppedWhenItGoes() async {
    let alone = DrawerShown(destinations: ["hermes"], histories: ["hermes"])
    let both = DrawerShown(destinations: ["hermes"], histories: ["chats", "hermes"])
    host.answer(Methods.ChatsList.self, list([chat("a")]))
    host.answer(Methods.SyncGet.self, SyncState(running: true))
    let model = ChatListModel(client: host, shown: alone)
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsList.self), 0)

    // An account signs in while the drawer is up.
    model.shown = both
    await settle()
    await model.settled()
    XCTAssertEqual(host.count(Methods.ChatsList.self), 1)
    XCTAssertEqual(ids(model), ["header:recent", "chat:a"])
    XCTAssertEqual(model.sync, SyncState(running: true))

    // It signs out with a list on its way, which fails late.
    host.hold(Methods.ChatsList.self)
    host.fail(Methods.ChatsList.self, .internal)
    changed()
    await settle()
    model.shown = alone
    XCTAssertEqual(model.sections, [], "no stale list")
    XCTAssertNil(model.sync)
    host.release(Methods.ChatsList.self)
    await model.settled()
    XCTAssertNil(model.loadError, "a read for chats that went says nothing")
    XCTAssertEqual(model.sections, [])

    // In again: listed afresh.
    host.answer(Methods.ChatsList.self, list([chat("b")]))
    model.shown = both
    await settle()
    await model.settled()
    XCTAssertEqual(ids(model), ["header:recent", "chat:b"])
  }

  func testAnActionAndAPullOfChatsThatWentSayNothingToWhatComesAfter() async {
    let alone = DrawerShown(destinations: ["hermes"], histories: ["hermes"])
    let both = DrawerShown(destinations: ["hermes"], histories: ["chats", "hermes"])
    let kites = FolderSummary(id: "f", name: "Kites", expanded: true)
    host.answer(Methods.ChatsFolder.self, FolderContents(folder: kites, chats: [chat("old", folderId: "f")]))
    let model = await opened(list([chat("a")], folders: [kites]), shown: both)
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 1)

    // A rename, a move into a new folder and a pull are out when the last
    // account signs out; the actions then fail.
    host.hold(Methods.ChatsRename.self)
    host.fail(Methods.ChatsRename.self, .internal)
    host.hold(Methods.FoldersCreate.self)
    host.answer(
      Methods.FoldersCreate.self,
      FolderCreated(
        folder: FolderSummary(id: "n", name: "Reels"),
        list: list([chat("a")], folders: [kites, FolderSummary(id: "n", name: "Reels")])))
    host.hold(Methods.ChatsRefresh.self)
    host.answer(Methods.ChatsRefresh.self, list([chat("a")], folders: [kites]))
    // An archive hides its chat while it is out.
    host.hold(Methods.ChatsSetArchived.self)
    host.fail(Methods.ChatsSetArchived.self, .internal)
    let archiving = Task { await model.setArchived("a", true) }
    let renaming = Task { await model.rename("a", to: "Reel knots") }
    let moving = Task { await model.moveToNewFolder("a", named: "Reels") }
    let pulling = Task { await model.refresh() }
    await settle()
    model.shown = alone
    host.release(Methods.ChatsRename.self)
    host.release(Methods.FoldersCreate.self)
    await renaming.value
    await moving.value
    XCTAssertNil(model.failure, "no failure of a gone account's action over the Hermes history")
    XCTAssertEqual(host.count(Methods.ChatsMove.self), 0, "nor the rest of it")

    // An account signs in again while the old pull is still out: its
    // folders are read without waiting for that pull.
    model.shown = both
    await settle()
    await model.settled()
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 2)
    XCTAssertEqual(
      ids(model), ["header:folders", "folder:f", "chat:f/old", "header:recent", "chat:a"],
      "the chat the old archive hid shows")

    // The old pull's and the old archive's answers change nothing of it.
    host.release(Methods.ChatsRefresh.self)
    host.release(Methods.ChatsSetArchived.self)
    await pulling.value
    await archiving.value
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 2)
    XCTAssertNil(model.failure)
    XCTAssertEqual(ids(model), ["header:folders", "folder:f", "chat:f/old", "header:recent", "chat:a"])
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
    XCTAssertEqual(ids(model), ["header:recent", "chat:a", "chat:b"])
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
    XCTAssertEqual(ids(model), ["header:recent", "chat:new"])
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
    XCTAssertEqual(ids(model), ["header:recent", "chat:z", "chat:a", "chat:b", "chat:c"])

    host.release(Methods.ChatsLoadMore.self)
    await paging.value

    XCTAssertEqual(ids(model), ["header:recent", "chat:z", "chat:a", "chat:b", "chat:c"])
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
    XCTAssertEqual(ids(model), ["header:recent", "chat:a", "chat:b", "chat:c"])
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
    XCTAssertEqual(ids(model), ["header:folders", "folder:f", "header:recent", "chat:d"])

    // An open folder's chats arriving while a hidden page is out change
    // rows the page did not: the next page is still asked for.
    host = FakeHost()
    let folders = closed + [FolderSummary(id: "g", name: "Reels", expanded: true)]
    host.hold(Methods.ChatsFolder.self)
    host.answer(
      Methods.ChatsFolder.self,
      FolderContents(folder: folders[1], chats: [chat("x", folderId: "g")]))
    let other = await opened(list([chat("a", folderId: "f")], hasMore: true, folders: folders))
    XCTAssertEqual(ids(other), ["header:folders", "folder:f", "folder:g", "loading:g"])
    host.hold(Methods.ChatsLoadMore.self)
    host.answer(
      Methods.ChatsLoadMore.self,
      list([chat("a", folderId: "f"), chat("b", folderId: "f")], hasMore: true, folders: folders),
      list([chat("a", folderId: "f"), chat("b", folderId: "f"), chat("d")], folders: folders))
    let paging = Task { await other.rowAppeared("folder:f") }
    await settle()
    host.release(Methods.ChatsFolder.self)
    await settle()
    host.release(Methods.ChatsLoadMore.self)
    await paging.value

    XCTAssertEqual(host.count(Methods.ChatsLoadMore.self), 2)
    XCTAssertEqual(
      ids(other), ["header:folders", "folder:f", "folder:g", "chat:g/x", "header:recent", "chat:d"])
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
    XCTAssertEqual(ids(model), ["header:recent", "chat:a", "chat:b", "chat:c"])
    XCTAssertEqual(model.changedRows, ["chat:b"], "only the row that changed is redrawn")
    XCTAssertEqual(model.sections[0].rows[1], before[0].rows[1])
    XCTAssertEqual(model.sections[0].rows[3], before[0].rows[3])
  }
}

final class ChatRowActionsTests: XCTestCase {
  func testTheMenuIsTheCoresAbilitiesInTheSidebarsOrder() {
    let all = ChatMenuAbilities(
      share: true, duplicate: true, move: true, markUnread: true, generateTitle: true)
    XCTAssertEqual(
      chatRowActions(chat("a", menu: all)),
      [.pin, .archive, .share, .rename, .generateTitle, .markUnread, .duplicate, .move, .delete])
    // A chat the backend offers no extras for, as an on-device one.
    XCTAssertEqual(chatRowActions(chat("d")), [.pin, .archive, .rename, .delete])
    XCTAssertEqual(
      chatRowActions(chat("p", pinned: true, archived: true)), [.unpin, .unarchive, .rename, .delete])
    // Mark as Unread: not on an unread chat, the one Flutter shows, or a hit.
    XCTAssertFalse(chatRowActions(chat("u", unread: true, menu: all)).contains(.markUnread))
    XCTAssertFalse(chatRowActions(chat("a", menu: all), shown: true).contains(.markUnread))
    XCTAssertFalse(chatRowActions(chat("a", menu: all), searching: true).contains(.markUnread))
    // Another user's chat in a shared folder: no menu at all.
    XCTAssertEqual(chatRowActions(chat("t", readOnly: true, menu: all)), [])
  }

  func testSwipesAreOfferedOnlyWhereTheMenuOffersThem() {
    XCTAssertEqual(
      chatRowSwipes(chatRowActions(chat("a"))), ChatRowSwipes(leading: .archive, trailing: .delete))
    XCTAssertEqual(
      chatRowSwipes(chatRowActions(chat("z", archived: true))),
      ChatRowSwipes(leading: .unarchive, trailing: .delete))
    XCTAssertEqual(
      chatRowSwipes(chatRowActions(chat("t", readOnly: true))),
      ChatRowSwipes(leading: nil, trailing: nil))
  }

  func testASnippetMarksItsMatchesAndIsLeftOutWhenItRepeatsTheTitle() {
    let snippet = SearchSnippet("the \u{2068}kite\u{2069} string", title: "Kites")
    XCTAssertEqual(snippet?.text, "the kite string")
    XCTAssertEqual(snippet?.matches, [NSRange(location: 4, length: 4)])
    XCTAssertNil(SearchSnippet("\u{2068}Kites\u{2069}", title: "Kites"))
    // Line breaks and runs of spaces become one space, the ends trimmed, so
    // the match is not pushed out of its two lines.
    let broken = SearchSnippet(
      "\n  orchard  quiver \u{2068}ledger\u{2069}\n\nEnd of the\t survey.\n", title: "Kites")
    XCTAssertEqual(broken?.text, "orchard quiver ledger End of the survey.")
    XCTAssertEqual(broken?.matches, [NSRange(location: 15, length: 6)])
    XCTAssertEqual(
      SearchSnippet("a\u{2068}  b  \u{2069}c", title: "Kites")?.matches,
      [NSRange(location: 1, length: 3)], "a match's own spaces collapse too")
    XCTAssertNil(SearchSnippet(nil, title: "Kites"))
  }
}

/// A clock a test moves: each wait holds until `advance`.
@MainActor
final class FakeClock {
  private var waiting: [CheckedContinuation<Void, Never>] = []
  private(set) var asked: [Duration] = []

  func wait(_ duration: Duration) async {
    asked.append(duration)
    await withCheckedContinuation { waiting.append($0) }
  }

  func advance() {
    let due = waiting
    waiting = []
    due.forEach { $0.resume() }
  }
}

private func hit(_ id: String, snippet: String? = nil, summary: ChatSummary? = nil) -> ChatSearchHit {
  ChatSearchHit(
    chatId: id, title: "Kite knots \(id)", snippet: snippet, updatedAtMs: 1, summary: summary)
}

extension ChatListModelTests {
  func testArchivingOrDeletingTakesTheRowOffAtOnceAndAFailurePutsItBack() async {
    let model = await opened(list([chat("a"), chat("b")]), shown: DrawerShown(chatId: "a"))
    host.hold(Methods.ChatsSetArchived.self)
    host.fail(Methods.ChatsSetArchived.self, .daemonUnavailable)

    let archiving = Task { await model.setArchived("a", true) }
    await settle()
    XCTAssertEqual(ids(model), ["header:recent", "chat:b"], "the open chat's row leaves at once")
    host.release(Methods.ChatsSetArchived.self)
    await archiving.value

    XCTAssertEqual(ids(model), ["header:recent", "chat:a", "chat:b"], "put back")
    XCTAssertEqual(model.failure, .archive)
    XCTAssertEqual(host.params(Methods.ChatsSetArchived.self), [SetChatFlag(id: "a", value: true)])

    model.failure = nil
    host.answer(Methods.ChatsDelete.self, list([chat("a")]))
    await model.delete("b")
    XCTAssertEqual(ids(model), ["header:recent", "chat:a"])
    XCTAssertEqual(host.params(Methods.ChatsDelete.self), [ChatRef(id: "b")])
    XCTAssertNil(model.failure)
  }

  func testAChatThatLeavesAnOpenFolderFromHereLeavesItWithoutAPull() async {
    let kites = FolderSummary(id: "f", name: "Kites", expanded: true)
    let tides = FolderSummary(id: "g", name: "Tides")
    // The folder holds chats the list has not paged in: what is done to
    // them here changes no listed chat.
    host.answer(
      Methods.ChatsFolder.self,
      FolderContents(
        folder: kites,
        chats: [chat("old", folderId: "f"), chat("older", folderId: "f"), chat("oldest", folderId: "f")]))
    let model = await opened(list([chat("a")], folders: [kites, tides]))
    XCTAssertEqual(
      ids(model),
      [
        "header:folders", "folder:f", "chat:f/old", "chat:f/older", "chat:f/oldest", "folder:g",
        "header:recent", "chat:a",
      ])
    let unchanged = list([chat("a")], folders: [kites, tides])
    host.answer(Methods.ChatsDelete.self, unchanged)
    host.answer(Methods.ChatsSetArchived.self, unchanged)
    host.answer(Methods.ChatsMove.self, unchanged)
    // This device's row may file an archived chat in its folder until the
    // next pull: the folder's later answers still hold it, archived.
    host.answer(
      Methods.ChatsFolder.self,
      FolderContents(folder: kites, chats: [chat("older", archived: true, folderId: "f")]))
    host.hold(Methods.ChatsFolder.self)

    await model.delete("old")
    await settle()
    XCTAssertEqual(
      ids(model),
      ["header:folders", "folder:f", "chat:f/older", "chat:f/oldest", "folder:g", "header:recent", "chat:a"])
    XCTAssertEqual(host.count(Methods.ChatsFolder.self), 2, "the folder is asked again")

    await model.setArchived("older", true)
    await model.move("oldest", to: "g")
    await settle()
    XCTAssertFalse(ids(model).contains("chat:f/older"))
    XCTAssertFalse(ids(model).contains("chat:f/oldest"))
    XCTAssertEqual(host.params(Methods.ChatsFolder.self).last?.folderId, "f")

    while host.holding(Methods.ChatsFolder.self) {
      host.release(Methods.ChatsFolder.self)
      await settle()
    }
    XCTAssertEqual(ids(model), ["header:folders", "folder:f", "folder:g", "header:recent", "chat:a"])

    // Unarchived again (from the Archived list): the list now holds it,
    // unarchived, and its word counts over the folder's older answer.
    host.answer(
      Methods.ChatsList.self, list([chat("a"), chat("older", folderId: "f")], folders: [kites, tides]))
    changed()
    await model.settled()
    await settle()
    XCTAssertEqual(
      ids(model), ["header:folders", "folder:f", "chat:f/older", "folder:g", "header:recent", "chat:a"])
  }

  func testEachActionSendsItsCallAndShowsItsAnswer() async {
    let model = await opened(list([chat("a"), chat("b")]))
    host.answer(Methods.ChatsSetPinned.self, list([chat("a", pinned: true), chat("b")]))
    await model.setPinned("a", true)
    XCTAssertEqual(ids(model), ["header:pinned", "chat:a", "header:recent", "chat:b"])
    XCTAssertEqual(host.params(Methods.ChatsSetPinned.self), [SetChatFlag(id: "a", value: true)])

    host.answer(Methods.ChatsRename.self, list([chat("a", pinned: true), chat("b")]))
    await model.rename("b", to: "  Reef walk  ")
    await model.rename("b", to: "   ")
    XCTAssertEqual(host.params(Methods.ChatsRename.self), [RenameChat(id: "b", title: "Reef walk")])

    host.answer(Methods.ChatsMarkUnread.self, list([chat("a", pinned: true), chat("b", unread: true)]))
    await model.markUnread("b")
    XCTAssertEqual(host.params(Methods.ChatsMarkUnread.self), [MarkUnread(chatId: "b", unread: true)])
    XCTAssertEqual(line(model, "b")?.unread, true)

    let reef = FolderSummary(id: "reef", name: "Reef")
    host.answer(
      Methods.FoldersCreate.self,
      FolderCreated(folder: reef, list: list([chat("a", pinned: true), chat("b")], folders: [reef])))
    host.answer(
      Methods.ChatsMove.self, list([chat("a", pinned: true), chat("b", folderId: "reef")], folders: [reef]))
    await model.moveToNewFolder("b", named: " Reef ")
    XCTAssertEqual(host.params(Methods.FoldersCreate.self), [CreateFolder(name: "Reef")])
    XCTAssertEqual(host.params(Methods.ChatsMove.self), [MoveChat(chatId: "b", folderId: "reef")])
    XCTAssertEqual(model.folders, [reef])
    XCTAssertEqual(ids(model), ["header:pinned", "chat:a", "header:folders", "folder:reef"])

    host.answer(Methods.ChatsGenerateTitle.self, GeneratedTitle(outcome: .none))
    await model.generateTitle("a")
    XCTAssertEqual(model.failure, .generateTitleNone)
  }

  func testDuplicateOpensTheCopyAndShareHandsTheChatToFlutter() async {
    let model = await opened(list([chat("a")]))
    var asked: [DrawerHandOff] = []
    model.handOff = { request in
      asked.append(request)
      return .committed
    }
    host.answer(Methods.ChatsClone.self, ChatForked(chatId: "copy"))
    await model.duplicate("a")
    await model.share("a")
    XCTAssertEqual(asked, [.openChat("copy"), .shareChat("a")])

    host.fail(Methods.ChatsClone.self, .daemonUnavailable)
    await model.duplicate("a")
    XCTAssertEqual(model.failure, .duplicate)
    XCTAssertEqual(asked.count, 2)
  }

  func testTheArchivedRowShowsTheCountAtTheEnd() async {
    let model = await opened(list([chat("a"), chat("z", archived: true)], archived: 12))
    XCTAssertEqual(ids(model), ["header:recent", "chat:a", "archived"])
    XCTAssertEqual(model.row("archived"), .archived(count: 12))

    host.answer(Methods.ChatsList.self, list([chat("a")]))
    changed()
    await model.settled()
    XCTAssertEqual(ids(model), ["header:recent", "chat:a"], "none archived")
  }

  func testSearchWaitsForTypingToPauseAndShowsTheHitsFlat() async {
    let clock = FakeClock()
    host.answer(Methods.ChatsList.self, list([chat("a", unread: true), chat("b")], archived: 3))
    let model = ChatListModel(client: host, wait: clock.wait)
    await settle()
    host.answer(
      Methods.ChatsSearch.self,
      ChatSearchResults(hits: [
        hit("a", snippet: "a \u{2068}kite\u{2069} knot", summary: chat("a")), hit("far"),
      ]))

    model.search("ki")
    model.search("kit")
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsSearch.self), 0, "not while typing")
    XCTAssertEqual(model.searchState, .searching)
    XCTAssertEqual(ids(model), ["search:status"])
    XCTAssertEqual(clock.asked, [.milliseconds(250), .milliseconds(250)])

    clock.advance()
    await settle()
    XCTAssertEqual(host.params(Methods.ChatsSearch.self).map(\.query), ["kit"])
    XCTAssertEqual(model.searchState, .results)
    XCTAssertEqual(ids(model), ["hit:a", "hit:far"])
    guard case .chat(let listed)? = model.row("hit:a"), case .chat(let far)? = model.row("hit:far")
    else { return XCTFail("no hits") }
    XCTAssertEqual(listed.chat.unread, true, "drawn as the list has it")
    XCTAssertEqual(listed.snippet?.text, "a kite knot")
    XCTAssertEqual(listed.actions, chatRowActions(chat("a", unread: true), searching: true))
    XCTAssertEqual(far.actions, [], "the list has no rules for a chat it does not hold")

    // The chats changed (a pull brought more in): the search showing is
    // asked again once the changes pause, not on each one.
    host.answer(
      Methods.ChatsSearch.self,
      ChatSearchResults(hits: [hit("a", summary: chat("a")), hit("far"), hit("new")]))
    changed()
    changed()
    await model.settled()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsSearch.self), 1, "not on each change")
    clock.advance()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsSearch.self), 2)
    XCTAssertEqual(ids(model), ["hit:a", "hit:far", "hit:new"])

    var asked: [DrawerHandOff] = []
    model.handOff = { request in
      asked.append(request)
      return .committed
    }
    await model.open(chat: "far")
    XCTAssertEqual(asked, [.openChat("far")])

    // A hit deleted here stays off the hits when a change overtakes the
    // search asked after it.
    let same = list([chat("a", unread: true), chat("b")], archived: 3)
    host.answer(Methods.ChatsDelete.self, same)
    host.answer(
      Methods.ChatsSearch.self, ChatSearchResults(hits: [hit("a", summary: chat("a")), hit("far")]))
    host.hold(Methods.ChatsSearch.self)
    let deleting = Task { await model.delete("new") }
    await settle()
    changed()
    await settle()
    host.release(Methods.ChatsSearch.self)
    await deleting.value
    XCTAssertEqual(ids(model), ["hit:a", "hit:far"])
    clock.advance()
    await settle()

    // An archived hit still matches the search (the core's search holds
    // archived chats): it stays on the hits.
    host.answer(Methods.ChatsSetArchived.self, same)
    await model.setArchived("a", true)
    await settle()
    XCTAssertEqual(ids(model), ["hit:a", "hit:far"])

    model.search("  ")
    await settle()
    XCTAssertEqual(model.searchState, .idle)
    XCTAssertEqual(ids(model), ["header:recent", "chat:a", "chat:b", "archived"])
  }

  func testANewerSearchOvertakesAnOlderAnswerAndItsStatesAreSaid() async {
    let clock = FakeClock()
    host.answer(Methods.ChatsList.self, list([chat("a"), chat("b")]))
    let model = ChatListModel(client: host, wait: clock.wait)
    await settle()

    host.hold(Methods.ChatsSearch.self)
    host.answer(
      Methods.ChatsSearch.self, ChatSearchResults(hits: [hit("old")]),
      ChatSearchResults(hits: [hit("new")]))
    model.search("reef")
    await settle()
    clock.advance()
    await settle()
    model.search("reefs")
    await settle()
    clock.advance()
    await settle()
    host.release(Methods.ChatsSearch.self, newest: true)
    await settle()
    XCTAssertEqual(ids(model), ["hit:new"])
    host.release(Methods.ChatsSearch.self)
    await settle()
    XCTAssertEqual(ids(model), ["hit:new"], "the older answer came late")

    host.answer(Methods.ChatsSearch.self, ChatSearchResults())
    model.search("zzz")
    await settle()
    clock.advance()
    await settle()
    XCTAssertEqual(model.searchState, .empty)
    XCTAssertEqual(model.row("search:status"), .searchStatus(.empty))

    host.fail(Methods.ChatsSearch.self, .daemonUnavailable)
    model.search("zz")
    await settle()
    clock.advance()
    await settle()
    XCTAssertEqual(model.searchState, .failed)
    XCTAssertEqual(model.row("search:status"), .searchStatus(.failed))

    // Pull to refresh asks again at once, and pulls nothing else.
    host.answer(Methods.ChatsSearch.self, ChatSearchResults(hits: [hit("b", summary: chat("b"))]))
    await model.refresh()
    XCTAssertEqual(ids(model), ["hit:b"])
    XCTAssertEqual(host.count(Methods.ChatsRefresh.self), 0)

    // A hit acted on leaves at once, and the search is asked again after.
    host.hold(Methods.ChatsDelete.self)
    host.answer(Methods.ChatsDelete.self, list([chat("a")]))
    host.answer(Methods.ChatsSearch.self, ChatSearchResults())
    let deleting = Task { await model.delete("b") }
    await settle()
    XCTAssertEqual(ids(model), ["search:status"])
    let searches = host.count(Methods.ChatsSearch.self)
    host.release(Methods.ChatsDelete.self)
    await deleting.value
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsSearch.self), searches + 1)
    XCTAssertEqual(model.searchState, .empty)
  }
}

final class FolderRowActionsTests: XCTestCase {
  private let outer = FolderSummary(id: "outer", name: "Outer")
  private let inner = FolderSummary(id: "inner", name: "Inner", parentId: "outer")
  private let deepest = FolderSummary(id: "deep", name: "Deepest", parentId: "inner")
  private let beside = FolderSummary(id: "beside", name: "Beside", parentId: "outer")
  private let tides = FolderSummary(id: "tides", name: "tides")
  private let reef = FolderSummary(id: "reef", name: "Reef", parentId: "tides")
  private let theirs = FolderSummary(
    id: "theirs", name: "Atlas", shared: true, ownerName: "Sam", canWrite: false)

  func testAFolderMenuFollowsOwnershipAndTheWriteGrant() {
    let all = [outer, inner, tides, theirs]
    XCTAssertEqual(folderRowActions(outer, in: all), [.newFolder, .rename, .move, .delete])
    // Nowhere to go: at the top level, with no other folder of its own.
    XCTAssertEqual(folderRowActions(outer, in: [outer, theirs]), [.newFolder, .rename, .delete])
    // An empty parent is the top level too.
    var rooted = outer
    rooted.parentId = ""
    XCTAssertEqual(folderRowActions(rooted, in: [rooted, theirs]), [.newFolder, .rename, .delete])
    // A subfolder can always go to the top level.
    XCTAssertEqual(folderRowActions(inner, in: [outer, inner]), [.newFolder, .rename, .move, .delete])
    // Another user's folder: a subfolder with a write grant, nothing without.
    var writable = theirs
    writable.canWrite = true
    XCTAssertEqual(folderRowActions(writable, in: all), [.newFolder])
    XCTAssertEqual(folderRowActions(theirs, in: all), [])
  }

  func testAFolderMovesNeverIntoItselfADescendantOrAnotherUsersFolder() {
    var writable = theirs
    writable.canWrite = true
    let all = [tides, outer, deepest, inner, beside, reef, writable]
    // Inner leaves out itself, Deepest under it, Outer (where it is now)
    // and the shared folder; Outer's other subfolder stays, under its path.
    // A–Z at each level, whatever the case.
    XCTAssertEqual(
      folderMoveTargets(inner, in: all),
      [
        ArchivedChatsModel.FolderTarget(id: "beside", path: ["Outer", "Beside"]),
        ArchivedChatsModel.FolderTarget(id: "tides", path: ["tides"]),
        ArchivedChatsModel.FolderTarget(id: "reef", path: ["tides", "Reef"]),
      ])
    XCTAssertEqual(folderMoveTargets(outer, in: all).map(\.id), ["tides", "reef"])
    // A cycle the server should never hold does not hang the walk.
    let looped = [
      FolderSummary(id: "p", name: "P", parentId: "q"), FolderSummary(id: "q", name: "Q", parentId: "p"),
      outer,
    ]
    XCTAssertEqual(folderMoveTargets(outer, in: looped), [])
  }
}

extension ChatListModelTests {
  func testTheFoldersHeaderOffersNewFolderWhileEmptyWhereFoldersAreAvailable() async {
    let model = await opened(list([chat("r")], foldersEnabled: true))
    // As the Flutter sidebar: the header stays with nothing to collapse.
    XCTAssertEqual(ids(model), ["header:folders", "header:recent", "chat:r"])
    XCTAssertEqual(model.row("header:folders"), .header(.folders, open: nil))
    model.toggleSection(.folders)
    XCTAssertEqual(model.row("header:folders"), .header(.folders, open: nil), "nothing to close")
    XCTAssertEqual(host.count(Methods.SettingsSetApp.self), 0)

    // An account without folders (LibreChat, on-device chats only) has none.
    host.answer(Methods.ChatsList.self, list([chat("r")], foldersEnabled: false))
    changed()
    await model.settled()
    XCTAssertEqual(ids(model), ["header:recent", "chat:r"])

    // Nothing at all to list: the empty row alone, as the Flutter sidebar.
    host.answer(Methods.ChatsList.self, list([], foldersEnabled: true))
    changed()
    await model.settled()
    XCTAssertEqual(ids(model), ["empty"])

    host.answer(Methods.ChatsList.self, list([chat("r")], folders: [FolderSummary(id: "f", name: "Kites")]))
    changed()
    await model.settled()
    XCTAssertEqual(model.row("header:folders"), .header(.folders, open: true))
  }

  func testNewFolderAndRenameSendTheirCallsAndShowTheirAnswers() async {
    let kites = FolderSummary(id: "k", name: "Kites")
    let zebra = FolderSummary(id: "z", name: "Zebra")
    let model = await opened(list([chat("r")], folders: [kites, zebra]))
    XCTAssertEqual(ids(model), ["header:folders", "folder:k", "folder:z", "header:recent", "chat:r"])

    // Renamed, it takes its place by its new name.
    var anchors = zebra
    anchors.name = "Anchors"
    host.answer(Methods.FoldersRename.self, list([chat("r")], folders: [kites, anchors]))
    await model.renameFolder("z", to: "  Anchors ")
    await model.renameFolder("z", to: "   ")
    XCTAssertEqual(host.params(Methods.FoldersRename.self), [RenameFolder(id: "z", name: "Anchors")])
    XCTAssertEqual(ids(model), ["header:folders", "folder:z", "folder:k", "header:recent", "chat:r"])

    // A subfolder opens its parent to show it, and keeps that on the server.
    let knots = FolderSummary(id: "n", name: "Knots", parentId: "k")
    host.answer(
      Methods.FoldersCreate.self,
      FolderCreated(folder: knots, list: list([chat("r")], folders: [kites, anchors, knots])))
    var open = kites
    open.expanded = true
    host.answer(Methods.FoldersSetExpanded.self, list([chat("r")], folders: [open, anchors, knots]))
    await model.createFolder(named: " Knots ", in: "k")
    await settle()
    XCTAssertEqual(host.params(Methods.FoldersCreate.self), [CreateFolder(name: "Knots", parentId: "k")])
    XCTAssertEqual(host.params(Methods.FoldersSetExpanded.self), [SetFolderExpanded(id: "k", expanded: true)])
    XCTAssertEqual(
      ids(model), ["header:folders", "folder:z", "folder:k", "folder:n", "header:recent", "chat:r"])

    // From the header, at the top level.
    let reef = FolderSummary(id: "f", name: "Reef")
    host.answer(
      Methods.FoldersCreate.self,
      FolderCreated(folder: reef, list: list([chat("r")], folders: [open, anchors, knots, reef])))
    await model.createFolder(named: "Reef", in: nil)
    await settle()
    XCTAssertEqual(host.params(Methods.FoldersCreate.self).last, CreateFolder(name: "Reef"))
    XCTAssertEqual(host.count(Methods.FoldersSetExpanded.self), 1)
    XCTAssertEqual(
      ids(model),
      ["header:folders", "folder:z", "folder:k", "folder:n", "folder:f", "header:recent", "chat:r"])
    XCTAssertNil(model.failure)
  }

  func testAMovedFolderShowsUnderItsNewParentAndKeepsItsOpenState() async {
    let kites = FolderSummary(id: "k", name: "Kites")
    var knots = FolderSummary(id: "n", name: "Knots", expanded: true)
    // Knots is asked first; Kites, once it opens, holds no chat.
    host.answer(
      Methods.ChatsFolder.self, FolderContents(folder: knots, chats: [chat("a", folderId: "n")]),
      FolderContents(folder: kites))
    let model = await opened(list([chat("a", folderId: "n"), chat("r")], folders: [kites, knots]))
    XCTAssertEqual(ids(model), ["header:folders", "folder:k", "folder:n", "chat:n/a", "header:recent", "chat:r"])

    knots.parentId = "k"
    var open = kites
    open.expanded = true
    host.answer(Methods.FoldersMove.self, list([chat("a", folderId: "n"), chat("r")], folders: [kites, knots]))
    host.answer(Methods.FoldersSetExpanded.self, list([chat("a", folderId: "n"), chat("r")], folders: [open, knots]))
    await model.moveFolder("n", to: "k")
    await settle()
    XCTAssertEqual(host.params(Methods.FoldersMove.self), [MoveFolder(id: "n", parentId: "k")])
    // Its new parent opens to show it, as in the Flutter sidebar; it stays
    // open, with its chats, and asks for them no more than it did.
    XCTAssertEqual(host.params(Methods.FoldersSetExpanded.self), [SetFolderExpanded(id: "k", expanded: true)])
    XCTAssertEqual(ids(model), ["header:folders", "folder:k", "folder:n", "chat:n/a", "header:recent", "chat:r"])
    XCTAssertEqual(
      model.row("folder:n"),
      .folder(
        knots, depth: 1, open: true, selected: false,
        guides: TreeGuides(ancestorsContinue: [false], continues: false)))
    XCTAssertEqual(host.params(Methods.ChatsFolder.self).map(\.folderId), ["n", "k"])

    // Back to the top level.
    knots.parentId = nil
    host.answer(Methods.FoldersMove.self, list([chat("a", folderId: "n"), chat("r")], folders: [open, knots]))
    await model.moveFolder("n", to: nil)
    await settle()
    XCTAssertEqual(host.params(Methods.FoldersMove.self).last, MoveFolder(id: "n", parentId: nil))
    XCTAssertEqual(host.count(Methods.FoldersSetExpanded.self), 1)
    XCTAssertEqual(ids(model), ["header:folders", "folder:k", "folder:n", "chat:n/a", "header:recent", "chat:r"])
    XCTAssertEqual(model.row("folder:n"), .folder(knots, depth: 0, open: true, selected: false, guides: nil))

    // Into a folder under a closed one: the way down to it opens, so it
    // never drops out of view and its chats are not asked for again.
    var outer = FolderSummary(id: "o", name: "Outer")
    var inner = FolderSummary(id: "i", name: "Inner", parentId: "o")
    let chats = [chat("a", folderId: "n"), chat("r")]
    host.answer(Methods.ChatsList.self, list(chats, folders: [open, knots, outer, inner]))
    changed()
    await model.settled()
    await settle()
    knots.parentId = "i"
    host.answer(Methods.FoldersMove.self, list(chats, folders: [open, knots, outer, inner]))
    outer.expanded = true
    inner.expanded = true
    host.answer(Methods.FoldersSetExpanded.self, list(chats, folders: [open, knots, outer, inner]))
    host.answer(Methods.ChatsFolder.self, FolderContents(folder: inner))
    await model.moveFolder("n", to: "i")
    await settle()
    XCTAssertEqual(
      Set(host.params(Methods.FoldersSetExpanded.self).suffix(2).map(\.id)), ["i", "o"])
    XCTAssertEqual(
      ids(model),
      ["header:folders", "folder:k", "folder:o", "folder:i", "folder:n", "chat:n/a", "header:recent", "chat:r"])
    XCTAssertEqual(host.params(Methods.ChatsFolder.self).filter { $0.folderId == "n" }.count, 1)
  }

  func testDeletingAFolderTakesItsRowsOffAtOnceAndAFailurePutsThemBack() async {
    let kites = FolderSummary(id: "k", name: "Kites", expanded: true)
    let knots = FolderSummary(id: "n", name: "Knots", parentId: "k", expanded: true)
    let tides = FolderSummary(id: "t", name: "Tides")
    let chats = [chat("a", folderId: "k"), chat("b", folderId: "n"), chat("r")]
    // Knots' own answer holds a chat the list never paged in.
    host.answer(
      Methods.ChatsFolder.self, FolderContents(folder: kites, chats: [chat("a", folderId: "k")]),
      FolderContents(folder: knots, chats: [chat("b", folderId: "n"), chat("far", folderId: "n")]))
    let model = await opened(list(chats, folders: [kites, knots, tides]))
    let before = [
      "header:folders", "folder:k", "folder:n", "chat:n/b", "chat:n/far", "chat:k/a", "folder:t",
      "header:recent", "chat:r",
    ]
    XCTAssertEqual(ids(model), before)

    host.hold(Methods.FoldersDelete.self)
    host.fail(Methods.FoldersDelete.self, .daemonUnavailable)
    // With the host gone, the folders cannot be read again either.
    host.fail(Methods.ChatsFolder.self, .daemonUnavailable)
    let failing = Task { await model.deleteFolder("k") }
    await settle()
    XCTAssertEqual(ids(model), ["header:folders", "folder:t", "header:recent", "chat:r"], "gone at once")
    XCTAssertEqual(
      model.row("folder:t"), .folder(tides, depth: 0, open: false, selected: false, guides: nil))
    host.release(Methods.FoldersDelete.self)
    await failing.value
    XCTAssertEqual(ids(model), before, "put back")
    XCTAssertEqual(model.failure, .deleteFolder)
    XCTAssertEqual(host.params(Methods.FoldersDelete.self), [FolderRef(folderId: "k")])

    // A list shown while a refused delete was out leaves the reads kept for
    // it as they were, unless it changed a folder's listed chats: that
    // folder is asked again.
    host.answer(
      Methods.ChatsFolder.self, FolderContents(folder: kites, chats: [chat("a", folderId: "k")]))
    func asks(_ folder: String) -> Int {
      host.params(Methods.ChatsFolder.self).filter { $0.folderId == folder }.count
    }
    for moved in [false, true] {
      host.hold(Methods.FoldersDelete.self)
      let (kitesAsked, knotsAsked) = (asks("k"), asks("n"))
      let overtaken = Task { await model.deleteFolder("k") }
      await settle()
      // Unrelated, or with the chat in Kites moved out of it meanwhile.
      host.answer(
        Methods.ChatsList.self,
        list(
          [chat("a", folderId: moved ? nil : "k"), chat("b", folderId: "n"), chat("r")],
          folders: [kites, knots, tides]))
      changed()
      await model.settled()
      await settle()
      host.release(Methods.FoldersDelete.self)
      await overtaken.value
      await settle()
      XCTAssertEqual(asks("k"), kitesAsked + (moved ? 1 : 0))
      XCTAssertEqual(asks("n"), knotsAsked, "Knots' chats did not change")
    }
    // A pull that finished meanwhile makes every answer stale, as it does
    // for the folders in view.
    host.answer(Methods.ChatsRefresh.self, list(chats, folders: [kites, knots, tides]))
    host.hold(Methods.FoldersDelete.self)
    let (kitesAsked, knotsAsked) = (asks("k"), asks("n"))
    let pulledOver = Task { await model.deleteFolder("k") }
    await settle()
    await model.refresh()
    await settle()
    host.release(Methods.FoldersDelete.self)
    await pulledOver.value
    await settle()
    XCTAssertEqual(asks("k"), kitesAsked + 1)
    XCTAssertEqual(asks("n"), knotsAsked + 1)
    // Also one whose last read had failed: the pull lets it be read again.
    host.fail(Methods.ChatsFolder.self, .daemonUnavailable)
    await model.refresh()
    await settle()
    host.answer(
      Methods.ChatsFolder.self, FolderContents(folder: kites, chats: [chat("a", folderId: "k")]))
    host.hold(Methods.FoldersDelete.self)
    let failedAsked = asks("k")
    let afterFailure = Task { await model.deleteFolder("k") }
    await settle()
    await model.refresh()
    await settle()
    host.release(Methods.FoldersDelete.self)
    await afterFailure.value
    await settle()
    XCTAssertEqual(asks("k"), failedAsked + 1)
    host.answer(Methods.ChatsList.self, list(chats, folders: [kites, knots, tides]))
    changed()
    await model.settled()
    await settle()

    // Deleted: its chats go where the server puts them, out of any folder.
    model.failure = nil
    host.answer(
      Methods.FoldersDelete.self,
      list([chat("a"), chat("b"), chat("r")], folders: [tides]))
    await model.deleteFolder("k")
    XCTAssertEqual(ids(model), ["header:folders", "folder:t", "header:recent", "chat:a", "chat:b", "chat:r"])
    XCTAssertNil(model.failure)
  }

  func testAFailedFolderActionChangesNothingAndSaysSo() async {
    let kites = FolderSummary(id: "k", name: "Kites")
    let tides = FolderSummary(id: "t", name: "Tides")
    let model = await opened(list([chat("r")], folders: [kites, tides]))
    let before = ids(model)

    host.fail(Methods.FoldersRename.self, .daemonUnavailable)
    await model.renameFolder("k", to: "Knots")
    XCTAssertEqual(model.failure, .renameFolder)

    host.fail(Methods.FoldersMove.self, .notFound)
    await model.moveFolder("k", to: "t")
    XCTAssertEqual(model.failure, .moveFolder)
    XCTAssertEqual(host.count(Methods.FoldersSetExpanded.self), 0, "nothing opened for a failed move")

    host.fail(Methods.FoldersCreate.self, .unsupported)
    await model.createFolder(named: "Reef", in: "t")
    XCTAssertEqual(model.failure, .createFolder)
    XCTAssertEqual(host.count(Methods.FoldersSetExpanded.self), 0)
    XCTAssertEqual(ids(model), before)
  }
}
