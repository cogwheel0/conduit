import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// A Hermes Desktop Gateway's queue on the page: watched for a Hermes chat
/// only, Edit and Delete with each outcome, an edit Hermes did not answer
/// saved again under its id, another connection, the owner rule, and
/// Redirect only where the options offer it.
@MainActor
final class HermesQueueTests: XCTestCase {
  private let host = FakeHost()
  private let chat = "local:hermes_s1"
  private lazy var shown: (chatId: String?, conversation: Int) = (chat, 1)

  private func model() -> HermesQueueModel {
    HermesQueueModel(client: host, current: { [unowned self] in self.shown })
  }

  private func settle() async {
    for _ in 0..<50 { await Task.yield() }
  }

  private func untilHeld<M: ConduitMethod>(
    _ method: M.Type, file: StaticString = #filePath, line: UInt = #line
  ) async {
    guard await host.untilHeld(method) else {
      host.unhold(method)
      return XCTFail("\(M.name) was never called", file: file, line: line)
    }
  }

  private let first = HermesQueuedTurnDto(id: "adm-2", text: "Then list the ferry times", editable: true)
  private let second = HermesQueuedTurnDto(id: "adm-3", text: "And the parking near the harbour")

  private func work(connection: String = "gateway-a", queue: [HermesQueuedTurnDto]? = nil) -> HermesWork {
    HermesWork(chatId: chat, loaded: true, queueListed: true, queue: queue ?? [first, second], connection: connection)
  }

  private func changed(_ work: HermesWork) {
    host.send(.hermesWorkChanged(work), named: "hermes.work.changed")
  }

  /// A model following `chat`, its queue read.
  private func watching() async -> HermesQueueModel {
    let queue = model()
    host.answer(Methods.HermesWorkWatch.self, work())
    await queue.refresh()
    return queue
  }

  // MARK: Following

  func testOnlyAHermesChatIsWatched() async {
    shown = ("c1", 1)
    let queue = model()
    host.answer(Methods.HermesWorkWatch.self, work())
    await queue.refresh()
    XCTAssertEqual(host.count(Methods.HermesWorkWatch.self), 0, "an Open WebUI or other chat lists no gateway queue")
    XCTAssertNil(queue.work)
    shown = (chat, 2)
    await queue.refresh()
    XCTAssertEqual(host.params(Methods.HermesWorkWatch.self), [HermesWorkWatch(chatId: chat)])
    XCTAssertEqual(queue.turns, [first, second])
  }

  func testAGatewayThatListsNoQueueShowsNone() async {
    let queue = model()
    host.answer(Methods.HermesWorkWatch.self, HermesWork(chatId: chat, loaded: true))
    await queue.refresh()
    XCTAssertNil(queue.work, "the API server or an older gateway: Steer and Send Next only")
    XCTAssertEqual(queue.turns, [])
  }

  /// The directory a reply's changed files are listed from comes with the
  /// same watch, whether or not the gateway lists a queue, and only for the
  /// conversation that read it.
  func testTheWorkingDirectoryIsTheShownChatsOnly() async {
    let queue = model()
    host.answer(
      Methods.HermesWorkWatch.self, HermesWork(chatId: chat, loaded: true, workingDirectory: "/home/dev/app"))
    await queue.refresh()
    XCTAssertNil(queue.work, "no queue listed")
    XCTAssertEqual(queue.workingDirectory, "/home/dev/app")
    changed(HermesWork(chatId: chat, loaded: true, workingDirectory: "/home/dev/harbour"))
    XCTAssertEqual(queue.workingDirectory, "/home/dev/harbour")
    shown = (chat, 2)
    XCTAssertNil(queue.workingDirectory, "another conversation: not its directory until read for it")
  }

  /// A refused watch shows nothing, is not let go of (nothing was held),
  /// and is asked again when the page subscribes again.
  func testARefusedWatchIsAskedAgainOnTheNextSubscribe() async {
    let queue = model()
    host.fail(Methods.HermesWorkWatch.self, .unsupported)
    await queue.refresh()
    XCTAssertNil(queue.work)
    host.answer(Methods.HermesWorkWatch.self, work())
    await queue.refresh()
    XCTAssertEqual(host.count(Methods.HermesWorkWatch.self), 2)
    XCTAssertEqual(queue.turns, [first, second])
    host.fail(Methods.HermesWorkWatch.self, .unsupported)
    shown = ("local:hermes_s2", 2)
    await queue.refresh()
    shown = ("c1", 3)
    await queue.refresh()
    await settle()
    XCTAssertEqual(
      host.params(Methods.HermesWorkUnwatch.self), [HermesWorkChat(chatId: chat)],
      "only the watch that was answered is let go")
  }

  /// An older watch of the same chat that fails after a newer one was
  /// answered does not end the newer one: changes still come.
  func testAnOlderRefusedWatchLeavesTheNewerOne() async {
    let queue = model()
    host.answers[Methods.HermesWorkWatch.name] = [
      .failure(RpcError(code: .timeout, debugMessage: "lost")), .success(work()),
    ]
    host.hold(Methods.HermesWorkWatch.self)
    let older = Task { await queue.refresh() }
    await untilHeld(Methods.HermesWorkWatch.self)
    host.unhold(Methods.HermesWorkWatch.self)
    await queue.refresh()
    host.release(Methods.HermesWorkWatch.self)
    await older.value
    changed(work(queue: [second]))
    XCTAssertEqual(queue.turns, [second])
  }

  func testChangesFollowTheChatWatchedOnly() async {
    let queue = await watching()
    var other = work(queue: [])
    other.chatId = "local:hermes_s2"
    changed(other)
    XCTAssertEqual(queue.turns, [first, second])
    changed(work(queue: [second]))
    XCTAssertEqual(queue.turns, [second])
  }

  func testAWatchOlderThanAChangeIsDropped() async {
    let queue = model()
    host.answer(Methods.HermesWorkWatch.self, work())
    host.hold(Methods.HermesWorkWatch.self)
    let reading = Task { await queue.refresh() }
    await untilHeld(Methods.HermesWorkWatch.self)
    changed(work(queue: [second]))
    host.release(Methods.HermesWorkWatch.self)
    await reading.value
    XCTAssertEqual(queue.turns, [second])
  }

  func testAnotherChatAndThePageGoingLetTheWatchGo() async {
    let queue = await watching()
    host.answer(Methods.HermesWorkUnwatch.self, OkResult(ok: true))
    shown = ("c1", 2)
    await queue.refresh()
    await settle()
    XCTAssertEqual(host.params(Methods.HermesWorkUnwatch.self), [HermesWorkChat(chatId: chat)])
    XCTAssertNil(queue.work)
    shown = (chat, 3)
    await queue.refresh()
    queue.stop()
    await settle()
    XCTAssertEqual(host.params(Methods.HermesWorkUnwatch.self).count, 2)
    XCTAssertNil(queue.work)
  }

  // MARK: Edit and Delete

  func testAnEditSendsTheConnectionAndSaysEachOutcome() async {
    let queue = await watching()
    host.answer(
      Methods.HermesWorkEditQueued.self, HermesQueueResult(outcome: .done), HermesQueueResult(outcome: .started),
      HermesQueueResult(outcome: .gone), HermesQueueResult(outcome: .unsupported))
    var outcomes: [HermesQueueModel.Outcome] = []
    for _ in 0..<4 { outcomes.append(await queue.edit("adm-2", text: "Evening ferry times")) }
    XCTAssertEqual(outcomes, [.done, .started, .gone, .unsupported])
    XCTAssertEqual(
      host.params(Methods.HermesWorkEditQueued.self).first,
      HermesQueuedTurnEdit(chatId: chat, turnId: "adm-2", text: "Evening ferry times", connection: "gateway-a"))
  }

  /// Hermes did not answer: the same words go again under the id it gave,
  /// so the gateway makes the edit once; other words are a new edit.
  func testAnEditHermesDidNotAnswerIsSavedAgainUnderItsId() async {
    let queue = await watching()
    host.answer(
      Methods.HermesWorkEditQueued.self, HermesQueueResult(outcome: .unknown("unknown"), editId: "edit-1"),
      HermesQueueResult(outcome: .unknown("unknown"), editId: "edit-1"), HermesQueueResult(outcome: .done))
    let lost = await queue.edit("adm-2", text: "Evening ferry times")
    let again = await queue.edit("adm-2", text: "Evening ferry times")
    let other = await queue.edit("adm-2", text: "Morning ferry times")
    XCTAssertEqual([lost, again, other], [.unknown, .unknown, .done])
    XCTAssertEqual(host.params(Methods.HermesWorkEditQueued.self).map(\.editId), [nil, "edit-1", nil])
  }

  func testADeleteSaysEachOutcome() async {
    let queue = await watching()
    host.answer(
      Methods.HermesWorkRemoveQueued.self, HermesQueueResult(outcome: .done), HermesQueueResult(outcome: .started),
      HermesQueueResult(outcome: .gone), HermesQueueResult(outcome: .unknown("unknown")))
    var outcomes: [HermesQueueModel.Outcome] = []
    for _ in 0..<4 { outcomes.append(await queue.remove("adm-3")) }
    XCTAssertEqual(outcomes, [.done, .started, .gone, .unknown])
    XCTAssertEqual(
      host.params(Methods.HermesWorkRemoveQueued.self).first,
      HermesQueuedTurnRef(chatId: chat, turnId: "adm-3", connection: "gateway-a"))
    host.fail(Methods.HermesWorkRemoveQueued.self, .timeout)
    let failed = await queue.remove("adm-3")
    XCTAssertEqual(failed, .failed)
    host.refuse(Methods.HermesWorkRemoveQueued.self)
    host.refuse(Methods.HermesWorkEditQueued.self, reason: "notInBuild")
    let refused = [await queue.remove("adm-3"), await queue.edit("adm-2", text: "Evening ferry times")]
    XCTAssertEqual(refused, [.refused(.notConnected), .refused(.notInBuild)])
  }

  /// Another connection: the page is told (its sheet closes), and a reply
  /// for the last one changes nothing.
  func testAnotherConnectionDropsWhatWasOut() async {
    let queue = await watching()
    var told = 0
    queue.onConnectionChange = { told += 1 }
    host.answer(Methods.HermesWorkEditQueued.self, HermesQueueResult(outcome: .started))
    host.hold(Methods.HermesWorkEditQueued.self)
    let editing = Task { await queue.edit("adm-2", text: "Evening ferry times") }
    await untilHeld(Methods.HermesWorkEditQueued.self)
    changed(work(connection: "gateway-b", queue: [second]))
    XCTAssertEqual(told, 1)
    host.release(Methods.HermesWorkEditQueued.self)
    let outcome = await editing.value
    XCTAssertEqual(outcome, .ignored)
    changed(work(connection: "gateway-b", queue: []))
    XCTAssertEqual(told, 1, "the same connection again is no change")
    host.fail(Methods.HermesWorkRemoveQueued.self, .sessionExpired)
    let refused = await queue.remove("adm-3")
    XCTAssertEqual(refused, .ignored, "refused as another gateway's: nothing to say")
  }

  func testAReplyForAnotherOwnerChangesNothingAndASecondPressSendsNothing() async {
    let queue = await watching()
    host.answer(Methods.HermesWorkRemoveQueued.self, HermesQueueResult(outcome: .started))
    host.hold(Methods.HermesWorkRemoveQueued.self)
    let removing = Task { await queue.remove("adm-3") }
    await untilHeld(Methods.HermesWorkRemoveQueued.self)
    XCTAssertTrue(queue.isBusy("adm-3"))
    let again = await queue.remove("adm-3")
    XCTAssertEqual(again, .ignored)
    shown = (chat, 2)
    host.release(Methods.HermesWorkRemoveQueued.self)
    let outcome = await removing.value
    XCTAssertEqual(outcome, .ignored, "the chat was opened again: its notice is not this page's")
    XCTAssertEqual(host.count(Methods.HermesWorkRemoveQueued.self), 1)
    XCTAssertFalse(queue.isBusy("adm-3"))
  }

  func testNothingIsSentWithoutAListedQueue() async {
    let queue = model()
    let edited = await queue.edit("adm-2", text: "Evening ferry times")
    let removed = await queue.remove("adm-2")
    XCTAssertEqual([edited, removed], [.ignored, .ignored])
    XCTAssertEqual(host.count(Methods.HermesWorkEditQueued.self) + host.count(Methods.HermesWorkRemoveQueued.self), 0)
  }

  // MARK: Redirect

  func testRedirectIsOfferedOnlyWhereTheOptionsSay() async {
    let queue = await watching()
    host.answer(Methods.ComposerOptions.self, ComposerOptions(steer: true, redirect: true))
    queue.steerShown(true)
    await settle()
    XCTAssertEqual(host.params(Methods.ComposerOptions.self), [ComposerOptionsQuery(chatId: chat)])
    XCTAssertTrue(queue.redirect)
    queue.steerShown(true)
    await settle()
    XCTAssertEqual(host.count(Methods.ComposerOptions.self), 1, "read once a turn")
    shown = ("local:hermes_s2", 2)
    XCTAssertFalse(queue.redirect, "another chat's options are its own")
    host.answer(Methods.ComposerOptions.self, ComposerOptions(steer: true, redirect: false))
    queue.steerShown(true)
    await settle()
    XCTAssertFalse(queue.redirect, "a gateway older than contract 4")
    shown = ("c1", 3)
    queue.steerShown(true)
    await settle()
    XCTAssertEqual(host.count(Methods.ComposerOptions.self), 2, "only a Hermes chat asks")
  }

  /// "Menu on Steer": where Redirect is offered, a tap on Steer opens the
  /// menu and sends nothing by itself; elsewhere a tap steers.
  func testSteerOffersRedirectOnlyWhereSteerIsOffered() {
    let steering = BusyActions(stop: true, queue: false, steer: true, returnKey: .sendNext)
    let face = ComposerRules.face(steering, redirect: true)
    XCTAssertTrue(face.redirect)
    XCTAssertEqual(ComposerRules.steerButton(face), .opensMenu)
    XCTAssertEqual(ComposerRules.steerButton(ComposerRules.face(steering)), .steers)
    XCTAssertEqual(ComposerRules.redirectTap(steering, text: " Plan two days ", offered: true), .redirect("Plan two days"))
    XCTAssertEqual(ComposerRules.redirectTap(steering, text: "Plan two days", offered: false), .none)
    XCTAssertEqual(ComposerRules.redirectTap(steering, text: "Plan two days", callOut: true, offered: true), .none)
    let nextOnly = BusyActions(stop: true, queue: false, steer: false, returnKey: .sendNext)
    XCTAssertFalse(ComposerRules.face(nextOnly, redirect: true).redirect)
    XCTAssertEqual(ComposerRules.steerButton(ComposerRules.face(nextOnly, redirect: true)), .hidden)
    XCTAssertEqual(ComposerRules.redirectTap(nextOnly, text: "Plan two days", offered: true), .none)
  }

  /// The menu's two items: Steer sends `turns.steer` as before, Redirect
  /// the same with `redirect`.
  func testSteersMenuItemsSendSteerAndRedirect() async {
    let steering = BusyActions(stop: true, queue: false, steer: true, returnKey: .sendNext)
    let queue = ChatQueueModel(client: host, current: { [unowned self] in self.shown })
    host.answer(Methods.TurnsSteer.self, SteerResult(accepted: true))
    guard case .steer(let steered) = ComposerRules.steerTap(steering, text: "Plan two days instead"),
      case .redirect(let redirected) = ComposerRules.redirectTap(steering, text: "Plan one day", offered: true)
    else { return XCTFail("the menu offers both") }
    let first = await queue.steer(steered, steer: true)
    let second = await queue.steer(redirected, steer: true, redirect: true)
    XCTAssertEqual([first, second], [.done, .done])
    XCTAssertEqual(
      host.params(Methods.TurnsSteer.self),
      [
        SteerTurn(chatId: chat, text: "Plan two days instead"),
        SteerTurn(chatId: chat, text: "Plan one day", redirect: true),
      ])
  }
}
