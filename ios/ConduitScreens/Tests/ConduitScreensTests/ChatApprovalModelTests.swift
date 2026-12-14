import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// The Hermes approval above the message box, over the host: which request
/// shows for which chat, the newest when several wait, the one answer a
/// press sends, `ui.settled`, and the owner rule.
@MainActor
final class ChatApprovalModelTests: XCTestCase {
  private var host: FakeHost!
  private var model: ChatApprovalModel!
  private var chatId: String? = "chat-orchard"

  override func setUp() async throws {
    host = FakeHost()
    chatId = "chat-orchard"
    model = ChatApprovalModel(client: host) { [unowned self] in self.chatId }
  }

  private func asked(
    _ id: String, in chat: String = "chat-orchard", summary: String = "Prune the old branches",
    choices: [String] = ["once", "session", "always", "deny"], cost: [String: JSONValue]? = nil,
    kind: UiRequestKind = .hermesDecision, code: String = "hermes.approval"
  ) {
    var detail: [String: JSONValue] = ["chatId": .string(chat), "choices": .array(choices.map { .string($0) })]
    if let cost { detail["cost"] = .object(cost) }
    host.send(
      .uiRequest(
        UiRequest(
          requestId: id, kind: kind, messageCode: code, messageArgs: ["summary": summary], detail: detail,
          defaultChoice: "none")),
      named: "ui.request")
  }

  private func settled(_ id: String) {
    host.send(.uiSettled(UiSettled(requestId: id)), named: "ui.settled")
  }

  func testOnlyTheOpenChatsHermesApprovalShows() {
    asked("r-shed", in: "chat-shed")
    asked("r-mcp", kind: .mcpApproval, code: "mcp.approval")
    asked("r-mcp-setup", code: "hermes.mcpSetup")
    XCTAssertNil(model.approval)

    asked("r-1")
    XCTAssertEqual(model.approval?.requestId, "r-1")
    XCTAssertEqual(model.approval?.summary, "Prune the old branches")
    XCTAssertEqual(model.approval?.choices, ["once", "session", "always", "deny"])

    chatId = "chat-shed"
    XCTAssertEqual(model.approval?.requestId, "r-shed", "each chat shows its own")
  }

  func testTheNewestShowsAndASettledOneGivesWayToTheOneBefore() {
    asked("r-1")
    asked("r-2")
    XCTAssertEqual(model.approval?.requestId, "r-2")
    settled("r-2")
    XCTAssertEqual(model.approval?.requestId, "r-1")
    settled("r-1")
    XCTAssertNil(model.approval)

    // Sent again when the page subscribes again: the same request once.
    asked("r-3")
    asked("r-3")
    settled("r-3")
    XCTAssertNil(model.approval)
  }

  func testAChoiceGoesOnceForTheApprovalShown() async {
    asked("r-1")
    host.answer(Methods.UiRespond.self, AcceptedResult(accepted: true))
    host.hold(Methods.UiRespond.self)
    let first = Task { await model.choose("r-1", "session") }
    let held = await host.untilHeld(Methods.UiRespond.self)
    XCTAssertTrue(held)
    XCTAssertEqual(model.deciding, "r-1")
    // A second press while the first is out sends nothing (one sent would
    // come straight back, not be held).
    host.unhold(Methods.UiRespond.self)
    let second = await model.choose("r-1", "deny")
    XCTAssertFalse(second)
    // The services settle a request before they say they took its answer.
    settled("r-1")
    host.release(Methods.UiRespond.self)
    let took = await first.value
    XCTAssertTrue(took)
    XCTAssertEqual(host.params(Methods.UiRespond.self), [UiResponse(requestId: "r-1", choice: "session")])
    XCTAssertNil(model.deciding)
  }

  func testAChoiceTheApprovalDoesNotOfferOrForAnotherRequestSendsNothing() async {
    asked("r-1", choices: ["once", "deny"])
    let notOffered = await model.choose("r-1", "always")
    XCTAssertFalse(notOffered)
    asked("r-2")
    let notShown = await model.choose("r-1", "once")
    XCTAssertFalse(notShown, "the newest is the one shown")
    XCTAssertEqual(host.count(Methods.UiRespond.self), 0)
  }

  func testAnApprovalAnsweredElsewhereGoesWhenTheAnswerIsRefused() async {
    asked("r-1")
    host.answer(Methods.UiRespond.self, AcceptedResult(accepted: false))
    let took = await model.choose("r-1", "once")
    XCTAssertFalse(took)
    XCTAssertNil(model.approval)
  }

  func testAReplyOnceThePageShowsAnotherChatOrAccountChangesNothing() async {
    asked("r-1")
    host.fail(Methods.UiRespond.self, .serverError)
    host.hold(Methods.UiRespond.self)
    let pressed = Task { await model.choose("r-1", "once") }
    let held = await host.untilHeld(Methods.UiRespond.self)
    XCTAssertTrue(held)
    chatId = "chat-shed"
    host.release(Methods.UiRespond.self)
    _ = await pressed.value
    chatId = "chat-orchard"
    XCTAssertFalse(model.failed, "a failure for the chat left is not said here")
  }

  func testAnAccountsChangeThatKeepsTheAccountInChargeKeepsTheApproval() async {
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "a")), named: "accounts.changed")
    asked("r-1")
    // Another account removed or signed in: the one in charge is the same,
    // and the services still hold the request.
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "a")), named: "accounts.changed")
    XCTAssertEqual(model.approval?.requestId, "r-1")
    host.answer(Methods.UiRespond.self, AcceptedResult(accepted: true))
    let took = await model.choose("r-1", "once")
    XCTAssertTrue(took, "its answer still goes out")
    XCTAssertEqual(host.params(Methods.UiRespond.self), [UiResponse(requestId: "r-1", choice: "once")])

    // Another account in charge: its approval goes at once.
    asked("r-2")
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "b")), named: "accounts.changed")
    XCTAssertNil(model.approval)
  }

  func testAFailedChoiceSaysSoAndPressingAgainTriesAgain() async {
    asked("r-1")
    host.fail(Methods.UiRespond.self, .serverError)
    let failed = await model.choose("r-1", "deny")
    XCTAssertFalse(failed)
    XCTAssertTrue(model.failed)

    host.answer(Methods.UiRespond.self, AcceptedResult(accepted: true))
    let again = await model.choose("r-1", "deny")
    XCTAssertTrue(again)
    XCTAssertFalse(model.failed)
  }

  func testAnApprovalIsAnnouncedOnceEachTimeItComes() {
    asked("r-1")
    XCTAssertEqual(model.takeArrival()?.requestId, "r-1")
    XCTAssertNil(model.takeArrival())
    chatId = "chat-shed"
    XCTAssertNil(model.takeArrival())
    chatId = "chat-orchard"
    XCTAssertEqual(model.takeArrival()?.requestId, "r-1", "it comes back after another chat")
  }

  func testANewSessionStartsEmptyAndTheCostIsRead() {
    asked(
      "r-1",
      cost: [
        "price": .string("$0.20"), "approximate": .bool(true), "note": .string("per call"),
        "spent": .string("$4.80"), "limit": .string("$5.00"), "overLimit": .bool(true),
      ])
    XCTAssertEqual(
      model.approval?.cost,
      ChatApprovalModel.Cost(
        price: "$0.20", approximate: true, note: "per call", spent: "$4.80", limit: "$5.00", overLimit: true))
    host.emit(
      .connected(
        HandshakeResponse(
          protocolVersion: protocolVersion, daemonVersion: "0.0.0", sessionId: "s",
          capabilities: Capabilities(),
          paths: DaemonPaths(userData: "", database: "", cache: "", logs: "", staging: ""), platform: "ios")))
    XCTAssertNil(model.approval, "the page is sent what still waits when it subscribes again")
  }

  func testNoChoicesOfferedIsApproveAndDenyAndOnceAndDenyOfferedIsOneButtonEach() async {
    asked("r-1", choices: [])
    XCTAssertEqual(model.approval?.choices, [])
    XCTAssertEqual(model.approval?.buttons, [.approve, .deny])
    host.answer(Methods.UiRespond.self, AcceptedResult(accepted: true))
    let approved = await model.choose("r-1", "once")
    XCTAssertTrue(approved, "Approve answers once")
    XCTAssertEqual(host.params(Methods.UiRespond.self).last, UiResponse(requestId: "r-1", choice: "once"))

    // Offered as such by Hermes (or what the spend limit left of a longer
    // list): labelled per choice, as on Flutter's card.
    asked("r-2", choices: ["once", "deny"])
    XCTAssertEqual(model.approval?.buttons, [.allowOnce, .deny])
    asked("r-3", choices: ["session", "deny"])
    XCTAssertEqual(model.approval?.buttons, [.allowSession, .deny])
    let notOffered = await model.choose("r-3", "once")
    XCTAssertFalse(notOffered)
  }
}
