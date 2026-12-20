import ConduitProtocol
import ConduitStrings
import XCTest

@testable import ConduitScreens

/// The page's Chat Settings and Context & Usage: the calls each sends, how
/// each refusal is taken, and that every answer acts only for the chat,
/// conversation and account the sheet opened for.
@MainActor
final class ChatPageSheetsTests: XCTestCase {
  private let host = FakeHost()
  private var shown: (chatId: String?, conversation: Int) = ("c1", 1)
  private let clock = TestClock()

  /// A check still waiting for typing to pause ends with the test.
  override func tearDown() async throws {
    clock.advance()
    await settle()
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

  private func accountChanged() {
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "b")), named: "accounts.changed")
  }

  // MARK: Chat Settings

  private func form(
    entry: ChatSettingsEntry = .editor, chatId: String? = "c1", temperature: String = "",
    error: ChatSettingError? = nil, saved: Bool = false
  ) -> ChatSettingsState {
    ChatSettingsState(
      chatId: chatId, entry: entry, advanced: entry == .editor, canEditSystemPrompt: true,
      canEditParameters: true, systemPrompt: ChatSettingField(key: "system", kind: .text),
      parameters: [
        ChatSettingField(
          key: "temperature", kind: .decimal, mode: temperature.isEmpty ? .inherit : .custom,
          text: temperature, min: 0, max: 2, error: error)
      ],
      saved: saved)
  }

  private func settings() async -> ChatSettingsModel {
    let model = ChatSettingsModel(client: host, current: { [unowned self] in self.shown }) { [clock] _ in
      await clock.sleep()
    }
    await model.load()
    return model
  }

  func testAStoredChatIsAskedForByItsIdAndTheNewChatAsTheAppsOpenChat() async {
    host.answer(Methods.ChatSettingsGet.self, form())
    host.answer(Methods.ChatSettingsSave.self, form(temperature: "0.4", saved: true))
    _ = await settings()
    shown = (nil, 2)
    let newChat = await settings()
    newChat.set("temperature", mode: .custom, text: "0.4")
    let outcome = await newChat.save()

    XCTAssertEqual(
      host.params(Methods.ChatSettingsGet.self),
      [ChatSettingsQuery(chatId: "c1"), ChatSettingsQuery(chatId: nil, openChat: true)])
    // Never a draft of the page's own: the app keeps the new chat's.
    XCTAssertEqual(
      host.params(Methods.ChatSettingsSave.self),
      [
        ChatSettingsEdit(
          chatId: nil, fields: [ChatSettingFieldEdit(key: "temperature", mode: .custom, text: "0.4")],
          openChat: true)
      ])
    XCTAssertEqual(outcome, .saved)
  }

  /// A value a sync changed under the open sheet is never written back: the
  /// services apply every field sent over the row as it is now.
  func testOnlyWhatThePersonChangedIsCheckedAndSaved() async {
    var loaded = form()
    loaded.parameters.append(ChatSettingField(key: "top_p", kind: .decimal, mode: .custom, text: "0.8"))
    host.answer(Methods.ChatSettingsGet.self, loaded)
    host.answer(Methods.ChatSettingsCheck.self, loaded)
    host.answer(Methods.ChatSettingsSave.self, form(saved: true))
    let model = await settings()
    model.set("temperature", mode: .custom, text: "0.4")
    await settle()
    clock.advance()
    await settle()
    _ = await model.save()
    let changed = [ChatSettingFieldEdit(key: "temperature", mode: .custom, text: "0.4")]
    XCTAssertEqual(host.params(Methods.ChatSettingsCheck.self).map(\.fields), [changed])
    XCTAssertEqual(host.params(Methods.ChatSettingsSave.self).map(\.fields), [changed])
  }

  func testAnEditIsCheckedOnceTypingPausesAndOnlyTheLatestCheckCounts() async {
    host.answer(Methods.ChatSettingsGet.self, form())
    host.answer(
      Methods.ChatSettingsCheck.self, form(temperature: "3", error: .outOfRange), form(temperature: "0.5"))
    let model = await settings()
    XCTAssertFalse(model.canSave, "nothing edited yet")

    model.set("temperature", mode: .custom, text: "3")
    await settle()
    XCTAssertEqual(host.count(Methods.ChatSettingsCheck.self), 0, "the check waits for typing to pause")
    host.hold(Methods.ChatSettingsCheck.self)
    clock.advance()
    await untilHeld(Methods.ChatSettingsCheck.self)
    // Typed again before the core answered: that answer is for older text.
    model.set("temperature", mode: .custom, text: "0.5")
    host.release(Methods.ChatSettingsCheck.self)
    await settle()
    XCTAssertEqual(model.errors, [:])
    XCTAssertTrue(model.canSave)

    clock.advance()
    await settle()
    XCTAssertEqual(
      host.params(Methods.ChatSettingsCheck.self).map { $0.fields.last?.text }, ["3", "0.5"])
    XCTAssertEqual(model.errors, [:])
  }

  func testAFieldTheCoreRefusesHoldsSaveBack() async {
    host.answer(Methods.ChatSettingsGet.self, form())
    host.answer(Methods.ChatSettingsCheck.self, form(temperature: "abc", error: .notANumber))
    let model = await settings()
    model.set("temperature", mode: .custom, text: "abc")
    await settle()
    clock.advance()
    await settle()
    XCTAssertEqual(model.errors, ["temperature": .notANumber])
    XCTAssertFalse(model.canSave)
    let outcome = await model.save()
    XCTAssertEqual(outcome, .ignored)
    XCTAssertEqual(host.count(Methods.ChatSettingsSave.self), 0)
  }

  func testWhileASaveIsOutTheFormTakesNoEditsAndASecondSaveSendsNothing() async {
    host.answer(Methods.ChatSettingsGet.self, form())
    host.answer(Methods.ChatSettingsSave.self, form(temperature: "0.4", saved: true))
    let model = await settings()
    model.set("temperature", mode: .custom, text: "0.4")
    host.hold(Methods.ChatSettingsSave.self)
    let first = Task { await model.save() }
    await untilHeld(Methods.ChatSettingsSave.self)

    XCTAssertTrue(model.saving)
    let second = Task { await model.save() }
    await settle()
    model.set("temperature", mode: .custom, text: "0.9")
    model.resetAll()
    XCTAssertEqual(host.count(Methods.ChatSettingsSave.self), 1)
    XCTAssertEqual(model.edit("temperature")?.text, "0.4")

    // Both, should a second have been sent: the test ends either way.
    host.release(Methods.ChatSettingsSave.self)
    host.release(Methods.ChatSettingsSave.self)
    let outcome = await first.value
    let secondOutcome = await second.value
    XCTAssertEqual(outcome, .saved)
    XCTAssertEqual(secondOutcome, .ignored)
    XCTAssertFalse(model.dirty)
  }

  func testEachRefusalIsSaidAndSaveComesBack() async {
    let cases: [(ErrorCode, ChatSettingsModel.Failure)] = [
      (.conflict, .ownerChanged), (.sessionExpired, .ownerChanged), (.unauthorized, .locked),
      (.unsupported, .notEditable), (.offline, .failed),
    ]
    host.answer(Methods.ChatSettingsGet.self, form())
    for (code, failure) in cases {
      let model = await settings()
      model.set("temperature", mode: .custom, text: "0.4")
      host.fail(Methods.ChatSettingsSave.self, code)
      let outcome = await model.save()
      XCTAssertEqual(outcome, .kept, "\(code)")
      XCTAssertEqual(model.failure, failure, "\(code)")
      XCTAssertFalse(model.saving)
      XCTAssertTrue(model.canSave, "Save comes back after \(code)")
      // The next edit takes the line away.
      model.set("temperature", mode: .custom, text: "0.5")
      XCTAssertNil(model.failure)
    }
    let model = await settings()
    model.set("temperature", mode: .custom, text: "0.4")
    host.refuse(Methods.ChatSettingsSave.self)
    _ = await model.save()
    XCTAssertEqual(model.failure, .refused(.notConnected))
    let strings = ConduitStrings(languageTag: "en")
    XCTAssertEqual(model.failure?.words(strings), strings.tailscaleAlwaysNotConnected)
  }

  func testAFormOrAdvancedRefusedByAlwaysSaysSo() async {
    host.refuse(Methods.ChatSettingsGet.self, reason: "notInBuild")
    let model = await settings()
    XCTAssertEqual(model.phase, .loadFailed)
    XCTAssertEqual(model.loadRefusal, .notInBuild)

    host.answer(Methods.ChatSettingsGet.self, form(entry: .applied))
    await model.load()
    XCTAssertNil(model.loadRefusal)
    host.refuse(Methods.SettingsSet.self)
    await model.turnOnAdvanced()
    XCTAssertEqual(model.failure, .refused(.notConnected))
  }

  func testAnAnswerOnceThePageShowsAnotherChatChangesNothing() async {
    host.answer(Methods.ChatSettingsGet.self, form())
    host.fail(Methods.ChatSettingsSave.self, .unauthorized)
    let model = await settings()
    var gone = 0
    model.onOwnerGone = { gone += 1 }
    model.set("temperature", mode: .custom, text: "0.4")
    host.hold(Methods.ChatSettingsSave.self)
    let saving = Task { await model.save() }
    await untilHeld(Methods.ChatSettingsSave.self)
    shown = ("c2", 2)
    host.release(Methods.ChatSettingsSave.self)
    let outcome = await saving.value
    XCTAssertEqual(outcome, .ignored)
    // The answer's refusal was the other owner's: nothing of it is taken,
    // and a sheet the page did not close closes.
    XCTAssertNil(model.failure)
    XCTAssertEqual(gone, 1)

    // Nor does a load: the sheet loads nothing for another chat.
    host.answer(Methods.ChatSettingsGet.self, form(temperature: "1"))
    await model.load()
    XCTAssertEqual(model.edit("temperature")?.text, "0.4")
    XCTAssertEqual(host.count(Methods.ChatSettingsGet.self), 1)
  }

  /// The page's conversation moved on under a sheet it did not close (the
  /// chat's id unchanged): Save says so instead of doing nothing.
  /// The page's conversation moved on under a sheet it did not close (a
  /// question disowned while the same chat shows): the next edit or Save
  /// closes the sheet, which has nothing left it can do, and sends nothing.
  func testAnEditOrSaveOnceTheOwnerHasGoneClosesTheSheet() async {
    host.answer(Methods.ChatSettingsGet.self, form())
    let model = await settings()
    var gone = 0
    model.onOwnerGone = { gone += 1 }
    shown = ("c1", 2)
    model.set("temperature", mode: .custom, text: "0.4")
    XCTAssertEqual(gone, 1)
    XCTAssertFalse(model.dirty, "nothing is taken")
    await settle()
    clock.advance()
    await settle()
    XCTAssertEqual(host.count(Methods.ChatSettingsCheck.self), 0)

    let other = await settings()
    other.set("temperature", mode: .custom, text: "0.4")
    other.onOwnerGone = { gone += 1 }
    shown = ("c1", 3)
    let outcome = await other.save()
    XCTAssertEqual(outcome, .ignored)
    XCTAssertEqual(gone, 2)
    XCTAssertEqual(host.count(Methods.ChatSettingsSave.self), 0)
  }

  func testResetAllIsOfferedOnlyForWhatTheAccountMayChange() async {
    var locked = form()
    locked.canEditSystemPrompt = false
    locked.systemPrompt = ChatSettingField(key: "system", kind: .text, mode: .custom, text: "Be brief")
    host.answer(Methods.ChatSettingsGet.self, locked)
    let model = await settings()
    XCTAssertFalse(model.canResetAll, "only the locked prompt holds a value of its own")
    model.set("temperature", mode: .custom, text: "0.4")
    XCTAssertTrue(model.canResetAll)
    model.resetAll()
    XCTAssertEqual(model.edit("system")?.text, "Be brief")
    XCTAssertFalse(model.canResetAll)
  }

  func testAnAccountChangeEndsTheSheet() async {
    host.answer(Methods.ChatSettingsGet.self, form())
    let model = await settings()
    var gone = 0
    model.onOwnerGone = { gone += 1 }
    accountChanged()
    XCTAssertEqual(gone, 1)
    XCTAssertFalse(model.owns)
    model.set("temperature", mode: .custom, text: "0.4")
    let outcome = await model.save()
    XCTAssertEqual(outcome, .ignored)
  }

  func testTheSummaryTurnsAdvancedOnAndBecomesTheEditor() async {
    host.answer(Methods.ChatSettingsGet.self, form(entry: .applied, temperature: "0.4"), form(temperature: "0.4"))
    host.answer(Methods.SettingsSet.self, AppSettingsDto(advancedFeaturesEnabled: true))
    let model = await settings()
    XCTAssertFalse(model.editing)
    model.set("temperature", mode: .custom, text: "1")
    XCTAssertEqual(model.edit("temperature")?.text, "0.4", "the summary takes no edits")

    // A second tap before the first answers sends nothing, so no second
    // reload can replace what is typed into the editor meanwhile.
    host.hold(Methods.SettingsSet.self)
    let first = Task { await model.turnOnAdvanced() }
    await untilHeld(Methods.SettingsSet.self)
    XCTAssertFalse(model.canTurnOnAdvanced)
    let second = Task { await model.turnOnAdvanced() }
    await settle()
    host.release(Methods.SettingsSet.self)
    host.release(Methods.SettingsSet.self)
    await first.value
    await second.value
    XCTAssertEqual(host.params(Methods.SettingsSet.self).map(\.advancedFeaturesEnabled), [true])
    XCTAssertEqual(host.count(Methods.ChatSettingsGet.self), 2)
    XCTAssertTrue(model.editing)
  }

  // MARK: Context & Usage

  private var gateway: HermesContextReportDto {
    HermesContextReportDto(
      model: "planner-large", contextUsed: 18_000, contextMax: 128_000,
      categories: [HermesContextCategoryDto(id: "conversation", tokens: 12_000)],
      totals: HermesTokenTotalsDto(input: 40_000, output: 3_000),
      planGauges: [HermesPlanGaugeDto(id: "day", usedFraction: 0.25)], canCompact: true)
  }

  private func context(answering: Bool = false) -> ChatContextModel {
    ChatContextModel(
      client: host, chatId: "h1", current: { [unowned self] in self.shown }, answering: { answering })
  }

  func testEachHermesConnectionShowsWhatItServes() async {
    shown = ("h1", 1)
    let strings = ConduitStrings(languageTag: "en")
    host.answer(Methods.HermesContextGet.self, gateway)
    let desktop = context()
    await desktop.load()
    XCTAssertEqual(host.params(Methods.HermesContextGet.self), [HermesContextRef(chatId: "h1")])
    XCTAssertEqual(
      ChatContextRows.sections(desktop.report!, strings).map(\.rows.count), [1, 1, 2, 1],
      "the window, what fills it, the totals and the plan")
    XCTAssertTrue(desktop.compactEnabled)

    // An API server: its totals only, and no Compact Now.
    host.answer(
      Methods.HermesContextGet.self, HermesContextReportDto(totals: HermesTokenTotalsDto(input: 900, calls: 2)))
    let server = context()
    await server.load()
    let sections = ChatContextRows.sections(server.report!, strings)
    XCTAssertEqual(sections.map(\.title), [strings.hermesContextWindow, strings.hermesContextTotals])
    XCTAssertEqual(sections.first?.rows, [ChatContextRows.Row(label: strings.hermesContextNoWindow)])
    XCTAssertFalse(server.compactOffered)
    // An estimate with no window size is still shown.
    XCTAssertEqual(
      ChatContextRows.sections(HermesContextReportDto(estimatedTotal: 4200), strings).first?.rows,
      [ChatContextRows.Row(label: strings.hermesContextRequestEstimate(tokens: "4,200"))])
  }

  func testAnOverfullWindowReadsAsFull() {
    let strings = ConduitStrings(languageTag: "en")
    let row = ChatContextRows.sections(
      HermesContextReportDto(contextUsed: 120_000, contextMax: 100_000), strings
    ).first?.rows.first
    XCTAssertEqual(row?.fill, 1)
    XCTAssertEqual(row?.value, strings.hermesContextPercentFull(percent: 100))
  }

  /// What was typed for a compaction that worked goes before the field is
  /// back, so nothing typed during the refresh after it is lost.
  func testACompactionThatWorkedClearsItsFocusBeforeTheFieldComesBack() async {
    shown = ("h1", 1)
    host.answer(Methods.HermesContextGet.self, gateway)
    host.answer(Methods.HermesContextCompact.self, HermesCompactResultDto(outcome: .compacted))
    let model = context()
    await model.load()
    var cleared = false
    var enabledBeforeCleared = false
    model.onChange = { if model.compactEnabled, !cleared, model.note != nil { enabledBeforeCleared = true } }
    host.hold(Methods.HermesContextGet.self)
    let compacting = Task { await model.compact(focus: "tests") { cleared = true } }
    await untilHeld(Methods.HermesContextGet.self)
    XCTAssertTrue(cleared, "cleared once the compaction answered, before the refresh")
    XCTAssertFalse(enabledBeforeCleared)
    host.release(Methods.HermesContextGet.self)
    await compacting.value
  }

  func testCompactNowWhileAReplyRunsSendsNothing() async {
    shown = ("h1", 1)
    host.answer(Methods.HermesContextGet.self, gateway)
    let model = context(answering: true)
    await model.load()
    await model.compact(focus: "tests")
    XCTAssertEqual(model.note, .wait)
    XCTAssertEqual(host.count(Methods.HermesContextCompact.self), 0)
  }

  func testAPendingCompactionHoldsCompactNowUntilTheChatChanges() async {
    shown = ("h1", 1)
    var compacting = gateway
    compacting.compacting = true
    host.answer(Methods.HermesContextGet.self, gateway, compacting, gateway)
    host.answer(Methods.HermesContextCompact.self, HermesCompactResultDto(outcome: .pending))
    let model = context()
    await model.load()
    host.hold(Methods.HermesContextCompact.self)
    let compacting1 = Task { await model.compact(focus: " tests ") }
    await untilHeld(Methods.HermesContextCompact.self)
    let second = Task { await model.compact(focus: "again") }
    await settle()
    XCTAssertEqual(host.count(Methods.HermesContextCompact.self), 1, "a second press sends nothing")
    host.release(Methods.HermesContextCompact.self)
    host.release(Methods.HermesContextCompact.self)
    await compacting1.value
    await second.value

    XCTAssertEqual(host.params(Methods.HermesContextCompact.self), [HermesCompact(chatId: "h1", focus: "tests")])
    XCTAssertTrue(model.pending)
    XCTAssertFalse(model.compactEnabled)
    XCTAssertEqual(host.count(Methods.HermesContextGet.self), 2, "the report is read again")

    // Another chat's change is not this one's.
    host.send(.chatsChanged(ChatsChanged(chatId: "h2")), named: "chats.changed")
    await settle()
    XCTAssertEqual(host.count(Methods.HermesContextGet.self), 2)
    host.send(.chatsChanged(ChatsChanged(chatId: "h1")), named: "chats.changed")
    await settle()
    XCTAssertEqual(host.count(Methods.HermesContextGet.self), 3)
    XCTAssertFalse(model.pending)
    XCTAssertTrue(model.compactEnabled)
  }

  func testAReportOrCompactionRefusedByAlwaysSaysSo() async {
    shown = ("h1", 1)
    let strings = ConduitStrings(languageTag: "en")
    host.refuse(Methods.HermesContextGet.self)
    let model = context()
    await model.load()
    XCTAssertEqual(model.phase, .loadFailed)
    XCTAssertEqual(model.loadRefusal, .notConnected)

    host.answer(Methods.HermesContextGet.self, gateway)
    await model.load()
    XCTAssertNil(model.loadRefusal)
    host.refuse(Methods.HermesContextCompact.self, reason: "notInBuild")
    await model.compact(focus: "")
    XCTAssertEqual(model.note, .refused(.notInBuild))
    XCTAssertEqual(ChatContextRows.note(.refused(.notInBuild), strings).lines, [strings.tailscaleAlwaysNotInBuild])
  }

  func testACompactionAnsweredForAnotherChatChangesNothing() async {
    shown = ("h1", 1)
    host.answer(Methods.HermesContextGet.self, gateway)
    host.answer(Methods.HermesContextCompact.self, HermesCompactResultDto(outcome: .compacted))
    let model = context()
    await model.load()
    host.hold(Methods.HermesContextCompact.self)
    let compacting = Task { await model.compact(focus: "") }
    await untilHeld(Methods.HermesContextCompact.self)
    shown = ("c2", 2)
    host.release(Methods.HermesContextCompact.self)
    await compacting.value
    XCTAssertNil(model.note)
    XCTAssertEqual(host.count(Methods.HermesContextGet.self), 1)
  }
}
