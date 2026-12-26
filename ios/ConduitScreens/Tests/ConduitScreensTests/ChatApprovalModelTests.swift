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
    kind: UiRequestKind = .hermesDecision, code: String = "hermes.approval", target: [String: JSONValue] = [:]
  ) {
    var detail: [String: JSONValue] = ["chatId": .string(chat), "choices": .array(choices.map { .string($0) })]
    if let cost { detail["cost"] = .object(cost) }
    detail.merge(target) { $1 }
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

  /// A folder or a site Hermes asks to reach comes with its kind and, for a
  /// folder, its access, which the card words it by; a command has neither,
  /// and a value the card does not know is not read.
  func testAFolderOrSiteApprovalIsReadWithItsKindAndAccess() {
    asked(
      "r-folder", summary: "/srv/garden", choices: ["once", "always", "deny"],
      target: ["approvalKind": .string("access"), "access": .string("read_write")])
    XCTAssertEqual(model.approval?.kind, "access")
    XCTAssertEqual(model.approval?.access, "read_write")
    settled("r-folder")
    asked(
      "r-site", summary: "docs.example.test", choices: ["once", "always", "deny"],
      target: ["approvalKind": .string("network"), "access": .string("read")])
    XCTAssertEqual(model.approval?.kind, "network")
    XCTAssertNil(model.approval?.access, "a site has no access")
    settled("r-site")
    asked("r-odd", target: ["approvalKind": .string("shell"), "access": .string("everything")])
    XCTAssertNil(model.approval?.kind)
    XCTAssertNil(model.approval?.access)
    settled("r-odd")
    asked("r-command")
    XCTAssertNil(model.approval?.kind)
    XCTAssertNil(model.approval?.access)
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

  // MARK: Hermes questions

  private func question(
    _ id: String, _ kind: UiRequestKind, code: String, in chat: String = "chat-orchard",
    args: [String: String] = [:], detail: [String: JSONValue] = [:]
  ) {
    var all = detail
    all["chatId"] = .string(chat)
    host.send(
      .uiRequest(
        UiRequest(
          requestId: id, kind: kind, messageCode: code, messageArgs: args, detail: all, timeoutMs: 300_000,
          defaultChoice: "none")),
      named: "ui.request")
  }

  private func secret(_ id: String, in chat: String = "chat-orchard") {
    question(id, .hermesSecret, code: "hermes.secret", in: chat, args: ["prompt": "Enter your Demo Weather API key"])
  }

  private func form(_ id: String, firstLocked: Bool = false) {
    var first: [String: JSONValue] = [
      "id": .string("q1"), "text": .string("Which pots?"),
      "choices": .array([
        .object(["value": .string("Clay"), "label": .string("Clay"), "recommended": .bool(true)]),
        .object(["value": .string("Plastic"), "label": .string("Plastic"), "recommended": .bool(false)]),
      ]),
      "multiSelect": .bool(true), "locked": .bool(firstLocked),
    ]
    if firstLocked { first["lockedAnswer"] = .string("[\"Clay\"]") }
    question(
      id, .hermesClarify, code: "hermes.clarify", args: ["prompt": ""],
      detail: [
        "questions": .array([
          .object(first),
          .object([
            "id": .string("q2"), "text": .string("Which paint?"), "choices": .array([]),
            "multiSelect": .bool(false), "locked": .bool(true), "lockedAnswer": .string("Teal"),
          ]),
        ])
      ])
  }

  func testEachHermesQuestionIsReadAsTheRequestPutsIt() {
    form("q-form")
    XCTAssertEqual(
      model.question,
      ChatApprovalModel.Question(
        requestId: "q-form", chatId: "chat-orchard", prompt: "",
        kind: .clarify([
          .init(
            id: "q1", text: "Which pots?",
            choices: [
              .init(value: "Clay", label: "Clay", recommended: true),
              .init(value: "Plastic", label: "Plastic", recommended: false),
            ], multiSelect: true, locked: false, lockedAnswer: nil),
          .init(id: "q2", text: "Which paint?", choices: [], multiSelect: false, locked: true, lockedAnswer: "Teal"),
        ])))
    question("q-sudo", .hermesSudo, code: "hermes.sudo", args: ["prompt": "Password for the demo box"])
    XCTAssertEqual(model.question?.kind, .sudo)
    XCTAssertEqual(model.question?.prompt, "Password for the demo box")
    secret("q-secret")
    XCTAssertEqual(model.question?.kind, .secret)
    question(
      "q-setup", .hermesDecision, code: "hermes.mcpSetup", args: ["server": "Demo Notes", "action": "Connect"])
    XCTAssertEqual(model.question?.kind, .mcpSetup(server: "Demo Notes", action: "Connect"))
    // Another chat's, and a Hermes approval's request, are not questions.
    secret("q-shed", in: "chat-shed")
    XCTAssertEqual(model.question?.requestId, "q-setup")
  }

  func testAFormPutAgainWithAQuestionLockedElsewhereIsTheSameCardReadLocked() {
    func firstLocked() -> Bool? {
      guard case .clarify(let questions) = model.question?.kind else { return nil }
      return questions.first?.locked
    }
    form("q-form")
    XCTAssertEqual(model.takeArrival()?.requestId, "q-form")
    form("q-form", firstLocked: true)
    XCTAssertEqual(firstLocked(), true)
    XCTAssertNil(model.takeArrival(), "the same card, not announced again")

    // Put again behind a question that came since: it keeps its place.
    form("q-other")
    form("q-form", firstLocked: true)
    XCTAssertEqual(model.question?.requestId, "q-other")
    settled("q-other")
    XCTAssertEqual(model.question?.requestId, "q-form")
  }

  func testAQuestionShowsOnlyOnceNoApprovalWaitsInTheChat() {
    secret("q-1")
    asked("r-1")
    XCTAssertEqual(model.approval?.requestId, "r-1")
    XCTAssertNil(model.question, "the approval first, as on Flutter's card")
    settled("r-1")
    XCTAssertEqual(model.question?.requestId, "q-1")
    XCTAssertEqual(model.takeArrival()?.requestId, "q-1")
    XCTAssertNil(model.takeArrival())
    settled("q-1")
    XCTAssertNil(model.question)
  }

  func testAnAnswerGoesOnceForTheQuestionShownAndAcceptedEvenIfItSettlesFirst() async {
    secret("q-1")
    host.answer(Methods.HermesDecisionsAnswer.self, HermesDecisionResult(status: .answered))
    host.hold(Methods.HermesDecisionsAnswer.self)
    let first = Task { await model.answer("q-1", value: "demo-secret-7f") }
    // A miss fails here: going on would release nothing, and an answer that
    // came later would wait on the hold for ever.
    guard await host.untilHeld(Methods.HermesDecisionsAnswer.self) else {
      host.unhold(Methods.HermesDecisionsAnswer.self)
      return XCTFail("the answer was never held")
    }
    XCTAssertEqual(model.deciding, "q-1")
    host.unhold(Methods.HermesDecisionsAnswer.self)
    let second = await model.answer("q-1", value: "")
    XCTAssertEqual(second, .ignored, "nothing while one is out")
    // The services settle a request before they say they took its answer.
    settled("q-1")
    host.release(Methods.HermesDecisionsAnswer.self)
    let took = await first.value
    XCTAssertEqual(took, .taken)
    XCTAssertEqual(
      host.params(Methods.HermesDecisionsAnswer.self),
      [HermesDecisionAnswer(requestId: "q-1", answers: [], value: "demo-secret-7f")])
    XCTAssertNil(model.deciding)
  }

  func testEachKindIsAnsweredOnlyInItsOwnShapeAndSkipIsAnEmptyValue() async {
    host.answer(Methods.HermesDecisionsAnswer.self, HermesDecisionResult(status: .failed))
    secret("q-secret")
    let noValue = await model.answer("q-secret", answers: [HermesClarifyAnswer(questionId: "q0", answer: "x")])
    XCTAssertEqual(noValue, .ignored)
    let skipped = await model.answer("q-secret", value: "")
    XCTAssertEqual(skipped, .failed)

    question("q-setup", .hermesDecision, code: "hermes.mcpSetup", args: ["server": "Demo Notes"])
    let maybe = await model.answer("q-setup", value: "maybe")
    XCTAssertEqual(maybe, .ignored)
    _ = await model.answer("q-setup", value: "decline")

    form("q-form")
    let asValue = await model.answer("q-form", value: "Clay")
    XCTAssertEqual(asValue, .ignored)
    let nothing = await model.answer("q-form", answers: [])
    XCTAssertEqual(nothing, .ignored)
    let notShown = await model.answer("q-secret", value: "")
    XCTAssertEqual(notShown, .ignored, "the newest is the one shown")
    _ = await model.answer("q-form", answers: [HermesClarifyAnswer(questionId: "q1", answer: #"["Clay"]"#)])

    XCTAssertEqual(
      host.params(Methods.HermesDecisionsAnswer.self),
      [
        HermesDecisionAnswer(requestId: "q-secret", answers: [], value: ""),
        HermesDecisionAnswer(requestId: "q-setup", answers: [], value: "decline"),
        HermesDecisionAnswer(
          requestId: "q-form", answers: [HermesClarifyAnswer(questionId: "q1", answer: #"["Clay"]"#)], value: nil),
      ])
  }

  func testAnMcpRequestForAnActionConduitDoesNotNameOffersOnlyTheDecline() async {
    host.answer(Methods.HermesDecisionsAnswer.self, HermesDecisionResult(status: .failed))
    // The core names authorize, connect, enable, install and reconnect; any
    // other (a removal, from Hermes 1.0.1) reaches the page with no action.
    question("q-remove", .hermesDecision, code: "hermes.mcpSetup", args: ["server": "demo_notes", "action": ""])
    for press in ["approve", "remove", "maybe", ""] {
      let refused = await model.answer("q-remove", value: press)
      XCTAssertEqual(refused, .ignored, "\(press) sends nothing")
    }
    XCTAssertEqual(host.count(Methods.HermesDecisionsAnswer.self), 0)
    _ = await model.answer("q-remove", value: "decline")
    XCTAssertEqual(
      host.params(Methods.HermesDecisionsAnswer.self),
      [HermesDecisionAnswer(requestId: "q-remove", answers: [], value: "decline")])

    // One it names may be set up.
    question("q-connect", .hermesDecision, code: "hermes.mcpSetup", args: ["server": "demo_notes", "action": "connect"])
    _ = await model.answer("q-connect", value: "approve")
    XCTAssertEqual(
      host.params(Methods.HermesDecisionsAnswer.self).last,
      HermesDecisionAnswer(requestId: "q-connect", answers: [], value: "approve"))
  }

  func testWhatAnAnswerCameToIsShown() async {
    secret("q-1")
    host.answer(Methods.HermesDecisionsAnswer.self, HermesDecisionResult(status: .failed))
    let failed = await model.answer("q-1", value: "demo-secret-7f")
    XCTAssertEqual(failed, .failed)
    XCTAssertTrue(model.failed)
    XCTAssertNil(model.refusal)
    XCTAssertFalse(model.sent)

    host.refuse(Methods.HermesDecisionsAnswer.self)
    let refused = await model.answer("q-1", value: "demo-secret-7f")
    XCTAssertEqual(refused, .refused(.notConnected))
    XCTAssertTrue(model.failed)
    XCTAssertEqual(model.refusal, .notConnected, "said in the Always words")

    host.answer(Methods.HermesDecisionsAnswer.self, HermesDecisionResult(status: .answered))
    let took = await model.answer("q-1", value: "demo-secret-7f")
    XCTAssertEqual(took, .taken)
    XCTAssertFalse(model.failed)
    XCTAssertTrue(model.sent, "Response Sent until its ui.settled")
    settled("q-1")
    XCTAssertNil(model.question)

    // Answered elsewhere, or expired, first: it goes, and the page says so.
    secret("q-2")
    host.answer(Methods.HermesDecisionsAnswer.self, HermesDecisionResult(status: .settled))
    let late = await model.answer("q-2", value: "demo-secret-7f")
    XCTAssertEqual(late, .settledElsewhere)
    XCTAssertNil(model.question)
  }

  func testAReplyOnceThePageShowsAnotherChatChangesNothing() async {
    secret("q-1")
    host.fail(Methods.HermesDecisionsAnswer.self, .serverError)
    host.hold(Methods.HermesDecisionsAnswer.self)
    let pressed = Task { await model.answer("q-1", value: "demo-secret-7f") }
    // A miss fails here: going on would release nothing, and an answer that
    // came later would wait on the hold for ever.
    guard await host.untilHeld(Methods.HermesDecisionsAnswer.self) else {
      host.unhold(Methods.HermesDecisionsAnswer.self)
      return XCTFail("the answer was never held")
    }
    chatId = "chat-shed"
    host.release(Methods.HermesDecisionsAnswer.self)
    let reply = await pressed.value
    XCTAssertEqual(reply, .ignored)
    chatId = "chat-orchard"
    XCTAssertFalse(model.failed, "a failure for the chat left is not said here")
  }

  func testATypedPasswordOrSecretIsNotKept() async {
    let typed = "demo-secret-7f"
    secret("q-1")
    host.answer(
      Methods.HermesDecisionsAnswer.self, HermesDecisionResult(status: .failed),
      HermesDecisionResult(status: .answered))
    _ = await model.answer("q-1", value: typed)
    XCTAssertFalse(Self.holds(model as ChatApprovalModel, typed), "after a failed answer")
    _ = await model.answer("q-1", value: typed)
    XCTAssertFalse(Self.holds(model as ChatApprovalModel, typed), "after a taken one")
    XCTAssertFalse(String(describing: model).contains(typed))
    XCTAssertFalse(String(reflecting: model).contains(typed))
  }

  /// Whether `value`, or anything it holds, is or contains `text`. The fake
  /// host is left out: it keeps every call's params, as a test's record.
  private static func holds(_ value: Any, _ text: String, depth: Int = 0) -> Bool {
    if value is FakeHost { return false }
    if let string = value as? String, string.contains(text) { return true }
    guard depth < 8 else { return false }
    return Mirror(reflecting: value).children.contains { holds($0.value, text, depth: depth + 1) }
  }

  // MARK: Direct MCP approvals

  private func mcp(
    _ id: String, in chat: String = "chat-orchard", server: String = "Demo Notes", tool: String = "save_note",
    arguments: String = #"{"title":"Shed plan"}"#, askedAgain: String? = nil
  ) {
    var detail: [String: JSONValue] = ["chatId": .string(chat), "arguments": .string(arguments)]
    if let askedAgain { detail["askedAgain"] = .string(askedAgain) }
    host.send(
      .uiRequest(
        UiRequest(
          requestId: id, kind: .mcpApproval, messageCode: "mcp.approval",
          messageArgs: ["serverName": server, "toolName": tool], detail: detail, defaultChoice: "none")),
      named: "ui.request")
  }

  func testOnlyTheOpenChatsDirectMcpApprovalShows() {
    mcp("m-shed", in: "chat-shed")
    XCTAssertNil(model.mcp)
    mcp("m-1")
    XCTAssertEqual(
      model.mcp,
      ChatApprovalModel.McpApproval(
        requestId: "m-1", chatId: "chat-orchard", serverName: "Demo Notes", toolName: "save_note",
        arguments: #"{"title":"Shed plan"}"#))
    XCTAssertEqual(model.takeArrival()?.requestId, "m-1")
    XCTAssertNil(model.takeArrival(), "announced once")
    settled("m-1")
    XCTAssertNil(model.mcp, "settled: the card goes")
    chatId = "chat-shed"
    XCTAssertEqual(model.mcp?.requestId, "m-shed")
  }

  func testEachChoiceIsSentAsItsUiRespondValueAndAlwaysOnlyAfterTheConfirm() async {
    host.answer(Methods.UiRespond.self, AcceptedResult(accepted: true))
    for (id, choice) in [("m-allow", "allow"), ("m-session", "allowSession"), ("m-deny", "deny")] {
      mcp(id)
      let took = await model.choose(id, choice)
      XCTAssertTrue(took, choice)
      settled(id)
    }
    mcp("m-always")
    // Always Allow is never sent straight from its button.
    let straight = await model.choose("m-always", "allowAlways")
    XCTAssertFalse(straight)
    let unasked = await model.confirmAlways("m-always")
    XCTAssertFalse(unasked, "no confirm was asked for")
    XCTAssertEqual(model.askAlways("m-always")?.toolName, "save_note")
    model.cancelAlways()
    let cancelled = await model.confirmAlways("m-always")
    XCTAssertFalse(cancelled)
    XCTAssertNotNil(model.askAlways("m-always"))
    let confirmed = await model.confirmAlways("m-always")
    XCTAssertTrue(confirmed)
    XCTAssertEqual(
      host.params(Methods.UiRespond.self),
      [
        UiResponse(requestId: "m-allow", choice: "allow"),
        UiResponse(requestId: "m-session", choice: "allowSession"),
        UiResponse(requestId: "m-deny", choice: "deny"),
        UiResponse(requestId: "m-always", choice: "allowAlways"),
      ])
  }

  func testTheAlwaysQuestionGoesWithItsApproval() async {
    host.answer(Methods.UiRespond.self, AcceptedResult(accepted: true))
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "a")), named: "accounts.changed")
    // The 5-minute limit, Stop or an answer elsewhere settles it while the
    // question is up.
    mcp("m-1")
    _ = model.askAlways("m-1")
    settled("m-1")
    XCTAssertNil(model.confirming)
    let late = await model.confirmAlways("m-1")
    XCTAssertFalse(late)
    // A notification, a widget, a quick action, a shortcut or a share opens
    // another chat.
    mcp("m-2")
    _ = model.askAlways("m-2")
    chatId = "chat-shed"
    XCTAssertNil(model.confirming)
    chatId = "chat-orchard"
    // Another account takes charge.
    _ = model.askAlways("m-2")
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "b")), named: "accounts.changed")
    XCTAssertNil(model.confirming)
    XCTAssertEqual(host.params(Methods.UiRespond.self), [], "no Always went out")
  }

  func testOneAnswerIsOutAtATime() async {
    mcp("m-1")
    host.answer(Methods.UiRespond.self, AcceptedResult(accepted: true))
    host.hold(Methods.UiRespond.self)
    let first = Task { await model.choose("m-1", "allow") }
    guard await host.untilHeld(Methods.UiRespond.self) else {
      host.unhold(Methods.UiRespond.self)
      return XCTFail("the answer was never held")
    }
    host.unhold(Methods.UiRespond.self)
    let second = await model.choose("m-1", "deny")
    XCTAssertFalse(second)
    XCTAssertNil(model.askAlways("m-1"), "no Always while an answer is out")
    // A newer approval meanwhile waits too: two answers are never out
    // together, so two Always answers never overlap.
    mcp("m-2", tool: "delete_note")
    let other = await model.choose("m-2", "allow")
    XCTAssertFalse(other)
    // Its card says so: it is not the one being answered, and it waits.
    XCTAssertNil(model.deciding)
    XCTAssertTrue(model.busy)
    host.release(Methods.UiRespond.self)
    _ = await first.value
    XCTAssertFalse(model.busy)
    XCTAssertEqual(host.params(Methods.UiRespond.self), [UiResponse(requestId: "m-1", choice: "allow")])
  }

  func testAnApprovalAskedAgainForTailscaleSaysWhyAndKeepsItsChoices() async {
    host.answer(Methods.UiRespond.self, AcceptedResult(accepted: true))
    asked("r-1", choices: ["once", "deny"])
    XCTAssertNil(model.approval?.heldBack)
    _ = await model.choose("r-1", "once")
    settled("r-1")
    asked(
      "r-2", choices: ["once", "deny"],
      target: ["heldBack": .object(["reason": .string("needsLogin"), "routing": .string("always")])])
    XCTAssertEqual(model.approval?.heldBack, .notConnected)
    XCTAssertEqual(model.approval?.summary, "Prune the old branches")
    let took = await model.choose("r-2", "once")
    XCTAssertTrue(took)
    settled("r-2")
    asked("r-3", choices: ["once", "deny"])
    XCTAssertNil(model.approval?.heldBack, "the next one was not held back")
  }

  func testOnlyAnApprovalAskedAgainForAFailedSaveSaysSo() async {
    host.answer(Methods.UiRespond.self, AcceptedResult(accepted: true))
    mcp("m-1")
    _ = model.askAlways("m-1")
    _ = await model.confirmAlways("m-1")
    settled("m-1")
    // Put again because another Always for it was still saving: nothing
    // failed, so nothing is said; its buttons are live again.
    mcp("m-2")
    XCTAssertEqual(model.mcp?.saveFailed, false)
    settled("m-2")
    // Put again because this Always could not be saved: the services say so.
    mcp("m-3", askedAgain: "saveFailed")
    XCTAssertEqual(model.mcp?.saveFailed, true)
  }

  func testLongArgumentsAreShownBounded() {
    mcp("m-1", arguments: String(repeating: "x", count: 50_000))
    let shown = model.mcp?.shownArguments ?? ""
    XCTAssertLessThanOrEqual(shown.count, ChatApprovalModel.McpApproval.argumentsLimit + 1)
    XCTAssertTrue(shown.hasSuffix("…"))
  }
}
