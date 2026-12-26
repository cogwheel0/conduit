import ConduitProtocol
import ConduitStrings
import XCTest

@testable import ConduitScreens

/// Starting Compare Models from the page: the setup's slots, the send, why
/// the core refused one, and the owner rule. The host is a fake; every
/// model and chat is invented.
@MainActor
final class ChatCompareSetupTests: XCTestCase {
  private let host = FakeHost()
  private let strings = ConduitStrings(languageTag: "en")

  private func settle() async {
    for _ in 0..<50 { await Task.yield() }
  }

  private static let list = ModelList(
    models: [
      ModelSummary(id: "maple-model", name: "Maple"),
      ModelSummary(id: "birch-model", name: "Birch"),
      ModelSummary(id: "hidden-model", name: "Hidden"),
      ModelSummary(id: "direct:shore", name: "Shore", connection: "Shore box"),
      ModelSummary(id: "hermes:agent:default", name: "Harbour host"),
    ],
    selectedId: "birch-model",
    featuredIds: ["birch-model", "direct:shore"],
    moreSections: [ModelSection(ids: ["maple-model", "hermes:agent:default", "birch-model"])])

  // MARK: The setup

  func testTheSlotsOfferTheServersOwnModelsInThePickersOrderTheFirstOnTheChatsModel() {
    let setup = ComparisonSetup(Self.list)
    XCTAssertEqual(
      setup.candidates.map(\.id), ["birch-model", "maple-model"],
      "no Direct, Apple or Hermes model, none the picker hides, each once")
    XCTAssertEqual(setup.slots, ["birch-model", nil])
    var direct = Self.list
    direct.selectedId = "direct:shore"
    XCTAssertEqual(ComparisonSetup(direct).slots, [nil, nil], "a chat's model it cannot compare starts nothing")
  }

  /// A server chooses its models' ids; what the app made for a connection
  /// is told by the connection.
  func testAServersModelIsOfferedWhateverItsId() {
    var list = Self.list
    list.models.append(ModelSummary(id: "direct:harbor", name: "Harbor"))
    list.moreSections[0].ids.append("direct:harbor")
    XCTAssertEqual(ComparisonSetup(list).candidates.map(\.id), ["birch-model", "maple-model", "direct:harbor"])
  }

  /// The chat's model, hidden by the server since, comes in the list but in
  /// no layout: with nothing else to pick there is nothing to compare.
  func testAnEmptyLayoutOffersNothing() {
    let list = ModelList(models: [ModelSummary(id: "hidden-model", name: "Hidden")], selectedId: "hidden-model")
    let setup = ComparisonSetup(list)
    XCTAssertEqual(setup.candidates, [])
    XCTAssertEqual(setup.slots, [nil, nil])
  }

  func testCompareWaitsForBothSlotsAndOneModelMayFillBoth() {
    var setup = ComparisonSetup(Self.list)
    XCTAssertNil(setup.models)
    setup.pick("direct:shore", slot: 1)
    XCTAssertNil(setup.models, "only a model the slots offer")
    setup.pick("birch-model", slot: 1)
    XCTAssertEqual(setup.models, ["birch-model", "birch-model"], "as Flutter's sheet allows: told apart by place")
    setup.pick("maple-model", slot: 0)
    XCTAssertEqual(setup.models, ["maple-model", "birch-model"])
  }

  func testWhatOnlyOneModelDoesIsAskedByTheAppsSwitchesAndSaidByItsName() async {
    var conversation = 1
    let start = start { conversation }
    host.answer(Methods.ModelsList.self, Self.list)
    guard case .ready(let setup, let sheet) = await start.open(chatId: "c1") else { return XCTFail("opens") }
    let answer = ComparisonFeaturesDto(webSearch: ["maple-model"], images: ["birch-model"])
    host.answer(Methods.ComposerComparison.self, answer)
    let models = ["birch-model", "maple-model"]
    let features = await start.features(sheet, of: models, chatId: "c1")
    XCTAssertEqual(features, answer)
    XCTAssertEqual(
      host.params(Methods.ComposerComparison.self), [ComparisonQuery(chatId: "c1", models: models, openChat: true)])
    XCTAssertEqual(
      setup.lines(answer, strings: strings),
      [strings.chatCompareOnlySearches(model: "Maple"), strings.chatCompareOnlyDraws(model: "Birch")])
    XCTAssertEqual(setup.lines(ComparisonFeaturesDto(), strings: strings), [])

    host.hold(Methods.ComposerComparison.self)
    let asking = Task { await start.features(sheet, of: models, chatId: "c1") }
    _ = await host.untilHeld(Methods.ComposerComparison.self)
    host.unhold(Methods.ComposerComparison.self)
    conversation = 2
    host.release(Methods.ComposerComparison.self)
    let late = await asking.value
    XCTAssertNil(late, "the page shows another chat by the answer")
  }

  // MARK: Sending

  private func shown() async -> TranscriptModel {
    host.answer(Methods.EventsSubscribe.self, EventSubscription())
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "c1"))
    host.answer(
      Methods.ChatsGet.self,
      ChatResult(chat: ChatDetail(summary: ChatSummary(id: "c1", title: "Colours", updatedAtMs: 0), messages: [])))
    let model = TranscriptModel(client: host) { _ in }
    await model.start()
    await settle()
    return model
  }

  func testCompareSendsTheTextBothModelsAndTheTrayInTheAppsOpenChat() async throws {
    let model = await shown()
    host.answer(Methods.TurnsSend.self, SendTurnAccepted(chatId: "c1", userMessageId: "q1", assistantMessageId: "a1"))
    try await model.send(
      "Name a colour", files: [ChatFileDto(name: "swatch.png", image: true)], shownTray: ["file:swatch"],
      compare: ["maple-model", "birch-model"])
    let sent = host.params(Methods.TurnsSend.self)
    XCTAssertEqual(sent.map(\.compareModels), [["maple-model", "birch-model"]])
    XCTAssertEqual(sent.map(\.shownTray), [["file:swatch"]])
    XCTAssertEqual(sent.map(\.text), ["Name a colour"])
    XCTAssertEqual(sent.map(\.openChat), [true])
  }

  func testARefusedComparisonDrawsNoRowAndItsTextGoesBack() async {
    let model = await shown()
    host.answers[Methods.TurnsSend.name] = [
      .failure(
        RpcError(
          code: .invalidParams, args: ["reason": "visionUnsupported", "models": #"["maple-model","birch-model"]"#]))
    ]
    do {
      try await model.send("Name this colour", typed: "Name this colour", compare: ["maple-model", "birch-model"])
      XCTFail("refused")
    } catch {
      let reason = NotSent(error)
      XCTAssertEqual(
        reason, .comparison(reason: "visionUnsupported", models: ["maple-model", "birch-model"], source: nil))
      XCTAssertEqual(
        SendRecovery.textBack(reason, typed: "Name this colour", words: "Name this colour", sameConversation: true),
        "Name this colour")
    }
    XCTAssertEqual(model.rows.map(\.id), [], "nothing was written, and no row says it was not sent")
  }

  func testAFileRefusalIsASendsAndNotAComparisons() {
    XCTAssertEqual(NotSent(RpcError(code: .conflict, args: ["reason": "trayChanged"])), .trayChanged)
    XCTAssertEqual(NotSent(RpcError(code: .conflict, args: ["reason": "trayNotReady"])), .trayNotReady)
    XCTAssertEqual(
      NotSent(RpcError(code: .invalidParams, args: ["reason": "somethingElse"])), .failed,
      "only the core's comparison reasons")
  }

  // MARK: Why it was refused

  func testEachRefusalSaysItsWordsNamingItsModelsAsThePickerDoes() {
    let listed = Self.list.models
    func words(_ reason: String, _ models: String = "[]", source: String? = nil) -> String {
      var args = ["reason": reason]
      args["models"] = models
      args["source"] = source
      guard case .comparison(let why, let ids, let from) = NotSent(RpcError(code: .invalidParams, args: args)) else {
        XCTFail("\(reason) is a comparison's refusal")
        return ""
      }
      return ComparisonRefusal.words(why, models: ids, source: from, listed: listed, strings: strings)
    }
    XCTAssertEqual(words("unavailable"), strings.chatCompareErrorUnavailable)
    XCTAssertEqual(words("wrongModelCount"), strings.chatCompareErrorUnavailable)
    XCTAssertEqual(
      words("modelUnavailable", #"["gone-model"]"#), strings.chatCompareErrorModelUnavailable(models: "gone-model", count: 1),
      "a model the list no longer has, by its id")
    XCTAssertEqual(
      words("visionUnsupported", #"["maple-model","birch-model"]"#),
      strings.chatCompareErrorVision(models: "Maple and Birch", count: 2))
    XCTAssertEqual(
      words("terminalConflict", #"["maple-model","maple-model"]"#), strings.chatCompareErrorTerminal(models: "Maple", count: 1),
      "a model named twice, once")
    XCTAssertEqual(
      words("interpreterUnsupported"),
      strings.chatCompareErrorInterpreter(models: strings.chatComparisonUnnamedModel, count: 1))
    XCTAssertEqual(
      words("settingsConflict", #"["birch-model"]"#, source: "chatOverride"),
      strings.chatCompareErrorEffortOverride(models: "Birch", count: 1))
    XCTAssertEqual(
      words("settingsConflict", #"["birch-model"]"#, source: "modelPicker"), strings.chatCompareErrorEffortPicker)
    XCTAssertEqual(words("settingsConflict"), strings.chatCompareErrorEffortPicker, "no source named")
  }

  func testARefusalNamesModelsWhoseIdsHoldCommas() {
    let refused = NotSent(
      RpcError(
        code: .invalidParams, args: ["reason": "visionUnsupported", "models": #"["org/a,,b","maple-model"]"#]))
    XCTAssertEqual(
      refused, .comparison(reason: "visionUnsupported", models: ["org/a,,b", "maple-model"], source: nil))
    XCTAssertEqual(
      NotSent(RpcError(code: .invalidParams, args: ["reason": "unavailable"])),
      .comparison(reason: "unavailable", models: [], source: nil))
  }

  // MARK: The owner rule

  private func start(_ conversation: @escaping () -> Int) -> ChatCompareStart {
    ChatCompareStart(client: host, current: conversation)
  }

  func testTheListForAChatThePageLeftOpensNothing() async {
    var conversation = 1
    let start = start { conversation }
    host.answer(Methods.ModelsList.self, Self.list)
    host.hold(Methods.ModelsList.self)
    let opening = Task { await start.open(chatId: "c1") }
    let held = await host.untilHeld(Methods.ModelsList.self)
    XCTAssertTrue(held)
    let second = await start.open(chatId: "c1")
    XCTAssertEqual(second, .ignored, "one at a time")
    conversation = 2
    host.release(Methods.ModelsList.self)
    let outcome = await opening.value
    XCTAssertEqual(outcome, .ignored)
    XCTAssertEqual(host.params(Methods.ModelsList.self).map(\.chatId), ["c1"])
  }

  func testCompareGoesOnceAndOnlyForTheChatTheSheetOpenedOver() async {
    var conversation = 1
    let start = start { conversation }
    host.answer(Methods.ModelsList.self, Self.list)
    guard case .ready(let setup, let sheet) = await start.open(chatId: "c1") else { return XCTFail("opens") }
    XCTAssertTrue(start.take(sheet, setup))
    XCTAssertFalse(start.take(sheet, setup), "a second Compare while the first is out sends nothing")
    XCTAssertEqual(start.listed.map(\.id), Self.list.models.map(\.id), "what its refusal names models by")

    guard case .ready(let again, let next) = await start.open(chatId: "c1") else { return XCTFail("opens") }
    conversation = 2
    XCTAssertFalse(start.take(next, again), "the page shows another chat")
  }

  /// A new chat's id stays nil across an account change, so the page's
  /// chat watch does not close the sheet: the account change does.
  func testAnAccountChangeClosesTheSheetAndItsCompareSendsNothing() async {
    let start = start { 1 }
    var gone = 0
    start.onOwnerGone = { gone += 1 }
    host.answer(Methods.ModelsList.self, Self.list)
    guard case .ready(let setup, let sheet) = await start.open(chatId: nil) else { return XCTFail("opens") }
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "account-b")), named: "accounts.changed")
    XCTAssertEqual(gone, 1)
    XCTAssertFalse(start.take(sheet, setup))
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "account-a")), named: "accounts.changed")
    XCTAssertEqual(gone, 1, "no sheet is up")
  }

  func testAListThatFailsIsSaidAndASignOutIsNot() async {
    let start = start { 1 }
    host.fail(Methods.ModelsList.self, .internal)
    let failed = await start.open(chatId: nil)
    XCTAssertEqual(failed, .failed)
    host.fail(Methods.ModelsList.self, .sessionExpired)
    let signedOut = await start.open(chatId: nil)
    XCTAssertEqual(signedOut, .ignored)
  }
}
