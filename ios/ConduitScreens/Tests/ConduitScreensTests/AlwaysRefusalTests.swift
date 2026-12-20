import ConduitProtocol
import ConduitStrings
import XCTest

@testable import ConduitScreens

@MainActor
final class AlwaysRefusalTests: XCTestCase {
  func testOnlyAnAlwaysRefusalIsOneAndSaysItsSentence() {
    let strings = ConduitStrings(languageTag: "en", preferredLanguages: [])
    func refusal(_ args: [String: String], _ code: ErrorCode = .tailscaleNotConnected) -> AlwaysRefusal? {
      AlwaysRefusal(RpcError(code: code, args: args))
    }

    XCTAssertEqual(refusal(["routing": "always", "reason": "off"]), .notConnected)
    XCTAssertEqual(refusal(["routing": "always"]), .notConnected)
    XCTAssertEqual(refusal(["routing": "always", "reason": "notInBuild"]), .notInBuild)
    XCTAssertNil(refusal(["reason": "off"]))
    XCTAssertNil(refusal(["routing": "direct", "reason": "off"]))
    XCTAssertNil(refusal(["routing": "always"], .serverError))
    XCTAssertNil(AlwaysRefusal(URLError(.notConnectedToInternet)))
    XCTAssertNil(AlwaysRefusal(nil))

    XCTAssertEqual(AlwaysRefusal.notConnected.words(strings), strings.tailscaleAlwaysNotConnected)
    XCTAssertEqual(AlwaysRefusal.notInBuild.words(strings), strings.tailscaleAlwaysNotInBuild)
    XCTAssertNotEqual(strings.tailscaleAlwaysNotConnected, strings.tailscaleAlwaysNotInBuild)
  }

  /// The chat list's own tests are at their file's length cap.
  func testTheChatListSaysAnAlwaysRefusalForTheListAndForAnAction() async {
    let host = FakeHost()
    host.refuse(Methods.ChatsList.self)
    let model = ChatListModel(client: host, shown: DrawerShown())
    for _ in 0..<50 { await Task.yield() }
    XCTAssertEqual(model.content, .failed(.tailscaleNotConnected))
    XCTAssertEqual(model.loadRefusal, .notConnected)
    XCTAssertEqual(model.loadFailedWords, model.strings.tailscaleAlwaysNotConnected)

    host.refuse(Methods.ChatsRename.self, reason: "notInBuild")
    await model.rename("a", to: "Ferry times")
    XCTAssertEqual(model.failure, .refused(.notInBuild))
    host.refuse(Methods.FoldersRename.self)
    await model.renameFolder("k", to: "Knots")
    XCTAssertEqual(model.failure, .refused(.notConnected))
  }
}
