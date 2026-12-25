import ConduitProtocol
import ConduitStrings
import XCTest

@testable import ConduitScreens

/// The page's queue: read once its subscription names the chat, followed on
/// `queue.changed`, and every call it sends, each for the page's owner when
/// it began.
@MainActor
final class ChatQueueTests: XCTestCase {
  private let host = FakeHost()
  private var shown: (chatId: String?, conversation: Int) = ("c1", 1)

  private func model(clock: TestClock? = nil) -> ChatQueueModel {
    ChatQueueModel(client: host, current: { [unowned self] in self.shown }) { _ in
      if let clock { await clock.sleep() }
    }
  }

  private func settle() async {
    for _ in 0..<50 { await Task.yield() }
  }

  /// Waits for a call of `method` to be held, and fails (letting a late one
  /// through) when none comes.
  private func untilHeld<M: ConduitMethod>(
    _ method: M.Type, file: StaticString = #filePath, line: UInt = #line
  ) async {
    guard await host.untilHeld(method) else {
      host.unhold(method)
      return XCTFail("\(M.name) was never called", file: file, line: line)
    }
  }

  private func changed(_ state: QueueState) {
    host.send(.queueChanged(state), named: "queue.changed")
  }

  private func accountChanged() {
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "b")), named: "accounts.changed")
  }

  private let draft = QueuedDraftDto(
    id: "d1", text: "Also rivers",
    attachments: [QueuedAttachmentDto(key: "k1", name: "lake.png", image: true)])
  private var queued: QueueState {
    QueueState(chatId: "c1", drafts: [draft], sendNowOffered: true, offer: true, answering: true, stop: true)
  }

  // MARK: Following

  func testTheQueueIsReadOnlyOnceTheSubscriptionNamesTheChat() async {
    host.answer(Methods.EventsSubscribe.self, EventSubscription())
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "c1"))
    host.answer(Methods.ChatsGet.self, TranscriptModelTests.chat("c1", []))
    host.answer(Methods.QueueGet.self, queued)
    host.hold(Methods.EventsSubscribe.self)
    let transcript = TranscriptModel(client: host, sleep: { _ in })
    let queue = ChatQueueModel(client: host) { (transcript.chatId, transcript.conversation) }
    transcript.onSubscribed = { Task { await queue.refresh() } }
    let starting = Task { await transcript.start() }
    await untilHeld(Methods.EventsSubscribe.self)
    XCTAssertEqual(host.count(Methods.QueueGet.self), 0, "nothing is read before the chat is subscribed")
    host.release(Methods.EventsSubscribe.self)
    await starting.value
    await settle()
    XCTAssertEqual(host.params(Methods.QueueGet.self), [ChatRef(id: "c1")])
    XCTAssertEqual(queue.state, queued)
  }

  func testAChangeForAnotherChatIsNotThisOnes() async {
    let queue = model()
    changed(QueueState(chatId: "c2", drafts: [draft]))
    XCTAssertNil(queue.state)
    changed(queued)
    XCTAssertEqual(queue.state, queued)
  }

  /// A new chat's server id: the queue under the old id is not shown, and
  /// the one under the new id is read (once subscribed) and followed.
  func testARemapFollowsTheNewId() async {
    let queue = model()
    changed(queued)
    shown = ("c1-server", 1)
    XCTAssertNil(queue.state, "the old id's queue is not the chat's any more")
    var moved = queued
    moved.chatId = "c1-server"
    host.answer(Methods.QueueGet.self, moved)
    await queue.refresh()
    XCTAssertEqual(host.params(Methods.QueueGet.self), [ChatRef(id: "c1-server")])
    XCTAssertEqual(queue.state, moved)
  }

  func testAReadOlderThanAChangeIsDropped() async {
    let queue = model()
    host.answer(Methods.QueueGet.self, QueueState(chatId: "c1"))
    host.hold(Methods.QueueGet.self)
    let reading = Task { await queue.refresh() }
    await untilHeld(Methods.QueueGet.self)
    changed(queued)
    host.release(Methods.QueueGet.self)
    await reading.value
    XCTAssertEqual(queue.state, queued)
  }

  func testAnotherConversationOrAccountShowsNothingOfTheLastOnes() {
    let queue = model()
    changed(queued)
    shown = ("c1", 2)
    XCTAssertNil(queue.state, "the chat opened again is read again")
    shown = ("c1", 1)
    changed(queued)
    accountChanged()
    XCTAssertNil(queue.state)
  }

  // MARK: Words

  func testQueueSendsTheWordsWithTheWholeTrayShown() async {
    let queue = model()
    var reply = queued
    reply.firstInSession = true
    host.answer(Methods.QueueAdd.self, reply)
    let outcome = await queue.add("Also rivers", tray: ["file:/tmp/lake.png", "context:w1"])
    XCTAssertEqual(outcome, .queued(firstInSession: true))
    XCTAssertEqual(
      host.params(Methods.QueueAdd.self),
      [
        QueueAdd(
          chatId: "c1", text: "Also rivers", openChat: true, shownTray: ["file:/tmp/lake.png", "context:w1"])
      ])
    XCTAssertEqual(queue.state?.drafts, [draft])
  }

  func testAQueueRefusedSaysWhyForTheSameOwnerOnly() async {
    let queue = model()
    host.answers[Methods.QueueAdd.name] = [
      .failure(RpcError(code: .conflict, args: ["reason": "trayChanged"])),
      .failure(RpcError(code: .conflict)),
    ]
    let changedTray = await queue.add("Also rivers", tray: [])
    XCTAssertEqual(changedTray, .refused(.trayChanged))
    host.hold(Methods.QueueAdd.self)
    let ended = Task { await queue.add("Also rivers", tray: []) }
    await untilHeld(Methods.QueueAdd.self)
    shown = ("c2", 2)
    host.release(Methods.QueueAdd.self)
    let outcome = await ended.value
    XCTAssertEqual(outcome, .ignored, "another chat shows: its field is not this one's")
  }

  /// Queue, Steer and Send Next share one call at a time: a second press
  /// while one is out sends nothing.
  func testASecondPressWhileWordsAreOutSendsNothing() async {
    let queue = model()
    host.answer(Methods.QueueAdd.self, queued)
    host.answer(Methods.TurnsSteer.self, SteerResult(accepted: true))
    host.hold(Methods.QueueAdd.self)
    let first = Task { await queue.add("Also rivers", tray: []) }
    await untilHeld(Methods.QueueAdd.self)
    XCTAssertTrue(queue.isBusy("words"))
    let again = await queue.add("Also rivers", tray: [])
    let steer = await queue.steer("Also rivers", steer: true)
    XCTAssertEqual(again, .ignored)
    XCTAssertEqual(steer, .ignored)
    host.release(Methods.QueueAdd.self)
    _ = await first.value
    XCTAssertEqual(host.count(Methods.QueueAdd.self), 1)
    XCTAssertEqual(host.count(Methods.TurnsSteer.self), 0)
    XCTAssertFalse(queue.isBusy("words"))
  }

  func testSteerAndSendNextSendTheirTurn() async {
    let queue = model()
    host.answer(
      Methods.TurnsSteer.self, SteerResult(accepted: true), SteerResult(accepted: false, uncertain: true),
      SteerResult(accepted: false))
    let steered = await queue.steer("Use metric", steer: true)
    let next = await queue.steer("Then summarize", steer: false)
    let refused = await queue.steer("Then summarize", steer: false)
    XCTAssertEqual([steered, next, refused], [.done, .uncertain, .refused])
    XCTAssertEqual(
      host.params(Methods.TurnsSteer.self),
      [
        SteerTurn(chatId: "c1", text: "Use metric", steer: true),
        SteerTurn(chatId: "c1", text: "Then summarize", steer: false),
        SteerTurn(chatId: "c1", text: "Then summarize", steer: false),
      ])
  }

  func testASteerAnsweredOnceTheAccountChangedIsIgnored() async {
    let queue = model()
    host.answer(Methods.TurnsSteer.self, SteerResult(accepted: false, uncertain: true))
    host.hold(Methods.TurnsSteer.self)
    let steering = Task { await queue.steer("Use metric", steer: true) }
    await untilHeld(Methods.TurnsSteer.self)
    accountChanged()
    host.release(Methods.TurnsSteer.self)
    let outcome = await steering.value
    XCTAssertEqual(outcome, .ignored)
  }

  // MARK: The sheet

  func testEachSheetActionSendsItsCall() async {
    let queue = model()
    changed(queued)
    host.answer(Methods.QueueEdit.self, queued)
    host.answer(Methods.QueueRemoveFile.self, queued)
    host.answer(Methods.QueueRetry.self, queued)
    host.answer(Methods.QueueSendNow.self, QueueSendNowResult(outcome: "admitted", queue: QueueState(chatId: "c1")))
    let edited = await queue.edit("d1", text: "And hills")
    let removedFile = await queue.removeFile("d1", key: "k1")
    let retried = await queue.retry()
    let sent = await queue.sendNow("d1")
    XCTAssertEqual([edited, removedFile, retried], [.done, .done, .done])
    XCTAssertEqual(sent, .admitted)
    XCTAssertEqual(host.params(Methods.QueueEdit.self), [QueueEdit(chatId: "c1", draftId: "d1", text: "And hills")])
    XCTAssertEqual(host.params(Methods.QueueRemoveFile.self), [QueueFileRef(chatId: "c1", draftId: "d1", key: "k1")])
    XCTAssertEqual(host.params(Methods.QueueRetry.self), [QueueRetry(id: "c1")])
    XCTAssertEqual(host.params(Methods.QueueSendNow.self), [QueueDraftRef(chatId: "c1", draftId: "d1")])
    XCTAssertEqual(queue.state?.drafts, [], "Stop & Send's reply is the queue now")
  }

  func testSendNowSaysWhatHeldIt() async {
    let queue = model()
    let empty = QueueState(chatId: "c1")
    host.answer(
      Methods.QueueSendNow.self,
      QueueSendNowResult(outcome: "blockedByUpload", queue: empty),
      QueueSendNowResult(outcome: "stopFailed", queue: empty),
      QueueSendNowResult(outcome: "admissionFailed", queue: empty),
      QueueSendNowResult(outcome: "changed", queue: empty))
    var outcomes: [ChatQueueModel.SendNowOutcome] = []
    for _ in 0..<4 { outcomes.append(await queue.sendNow("d1")) }
    XCTAssertEqual(outcomes, [.waitingForUpload, .stopFailed, .sendFailed, .nothing])
    host.refuse(Methods.QueueSendNow.self)
    let refused = await queue.sendNow("d1")
    XCTAssertEqual(refused, .refused(.notConnected))
  }

  func testAnEditOfAMessageAlreadySendingIsAConflict() async {
    let queue = model()
    host.fail(Methods.QueueEdit.self, .conflict)
    let outcome = await queue.edit("d1", text: "And hills")
    XCTAssertEqual(outcome, .conflict)
    host.fail(Methods.QueueRemove.self, .notFound)
    let gone = await queue.remove(draft)
    XCTAssertEqual(gone, .ignored, "its chat's queue went with the answer: nothing to say")
    host.refuse(Methods.QueueEdit.self)
    host.refuse(Methods.QueueRemove.self, reason: "notInBuild")
    let refused = [await queue.edit("d1", text: "And hills"), await queue.remove(draft)]
    XCTAssertEqual(refused, [.refused(.notConnected), .refused(.notInBuild)])
  }

  /// Delete offers Undo for five seconds, which puts the message back
  /// (`queue.restore`); Undo goes when used, and when the time is up.
  func testUndoPutsARemovedMessageBackUntilItsTimeIsUp() async {
    let clock = TestClock()
    let queue = model(clock: clock)
    changed(queued)
    host.answer(Methods.QueueRemove.self, QueueState(chatId: "c1"))
    host.answer(Methods.QueueRestore.self, queued)
    _ = await queue.remove(draft)
    XCTAssertEqual(queue.removed.map(\.draft.id), ["d1"])
    let restored = await queue.restore("d1")
    XCTAssertEqual(restored, .done)
    XCTAssertEqual(host.params(Methods.QueueRestore.self), [QueueDraftRef(chatId: "c1", draftId: "d1")])
    XCTAssertEqual(queue.removed.map(\.draft.id), [])
    XCTAssertEqual(queue.state?.drafts, [draft])

    _ = await queue.remove(draft)
    XCTAssertEqual(queue.removed.map(\.draft.id), ["d1"])
    await settle()
    clock.advance()
    await settle()
    XCTAssertEqual(queue.removed.map(\.draft.id), [], "five seconds on, Undo is gone")
    let late = await queue.restore("d1")
    XCTAssertEqual(late, .ignored)
    XCTAssertEqual(host.count(Methods.QueueRestore.self), 1)
  }

  /// The sheet closes when the model has nothing to show: removing a
  /// queue's only message must leave Undo to show at every step, also when
  /// the change is told before the call answers.
  func testRemovingTheOnlyMessageAlwaysLeavesUndoToShow() async {
    let clock = TestClock()
    let queue = model(clock: clock)
    changed(queued)
    var shows: [Bool] = []
    queue.onChange = { shows.append(queue.shows) }
    host.answer(Methods.QueueRemove.self, QueueState(chatId: "c1"))
    host.hold(Methods.QueueRemove.self)
    let removing = Task { await queue.remove(self.draft) }
    await untilHeld(Methods.QueueRemove.self)
    changed(QueueState(chatId: "c1"))
    host.release(Methods.QueueRemove.self)
    _ = await removing.value
    XCTAssertFalse(shows.contains(false), "the sheet never saw an empty queue without Undo")
    XCTAssertEqual(queue.removed.map(\.draft.id), ["d1"])
    await settle()
    clock.advance()
    await settle()
    XCTAssertFalse(queue.shows, "Undo's time is up: nothing is left to show")
  }

  /// `accounts.changed` also comes when an account other than the open one
  /// is removed: the same chat's queue is read again.
  func testAnAccountsChangeReadsTheShownChatsQueueAgain() async {
    let queue = model()
    changed(queued)
    host.answer(Methods.QueueGet.self, queued)
    accountChanged()
    XCTAssertNil(queue.state)
    await settle()
    XCTAssertEqual(host.params(Methods.QueueGet.self), [ChatRef(id: "c1")])
    XCTAssertEqual(queue.state, queued)
  }


  /// Words go to the chat they were typed in: a press whose chat is no
  /// longer the one shown sends nothing.
  func testWordsPressedInAChatNoLongerShownAreNotSent() async {
    let queue = model()
    host.answer(Methods.QueueAdd.self, queued)
    host.answer(Methods.TurnsSteer.self, SteerResult(accepted: true))
    let pressed = shown
    shown = ("c2", 2)
    let added = await queue.add("Also rivers", tray: [], shown: pressed)
    let steered = await queue.steer("use metric units", steer: true, shown: pressed)
    XCTAssertEqual(added, .ignored)
    XCTAssertEqual(steered, .ignored)
    XCTAssertEqual(host.count(Methods.QueueAdd.self) + host.count(Methods.TurnsSteer.self), 0)
  }

  /// A read begun under a chat's old id, answered after the id changed and
  /// the new id's read, is not the shown chat's: no `queue.changed` comes
  /// between, so only the chat check drops it.
  func testAReadForAnIdTheChatNoLongerHasIsDropped() async {
    let queue = model()
    let renamed = QueueState(chatId: "c9", drafts: [draft], offer: true)
    host.answer(Methods.QueueGet.self, queued, renamed)
    host.hold(Methods.QueueGet.self)
    let old = Task { await queue.refresh() }
    await untilHeld(Methods.QueueGet.self)
    shown = ("c9", 1)
    host.unhold(Methods.QueueGet.self)
    await queue.refresh()
    XCTAssertEqual(queue.state, renamed)
    host.release(Methods.QueueGet.self)
    await old.value
    XCTAssertEqual(queue.state, renamed, "the old id's read came last and was dropped")
  }

  /// A message removed, put back and removed again has its own five
  /// seconds: the first removal's time does not end the second's Undo. Undo
  /// that did not reach the services stays, to press again.
  func testEachRemovalHasItsOwnUndo() async {
    let clock = TestClock()
    let queue = model(clock: clock)
    changed(queued)
    host.answer(Methods.QueueRemove.self, QueueState(chatId: "c1"))
    host.answer(Methods.QueueRestore.self, queued)
    _ = await queue.remove(draft)
    _ = await queue.restore("d1")
    _ = await queue.remove(draft)
    await settle()
    XCTAssertEqual(clock.sleeping, 2)
    clock.advanceOldest()
    await settle()
    XCTAssertEqual(queue.removed.map(\.draft.id), ["d1"], "the first removal's time is not the second's")
    host.fail(Methods.QueueRestore.self, .timeout)
    let failed = await queue.restore("d1")
    XCTAssertEqual(failed, .failed)
    XCTAssertEqual(queue.removed.map(\.draft.id), ["d1"], "Undo stays after a call that failed")
    host.refuse(Methods.QueueRestore.self)
    let refused = await queue.restore("d1")
    XCTAssertEqual(refused, .refused(.notConnected))
    XCTAssertEqual(queue.removed.map(\.draft.id), ["d1"], "and after one Always refused")
    clock.advanceOldest()
    await settle()
    XCTAssertEqual(queue.removed.map(\.draft.id), [])
  }


  func testAMessageWithAFileStillUploadingOffersNoUndo() async {
    let queue = model()
    var uploading = draft
    uploading.attachments[0].status = .uploading
    host.answer(Methods.QueueRemove.self, QueueState(chatId: "c1"))
    _ = await queue.remove(uploading)
    XCTAssertEqual(queue.removed.map(\.draft.id), [], "an upload is never resumed")
  }

  func testUndoIsTheChatsOwn() async {
    let queue = model()
    host.answer(Methods.QueueRemove.self, QueueState(chatId: "c1"))
    _ = await queue.remove(draft)
    shown = ("c2", 2)
    XCTAssertEqual(queue.removed.map(\.draft.id), [])
    let restored = await queue.restore("d1")
    XCTAssertEqual(restored, .ignored)
    XCTAssertEqual(host.count(Methods.QueueRestore.self), 0)
  }

  func testASheetReplyAfterAnotherChatOpenedChangesNothing() async {
    let queue = model()
    changed(queued)
    host.answer(Methods.QueueRetry.self, QueueState(chatId: "c1", held: false))
    host.hold(Methods.QueueRetry.self)
    let retrying = Task { await queue.retry() }
    await untilHeld(Methods.QueueRetry.self)
    let again = await queue.retry()
    XCTAssertEqual(again, .ignored, "a second Send while one is out")
    shown = ("c2", 2)
    host.release(Methods.QueueRetry.self)
    let outcome = await retrying.value
    XCTAssertEqual(outcome, .ignored)
    shown = ("c1", 1)
    XCTAssertEqual(queue.state, queued, "the reply for the old owner was not taken")
  }

  func testARefusedFileIsSaidInTheAppsWordsAndAnUnknownReasonInTheSends() {
    let polish = ConduitStrings(languageTag: "pl", preferredLanguages: [])
    let words = TranscriptWords(polish)
    func said(_ args: [String: String]?) -> String? { words.queueRefusal(args: args, text: "Sent as text") }
    XCTAssertEqual(
      said(["reason": "fileRefused", "refusal": "fileTooLarge", "name": "tides.txt", "limit": "8"]),
      polish.fileRefusalFileTooLarge(name: "tides.txt", size: 8))
    XCTAssertEqual(said(["reason": "fileRefused", "refusal": "aLaterReason"]), "Sent as text")
    XCTAssertEqual(said(["reason": "aLaterKind"]), "Sent as text")
    XCTAssertEqual(said(nil), "Sent as text")
  }

  func testTheLineSaysWhatTheQueueWaitsFor() {
    XCTAssertEqual(QueueLine(QueueState(chatId: "c1", drafts: [draft], phase: .admitting)), .sending)
    XCTAssertEqual(
      QueueLine(QueueState(chatId: "c1", drafts: [draft], admissionFailed: true, refusal: "Model gone")),
      .refused(args: nil, text: "Model gone"))
    XCTAssertEqual(QueueLine(QueueState(chatId: "c1", drafts: [draft], held: true)), .held)
    XCTAssertEqual(
      QueueLine(QueueState(chatId: "c1", drafts: [QueuedDraftDto(id: "d2", text: "Also\n  rivers")])),
      .preview("Also rivers"))
    XCTAssertEqual(
      QueueLine(
        QueueState(chatId: "c1", drafts: [QueuedDraftDto(id: "d3", text: "", files: [ChatFileDto(name: "lake.png")])])),
      .preview("lake.png"), "files alone are named")
  }
}

/// A sleep the test ends: each sleeper waits until `advance`.
@MainActor
final class TestClock {
  private var sleepers: [CheckedContinuation<Void, Never>] = []

  func sleep() async {
    await withCheckedContinuation { sleepers.append($0) }
  }

  var sleeping: Int { sleepers.count }

  func advanceOldest() {
    if !sleepers.isEmpty { sleepers.removeFirst().resume() }
  }

  func advance() {
    let waking = sleepers
    sleepers = []
    waking.forEach { $0.resume() }
  }
}
