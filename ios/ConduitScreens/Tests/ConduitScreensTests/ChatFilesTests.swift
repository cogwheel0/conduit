import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// A message's file on the chat page: what it does with each, and opening
/// one a server holds for the chat and account it was asked in.
@MainActor
final class ChatFilesTests: XCTestCase {
  private var host: FakeHost!
  private var shown: (chatId: String?, conversation: Int) = ("trip", 1)

  override func setUp() async throws {
    host = FakeHost()
    shown = ("trip", 1)
  }

  private func files() -> ChatFiles {
    ChatFiles(client: host) { [unowned self] in self.shown }
  }

  private let report = ChatFileDto(id: "file-tides", name: "tide-table.pdf", contentType: "application/pdf")
  private let path = Routes.file(serverId: "account-a", fileId: "file-tides")

  /// Lets the caller's tasks run until `count` fetches came, at most
  /// `limit` turns: a condition, not a count of turns to hope through.
  private func untilFetched(_ count: Int, limit: Int = 1_000) async -> Bool {
    for _ in 0..<limit where host.fetches.count < count { await Task.yield() }
    return host.fetches.count >= count
  }

  /// An Open WebUI file, image or not, is fetched; an inline picture is
  /// shown from the chat; a picture with nothing to load opens the standard
  /// page; anything else with nothing to load is its name.
  func testEachFileHasOneWay() {
    let ways = [
      ChatFileDto(id: "file-tides", name: "tide-table.pdf", contentType: "application/pdf"),
      ChatFileDto(id: "file-heron", name: "heron.png", image: true, contentType: "image/png"),
      ChatFileDto(name: "heron.png", image: true, dataUrl: "data:image/png;base64,iVBORw0KGgo="),
      ChatFileDto(name: "gull.png", contentType: "image/png"),
      ChatFileDto(name: "harbour-notes.txt", contentType: "text/plain"),
      ChatFileDto(name: "ferry.pdf"),
    ].map(ChatFileWay.init)
    XCTAssertEqual(
      ways,
      [.server(id: "file-tides"), .server(id: "file-heron"), .inline, .standardPage, .nameOnly, .nameOnly])
  }

  /// The bytes come from the account in use's route; that account is read
  /// once until another signs in.
  func testAFileComesFromTheAccountInUse() async {
    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-a"))
    host.fetchAnswers[path] = [.success(FetchedBytes(body: Data("tides".utf8), contentType: "application/pdf"))]
    let files = files()
    let opened = await files.open(report)
    XCTAssertEqual(opened, .file(Data("tides".utf8), contentType: "application/pdf"))
    XCTAssertEqual(host.fetches.map(\.path), [path])
    _ = await files.open(report)
    XCTAssertEqual(host.count(Methods.AccountsList.self), 1)

    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-b"))
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "account-b")), named: "accounts.changed")
    _ = await files.open(report)
    XCTAssertEqual(host.count(Methods.AccountsList.self), 2)
    XCTAssertEqual(host.fetches.last?.path, Routes.file(serverId: "account-b", fileId: "file-tides"))
  }

  /// A file with nothing to load sends nothing.
  func testAFileWithNothingToLoadAsksNothing() async {
    let opened = await files().open(ChatFileDto(name: "harbour-notes.txt", contentType: "text/plain"))
    XCTAssertNil(opened)
    XCTAssertTrue(host.calls.isEmpty)
    XCTAssertTrue(host.fetches.isEmpty)
  }

  /// A second tap while the first file arrives sends nothing, nor a tap on
  /// another file; once it is in, the next tap opens.
  func testASecondTapWhileOneArrivesSendsNothing() async {
    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-a"))
    host.fetchAnswers[path] = [.success(FetchedBytes(body: Data("tides".utf8), contentType: "application/pdf"))]
    let files = files()
    host.hold(path: path)
    let first = Task { await files.open(report) }
    let fetched = await untilFetched(1)
    XCTAssertTrue(fetched)
    XCTAssertEqual(files.opening, "file-tides")
    // As tasks, so a second fetch that should never go fails the test
    // rather than waiting on the held route.
    let again = Task { await files.open(report) }
    let other = Task { await files.open(ChatFileDto(id: "file-heron", name: "heron.png", image: true)) }
    _ = await untilFetched(2, limit: 200)
    XCTAssertEqual(host.fetches.count, 1)
    for _ in 0..<3 { host.release(path: path) }
    host.unhold(path: path)
    let opened = await first.value
    let secondTap = await again.value
    let otherTap = await other.value
    XCTAssertEqual(opened, .file(Data("tides".utf8), contentType: "application/pdf"))
    XCTAssertNil(secondTap)
    XCTAssertNil(otherTap)
    XCTAssertNil(files.opening)
  }

  /// The bytes asked for while another chat opens, or another account signs
  /// in, are not shown; nor once the page left (its task is cancelled).
  func testAReplyAfterTheChatOrAccountChangedIsIgnored() async {
    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-a"))
    host.fetchAnswers[path] = [.success(FetchedBytes(body: Data("tides".utf8), contentType: "application/pdf"))]
    let files = files()

    host.hold(path: path)
    let otherChat = Task { await files.open(report) }
    _ = await untilFetched(1)
    shown = ("lighthouse", 2)
    host.release(path: path)
    let first = await otherChat.value
    XCTAssertEqual(first, .ignored)

    host.hold(path: path)
    let otherAccount = Task { await files.open(report) }
    _ = await untilFetched(2)
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "account-a")), named: "accounts.changed")
    host.release(path: path)
    let second = await otherAccount.value
    XCTAssertEqual(second, .ignored)

    host.hold(path: path)
    let left = Task { await files.open(report) }
    _ = await untilFetched(3)
    left.cancel()
    host.release(path: path)
    let third = await left.value
    XCTAssertEqual(third, .ignored)
  }

  /// No account in use (LibreChat in charge, signed out): nothing is
  /// fetched. A refused fetch fails.
  func testNoAccountOrARefusalFails() async {
    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: nil))
    let files = files()
    let none = await files.open(report)
    XCTAssertEqual(none, .failed)
    XCTAssertTrue(host.fetches.isEmpty)

    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-a"))
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "account-a")), named: "accounts.changed")
    host.fetchAnswers[path] = [.failure(RpcError(code: .notFound, debugMessage: "gone"))]
    let refused = await files.open(report)
    XCTAssertEqual(refused, .failed)
  }
}
