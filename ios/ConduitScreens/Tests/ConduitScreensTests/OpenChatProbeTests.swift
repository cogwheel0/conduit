#if DEBUG
  import ConduitProtocol
  import XCTest

  @testable import ConduitScreens

  @MainActor
  final class OpenChatProbeTests: XCTestCase {
    private var host: FakeHost!
    private var logged: [String] = []

    override func setUp() async throws {
      host = FakeHost()
      logged = []
      host.answer(Methods.EventsSubscribe.self, EventSubscription())
    }

    /// Lets the probe's own tasks run to where they wait.
    private func settle() async {
      for _ in 0..<50 { await Task.yield() }
    }

    private func started(_ open: OpenChat) async -> OpenChatProbe {
      host.answer(Methods.ChatsOpen.self, open)
      let probe = OpenChatProbe(client: host) { [weak self] in self?.logged.append($0) }
      await probe.start()
      await settle()
      return probe
    }

    private func subscribed() -> [[String]] {
      host.params(Methods.EventsSubscribe.self).map(\.scopes)
    }

    /// The session has one subscription: when another screen takes it (the
    /// measuring transcript), the probe stops following and says so, and
    /// records nothing more until it is started again.
    func testStoppingLeavesTheProbeNotFollowingAndDeaf() async {
      let probe = await started(OpenChat(chatId: "chat-kettle"))
      XCTAssertTrue(probe.following)
      let before = probe.rows.count
      probe.stopFollowing()
      XCTAssertFalse(probe.following)
      host.send(
        .turnStarted(TurnStarted(chatId: "chat-kettle", messageId: "answer-1", model: "m")),
        named: "turn.started")
      XCTAssertEqual(probe.rows.count, before)
      await probe.start()
      await settle()
      XCTAssertTrue(probe.following)
    }

    func testFollowsTheAppsOpenChatAndRecordsEachEventNewestLast() async {
      let probe = await started(OpenChat(chatId: "chat-kettle"))
      XCTAssertEqual(subscribed(), [["chat-kettle"]])

      host.send(
        .turnStarted(TurnStarted(chatId: "chat-kettle", messageId: "answer-1", model: "m")),
        named: "turn.started")
      host.send(
        .turnDelta(TurnDelta(chatId: "chat-kettle", messageId: "answer-1", text: "The kettle")),
        named: "turn.delta")
      host.send(
        .turnBlocks(
          TurnBlocks(
            chatId: "chat-kettle", messageId: "answer-1",
            blocks: [MessageBlockDto(kind: .text, markdown: "The kettle")], artifacts: [])),
        named: "turn.blocks")
      host.send(
        .turnCompleted(
          TurnCompleted(chatId: "chat-kettle", messageId: "answer-1", text: "The kettle is on.")),
        named: "turn.completed")
      host.send(
        .turnFinished(TurnFinished(chatId: "chat-kettle", messageId: "answer-1", ok: true)),
        named: "turn.finished")

      XCTAssertEqual(
        probe.rows.map(\.event),
        [
          "chats.open", "turn.started", "turn.delta", "turn.blocks", "turn.completed",
          "turn.finished",
        ])
      XCTAssertEqual(probe.rows.map(\.turn), [nil] + Array(repeating: "answer-1", count: 5))
      XCTAssertEqual(probe.rows.map(\.textLength), [nil, nil, 10, nil, 17, nil])
      XCTAssertEqual(probe.rows[3].blocks, 1)
      // The log names the turn by its order, and carries no words or ids.
      XCTAssertEqual(logged[2], "turn.delta turn 1 length 10")
      XCTAssertFalse(logged.joined().contains("kettle"))
      XCTAssertFalse(logged.joined().contains("answer-1"))
    }

    func testFramesCarryingOnlyWhatIsNewAreAssembledAndTheEndSaysHowMuchWas() async {
      let probe = await started(OpenChat(chatId: "chat-kettle"))
      func delta(_ offset: Int, _ text: String) {
        host.send(
          .turnDelta(
            TurnDelta(
              chatId: "chat-kettle", messageId: "answer-1", text: "",
              append: TextAppend(offset: offset, text: text))),
          named: "turn.delta")
      }
      func blocks(_ change: BlocksChange) {
        host.send(
          .turnBlocks(TurnBlocks(chatId: "chat-kettle", messageId: "answer-1", change: change)),
          named: "turn.blocks")
      }
      host.send(
        .turnStarted(TurnStarted(chatId: "chat-kettle", messageId: "answer-1", model: "m")),
        named: "turn.started")
      delta(0, "The kettle")
      blocks(BlocksChange(from: 0, blocks: [MessageBlockDto(kind: .text, markdown: "The kettle")]))
      delta(10, " is on 🫖")
      blocks(BlocksChange(from: 0, grow: TextAppend(offset: 10, text: " is on 🫖")))
      host.send(
        .turnCompleted(
          TurnCompleted(chatId: "chat-kettle", messageId: "answer-1", text: "The kettle is on 🫖")),
        named: "turn.completed")

      XCTAssertEqual(probe.rows.map(\.textLength), [nil, nil, 10, nil, 19, nil, 19])
      XCTAssertEqual(probe.rows.map(\.blocks), [nil, nil, nil, 1, nil, 1, nil])
      XCTAssertEqual(probe.rows.last?.assembled, 19)
      XCTAssertEqual(probe.rows.last?.sameWords, true)
      XCTAssertEqual(logged.last, "turn.completed turn 1 length 19 assembled 19 same")
      XCTAssertEqual(subscribed(), [["chat-kettle"]])

      // An answer that has ended is held no longer: a frame that would
      // continue it finds nothing to continue.
      delta(19, " again")
      XCTAssertEqual(probe.rows.last?.failure, "outOfStep")
    }

    /// The host's last streamed text can end in a newline its final text
    /// drops: the words are compared, not only how many there are.
    func testTheEndSaysWhetherTheAssembledWordsAreTheFinalOnes() async {
      let probe = await started(OpenChat(chatId: "chat-kettle"))
      func answer(_ id: String, streamed: String, final: String) {
        host.send(
          .turnDelta(
            TurnDelta(
              chatId: "chat-kettle", messageId: id, text: "",
              append: TextAppend(offset: 0, text: streamed))),
          named: "turn.delta")
        host.send(
          .turnCompleted(TurnCompleted(chatId: "chat-kettle", messageId: id, text: final)),
          named: "turn.completed")
      }

      answer("answer-1", streamed: "The kettle is on.\n", final: "The kettle is on.")
      XCTAssertEqual(probe.rows.last?.sameWords, true)
      XCTAssertEqual(logged.last, "turn.completed turn 1 length 17 assembled 18 same")

      answer("answer-2", streamed: "The kettle is on.", final: "The kettle is off")
      XCTAssertEqual(probe.rows.last?.sameWords, false)
      XCTAssertEqual(logged.last, "turn.completed turn 2 length 17 assembled 17 differs")
    }

    func testAFrameOutOfStepIsLoggedAndAResetIsAskedForOnce() async {
      let probe = await started(OpenChat(chatId: "chat-kettle"))
      func delta(_ offset: Int, _ text: String) {
        host.send(
          .turnDelta(
            TurnDelta(
              chatId: "chat-kettle", messageId: "answer-1", text: "",
              append: TextAppend(offset: offset, text: text))),
          named: "turn.delta")
      }
      delta(4, " pot")
      delta(8, "s")
      await settle()
      XCTAssertEqual(probe.rows.map(\.failure), [nil, "outOfStep", "outOfStep"])
      XCTAssertEqual(logged.last, "turn.delta turn 1 outOfStep")
      // Subscribing again is how a session asks for every answer from a reset.
      XCTAssertEqual(subscribed(), [["chat-kettle"], ["chat-kettle"]])

      delta(0, "Tea pots")
      delta(9, "!")
      await settle()
      XCTAssertEqual(probe.rows.map(\.textLength).suffix(2), [8, nil])
      XCTAssertEqual(subscribed(), [["chat-kettle"], ["chat-kettle"], ["chat-kettle"]])
    }

    func testAnotherOpenChatIsFollowedInsteadAndOthersAnswersAreLeftOut() async {
      let probe = await started(OpenChat(chatId: "chat-kettle"))

      host.send(.chatsOpenChanged(OpenChat(chatId: "chat-garden")), named: "chats.openChanged")
      await settle()
      host.send(
        .turnFinished(TurnFinished(chatId: "chat-kettle", messageId: "answer-1", ok: true)),
        named: "turn.finished")
      host.send(.chatsOpenChanged(OpenChat()), named: "chats.openChanged")
      await settle()

      XCTAssertEqual(subscribed(), [["chat-kettle"], ["chat-garden"], []])
      XCTAssertEqual(probe.rows.map(\.event), ["chats.open", "chats.openChanged", "chats.openChanged"])
      XCTAssertEqual(probe.rows.map(\.chatId), ["chat-kettle", "chat-garden", nil])
      XCTAssertEqual(logged.last, "chats.openChanged new chat")
    }

    func testANewSessionFollowsAgainAndClearEmptiesTheRows() async {
      let probe = await started(OpenChat(chatId: "chat-kettle"))
      host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "chat-garden"))

      newSession()
      await settle()

      XCTAssertEqual(subscribed(), [["chat-kettle"], ["chat-garden"]])
      XCTAssertEqual(probe.rows.map(\.chatId), ["chat-kettle", "chat-garden"])
      probe.clear()
      XCTAssertEqual(probe.rows, [])
    }

    func testAChatGivenItsServerIdIsFollowedUnderIt() async {
      let probe = await started(OpenChat(chatId: "local:kettle"))

      host.send(
        .routeRemap(RouteRemap(fromId: "local:other", toId: "chat-other")), named: "route.remap")
      host.send(
        .routeRemap(RouteRemap(fromId: "local:kettle", toId: "chat-kettle")), named: "route.remap")
      await settle()
      host.send(
        .turnFinished(TurnFinished(chatId: "chat-kettle", messageId: "answer-1", ok: true)),
        named: "turn.finished")

      XCTAssertEqual(subscribed(), [["local:kettle"], ["chat-kettle"]])
      XCTAssertEqual(probe.chatId, "chat-kettle")
      XCTAssertEqual(probe.rows.map(\.event), ["chats.open", "route.remap", "turn.finished"])
      XCTAssertEqual(logged[1], "route.remap a chat")
    }

    func testAnOlderOpenReplyDoesNotUndoANewerChange() async {
      host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "chat-kettle"))
      host.hold(Methods.ChatsOpen.self)
      let probe = OpenChatProbe(client: host) { [weak self] in self?.logged.append($0) }
      Task { await probe.start() }
      await settle()

      host.send(.chatsOpenChanged(OpenChat(chatId: "chat-garden")), named: "chats.openChanged")
      await settle()
      host.release(Methods.ChatsOpen.self)
      await settle()

      XCTAssertEqual(probe.chatId, "chat-garden")
      XCTAssertEqual(subscribed(), [["chat-garden"]])
      XCTAssertEqual(probe.rows.map(\.event), ["chats.openChanged"])
    }

    func testAServerIdGivenWhileTheOpenChatIsAskedIsFollowed() async {
      host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "local:kettle"))
      host.hold(Methods.ChatsOpen.self)
      let probe = OpenChatProbe(client: host) { [weak self] in self?.logged.append($0) }
      Task { await probe.start() }
      await settle()

      host.send(
        .routeRemap(RouteRemap(fromId: "local:kettle", toId: "chat-kettle")), named: "route.remap")
      host.release(Methods.ChatsOpen.self)
      await settle()

      XCTAssertEqual(probe.chatId, "chat-kettle")
      XCTAssertEqual(subscribed(), [["chat-kettle"]])
      XCTAssertEqual(probe.rows.map(\.chatId), ["chat-kettle"])
    }

    private func newSession() {
      host.emit(
        .connected(
          HandshakeResponse(
            protocolVersion: protocolVersion, daemonVersion: "0.0.0", sessionId: "s2",
            capabilities: Capabilities(),
            paths: DaemonPaths(userData: "", database: "", cache: "", logs: "", staging: ""),
            platform: "ios")))
    }

    func testOneSubscriptionIsOutAtATimeAndTheLastChatOpenedIsTheLastSent() async {
      let probe = await started(OpenChat(chatId: "chat-kettle"))
      host.hold(Methods.EventsSubscribe.self)

      host.send(.chatsOpenChanged(OpenChat(chatId: "chat-garden")), named: "chats.openChanged")
      await settle()
      host.send(.chatsOpenChanged(OpenChat(chatId: "chat-harbour")), named: "chats.openChanged")
      await settle()
      host.send(.chatsOpenChanged(OpenChat(chatId: "chat-ferry")), named: "chats.openChanged")
      await settle()

      // The garden's is still out: the host takes subscriptions in the order
      // they reach it, so the next waits for this one's reply.
      XCTAssertEqual(subscribed(), [["chat-kettle"], ["chat-garden"]])
      host.release(Methods.EventsSubscribe.self)
      await settle()

      XCTAssertEqual(subscribed(), [["chat-kettle"], ["chat-garden"], ["chat-ferry"]])
      XCTAssertEqual(probe.chatId, "chat-ferry")
    }

    func testAnotherChatOpenAtANewSessionIsFollowedThoughTheLastOneGetsItsServerId() async {
      let probe = await started(OpenChat(chatId: "local:kettle"))
      host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "chat-garden"))
      host.hold(Methods.ChatsOpen.self)
      newSession()
      await settle()

      host.send(
        .routeRemap(RouteRemap(fromId: "local:kettle", toId: "chat-kettle")), named: "route.remap")
      await settle()
      host.release(Methods.ChatsOpen.self)
      await settle()

      XCTAssertEqual(probe.chatId, "chat-garden")
      XCTAssertEqual(subscribed(), [["local:kettle"], ["chat-garden"]])
    }

    func testAServerIdGivenWhileAnAskThatFailsIsOutIsStillFollowed() async {
      let probe = await started(OpenChat(chatId: "local:kettle"))
      host.fail(Methods.ChatsOpen.self, .unsupported)
      host.hold(Methods.ChatsOpen.self)
      newSession()
      await settle()

      host.send(
        .routeRemap(RouteRemap(fromId: "local:kettle", toId: "chat-kettle")), named: "route.remap")
      host.release(Methods.ChatsOpen.self)
      await settle()

      XCTAssertEqual(probe.chatId, "chat-kettle")
      XCTAssertEqual(subscribed(), [["local:kettle"], ["chat-kettle"]])
    }

    func testAnotherChatsTurnEventsAreLeftOut() async {
      let probe = await started(OpenChat(chatId: "chat-kettle"))
      host.send(.chatsOpenChanged(OpenChat(chatId: "chat-garden")), named: "chats.openChanged")
      await settle()

      // Sent for the old chat before the host took the new subscription.
      host.send(
        .turnDelta(TurnDelta(chatId: "chat-kettle", messageId: "answer-1", text: "Late")),
        named: "turn.delta")
      host.send(
        .turnDelta(TurnDelta(chatId: "chat-garden", messageId: "answer-2", text: "Fresh")),
        named: "turn.delta")

      XCTAssertEqual(
        probe.rows.map(\.event), ["chats.open", "chats.openChanged", "turn.delta"])
      XCTAssertEqual(probe.rows.last?.turn, "answer-2")
    }

    func testAHostWithNoOpenChatIsRecordedAndNothingIsSubscribed() async {
      host.fail(Methods.ChatsOpen.self, .unsupported)
      let probe = OpenChatProbe(client: host) { [weak self] in self?.logged.append($0) }
      await probe.start()
      await settle()

      XCTAssertEqual(subscribed(), [])
      XCTAssertEqual(probe.rows.map(\.event), ["chats.open"])
      XCTAssertEqual(probe.rows.first?.failure, "capability.unsupported")
    }
  }
#endif
