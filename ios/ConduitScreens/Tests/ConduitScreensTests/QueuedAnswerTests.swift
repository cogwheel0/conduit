import ConduitProtocol
import ConduitStrings
import XCTest

@testable import ConduitScreens

/// An answer waiting in the offline outbox, drawn on the page: which of
/// Retry, Retry Without Reasoning Effort and Cancel it offers, what each
/// sends, and what a reply does once the page moved on.
@MainActor
final class QueuedAnswerTests: XCTestCase {
  private let host = FakeHost()

  private func accountChanged() {
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "b")), named: "accounts.changed")
  }

  func testTheButtonsFollowWhatTheAnswerWaitsFor() {
    let cases: [(String, QueuedCompletionDto, [QueuedAnswerAction])] = [
      ("waiting", QueuedCompletionDto(), [.retry, .cancel]),
      ("offline", QueuedCompletionDto(offline: true), [.retry, .cancel]),
      ("failed", QueuedCompletionDto(failed: true), [.retry, .cancel]),
      (
        "effort refused", QueuedCompletionDto(failed: true, reasoningEffortRejected: true),
        [.retry, .retryWithoutReasoningEffort, .cancel]
      ),
      ("parent gone", QueuedCompletionDto(failed: true, parentGone: true), [.cancel]),
      (
        "parent gone, effort refused",
        QueuedCompletionDto(failed: true, reasoningEffortRejected: true, parentGone: true), [.cancel]
      ),
    ]
    for (name, queued, offered) in cases {
      XCTAssertEqual(QueuedAnswerAction.offered(queued), offered, name)
    }
  }

  func testTheLineIsTheAppsWordsNeverTheRequestsError() {
    let words = TranscriptWords(ConduitStrings(languageTag: "en", preferredLanguages: []))
    let raw = "SyncTerminalException(400): Chat completion failed (400): reasoning_effort"
    let failed = words.queued(QueuedCompletionDto(failed: true, error: raw, reasoningEffortRejected: true))
    XCTAssertEqual(failed.title, "Send Failed")
    XCTAssertEqual(failed.line, "Retry the queued response or cancel it.")
    let unread = words.queued(QueuedCompletionDto(failed: true, errorType: "settingsUnread"))
    XCTAssertEqual(unread.title, "Send Failed")
    XCTAssertEqual(
      unread.line, "Couldn't read your settings on the server, so no answer was requested. Try again.")
    let waiting = words.queued(QueuedCompletionDto(errorType: "settingsUnread"))
    XCTAssertEqual(waiting.title, "Queued for Sending")
    XCTAssertEqual(waiting.line, unread.line)
    let unknown = words.queued(QueuedCompletionDto(failed: true, errorType: "laterOn"))
    XCTAssertEqual(unknown.line, "Retry the queued response or cancel it.")
    let offline = words.queued(QueuedCompletionDto(offline: true, error: raw))
    XCTAssertEqual(offline.title, "Queued Offline")
    XCTAssertEqual(offline.line, "This response will start when the server is reachable.")
    let gone = words.queued(QueuedCompletionDto(failed: true, error: raw, parentGone: true))
    XCTAssertEqual(gone.title, "Send Failed")
    XCTAssertNil(gone.line, "the line names Retry, which is not offered")
    // Waiting on a server set to Always: the line says why; a failed one
    // keeps its own.
    let always = words.queued(QueuedCompletionDto(offline: true, alwaysRefused: "off"))
    XCTAssertEqual(always.title, "Queued Offline")
    XCTAssertEqual(always.line, "This server is set to always use Tailscale, and Tailscale isn't connected.")
    let notInBuild = words.queued(QueuedCompletionDto(alwaysRefused: "notInBuild"))
    XCTAssertEqual(
      notInBuild.line, "This server is set to always use Tailscale, which isn't included in this build.")
    let failedAlways = words.queued(QueuedCompletionDto(failed: true, alwaysRefused: "off"))
    XCTAssertEqual(failedAlways.line, "Retry the queued response or cancel it.")
  }

  /// The core's shared cases for what the card says.
  func testTheCoresSharedCardCases() throws {
    let url = TranscriptGroupingTests.fixture.deletingLastPathComponent()
      .appendingPathComponent("queued_card.json")
    let file = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    let strings = ConduitStrings(languageTag: "en", preferredLanguages: [])
    let titles = [
      "failed": strings.chatQueuedFailedTitle, "offline": strings.chatQueuedOfflineTitle,
      "pending": strings.chatQueuedPendingTitle,
    ]
    let lines = [
      "tailscaleNotInBuild": strings.tailscaleAlwaysNotInBuild,
      "tailscaleNoRoute": strings.tailscaleAlwaysNoRoute,
      "tailscaleNotAllowed": strings.tailscaleNotAllowed,
      "tailscaleNotConnected": strings.tailscaleAlwaysNotConnected,
      "savedServersUnread": strings.savedServersUnread,
      "settingsUnread": strings.settingsUnread, "httpsOnly": strings.serverTakesHttpsOnly,
      "proxySignIn": strings.proxySignInEnded,
      "failed": strings.chatQueuedFailedMessage,
      "offline": strings.chatQueuedOfflineMessage, "pending": strings.chatQueuedPendingMessage,
    ]
    let cases = file["cases"] as! [[String: Any]]
    for testCase in cases + (file["httpsOnlyCases"] as! [[String: Any]]) {
      let name = testCase["name"] as! String
      let waits = testCase["waits"] as! [String: Any]
      let expected = testCase["expected"] as! [String: String]
      let card = TranscriptWords(strings).queued(
        QueuedCompletionDto(
          failed: waits["failed"] as? Bool ?? false, offline: waits["offline"] as? Bool ?? false,
          // In the order the host asks them.
          errorType: [
            ("proxyAsks", "proxySignIn"), ("settingsUnread", "settingsUnread"), ("httpsOnly", "httpsOnly"),
          ]
          .first { waits[$0.0] as? Bool == true }?.1,
          parentGone: waits["parentGone"] as? Bool ?? false, alwaysRefused: waits["alwaysRefused"] as? String))
      XCTAssertEqual(card.title, try XCTUnwrap(titles[expected["title"]!], name), name)
      if expected["line"] == "none" {
        XCTAssertNil(card.line, name)
      } else {
        XCTAssertEqual(card.line, try XCTUnwrap(lines[expected["line"]!], name), name)
      }
    }
  }

  func testEachButtonSendsItsCall() async {
    let actions = QueuedAnswerActions(client: host) { ("c1", 1) }
    host.answer(Methods.TurnsRetryQueued.self, RetryQueuedResult(), RetryQueuedResult())
    host.answer(Methods.TurnsRemoveQueued.self, OkResult(ok: true))
    _ = await actions.run(.retry, "a1")
    _ = await actions.run(.retryWithoutReasoningEffort, "a1")
    _ = await actions.run(.cancel, "a1")
    XCTAssertEqual(
      host.params(Methods.TurnsRetryQueued.self),
      [
        QueuedTurnRef(chatId: "c1", messageId: "a1"),
        QueuedTurnRef(chatId: "c1", messageId: "a1", withoutReasoningEffort: true),
      ])
    XCTAssertEqual(host.params(Methods.TurnsRemoveQueued.self), [QueuedTurnRef(chatId: "c1", messageId: "a1")])
  }

  func testAnEffortLeftSetIsSaid() async {
    let actions = QueuedAnswerActions(client: host) { ("c1", 1) }
    host.answer(Methods.TurnsRetryQueued.self, RetryQueuedResult(effortCleared: false))
    let outcome = await actions.run(.retryWithoutReasoningEffort, "a1")
    XCTAssertEqual(outcome, .effortNotCleared)
  }

  func testARefusalIsSaidForTheSameChat() async {
    let actions = QueuedAnswerActions(client: host) { ("c1", 1) }
    host.fail(Methods.TurnsRemoveQueued.self, .internal)
    let outcome = await actions.run(.cancel, "a1")
    XCTAssertEqual(outcome, .failed)
  }

  func testAnAnswerThatAlreadyWentSaysNothing() async {
    let actions = QueuedAnswerActions(client: host) { ("c1", 1) }
    host.fail(Methods.TurnsRetryQueued.self, .notFound)
    let outcome = await actions.run(.retry, "a1")
    XCTAssertEqual(outcome, .ignored)
  }

  func testASecondTapWhileOneIsOutSendsNothing() async {
    let actions = QueuedAnswerActions(client: host) { ("c1", 1) }
    host.answer(Methods.TurnsRetryQueued.self, RetryQueuedResult())
    host.answer(Methods.TurnsRemoveQueued.self, OkResult(ok: true))
    host.hold(Methods.TurnsRetryQueued.self)
    let first = Task { await actions.run(.retry, "a1") }
    _ = await host.untilHeld(Methods.TurnsRetryQueued.self)
    XCTAssertTrue(actions.isBusy("a1"))
    let again = await actions.run(.retry, "a1")
    let cancel = await actions.run(.cancel, "a1")
    XCTAssertEqual(again, .ignored)
    XCTAssertEqual(cancel, .ignored)
    host.release(Methods.TurnsRetryQueued.self)
    let outcome = await first.value
    XCTAssertEqual(outcome, .done)
    XCTAssertEqual(host.count(Methods.TurnsRetryQueued.self), 1)
    XCTAssertEqual(host.count(Methods.TurnsRemoveQueued.self), 0)
    XCTAssertFalse(actions.isBusy("a1"), "the buttons come back once the reply is in")
  }

  /// Whatever shows the answer when its call ends is told, whichever view
  /// started it: one that scrolled away and back is drawn again, enabled.
  func testTheEndOfACallIsToldForTheAnswerWhateverShowsItNow() async {
    let actions = QueuedAnswerActions(client: host) { ("c1", 1) }
    var told: [(String, Bool)] = []
    actions.onBusy = { told.append(($0, actions.isBusy($0))) }
    host.fail(Methods.TurnsRetryQueued.self, .internal)
    host.hold(Methods.TurnsRetryQueued.self)
    let retrying = Task { await actions.run(.retry, "a1") }
    _ = await host.untilHeld(Methods.TurnsRetryQueued.self)
    XCTAssertEqual(told.map(\.0), ["a1"])
    XCTAssertEqual(told.map(\.1), [true])
    host.release(Methods.TurnsRetryQueued.self)
    _ = await retrying.value
    XCTAssertEqual(told.map(\.0), ["a1", "a1"])
    XCTAssertEqual(told.map(\.1), [true, false], "a refused call leaves the answer as it was: only this redraws it")
  }

  func testAReplyAfterAnotherChatOpenedSaysNothing() async {
    var shown: (chatId: String?, conversation: Int) = ("c1", 1)
    let actions = QueuedAnswerActions(client: host) { shown }
    host.answer(Methods.TurnsRetryQueued.self, RetryQueuedResult(effortCleared: false))
    host.hold(Methods.TurnsRetryQueued.self)
    let retrying = Task { await actions.run(.retryWithoutReasoningEffort, "a1") }
    _ = await host.untilHeld(Methods.TurnsRetryQueued.self)
    shown = ("c2", 2)
    host.release(Methods.TurnsRetryQueued.self)
    let outcome = await retrying.value
    XCTAssertEqual(outcome, .ignored)
  }

  func testARefusalAfterTheAccountChangedSaysNothing() async {
    let actions = QueuedAnswerActions(client: host) { ("c1", 1) }
    host.fail(Methods.TurnsRemoveQueued.self, .internal)
    host.hold(Methods.TurnsRemoveQueued.self)
    let removing = Task { await actions.run(.cancel, "a1") }
    _ = await host.untilHeld(Methods.TurnsRemoveQueued.self)
    accountChanged()
    host.release(Methods.TurnsRemoveQueued.self)
    let outcome = await removing.value
    XCTAssertEqual(outcome, .ignored)
  }

  func testNothingIsSentWithoutAChat() async {
    let actions = QueuedAnswerActions(client: host) { (nil, 0) }
    let outcome = await actions.run(.retry, "a1")
    XCTAssertEqual(outcome, .ignored)
    XCTAssertEqual(host.count(Methods.TurnsRetryQueued.self), 0)
  }

  // MARK: The answer the page followed

  private func settle() async {
    for _ in 0..<50 { await Task.yield() }
  }

  /// An answer handed to the offline queue is drawn from the stored copy,
  /// which shows it waiting. Once Cancel takes it away, the question stands
  /// alone, as on Flutter's page: no empty answer with its bar is left.
  func testACancelledQueuedAnswerLeavesTheQuestionAlone() async {
    let chat = "chat-pond"
    let question = TranscriptModelTests.question("q1", "And frogs?")
    var waiting = TranscriptModelTests.answer("a1", "", streaming: true, blocks: [])
    waiting.queued = QueuedCompletionDto(offline: true)
    host.answer(Methods.EventsSubscribe.self, EventSubscription())
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: chat))
    host.answer(Methods.ChatsGet.self, TranscriptModelTests.chat(chat, [question]))
    let model = TranscriptModel(client: host, sleep: { _ in })
    await model.start()
    await settle()

    host.answer(Methods.ChatsGet.self, TranscriptModelTests.chat(chat, [question, waiting]))
    host.send(.turnStarted(TurnStarted(chatId: chat, messageId: "a1", model: "tide-model")), named: "turn.started")
    host.send(
      .turnFinished(TurnFinished(chatId: chat, messageId: "a1", ok: true, queued: true)), named: "turn.finished")
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1"])
    XCTAssertEqual(model.rows.last?.parts, [.queued(QueuedCompletionDto(offline: true))])

    host.answer(Methods.ChatsGet.self, TranscriptModelTests.chat(chat, [question]))
    host.send(.chatsChanged(ChatsChanged(chatId: chat)), named: "chats.changed")
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["q1"])
  }

  /// #2244: a message behind the reply being written is cancelled. It goes at
  /// once, not with that reply's end, whose text so far stays.
  func testAMessageCancelledBehindARunningReplyLeavesAtOnce() async {
    let chat = "chat-pond"
    let before = [
      TranscriptModelTests.question("q1", "And frogs?"), TranscriptModelTests.answer("a1", "", streaming: true, blocks: []),
      TranscriptModelTests.question("q2", "And newts?"),
    ]
    var waiting = TranscriptModelTests.answer("a2", "", streaming: true, blocks: [])
    waiting.queued = QueuedCompletionDto(offline: false)
    host.answer(Methods.EventsSubscribe.self, EventSubscription())
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: chat))
    host.answer(Methods.ChatsGet.self, TranscriptModelTests.chat(chat, before + [waiting]))
    let model = TranscriptModel(client: host, sleep: { _ in })
    await model.start()
    await settle()
    host.send(.turnStarted(TurnStarted(chatId: chat, messageId: "a1", model: "tide-model")), named: "turn.started")
    host.send(
      .turnDelta(TurnDelta(chatId: chat, messageId: "a1", text: "", append: TextAppend(offset: 0, text: "Frogs croak"))), named: "turn.delta")
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1", "q2", "a2"])

    host.answer(Methods.ChatsGet.self, TranscriptModelTests.chat(chat, before))
    host.send(.chatsChanged(ChatsChanged(chatId: chat)), named: "chats.changed")
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1", "q2"])
    XCTAssertEqual(model.rows[1].parts, [.markdown("Frogs croak")])
    XCTAssertTrue(model.answering)

    // The reply goes on where it was.
    host.send(
      .turnDelta(TurnDelta(chatId: chat, messageId: "a1", text: "", append: TextAppend(offset: 11, text: " at dusk"))), named: "turn.delta")
    await settle()
    XCTAssertEqual(model.rows[1].parts, [.markdown("Frogs croak at dusk")])
  }

  /// The reply has ended here and is not read back yet, and another waits:
  /// the host would refuse Regenerate.
  func testAReplyThatEndedIsNotRegeneratedWhileAnotherWaits() async {
    let chat = "chat-pond"
    var waiting = TranscriptModelTests.answer("a2", "", streaming: true, blocks: [])
    waiting.queued = QueuedCompletionDto(offline: false)
    host.answer(Methods.EventsSubscribe.self, EventSubscription())
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: chat))
    host.answer(
      Methods.ChatsGet.self,
      TranscriptModelTests.chat(
        chat,
        [
          TranscriptModelTests.question("q1", "And frogs?"),
          TranscriptModelTests.answer("a1", "", streaming: true, blocks: []),
          TranscriptModelTests.question("q2", "And newts?"), waiting,
        ]))
    let model = TranscriptModel(client: host, sleep: { _ in })
    await model.start()
    host.send(.turnStarted(TurnStarted(chatId: chat, messageId: "a1", model: "tide-model")), named: "turn.started")
    await settle()
    host.fail(Methods.ChatsGet.self, .internal)
    host.send(
      .turnCompleted(TurnCompleted(chatId: chat, messageId: "a1", text: "Frogs croak.")), named: "turn.completed")
    await settle()
    XCTAssertTrue(model.rows[1].finished)
    XCTAssertEqual(model.rows[1].regenerate, .offered(enabled: false, retry: false))
  }
}
