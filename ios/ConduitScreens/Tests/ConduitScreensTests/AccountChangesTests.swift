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
      accounts: others ? [a, account("b", "Lighthouse", "bo@example.com", true)] : [a], activeAccountId: active,
      inCharge: "\(active ?? "nobody") \(signedIn) \(email ?? "")")
  }

  private func libreChat(_ id: String, title: String = "Pier") -> AccountList {
    AccountList(
      accounts: accounts(active: nil).accounts,
      libreChatAccounts: [
        LibreChatAccountSummary(id: id, baseUrl: "https://libre.example.com", title: title, hasSession: true)
      ], primary: .libreChat, activeLibreChatAccountId: id, inCharge: id)
  }

  private func say(_ list: AccountList, to host: FakeHost) {
    host.send(
      .accountsChanged(AccountsChanged(activeAccountId: list.activeAccountId, inCharge: list.inCharge)),
      named: "accounts.changed")
  }

  /// The accounts are `list` now, and the host says so.
  private func changed(to list: AccountList) async {
    host.answer(Methods.AccountsList.self, list)
    say(list, to: host)
    await settle()
  }

  func testARenameAnAddressOrAnotherAccountsSessionChangesNothing() async {
    for (what, from, to) in [
      ("renamed", accounts(), accounts(name: "Harbour Office")),
      ("another address", accounts(), accounts(url: "https://chat.internal.example.com")),
      ("the other account removed", accounts(), accounts(others: false)),
      ("nothing seen", accounts(), accounts()),
      ("renamed under LibreChat", libreChat("l1"), libreChat("l1", title: "Pier Two")),
      ("no account in charge", accounts(active: nil), accounts(active: nil, name: "Harbour Office")),
    ] {
      let host = FakeHost()
      host.answer(Methods.AccountsList.self, from)
      let changes = AccountChanges(host)
      await settle()
      say(to, to: host)
      await settle()
      XCTAssertEqual(changes.count, 0, what)
      XCTAssertEqual(host.count(Methods.AccountsList.self), 1, "the event tells: \(what)")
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
      // By the event alone, before anything is read.
      say(to, to: host)
      XCTAssertEqual(changes.count, 1, what)
      XCTAssertEqual(heard, 1, what)
      XCTAssertTrue(changes.certain, what)
    }
  }

  func testInDoubtItCounts() async {
    host.fail(Methods.AccountsList.self, .internal)
    let changes = AccountChanges(host)
    await settle()
    say(accounts(), to: host)
    XCTAssertEqual(changes.count, 1, "who was in charge is not known")
    XCTAssertFalse(changes.certain)
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "a")), named: "accounts.changed")
    XCTAssertEqual(changes.count, 2, "the host doesn't say who is")
    say(accounts(), to: host)
    XCTAssertEqual(changes.count, 3)
    host.emit(.disconnected(.closedByHost))
    host.emit(.connected(ChatListModelTests.handshake))
    await settle()
    XCTAssertEqual(changes.count, 4, "who is in charge after a lost session can't be read")
    XCTAssertFalse(changes.certain)
  }

  /// Once it can be read again, the account from before is no other one: what
  /// was kept since the read that failed stays.
  func testTheSameAccountAfterAReadThatFailedIsNoOther() async {
    host.answer(Methods.AccountsList.self, accounts())
    let changes = AccountChanges(host)
    await settle()
    func reconnect() async {
      host.emit(.disconnected(.closedByHost))
      host.emit(.connected(ChatListModelTests.handshake))
      await settle()
    }
    host.fail(Methods.AccountsList.self, .internal)
    await reconnect()
    XCTAssertEqual(changes.count, 1)
    let unknown = await changes.activeAccountId()
    XCTAssertNil(unknown)
    XCTAssertEqual(changes.count, 1, "asked again, and still not known")

    host.answer(Methods.AccountsList.self, accounts(name: "Harbour Office"))
    await reconnect()
    XCTAssertEqual(changes.count, 1)
    let active = await changes.activeAccountId()
    XCTAssertEqual(active, "a")
    host.answer(Methods.AccountsList.self, accounts(active: "b"))
    await reconnect()
    XCTAssertEqual(changes.count, 2)
  }

  /// A list asked for before a change can come after it, with who was in charge then.
  func testAListFromBeforeAChangeIsDropped() async {
    host.answer(Methods.AccountsList.self, accounts())
    let changes = AccountChanges(host)
    say(accounts(active: "b"), to: host)
    await settle()
    XCTAssertEqual(changes.count, 1)
    let active = await changes.activeAccountId()
    XCTAssertEqual(active, "b")
  }

  func testALostSessionChangesNothingUnlessTheAccountChangedMeanwhile() async {
    host.answer(Methods.AccountsList.self, accounts())
    let changes = AccountChanges(host)
    await settle()
    // The session ends while the list is being read.
    host.emit(.disconnected(.closedByHost))
    host.fail(Methods.AccountsList.self, .daemonUnavailable)
    host.emit(.connected(ChatListModelTests.handshake))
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

  /// The session ends right after a change that didn't say who is in charge,
  /// and another can be meanwhile: what was kept in between goes.
  func testALostSessionInDoubtCounts() async {
    host.answer(Methods.AccountsList.self, accounts())
    let changes = AccountChanges(host)
    await settle()
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "b")), named: "accounts.changed")
    host.emit(.disconnected(.closedByHost))
    XCTAssertEqual(changes.count, 1)
    host.emit(.connected(ChatListModelTests.handshake))
    await settle()
    XCTAssertEqual(changes.count, 2)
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
    XCTAssertEqual(host.count(Methods.AccountsList.self), 1)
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
