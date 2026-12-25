import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// `accounts.changed` comes for more than another account in charge: what a
/// model keeps goes only for that, or when it can't be told.
@MainActor
final class AccountChangesTests: XCTestCase {
  private let host = FakeHost()

  private func settle() async {
    for _ in 0..<50 { await Task.yield() }
  }

  /// Account a, and b beside it.
  private func accounts(
    active: String? = "a", name: String = "Harbour", url: String = "https://chat.example.com",
    signedIn: Bool = true, email: String? = "ada@example.com", others: Bool = true
  ) -> AccountList {
    func account(_ id: String, _ name: String, _ email: String?, _ signedIn: Bool) -> AccountSummary {
      AccountSummary(
        id: id, serverId: id, connection: ServerSummary(id: id, name: name, url: url),
        user: AccountUser(email: email), isActive: id == active, hasSession: signedIn)
    }
    let a = account("a", name, email, signedIn)
    return AccountList(
      accounts: others ? [a, account("b", "Lighthouse", "bo@example.com", true)] : [a], activeAccountId: active)
  }

  private func libreChat(_ id: String) -> AccountList {
    AccountList(
      accounts: accounts(active: nil).accounts,
      libreChatAccounts: [
        LibreChatAccountSummary(id: id, baseUrl: "https://libre.example.com", title: "Pier", hasSession: true)
      ], primary: .libreChat, activeLibreChatAccountId: id)
  }

  /// The accounts are `list` now, and the host says so.
  private func changed(to list: AccountList) async {
    host.answer(Methods.AccountsList.self, list)
    host.send(.accountsChanged(AccountsChanged(activeAccountId: list.activeAccountId)), named: "accounts.changed")
    await settle()
  }

  func testARenameAnAddressOrAnotherAccountsSessionChangesNothing() async {
    host.answer(Methods.AccountsList.self, accounts())
    let changes = AccountChanges(host)
    await settle()
    for (what, list) in [
      ("renamed", accounts(name: "Harbour Office")),
      ("another address", accounts(url: "https://chat.internal.example.com")),
      ("the other account removed", accounts(others: false)),
      ("nothing seen", accounts()),
    ] {
      await changed(to: list)
      XCTAssertEqual(changes.count, 0, what)
    }
  }

  func testAnotherAccountInChargeOrNoneCounts() async {
    for (what, from, to) in [
      ("another account", accounts(), accounts(active: "b")),
      ("signed out", accounts(), accounts(signedIn: false)),
      ("somebody else on the same server", accounts(), accounts(email: "eve@example.com")),
      ("LibreChat takes the chats", accounts(), libreChat("l1")),
      ("another LibreChat account", libreChat("l1"), libreChat("l2")),
      ("Open WebUI takes the chats", libreChat("l1"), accounts()),
    ] {
      let host = FakeHost()
      host.answer(Methods.AccountsList.self, from)
      var heard = 0
      let changes = AccountChanges(host) { heard += 1 }
      await settle()
      host.answer(Methods.AccountsList.self, to)
      host.send(.accountsChanged(AccountsChanged(activeAccountId: to.activeAccountId)), named: "accounts.changed")
      await settle()
      XCTAssertEqual(changes.count, 1, what)
      XCTAssertEqual(heard, 1, what)
    }
  }

  /// Another active id is told by the event alone, before anything is read.
  func testAnotherActiveAccountCountsAtOnce() async {
    host.answer(Methods.AccountsList.self, accounts())
    let changes = AccountChanges(host)
    await settle()
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "b")), named: "accounts.changed")
    XCTAssertEqual(changes.count, 1)
  }

  func testInDoubtItCounts() async {
    host.fail(Methods.AccountsList.self, .internal)
    let changes = AccountChanges(host)
    await settle()
    await changed(to: accounts())
    XCTAssertEqual(changes.count, 1, "who was in charge is not known")
    host.fail(Methods.AccountsList.self, .internal)
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "a")), named: "accounts.changed")
    await settle()
    XCTAssertEqual(changes.count, 2, "who is in charge now is not known")
  }

  /// The list can already name the next account while the event of the one
  /// before it is being answered: what is read for that one meanwhile goes.
  func testAChangeSeenBeforeItsEventStillCounts() async {
    host.answer(Methods.AccountsList.self, accounts())
    let changes = AccountChanges(host)
    await settle()
    host.answer(Methods.AccountsList.self, accounts())
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "b")), named: "accounts.changed")
    await settle()
    XCTAssertEqual(changes.count, 1)
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "a")), named: "accounts.changed")
    XCTAssertEqual(changes.count, 2)
  }

  func testALostSessionChangesNothingUnlessTheAccountChangedMeanwhile() async {
    host.answer(Methods.AccountsList.self, accounts())
    let changes = AccountChanges(host)
    await settle()
    // The session ends while the list is being read.
    host.fail(Methods.AccountsList.self, .daemonUnavailable)
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "a")), named: "accounts.changed")
    host.emit(.disconnected(.closedByHost))
    await settle()
    host.answer(Methods.AccountsList.self, accounts())
    host.emit(.connected(ChatListModelTests.handshake))
    await settle()
    XCTAssertEqual(changes.count, 0)

    host.emit(.disconnected(.closedByHost))
    host.answer(Methods.AccountsList.self, accounts(active: "b"))
    host.emit(.connected(ChatListModelTests.handshake))
    await settle()
    XCTAssertEqual(changes.count, 1, "the host does not repeat the event")
  }

  /// The session ends before the list after a change is read, and the account
  /// changes again meanwhile: the new session's list is the one that counts.
  func testAChangeWhileTheOneBeforeItWasBeingReadCounts() async {
    host.answer(Methods.AccountsList.self, accounts())
    let changes = AccountChanges(host)
    await settle()
    host.fail(Methods.AccountsList.self, .daemonUnavailable)
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "b")), named: "accounts.changed")
    host.emit(.disconnected(.closedByHost))
    await settle()
    XCTAssertEqual(changes.count, 1)

    host.answer(Methods.AccountsList.self, accounts())
    host.emit(.connected(ChatListModelTests.handshake))
    await settle()
    XCTAssertEqual(changes.count, 2, "what was kept for b goes")
    let active = await changes.activeAccountId()
    XCTAssertEqual(active, "a")
    await changed(to: accounts(name: "Harbour Office"))
    XCTAssertEqual(changes.count, 2)
  }

  func testAllThatWatchAClientShareOneRead() async {
    host.answer(Methods.AccountsList.self, accounts())
    let all = (0..<5).map { _ in AccountChanges(host) }
    await settle()
    await changed(to: accounts(name: "Harbour Office"))
    XCTAssertEqual(host.count(Methods.AccountsList.self), 2)
    XCTAssertEqual(all.map(\.count), [0, 0, 0, 0, 0])
  }

  // MARK: What the page keeps

  func testARenameKeepsAnEditsWordsAndARemovedMessagesUndo() async {
    host.answer(Methods.AccountsList.self, accounts())
    let draft = QueuedDraftDto(id: "d1", text: "Also rivers", attachments: [])
    host.answer(Methods.QueueGet.self, QueueState(chatId: "c1", drafts: [draft]))
    host.answer(Methods.QueueRemove.self, QueueState(chatId: "c1", drafts: []))
    let edits = SentEdits(host)
    let clock = TestClock()
    let queue = ChatQueueModel(client: host, current: { ("c1", 1) }) { _ in await clock.sleep() }
    await queue.refresh()
    await settle()
    edits.sent("q1", original: "Low tide?", words: "High tide?")
    host.answer(Methods.QueueGet.self, QueueState(chatId: "c1", drafts: []))
    _ = await queue.remove(draft)
    XCTAssertEqual(queue.removed.count, 1)

    await changed(to: accounts(name: "Harbour Office"))
    XCTAssertEqual(edits.start("q1", text: "Low tide?"), "High tide?")
    XCTAssertEqual(queue.removed.count, 1)

    await changed(to: accounts(signedIn: false))
    XCTAssertEqual(edits.start("q1", text: "Low tide?"), "Low tide?")
    XCTAssertEqual(queue.removed.count, 0)
  }
}
