import ConduitProtocol
import ConduitStrings
import XCTest

@testable import ConduitScreens

/// The question before what a temporary chat told a Direct or Apple model goes
/// to the account's server: what it says, and what a yes sends.
@MainActor
final class ChatEarlierMessagesTests: XCTestCase {
  private let host = FakeHost()
  private let english = ConduitStrings(languageTag: "en", preferredLanguages: [])
  private let refusal = RpcError(
    code: .conflict,
    args: ["reason": "earlierMessagesNotSent", "agreement": "yes-to-this", "server": "Home", "model": "Harbor"])

  private func earlier(_ more: [String: String] = [:]) throws -> EarlierMessages {
    try XCTUnwrap(EarlierMessages(args: refusal.args.merging(more) { $1 }))
  }

  func testItNamesTheServerAndTheModelAndWhatStays() throws {
    let plain = try earlier()
    XCTAssertEqual(plain.title(english), english.earlierMessagesTitle(server: "Home"))
    XCTAssertEqual(
      plain.message(english),
      "\(english.earlierMessagesMessage(model: "Harbor", server: "Home")) \(english.earlierMessagesStaysTemporary)")
    let other = try earlier(["serverHost": "home.example.test", "documents": "true", "onlyTemporary": "true"])
    XCTAssertEqual(other.title(english), english.earlierMessagesTitle(server: "Home (home.example.test)"))
    XCTAssertEqual(
      other.message(english),
      "\(english.earlierMessagesMessage(model: "Harbor", server: "Home (home.example.test)")) "
        + english.earlierMessagesDocuments)
    XCTAssertNil(EarlierMessages(args: ["reason": "generating"]))
  }

  func testARefusedSendLeavesNoRowAndGivesItsWordsBackAndAYesSendsThemAgain() async throws {
    host.answer(Methods.EventsSubscribe.self, EventSubscription())
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "local:tide"))
    host.answer(Methods.ChatsGet.self, TranscriptModelTests.chat("local:tide", []))
    let model = TranscriptModel(client: host, sleep: { _ in })
    await model.start()
    host.answers[Methods.TurnsSend.name] = [.failure(refusal)]
    var asked: EarlierMessages?
    do {
      try await model.send("Low tide?", typed: "Low tide?")
      XCTFail("refused")
    } catch {
      let reason = NotSent(error)
      if case .earlierMessages(let earlier) = reason { asked = earlier }
      XCTAssertEqual(
        SendRecovery.textBack(reason, typed: "Low tide?", words: "Low tide?", sameConversation: true), "Low tide?")
      XCTAssertNil(
        SendRecovery.textBack(reason, typed: nil, words: "Low tide?", sameConversation: true),
        "a follow-up was never typed")
    }
    XCTAssertEqual(asked?.agreement, "yes-to-this")
    XCTAssertEqual(model.rows.count, 0)

    host.answer(
      Methods.TurnsSend.self,
      SendTurnAccepted(chatId: "local:moon", userMessageId: "q1", assistantMessageId: "a1"))
    try await model.send("Low tide?", typed: "Low tide?", agreed: asked?.agreement)
    XCTAssertEqual(host.params(Methods.TurnsSend.self).map(\.earlierMessages), [nil, "yes-to-this"])
    XCTAssertEqual(model.rows.map(\.parts), [[.plain("Low tide?")]])

    // The page holds that question at its top; one refused next is not it.
    let held = model.sentQuestionId
    XCTAssertNotNil(held)
    host.answers[Methods.TurnsSend.name] = [.failure(refusal)]
    _ = try? await model.send("And high tide?", typed: "And high tide?")
    XCTAssertEqual(model.sentQuestionId, held)
  }

  func testAnAccountThatMayNotHaveTheChatIsToldSoAndNotAsked() async {
    let refusal = RpcError(code: .unsupported, args: ["reason": "temporaryChatCannotGoOn"])
    let words = TranscriptWords(english)
    XCTAssertEqual(words.refusal(NotSent(refusal)), english.temporaryChatCannotGoOn)
    XCTAssertEqual(
      SendRecovery.textBack(NotSent(refusal), typed: "Low tide?", words: "Low tide?", sameConversation: true),
      "Low tide?")
    XCTAssertEqual(words.queueRefusal(args: refusal.args, text: "Not sent."), english.temporaryChatCannotGoOn)
    let queue = ChatQueueModel(client: host, current: { ("local:tide", 1) }) { _ in }
    host.answers[Methods.QueueRetry.name] = [.failure(refusal)]
    let outcome = await queue.retry()
    XCTAssertEqual(outcome, .cannotGoOn)
    XCTAssertTrue(outcome.isFailure)
  }

  func testAWaitingMessageAsksOnItsSendAndGoesAfterAYes() async throws {
    let queue = ChatQueueModel(client: host, current: { ("local:tide", 1) }) { _ in }
    host.answers[Methods.QueueRetry.name] = [.failure(refusal)]
    let outcome = await queue.retry()
    XCTAssertEqual(outcome, .ask(try earlier()))
    XCTAssertFalse(outcome.isFailure, "it is asked, not said")
    XCTAssertEqual(
      TranscriptWords(english).queueRefusal(args: refusal.args, text: "Not sent."),
      english.earlierMessagesMessage(model: "Harbor", server: "Home"), "why it waits")
    host.answer(Methods.QueueRetry.self, QueueState(chatId: "local:moon"))
    _ = await queue.retry(agreed: "yes-to-this")
    _ = await queue.retry(agreed: "yes-to-this", draftId: "d2")
    XCTAssertEqual(
      host.params(Methods.QueueRetry.self),
      [
        QueueRetry(id: "local:tide"), QueueRetry(id: "local:tide", earlierMessages: "yes-to-this"),
        QueueRetry(id: "local:tide", earlierMessages: "yes-to-this", draftId: "d2"),
      ])
  }
}
