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
    let offline = words.queued(QueuedCompletionDto(offline: true, error: raw))
    XCTAssertEqual(offline.title, "Queued Offline")
    XCTAssertEqual(offline.line, "This response will start when the server is reachable.")
    let gone = words.queued(QueuedCompletionDto(failed: true, error: raw, parentGone: true))
    XCTAssertEqual(gone.title, "Send Failed")
    XCTAssertNil(gone.line, "the line names Retry, which is not offered")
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
}
