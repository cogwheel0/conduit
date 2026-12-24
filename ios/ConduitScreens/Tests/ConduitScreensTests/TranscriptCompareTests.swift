import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// A Compare Models answer on the page: its columns, which one a row draws,
/// a column's own Stop, and Merge. The host is a fake; every chat is
/// invented.
@MainActor
final class TranscriptCompareTests: XCTestCase {
  private let host = FakeHost()

  private func settle() async {
    for _ in 0..<50 { await Task.yield() }
  }

  private func send(_ event: ConduitEvent, _ name: String) { host.send(event, named: name) }

  private static let question = TranscriptModelTests.question("q1", "Name a colour.")

  private static func chat(_ messages: [ChatMessageDto], abilities: ChatAbilities = ChatAbilities()) -> ChatResult {
    ChatResult(
      chat: ChatDetail(
        summary: ChatSummary(id: "c1", title: "Colours", updatedAtMs: 0), messages: messages, abilities: abilities))
  }

  private func shown(_ messages: [ChatMessageDto], abilities: ChatAbilities = ChatAbilities()) async -> TranscriptModel {
    host.answer(Methods.EventsSubscribe.self, EventSubscription())
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "c1"))
    host.answer(Methods.ChatsGet.self, Self.chat(messages, abilities: abilities))
    let model = TranscriptModel(client: host) { _ in }
    await model.start()
    await settle()
    return model
  }

  /// Two columns as the server keeps them once the run is stored: the
  /// first answer shown, the second among its versions.
  private static func folded(second: String = "Blue.", secondStreaming: Bool = false) -> ChatMessageDto {
    var answer = TranscriptModelTests.answer("a1", "Red.", model: "maple-model")
    answer.slot = 0
    answer.versions = [
      ChatMessageVersionDto(
        id: "a2", content: second, timestampMs: 0, model: "birch-model",
        blocks: [MessageBlockDto(kind: .text, markdown: second)], slot: 1, streaming: secondStreaming)
    ]
    answer.comparison = [
      ComparisonSlotDto(index: 0, answerIds: ["a1"], model: "maple-model"),
      ComparisonSlotDto(index: 1, answerIds: ["a2"], model: "birch-model"),
    ]
    answer.mergeableIds = secondStreaming ? ["a1"] : ["a1", "a2"]
    return answer
  }

  /// A run's second column, streamed under its own id, is folded among the
  /// first answer's versions once stored: it is drawn there, not again as
  /// a row of its own.
  func testAColumnFoldedIntoItsAnswerIsNotDrawnAgain() async {
    let model = await shown([Self.question])
    send(
      .turnStarted(TurnStarted(chatId: "c1", messageId: "a1", model: "maple-model", companionIds: ["a2"])),
      "turn.started")
    for (id, text) in [("a1", "Red."), ("a2", "Blue.")] {
      send(
        .turnDelta(TurnDelta(chatId: "c1", messageId: id, text: "", append: TextAppend(offset: 0, text: text))),
        "turn.delta")
    }
    await settle()
    host.answer(Methods.ChatsGet.self, Self.chat([Self.question, Self.folded()]))
    for id in ["a1", "a2"] {
      send(.turnCompleted(TurnCompleted(chatId: "c1", messageId: id, text: id == "a1" ? "Red." : "Blue.")), "turn.completed")
    }
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1"])
  }

  private func delta(_ id: String, _ offset: Int, _ text: String) {
    send(
      .turnDelta(TurnDelta(chatId: "c1", messageId: id, text: "", append: TextAppend(offset: offset, text: text))),
      "turn.delta")
  }

  /// A Direct regeneration keeps the answer's id and stores the answer it
  /// replaces as a version under that same id: a read while it runs holds
  /// the answer streaming and its old self finished. The run goes on, and
  /// its later frames draw.
  func testARegenerationKeepingItsIdStreamsOnPastAReadOfItsOldVersion() async {
    let model = await shown([Self.question, TranscriptModelTests.answer("a1", "Old.")])
    var regenerating = TranscriptModelTests.answer("a1", "New", streaming: true)
    regenerating.versions = [ChatMessageVersionDto(id: "a1", content: "Old.", timestampMs: 0)]
    host.answer(Methods.ChatsGet.self, Self.chat([Self.question, regenerating]))
    send(.turnStarted(TurnStarted(chatId: "c1", messageId: "a1", model: "maple-model")), "turn.started")
    delta("a1", 0, "New")
    await settle()
    XCTAssertNotNil(model.live["a1"], "the run is not finished by its old version")
    delta("a1", 3, " words.")
    await settle()
    XCTAssertEqual(model.rows[1].parts, [.markdown("New words.")])
    XCTAssertTrue(model.rows[1].live)
  }

  /// A column the stored copy holds among another answer's versions while
  /// it still runs keeps drawing its frames when it is the column shown,
  /// and draws no row of its own.
  func testARunningColumnFoldedWhileUnfinishedKeepsDrawing() async {
    var first = Self.folded(second: "Bl", secondStreaming: true)
    first.streaming = true
    let model = await shown([Self.question])
    host.answer(Methods.ChatsGet.self, Self.chat([Self.question, first]))
    send(
      .turnStarted(TurnStarted(chatId: "c1", messageId: "a1", model: "maple-model", companionIds: ["a2"])),
      "turn.started")
    delta("a1", 0, "Red.")
    delta("a2", 0, "Bl")
    await settle()
    model.showColumn(of: "a1", answer: "a2")
    delta("a2", 2, "ue.")
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1"])
    XCTAssertEqual(model.rows[1].parts, [.markdown("Blue.")])
  }

  /// A file that has arrived opens only if an answer on screen draws it: the
  /// chosen column's, not one behind it, and again once that one is back.
  func testAPageDrawsTheFilesOfTheAnswerItShows() async {
    func file(_ model: String, page: Int? = nil) -> ChatFileDto {
      ChatFileDto(
        name: "tides.pdf",
        terminal: ChatFileTerminalDto(serverId: "box", path: "/srv/tides.pdf", page: page, modelId: model))
    }
    // One path, in a terminal made per model.
    let (red, blue) = (file("maple-model"), file("birch-model"))
    var answer = Self.folded()
    answer.blocks = [MessageBlockDto(kind: .files, files: [red])]
    answer.versions[0].blocks = [MessageBlockDto(kind: .files, files: [blue])]
    var question = Self.question
    let picture = { (bytes: String) in ChatFileDto(name: "map.png", image: true, dataUrl: "data:image/png;base64,\(bytes)") }
    question.files = [ChatFileDto(id: "upload-1", name: "map.png"), picture("AAAA")]
    let model = await shown([question, answer])
    func drawn() -> [Bool] { [red, blue].map { model.draws(ChatFileWay($0)) } }
    XCTAssertEqual(drawn(), [true, false])
    XCTAssertTrue(model.draws(ChatFileWay(file("maple-model", page: 3))), "another page of it")
    XCTAssertTrue(model.draws(.server(id: "upload-1")), "a question's")
    XCTAssertEqual(["AAAA", "BBBB"].map { model.draws(ChatFileWay(picture($0))) }, [true, false], "that very picture")
    model.showColumn(of: "a1", answer: "a2")
    XCTAssertEqual(drawn(), [false, true])
    model.showColumn(of: "a1", answer: "a1")
    XCTAssertEqual(drawn(), [true, false])
  }

  /// The first answer has ended and its column B, folded while it runs,
  /// is shown: once B's text so far is on screen, B's next words still ask
  /// the pace for frames.
  func testAShownRunningColumnPacesOnAfterItsAnswerEnds() async {
    var first = Self.folded(second: "Bl", secondStreaming: true)
    first.mergeableIds = ["a1"]
    let model = await shown([Self.question])
    host.answer(Methods.ChatsGet.self, Self.chat([Self.question, first]))
    send(
      .turnStarted(TurnStarted(chatId: "c1", messageId: "a1", model: "maple-model", companionIds: ["a2"])),
      "turn.started")
    delta("a1", 0, "Red.")
    delta("a2", 0, "Bl")
    send(.turnCompleted(TurnCompleted(chatId: "c1", messageId: "a1", text: "Red.")), "turn.completed")
    await settle()
    XCTAssertNil(model.live["a1"], "the first answer is read back finished")
    model.showColumn(of: "a1", answer: "a2")
    var pace = LivePace(row: model.rows[1], now: 0)
    var now = 0.0
    while pace.wantsFrames, now < 10 {
      now += 1.0 / 60
      _ = pace.step(row: model.rows[1], done: LivePace.done(model.rows[1]), now: now)
    }
    delta("a2", 2, "ue.")
    await settle()
    XCTAssertEqual(model.rows[1].parts, [.markdown("Blue.")])
    pace.wake()
    XCTAssertTrue(pace.wantsFrames, "B's new words are paced onto the screen")
  }

  private func actions(_ row: TranscriptRow) -> [AnswerAction] { (row.bar.inline + row.bar.more).map(\.action) }

  /// The answer's columns are drawn above it, named by their models, in
  /// place of the row that stepped aside to the standard page.
  func testAComparisonDrawsItsColumns() async {
    let model = await shown([Self.question, Self.folded(secondStreaming: true)])
    let row = model.rows[1]
    XCTAssertEqual(row.parts, [.markdown("Red.")], "no step-aside row")
    XCTAssertEqual(
      row.columns,
      TranscriptColumns(
        columns: [
          .init(answerId: "a1", name: "maple-model", number: 1),
          .init(answerId: "a2", name: "birch-model", number: 2, status: .responding),
        ], shown: 0))
    XCTAssertEqual(
      TranscriptItems.items(model.rows).filter { $0.row == "a1" }.map(\.id).prefix(3), ["a1/h", "a1/cols", "a1/p0/c0"])
  }

  /// A segment chooses the column the row draws; the choice holds when the
  /// chat is read again and while another answer streams, and only that
  /// row's items change.
  func testASegmentChoosesTheColumnTheRowDraws() async {
    let model = await shown([Self.question, Self.folded()])
    let before = TranscriptItems.items(model.rows)
    model.showColumn(of: "a1", answer: "a2")
    XCTAssertEqual(model.rows[1].parts, [.markdown("Blue.")])
    XCTAssertEqual(model.rows[1].columns?.shown, 1)
    XCTAssertFalse(actions(model.rows[1]).contains(.regenerate), "Regenerate names the first column's answer")
    let after = TranscriptItems.items(model.rows)
    XCTAssertEqual(
      Set(after.filter { !before.contains($0) }.map(\.row)), ["a1"], "the other rows are drawn as they were")

    let next = TranscriptModelTests.question("q2", "And another?")
    host.answer(Methods.ChatsGet.self, Self.chat([Self.question, Self.folded(), next]))
    send(.chatsChanged(ChatsChanged(chatId: "c1")), "chats.changed")
    await settle()
    send(.turnStarted(TurnStarted(chatId: "c1", messageId: "a3", model: "maple-model")), "turn.started")
    send(
      .turnDelta(TurnDelta(chatId: "c1", messageId: "a3", text: "", append: TextAppend(offset: 0, text: "Green"))),
      "turn.delta")
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1", "q2", "a3"])
    XCTAssertEqual(model.rows[1].parts, [.markdown("Blue.")], "still the column chosen")
    XCTAssertEqual(model.rows[1].columns?.shown, 1)
  }

  /// A chat without a comparison draws exactly as before.
  func testAnAnswerWithoutAComparisonIsUntouched() async {
    let model = await shown(
      [Self.question, TranscriptModelTests.answer("a1", "Red.")],
      abilities: ChatAbilities(merge: true, stopAnswer: true))
    XCTAssertNil(model.rows[1].columns)
    XCTAssertNil(model.rows[1].merged)
    XCTAssertFalse(actions(model.rows[1]).contains(.merge))
    XCTAssertEqual(TranscriptItems.items(model.rows).filter { $0.row == "a1" }.map(\.id), ["a1/h", "a1/p0/c0", "a1/bar"])
  }

  /// While a run streams, each of its answers is a row with its own Stop,
  /// where the chat offers one; it goes once the answer ends.
  func testEachRunningAnswerOfARunCarriesItsOwnStop() async {
    let model = await shown([Self.question], abilities: ChatAbilities(stopAnswer: true))
    send(
      .turnStarted(TurnStarted(chatId: "c1", messageId: "a1", model: "maple-model", companionIds: ["a2"])),
      "turn.started")
    for id in ["a1", "a2"] {
      send(
        .turnDelta(TurnDelta(chatId: "c1", messageId: id, text: "", append: TextAppend(offset: 0, text: "Re"))),
        "turn.delta")
    }
    await settle()
    XCTAssertEqual(model.rows.map(\.id), ["q1", "a1", "a2"])
    XCTAssertEqual(model.rows.map(\.columns?.stop), [nil, "a1", "a2"])
    host.answer(Methods.ChatsGet.self, Self.chat([Self.question], abilities: ChatAbilities(stopAnswer: true)))
    send(.turnCompleted(TurnCompleted(chatId: "c1", messageId: "a2", text: "Red.")), "turn.completed")
    await settle()
    XCTAssertEqual(model.rows.map(\.columns?.stop), [nil, "a1", nil])
  }

  func testNoStopWhereTheChatOffersNone() async {
    let model = await shown([Self.question])
    send(
      .turnStarted(TurnStarted(chatId: "c1", messageId: "a1", model: "maple-model", companionIds: ["a2"])),
      "turn.started")
    await settle()
    XCTAssertEqual(model.rows.compactMap(\.columns), [])
  }

  /// Stop sends the answer its control stopped; Merge the sources picked,
  /// onto the answer shown.
  func testStopAndMergeSendWhatTheyNamed() async {
    let actions = ChatCompareActions(client: host) { ("c1", 1) }
    host.answer(Methods.TurnsStop.self, StoppedResult(stopped: true))
    host.answer(Methods.TurnsMerge.self, MergeStarted(targetId: "a2"), MergeStarted(targetId: "a2"))
    let owner = actions.owner()!
    let stopped = await actions.stop("a2", for: owner)
    let merged = await actions.merge("a1", target: "a2", sources: ["a1", "a2"], for: owner)
    _ = await actions.stopMerge("a1", target: "a2", for: owner)
    XCTAssertEqual([stopped, merged], [.done, .done])
    XCTAssertEqual(host.params(Methods.TurnsStop.self), [StopTurn(chatId: "c1", messageId: "a2")])
    XCTAssertEqual(
      host.params(Methods.TurnsMerge.self),
      [
        MergeTurn(chatId: "c1", messageId: "a1", targetId: "a2", sourceIds: ["a1", "a2"]),
        MergeTurn(chatId: "c1", messageId: "a1", targetId: "a2", stop: true),
      ])
  }

  /// A refusal answered once the page shows another chat does nothing; a
  /// control used for a chat the page has left sends nothing.
  func testAnAnswerAfterThePageMovedDoesNothing() async {
    var conversation = 1
    let actions = ChatCompareActions(client: host) { ("c1", conversation) }
    host.hold(Methods.TurnsMerge.self)
    host.fail(Methods.TurnsMerge.self, .conflict)
    let owner = actions.owner()!
    let merging = Task { await actions.merge("a1", target: "a1", sources: ["a1", "a2"], for: owner) }
    let held = await host.untilHeld(Methods.TurnsMerge.self)
    XCTAssertTrue(held)
    conversation = 2
    host.release(Methods.TurnsMerge.self)
    let outcome = await merging.value
    XCTAssertEqual(outcome, .ignored)

    let stopped = await actions.stop("a1", for: owner)
    XCTAssertEqual(stopped, .ignored)
    XCTAssertEqual(host.count(Methods.TurnsStop.self), 0, "nothing sent for the chat left")
  }

  /// Merge is in the bar where the chat allows it; a merge streams in as
  /// the answer's own block, with Stop Merging, and stays until read back.
  func testAMergeStreamsAsItsOwnBlock() async {
    let model = await shown([Self.question, Self.folded()], abilities: ChatAbilities(merge: true))
    var failed: [String] = []
    model.onMergeFailed = { failed.append($0) }
    XCTAssertTrue(actions(model.rows[1]).contains(.merge))
    func merge(_ text: String, running: Bool = true, error: String? = nil) async {
      send(
        .messagesMerge(
          MergeProgress(chatId: "c1", messageId: "a1", targetId: "a1", text: text, running: running, error: error)),
        "messages.merge")
      await settle()
    }
    await merge("Pur")
    XCTAssertEqual(model.rows[1].merged, TranscriptMerged(text: "Pur", running: true))
    XCTAssertTrue(actions(model.rows[1]).contains(.stopMerge))
    XCTAssertEqual(
      TranscriptItems.items(model.rows).filter { $0.row == "a1" }.map(\.id).prefix(4),
      ["a1/h", "a1/m", "a1/m/c0", "a1/cols"],
      "above the columns")
    await merge("Purple.")
    XCTAssertEqual(model.rows[1].merged?.text, "Purple.")
    await merge("Purple.", running: false)
    XCTAssertEqual(model.rows[1].merged, TranscriptMerged(text: "Purple.", running: false), "until read back")
    XCTAssertTrue(actions(model.rows[1]).contains(.merge))

    model.showColumn(of: "a1", answer: "a2")
    XCTAssertNil(model.rows[1].merged, "the merge is the answer's it was saved on")
    await merge("", running: false, error: "notMergeable")
    XCTAssertEqual(failed, ["notMergeable"])
  }

  func testMergeIsNotOfferedWithoutTheChatsLeaveOrTwoAnswers() async {
    let model = await shown([Self.question, Self.folded(secondStreaming: true)], abilities: ChatAbilities(merge: true))
    XCTAssertFalse(actions(model.rows[1]).contains(.merge), "one answer a merge may read")
    let other = await shown([Self.question, Self.folded()])
    XCTAssertFalse(actions(other.rows[1]).contains(.merge), "the chat does not allow it")
  }
}
