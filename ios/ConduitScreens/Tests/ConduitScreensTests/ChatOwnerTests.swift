import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// What a chat action that awaits does once its chat or its account has
/// gone: the page's More menu and Share Chat, and the sidebar's New Folder
/// then Move.
@MainActor
final class ChatOwnerTests: XCTestCase {
  private let host = FakeHost()

  private func settle() async {
    for _ in 0..<50 { await Task.yield() }
  }

  private func accountChanged() {
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "b")), named: "accounts.changed")
  }

  private func made(_ list: ChatList) -> FolderCreated {
    FolderCreated(folder: FolderSummary(id: "made", name: "Logbook"), list: list)
  }

  private let chats = ChatList(chats: [ChatSummary(id: "c1", title: "Kite knots", updatedAtMs: 1)])

  // MARK: New Folder, then Move

  func testThePagesNewFolderMovesNothingOnceAnotherChatShows() async {
    var shown: (chatId: String?, conversation: Int) = ("c1", 1)
    let actions = ChatPageActions(client: host) { shown }
    host.answer(Methods.FoldersCreate.self, made(chats))
    host.answer(Methods.ChatsMove.self, chats)
    host.hold(Methods.FoldersCreate.self)
    actions.bind("c1")
    let moving = Task { await actions.moveToNewFolder("c1", named: "Logbook") }
    _ = await host.untilHeld(Methods.FoldersCreate.self)
    shown = ("c2", 2)
    host.release(Methods.FoldersCreate.self)
    await moving.value
    XCTAssertEqual(host.count(Methods.ChatsMove.self), 0)
  }

  func testThePagesNewFolderMovesNothingOnceTheAccountChanges() async {
    let actions = ChatPageActions(client: host) { ("c1", 1) }
    host.answer(Methods.FoldersCreate.self, made(chats))
    host.answer(Methods.ChatsMove.self, chats)
    host.hold(Methods.FoldersCreate.self)
    actions.bind("c1")
    let moving = Task { await actions.moveToNewFolder("c1", named: "Logbook") }
    _ = await host.untilHeld(Methods.FoldersCreate.self)
    accountChanged()
    host.release(Methods.FoldersCreate.self)
    await moving.value
    XCTAssertEqual(host.count(Methods.ChatsMove.self), 0)
    XCTAssertTrue(actions.folders.isEmpty, "the other account's folders are not kept")
  }

  func testTheChatListsNewFolderMovesNothingOnceTheAccountChanges() async {
    host.answer(Methods.ChatsList.self, chats)
    let model = ChatListModel(client: host, shown: DrawerShown())
    await settle()
    host.answer(Methods.FoldersCreate.self, made(chats))
    host.answer(Methods.ChatsMove.self, chats)
    host.hold(Methods.FoldersCreate.self)
    let moving = Task { await model.moveToNewFolder("c1", named: "Logbook") }
    _ = await host.untilHeld(Methods.FoldersCreate.self)
    accountChanged()
    host.release(Methods.FoldersCreate.self)
    await moving.value
    XCTAssertEqual(host.count(Methods.ChatsMove.self), 0)
    XCTAssertNil(model.failure)
  }

  func testTheArchivedChatsNewFolderMovesNothingOnceTheAccountChanges() async {
    let archived = ChatList(
      chats: [ChatSummary(id: "c1", title: "Kite knots", updatedAtMs: 1, archived: true)],
      archivedCount: 1, archivedVisible: true)
    host.answer(Methods.ChatsSetArchivedVisible.self, archived)
    let model = ArchivedChatsModel(client: host)
    await settle()
    host.answer(Methods.FoldersCreate.self, made(archived))
    host.answer(Methods.ChatsMove.self, archived)
    host.hold(Methods.FoldersCreate.self)
    let moving = Task { await model.moveToNewFolder("c1", named: "Logbook") }
    _ = await host.untilHeld(Methods.FoldersCreate.self)
    accountChanged()
    host.release(Methods.FoldersCreate.self)
    await moving.value
    XCTAssertEqual(host.count(Methods.ChatsMove.self), 0)
    XCTAssertNil(model.failure)
  }

  // MARK: Move's folders

  private let withFolders = ChatList(folders: [FolderSummary(id: "f1", name: "Gliders")])

  func testThePagesFoldersAreNotKeptWhenTheNextAccountsListFails() async {
    let actions = ChatPageActions(client: host) { ("c1", 1) }
    host.answer(Methods.ChatsList.self, withFolders)
    await actions.readFolders()
    XCTAssertEqual(actions.folders.map(\.id), ["f1"])
    accountChanged()
    host.fail(Methods.ChatsList.self, .internal)
    await actions.readFolders()
    XCTAssertTrue(actions.folders.isEmpty, "Move offers no folder of the account before")
  }

  func testThePagesFoldersReadForAGoneAccountAreDropped() async {
    let actions = ChatPageActions(client: host) { ("c1", 1) }
    host.answer(Methods.ChatsList.self, withFolders)
    host.hold(Methods.ChatsList.self)
    let reading = Task { await actions.readFolders() }
    _ = await host.untilHeld(Methods.ChatsList.self)
    accountChanged()
    host.release(Methods.ChatsList.self)
    await reading.value
    XCTAssertTrue(actions.folders.isEmpty)
  }

  // MARK: Failures

  /// Renames chat c1, whose request fails once `meanwhile` has run.
  private func failedRename(meanwhile: (ChatPageActions) -> Void) async -> [ChatActionFailure] {
    var shown: (chatId: String?, conversation: Int) = ("c1", 1)
    let actions = ChatPageActions(client: host) { shown }
    var said: [ChatActionFailure] = []
    actions.onFailure = { said.append($0) }
    host.fail(Methods.ChatsRename.self, .internal)
    host.hold(Methods.ChatsRename.self)
    actions.bind("c1")
    let renaming = Task { await actions.rename("c1", to: "Box kites") }
    _ = await host.untilHeld(Methods.ChatsRename.self)
    meanwhile(actions)
    shown = ("c2", 2)
    host.release(Methods.ChatsRename.self)
    await renaming.value
    return said
  }

  func testAFailureIsSaidOnceAnotherChatOfTheAccountShows() async {
    let said = await failedRename { _ in }
    XCTAssertEqual(said, [.rename])
  }

  func testAFailureForAGoneAccountIsNotSaid() async {
    let said = await failedRename { _ in accountChanged() }
    XCTAssertEqual(said, [])
  }

  func testNoTitleWrittenForAGoneAccountIsNotSaid() async {
    let actions = ChatPageActions(client: host) { ("c1", 1) }
    var said: [ChatActionFailure] = []
    actions.onFailure = { said.append($0) }
    host.answer(Methods.ChatsGenerateTitle.self, GeneratedTitle(outcome: .none))
    host.hold(Methods.ChatsGenerateTitle.self)
    actions.bind("c1")
    let naming = Task { await actions.generateTitle("c1") }
    _ = await host.untilHeld(Methods.ChatsGenerateTitle.self)
    accountChanged()
    host.release(Methods.ChatsGenerateTitle.self)
    await naming.value
    XCTAssertEqual(said, [])
  }

  func testADuplicateFailedForAGoneAccountIsNotSaid() async {
    let actions = ChatPageActions(client: host) { ("c1", 1) }
    var said: [ChatActionFailure] = []
    actions.onFailure = { said.append($0) }
    host.fail(Methods.ChatsClone.self, .internal)
    host.hold(Methods.ChatsClone.self)
    actions.bind("c1")
    let copying = Task { await actions.duplicate("c1") }
    _ = await host.untilHeld(Methods.ChatsClone.self)
    accountChanged()
    host.release(Methods.ChatsClone.self)
    await copying.value
    XCTAssertEqual(said, [])
  }

  // MARK: Duplicate

  func testADuplicateOpensNothingOnceItsChatWasLeftAndOpenedAgain() async {
    var shown: (chatId: String?, conversation: Int) = ("c1", 1)
    let actions = ChatPageActions(client: host) { shown }
    var opened: [String] = []
    actions.onOpenChat = { opened.append($0) }
    host.answer(Methods.ChatsClone.self, ChatForked(chatId: "c9"))
    host.hold(Methods.ChatsClone.self)
    actions.bind("c1")
    let copying = Task { await actions.duplicate("c1") }
    _ = await host.untilHeld(Methods.ChatsClone.self)
    // Left and opened again, and More opened on it: a newer binding.
    shown = ("c1", 3)
    actions.bind("c1")
    host.release(Methods.ChatsClone.self)
    await copying.value
    XCTAssertEqual(opened, [])
  }

  // MARK: Share Chat

  private func share(_ chatId: String = "c1") -> ChatShare {
    ChatShare(
      chatId: chatId, shareId: "s1", url: "https://chat.example.org/s/s1", confirmed: true,
      canPublish: true, audienceOffered: true)
  }

  func testAShareSheetLeftOpenOverAnotherChatSendsNothing() async throws {
    var shown: (chatId: String?, conversation: Int) = ("c1", 1)
    let actions = ChatPageActions(client: host) { shown }
    host.answer(Methods.ChatsShare.self, share())
    host.answer(Methods.ChatsUnshare.self, ChatShare(chatId: "c1"))
    let owner = try XCTUnwrap(actions.owner(of: "c1"))
    shown = ("c2", 2)
    XCTAssertFalse(actions.stillOwns(owner), "nor is its link copied")
    let published = try await actions.publish(share(), owner)
    let deleted = try await actions.unshare(owner)
    let chosen = try await actions.setAudience(.open, owner)
    let read = try await actions.readShare(owner)
    XCTAssertNil(published)
    XCTAssertFalse(deleted)
    XCTAssertNil(chosen)
    XCTAssertNil(read)
    XCTAssertEqual(host.count(Methods.ChatsShare.self), 0)
    XCTAssertEqual(host.count(Methods.ChatsUnshare.self), 0)
  }

  func testALinkMadeAsAnotherChatOpensIsNotHandedOn() async throws {
    var shown: (chatId: String?, conversation: Int) = ("c1", 1)
    let actions = ChatPageActions(client: host) { shown }
    host.answer(Methods.ChatsShare.self, share())
    host.hold(Methods.ChatsShare.self)
    let owner = try XCTUnwrap(actions.owner(of: "c1"))
    let publishing = Task { try await actions.publish(share(), owner) }
    _ = await host.untilHeld(Methods.ChatsShare.self)
    shown = ("c2", 2)
    host.release(Methods.ChatsShare.self)
    let made = try await publishing.value
    XCTAssertNil(made, "not copied nor shared over the other chat")
  }

  func testAShareSheetKnowsTheAccountItOpenedFor() async throws {
    let actions = ChatPageActions(client: host) { ("c1", 1) }
    let owner = try XCTUnwrap(actions.owner(of: "c1"))
    XCTAssertTrue(actions.stillOwns(owner))
    accountChanged()
    XCTAssertFalse(actions.stillOwns(owner))
  }

  // MARK: A Hermes session's commands

  private let hermesChat = "local:hermes_s1"

  private func sessions(pinned: Bool = false, archived: Bool = false, unread: Bool? = nil)
    -> HermesSessions
  {
    let open = HermesSessionDto(
      id: "s1", chatId: hermesChat, title: "Tide pools", pinned: pinned, archived: archived,
      unread: unread)
    let other = HermesSessionDto(id: "s2", chatId: "local:hermes_s2", title: "Kelp")
    return archived
      ? HermesSessions(sessions: [other], archived: [open]) : HermesSessions(sessions: [open, other])
  }

  private func hermesActions(_ shown: @escaping () -> (chatId: String?, conversation: Int))
    -> ChatPageHermesActions
  {
    ChatPageHermesActions(client: host, page: ChatPageActions(client: host, current: shown))
  }

  // MARK: Refused for Always

  /// Each family of the page's More menu, refused because the chat's server
  /// is set to Always while Tailscale isn't connected, says so, as the
  /// lists' menus do.
  func testARefusedPageActionSaysWhyInEachFamily() async {
    let cases: [(String, (ChatPageActions) async -> Void)] = [
      ("pin", { await $0.setPinned("c1", true) }),
      ("archive", { await $0.setArchived("c1", true) }),
      ("delete", { await $0.delete("c1") }),
      ("rename", { await $0.rename("c1", to: "Box kites") }),
      ("generate title", { await $0.generateTitle("c1") }),
      ("move", { await $0.move("c1", to: "f1") }),
      ("new folder", { await $0.moveToNewFolder("c1", named: "Logbook") }),
      ("duplicate", { await $0.duplicate("c1") }),
    ]
    host.refuse(Methods.ChatsSetPinned.self)
    host.refuse(Methods.ChatsSetArchived.self)
    host.refuse(Methods.ChatsDelete.self)
    host.refuse(Methods.ChatsRename.self)
    host.refuse(Methods.ChatsGenerateTitle.self)
    host.refuse(Methods.ChatsMove.self)
    host.refuse(Methods.FoldersCreate.self)
    host.refuse(Methods.ChatsClone.self)
    for (name, act) in cases {
      let actions = ChatPageActions(client: host) { ("c1", 1) }
      var said: [ChatActionFailure] = []
      actions.onFailure = { said.append($0) }
      actions.bind("c1")
      await act(actions)
      XCTAssertEqual(said, [.refused(.notConnected)], name)
    }
  }

  func testARefusedHermesPageActionSaysWhyInEachFamily() async {
    let cases: [(String, (ChatPageHermesActions) async -> Void)] = [
      ("pin, archive or unread", { await $0.setPinned(ref("s1"), true) }),
      ("rename", { await $0.rename(ref("s1"), to: "Kelp beds") }),
      ("delete", { await $0.delete(ref("s1")) }),
    ]
    host.refuse(Methods.HermesSessionsUpdate.self, reason: "notInBuild")
    host.refuse(Methods.HermesRenameSession.self, reason: "notInBuild")
    host.refuse(Methods.HermesDeleteSession.self, reason: "notInBuild")
    for (name, act) in cases {
      let actions = hermesActions { (self.hermesChat, 1) }
      var said: [HermesActionFailure] = []
      actions.onFailure = { said.append($0) }
      actions.bind(hermesChat, session: ref("s1"))
      await act(actions)
      XCTAssertEqual(said, [.refused(.notInBuild)], name)
    }
  }

  func testTheOpenSessionIsReadFromEitherList() async {
    let actions = hermesActions { (self.hermesChat, 1) }
    host.answer(Methods.HermesSessions.self, sessions(pinned: true, unread: true))
    let listed = await actions.session("s1", of: hermesChat)
    XCTAssertEqual(listed?.pinned, true)
    XCTAssertEqual(listed?.unread, true)
    host.answer(Methods.HermesSessions.self, sessions(archived: true))
    let archived = await actions.session("s1", of: hermesChat)
    XCTAssertEqual(archived?.archived, true, "an archived session stays on its page")
    // Hidden, or the list failed: none.
    host.answer(Methods.HermesSessions.self, HermesSessions())
    let hidden = await actions.session("s1", of: hermesChat)
    XCTAssertNil(hidden)
    host.fail(Methods.HermesSessions.self, .serverError)
    let failed = await actions.session("s1", of: hermesChat)
    XCTAssertNil(failed)
  }

  func testTheOpenSessionReadAsAnotherChatOpensIsDropped() async {
    var shown: (chatId: String?, conversation: Int) = (hermesChat, 1)
    let actions = hermesActions { shown }
    host.answer(Methods.HermesSessions.self, sessions())
    host.hold(Methods.HermesSessions.self)
    let reading = Task { await actions.session("s1", of: self.hermesChat) }
    _ = await host.untilHeld(Methods.HermesSessions.self)
    shown = ("c2", 2)
    host.release(Methods.HermesSessions.self)
    let read = await reading.value
    XCTAssertNil(read)
  }

  func testEachSessionCommandSendsItsCall() async {
    let actions = hermesActions { (self.hermesChat, 1) }
    host.answer(Methods.HermesSessionsUpdate.self, sessions())
    host.answer(Methods.HermesRenameSession.self, sessions())
    host.answer(Methods.HermesDeleteSession.self, HermesSessions())
    actions.bind(hermesChat, session: ref("s1"))
    await actions.setPinned(ref("s1"), true)
    await actions.setPinned(ref("s1"), false)
    await actions.setArchived(ref("s1"), true)
    await actions.setArchived(ref("s1"), false)
    await actions.setUnread(ref("s1"), false)
    await actions.setUnread(ref("s1"), true)
    await actions.rename(ref("s1"), to: "  Rock pools ")
    await actions.rename(ref("s1"), to: "   ")
    await actions.delete(ref("s1"))
    XCTAssertEqual(
      host.params(Methods.HermesSessionsUpdate.self),
      [
        ref("s1").update(pinned: true), ref("s1").update(pinned: false),
        ref("s1").update(archived: true), ref("s1").update(archived: false),
        ref("s1").update(unread: false), ref("s1").update(unread: true),
      ])
    XCTAssertEqual(host.params(Methods.HermesRenameSession.self), [HermesRename(id: "s1", title: "Rock pools", connection: "run1:2")])
    XCTAssertEqual(host.params(Methods.HermesDeleteSession.self), [HermesSessionRef(id: "s1", connection: "run1:2")])
    XCTAssertEqual(host.count(Methods.ChatsSetPinned.self), 0, "never the Open WebUI chat's actions")
  }

  func testASessionCommandSendsNothingOnceAnotherChatShows() async {
    var shown: (chatId: String?, conversation: Int) = (hermesChat, 1)
    let actions = hermesActions { shown }
    host.answer(Methods.HermesSessionsUpdate.self, sessions())
    host.answer(Methods.HermesDeleteSession.self, HermesSessions())
    actions.bind(hermesChat, session: ref("s1"))
    // Left and opened again: the menu built before acts on nothing.
    shown = (hermesChat, 2)
    await actions.setArchived(ref("s1"), true)
    await actions.delete(ref("s1"))
    // Another session than the menu's: nothing either.
    shown = (hermesChat, 1)
    await actions.setPinned(ref("s2"), true)
    XCTAssertEqual(host.count(Methods.HermesSessionsUpdate.self), 0)
    XCTAssertEqual(host.count(Methods.HermesDeleteSession.self), 0)
  }

  func testASecondPressWhileACommandIsOutSendsNothing() async {
    let actions = hermesActions { (self.hermesChat, 1) }
    host.answer(Methods.HermesSessionsUpdate.self, sessions())
    host.hold(Methods.HermesSessionsUpdate.self)
    actions.bind(hermesChat, session: ref("s1"))
    let pinning = Task { await actions.setPinned(ref("s1"), true) }
    _ = await host.untilHeld(Methods.HermesSessionsUpdate.self)
    // A second call that went would be answered at once, not held.
    host.unhold(Methods.HermesSessionsUpdate.self)
    await actions.setPinned(ref("s1"), true)
    await actions.setArchived(ref("s1"), true)
    host.release(Methods.HermesSessionsUpdate.self)
    await pinning.value
    XCTAssertEqual(host.count(Methods.HermesSessionsUpdate.self), 1)
    // Answered: the next press goes.
    await actions.setArchived(ref("s1"), true)
    XCTAssertEqual(host.count(Methods.HermesSessionsUpdate.self), 2)
  }

  func testASessionCommandsFailureIsSaidUnlessItsAccountHasGone() async {
    var shown: (chatId: String?, conversation: Int) = (hermesChat, 1)
    let actions = hermesActions { shown }
    var said: [HermesActionFailure] = []
    actions.onFailure = { said.append($0) }
    host.fail(Methods.HermesRenameSession.self, .serverError)
    host.fail(Methods.HermesSessionsUpdate.self, .serverError)
    actions.bind(hermesChat, session: ref("s1"))
    await actions.rename(ref("s1"), to: "Rock pools")
    await actions.setUnread(ref("s1"), true)
    // Refused once another chat shows: still said, as the page's chat
    // actions say theirs.
    host.hold(Methods.HermesDeleteSession.self)
    host.fail(Methods.HermesDeleteSession.self, .serverError)
    let deleting = Task { await actions.delete(ref("s1")) }
    _ = await host.untilHeld(Methods.HermesDeleteSession.self)
    shown = ("c2", 2)
    host.release(Methods.HermesDeleteSession.self)
    await deleting.value
    // Refused after the account changed: not said.
    shown = (hermesChat, 3)
    actions.bind(hermesChat, session: ref("s1"))
    host.hold(Methods.HermesSessionsUpdate.self)
    let pinning = Task { await actions.setPinned(ref("s1"), true) }
    _ = await host.untilHeld(Methods.HermesSessionsUpdate.self)
    accountChanged()
    host.release(Methods.HermesSessionsUpdate.self)
    await pinning.value
    XCTAssertEqual(said, [.rename, .update, .delete])
  }

  /// The host refuses a menu made before another Hermes connection came into
  /// use. The page's account is the same, so it is said.
  func testACommandRefusedForItsConnectionIsSaid() async {
    let actions = hermesActions { (self.hermesChat, 1) }
    var said: [HermesActionFailure] = []
    actions.onFailure = { said.append($0) }
    host.fail(Methods.HermesDeleteSession.self, .sessionExpired, args: ["connection": "run1:2"])
    actions.bind(hermesChat, session: ref("s1"))
    await actions.delete(ref("s1"))
    XCTAssertEqual(said, [.delete])
  }

  /// Archive keeps the page on the session, whose next menu offers
  /// Unarchive and no pin; a delete answered leaves the menu built for it
  /// acting on nothing once the app has left the chat.
  func testArchiveStaysAndDeleteLeaves() async {
    var shown: (chatId: String?, conversation: Int) = (hermesChat, 1)
    let actions = hermesActions { shown }
    host.answer(Methods.HermesSessionsUpdate.self, sessions(archived: true))
    host.answer(Methods.HermesSessions.self, sessions(archived: true))
    host.answer(Methods.HermesDeleteSession.self, HermesSessions())
    actions.bind(hermesChat, session: ref("s1"))
    await actions.setArchived(ref("s1"), true)
    var facts = ChatMenuFacts(
      ChatDetail(
        summary: ChatSummary(id: hermesChat, title: "Tide pools", updatedAtMs: 0),
        abilities: ChatAbilities(), hermes: HermesChatDto(sessionId: "s1")))
    facts.session = await actions.session("s1", of: hermesChat)
    XCTAssertEqual(chatPageMoreItems(facts, chatSettings: .none), [.unarchive, .rename, .delete])
    actions.bind(hermesChat, session: ref("s1"))
    await actions.delete(ref("s1"))
    // The core leaves a deleted session's chat: the app shows a new one.
    shown = (nil, 2)
    await actions.rename(ref("s1"), to: "Rock pools")
    await actions.setArchived(ref("s1"), false)
    XCTAssertEqual(host.count(Methods.HermesRenameSession.self), 0)
    XCTAssertEqual(host.count(Methods.HermesSessionsUpdate.self), 1)
  }
}
