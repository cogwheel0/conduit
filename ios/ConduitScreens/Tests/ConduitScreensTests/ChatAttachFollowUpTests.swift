import ConduitProtocol
import ConduitStrings
import XCTest

@testable import ConduitScreens

final class PageNoticesTests: XCTestCase {
  /// The composer's notice passes over the message box and never waits for
  /// an alert: the person keeps typing. The same facts again change nothing.
  func testTheComposersNoticePassesAndIsNeverAnAlert() {
    var notices = PageNotices()
    notices.composer("Voice input is not available", action: nil, revision: 1)
    XCTAssertEqual(notices.passing, PageNotices.Notice(text: "Voice input is not available", revision: 1))
    XCTAssertNil(notices.next(canPresent: true), "no alert")
    XCTAssertTrue(notices.isEmpty)
    XCTAssertTrue(notices.passed(4, seen: true, held: false, conversation: nil))
    XCTAssertNil(notices.passing)
    notices.composer("Voice input is not available", action: nil, revision: 1)
    XCTAssertNil(notices.passing, "said once")
  }

  func testRetrySendsItsNoticeOnceAndANewerNoticeTakesItsPlace() {
    var notices = PageNotices()
    notices.composer("The draft could not be saved", action: "Retry", revision: 4)
    notices.composer("The draft could not be saved", action: "Retry", revision: 5)
    XCTAssertEqual(notices.passing?.revision, 5)
    XCTAssertEqual(notices.act(), 5)
    XCTAssertNil(notices.act(), "once")
    XCTAssertNil(notices.passing)
    // One without an action does nothing when pressed.
    notices.composer("Voice input is not available", action: nil, revision: 6)
    XCTAssertNil(notices.act())
    // Gone with the page (no words): what passes stays until its time is up.
    notices.composer(nil, action: nil, revision: 7)
    XCTAssertEqual(notices.passing?.revision, 6)
  }

  /// A notice's time runs only while it can be seen: not under a sheet, a
  /// picker or an alert, not while the page has stepped aside or the app is
  /// in the background. VoiceOver on it holds it at least two seconds more,
  /// and it goes when the page shows another chat than the one it came in.
  func testANoticesTimeRunsOnlyWhileItCanBeSeen() {
    var notices = PageNotices()
    notices.composer("The draft could not be saved", action: "Retry", revision: 1, conversation: 3)
    XCTAssertFalse(notices.passed(100, seen: false, held: false, conversation: 3), "covered: its time waits")
    XCTAssertFalse(notices.passed(7.9, seen: true, held: false, conversation: 3))
    XCTAssertTrue(notices.passed(0.2, seen: true, held: false, conversation: 3), "8 seconds seen, with an action")
    XCTAssertNil(notices.passing)

    notices.composer("Voice input is not available", action: nil, revision: 2, conversation: 3)
    XCTAssertFalse(notices.passed(3.9, seen: true, held: false, conversation: 3))
    XCTAssertFalse(notices.passed(5, seen: true, held: true, conversation: 3), "VoiceOver on it")
    XCTAssertFalse(notices.passed(1.9, seen: true, held: false, conversation: 3), "two seconds more once it leaves")
    XCTAssertTrue(notices.passed(0.2, seen: true, held: false, conversation: 3))

    notices.composer("The draft could not be saved", action: "Retry", revision: 3, chat: "chat-a", conversation: 3)
    XCTAssertTrue(notices.passed(0, seen: false, held: false, chat: "chat-b", conversation: 4), "another chat: it goes")
    XCTAssertNil(notices.passing)
  }

  /// A notice belongs to the app's chat it came in, not to the page's
  /// counter alone: the counter moves as the chat shown first opens (and
  /// stays when a new chat gets its id on its first send). It goes only
  /// when the page shows another chat, where both change.
  func testANoticeStaysWithItsChatThroughTheFirstOpenAndANewChatsId() {
    var notices = PageNotices()
    // Came while the first open was out: the counter moves, the chat does not.
    notices.composer("The draft could not be saved", action: "Retry", revision: 1, chat: "chat-a", conversation: 0)
    XCTAssertFalse(notices.passed(0.25, seen: true, held: false, chat: "chat-a", conversation: 1))
    XCTAssertNotNil(notices.passing, "the same chat")
    // A new chat gets its id: the chat changes, the counter does not.
    notices.composer("The draft could not be saved", action: "Retry", revision: 2, chat: nil, conversation: 2)
    notices.shows(chat: "chat-b", conversation: 2)
    XCTAssertFalse(notices.passed(0.25, seen: true, held: false, chat: "chat-b", conversation: 2))
    XCTAssertNotNil(notices.passing, "the same new chat, now stored")
    // And New Chat after it is another chat, though neither had an id when
    // the notice came.
    XCTAssertTrue(notices.passed(0.25, seen: true, held: false, chat: nil, conversation: 3))
    // From a new chat to a stored one: both change.
    notices.composer("The draft could not be saved", action: "Retry", revision: 3, chat: nil, conversation: 3)
    XCTAssertTrue(notices.passed(0.25, seen: true, held: false, chat: "chat-c", conversation: 4))
  }

  func testThePagesOwnNoticesStillWaitForAnAlert() {
    var notices = PageNotices()
    notices.page("2 files you picked couldn't be attached.")
    notices.composer("The draft could not be read", action: "Retry", revision: 4)
    XCTAssertEqual(notices.next(canPresent: true)?.text, "2 files you picked couldn't be attached.")
    XCTAssertNil(notices.next(canPresent: true))
    XCTAssertEqual(notices.passing?.text, "The draft could not be read")
  }

  /// A notice from the composer takes the capsule at once, over dictation's
  /// state (a recording that could not be saved comes while it records), and
  /// dictation's state comes back when it goes; the chat's state shows only
  /// when neither does.
  func testTheComposersNoticeShowsOverDictationAndTheChatsState() {
    var notices = PageNotices()
    notices.composer("Your recording could not be saved", action: nil, revision: 1)
    XCTAssertEqual(
      notices.capsule(dictation: "Recording 0:05", status: "Responding"),
      PageNotices.Capsule(text: "Your recording could not be saved", action: nil, wide: true))
    _ = notices.passed(4, seen: true, held: false, conversation: nil)
    XCTAssertEqual(
      notices.capsule(dictation: "Recording 0:09", status: "Responding"),
      PageNotices.Capsule(text: "Recording 0:09", action: nil, wide: false))
    notices.composer("The draft could not be saved", action: "Retry", revision: 2)
    XCTAssertEqual(
      notices.capsule(dictation: nil, status: "Responding"),
      PageNotices.Capsule(text: "The draft could not be saved", action: "Retry", wide: true))
    _ = notices.act()
    XCTAssertEqual(
      notices.capsule(dictation: nil, status: "Responding"), PageNotices.Capsule(text: "Responding", action: nil, wide: false))
    XCTAssertEqual(notices.capsule(dictation: nil, status: nil), PageNotices.Capsule(text: nil, action: nil, wide: false))
  }

  /// A notice for one conversation (an edit's refusal) is not said once the
  /// page shows another, however long it waited for a sheet or an alert.
  func testANoticeForAConversationThePageLeftIsNotSaid() {
    var notices = PageNotices()
    notices.page("The edit could not be sent.", conversation: 3)
    notices.page("Saved elsewhere.")
    XCTAssertEqual(notices.next(canPresent: true, conversation: 4)?.text, "Saved elsewhere.")
    XCTAssertTrue(notices.isEmpty)
    notices.page("The edit could not be sent.", conversation: 4)
    XCTAssertEqual(notices.next(canPresent: true, conversation: 4)?.text, "The edit could not be sent.")
  }

  /// A branch's session the app could not open is said on the chat the
  /// branch was asked from, never on another the page moved to meanwhile.
  func testAFailedOpenIsSaidOnlyOnTheChatItWasAskedFrom() throws {
    var notices = PageNotices()
    let notice = try XCTUnwrap(PageNotices.cannotOpen("Something went wrong.", asked: 3))
    notices.page(notice.text, conversation: notice.conversation)
    XCTAssertEqual(notices.next(canPresent: true, conversation: 3)?.text, "Something went wrong.")
    notices.page(notice.text, conversation: notice.conversation)
    XCTAssertNil(notices.next(canPresent: true, conversation: 4), "the page shows another chat")
    XCTAssertNil(PageNotices.cannotOpen("Something went wrong.", asked: nil), "never one said on any chat")
  }
}

final class WebPageRefusalTests: XCTestCase {
  func testARetryableRefusalAsksAgainAndAChangedChatClosesTheAlert() {
    XCTAssertEqual(WebPageRefusal.next(.success(nil), failed: "Error"), .done)
    XCTAssertEqual(
      WebPageRefusal.next(.success(WebPageRefusal(words: "Not a web address", retry: true)), failed: "Error"),
      .askAgain("Not a web address"))
    XCTAssertEqual(
      WebPageRefusal.next(.success(WebPageRefusal(words: "The chat changed", retry: false)), failed: "Error"),
      .close("The chat changed"))
    XCTAssertEqual(
      WebPageRefusal.next(.success(WebPageRefusal(words: "", retry: false)), failed: "Error"), .close(nil))
    XCTAssertEqual(
      WebPageRefusal.next(.failure(RpcError.internal("no channel")), failed: "Error"), .askAgain("Error"))
  }
}

final class StagedPicksTests: XCTestCase {
  func testCopiesTheAppDidNotTakeGoAndNothingOutsideTheFolderIsTouched() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "staged-picks-test-\(UUID().uuidString)", isDirectory: true)
    let folder = root.appendingPathComponent("conduit-native-picks", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let copy = folder.appendingPathComponent("a1-tide-table.pdf")
    let outside = root.appendingPathComponent("tide-table.pdf")
    for file in [copy, outside] { try Data("tides".utf8).write(to: file) }

    StagedPicks.discard(
      [copy.path, outside.path, folder.appendingPathComponent("../tide-table.pdf").path], in: folder)

    XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
  }
}

private func field(
  _ key: String, type: ValveFieldType = .text, isDefault: Bool = true, hasDefault: Bool = true,
  text: String = "", seed: String = ""
) -> ValveField {
  ValveField(
    key: key, title: key.capitalized, type: type, isDefault: isDefault, hasDefault: hasDefault, text: text,
    seed: seed)
}

final class ValveFormTests: XCTestCase {
  func testOnlyWhatThePersonChangedIsSentAndAValueBackToItsLoadedSelfIsClean() {
    var form = ValveForm([
      field("region", isDefault: false, text: "North Bay"),
      field("units", type: .choice, seed: "metric"),
      field("alerts", type: .boolean, isDefault: false, text: "true"),
    ])
    XCTAssertFalse(form.edited)

    form.set("region", text: "South Bay")
    form.useDefault("units", false)
    XCTAssertTrue(form.edited)
    XCTAssertEqual(
      form.changes,
      [
        ValveEdit(key: "region", isDefault: false, text: "South Bay"),
        ValveEdit(key: "units", isDefault: false, text: "metric"),
      ])

    form.set("region", text: "North Bay")
    form.useDefault("units", true)
    XCTAssertFalse(form.edited)
    XCTAssertEqual(form.changes, [])

    form.useDefault("alerts", true)
    XCTAssertEqual(form.changes, [ValveEdit(key: "alerts", isDefault: true, text: "true")])
  }

  func testAFieldAtItsDefaultSaysDefaultOrNoneAndIsCustomOnceGivenAValue() {
    let withDefault = field("depth", type: .number, seed: "10")
    let without = field("token", hasDefault: false)
    var form = ValveForm([withDefault, without])
    XCTAssertEqual(form.mode(withDefault), .serverDefault)
    XCTAssertEqual(form.mode(without), .none)
    // A default's unused text moving is no change.
    form.set("token", text: "")
    XCTAssertEqual(form.mode(without), .custom)
    XCTAssertEqual(form.value("depth")?.text, "10")
  }

  func testANumberThatDoesNotReadAsOneHoldsSaveBackAndSaysSo() {
    var form = ValveForm([
      field("depth", type: .number, isDefault: false, text: "4.5"),
      field("days", type: .integer, isDefault: false, text: "3"),
      field("note", isDefault: false, text: "x"),
    ])
    XCTAssertTrue(form.valid)
    form.set("depth", text: "12x")
    form.set("days", text: "-2")
    XCTAssertTrue(form.edited)
    XCTAssertFalse(form.valid)
    XCTAssertEqual(form.problem("depth"), .notANumber)
    XCTAssertNil(form.problem("days"))
    // Cleared is not the default: the other two forms keep the last number.
    form.set("depth", text: "  ")
    XCTAssertEqual(form.problem("depth"), .notANumber)
    form.set("days", text: "2.5")
    XCTAssertEqual(form.problem("days"), .notAWholeNumber)
    form.set("depth", text: "-0.25")
    form.set("days", text: " 7 ")
    XCTAssertTrue(form.valid)
    // A field back at its default is not checked.
    form.set("depth", text: "abc")
    form.useDefault("depth", true)
    XCTAssertTrue(form.valid)
  }

  func testASaveRefusalIsWordedByItsReasonTheServersOwnWordsFirst() {
    let strings = ConduitStrings(languageTag: "en")
    func refusal(_ reason: String, _ detail: String? = nil) -> ValveSaveFailure {
      var args = ["reason": reason]
      args["detail"] = detail
      return ValveSaveFailure(RpcError(code: .invalidParams, args: args))
    }
    XCTAssertEqual(refusal("invalid", "Depth must be a number").words(strings), "Depth must be a number")
    XCTAssertEqual(refusal("invalid").words(strings), strings.personalToolSettingsInvalid)
    XCTAssertEqual(refusal("denied"), .unavailable)
    XCTAssertEqual(refusal("ownerChanged"), .ownerChanged)
    XCTAssertEqual(ValveSaveFailure(RpcError(code: .offline)), .failed)
    let always = ValveSaveFailure(RpcError(code: .tailscaleNotConnected, args: ["routing": "always"]))
    XCTAssertEqual(always, .refused(.notConnected))
    XCTAssertEqual(always.words(strings), strings.tailscaleAlwaysNotConnected)
  }
}

@MainActor
final class ToolSettingsModelTests: XCTestCase {
  let tide = ToolSettingsTarget(kind: .tool, id: "tide-tables", label: "Tide Tables")

  func document(_ phase: ValvesPhase = .ready, region: String = "North Bay") -> ValvesDocument {
    ValvesDocument(
      kind: .tool, id: "tide-tables", label: "Tide Tables", phase: phase,
      fields: [field("region", isDefault: false, text: region), field("units", seed: "metric")])
  }

  func testALoneTargetLoadsAndSaveSendsOnlyTheChangedField() async {
    let host = FakeHost()
    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-a"))
    host.answer(Methods.ValvesGet.self, document())
    host.answer(Methods.ValvesSave.self, document(region: "South Bay"))
    let model = ToolSettingsModel(client: host, targets: [tide])
    await model.start()
    XCTAssertEqual(model.phase, .ready)
    XCTAssertEqual(host.params(Methods.ValvesGet.self), [ValvesRef(kind: .tool, id: "tide-tables", label: "Tide Tables")])

    // Nothing changed: nothing to save.
    let unchanged = await model.save()
    XCTAssertFalse(unchanged)
    XCTAssertEqual(host.count(Methods.ValvesSave.self), 0)

    model.form.set("region", text: "South Bay")
    let saved = await model.save()
    XCTAssertTrue(saved)
    XCTAssertEqual(
      host.params(Methods.ValvesSave.self).map(\.values),
      [[ValveEdit(key: "region", isDefault: false, text: "South Bay")]])
  }

  func testATextThatIsNotANumberIsNotSent() async {
    let host = FakeHost()
    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-a"))
    host.answer(
      Methods.ValvesGet.self,
      ValvesDocument(
        kind: .tool, id: "tide-tables", label: "Tide Tables", phase: .ready,
        fields: [field("depth", type: .number, isDefault: false, text: "4")]))
    let model = ToolSettingsModel(client: host, targets: [tide])
    await model.start()
    model.form.set("depth", text: "")
    let saved = await model.save()
    XCTAssertFalse(saved)
    XCTAssertEqual(host.count(Methods.ValvesSave.self), 0)
  }

  func testASlowAccountLookupDoesNotLoadOverATargetOpenedMeanwhile() async {
    let host = FakeHost()
    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-a"))
    host.answer(Methods.ValvesGet.self, document())
    host.hold(Methods.AccountsList.self)
    let pipe = ToolSettingsTarget(kind: .function, id: "harbour-pipe", label: "Harbour")
    let model = ToolSettingsModel(client: host, targets: [tide, pipe])
    let starting = Task { await model.start() }
    let held = await host.untilHeld(Methods.AccountsList.self)
    XCTAssertTrue(held)
    host.release(Methods.AccountsList.self)
    await model.open(tide)
    model.form.set("region", text: "South Bay")
    await starting.value
    XCTAssertEqual(host.count(Methods.ValvesGet.self), 1)
    XCTAssertEqual(model.form.value("region")?.text, "South Bay")
  }

  func testWithTheAccountUnknownNothingLoadsAndAnyAccountEventEndsTheForm() async {
    let host = FakeHost()
    host.fail(Methods.AccountsList.self, .offline)
    host.answer(Methods.ValvesGet.self, document())
    let model = ToolSettingsModel(client: host, targets: [tide])
    var closed = 0
    model.onAccountChanged = { closed += 1 }
    await model.start()
    XCTAssertEqual(model.phase, .loadFailed)
    XCTAssertEqual(host.count(Methods.ValvesGet.self), 0)

    // Retry looks the account up again first.
    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-a"))
    await model.retry()
    XCTAssertEqual(model.phase, .ready)
    XCTAssertEqual(host.count(Methods.ValvesGet.self), 1)

    let other = FakeHost()
    other.fail(Methods.AccountsList.self, .offline)
    let unknown = ToolSettingsModel(client: other, targets: [tide])
    unknown.onAccountChanged = { closed += 1 }
    await unknown.start()
    other.send(.accountsChanged(AccountsChanged(activeAccountId: "account-b")), named: "accounts.changed")
    XCTAssertEqual(unknown.phase, .ownerChanged)
    XCTAssertEqual(closed, 1)
    await unknown.retry()
    XCTAssertEqual(unknown.phase, .ownerChanged)
    XCTAssertEqual(other.count(Methods.ValvesGet.self), 0)
  }

  func testARefusedSaveKeepsTheEditsAndSaysWhy() async {
    let host = FakeHost()
    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-a"))
    host.answer(Methods.ValvesGet.self, document())
    host.answers[Methods.ValvesSave.name] = [
      .failure(RpcError(code: .invalidParams, args: ["reason": "invalid", "detail": "Unknown region"]))
    ]
    let model = ToolSettingsModel(client: host, targets: [tide])
    await model.start()
    model.form.set("region", text: "Atlantis")
    let saved = await model.save()
    XCTAssertFalse(saved)
    XCTAssertEqual(model.failure, .invalid("Unknown region"))
    XCTAssertTrue(model.form.edited)
    XCTAssertFalse(model.saving)
  }

  func testWithSeveralTargetsNothingLoadsUntilOneIsOpenedAndEachPhaseShows() async {
    let host = FakeHost()
    host.answer(Methods.ValvesGet.self, document(.unavailable), document(.ownerChanged))
    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-a"))
    let pipe = ToolSettingsTarget(kind: .function, id: "harbour-pipe", label: "Harbour")
    let model = ToolSettingsModel(client: host, targets: [tide, pipe])
    await model.start()
    XCTAssertNil(model.target)
    XCTAssertEqual(host.count(Methods.ValvesGet.self), 0)
    await model.open(pipe)
    XCTAssertEqual(model.phase, .unavailable)
    model.close()
    await model.open(tide)
    XCTAssertEqual(model.phase, .ownerChanged)
    host.fail(Methods.ValvesGet.self, .offline)
    await model.retry()
    XCTAssertEqual(model.phase, .loadFailed)
    XCTAssertNil(model.loadRefusal)
    host.refuse(Methods.ValvesGet.self)
    await model.retry()
    XCTAssertEqual(model.phase, .loadFailed)
    XCTAssertEqual(model.loadRefusal, .notConnected)
  }

  func testAnotherAccountInUseClosesTheFormAndSavesNothing() async {
    let host = FakeHost()
    host.answer(Methods.AccountsList.self, AccountList(activeAccountId: "account-a", inCharge: "a"))
    host.answer(Methods.ValvesGet.self, document())
    let model = ToolSettingsModel(client: host, targets: [tide])
    var closed = 0
    model.onAccountChanged = { closed += 1 }
    await model.start()
    model.form.set("region", text: "South Bay")

    host.send(
      .accountsChanged(AccountsChanged(activeAccountId: "account-a", inCharge: "a")), named: "accounts.changed")
    XCTAssertEqual(closed, 0)
    host.send(.accountsChanged(AccountsChanged(activeAccountId: "account-b")), named: "accounts.changed")
    XCTAssertEqual(closed, 1)
    XCTAssertEqual(model.phase, .ownerChanged)
    let saved = await model.save()
    XCTAssertFalse(saved)
    XCTAssertEqual(host.count(Methods.ValvesSave.self), 0)
  }
}

/// Runs the core's shared Direct MCP content cases
/// (`packages/conduit_core/test/fixtures/direct_mcp_content/insertion.json`)
/// against the page's copy of the rules.
final class McpInsertionFixtureTests: XCTestCase {
  static let fixture = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()  // ConduitScreensTests
    .deletingLastPathComponent()  // Tests
    .deletingLastPathComponent()  // ConduitScreens
    .deletingLastPathComponent()  // ios
    .deletingLastPathComponent()  // the repository
    .appendingPathComponent("packages/conduit_core/test/fixtures/direct_mcp_content/insertion.json")

  var file: [String: Any] = [:]

  override func setUpWithError() throws {
    file = try XCTUnwrap(
      try JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixture)) as? [String: Any])
  }

  func cases(_ key: String) throws -> [[String: Any]] {
    let cases = try XCTUnwrap(file[key] as? [[String: Any]])
    XCTAssertFalse(cases.isEmpty, key)
    return cases
  }

  func text(_ value: Any?) -> String {
    if let repeated = value as? [String: Any] {
      return String(
        repeating: repeated["repeat"] as? String ?? "", count: repeated["count"] as? Int ?? 0)
    }
    return value as? String ?? ""
  }

  func testTheLimits() throws {
    let limits = try XCTUnwrap(file["limits"] as? [String: Int])
    XCTAssertEqual(limits["insertionBytes"], McpInsertion.maxInsertionBytes)
    XCTAssertEqual(limits["argumentBytes"], McpInsertion.maxArgumentBytes)
  }

  func testTheInsertionText() throws {
    let roles = try XCTUnwrap(file["roles"] as? [String: String])
    for testCase in try cases("insertion") {
      let messages = (testCase["messages"] as? [[String: String]] ?? []).map {
        McpPromptMessage(role: $0["role"] ?? "", text: $0["text"] ?? "")
      }
      let heading = testCase["heading"] as? String ?? ""
      let inserted =
        testCase["prompt"] as? Bool == true
        ? McpInsertion.prompt(heading: heading, messages: messages) {
          switch $0 {
          case "system": roles["system"]!
          case "assistant": roles["assistant"]!
          default: roles["user"]!
          }
        }
        : McpInsertion.resource(heading: heading, text: messages.map(\.text).joined())
      XCTAssertEqual(inserted, testCase["expect"] as? String, testCase["name"] as? String ?? "")
    }
  }

  func testWhereItLands() throws {
    for testCase in try cases("atSelection") {
      let result = McpInsertion.insert(
        testCase["content"] as? String ?? "", into: testCase["text"] as? String ?? "",
        start: testCase["start"] as? Int, end: testCase["end"] as? Int)
      let expect = try XCTUnwrap(testCase["expect"] as? [String: Any])
      let name = testCase["name"] as? String ?? ""
      XCTAssertEqual(result.text, expect["text"] as? String, name)
      XCTAssertEqual(result.caret, expect["caret"] as? Int, name)
    }
  }

  func testTheByteLimits() throws {
    for testCase in try cases("fits") {
      XCTAssertEqual(
        McpInsertion.fits(
          text(testCase["content"]), into: text(testCase["text"]), start: testCase["start"] as? Int,
          end: testCase["end"] as? Int),
        testCase["expect"] as? Bool, testCase["name"] as? String ?? "")
    }
    for testCase in try cases("insertionTooLarge") {
      XCTAssertEqual(
        McpInsertion.tooLarge(text(testCase["text"])), testCase["expect"] as? Bool,
        testCase["name"] as? String ?? "")
    }
    for testCase in try cases("argumentTooLarge") {
      XCTAssertEqual(
        McpInsertion.argumentTooLarge(text(testCase["text"])), testCase["expect"] as? Bool,
        testCase["name"] as? String ?? "")
    }
  }

  func testTheSearchFilter() throws {
    for testCase in try cases("filter") {
      let prompts = (testCase["prompts"] as? [[String: String]] ?? []).map {
        McpPromptSummary(name: $0["name"]!, displayName: $0["displayName"]!, description: $0["description"]!)
      }
      let resources = (testCase["resources"] as? [[String: String]] ?? []).map {
        McpResourceSummary(uri: $0["uri"]!, displayName: $0["displayName"]!, description: $0["description"]!)
      }
      let query = testCase["query"] as? String ?? ""
      let name = testCase["name"] as? String ?? ""
      XCTAssertEqual(
        McpInsertion.filter(prompts, query).compactMap { prompt in prompts.firstIndex { $0 == prompt } },
        testCase["expectPrompts"] as? [Int], name)
      XCTAssertEqual(
        McpInsertion.filter(resources, query).compactMap { resource in resources.firstIndex { $0 == resource } },
        testCase["expectResources"] as? [Int], name)
    }
  }
}

final class McpInsertOutcomeTests: XCTestCase {
  let place = McpInsertion.Place(chatId: "chat-harbour", start: 6, end: 6)

  func testItLandsWhereTheCaretWasOnTheTextNowClamped() {
    XCTAssertEqual(
      McpInsertion.outcome("tides ", at: place, chatId: "chat-harbour", text: "Check high water", takesTyping: true),
      .insert(text: "Check tides high water", caret: 12))
    // The draft got shorter meanwhile: at its end.
    XCTAssertEqual(
      McpInsertion.outcome("X", at: place, chatId: "chat-harbour", text: "Hi", takesTyping: true),
      .insert(text: "HiX", caret: 3))
  }

  func testAnotherChatAFieldNotTypingAndTooMuchInsertNothing() {
    XCTAssertEqual(
      McpInsertion.outcome("X", at: place, chatId: "chat-dunes", text: "Hello", takesTyping: true), .otherChat)
    XCTAssertEqual(
      McpInsertion.outcome("X", at: place, chatId: "chat-harbour", text: "Hello", takesTyping: false),
      .notTyping)
    XCTAssertEqual(
      McpInsertion.outcome(
        String(repeating: "a", count: McpInsertion.maxInsertionBytes), at: place, chatId: "chat-harbour",
        text: "Hello", takesTyping: true),
      .tooLarge)
  }
}

@MainActor
final class McpContentModelTests: XCTestCase {
  let strings = ConduitStrings(languageTag: "en")
  let summary = McpPromptSummary(
    name: "summarise", displayName: "Summarise",
    arguments: [McpPromptArgument(name: "place", label: "Place", required: true)])

  func host() -> FakeHost {
    let host = FakeHost()
    host.answer(
      Methods.McpList.self,
      McpServerList(servers: [
        McpServerSummary(id: "off", name: "Old", endpoint: "https://mcp.example.com/old", enabled: false),
        McpServerSummary(id: "tides", name: "Tide Server", endpoint: "https://mcp.example.com/tides"),
      ]))
    host.answer(
      Methods.McpContent.self,
      McpContent(
        serverId: "tides", serverName: "Tide Server", prompts: [summary],
        resources: [McpResourceSummary(uri: "tides://harbour", displayName: "Harbour")]))
    return host
  }

  func testOnlyEnabledServersShowAndTheFirstOnesContentLoads() async {
    let host = host()
    let model = McpContentModel(client: host, strings: strings)
    await model.start()
    guard case .loaded(let servers) = model.servers else { return XCTFail("\(model.servers)") }
    XCTAssertEqual(servers.map(\.id), ["tides"])
    XCTAssertEqual(host.params(Methods.McpContent.self), [McpRef(id: "tides")])
    XCTAssertEqual(model.shown.prompts.map(\.name), ["summarise"])
    model.query = "harb"
    XCTAssertEqual(model.shown.prompts, [])
    XCTAssertEqual(model.shown.resources.map(\.uri), ["tides://harbour"])
  }

  func testAPromptsPreviewIsWhatItInsertsAndARefusalIsWordedByItsReason() async {
    let host = host()
    host.answer(
      Methods.McpGetPrompt.self,
      McpContentPreview(messages: [
        McpPromptMessage(role: "system", text: "You read tide tables."),
        McpPromptMessage(role: "user", text: "Harbour Point?"),
      ]))
    let model = McpContentModel(client: host, strings: strings)
    await model.start()
    let preview = await model.preview(summary, arguments: ["place": "Harbour Point"])
    XCTAssertEqual(
      preview,
      .ready("MCP prompt from Tide Server: Summarise\n\nSystem:\nYou read tide tables.\n\nUser:\nHarbour Point?"))
    XCTAssertEqual(
      host.params(Methods.McpGetPrompt.self),
      [McpGetPrompt(serverId: "tides", name: "summarise", arguments: ["place": "Harbour Point"])])

    host.answers[Methods.McpReadResource.name] = [
      .failure(RpcError(code: .invalidParams, args: ["reason": "unsupported"]))
    ]
    let refused = await model.preview(McpResourceSummary(uri: "tides://harbour", displayName: "Harbour"))
    XCTAssertEqual(refused, .failed(.unsupported))
    XCTAssertEqual(McpLoadFailure.unsupported.words(strings), strings.directMcpContentUnsupported)
    host.refuse(Methods.McpGetPrompt.self, reason: "notInBuild")
    let always = await model.preview(summary, arguments: ["place": "Harbour Point"])
    XCTAssertEqual(always, .failed(.refused(.notInBuild)))

    host.answer(
      Methods.McpReadResource.self,
      McpContentPreview(messages: [
        McpPromptMessage(role: "", text: String(repeating: "a", count: McpInsertion.maxInsertionBytes))
      ]))
    let large = await model.preview(McpResourceSummary(uri: "tides://harbour", displayName: "Harbour"))
    XCTAssertEqual(large, .failed(.tooLarge))
  }

  func testArgumentsAreCheckedAndEmptyOnesAreNotSent() {
    XCTAssertEqual(
      McpContentModel.problems(summary, ["place": "  "], strings: strings), ["place": strings.requiredFieldHelper])
    XCTAssertEqual(
      McpContentModel.problems(
        summary, ["place": String(repeating: "a", count: McpInsertion.maxArgumentBytes + 1)], strings: strings),
      ["place": strings.directMcpContentTooLarge])
    XCTAssertEqual(McpContentModel.problems(summary, ["place": "Harbour"], strings: strings), [:])
    XCTAssertEqual(McpContentModel.arguments(["place": "Harbour", "day": ""]), ["place": "Harbour"])
  }

  func testNoServerAndAFailedListSaySo() async {
    let none = FakeHost()
    none.answer(Methods.McpList.self, McpServerList(servers: []))
    let empty = McpContentModel(client: none, strings: strings)
    await empty.start()
    XCTAssertEqual(empty.servers, .loaded([]))
    XCTAssertEqual(none.count(Methods.McpContent.self), 0)

    let failing = FakeHost()
    failing.fail(Methods.McpList.self, .offline)
    let failed = McpContentModel(client: failing, strings: strings)
    await failed.start()
    XCTAssertEqual(failed.servers, .failed)
    XCTAssertNil(failed.loadRefusal)

    failing.refuse(Methods.McpList.self)
    await failed.start()
    XCTAssertEqual(failed.servers, .failed)
    XCTAssertEqual(failed.loadRefusal, .notConnected)

    let refusing = host()
    refusing.refuse(Methods.McpContent.self, reason: "notInBuild")
    let content = McpContentModel(client: refusing, strings: strings)
    await content.start()
    XCTAssertEqual(content.content, .failed)
    XCTAssertEqual(content.loadRefusal, .notInBuild)
  }
}

/// A suggested follow-up tapped while the tray holds files: it goes as the
/// app's own follow-up (`SendTurn.followUp`), and the page keeps it.
@MainActor
final class FollowUpSendTests: XCTestCase {
  private let host = FakeHost()
  private let tray = [
    ChatPageFacts.TrayItem(key: "file:/tmp/shore.png", name: "shore.png", image: true, status: .completed),
    ChatPageFacts.TrayItem(key: "context:w1", name: "Tides", context: true, status: .completed),
  ]

  private func shown() async -> TranscriptModel {
    host.answer(Methods.EventsSubscribe.self, EventSubscription())
    host.answer(Methods.ChatsOpen.self, OpenChat(chatId: "c1"))
    host.answer(
      Methods.ChatsGet.self,
      ChatResult(chat: ChatDetail(summary: ChatSummary(id: "c1", title: "Tides", updatedAtMs: 0))))
    let model = TranscriptModel(client: host) { _ in }
    await model.start()
    for _ in 0..<50 { await Task.yield() }
    return model
  }

  private func sendFollowUp(_ model: TranscriptModel, _ words: String) async throws {
    let taken = ComposerRules.sendTakes(tray, draft: false)
    _ = try await model.send(
      words, files: taken.files.map { ChatFileDto(name: $0.name, image: $0.image) }, shownTray: taken.shown,
      followUp: true)
  }

  func testItGoesAsAFollowUpWithNoFilesAndItsQuestionStays() async throws {
    let model = await shown()
    host.answer(
      Methods.TurnsSend.self, SendTurnAccepted(chatId: "c1", userMessageId: "q1", assistantMessageId: "a1"))
    try await sendFollowUp(model, "And tomorrow?")
    let sent = host.params(Methods.TurnsSend.self)
    XCTAssertEqual(sent.map(\.followUp), [true])
    XCTAssertEqual(sent.map(\.shownTray), [nil], "it takes nothing: the tray keeps its files and context")
    XCTAssertEqual(model.rows.map(\.parts), [[.plain("And tomorrow?")]])
    XCTAssertEqual(model.rows.first?.files, [], "drawn with none of the tray's files")
  }

  func testARefusalIsDrawnAsNotSentInPlace() async {
    let model = await shown()
    host.answers[Methods.TurnsSend.name] = [
      .failure(RpcError(code: .unsupported, args: ["reason": "contextNotOffered"]))
    ]
    do {
      try await sendFollowUp(model, "And tomorrow?")
      XCTFail("refused")
    } catch {
      XCTAssertEqual(NotSent(error), .contextNotOffered)
    }
    XCTAssertEqual(model.rows.map(\.notSent), [.contextNotOffered])
  }
}
