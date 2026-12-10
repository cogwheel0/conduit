import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// The measuring transcript's model over the app's open chat: each state in
/// the M1 design note's table. The host is a fake; every chat is invented.
@MainActor
final class TranscriptModelTests: XCTestCase {
  private var host: FakeHost!
  private var slept: [Duration] = []
  private var milestones: [TranscriptModel.Milestone] = []
  private var liveTold: [String] = []

  override func setUp() async throws {
    host = FakeHost()
    slept = []
    milestones = []
    liveTold = []
    host.answer(Methods.EventsSubscribe.self, EventSubscription())
  }

  /// Lets the model's own tasks run to where they wait.
  private func settle() async {
    for _ in 0..<50 { await Task.yield() }
  }

  private func model() -> TranscriptModel {
    let model = TranscriptModel(client: host, retryDelay: .milliseconds(500)) { [weak self] delay in
      await MainActor.run { self?.slept.append(delay) }
    }
    model.onMilestone = { [weak self] in self?.milestones.append($0) }
    model.onLive = { [weak self] in self?.liveTold.append($0) }
    return model
  }

  private func started(_ chatId: String?, _ messages: [ChatMessageDto] = []) async -> TranscriptModel {
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: chatId))
    if let chatId { host.answer(Methods.ChatsGet.self, Self.chat(chatId, messages)) }
    let model = model()
    await model.start()
    await settle()
    return model
  }

  static func chat(_ id: String, _ messages: [ChatMessageDto], hasOlder: Bool = false) -> ChatResult {
    ChatResult(
      chat: ChatDetail(
        summary: ChatSummary(id: id, title: "Tide tables", updatedAtMs: 0), messages: messages,
        hasOlder: hasOlder))
  }

  static func question(_ id: String, _ text: String) -> ChatMessageDto {
    ChatMessageDto(id: id, role: "user", content: text, timestampMs: 0)
  }

  static func answer(
    _ id: String, _ markdown: String, model: String = "tide-model", streaming: Bool = false,
    blocks: [MessageBlockDto]? = nil
  ) -> ChatMessageDto {
    ChatMessageDto(
      id: id, role: "assistant", content: markdown, timestampMs: 0, model: model, streaming: streaming,
      blocks: blocks ?? [MessageBlockDto(kind: .text, markdown: markdown)])
  }

  private func subscribed() -> [[String]] { host.params(Methods.EventsSubscribe.self).map(\.scopes) }

  private func send(_ event: ConduitEvent, _ name: String) { host.send(event, named: name) }

  private func started(_ chatId: String, _ messageId: String) {
    send(.turnStarted(TurnStarted(chatId: chatId, messageId: messageId, model: "tide-model")), "turn.started")
  }

  private func append(_ chatId: String, _ messageId: String, _ offset: Int, _ text: String) {
    send(
      .turnDelta(
        TurnDelta(
          chatId: chatId, messageId: messageId, text: "",
          append: TextAppend(offset: offset, text: text))), "turn.delta")
  }

  private func blocks(_ chatId: String, _ messageId: String, _ change: BlocksChange) {
    send(.turnBlocks(TurnBlocks(chatId: chatId, messageId: messageId, change: change)), "turn.blocks")
  }

  // MARK: Opening

  func testOpensTheAppsChatSubscribesThenReadsItIntoRows() async {
    let model = await started(
      "chat-tide",
      [
        Self.question("q1", "When is high tide?"),
        Self.answer("a1", "At **six**."),
        Self.question("q2", "And low tide?"),
        Self.answer("a2", "At noon."),
      ])
    XCTAssertEqual(host.calls.map(\.method), ["chats.open", "events.subscribe", "chats.get"])
    XCTAssertEqual(subscribed(), [["chat-tide"]])
    XCTAssertEqual(host.params(Methods.ChatsGet.self).map(\.id), ["chat-tide"])
    XCTAssertEqual(model.status, .ready)
    XCTAssertEqual(model.chatId, "chat-tide")
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1", "q2", "a2"])
    XCTAssertEqual(model.rows.map(\.kind), [.question, .answer, .question, .answer])
    XCTAssertEqual(model.rows[0].parts, [.plain("When is high tide?")])
    XCTAssertEqual(model.rows[1].parts, [.markdown("At **six**.")])
    // The core's rule: one model, so only the first answer names it; each
    // turn keeps its own bar.
    XCTAssertEqual(model.rows.map(\.header), [nil, "tide-model", nil, nil])
    XCTAssertEqual(model.rows.map(\.ownsBar), [false, true, false, true])
    XCTAssertEqual(milestones, [.opened, .subscribed, .reading(["open"]), .fetched(messages: 4)])
    XCTAssertEqual(slept, [], "the open read waits no window")
  }

  func testBlocksBecomePartsAndSourcesAndFollowUpsGoOnTheRow() async {
    let reasoning = MessageBlockDto(kind: .reasoning, body: "thinking")
    let source = ChatSourceDto(label: "Tide almanac", url: "https://tides.invalid/almanac")
    let model = await started(
      "chat-tide",
      [
        Self.question("q1", "And low tide?"),
        ChatMessageDto(
          id: "a1", role: "assistant", content: "Low tide is at noon.", timestampMs: 0,
          model: "tide-model", sources: [source],
          blocks: [
            reasoning,
            MessageBlockDto(kind: .text, markdown: "Low tide is at noon."),
            MessageBlockDto(kind: .embeds),
            MessageBlockDto(kind: .sources, sources: [source]),
            MessageBlockDto(kind: .followUps, followUps: [" Why noon? ", "", "And tomorrow?"]),
            MessageBlockDto(kind: .unknown("hologram")),
          ]),
      ])
    let answer = model.rows[1]
    XCTAssertEqual(answer.parts, [.block(reasoning), .markdown("Low tide is at noon."), .aside(.embeds)])
    XCTAssertEqual(answer.sources, [source])
    // The core's rule: the last finished answer offers them, trimmed.
    XCTAssertEqual(answer.followUps, ["Why noon?", "And tomorrow?"])
    XCTAssertEqual(answer.group, ["a1"])
    XCTAssertTrue(answer.finished)
    XCTAssertEqual(answer.text, "Low tide is at noon.")
  }

  func testOnlyTheLastAnswerOffersFollowUpsAndAReadOnlyChatNone() async {
    func answer(_ id: String) -> ChatMessageDto {
      ChatMessageDto(
        id: id, role: "assistant", content: "Noon.", timestampMs: 0, model: "tide-model",
        blocks: [
          MessageBlockDto(kind: .text, markdown: "Noon."),
          MessageBlockDto(kind: .followUps, followUps: ["Why?"]),
        ])
    }
    let messages = [Self.question("q1", "Low?"), answer("a1"), Self.question("q2", "High?"), answer("a2")]
    let model = await started("chat-tide", messages)
    XCTAssertEqual(model.rows.map(\.followUps), [[], [], [], ["Why?"]])

    host.answer(
      Methods.ChatsGet.self,
      ChatResult(
        chat: ChatDetail(
          summary: ChatSummary(id: "chat-tide", title: "Tide tables", updatedAtMs: 0),
          messages: messages, readOnly: true)))
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    await settle()
    XCTAssertTrue(model.readOnly)
    XCTAssertEqual(model.rows.map(\.followUps), [[], [], [], []])
  }

  func testAQuestionCarriesItsFilesAndHeldState() async {
    var question = Self.question("q1", "What does this chart say?")
    question.files = [ChatFileDto(id: "f1", name: "chart.png", image: true)]
    question.held = true
    let model = await started("chat-tide", [question])
    XCTAssertEqual(model.rows[0].parts, [.plain("What does this chart say?")])
    XCTAssertEqual(model.rows[0].files, question.files)
    XCTAssertTrue(model.rows[0].held)
    XCTAssertEqual(model.rows[0].text, "What does this chart say?")
  }

  func testComparisonAndQueuedAnswersAreNamedForTheStandardPage() async {
    var answer = Self.answer("a1", "Noon.")
    answer.comparison = [ComparisonSlotDto(index: 0, answerIds: ["a1"]), ComparisonSlotDto(index: 1)]
    answer.queued = QueuedCompletionDto(offline: true)
    answer.blocks.append(MessageBlockDto(kind: .followUps, followUps: ["Why?"]))
    let model = await started("chat-tide", [Self.question("q1", "Low?"), answer])
    XCTAssertEqual(
      model.rows[1].parts,
      [.markdown("Noon."), .aside(.comparison), .aside(.queued(QueuedCompletionDto(offline: true)))])
    XCTAssertEqual(model.rows[1].followUps, [], "a queued answer shows no footer")

    // Out of the queue and nothing else changed: its suggestions show.
    answer.queued = nil
    host.answer(Methods.ChatsGet.self, Self.chat("chat-tide", [Self.question("q1", "Low?"), answer]))
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    await settle()
    XCTAssertEqual(model.rows[1].followUps, ["Why?"])
  }

  // MARK: Hidden messages, names, Hermes turns

  func testAMessageTheCoreHidesDrawsNoRowAndBreaksNoGroup() async {
    var replaced = Self.answer("a1", "First try.")
    replaced.hidden = true
    let model = await started(
      "chat-tide", [Self.question("q1", "Low?"), replaced, Self.answer("a2", "Second try.")])
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a2"])
    XCTAssertEqual(model.rows[1].header, "tide-model", "the shown answer carries the header")
    XCTAssertTrue(model.rows[1].ownsBar)

    // Frames that still name it draw no row of their own.
    started("chat-tide", "a1")
    append("chat-tide", "a1", 0, "Fir")
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a2"])
  }

  func testAnswersAreNamedFromTheAccountsModelsWhenAsked() async {
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "chat-tide"))
    host.answer(
      Methods.ChatsGet.self,
      Self.chat("chat-tide", [Self.question("q1", "Low?"), Self.answer("a1", "Noon.", model: "hermes:agent:default")]))
    host.answer(
      Methods.ModelsList.self,
      ModelList(models: [ModelSummary(id: "hermes:agent:default", name: "Harbour host")]))
    let model = TranscriptModel(client: host, namesModels: true) { _ in }
    await model.start()
    await settle()
    XCTAssertEqual(host.params(Methods.ModelsList.self).map(\.chatId), ["chat-tide"])
    XCTAssertEqual(model.rows[1].header, "Harbour host")

    // Read again: the list is not asked again until the models change.
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    await settle()
    XCTAssertEqual(host.count(Methods.ModelsList.self), 1)
    host.answer(
      Methods.ModelsList.self,
      ModelList(models: [ModelSummary(id: "hermes:agent:default", name: "Quay host")]))
    send(.modelsChanged, "models.changed")
    await settle()
    XCTAssertEqual(model.rows[1].header, "Quay host")
  }

  func testABotChatNamesEveryAnswerByItsBot() async {
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "local:hermes_s1"))
    host.answer(
      Methods.ChatsGet.self,
      ChatResult(
        chat: ChatDetail(
          summary: ChatSummary(id: "local:hermes_s1", title: "Pilot", updatedAtMs: 0),
          messages: [Self.question("q1", "Low?"), Self.answer("a1", "Noon.", model: "hermes:agent:pilot")],
          hermes: HermesChatDto(sessionId: "s1", bot: HermesBotDto(name: "pilot", title: "Pilot")))))
    let model = model()
    await model.start()
    await settle()
    XCTAssertEqual(model.rows[1].header, "Pilot")
  }

  func testAHermesTurnOfSeveralMessagesShowsItsToolsOnOneRow() async {
    func status(_ tool: String) -> MessageStatusDto {
      MessageStatusDto(description: tool, action: "hermes_tool_\(tool)", done: true)
    }
    func answer(_ id: String, _ statuses: [MessageStatusDto], text: String = "") -> ChatMessageDto {
      var blocks = [MessageBlockDto(kind: .status, statuses: statuses)]
      if !text.isEmpty { blocks.append(MessageBlockDto(kind: .text, markdown: text)) }
      return ChatMessageDto(
        id: id, role: "assistant", content: text, timestampMs: 0, model: "hermes", blocks: blocks)
    }
    let model = await started(
      "chat-tide",
      [
        Self.question("q1", "Check the tide gauge"),
        answer("a1", [status("terminal")]),
        answer("a2", [status("web_search")]),
        answer("a3", [status("terminal")], text: "The gauge reads 2.1 m."),
      ])
    let tools = [status("terminal"), status("web_search"), status("terminal")]
    XCTAssertEqual(
      model.rows[1].parts,
      [.block(MessageBlockDto(kind: .status, summary: "terminal (2), web_search", pending: false, statuses: tools))])
    XCTAssertEqual(model.rows[2].parts, [], "emptied, it draws nothing")
    XCTAssertEqual(model.rows[3].parts, [.markdown("The gauge reads 2.1 m.")])
    XCTAssertEqual(TranscriptItems.items(model.rows).filter { $0.row == "a2" }, [])
  }

  // MARK: Review round 3

  func testAnOlderPageThatFailsAfterAnotherChatOpenedIsNotThatChatsFailure() async {
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "chat-tide"))
    host.answer(
      Methods.ChatsGet.self,
      Self.chat("chat-tide", [Self.question("q2", "High?")], hasOlder: true),
      Self.chat("chat-moon", [Self.question("q9", "Full moon?")], hasOlder: true))
    let model = model()
    await model.start()
    await settle()
    host.fail(Methods.ChatsLoadOlder.self, .internal)
    host.hold(Methods.ChatsLoadOlder.self)
    let older = Task { try await model.loadOlder() }
    let held = await host.untilHeld(Methods.ChatsLoadOlder.self)
    XCTAssertTrue(held)
    send(.chatsOpenChanged(OpenChat(chatId: "chat-moon")), "chats.openChanged")
    await settle()
    host.release(Methods.ChatsLoadOlder.self)
    let result = await older.result
    XCTAssertNoThrow(try result.get(), "chat-tide's failure is not chat-moon's")
  }

  func testAModelLookupThatFailsIsAskedAgainOnTheNextRead() async {
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "chat-tide"))
    host.answer(
      Methods.ChatsGet.self,
      Self.chat("chat-tide", [Self.question("q1", "Low?"), Self.answer("a1", "Noon.", model: "hermes:agent:default")]))
    host.fail(Methods.ModelsList.self, .internal)
    let model = TranscriptModel(client: host, namesModels: true) { _ in }
    await model.start()
    await settle()
    XCTAssertEqual(model.rows[1].header, "hermes:agent:default")
    host.answer(
      Methods.ModelsList.self,
      ModelList(models: [ModelSummary(id: "hermes:agent:default", name: "Harbour host")]))
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    await settle()
    XCTAssertEqual(host.count(Methods.ModelsList.self), 2)
    XCTAssertEqual(model.rows[1].header, "Harbour host")
  }

  func testAHiddenAnswerBelowStillTakesTheFollowUpsAway() async {
    // The core's rule (`row_layout.json`): a hidden answer is still a row
    // below.
    var answer = Self.answer("a1", "Noon.")
    answer.blocks.append(MessageBlockDto(kind: .followUps, followUps: ["Why?"]))
    var decision = Self.answer("a2", "")
    decision.hidden = true
    let model = await started("chat-tide", [Self.question("q1", "Low?"), answer, decision])
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1"])
    XCTAssertEqual(model.rows[1].followUps, [])
  }

  func testAQueuedAnswerShowsItsQueueNotThinking() async {
    var queued = Self.answer(
      "a1", "", streaming: true, blocks: [MessageBlockDto(kind: .followUps, followUps: ["Why?"])])
    queued.queued = QueuedCompletionDto(offline: true)
    let model = await started("chat-tide", [Self.question("q1", "Low?"), queued])
    XCTAssertEqual(model.rows[1].parts, [.aside(.queued(QueuedCompletionDto(offline: true)))])
    XCTAssertEqual(model.rows[1].followUps, [], "its footer is not up: no suggestions")

    // Out of the queue and finished, the same answer offers them.
    queued.queued = nil
    queued.streaming = false
    host.answer(Methods.ChatsGet.self, Self.chat("chat-tide", [Self.question("q1", "Low?"), queued]))
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    await settle()
    XCTAssertEqual(model.rows[1].followUps, ["Why?"])
  }

  // MARK: Review round 4

  func testAnOlderVersionChosenWhileTheAnswerIsStillLiveDrawsThatVersion() async {
    var answer = Self.versioned()
    answer.streaming = true
    let model = await started("chat-tide", [Self.question("q1", "Low?"), answer])
    started("chat-tide", "a1")
    append("chat-tide", "a1", 0, "Third live try.")
    await settle()
    XCTAssertEqual(model.rows[1].parts, [.markdown("Third live try.")])

    model.showVersion(of: "a1", step: -1)
    XCTAssertEqual(model.rows[1].parts, [.markdown("Second try.")])
    XCTAssertEqual(model.rows[1].text, "Second try.")
    model.showVersion(of: "a1", step: 1)
    XCTAssertEqual(model.rows[1].parts, [.markdown("Third live try.")], "the answer itself is live again")
  }

  func testShowEarlierSaysWhenItStartsAndWhenItEndsAfterItsRows() async {
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "chat-tide"))
    host.answer(
      Methods.ChatsGet.self,
      Self.chat("chat-tide", [Self.question("q2", "High?")], hasOlder: true))
    let model = model()
    var told: [String] = []
    model.onOlderLoading = { told.append($0 ? "loading" : "done") }
    await model.start()
    await settle()
    model.onRows = { told.append("rows") }
    host.answer(Methods.ChatsLoadOlder.self, ChatOlderResult(messages: [Self.question("q1", "Low?")]))
    try? await model.loadOlder()
    XCTAssertEqual(told, ["loading", "rows", "done"])

    host.fail(Methods.ChatsLoadOlder.self, .internal)
    told = []
    model.onRows = nil
    // No more pages: nothing is asked.
    try? await model.loadOlder()
    XCTAssertEqual(told, [])
  }

  func testShowEarlierThatFailsStillSaysItEnded() async {
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "chat-tide"))
    host.answer(
      Methods.ChatsGet.self,
      Self.chat("chat-tide", [Self.question("q2", "High?")], hasOlder: true))
    let model = model()
    var told: [Bool] = []
    model.onOlderLoading = { told.append($0) }
    await model.start()
    await settle()
    host.fail(Methods.ChatsLoadOlder.self, .internal)
    do {
      try await model.loadOlder()
      XCTFail("the current chat's failure is thrown")
    } catch {}
    XCTAssertEqual(told, [true, false])
    XCTAssertFalse(model.loadingOlder)
  }

  // MARK: Review round 7

  func testAFrameForAnAnswerShowingAnOlderVersionLeavesItsRowStill() async {
    var answer = Self.versioned()
    answer.streaming = true
    let model = await started("chat-tide", [Self.question("q1", "Low?"), answer])
    started("chat-tide", "a1")
    append("chat-tide", "a1", 0, "Third")
    await settle()
    model.showVersion(of: "a1", step: -1)
    append("chat-tide", "a1", 5, " live try.")
    await settle()
    XCTAssertEqual(model.rows[1].parts, [.markdown("Second try.")])
    XCTAssertFalse(model.rows[1].live, "a stored version is not drawn as it grows")
  }

  // MARK: Review round 5

  func testShowEarlierLoadingInOneChatIsNotAnothersAndDoesNotEndIt() async {
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "chat-tide"))
    host.answer(
      Methods.ChatsGet.self,
      Self.chat("chat-tide", [Self.question("q2", "High?")], hasOlder: true),
      Self.chat("chat-moon", [Self.question("q9", "Full moon?")], hasOlder: true))
    let model = model()
    await model.start()
    await settle()
    host.answer(Methods.ChatsLoadOlder.self, ChatOlderResult(messages: [Self.question("q1", "Low?")]))
    host.hold(Methods.ChatsLoadOlder.self)
    let tide = Task { try await model.loadOlder() }
    _ = await host.untilHeld(Methods.ChatsLoadOlder.self)
    send(.chatsOpenChanged(OpenChat(chatId: "chat-moon")), "chats.openChanged")
    await settle()
    XCTAssertEqual(model.chatId, "chat-moon")
    XCTAssertFalse(model.loadingOlder, "chat-tide's request is not chat-moon's")

    let moon = Task { try await model.loadOlder() }
    await settle()
    XCTAssertEqual(host.params(Methods.ChatsLoadOlder.self).map(\.id), ["chat-tide", "chat-moon"])
    XCTAssertTrue(model.loadingOlder)
    host.release(Methods.ChatsLoadOlder.self)
    _ = await tide.result
    XCTAssertTrue(model.loadingOlder, "chat-tide's end does not end chat-moon's")
    host.release(Methods.ChatsLoadOlder.self)
    _ = await moon.result
    XCTAssertFalse(model.loadingOlder)
  }

  func testAResetPageOvertakenByANewerReadIsDropped() async {
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "chat-tide"))
    host.answer(
      Methods.ChatsGet.self,
      Self.chat("chat-tide", [Self.question("q2", "High?")], hasOlder: true),
      Self.chat("chat-tide", [Self.question("q2", "High?"), Self.answer("a2", "Six.")], hasOlder: true))
    let model = model()
    await model.start()
    await settle()
    host.answer(
      Methods.ChatsLoadOlder.self,
      ChatOlderResult(messages: [Self.question("q1", "Low?"), Self.question("q2", "High?")], hasOlder: false, reset: true))
    host.hold(Methods.ChatsLoadOlder.self)
    let older = Task { try await model.loadOlder() }
    _ = await host.untilHeld(Methods.ChatsLoadOlder.self)
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["q2", "a2"])
    host.release(Methods.ChatsLoadOlder.self)
    _ = await older.result
    XCTAssertEqual(model.rows.map(\.id), ["q2", "a2"], "the newer read stands")
    // And the chat is read again, for the window the reset meant.
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 3)
  }

  func testAModelsChangeDuringALookupLeavesTheChatToBeAskedAgain() async {
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "chat-tide"))
    host.answer(
      Methods.ChatsGet.self,
      Self.chat("chat-tide", [Self.question("q1", "Low?"), Self.answer("a1", "Noon.", model: "hermes:agent:default")]))
    host.answer(
      Methods.ModelsList.self,
      ModelList(models: [ModelSummary(id: "hermes:agent:default", name: "Harbour host")]))
    host.hold(Methods.ModelsList.self)
    let model = TranscriptModel(client: host, namesModels: true) { _ in }
    await model.start()
    _ = await host.untilHeld(Methods.ModelsList.self)
    send(.modelsChanged, "models.changed")
    host.fail(Methods.ModelsList.self, .internal)
    host.release(Methods.ModelsList.self)
    await settle()
    // The queued lookup ran and failed: the chat is not looked up.
    XCTAssertEqual(host.count(Methods.ModelsList.self), 2)
    host.answer(
      Methods.ModelsList.self,
      ModelList(models: [ModelSummary(id: "hermes:agent:default", name: "Quay host")]))
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    await settle()
    XCTAssertEqual(host.count(Methods.ModelsList.self), 3)
    XCTAssertEqual(model.rows[1].header, "Quay host")
  }

  // MARK: Versions

  static func versioned() -> ChatMessageDto {
    var answer = answer("a1", "Third try.")
    answer.versions = [
      ChatMessageVersionDto(
        id: "v1", content: "First try.", timestampMs: 0, model: "old-model",
        blocks: [MessageBlockDto(kind: .text, markdown: "First try.")]),
      ChatMessageVersionDto(
        id: "v2", content: "Second try.", timestampMs: 0, model: "tide-model",
        blocks: [MessageBlockDto(kind: .text, markdown: "Second try.")]),
    ]
    return answer
  }

  func testAnAnswerWithVersionsShowsItselfLastAndStepsThroughThemHere() async {
    let model = await started("chat-tide", [Self.question("q1", "Low?"), Self.versioned()])
    XCTAssertEqual(model.rows[1].pager, .init(position: 2, count: 3))
    XCTAssertEqual(model.rows[1].parts, [.markdown("Third try.")])

    model.showVersion(of: "a1", step: -1)
    XCTAssertEqual(model.rows[1].pager, .init(position: 1, count: 3))
    XCTAssertEqual(model.rows[1].parts, [.markdown("Second try.")])
    XCTAssertEqual(model.rows[1].text, "Second try.")

    model.showVersion(of: "a1", step: -1)
    XCTAssertEqual(model.rows[1].parts, [.markdown("First try.")])
    XCTAssertEqual(model.rows[1].header, "old-model", "the shown version's model")
    model.showVersion(of: "a1", step: -1)
    XCTAssertEqual(model.rows[1].pager, .init(position: 0, count: 3), "no step past the first")

    model.showVersion(of: "a1", step: 1)
    model.showVersion(of: "a1", step: 1)
    XCTAssertEqual(model.rows[1].parts, [.markdown("Third try.")])
    XCTAssertEqual(host.calls.map(\.method), ["chats.open", "events.subscribe", "chats.get"], "no server call")
  }

  func testTheChosenVersionStaysAcrossReadsAndGoesWithAnotherChat() async {
    let model = await started("chat-tide", [Self.question("q1", "Low?"), Self.versioned()])
    model.showVersion(of: "a1", step: -1)
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 2)
    XCTAssertEqual(model.rows[1].parts, [.markdown("Second try.")])

    host.answer(Methods.ChatsGet.self, Self.chat("chat-moon", [Self.question("q1", "Low?"), Self.versioned()]))
    send(.chatsOpenChanged(OpenChat(chatId: "chat-moon")), "chats.openChanged")
    await settle()
    XCTAssertEqual(model.chatId, "chat-moon")
    XCTAssertEqual(model.rows[1].parts, [.markdown("Third try.")])
  }

  // MARK: Running answers

  func testAnAnswerRunningWhenTheChatIsReadSaysThinkingUntilItsFramesArrive() async {
    let model = await started(
      "chat-tide",
      [Self.question("q1", "Low?"), Self.answer("a1", "", streaming: true, blocks: [])])
    XCTAssertEqual(model.rows[1].parts, [.thinking])
    XCTAssertFalse(model.rows[1].finished)
    XCTAssertEqual(TranscriptItems.items(model.rows).map(\.id), ["q1/p0", "a1/h", "a1/p0"], "no bar yet")

    // The subscribe replays the answer so far.
    started("chat-tide", "a1")
    append("chat-tide", "a1", 0, "Noon")
    await settle()
    XCTAssertEqual(model.rows[1].parts, [.markdown("Noon")])
    XCTAssertTrue(model.rows[1].live)

    send(
      .turnCompleted(TurnCompleted(chatId: "chat-tide", messageId: "a1", text: "Noon.")),
      "turn.completed")
    await settle()
    XCTAssertEqual(model.rows[1].parts, [.markdown("Noon.")], "the end's text, not the last frame")
  }

  func testALiveAnswersSourcesAreItsRowsBeforeItIsStored() async {
    let model = await started(
      "chat-tide",
      [Self.question("q1", "Low?"), Self.answer("a1", "", streaming: true, blocks: [])])
    XCTAssertEqual(model.rows[1].sources, [])

    let almanac = ChatSourceDto(label: "Tide almanac", url: "https://tides.invalid/almanac")
    started("chat-tide", "a1")
    blocks(
      "chat-tide", "a1",
      BlocksChange(
        from: 0,
        blocks: [
          MessageBlockDto(kind: .text, markdown: "Noon [1](conduit-cite:1)."),
          MessageBlockDto(kind: .sources, sources: [almanac]),
        ]))
    await settle()
    XCTAssertEqual(model.rows[1].sources, [almanac], "a citation in a streaming answer can open")
  }

  func testAFailedLiveAnswerShowsAnErrorRowButAStoppedOneDoesNot() async {
    let model = await started("chat-tide", [Self.question("q1", "Low?")])
    started("chat-tide", "a1")
    append("chat-tide", "a1", 0, "No")
    send(
      .turnFailed(TurnFailed(chatId: "chat-tide", messageId: "a1", code: "provider.failed", partialText: "No")),
      "turn.failed")
    await settle()
    XCTAssertEqual(
      model.rows.last?.parts, [.markdown("No"), .block(MessageBlockDto(kind: .error, error: ""))])

    started("chat-tide", "a2")
    send(
      .turnFailed(
        TurnFailed(chatId: "chat-tide", messageId: "a2", code: ErrorCode.cancelled.rawValue, partialText: "Hal")),
      "turn.failed")
    await settle()
    XCTAssertEqual(model.rows.last?.parts, [.markdown("Hal")])
  }

  // MARK: Failing and older messages

  func testAFailedFirstReadIsRetriedOnAsk() async {
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "chat-tide"))
    host.fail(Methods.ChatsGet.self, .internal)
    let model = model()
    await model.start()
    await settle()
    XCTAssertEqual(model.status, .failed(.internal))

    host.answer(Methods.ChatsGet.self, Self.chat("chat-tide", [Self.question("q1", "Low?")]))
    await model.retry()
    await settle()
    XCTAssertEqual(model.status, .ready)
    XCTAssertEqual(model.rows.map(\.id), ["q1"])
  }

  func testShowEarlierPrependsTheOlderPage() async {
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "chat-tide"))
    host.answer(
      Methods.ChatsGet.self,
      Self.chat("chat-tide", [Self.question("q2", "High?"), Self.answer("a2", "Six.")], hasOlder: true))
    let model = model()
    await model.start()
    await settle()
    XCTAssertTrue(model.olderRemain)

    host.answer(
      Methods.ChatsLoadOlder.self,
      ChatOlderResult(messages: [Self.question("q1", "Low?"), Self.answer("a1", "Noon.")], hasOlder: false))
    try? await model.loadOlder()
    XCTAssertEqual(host.params(Methods.ChatsLoadOlder.self).map(\.id), ["chat-tide"])
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1", "q2", "a2"])
    XCTAssertFalse(model.olderRemain)
    // The same model answered both: only the first names it now.
    XCTAssertEqual(model.rows.map(\.header), [nil, "tide-model", nil, nil])
  }

  func testANewChatHasNoRowsAndSubscribesToNothing() async {
    let model = await started(nil)
    XCTAssertEqual(model.status, .newChat)
    XCTAssertEqual(subscribed(), [[]])
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 0)
    XCTAssertEqual(model.rows, [])
  }

  func testAFailedOpenIsTriedAgainAfterADelay() async {
    host.answers[Methods.ChatsOpen.name] = [
      .failure(RpcError(code: .daemonUnavailable, debugMessage: "starting")),
      .success(OpenChat(chatId: "chat-tide")),
    ]
    host.answer(Methods.ChatsGet.self, Self.chat("chat-tide", [Self.question("q1", "Hello")]))
    let model = model()
    await model.start()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsOpen.self), 2)
    XCTAssertEqual(slept, [.milliseconds(500)])
    XCTAssertEqual(subscribed(), [["chat-tide"]])
    XCTAssertEqual(model.status, .ready)
  }

  func testAnOpenThatKeepsFailingSaysSoAfterThreeTries() async {
    host.fail(Methods.ChatsOpen.self, .daemonUnavailable)
    let model = model()
    await model.start()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsOpen.self), 3)
    XCTAssertEqual(model.status, .failed(.daemonUnavailable))
  }

  func testAServerIdGivenWhileTheOpenIsOutIsKeptForItsReply() async {
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "local:tide"))
    host.hold(Methods.ChatsOpen.self)
    host.answer(Methods.ChatsGet.self, Self.chat("chat-tide", [Self.question("q1", "Hello")]))
    let model = model()
    Task { await model.start() }
    let held = await host.untilHeld(Methods.ChatsOpen.self)
    XCTAssertTrue(held)
    send(.routeRemap(RouteRemap(fromId: "local:tide", toId: "chat-tide")), "route.remap")
    host.release(Methods.ChatsOpen.self)
    await settle()
    XCTAssertEqual(model.chatId, "chat-tide")
    XCTAssertEqual(subscribed(), [["chat-tide"]])
    XCTAssertEqual(host.params(Methods.ChatsGet.self).map(\.id), ["chat-tide"])
  }

  func testOneSubscribeGoesOutAtATimeAndTheNewestChatWins() async {
    let model = await started("chat-tide", [Self.question("q1", "Hello")])
    host.answer(Methods.ChatsGet.self, Self.chat("chat-moon", []))
    host.hold(Methods.EventsSubscribe.self)
    send(.chatsOpenChanged(OpenChat(chatId: "chat-reef")), "chats.openChanged")
    let held = await host.untilHeld(Methods.EventsSubscribe.self)
    XCTAssertTrue(held)
    send(.chatsOpenChanged(OpenChat(chatId: "chat-moon")), "chats.openChanged")
    await settle()
    XCTAssertEqual(subscribed(), [["chat-tide"], ["chat-reef"]], "one out at a time")
    host.release(Methods.EventsSubscribe.self)
    await settle()
    host.release(Methods.EventsSubscribe.self)
    await settle()
    XCTAssertEqual(subscribed(), [["chat-tide"], ["chat-reef"], ["chat-moon"]])
    XCTAssertEqual(model.chatId, "chat-moon")
    XCTAssertEqual(host.params(Methods.ChatsGet.self).map(\.id).last, "chat-moon")
    XCTAssertFalse(host.params(Methods.ChatsGet.self).map(\.id).contains("chat-reef"), "a chat left is not read")
  }

  // MARK: Streaming

  func testAnAnswerStreamsIntoItsRowAndTakesItsFinalTextAndBlocksFromItsEnd() async {
    let model = await started("chat-tide", [Self.question("q1", "Tell me about tides")])
    host.answer(
      Methods.ChatsGet.self,
      Self.chat(
        "chat-tide", [Self.question("q1", "Tell me about tides"), Self.answer("a1", "Tides", streaming: true)]),
      Self.chat(
        "chat-tide", [Self.question("q1", "Tell me about tides"), Self.answer("a1", "Tides rise twice a day.")]))
    started("chat-tide", "a1")
    await settle()
    XCTAssertEqual(milestones.last, .fetched(messages: 2), "the question is read with the answer")
    append("chat-tide", "a1", 0, "Tides")
    blocks("chat-tide", "a1", BlocksChange(from: 0, blocks: [MessageBlockDto(kind: .text, markdown: "Tides")]))
    append("chat-tide", "a1", 5, " rise twice a day.\n")
    blocks("chat-tide", "a1", BlocksChange(from: 0, grow: TextAppend(offset: 5, text: " rise twice a day.\n")))
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1"])
    XCTAssertTrue(model.rows[1].live)
    XCTAssertEqual(model.rows[1].parts, [.markdown("Tides rise twice a day.\n")])
    XCTAssertEqual(Set(liveTold), ["a1"])
    XCTAssertEqual(model.live["a1"]?.text, "Tides rise twice a day.\n")

    // The last frame ended in a newline the final text drops: the end's
    // text is the answer's.
    send(
      .turnCompleted(TurnCompleted(chatId: "chat-tide", messageId: "a1", text: "Tides rise twice a day.")),
      "turn.completed")
    XCTAssertEqual(model.live["a1"]?.finalText, "Tides rise twice a day.")
    XCTAssertEqual(model.live["a1"]?.ended, true)
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 3, "the stored copy is read at the end")
    XCTAssertNil(model.live["a1"], "the stored copy holds the finished answer")
    XCTAssertEqual(model.rows[1].parts, [.markdown("Tides rise twice a day.")])
    XCTAssertFalse(model.rows[1].live)
    XCTAssertEqual(milestones.filter { if case .started = $0 { true } else { false } }, [.started("a1")])
    XCTAssertEqual(milestones.filter { if case .ended = $0 { true } else { false } }, [.ended("a1")])
  }

  func testAnAnswerNotYetStoredIsAddedAfterTheStoredRows() async {
    let model = await started("chat-tide", [Self.question("q1", "Tell me about tides")])
    started("chat-tide", "a1")
    append("chat-tide", "a1", 0, "Tides")
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1"])
    XCTAssertEqual(model.rows[1].parts, [.markdown("Tides")], "the text until blocks come")
  }

  func testAFrameOutOfStepAsksForAResetOnce() async {
    let model = await started("chat-tide", [])
    started("chat-tide", "a1")
    append("chat-tide", "a1", 0, "Tides")
    append("chat-tide", "a1", 40, " lost")
    append("chat-tide", "a1", 50, " lost again")
    await settle()
    XCTAssertEqual(subscribed(), [["chat-tide"], ["chat-tide"]])
    append("chat-tide", "a1", 0, "Tides rise")
    XCTAssertEqual(model.live["a1"]?.text, "Tides rise")
  }

  /// An answer whose frames were lost still has its end's own text, should
  /// the stored copy not be read.
  func testAnAnswerThatEndsOutOfStepShowsItsEndsText() async {
    let model = await started("chat-tide", [])
    started("chat-tide", "a1")
    append("chat-tide", "a1", 0, "Tides")
    append("chat-tide", "a1", 40, " lost")
    host.fail(Methods.ChatsGet.self, .internal)
    send(
      .turnCompleted(TurnCompleted(chatId: "chat-tide", messageId: "a1", text: "Tides rise twice a day.")),
      "turn.completed")
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["a1"])
    XCTAssertEqual(model.rows.last?.parts, [.markdown("Tides rise twice a day.")])
  }

  /// The host sends `turn.started` again on each subscribe of a session
  /// that asked for new-only frames: an answer heard starting twice is one
  /// row, and keeps what it had.
  func testAnAnswerHeardStartingAgainIsStillOneRow() async {
    let model = await started("chat-tide", [])
    started("chat-tide", "a1")
    append("chat-tide", "a1", 0, "Tides")
    started("chat-tide", "a1")
    XCTAssertEqual(model.rows.map(\.id), ["a1"])
    XCTAssertEqual(model.live["a1"]?.text, "Tides", "kept until the reset frame comes")
    append("chat-tide", "a1", 0, "Tides rise")
    XCTAssertEqual(model.rows.map(\.id), ["a1"])
    XCTAssertEqual(model.live["a1"]?.text, "Tides rise")
    XCTAssertEqual(milestones.filter { $0 == .started("a1") }.count, 1)
  }

  func testAnotherChatsFramesAreIgnored() async {
    let model = await started("chat-tide", [])
    started("chat-reef", "r1")
    append("chat-reef", "r1", 0, "Coral")
    XCTAssertEqual(model.rows, [])
    XCTAssertEqual(liveTold, [])
  }

  func testAFailedAnswerKeepsWhatStreamedAndSaysWhy() async {
    let model = await started("chat-tide", [])
    host.answer(Methods.ChatsGet.self, Self.chat("chat-tide", [Self.answer("a1", "Tides", streaming: true)]))
    started("chat-tide", "a1")
    append("chat-tide", "a1", 0, "Tides")
    send(
      .turnFailed(TurnFailed(chatId: "chat-tide", messageId: "a1", code: "network", partialText: "Tides")),
      "turn.failed")
    XCTAssertEqual(model.live["a1"]?.failure, "network")
    XCTAssertEqual(model.live["a1"]?.ended, true)
  }

  func testAHeldAnswerIsDropped() async {
    let model = await started("chat-tide", [])
    started("chat-tide", "a1")
    send(.turnFinished(TurnFinished(chatId: "chat-tide", messageId: "a1", ok: true, held: true)), "turn.finished")
    XCTAssertNil(model.live["a1"])
  }

  // MARK: Following the app's chat

  func testAnotherChatOpenedInTheAppReplacesEverything() async {
    let model = await started("chat-tide", [Self.question("q1", "Hello")])
    host.answer(Methods.ChatsGet.self, Self.chat("chat-reef", [Self.question("r1", "Coral?")]))
    started("chat-tide", "a1")
    send(.chatsOpenChanged(OpenChat(chatId: "chat-reef")), "chats.openChanged")
    await settle()
    XCTAssertEqual(model.chatId, "chat-reef")
    XCTAssertEqual(model.live, [:])
    XCTAssertEqual(model.rows.map(\.id), ["r1"])
    XCTAssertEqual(subscribed().last, ["chat-reef"])
  }

  func testTheChatGivenANewIdKeepsItsRowsAndFollowsTheNewId() async {
    let model = await started("local:tide", [Self.question("q1", "Hello")])
    send(.routeRemap(RouteRemap(fromId: "local:tide", toId: "chat-tide")), "route.remap")
    await settle()
    XCTAssertEqual(model.chatId, "chat-tide")
    XCTAssertEqual(model.rows.map(\.id), ["q1"])
    XCTAssertEqual(subscribed(), [["local:tide"], ["chat-tide"]])
    started("chat-tide", "a1")
    append("chat-tide", "a1", 0, "Hi")
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1"])
  }

  func testAChangeToThisChatIsReadAgainAndAnotherChatsIsNot() async {
    let model = await started("chat-tide", [])
    defer { withExtendedLifetime(model) {} }
    send(.chatsChanged(ChatsChanged(chatId: "chat-reef")), "chats.changed")
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 1)
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 2)
    send(.chatsChanged(ChatsChanged()), "chats.changed")
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 3)
  }

  func testReadsDoNotPileUpOneIsOutAndOneWaits() async {
    let model = await started("chat-tide", [])
    defer { withExtendedLifetime(model) {} }
    host.hold(Methods.ChatsGet.self)
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    let held = await host.untilHeld(Methods.ChatsGet.self)
    XCTAssertTrue(held)
    // Three more while that read is out: one more read, after it.
    for _ in 0..<3 { send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed") }
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 2)
    host.release(Methods.ChatsGet.self)
    await settle()
    host.release(Methods.ChatsGet.self)
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 3)
  }

  func testANewSessionDropsTheFramesAndFollowsTheAppAgain() async {
    let model = await started("chat-tide", [])
    started("chat-tide", "a1")
    append("chat-tide", "a1", 0, "Tides")
    host.emit(.connected(ChatListModelTests.handshake))
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsOpen.self), 2)
    XCTAssertEqual(model.live, [:])
    // The new session sends the answer so far from a reset.
    append("chat-tide", "a1", 0, "Tides rise")
    XCTAssertEqual(model.live["a1"]?.text, "Tides rise")
  }

  func testStoppingSubscribesToNothingAndHearsNoMore() async {
    let model = await started("chat-tide", [Self.question("q1", "Hello")])
    XCTAssertEqual(model.stored.count, 1)
    await model.stop()
    XCTAssertEqual(model.stored.count, 0, "no copy of the chat is kept")
    XCTAssertEqual(subscribed().last, [])
    started("chat-tide", "a1")
    append("chat-tide", "a1", 0, "Tides")
    XCTAssertEqual(model.live, [:])
  }

  func testSendGoesToTheAppsOpenChat() async throws {
    let model = await started("chat-tide", [])
    host.answer(
      Methods.TurnsSend.self,
      SendTurnAccepted(chatId: "chat-tide", userMessageId: "q9", assistantMessageId: "a9"))
    try await model.send("A long survey, please")
    let sent = host.params(Methods.TurnsSend.self)
    XCTAssertEqual(sent.map(\.chatId), ["chat-tide"])
    XCTAssertEqual(sent.map(\.openChat), [true])
    XCTAssertEqual(sent.map(\.text), ["A long survey, please"])
    XCTAssertEqual(sent.map(\.shownTray), [nil], "names no tray unless asked")
  }

  func testSendNamesTheTrayThePageShowed() async throws {
    let model = await started("chat-tide", [])
    host.answer(
      Methods.TurnsSend.self,
      SendTurnAccepted(chatId: "chat-tide", userMessageId: "q9", assistantMessageId: "a9"))
    try await model.send(
      "", files: [ChatFileDto(name: "shore.png", image: true)],
      shownTray: ["file:/tmp/conduit-native-picks/u-shore.png", "context:w1"])
    try await model.send("Low tide?", shownTray: [])
    let sent = host.params(Methods.TurnsSend.self)
    XCTAssertEqual(
      sent.map(\.shownTray),
      [["file:/tmp/conduit-native-picks/u-shore.png", "context:w1"], []],
      "the keys as shown, and an empty tray named as empty")
    XCTAssertEqual(sent.map(\.text), ["", "Low tide?"])
  }

  // MARK: Sending from the page (T1b)

  func testASentQuestionShowsAtOnceAndGivesWayToTheStoredOne() async throws {
    let model = await started("chat-tide", [Self.question("q1", "Low tide?"), Self.answer("a1", "Noon.")])
    host.answer(
      Methods.TurnsSend.self,
      SendTurnAccepted(chatId: "chat-tide", userMessageId: "q2", assistantMessageId: "a2"))
    host.hold(Methods.TurnsSend.self)
    let sending = Task { try await model.send("And high tide?") }
    let held = await host.untilHeld(Methods.TurnsSend.self)
    XCTAssertTrue(held)
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1", "sent/1"], "drawn from the tap")
    XCTAssertEqual(model.rows.last?.parts, [.plain("And high tide?")])
    XCTAssertEqual(model.sentQuestionId, "sent/1")
    host.release(Methods.TurnsSend.self)
    _ = try await sending.value

    host.answer(
      Methods.ChatsGet.self,
      Self.chat(
        "chat-tide",
        [
          Self.question("q1", "Low tide?"), Self.answer("a1", "Noon."),
          Self.question("q2", "And high tide?"), Self.answer("a2", "", streaming: true),
        ]))
    started("chat-tide", "a2")
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1", "q2", "a2"], "one question, the stored one")
    XCTAssertEqual(model.sentQuestionId, "q2", "the pin follows it")
  }

  func testAStoredQuestionReadBeforeTheSendIsAnsweredIsTheSentOne() async throws {
    let model = await started("chat-tide", [Self.question("q1", "And high tide?")])
    host.answer(
      Methods.TurnsSend.self,
      SendTurnAccepted(chatId: "chat-tide", userMessageId: "q2", assistantMessageId: "a2"))
    host.hold(Methods.TurnsSend.self)
    let sending = Task { try await model.send("And high tide?") }
    _ = await host.untilHeld(Methods.TurnsSend.self)
    host.answer(
      Methods.ChatsGet.self,
      Self.chat(
        "chat-tide",
        [Self.question("q1", "And high tide?"), Self.question("q2", "And high tide? ")]))
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    await settle()
    XCTAssertEqual(
      model.rows.map(\.id), ["q1", "q2"],
      "a new question with its words is the one sent, an older one with the same words is not")
    host.release(Methods.TurnsSend.self)
    _ = try await sending.value
    XCTAssertEqual(model.rows.map(\.id), ["q1", "q2"])
  }

  func testARefusedSendShowsTheQuestionNotSentUntilTheNextSend() async {
    let model = await started("chat-tide", [])
    host.fail(Methods.TurnsSend.self, .unsupported)
    do {
      try await model.send("Spring tides?")
      XCTFail("refused")
    } catch {}
    XCTAssertEqual(model.rows.map(\.id), ["sent/1"])
    XCTAssertEqual(model.rows[0].notSent, .noModels)

    host.answer(
      Methods.TurnsSend.self,
      SendTurnAccepted(chatId: "chat-tide", userMessageId: "q1", assistantMessageId: "a1"))
    _ = try? await model.send("Spring tides?")
    XCTAssertEqual(model.rows.map(\.id), ["sent/2"], "the next send replaces it")
    XCTAssertNil(model.rows[0].notSent)
  }

  func testAQuestionWithFilesShowsThemFromTheTapAndKeepsThemWhenRefused() async {
    let model = await started("chat-tide", [])
    let files = [ChatFileDto(name: "shore.png", image: true), ChatFileDto(name: "tides.pdf")]
    host.fail(Methods.TurnsSend.self, .conflict)
    do {
      try await model.send("", files: files)
      XCTFail("refused")
    } catch {}
    XCTAssertEqual(model.rows.map(\.id), ["sent/1"])
    XCTAssertEqual(model.rows[0].files, files, "the files it took")
    XCTAssertEqual(model.rows[0].parts, [], "no empty bubble for a message of files alone")
    XCTAssertEqual(
      TranscriptItems.items(model.rows).map(\.id), ["sent/1/files", "sent/1/notSent"],
      "its files, and why it did not go")

    host.answer(
      Methods.TurnsSend.self,
      SendTurnAccepted(chatId: "chat-tide", userMessageId: "q1", assistantMessageId: "a1"))
    _ = try? await model.send("Low tide?", files: [files[0]])
    XCTAssertEqual(model.rows[0].files, [files[0]])
    XCTAssertEqual(model.rows[0].parts, [.plain("Low tide?")])
  }

  func testAStoredQuestionOfFilesAloneDrawsItsFilesAndNoBubble() async {
    var files = Self.question("q1", "")
    files.files = [ChatFileDto(name: "shore.png", image: true)]
    var both = Self.question("q2", "Low tide?")
    both.files = [ChatFileDto(name: "tides.pdf")]
    let model = await started("chat-tide", [files, Self.answer("a1", "Noon."), both])
    XCTAssertEqual(model.rows[0].parts, [], "no empty bubble under its files")
    XCTAssertEqual(model.rows[0].files, files.files)
    XCTAssertEqual(model.rows[2].parts, [.plain("Low tide?")])
    XCTAssertEqual(
      TranscriptItems.items(model.rows).filter { $0.row == "q1" }.map(\.id), ["q1/files"])
  }

  func testASendTheStandardPageTakesOrAnotherChatTookLeavesNoRow() async {
    let model = await started("chat-tide", [])
    for reason in ["composerHolds", "closed"] {
      host.answers[Methods.TurnsSend.name] = [
        .failure(RpcError(code: .conflict, args: ["reason": reason]))
      ]
      do {
        try await model.send("Neap tides?")
        XCTFail("refused")
      } catch {
        XCTAssertEqual(NotSent(error), reason == "closed" ? .chatClosed : .composerHolds)
      }
      XCTAssertEqual(model.rows.map(\.id), [], reason)
    }
  }

  func testAQuestionSentInANewChatStaysAsTheChatOpensUnderItsId() async throws {
    let model = await started(nil)
    host.answer(
      Methods.TurnsSend.self,
      SendTurnAccepted(chatId: "chat-new", userMessageId: "q1", assistantMessageId: "a1"))
    host.answer(Methods.ChatsGet.self, Self.chat("chat-new", []))
    host.hold(Methods.TurnsSend.self)
    let sending = Task { try await model.send("First words") }
    _ = await host.untilHeld(Methods.TurnsSend.self)
    send(.chatsOpenChanged(OpenChat(chatId: "chat-new")), "chats.openChanged")
    await settle()
    XCTAssertEqual(model.chatId, "chat-new")
    XCTAssertEqual(model.rows.map(\.id), ["sent/1"], "the new chat's question is its own")
    host.release(Methods.TurnsSend.self)
    _ = try await sending.value

    send(.chatsOpenChanged(OpenChat(chatId: "chat-reef")), "chats.openChanged")
    await settle()
    XCTAssertEqual(model.rows.map(\.id), [], "another chat drops it")
    XCTAssertNil(model.sentQuestionId)
  }

  func testStopAndRegenerateActOnTheOpenChat() async throws {
    let model = await started("chat-tide", [Self.question("q1", "Low?"), Self.answer("a1", "Noon.")])
    host.answer(Methods.TurnsStop.self, StoppedResult(stopped: true))
    host.answer(
      Methods.TurnsRegenerate.self,
      SendTurnAccepted(chatId: "chat-tide", userMessageId: "q1", assistantMessageId: "a2"))
    try await model.stopAnswering()
    try await model.regenerate("a1")
    XCTAssertEqual(host.params(Methods.TurnsStop.self), [StopTurn(chatId: "chat-tide")])
    XCTAssertEqual(
      host.params(Methods.TurnsRegenerate.self), [RegenerateTurn(chatId: "chat-tide", messageId: "a1")],
      "no model and no switches: the app's stand")
  }

  func testCopyDeleteAndEditActOnTheOpenChat() async throws {
    let model = await started(
      "chat-tide",
      [
        Self.question("q1", "Low?"), Self.answer("a1", "Noon."), Self.answer("a2", "Then dusk."),
        Self.question("q2", "High?"),
        ChatMessageDto(
          id: "a3", role: "assistant", content: "Dawn.", timestampMs: 0, model: "tide-model",
          versions: [ChatMessageVersionDto(id: "v1", content: "Late.", timestampMs: 0)],
          blocks: [MessageBlockDto(kind: .text, markdown: "Dawn.")]),
      ])
    XCTAssertEqual(model.rows[2].group, ["a1", "a2"], "one response, its bar on the last row")
    host.answer(Methods.MessagesCopyText.self, MessageCopyText(text: "Noon.\n\nThen dusk."))
    host.answer(Methods.MessagesDelete.self, MessagesDeleted(count: 2))
    host.answer(
      Methods.TurnsEdit.self,
      SendTurnAccepted(chatId: "chat-tide", userMessageId: "q3", assistantMessageId: "a4"))

    let copied = try await model.copyText(of: "a2")
    XCTAssertEqual(copied, "Noon.\n\nThen dusk.")
    model.showVersion(of: "a3", step: -1)
    XCTAssertEqual(model.rows[4].version, 0)
    _ = try await model.copyText(of: "a3")
    _ = try await model.copyText(of: "q1")
    XCTAssertEqual(
      host.params(Methods.MessagesCopyText.self),
      [
        MessageCopyRef(chatId: "chat-tide", messageIds: ["a1", "a2"]),
        MessageCopyRef(chatId: "chat-tide", messageIds: ["a3"], version: 0),
        MessageCopyRef(chatId: "chat-tide", messageIds: ["q1"]),
      ], "a grouped response in order; the version shown by its index")
    XCTAssertEqual(model.messageRef(of: "a3")?.messageIds, ["a3"])

    let response = try model.deleteTarget(of: "a2")
    let count = try await model.deleteCount(response)
    XCTAssertEqual(count, 2)
    try await model.delete(response, of: "a2")
    try await model.delete(model.deleteTarget(of: "q2"), of: "q2")
    XCTAssertEqual(
      host.params(Methods.MessagesDelete.self),
      [
        DeleteMessages(chatId: "chat-tide", messageIds: ["a1", "a2"], dryRun: true),
        DeleteMessages(chatId: "chat-tide", messageIds: ["a1", "a2"]),
        DeleteMessages(chatId: "chat-tide", messageIds: ["q2"]),
      ], "a response goes whole, whichever version shows")

    try await model.edit("q2", text: " Higher? ")
    XCTAssertEqual(
      host.params(Methods.TurnsEdit.self), [EditTurn(chatId: "chat-tide", messageId: "q2", text: "Higher?")],
      "no model and no switches: the app's stand")
  }

  func testADeleteTakesWhatWasConfirmedOrAsksAgain() async throws {
    let model = await started("chat-tide", [Self.question("q1", "Low?"), Self.answer("a2", "Dusk.")])
    let confirmed = try model.deleteTarget(of: "a2")
    XCTAssertEqual(confirmed.messageIds, ["a2"])
    // An earlier answer of the same response arrives while the person reads
    // the confirmation: the response is two messages now.
    host.answer(
      Methods.ChatsGet.self,
      Self.chat("chat-tide", [Self.question("q1", "Low?"), Self.answer("a1", "Noon."), Self.answer("a2", "Dusk.")]))
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    await settle()
    XCTAssertEqual(model.rows.last?.group, ["a1", "a2"])
    do {
      try await model.delete(confirmed, of: "a2")
      XCTFail("deleted more than was confirmed")
    } catch is DeleteTargetChanged {}
    XCTAssertEqual(host.params(Methods.MessagesDelete.self), [], "nothing deleted: the page asks again")
  }

  func testReadAloudIsOfferedForAResponseWhoseTextIsOnAnEarlierRow() async {
    let model = await started(
      "chat-tide",
      [
        Self.question("q1", "Low?"), Self.answer("a1", "Noon."),
        Self.answer("a2", "", blocks: [MessageBlockDto(kind: .reasoning, body: "Read the tide chart.")]),
      ])
    XCTAssertEqual(model.rows.last?.group, ["a1", "a2"])
    XCTAssertTrue(
      (model.rows.last!.bar.inline + model.rows.last!.bar.more).contains { $0.action == .tts },
      "the response reads as one, as Copy takes it")
  }

  func testTheBarAndTheMenuFollowTheCoresRulesForTheChat() async {
    let usage = ChatUsageDto(generationTokens: 12)
    let model = await started(
      "chat-tide",
      [
        Self.question("q1", "Low?"),
        ChatMessageDto(
          id: "a1", role: "assistant", content: "Noon.", timestampMs: 0, model: "tide-model",
          usage: usage, blocks: [MessageBlockDto(kind: .text, markdown: "Noon.")]),
      ])
    func bar() -> (inline: [AnswerAction], more: [AnswerAction]) {
      (model.rows[1].bar.inline.map(\.action), model.rows[1].bar.more.map(\.action))
    }
    XCTAssertEqual(model.rows[0].menu, [.edit, .copy, .delete])
    XCTAssertEqual(bar().inline, [.copy, .tts, .regenerate])
    XCTAssertEqual(bar().more, [.usage, .share, .delete], "Share and Delete in More by themselves")
    XCTAssertEqual(model.rows[1].usage, usage)

    model.messageFacts.inlineActions = ["delete", "copy", "fork"]
    XCTAssertEqual(bar().inline, [.delete, .copy], "the person's choice, what the page serves of it")
    XCTAssertEqual(bar().more, [.tts, .regenerate, .usage, .share])
    model.messageFacts.inlineActions = nil

    model.messageFacts.deletes = false
    XCTAssertEqual(model.rows[0].menu, [.edit, .copy], "LibreChat: no Delete")
    XCTAssertFalse(bar().more.contains(.delete))
    model.regenerates = false
    XCTAssertEqual(model.rows[0].menu, [.copy], "a coding agent's chat: no Edit")
    model.messageFacts = MessageFacts(editing: "q1")
    XCTAssertEqual(model.rows[0].menu, [], "no menu on the question being edited")

    model.messageFacts = MessageFacts(readAloudMessageId: "a1", readAloud: .speaking)
    XCTAssertEqual(model.rows[1].bar.inline[1], AnswerActionState(action: .tts, enabled: true, showsStop: true))
    model.messageFacts = MessageFacts(readAloudMessageId: "a1", readAloud: .failed)
    XCTAssertEqual(model.rows[1].bar.inline[1], AnswerActionState(action: .tts, enabled: true, showsStop: false))
    model.messageFacts = MessageFacts(readAloudUsable: false)
    XCTAssertEqual(model.rows[1].bar.inline[1], AnswerActionState(action: .tts, enabled: false, showsStop: false))
  }

  func testRegenerateIsOfferedOnAFinishedAnswerAndHeldWhileAnotherRuns() async {
    let model = await started(
      "chat-tide",
      [
        Self.question("q1", "Low?"), Self.answer("a1", "Noon."),
        Self.question("q2", "Coder?"), Self.answer("a2", "Done.", model: "agent:box:codex:gpt"),
      ])
    XCTAssertEqual(model.rows[1].regenerate, .offered(enabled: true, retry: false))
    XCTAssertEqual(model.rows[3].regenerate, .hidden, "a coding agent's answer")
    model.regenerates = false
    XCTAssertEqual(model.rows[1].regenerate, .hidden, "a coding agent's chat")
    model.regenerates = true

    host.answer(
      Methods.ChatsGet.self,
      Self.chat(
        "chat-tide",
        [
          Self.question("q1", "Low?"), Self.answer("a1", "Noon."),
          Self.question("q2", "Coder?"), Self.answer("a2", "", streaming: true),
        ]))
    started("chat-tide", "a2")
    await settle()
    XCTAssertEqual(model.rows[1].regenerate, .offered(enabled: false, retry: false))
  }

  func testALiveFrameOfALaterHermesGroupMemberKeepsItsToolsMergedOnTheFirstRow() async {
    func status(_ tool: String) -> MessageStatusDto {
      MessageStatusDto(description: tool, action: "hermes_tool_\(tool)", done: true)
    }
    func answer(_ id: String, _ statuses: [MessageStatusDto], streaming: Bool = false) -> ChatMessageDto {
      ChatMessageDto(
        id: id, role: "assistant", content: "", timestampMs: 0, model: "hermes", streaming: streaming,
        blocks: [MessageBlockDto(kind: .status, statuses: statuses)])
    }
    let messages = [
      Self.question("q1", "Check the gauge"), answer("a1", [status("terminal")]),
      answer("a2", [status("web_search")], streaming: true),
    ]
    let model = await started("chat-tide", messages)
    started("chat-tide", "a2")
    await settle()
    liveTold = []
    blocks(
      "chat-tide", "a2",
      BlocksChange(from: 0, blocks: [MessageBlockDto(kind: .status, statuses: [status("web_search"), status("read_file")])]))

    let tools = [status("terminal"), status("web_search"), status("read_file")]
    XCTAssertEqual(
      model.rows[1].parts,
      [.block(MessageBlockDto(kind: .status, summary: "terminal, web_search, read_file", pending: false, statuses: tools))],
      "the group's lines stay merged on its first row")
    XCTAssertEqual(model.rows[2].parts, [], "the live member draws no line of its own")
    XCTAssertEqual(liveTold, ["a1", "a2"])
  }

  // MARK: Simulator pass 1 (T1b)

  func testANewChatGettingItsIdAndThenItsServerIdIsTheSameConversation() async throws {
    let model = await started(nil)
    let first = model.conversation
    host.answer(
      Methods.TurnsSend.self,
      SendTurnAccepted(chatId: "local:tide", userMessageId: "q1", assistantMessageId: "a1"))
    host.answer(Methods.ChatsGet.self, Self.chat("local:tide", []))
    try await model.send("First words")
    send(.chatsOpenChanged(OpenChat(chatId: "local:tide")), "chats.openChanged")
    await settle()
    send(.routeRemap(RouteRemap(fromId: "local:tide", toId: "chat-tide")), "route.remap")
    await settle()
    XCTAssertEqual(model.chatId, "chat-tide")
    XCTAssertEqual(model.conversation, first, "the page pins, it does not land again")

    send(.chatsOpenChanged(OpenChat(chatId: "chat-reef")), "chats.openChanged")
    await settle()
    XCTAssertNotEqual(model.conversation, first, "another chat")
  }

  func testOnlyTheLastRepliesStreamingHoldRegenerateAsTheCoreRuleSays() async {
    let model = await started(
      "chat-tide",
      [
        Self.question("q1", "Low?"), Self.answer("a1", "Noon", streaming: true),
        Self.question("q2", "High?"), Self.answer("a2", "Six."),
      ])
    XCTAssertFalse(model.answering, "a stray streaming flag above the last question")
    XCTAssertEqual(model.rows[3].regenerate, .offered(enabled: true, retry: false))
  }

  func testALiveAnswerTheStoredCopyHoldsFinishedEndsWithoutItsEndEvent() async {
    let model = await started("chat-tide", [Self.question("q1", "Low?")])
    var told: [Bool] = []
    model.onAnswering = { told.append($0) }
    host.answer(
      Methods.ChatsGet.self,
      Self.chat("chat-tide", [Self.question("q1", "Low?"), Self.answer("a1", "", streaming: true)]),
      Self.chat(
        "chat-tide",
        [
          Self.question("q1", "Low?"), Self.answer("a1", "Noon."),
          Self.question("q2", "High?"), Self.answer("a2", "", streaming: true),
        ]),
      Self.chat(
        "chat-tide",
        [
          Self.question("q1", "Low?"), Self.answer("a1", "Noon."),
          Self.question("q2", "High?"), Self.answer("a2", "Six."),
        ]))
    started("chat-tide", "a1")
    await settle()
    XCTAssertTrue(model.answering)
    // Stopped before it showed anything: no end reached the page. The next
    // turn's read finds the app's transcript done with it.
    started("chat-tide", "a2")
    await settle()
    XCTAssertNil(model.live["a1"], "the chat says it is done")
    send(.turnCompleted(TurnCompleted(chatId: "chat-tide", messageId: "a2", text: "Six.")), "turn.completed")
    await settle()
    XCTAssertFalse(model.answering)
    XCTAssertEqual(model.rows[1].regenerate, .offered(enabled: true, retry: false))
    XCTAssertEqual(told, [true, false])
  }

  func testWhenTheAppSaysNothingRunsAStuckAnswerIsReadAgain() async {
    let model = await started("chat-tide", [Self.question("q1", "Low?")])
    host.answer(
      Methods.ChatsGet.self,
      Self.chat("chat-tide", [Self.question("q1", "Low?"), Self.answer("a1", "", streaming: true)]),
      Self.chat("chat-tide", [Self.question("q1", "Low?"), Self.answer("a1", "Noon.")]))
    started("chat-tide", "a1")
    await settle()
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    await settle()
    XCTAssertTrue(model.answering, "a change while it runs waits for its end")
    model.appIsIdle()
    await settle()
    XCTAssertFalse(model.answering)
    XCTAssertNil(model.live["a1"])
  }

  // MARK: Review round 1 (#1524)

  func testOpeningAnotherChatWhileANewChatsFirstSendWaitsDropsTheQuestion() async throws {
    let model = await started(nil)
    let first = model.conversation
    host.answer(
      Methods.TurnsSend.self,
      SendTurnAccepted(chatId: "chat-new", userMessageId: "q1", assistantMessageId: "a1"))
    host.answer(Methods.ChatsGet.self, Self.chat("chat-reef", [Self.question("r1", "Reef?")]))
    host.hold(Methods.TurnsSend.self)
    host.hold(Methods.ChatsGet.self)
    let sending = Task { try await model.send("First words") }
    _ = await host.untilHeld(Methods.TurnsSend.self)
    // The person opens an existing chat from the sidebar meanwhile.
    send(.chatsOpenChanged(OpenChat(chatId: "chat-reef")), "chats.openChanged")
    _ = await host.untilHeld(Methods.ChatsGet.self)
    // Not told yet from the chat the send makes, which keeps its question
    // from the first frame.
    XCTAssertEqual(model.rows.map(\.id), ["sent/1"])
    XCTAssertEqual(model.conversation, first, "not decided before the chat is read")
    host.release(Methods.ChatsGet.self)
    await settle()
    XCTAssertTrue(host.holding(Methods.TurnsSend.self), "the send is still out")
    XCTAssertEqual(model.rows.map(\.id), ["r1"], "decided at the chat's read: it holds its own messages")
    XCTAssertNil(model.sentQuestionId)
    XCTAssertNotEqual(model.conversation, first, "another conversation: it lands at its end")
    let decided = model.conversation
    host.release(Methods.TurnsSend.self)
    _ = try await sending.value
    await settle()
    XCTAssertEqual(model.chatId, "chat-reef")
    XCTAssertEqual(model.rows.map(\.id), ["r1"], "not the new chat's question")
    XCTAssertNil(model.sentQuestionId)
    XCTAssertEqual(model.conversation, decided)
  }

  func testTheChatAFirstSendMadeShowsItsQuestionAtEveryStep() async throws {
    let model = await started(nil)
    let first = model.conversation
    host.answer(
      Methods.TurnsSend.self,
      SendTurnAccepted(chatId: "chat-new", userMessageId: "q1", assistantMessageId: "a1"))
    host.answer(
      Methods.ChatsGet.self, Self.chat("chat-new", []),
      Self.chat("chat-new", [Self.question("q1", "First words"), Self.answer("a1", "", streaming: true)]))
    host.hold(Methods.TurnsSend.self)
    host.hold(Methods.ChatsGet.self)
    let sending = Task { try await model.send("First words") }
    _ = await host.untilHeld(Methods.TurnsSend.self)
    XCTAssertEqual(model.rows.map(\.id), ["sent/1"], "before its chat opens")
    // The services open the chat the send made before they accept it.
    send(.chatsOpenChanged(OpenChat(chatId: "chat-new")), "chats.openChanged")
    _ = await host.untilHeld(Methods.ChatsGet.self)
    XCTAssertEqual(model.rows.map(\.id), ["sent/1"], "while its chat is read")
    XCTAssertEqual(model.sentQuestionId, "sent/1", "the pin holds")
    host.release(Methods.ChatsGet.self)
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["sent/1"], "once its chat is read")
    host.release(Methods.TurnsSend.self)
    _ = try await sending.value
    XCTAssertEqual(model.rows.map(\.id), ["sent/1"], "once the send is accepted")
    send(.chatsChanged(ChatsChanged(chatId: "chat-new")), "chats.changed")
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1"], "the stored copy takes it")
    XCTAssertEqual(model.sentQuestionId, "q1")
    XCTAssertEqual(model.conversation, first)
  }

  func testTheChatAFirstSendMadeIsItsOwnWhenItsReadHoldsTheQuestionAndItsAnswer() async throws {
    let model = await started(nil)
    let first = model.conversation
    host.answer(
      Methods.TurnsSend.self,
      SendTurnAccepted(chatId: "chat-new", userMessageId: "q1", assistantMessageId: "a1"))
    host.answer(
      Methods.ChatsGet.self,
      Self.chat("chat-new", [Self.question("q1", "First words"), Self.answer("a1", "", streaming: true)]))
    host.hold(Methods.TurnsSend.self)
    let sending = Task { try await model.send("First words") }
    _ = await host.untilHeld(Methods.TurnsSend.self)
    // The services open the chat the send made before they accept it.
    send(.chatsOpenChanged(OpenChat(chatId: "chat-new")), "chats.openChanged")
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1"], "its question, the stored one, and its answer")
    XCTAssertEqual(model.sentQuestionId, "q1", "the pin follows it")
    XCTAssertEqual(model.conversation, first, "the same conversation")
    host.release(Methods.TurnsSend.self)
    _ = try await sending.value
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1"])
    XCTAssertEqual(model.conversation, first)
  }

  func testAFirstSendRefusedAfterAnotherChatOpenedLeavesNothingInThatChat() async {
    let model = await started(nil)
    let first = model.conversation
    host.fail(Methods.TurnsSend.self, .daemonUnavailable)
    host.answer(Methods.ChatsGet.self, Self.chat("chat-reef", [Self.question("r1", "Reef?")]))
    host.hold(Methods.TurnsSend.self)
    let sending = Task { try await model.send("First words") }
    _ = await host.untilHeld(Methods.TurnsSend.self)
    // The person opens an existing chat from the sidebar, then the send fails.
    send(.chatsOpenChanged(OpenChat(chatId: "chat-reef")), "chats.openChanged")
    await settle()
    host.release(Methods.TurnsSend.self)
    _ = try? await sending.value
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["r1"], "the refused question was never this chat's")
    XCTAssertNil(model.sentQuestionId)
    XCTAssertNotEqual(model.conversation, first, "another conversation: no text goes back into it")
  }

  func testAFirstSendRefusedInTheChatItMadeIsShownNotSentThere() async {
    let model = await started(nil)
    let first = model.conversation
    host.fail(Methods.TurnsSend.self, .daemonUnavailable)
    host.answer(Methods.ChatsGet.self, Self.chat("local:tide", []))
    host.hold(Methods.TurnsSend.self)
    let sending = Task { try await model.send("First words") }
    _ = await host.untilHeld(Methods.TurnsSend.self)
    // The send made its chat, which opened, and was refused after that.
    send(.chatsOpenChanged(OpenChat(chatId: "local:tide")), "chats.openChanged")
    await settle()
    host.release(Methods.TurnsSend.self)
    _ = try? await sending.value
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["sent/1"])
    XCTAssertEqual(model.rows.first?.notSent, .failed)
    XCTAssertEqual(model.conversation, first, "the same conversation: its text goes back")
  }

  func testAFirstSendRefusedWhileItsOwnChatIsStillBeingReadKeepsItsQuestion() async {
    let model = await started(nil)
    let first = model.conversation
    host.fail(Methods.TurnsSend.self, .daemonUnavailable)
    host.answer(Methods.ChatsGet.self, Self.chat("local:tide", []))
    host.hold(Methods.TurnsSend.self)
    host.hold(Methods.ChatsGet.self)
    let sending = Task { try await model.send("First words") }
    _ = await host.untilHeld(Methods.TurnsSend.self)
    // The send made its chat, which opened; its read is still out when the
    // send is refused.
    send(.chatsOpenChanged(OpenChat(chatId: "local:tide")), "chats.openChanged")
    _ = await host.untilHeld(Methods.ChatsGet.self)
    host.release(Methods.TurnsSend.self)
    await settle()
    XCTAssertEqual(model.conversation, first, "not decided before the chat is read")
    host.release(Methods.ChatsGet.self)
    _ = try? await sending.value
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["sent/1"])
    XCTAssertEqual(model.rows.first?.notSent, .failed)
    XCTAssertEqual(model.conversation, first, "the same conversation: its text goes back")
  }

  func testAFirstSendRefusedWhileAnotherChatIsStillBeingReadLeavesNothingThere() async {
    let model = await started(nil)
    let first = model.conversation
    host.fail(Methods.TurnsSend.self, .daemonUnavailable)
    host.answer(Methods.ChatsGet.self, Self.chat("chat-reef", [Self.question("r1", "Reef?")]))
    host.hold(Methods.TurnsSend.self)
    host.hold(Methods.ChatsGet.self)
    let sending = Task { try await model.send("First words") }
    _ = await host.untilHeld(Methods.TurnsSend.self)
    send(.chatsOpenChanged(OpenChat(chatId: "chat-reef")), "chats.openChanged")
    _ = await host.untilHeld(Methods.ChatsGet.self)
    host.release(Methods.TurnsSend.self)
    await settle()
    host.release(Methods.ChatsGet.self)
    _ = try? await sending.value
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["r1"])
    XCTAssertNil(model.sentQuestionId)
    XCTAssertNotEqual(model.conversation, first)
  }

  /// A first send refused while the chat that opened meanwhile cannot be
  /// read: whose chat it is cannot be told, so its question and its text
  /// wait aside until it can.
  private func refusedWhileTheOpenedChatCannotBeRead(
    texts: TextsBack
  ) async -> (TranscriptModel, first: Int) {
    let model = await started(nil)
    let first = model.conversation
    model.onTextBack = { texts.told.append(.init(text: $0, chatId: $1)) }
    host.fail(Methods.TurnsSend.self, .daemonUnavailable)
    host.fail(Methods.ChatsGet.self, .daemonUnavailable)
    host.hold(Methods.TurnsSend.self)
    let sending = Task { try await model.send("First words", typed: " First words ") }
    _ = await host.untilHeld(Methods.TurnsSend.self)
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "local:tide"))
    send(.chatsOpenChanged(OpenChat(chatId: "local:tide")), "chats.openChanged")
    await settle()
    XCTAssertEqual(model.status, .failed(.daemonUnavailable))
    XCTAssertEqual(model.rows.map(\.id), [], "not drawn in a chat whose read failed")
    host.release(Methods.TurnsSend.self)
    do {
      try await sending.value
      XCTFail("refused")
    } catch {
      XCTAssertTrue(error is RefusalHeldAside, "the page leaves its field alone")
      XCTAssertEqual(NotSent(error), .failed, "why, as the services said")
    }
    await settle()
    XCTAssertEqual(model.rows.map(\.id), [], "not drawn in a chat that cannot be told")
    XCTAssertNil(model.sentQuestionId)
    XCTAssertEqual(model.conversation, first, "still shown as it was")
    XCTAssertEqual(texts.told, [], "no text back into a chat that may be another's")
    return (model, first)
  }

  func testARefusedFirstSendWhoseChatCannotBeReadGoesBackOnceItsChatReadsAsItsOwn() async {
    let texts = TextsBack()
    let (model, first) = await refusedWhileTheOpenedChatCannotBeRead(texts: texts)
    host.answer(Methods.ChatsGet.self, Self.chat("local:tide", []))
    await model.retry()
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["sent/1"])
    XCTAssertEqual(model.rows.first?.notSent, .failed)
    XCTAssertEqual(model.conversation, first)
    XCTAssertEqual(texts.told, [.init(text: " First words ", chatId: "local:tide")], "as typed, once")
    send(.chatsChanged(ChatsChanged(chatId: "local:tide")), "chats.changed")
    await settle()
    XCTAssertEqual(texts.told.count, 1)
  }

  func testARefusedFirstSendWhoseChatCannotBeReadFollowsItsChatToItsServerId() async {
    let texts = TextsBack()
    let (model, first) = await refusedWhileTheOpenedChatCannotBeRead(texts: texts)
    // The chat gets its server id while the refusal waits; the read under
    // it fails too, then a retry reads it.
    send(.routeRemap(RouteRemap(fromId: "local:tide", toId: "chat-tide")), "route.remap")
    await settle()
    XCTAssertEqual(model.chatId, "chat-tide")
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "chat-tide"))
    host.answer(Methods.ChatsGet.self, Self.chat("chat-tide", []))
    await model.retry()
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["sent/1"])
    XCTAssertEqual(model.rows.first?.notSent, .failed)
    XCTAssertEqual(model.conversation, first)
    XCTAssertEqual(texts.told, [.init(text: " First words ", chatId: "chat-tide")])
  }

  func testARefusedFirstSendWhoseChatCannotBeReadIsDroppedOnceItsChatReadsAsAnothers() async {
    let texts = TextsBack()
    let (model, first) = await refusedWhileTheOpenedChatCannotBeRead(texts: texts)
    host.answer(Methods.ChatsGet.self, Self.chat("local:tide", [Self.question("r1", "Reef?")]))
    await model.retry()
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["r1"])
    XCTAssertNotEqual(model.conversation, first, "another conversation: it lands at its end")
    XCTAssertEqual(texts.told, [], "never into another's chat")
  }

  func testARefusedFirstSendWhoseChatCannotBeReadGoesBackWhenANewChatShowsAgain() async {
    let texts = TextsBack()
    let (model, first) = await refusedWhileTheOpenedChatCannotBeRead(texts: texts)
    // Another chat first: still unknown, the text still waits.
    host.answer(Methods.ChatsGet.self, Self.chat("chat-reef", [Self.question("r1", "Reef?")]))
    send(.chatsOpenChanged(OpenChat(chatId: "chat-reef")), "chats.openChanged")
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["r1"])
    XCTAssertEqual(texts.told, [])
    send(.chatsOpenChanged(OpenChat(chatId: nil)), "chats.openChanged")
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["sent/1"], "the new chat it was typed in")
    XCTAssertEqual(model.rows.first?.notSent, .failed)
    XCTAssertNotEqual(model.conversation, first)
    XCTAssertEqual(texts.told, [.init(text: " First words ", chatId: nil)])
  }

  func testTheChatAFirstSendMadeKeepsItsQuestionWhicheverComesFirst() async throws {
    let model = await started(nil)
    let first = model.conversation
    host.answer(
      Methods.TurnsSend.self,
      SendTurnAccepted(chatId: "local:tide", userMessageId: "q1", assistantMessageId: "a1"))
    host.answer(Methods.ChatsGet.self, Self.chat("chat-tide", []))
    // Accepted first, then the chat opens and gets its server id.
    try await model.send("First words")
    send(.chatsOpenChanged(OpenChat(chatId: "local:tide")), "chats.openChanged")
    await settle()
    send(.routeRemap(RouteRemap(fromId: "local:tide", toId: "chat-tide")), "route.remap")
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["sent/1"])
    XCTAssertEqual(model.conversation, first)
  }

  func testAReadAskedBeforeARegenerationStartedDoesNotEraseItsLiveAnswer() async {
    let model = await started(
      "chat-tide", [Self.question("q1", "Low?"), Self.answer("a1", "Old noon.")])
    host.answer(
      Methods.ChatsGet.self,
      Self.chat("chat-tide", [Self.question("q1", "Low?"), Self.answer("a1", "Old noon.")]),
      Self.chat("chat-tide", [Self.question("q1", "Low?"), Self.answer("a1", "New", streaming: true)]))
    host.hold(Methods.ChatsGet.self)
    // A read goes out, then a Direct regeneration starts under the same id.
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    _ = await host.untilHeld(Methods.ChatsGet.self)
    started("chat-tide", "a1")
    append("chat-tide", "a1", 0, "New noon")
    await settle()
    // The old snapshot lands: the answer finished, as it was.
    host.release(Methods.ChatsGet.self)
    await settle()
    XCTAssertEqual(model.live["a1"]?.text, "New noon", "an older read says nothing of this turn")
    XCTAssertTrue(model.answering)
  }

  func testACodingAgentsAnswerOffersNoRegenerateBeforeTheStoredCopyHoldsIt() async {
    let model = await started("chat-tide", [Self.question("q1", "Low?")])
    host.fail(Methods.ChatsGet.self, .internal)
    send(
      .turnStarted(TurnStarted(chatId: "chat-tide", messageId: "a1", model: "agent:box:codex:gpt")),
      "turn.started")
    send(.turnCompleted(TurnCompleted(chatId: "chat-tide", messageId: "a1", text: "Done.")), "turn.completed")
    await settle()
    XCTAssertEqual(model.rows.last?.id, "a1")
    XCTAssertEqual(model.rows.last?.regenerate, .hidden, "known from the live answer's model")
  }

  func testAnAnswersEndOffersRegenerateWithoutWaitingForTheStoredCopy() async {
    let model = await started("chat-tide", [Self.question("q1", "Low?")])
    host.answer(
      Methods.ChatsGet.self,
      Self.chat("chat-tide", [Self.question("q1", "Low?"), Self.answer("a1", "", streaming: true)]))
    started("chat-tide", "a1")
    await settle()
    XCTAssertEqual(model.rows[1].regenerate, .offered(enabled: false, retry: false))
    host.fail(Methods.ChatsGet.self, .internal)
    send(.turnCompleted(TurnCompleted(chatId: "chat-tide", messageId: "a1", text: "Noon.")), "turn.completed")
    await settle()
    XCTAssertEqual(model.rows[1].regenerate, .offered(enabled: true, retry: false))
  }

  func testAnAnswerThatReadsAsAnErrorOffersRetry() async {
    let model = await started(
      "chat-tide", [Self.question("q1", "Low?"), Self.answer("a1", "Error: the model is unavailable.")])
    XCTAssertEqual(model.rows[1].regenerate, .offered(enabled: true, retry: true))
  }

  // MARK: Lifetime across stops, sessions, switches and new ids

  func testStoppingReturnsOnceNothingIsSubscribed() async {
    let model = await started("chat-tide", [])
    host.hold(Methods.EventsSubscribe.self)
    send(.chatsOpenChanged(OpenChat(chatId: "chat-reef")), "chats.openChanged")
    let held = await host.untilHeld(Methods.EventsSubscribe.self)
    XCTAssertTrue(held)
    let done = Flag()
    let stopping = Task {
      await model.stop()
      done.set = true
    }
    await settle()
    XCTAssertFalse(done.set, "stop() returned with the empty subscription only queued")
    host.release(Methods.EventsSubscribe.self)
    await stopping.value
    XCTAssertTrue(done.set)
    XCTAssertEqual(subscribed().last, [])
  }

  func testANewSessionThatFindsAnotherChatShowsNoneOfTheOldOne() async {
    let model = await started("chat-tide", [Self.question("q1", "Hello")])
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "chat-reef"))
    host.fail(Methods.ChatsGet.self, .daemonUnavailable)
    host.emit(.connected(ChatListModelTests.handshake))
    await settle()
    XCTAssertEqual(model.chatId, "chat-reef")
    XCTAssertEqual(model.rows, [], "the old chat's rows are gone, even when the read fails")
    XCTAssertEqual(model.status, .failed(.daemonUnavailable))
  }

  func testANewSessionThatFindsTheSameChatKeepsItsRowsWhileItReads() async {
    let model = await started("chat-tide", [Self.question("q1", "Hello")])
    host.hold(Methods.ChatsGet.self)
    host.emit(.connected(ChatListModelTests.handshake))
    let held = await host.untilHeld(Methods.ChatsGet.self)
    XCTAssertTrue(held)
    XCTAssertEqual(model.rows.map(\.id), ["q1"])
    host.release(Methods.ChatsGet.self)
  }

  func testAFoldedReadThatSleepsThroughAChatSwitchNeverGoesOut() async {
    let (model, gate) = await gated("chat-tide")
    defer { withExtendedLifetime(model) {} }
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    await settle()
    XCTAssertEqual(gate.waiting, [.milliseconds(300)])
    host.answer(Methods.ChatsGet.self, Self.chat("chat-reef", [Self.question("r1", "Coral?")]))
    host.hold(Methods.EventsSubscribe.self)
    send(.chatsOpenChanged(OpenChat(chatId: "chat-reef")), "chats.openChanged")
    let held = await host.untilHeld(Methods.EventsSubscribe.self)
    XCTAssertTrue(held)
    gate.open()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 1, "nothing read for the new chat before its subscription")
    host.release(Methods.EventsSubscribe.self)
    await settle()
    XCTAssertEqual(host.params(Methods.ChatsGet.self).map(\.id), ["chat-tide", "chat-reef"])
    XCTAssertEqual(reads(), [["open"], ["open"]])
  }

  func testANewIdWhileAReadIsOutKeepsTheRowsAndReadsTheNewId() async {
    let model = await started("local:tide", [Self.question("q1", "Hello")])
    host.answers[Methods.ChatsGet.name] = [
      .success(ChatResult(chat: nil)),
      .success(Self.chat("chat-tide", [Self.question("q1", "Hello"), Self.answer("a1", "Hi.")])),
    ]
    host.hold(Methods.ChatsGet.self)
    send(.chatsChanged(ChatsChanged(chatId: "local:tide")), "chats.changed")
    let held = await host.untilHeld(Methods.ChatsGet.self)
    XCTAssertTrue(held)
    send(.routeRemap(RouteRemap(fromId: "local:tide", toId: "chat-tide")), "route.remap")
    await settle()
    // The old id's empty reply comes back while the new id's read is held:
    // the rows never go blank in between.
    host.release(Methods.ChatsGet.self)
    host.hold(Methods.ChatsGet.self)
    let heldAgain = await host.untilHeld(Methods.ChatsGet.self)
    XCTAssertTrue(heldAgain)
    XCTAssertEqual(model.rows.map(\.id), ["q1"], "the old id's empty answer never blanked the rows")
    host.release(Methods.ChatsGet.self)
    await settle()
    XCTAssertEqual(host.params(Methods.ChatsGet.self).map(\.id), ["local:tide", "local:tide", "chat-tide"])
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1"])
    XCTAssertEqual(milestones.compactMap { if case .reading(let r) = $0 { r } else { nil } }.last, ["remap"])
  }

  /// A switch drops what the chat left had: none of its older messages
  /// are taken to wait above the new chat's first answer.
  func testAChatSwitchForgetsThatTheOldChatHadOlderMessages() async {
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "chat-tide"))
    host.answer(Methods.ChatsGet.self, Self.chat("chat-tide", [Self.answer("a0", "Old.")], hasOlder: true))
    let model = model()
    await model.start()
    await settle()
    host.hold(Methods.ChatsGet.self)
    send(.chatsOpenChanged(OpenChat(chatId: "chat-reef")), "chats.openChanged")
    await settle()
    started("chat-reef", "r1")
    XCTAssertEqual(model.rows.map(\.id), ["r1"])
    XCTAssertEqual(model.rows.first?.header, "tide-model", "the first answer names its model")
    host.release(Methods.ChatsGet.self)
  }

  /// A switch while the last chat's subscribe is out: the new chat is read
  /// only after a subscribe naming it has gone out.
  func testASwitchWhileASubscribeIsOutReadsTheNewChatOnlyOnceSubscribed() async {
    let model = await started("chat-tide", [])
    defer { withExtendedLifetime(model) {} }
    host.answer(Methods.ChatsGet.self, Self.chat("chat-moon", []))
    host.hold(Methods.EventsSubscribe.self)
    send(.chatsOpenChanged(OpenChat(chatId: "chat-reef")), "chats.openChanged")
    let held = await host.untilHeld(Methods.EventsSubscribe.self)
    XCTAssertTrue(held)
    // The reef subscribe's reply is on its way back before the moon switch
    // has had a turn to ask for its own; the moon subscribe is then held.
    host.release(Methods.EventsSubscribe.self)
    host.hold(Methods.EventsSubscribe.self)
    send(.chatsOpenChanged(OpenChat(chatId: "chat-moon")), "chats.openChanged")
    let moonHeld = await host.untilHeld(Methods.EventsSubscribe.self)
    XCTAssertTrue(moonHeld)
    await settle()
    XCTAssertFalse(
      host.params(Methods.ChatsGet.self).map(\.id).contains("chat-moon"),
      "the moon chat is read before a subscribe naming it has completed")
    host.release(Methods.EventsSubscribe.self)
    await settle()
    let order = host.calls.compactMap { call -> String? in
      if let sub = call.params as? EventSubscription { return "sub:" + (sub.scopes.first ?? "-") }
      if let ref = call.params as? ChatRef { return "get:" + ref.id }
      return nil
    }
    XCTAssertTrue(order.contains("get:chat-moon"), "\(order)")
    XCTAssertFalse(order.contains("get:chat-reef"), "a chat left is not read")
  }

  /// A folded read asleep when the chat gets a new id never goes out: the
  /// new id is read once it is subscribed, and the rows stay meanwhile.
  func testAFoldedReadAsleepAtANewIdNeverGoesOutForIt() async {
    let (model, gate) = await gated("local:tide")
    defer { withExtendedLifetime(model) {} }
    send(.chatsChanged(ChatsChanged(chatId: "local:tide")), "chats.changed")
    await settle()
    XCTAssertEqual(gate.waiting, [.milliseconds(300)])
    host.answer(Methods.ChatsGet.self, Self.chat("chat-tide", [Self.question("q1", "Tell me about tides")]))
    host.hold(Methods.EventsSubscribe.self)
    send(.routeRemap(RouteRemap(fromId: "local:tide", toId: "chat-tide")), "route.remap")
    let held = await host.untilHeld(Methods.EventsSubscribe.self)
    XCTAssertTrue(held)
    gate.open()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 1, "nothing read under the new id before its subscription")
    XCTAssertEqual(model.rows.map(\.id), ["q1"])
    host.release(Methods.EventsSubscribe.self)
    await settle()
    gate.open()
    await settle()
    XCTAssertEqual(host.params(Methods.ChatsGet.self).map(\.id), ["local:tide", "chat-tide"])
    XCTAssertEqual(reads(), [["open"], ["remap"]])
  }

  /// `chats.changed` is unscoped: one for the new chat can come while its
  /// subscription is still out. No read goes out until that subscription
  /// has completed; what asked meanwhile goes with the read that follows it.
  func testAChangeWhileTheSubscriptionIsOutWaitsForIt() async {
    let (model, gate) = await gated("chat-tide")
    defer { withExtendedLifetime(model) {} }
    host.answer(Methods.ChatsGet.self, Self.chat("chat-reef", [Self.question("r1", "Coral?")]))
    host.hold(Methods.EventsSubscribe.self)
    send(.chatsOpenChanged(OpenChat(chatId: "chat-reef")), "chats.openChanged")
    let held = await host.untilHeld(Methods.EventsSubscribe.self)
    XCTAssertTrue(held)
    send(.chatsChanged(ChatsChanged(chatId: "chat-reef")), "chats.changed")
    await settle()
    gate.open()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 1, "no read before the subscription completes")
    host.release(Methods.EventsSubscribe.self)
    await settle()
    gate.open()
    await settle()
    XCTAssertEqual(host.params(Methods.ChatsGet.self).map(\.id), ["chat-tide", "chat-reef"])
    XCTAssertEqual(reads(), [["open"], ["changed", "open"]])
    XCTAssertEqual(model.rows.map(\.id), ["r1"])
  }

  /// A new session holds no subscription until it says so: a change heard
  /// while its `chats.open` is out waits for the subscribe that follows.
  func testAChangeDuringANewSessionsOpenWaitsForItsSubscription() async {
    let model = await started("chat-tide", [Self.question("q1", "Hello")])
    host.hold(Methods.ChatsOpen.self)
    host.emit(.connected(ChatListModelTests.handshake))
    let held = await host.untilHeld(Methods.ChatsOpen.self)
    XCTAssertTrue(held)
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 1, "no read before the new session has subscribed")
    host.release(Methods.ChatsOpen.self)
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 2)
    XCTAssertEqual(milestones.compactMap { if case .reading(let r) = $0 { r } else { nil } }.last, ["changed", "open"])
    XCTAssertEqual(model.rows.map(\.id), ["q1"])
  }

  /// The guard holds inside a read already running: the old chat's fold is
  /// asleep, the app switches, the new chat changes, and the fold wakes
  /// while the new chat's subscription is out.
  func testARunningFoldWakingDuringASubscriptionSendsNothing() async {
    let (model, gate) = await gated("chat-tide")
    defer { withExtendedLifetime(model) {} }
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    await settle()
    XCTAssertEqual(gate.waiting, [.milliseconds(300)])
    host.answer(Methods.ChatsGet.self, Self.chat("chat-reef", [Self.question("r1", "Coral?")]))
    host.hold(Methods.EventsSubscribe.self)
    send(.chatsOpenChanged(OpenChat(chatId: "chat-reef")), "chats.openChanged")
    let held = await host.untilHeld(Methods.EventsSubscribe.self)
    XCTAssertTrue(held)
    send(.chatsChanged(ChatsChanged(chatId: "chat-reef")), "chats.changed")
    gate.open()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 1, "nothing read while the new chat's subscription is out")
    host.release(Methods.EventsSubscribe.self)
    await settle()
    XCTAssertEqual(host.params(Methods.ChatsGet.self).map(\.id), ["chat-tide", "chat-reef"])
    XCTAssertEqual(reads().last, ["changed", "open"])
  }

  /// A Compare Models turn starts each of its answers, so each has a run.
  func testACompareTurnStartsEachOfItsAnswers() async {
    let model = await started("chat-tide", [])
    defer { withExtendedLifetime(model) {} }
    send(
      .turnStarted(TurnStarted(chatId: "chat-tide", messageId: "a1", model: "tide-model", companionIds: ["a2"])),
      "turn.started")
    XCTAssertEqual(milestones.filter { if case .started = $0 { true } else { false } }, [.started("a1"), .started("a2")])
  }

  // MARK: Folded reads

  /// A model whose waits hold until the test opens the gate.
  private func gated(_ chatId: String) async -> (TranscriptModel, SleepGate) {
    let gate = SleepGate()
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: chatId))
    host.answer(Methods.ChatsGet.self, Self.chat(chatId, [Self.question("q1", "Tell me about tides")]))
    let model = TranscriptModel(client: host) { delay in await gate.wait(delay) }
    model.onMilestone = { [weak self] in self?.milestones.append($0) }
    await model.start()
    await settle()
    return (model, gate)
  }

  private func reads() -> [[String]] {
    milestones.compactMap { if case .reading(let reasons) = $0 { reasons } else { nil } }
  }

  func testAsksWithinTheWindowAreOneReadWithTheirReasons() async {
    let (model, gate) = await gated("chat-tide")
    defer { withExtendedLifetime(model) {} }
    for _ in 0..<3 { send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed") }
    await settle()
    XCTAssertEqual(gate.waiting, [.milliseconds(300)], "one window, not three")
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 1, "nothing goes out before the window ends")
    gate.open()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 2)
    XCTAssertEqual(reads(), [["open"], ["changed"]])
  }

  func testNoReadGoesOutWithoutAReason() async {
    let (model, gate) = await gated("chat-tide")
    defer { withExtendedLifetime(model) {} }
    // A second change inside the window folds into the first's read.
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    await settle()
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    await settle()
    gate.open()
    await settle()
    gate.open()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 2)
    XCTAssertEqual(reads(), [["open"], ["changed"]])
  }

  func testAChangeWhileAnAnswerStreamsWaitsForItsEnd() async {
    let (model, gate) = await gated("chat-tide")
    defer { withExtendedLifetime(model) {} }
    started("chat-tide", "a1")
    await settle()
    gate.open()
    await settle()
    XCTAssertEqual(reads(), [["open"], ["turn-start"]])
    append("chat-tide", "a1", 0, "Tides")
    for _ in 0..<3 { send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed") }
    await settle()
    XCTAssertEqual(gate.waiting, [], "the frames draw the live answer")
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 2)
    send(.turnCompleted(TurnCompleted(chatId: "chat-tide", messageId: "a1", text: "Tides")), "turn.completed")
    send(.chatsChanged(ChatsChanged(chatId: "chat-tide")), "chats.changed")
    await settle()
    gate.open()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatsGet.self), 3)
    XCTAssertEqual(reads(), [["open"], ["turn-start"], ["changed", "turn-end"]])
  }
}

/// Waits that hold until the test opens them.
@MainActor
final class SleepGate {
  private var held: [(Duration, CheckedContinuation<Void, Never>)] = []

  var waiting: [Duration] { held.map(\.0) }

  func wait(_ delay: Duration) async {
    await withCheckedContinuation { held.append((delay, $0)) }
  }

  func open() {
    let all = held
    held = []
    for (_, continuation) in all { continuation.resume() }
  }
}

@MainActor
final class Flag {
  var set = false
}

/// What the model gave back to put into the field, and for which chat.
@MainActor
final class TextsBack {
  struct Told: Equatable {
    var text: String
    var chatId: String?
  }
  var told: [Told] = []
}
