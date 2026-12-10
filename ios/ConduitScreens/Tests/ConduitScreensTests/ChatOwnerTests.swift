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
}
