import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// A LibreChat run's pause above the message box, over the host: a tool
/// call's decisions and a question's answer, each sent once with
/// `ui.respond` in the shape the services take, the owner rule, and a card
/// put again.
@MainActor
final class ChatApprovalLibreChatTests: XCTestCase {
  private typealias Again = ChatApprovalModel.LibreChatAgain
  private var host: FakeHost!
  private var model: ChatApprovalModel!
  private var chatId: String? = "chat-harbour"

  override func setUp() async throws {
    host = FakeHost()
    chatId = "chat-harbour"
    model = ChatApprovalModel(client: host) { [unowned self] in self.chatId }
    host.answer(Methods.UiRespond.self, AcceptedResult(accepted: true))
  }

  private func tool(
    _ id: String, in chat: String = "chat-harbour", name: String = "lookup_tide",
    decisions: [String] = ["approve", "reject", "edit", "respond"], progress: String? = nil,
    pause: String? = "act-1", marks: [String: JSONValue] = [:]
  ) {
    var args = ["title": name, "message": "Looks up the next tide", "chatId": chat]
    if let progress { args["progress"] = progress }
    var detail: [String: JSONValue] = [
      "arguments": .string(#"{"harbour":"Port Wren"}"#),
      "editableArguments": .string("{\n  \"harbour\": \"Port Wren\"\n}"),
      "allowedDecisions": .array(decisions.map { .string($0) }),
    ]
    if let pause { detail["actionId"] = .string(pause) }
    detail.merge(marks) { $1 }
    host.send(
      .uiRequest(
        UiRequest(
          requestId: id, kind: .libreChatToolCall, messageCode: "librechat.toolCall", messageArgs: args,
          detail: detail, defaultChoice: "none")),
      named: "ui.request")
  }

  private func question(
    _ id: String, in chat: String = "chat-harbour", text: String = "Which harbour?", multiSelect: Bool = false,
    progress: String? = nil, pause: String? = "act-q", marks: [String: JSONValue] = [:]
  ) {
    var args = ["title": text, "chatId": chat]
    if let progress { args["progress"] = progress }
    var detail: [String: JSONValue] = [
      "question": .string(text),
      "options": .array([
        .object(["label": .string("Port Wren"), "value": .string("port-wren")]),
        .object(["label": .string("Gull Haven"), "value": .string("gull-haven")]),
      ]),
      "multiSelect": .bool(multiSelect),
    ]
    if let pause { detail["actionId"] = .string(pause) }
    detail.merge(marks) { $1 }
    host.send(
      .uiRequest(
        UiRequest(
          requestId: id, kind: .libreChatQuestion, messageCode: "librechat.question", messageArgs: args,
          detail: detail, defaultChoice: "none")),
      named: "ui.request")
  }

  private func settled(_ id: String) {
    host.send(.uiSettled(UiSettled(requestId: id)), named: "ui.settled")
  }

  func testEachDecisionTheCallAllowsIsSentOnceInItsShape() async {
    for (id, decision, text) in [
      ("t-approve", "approve", nil), ("t-reject", "reject", nil),
      ("t-edit", "edit", #"{"harbour":"Gull Haven"}"#), ("t-respond", "respond", "  Low tide at noon  "),
    ] as [(String, String, String?)] {
      tool(id)
      XCTAssertEqual(model.libreChatTool?.requestId, id)
      let took = await model.decide(id, decision, text: text)
      XCTAssertTrue(took, decision)
      settled(id)
    }
    // Only what the call allows.
    tool("t-two", decisions: ["approve", "reject"])
    XCTAssertEqual(model.libreChatTool?.decisions, ["approve", "reject"])
    let notAllowed = await model.decide("t-two", "edit", text: "{}")
    XCTAssertFalse(notAllowed)
    XCTAssertEqual(
      host.params(Methods.UiRespond.self),
      [
        UiResponse(requestId: "t-approve", choice: "approve"),
        UiResponse(requestId: "t-reject", choice: "reject"),
        UiResponse(requestId: "t-edit", choice: "edit", text: #"{"harbour":"Gull Haven"}"#),
        UiResponse(requestId: "t-respond", choice: "respond", text: "Low tide at noon"),
      ])
  }

  func testAnEditThatIsNotAJsonObjectOrAnEmptyResponseSendsNothing() async {
    tool("t-1")
    for text in [#"{"days":["mon",],}"#, #"["Port Wren"]"#, ""] {
      let took = await model.decide("t-1", "edit", text: text)
      XCTAssertFalse(took, text)
    }
    let blank = await model.decide("t-1", "respond", text: " \n ")
    XCTAssertFalse(blank)
    XCTAssertEqual(host.params(Methods.UiRespond.self), [])
    XCTAssertEqual(model.libreChatTool?.requestId, "t-1", "the card stays, to be answered")
  }

  func testAQuestionIsAnsweredByThePlacesPickedOrTheWordsTyped() async {
    question("q-one")
    XCTAssertEqual(model.question?.libreChat?.title, "Which harbour?")
    let several = await model.answerLibreChat("q-one", places: [0, 1], words: "")
    XCTAssertFalse(several, "one choice for a single-choice question")
    let none = await model.answerLibreChat("q-one", places: [], words: "  ")
    XCTAssertFalse(none, "nothing picked or typed")
    let one = await model.answerLibreChat("q-one", places: [1], words: "")
    XCTAssertTrue(one)
    settled("q-one")

    question("q-days", text: "Which days?", multiSelect: true, progress: "2/2")
    XCTAssertEqual(model.question?.libreChat?.progress, .init(current: 2, total: 2))
    let days = await model.answerLibreChat("q-days", places: [1, 0], words: "")
    XCTAssertTrue(days)
    settled("q-days")

    question("q-words")
    let words = await model.answerLibreChat("q-words", places: [], words: " Fern Cove ")
    XCTAssertTrue(words)
    XCTAssertEqual(
      host.params(Methods.UiRespond.self),
      [
        UiResponse(requestId: "q-one", choice: "options", text: "[1]"),
        UiResponse(requestId: "q-days", choice: "options", text: "[0,1]"),
        UiResponse(requestId: "q-words", choice: "answer", text: "Fern Cove"),
      ])
  }

  func testOnlyTheOpenChatsAndAccountsPauseShowsAndSettledTakesItAway() async {
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "a")), named: "accounts.changed")
    tool("t-other", in: "chat-ferry")
    XCTAssertNil(model.libreChatTool)
    tool("t-1")
    XCTAssertEqual(model.takeArrival()?.requestId, "t-1")
    settled("t-1")
    XCTAssertNil(model.libreChatTool)
    question("q-1")
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "b")), named: "accounts.changed")
    XCTAssertNil(model.question)
    let late = await model.answerLibreChat("q-1", places: [0], words: "")
    XCTAssertFalse(late)
    chatId = "chat-ferry"
    XCTAssertNil(model.libreChatTool, "asked under the account before")
    XCTAssertEqual(host.params(Methods.UiRespond.self), [])
  }

  func testACardPutAgainAfterAFailedSendIsAnsweredAgainAndKeepsWhatWasSent() async {
    tool("t-1", progress: "2/2")
    let took = await model.decide("t-1", "respond", text: "Low tide at noon")
    XCTAssertTrue(took)
    settled("t-1")
    tool("t-2", progress: "2/2", marks: ["failed": .bool(true)])
    XCTAssertEqual(model.libreChatTool?.failed, true)
    XCTAssertEqual(model.libreChatTool?.again, Again(choice: "respond", text: "Low tide at noon"))
    let again = await model.decide("t-2", "respond", text: "Low tide at noon")
    XCTAssertTrue(again)

    // Refused by the services with what was typed: the reason and the text.
    settled("t-2")
    tool("t-3", marks: ["refusal": .string("invalidArguments"), "typed": .string(#"{"harbour":"#)])
    XCTAssertEqual(model.libreChatTool?.refusal, "invalidArguments")
    XCTAssertEqual(model.libreChatTool?.again, Again(choice: "edit", text: #"{"harbour":"#))

    // A question put again comes back with its picks.
    settled("t-3")
    question("q-1")
    _ = await model.answerLibreChat("q-1", places: [1], words: "")
    settled("q-1")
    question("q-2", marks: ["failed": .bool(true)])
    XCTAssertEqual(model.question?.libreChat?.again, Again(choice: "options", text: "[1]"))
    // Refused with what was sent: picks come back as picks, words as words.
    settled("q-2")
    question("q-3", marks: ["refusal": .string("empty"), "typed": .string("[0]")])
    XCTAssertEqual(model.question?.libreChat?.again, Again(choice: "options", text: "[0]"))
    XCTAssertEqual(model.question?.libreChat?.refusal, "empty", "the card says why")
    settled("q-3")
    question("q-4", marks: ["refusal": .string("empty"), "typed": .string("Fern Cove")])
    XCTAssertEqual(model.question?.libreChat?.again, Again(choice: "answer", text: "Fern Cove"))
  }

  /// The answer could not reach the services (the host's session down): the
  /// card says so, and what was typed is kept for it, so Edit opens again
  /// with the person's own JSON, not the call's.
  func testWhatWasTypedStaysWhenTheAnswerCannotBeSent() async {
    host.fail(Methods.UiRespond.self, .serverError)
    tool("t-1")
    let edited = await model.decide("t-1", "edit", text: #"{"harbour":"Gull Haven"}"#)
    XCTAssertFalse(edited)
    XCTAssertTrue(model.failed)
    XCTAssertEqual(model.libreChatTool?.again, Again(choice: "edit", text: #"{"harbour":"Gull Haven"}"#))
    let responded = await model.decide("t-1", "respond", text: "Low tide at noon")
    XCTAssertFalse(responded)
    XCTAssertEqual(model.libreChatTool?.again, Again(choice: "respond", text: "Low tide at noon"))
    settled("t-1")
    question("q-1")
    _ = await model.answerLibreChat("q-1", places: [], words: " Fern Cove ")
    XCTAssertEqual(model.question?.libreChat?.again, Again(choice: "answer", text: "Fern Cove"))
    _ = await model.answerLibreChat("q-1", places: [1], words: "")
    XCTAssertEqual(model.question?.libreChat?.again, Again(choice: "options", text: "[1]"))
  }

  private func newSession() {
    host.emit(
      .connected(
        HandshakeResponse(
          protocolVersion: protocolVersion, daemonVersion: "0.0.0", sessionId: "s",
          capabilities: Capabilities(),
          paths: DaemonPaths(userData: "", database: "", cache: "", logs: "", staging: ""), platform: "ios")))
  }

  /// The session ends while the answer cannot be sent. The services settle
  /// the request with it and put the same card again, under a new id, to the
  /// next session: what was typed comes back with it. Not once the card
  /// settled for real, and not under another account.
  func testWhatWasTypedComesBackWithTheSameCardAfterANewSession() async {
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "a")), named: "accounts.changed")
    host.fail(Methods.UiRespond.self, .daemonUnavailable)
    tool("t-1", progress: "1/2")
    _ = await model.decide("t-1", "edit", text: #"{"harbour":"Gull Haven"}"#)
    newSession()
    XCTAssertNil(model.libreChatTool, "the page is sent what still waits")
    tool("t-1b", progress: "1/2")
    XCTAssertEqual(model.libreChatTool?.again, Again(choice: "edit", text: #"{"harbour":"Gull Haven"}"#))
    XCTAssertEqual(model.libreChatTool?.requestId, "t-1b", "the new request")
    // Another card of the pause does not take it.
    newSession()
    tool("t-2", progress: "2/2")
    XCTAssertNil(model.libreChatTool?.again)
    // Settled (Stop): it goes with the card.
    settled("t-2")
    tool("t-1c", progress: "1/2")
    XCTAssertNotNil(model.libreChatTool?.again, "still the card's, until it settles")
    settled("t-1c")
    tool("t-1d", progress: "1/2")
    XCTAssertNil(model.libreChatTool?.again, "settled: what was typed for it went with it")
    settled("t-1d")

    question("q-1")
    _ = await model.answerLibreChat("q-1", places: [], words: "Fern Cove")
    newSession()
    question("q-1b")
    XCTAssertEqual(model.question?.libreChat?.again, Again(choice: "answer", text: "Fern Cove"))
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "b")), named: "accounts.changed")
    question("q-1c")
    XCTAssertNil(model.question?.libreChat?.again, "another account in charge")
  }

  /// What was kept comes back only onto a card that asks the very same
  /// thing: a later call in the same chat, with the same tool at the same
  /// place but other arguments, opens with its own arguments, and another
  /// question opens clean.
  func testWhatWasTypedComesBackOnlyOntoTheSameCall() async {
    host.fail(Methods.UiRespond.self, .daemonUnavailable)
    tool("t-1", progress: "1/2")
    _ = await model.decide("t-1", "edit", text: #"{"harbour":"Gull Haven"}"#)
    newSession()
    let otherCall: [String: JSONValue] = [
      "arguments": .string(#"{"harbour":"Fern Cove"}"#),
      "editableArguments": .string("{\n  \"harbour\": \"Fern Cove\"\n}"),
    ]
    tool("t-2", progress: "1/2", marks: otherCall)
    XCTAssertNil(model.libreChatTool?.again, "another call: Edit opens with its own arguments")
    XCTAssertEqual(model.libreChatTool?.editable, "{\n  \"harbour\": \"Fern Cove\"\n}")
    newSession()
    tool("t-1b", progress: "1/2")
    XCTAssertEqual(model.libreChatTool?.again, Again(choice: "edit", text: #"{"harbour":"Gull Haven"}"#))
    settled("t-1b")

    question("q-1")
    _ = await model.answerLibreChat("q-1", places: [], words: "Fern Cove")
    newSession()
    question("q-2", text: "Which pier?")
    XCTAssertNil(model.question?.libreChat?.again, "another question")
    newSession()
    question("q-1b")
    XCTAssertEqual(model.question?.libreChat?.again, Again(choice: "answer", text: "Fern Cove"))
  }

  func testACardPutAgainForTailscaleSaysWhyAndKeepsWhatWasSent() async {
    let heldBack: [String: JSONValue] = [
      "failed": .bool(true),
      "heldBack": .object(["reason": .string("noRoute"), "routing": .string("always")]),
    ]
    tool("t-1")
    _ = await model.decide("t-1", "respond", text: "High at noon")
    settled("t-1")
    tool("t-2", marks: heldBack)
    XCTAssertEqual(model.libreChatTool?.heldBack, .noRoute)
    XCTAssertEqual(model.libreChatTool?.again, Again(choice: "respond", text: "High at noon"))
    settled("t-2")

    question("q-1", marks: ["failed": .bool(true)])
    XCTAssertEqual(model.question?.libreChat?.failed, true)
    XCTAssertNil(model.question?.libreChat?.heldBack)
    settled("q-1")
    question("q-2", marks: heldBack)
    XCTAssertEqual(model.question?.libreChat?.heldBack, .noRoute)
  }

  /// The session ends while the answer is out: the new session's card comes
  /// before the failed call returns. What was typed still comes back, onto
  /// the card already shown and onto that card again later.
  func testAnAnswerThatFailsAfterTheNewSessionCameIsStillKept() async {
    host.fail(Methods.UiRespond.self, .daemonUnavailable)
    host.hold(Methods.UiRespond.self)
    tool("t-1")
    let first = Task { await model.decide("t-1", "edit", text: #"{"harbour":"Gull Haven"}"#) }
    guard await host.untilHeld(Methods.UiRespond.self) else {
      host.unhold(Methods.UiRespond.self)
      return XCTFail("the answer was never held")
    }
    host.unhold(Methods.UiRespond.self)
    newSession()
    tool("t-1b")
    host.release(Methods.UiRespond.self)
    let took = await first.value
    XCTAssertFalse(took)
    XCTAssertEqual(model.libreChatTool?.again, Again(choice: "edit", text: #"{"harbour":"Gull Haven"}"#))
    newSession()
    tool("t-1c")
    XCTAssertEqual(model.libreChatTool?.again, Again(choice: "edit", text: #"{"harbour":"Gull Haven"}"#))
  }

  /// What was last sent comes back only on the card the services put again
  /// at once with `failed`: once another card of that chat came, its pause
  /// moved on, and an identical card later starts clean.
  func testTheLastSentAnswerGoesOnceThePauseMovedOn() async {
    tool("t-1", progress: "1/2")
    _ = await model.decide("t-1", "respond", text: "Low tide at noon")
    settled("t-1")
    tool("t-2", name: "lookup_ferry", progress: "2/2")
    settled("t-2")
    tool("t-3", progress: "1/2", marks: ["failed": .bool(true)])
    XCTAssertNil(model.libreChatTool?.again)
  }

  /// One answer is out at a time across the page, whichever request: while
  /// a tool call's answer is held, its card settles and a question shows,
  /// and answering the question starts no call until the first returns.
  /// Two pauses can ask the very same thing (a later run asks the same
  /// question again): what was kept for one never comes back on the
  /// other's card, by either path. A re-ask of the same pause still brings
  /// it back.
  func testWhatWasKeptComesBackOnlyWithinItsOwnPause() async {
    // An answer that could not be sent, whose card's settle the page missed.
    host.fail(Methods.UiRespond.self, .daemonUnavailable)
    tool("t-1", pause: "act-1")
    _ = await model.decide("t-1", "edit", text: #"{"harbour":"Gull Haven"}"#)
    newSession()
    tool("t-2", pause: "act-2")
    XCTAssertNil(model.libreChatTool?.again, "another run's pause asks the same")
    newSession()
    tool("t-1b", pause: "act-1")
    XCTAssertEqual(model.libreChatTool?.again, Again(choice: "edit", text: #"{"harbour":"Gull Haven"}"#))
    settled("t-1b")

    // The last answer sent, onto a card put again with `failed`.
    host.answer(Methods.UiRespond.self, AcceptedResult(accepted: true))
    question("q-1", pause: "act-3")
    _ = await model.answerLibreChat("q-1", places: [1], words: "")
    settled("q-1")
    question("q-2", pause: "act-4", marks: ["failed": .bool(true)])
    XCTAssertNil(model.question?.libreChat?.again, "another pause's card")
    settled("q-2")
    question("q-3", pause: "act-3", marks: ["failed": .bool(true)])
    XCTAssertEqual(model.question?.libreChat?.again, Again(choice: "options", text: "[1]"))
  }

  /// A card without its pause's id is matched only to itself: nothing kept
  /// comes back under another request id.
  func testWithoutAPauseIdNothingComesBackUnderAnotherRequest() async {
    host.fail(Methods.UiRespond.self, .daemonUnavailable)
    tool("t-1", pause: nil)
    _ = await model.decide("t-1", "respond", text: "Low tide at noon")
    XCTAssertEqual(model.libreChatTool?.again, Again(choice: "respond", text: "Low tide at noon"), "on its own card")
    newSession()
    tool("t-1b", pause: nil)
    XCTAssertNil(model.libreChatTool?.again)
  }

  /// A kept answer that comes to a card already shown (its failed call
  /// returned after the card was put again) fills the card's controls once,
  /// and never over what the person typed or picked since.
  func testAKeptAnswerThatArrivesLaterFillsTheCardOnceAndNeverOverTyping() {
    var fill = LibreChatAgainFill()
    XCTAssertNil(fill.take(nil, touched: false))
    let kept = Again(choice: "respond", text: "Low tide at noon")
    XCTAssertEqual(fill.take(kept, touched: false), kept)
    XCTAssertNil(fill.take(kept, touched: false), "once")
    let later = Again(choice: "respond", text: "High tide at nine")
    XCTAssertNil(fill.take(later, touched: true), "the person typed since")
    XCTAssertNil(fill.take(later, touched: false), "that answer came once")
  }

  /// The card stays while the services send its answer, and takes no other.
  func testACardWaitsWhileItsAnswerIsSent() async {
    tool("t-1")
    let first = await model.decide("t-1", "approve")
    XCTAssertTrue(first)
    XCTAssertEqual(model.libreChatTool?.requestId, "t-1")
    XCTAssertTrue(model.busy)
    let other = await model.decide("t-1", "reject")
    XCTAssertFalse(other)
    XCTAssertEqual(host.params(Methods.UiRespond.self), [UiResponse(requestId: "t-1", choice: "approve")])
    // It failed: the card is put again.
    settled("t-1")
    tool("t-2", marks: ["failed": .bool(true)])
    XCTAssertFalse(model.busy)
    let again = await model.decide("t-2", "reject")
    XCTAssertTrue(again)
  }

  func testOneAnswerIsOutAtATimeAcrossKinds() async {
    tool("t-1")
    host.hold(Methods.UiRespond.self)
    let first = Task { await model.decide("t-1", "approve") }
    guard await host.untilHeld(Methods.UiRespond.self) else {
      host.unhold(Methods.UiRespond.self)
      return XCTFail("the answer was never held")
    }
    host.unhold(Methods.UiRespond.self)
    settled("t-1")
    question("q-1")
    XCTAssertEqual(model.question?.requestId, "q-1")
    XCTAssertTrue(model.busy)
    let second = await model.answerLibreChat("q-1", places: [0], words: "")
    XCTAssertFalse(second)
    XCTAssertEqual(host.params(Methods.UiRespond.self), [UiResponse(requestId: "t-1", choice: "approve")])
    host.release(Methods.UiRespond.self)
    _ = await first.value
    let third = await model.answerLibreChat("q-1", places: [0], words: "")
    XCTAssertTrue(third, "once the first is back")
    XCTAssertEqual(host.params(Methods.UiRespond.self).count, 2)
  }

  /// Whether an edit is a JSON object, by the core's own cases
  /// (`packages/conduit_core/test/fixtures/librechat_edited_arguments.json`).
  func testAnEditIsAJsonObjectByTheCoresCases() throws {
    let fixture = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("packages/conduit_core/test/fixtures/librechat_edited_arguments.json")
    struct File: Decodable {
      struct Case: Decodable {
        let name: String
        let text: String
        let object: Bool
      }
      let cases: [Case]
    }
    // `JSONDecoder`, not `JSONSerialization`: the latter drops a byte-order
    // mark at the start of a string, which one case is about.
    let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: fixture))
    XCTAssertFalse(file.cases.isEmpty)
    for row in file.cases {
      XCTAssertEqual(LibreChatEditedArguments.isObject(row.text), row.object, row.name)
    }
  }
}
