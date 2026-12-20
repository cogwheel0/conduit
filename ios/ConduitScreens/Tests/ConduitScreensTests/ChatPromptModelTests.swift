import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// The prompt above the message box, over the host: what is read for which
/// chat, which kinds the page draws and which it steps aside for, the one
/// decision a press sends, and the owner rule.
@MainActor
final class ChatPromptModelTests: XCTestCase {
  private var host: FakeHost!
  private var model: ChatPromptModel!
  private var chatId: String? = "chat-greenhouse"

  override func setUp() async throws {
    host = FakeHost()
    chatId = "chat-greenhouse"
    model = ChatPromptModel(client: host) { [unowned self] in self.chatId }
  }

  private func approval(_ id: String = "saved:a-1:call-vent", in chat: String = "chat-greenhouse") -> ChatPromptDto {
    ChatPromptDto(id: id, chatId: chat, kind: .toolApproval, title: "open_vent", message: "{\n  \"side\": \"north\"\n}")
  }

  private func waiting(_ prompt: ChatPromptDto?, in chat: String = "chat-greenhouse") {
    host.answer(Methods.ChatPromptsGet.self, ChatPromptState(chatId: chat, prompt: prompt))
  }

  private func changed(_ prompt: ChatPromptDto?, in chat: String = "chat-greenhouse") {
    host.send(.chatPromptsChanged(ChatPromptState(chatId: chat, prompt: prompt)), named: "chatPrompts.changed")
  }

  func testItReadsTheChatsPromptAndDrawsApprovalsAndConfirmations() async {
    waiting(approval())
    await model.refresh()
    XCTAssertEqual(host.params(Methods.ChatPromptsGet.self).last, ChatPromptRef(chatId: "chat-greenhouse"))
    XCTAssertEqual(model.shown, .card(approval()))

    changed(ChatPromptDto(id: "live:2", chatId: "chat-greenhouse", kind: .confirmation, title: "Water now?"))
    XCTAssertEqual(model.prompt?.kind, .confirmation)
    if case .card = model.shown {} else { XCTFail("a confirmation is drawn here") }

    changed(nil)
    XCTAssertEqual(model.shown, .none)
  }

  func testQuestionsAndFormsAreDrawnHereAndAnUnknownKindIsLeftToTheStandardPageOnceEach() async {
    let questions = ChatPromptDto(
      id: "live:3", chatId: "chat-greenhouse", kind: .askUser,
      questions: [ChatPromptQuestionDto(id: "when", header: "Watering", question: "When?")])
    changed(questions)
    XCTAssertEqual(model.shown, .card(questions))
    XCTAssertEqual(model.takeArrival(), .card(questions))
    XCTAssertEqual(model.takeArrival(), .none)

    // An MCP server's form in each of its shapes, and one waiting for its
    // connection: drawn here, each arriving once.
    let fields = [ChatElicitationFieldDto(name: "bed", title: "Bed", kind: .text)]
    for (index, elicitation) in [
      ChatElicitationDto(fields: fields),
      ChatElicitationDto(url: "https://garden.example/log"),
      ChatElicitationDto(supported: false),
    ].enumerated() {
      let form = ChatPromptDto(
        id: "live:form-\(index)", chatId: "chat-greenhouse", kind: .elicitation, title: "Garden log",
        elicitation: elicitation)
      changed(form)
      XCTAssertEqual(model.takeArrival(), .card(form))
      XCTAssertEqual(model.takeArrival(), .none)
    }
    let paused = ChatPromptDto(
      id: "live:form-0", chatId: "chat-greenhouse", kind: .elicitation, title: "Garden log",
      elicitation: ChatElicitationDto(fields: fields), reconnecting: true)
    changed(paused)
    XCTAssertEqual(model.shown, .card(paused))

    // A kind this build does not know.
    let unknown = ChatPromptDto(id: "live:9", chatId: "chat-greenhouse", kind: .unknown("survey"))
    changed(unknown)
    XCTAssertEqual(model.takeArrival(), .standardPage)
    XCTAssertEqual(model.takeArrival(), .none)
  }

  func testAnAnswerGoesOnceForTheQuestionsShownWithEachChoice() async {
    let questions = ChatPromptDto(
      id: "live:5", chatId: "chat-greenhouse", kind: .askUser,
      questions: [
        ChatPromptQuestionDto(
          id: "bed", header: "Bed", question: "Which bed?",
          options: [ChatPromptOptionDto(label: "North"), ChatPromptOptionDto(label: "South")]),
        ChatPromptQuestionDto(id: "rows", header: "Rows", question: "How many rows?"),
      ])
    changed(questions)
    let items = [
      ChatPromptAnswerItem(questionId: "bed", optionIndex: 1),
      ChatPromptAnswerItem(questionId: "rows", text: "Three"),
    ]
    host.answer(Methods.ChatPromptsAnswer.self, AcceptedResult(accepted: true))
    host.hold(Methods.ChatPromptsAnswer.self)
    let first = Task { await model.answer(questions.id, items) }
    let held = await host.untilHeld(Methods.ChatPromptsAnswer.self)
    XCTAssertTrue(held)
    XCTAssertEqual(model.deciding, questions.id)
    // A second press while the first is out sends nothing (one sent would
    // come straight back, not be held).
    host.unhold(Methods.ChatPromptsAnswer.self)
    let second = await model.answer(questions.id, items)
    XCTAssertFalse(second)
    host.release(Methods.ChatPromptsAnswer.self)
    let took = await first.value
    XCTAssertTrue(took)
    XCTAssertEqual(
      host.params(Methods.ChatPromptsAnswer.self),
      [ChatPromptAnswer(chatId: "chat-greenhouse", promptId: questions.id, answers: items)])

    // Cancel declines them.
    host.answer(Methods.ChatPromptsDecide.self, AcceptedResult(accepted: true))
    _ = await model.decide(questions.id, approved: false)
    XCTAssertEqual(
      host.params(Methods.ChatPromptsDecide.self),
      [ChatPromptDecision(chatId: "chat-greenhouse", promptId: questions.id, approved: false)])
  }

  func testAnAnswerForQuestionsTheChatLeftSaysNothingThere() async {
    let questions = ChatPromptDto(
      id: "live:6", chatId: "chat-greenhouse", kind: .askUser,
      questions: [ChatPromptQuestionDto(id: "bed", header: "Bed", question: "Which bed?")])
    changed(questions)
    host.fail(Methods.ChatPromptsAnswer.self, .serverError)
    host.hold(Methods.ChatPromptsAnswer.self)
    let pressed = Task {
      await model.answer(questions.id, [ChatPromptAnswerItem(questionId: "bed", text: "By the gate")])
    }
    let held = await host.untilHeld(Methods.ChatPromptsAnswer.self)
    XCTAssertTrue(held)
    chatId = "chat-shed"
    host.release(Methods.ChatPromptsAnswer.self)
    let took = await pressed.value
    XCTAssertFalse(took)
    chatId = "chat-greenhouse"
    XCTAssertFalse(model.failed, "a failure for the chat left is not said here")
  }

  func testAnotherChatsPromptIsNotShownHere() async {
    changed(approval(in: "chat-shed"), in: "chat-shed")
    XCTAssertNil(model.prompt)

    changed(approval())
    changed(nil, in: "chat-shed")
    XCTAssertEqual(model.prompt?.id, approval().id, "another chat's change leaves this one's")
    chatId = "chat-shed"
    XCTAssertNil(model.prompt, "the prompt belongs to the chat it was read for")
  }

  func testADecisionGoesOnceForThePromptPressed() async {
    changed(approval())
    host.answer(Methods.ChatPromptsDecide.self, AcceptedResult(accepted: true))
    host.hold(Methods.ChatPromptsDecide.self)

    let first = Task { await model.decide(approval().id, approved: true) }
    let held = await host.untilHeld(Methods.ChatPromptsDecide.self)
    XCTAssertTrue(held)
    XCTAssertEqual(model.deciding, approval().id)
    // A second press while the first is out sends nothing (one sent would
    // come straight back, not be held).
    host.unhold(Methods.ChatPromptsDecide.self)
    let second = await model.decide(approval().id, approved: false)
    XCTAssertFalse(second)
    host.release(Methods.ChatPromptsDecide.self)
    let took = await first.value

    XCTAssertTrue(took)
    XCTAssertEqual(
      host.params(Methods.ChatPromptsDecide.self),
      [ChatPromptDecision(chatId: "chat-greenhouse", promptId: approval().id, approved: true)])
    XCTAssertNil(model.deciding)
  }

  func testADecisionOutInOneChatLeavesAnotherChatsPromptAnswerable() async {
    changed(approval())
    host.answer(Methods.ChatPromptsDecide.self, AcceptedResult(accepted: true))
    host.hold(Methods.ChatPromptsDecide.self)
    let slow = Task { await model.decide(approval().id, approved: true) }
    let held = await host.untilHeld(Methods.ChatPromptsDecide.self)
    XCTAssertTrue(held)

    // The page opens another chat waiting on its own approval.
    chatId = "chat-shed"
    let shed = approval("saved:b-1:call-lamp", in: "chat-shed")
    changed(shed, in: "chat-shed")
    XCTAssertNil(model.deciding, "the other chat's card is not busy")
    let pressed = Task { await model.decide(shed.id, approved: false) }
    // Until the second call is out, at most a thousand turns: a condition,
    // not a count of turns to hope through.
    for _ in 0..<1_000 where host.count(Methods.ChatPromptsDecide.self) < 2 { await Task.yield() }
    XCTAssertEqual(host.count(Methods.ChatPromptsDecide.self), 2, "the other chat's decision went")
    XCTAssertEqual(model.deciding, shed.id)

    // The first one's reply does not end the second's.
    host.release(Methods.ChatPromptsDecide.self)
    _ = await slow.value
    XCTAssertEqual(model.deciding, shed.id)
    host.release(Methods.ChatPromptsDecide.self)
    let took = await pressed.value
    XCTAssertTrue(took)
    XCTAssertNil(model.deciding)
  }

  func testAPromptThatComesBackIsAnnouncedAgain() async {
    changed(approval())
    XCTAssertEqual(model.takeArrival(), .card(approval()))
    // Another chat with nothing waiting, then this one again.
    chatId = "chat-shed"
    XCTAssertEqual(model.takeArrival(), .none)
    chatId = "chat-greenhouse"
    XCTAssertEqual(model.takeArrival(), .card(approval()), "a card that comes back is announced again")
    XCTAssertEqual(model.takeArrival(), .none, "but once while it stays")
  }

  func testAPressForAPromptThatIsNoLongerShownSendsNothing() async {
    changed(approval())
    changed(approval("saved:a-1:call-fan"))
    let took = await model.decide(approval().id, approved: true)
    XCTAssertFalse(took)
    XCTAssertEqual(host.count(Methods.ChatPromptsDecide.self), 0)
  }

  func testAReplyOnceThePageShowsAnotherChatChangesNothing() async {
    changed(approval())
    host.fail(Methods.ChatPromptsDecide.self, .serverError)
    host.hold(Methods.ChatPromptsDecide.self)
    let pressed = Task { await model.decide(approval().id, approved: true) }
    let held = await host.untilHeld(Methods.ChatPromptsDecide.self)
    XCTAssertTrue(held)
    chatId = "chat-shed"
    host.release(Methods.ChatPromptsDecide.self)
    _ = await pressed.value
    chatId = "chat-greenhouse"
    XCTAssertFalse(model.failed, "a failure for the chat left is not said here")
  }

  func testAnAccountsChangeThatKeepsTheAccountInChargeKeepsThePrompt() async {
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "a")), named: "accounts.changed")
    changed(approval())
    host.fail(Methods.ChatPromptsDecide.self, .serverError)
    host.hold(Methods.ChatPromptsDecide.self)
    let pressed = Task { await model.decide(approval().id, approved: true) }
    let held = await host.untilHeld(Methods.ChatPromptsDecide.self)
    XCTAssertTrue(held)
    // Another account removed or signed in: the one in charge is the same,
    // and the services still hold the prompt.
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "a")), named: "accounts.changed")
    XCTAssertEqual(model.prompt, approval())
    host.release(Methods.ChatPromptsDecide.self)
    _ = await pressed.value
    XCTAssertTrue(model.failed, "its reply is still taken")

    // Another account in charge: its prompt goes at once.
    waiting(nil)
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "b")), named: "accounts.changed")
    XCTAssertNil(model.prompt)
  }

  func testAFailedDecisionSaysSoAndPressingAgainTriesAgain() async {
    changed(approval())
    host.fail(Methods.ChatPromptsDecide.self, .serverError)
    let took = await model.decide(approval().id, approved: false)
    XCTAssertFalse(took)
    XCTAssertTrue(model.failed)
    XCTAssertNil(model.refusal)

    host.refuse(Methods.ChatPromptsDecide.self)
    _ = await model.decide(approval().id, approved: false)
    XCTAssertTrue(model.failed)
    XCTAssertEqual(model.refusal, .notConnected, "said in the Always words")

    host.answer(Methods.ChatPromptsDecide.self, AcceptedResult(accepted: true))
    let again = await model.decide(approval().id, approved: false)
    XCTAssertTrue(again)
    XCTAssertFalse(model.failed)
    XCTAssertNil(model.refusal)
  }

  func testAReadFromBeforeAChangeIsDropped() async {
    waiting(approval())
    host.hold(Methods.ChatPromptsGet.self)
    let reading = Task { await model.refresh() }
    let held = await host.untilHeld(Methods.ChatPromptsGet.self)
    XCTAssertTrue(held)
    changed(nil)
    host.release(Methods.ChatPromptsGet.self)
    await reading.value
    XCTAssertNil(model.prompt)
  }

  private func form(_ id: String = "live:5", reconnecting: Bool = false) -> ChatPromptDto {
    ChatPromptDto(
      id: id, chatId: "chat-greenhouse", kind: .elicitation, title: "Garden log", message: "Which bed?",
      elicitation: ChatElicitationDto(fields: [ChatElicitationFieldDto(name: "bed", title: "Bed", required: true, kind: .text)]),
      reconnecting: reconnecting)
  }

  func testAFormIsAnsweredOnceAndTheFieldItDidNotPassIsSaidUntilPressedAgain() async {
    changed(form())
    host.answer(Methods.ChatPromptsElicit.self, ChatPromptElicitResult(accepted: false, invalidField: "bed"))
    let refused = await model.elicit(form().id, .accept)
    XCTAssertFalse(refused)
    XCTAssertEqual(model.invalidField, "bed")
    XCTAssertFalse(model.failed)

    host.answer(Methods.ChatPromptsElicit.self, ChatPromptElicitResult(accepted: true))
    host.hold(Methods.ChatPromptsElicit.self)
    let values = [ChatElicitationValueDto(name: "bed", text: "North")]
    let first = Task { await model.elicit(form().id, .accept, values) }
    let held = await host.untilHeld(Methods.ChatPromptsElicit.self)
    XCTAssertTrue(held)
    XCTAssertNil(model.invalidField, "pressed again, the line goes")
    XCTAssertEqual(model.deciding, form().id)
    host.unhold(Methods.ChatPromptsElicit.self)
    let second = await model.elicit(form().id, .decline)
    XCTAssertFalse(second, "a second press while one is out sends nothing")
    host.release(Methods.ChatPromptsElicit.self)
    let took = await first.value
    XCTAssertTrue(took)
    XCTAssertEqual(
      host.params(Methods.ChatPromptsElicit.self),
      [
        ChatPromptElicitation(chatId: "chat-greenhouse", promptId: "live:5", action: .accept),
        ChatPromptElicitation(chatId: "chat-greenhouse", promptId: "live:5", action: .accept, values: values),
      ])
  }

  func testTheFieldAFormDidNotPassIsNotSaidForAnotherForm() async {
    changed(form())
    host.answer(Methods.ChatPromptsElicit.self, ChatPromptElicitResult(accepted: false, invalidField: "bed"))
    await model.elicit(form().id, .accept)
    XCTAssertEqual(model.invalidField, "bed")
    changed(form("live:6"))
    XCTAssertNil(model.invalidField)
  }

  func testAFormWaitingForItsConnectionSendsNothing() async {
    changed(form(reconnecting: true))
    let took = await model.elicit(form().id, .decline)
    XCTAssertFalse(took)
    XCTAssertEqual(host.count(Methods.ChatPromptsElicit.self), 0)
  }

  func testAFormsReplyOnceThePageShowsAnotherChatChangesNothingAndAFailureIsSaid() async {
    changed(form())
    host.answer(Methods.ChatPromptsElicit.self, ChatPromptElicitResult(accepted: false, invalidField: "bed"))
    host.hold(Methods.ChatPromptsElicit.self)
    let pressed = Task { await model.elicit(form().id, .accept) }
    let held = await host.untilHeld(Methods.ChatPromptsElicit.self)
    XCTAssertTrue(held)
    chatId = "chat-shed"
    host.release(Methods.ChatPromptsElicit.self)
    _ = await pressed.value
    chatId = "chat-greenhouse"
    XCTAssertNil(model.invalidField, "a reply for the chat left is not said here")

    host.fail(Methods.ChatPromptsElicit.self, .serverError)
    let failed = await model.elicit(form().id, .cancel)
    XCTAssertFalse(failed)
    XCTAssertTrue(model.failed)
  }

  func testAFormThatComesBackIsANewArrivalAndOneOfferedAgainInPlaceIsNot() async {
    changed(form())
    XCTAssertEqual(model.takeArrival(), .card(form()))
    let first = model.arrival
    // Paused and live again in place: the same arrival, what was typed stays.
    changed(form(reconnecting: true))
    XCTAssertEqual(model.takeArrival(), .none)
    changed(form())
    XCTAssertEqual(model.takeArrival(), .none)
    XCTAssertEqual(model.arrival, first)

    // The page shows another chat, then this one again: a new arrival, and
    // the card starts from the server's defaults.
    chatId = "chat-shed"
    XCTAssertEqual(model.takeArrival(), .none)
    chatId = "chat-greenhouse"
    XCTAssertEqual(model.takeArrival(), .card(form()))
    XCTAssertNotEqual(model.arrival, first)
  }

  func testTheFieldAFormDidNotPassBelongsToTheArrivalThatSentIt() async {
    changed(form())
    XCTAssertEqual(model.takeArrival(), .card(form()))
    host.answer(Methods.ChatPromptsElicit.self, ChatPromptElicitResult(accepted: false, invalidField: "bed"))
    await model.elicit(form().id, .accept)
    XCTAssertEqual(model.invalidField, "bed")
    // Paused and live again in place: the same arrival keeps it.
    changed(form(reconnecting: true))
    changed(form())
    XCTAssertEqual(model.takeArrival(), .none)
    XCTAssertEqual(model.invalidField, "bed")

    // The page shows another chat and comes back: a fresh draft, no line.
    chatId = "chat-shed"
    XCTAssertEqual(model.takeArrival(), .none)
    chatId = "chat-greenhouse"
    XCTAssertEqual(model.takeArrival(), .card(form()))
    XCTAssertNil(model.invalidField)

    // A reply still out while the page went away and came back says nothing
    // on the new arrival.
    host.hold(Methods.ChatPromptsElicit.self)
    let pressed = Task { await model.elicit(form().id, .accept) }
    let held = await host.untilHeld(Methods.ChatPromptsElicit.self)
    XCTAssertTrue(held)
    chatId = "chat-shed"
    XCTAssertEqual(model.takeArrival(), .none)
    chatId = "chat-greenhouse"
    XCTAssertEqual(model.takeArrival(), .card(form()))
    host.release(Methods.ChatPromptsElicit.self)
    _ = await pressed.value
    XCTAssertNil(model.invalidField)
  }
}
