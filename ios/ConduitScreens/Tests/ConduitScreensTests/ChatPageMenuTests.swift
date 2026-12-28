import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// Runs the core's shared cases for the chat page's More menu and share sheet
/// (`packages/conduit_core/test/fixtures/chat_page/`), the files the core's
/// own test reads.
final class ChatPageMenuFixtureTests: XCTestCase {
  static func cases(_ name: String) throws -> [[String: Any]] {
    let file = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()  // ConduitScreensTests
      .deletingLastPathComponent()  // Tests
      .deletingLastPathComponent()  // ConduitScreens
      .deletingLastPathComponent()  // ios
      .deletingLastPathComponent()  // the repository
      .appendingPathComponent("packages/conduit_core/test/fixtures/chat_page/\(name).json")
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: file))
    return try XCTUnwrap((json as? [String: Any])?["cases"] as? [[String: Any]])
  }

  func testTheMenusSharedCases() throws {
    let cases = try Self.cases("more_items")
    XCTAssertGreaterThan(cases.count, 5, "only \(cases.count) cases")
    for testCase in cases {
      let inputs = testCase["inputs"] as? [String: Any] ?? [:]
      func flag(_ key: String) -> Bool { inputs[key] as? Bool ?? false }
      let items = chatPageMoreItems(
        chat: flag("chat"), temporary: flag("temporary"), hermes: flag("hermes"),
        readOnly: flag("readOnly"), pinned: flag("pinned"), archived: flag("archived"),
        share: flag("share"), generateTitle: flag("generateTitle"), duplicate: flag("duplicate"),
        move: flag("move"), export: flag("export"),
        chatSettings: ChatSettingsEntry(rawValue: inputs["chatSettings"] as? String ?? "none"),
        hermesContext: flag("hermesContext"), unread: inputs["unread"] as? Bool,
        delete: inputs["delete"] as? Bool ?? true)
      XCTAssertEqual(
        items.map(\.rawValue), testCase["expected"] as? [String], testCase["name"] as? String ?? "?")
    }
  }

  func testTheShareSheetsSharedCases() throws {
    let cases = try Self.cases("share_sheet_rows")
    XCTAssertGreaterThan(cases.count, 3, "only \(cases.count) cases")
    for testCase in cases {
      let inputs = testCase["inputs"] as? [String: Any] ?? [:]
      func flag(_ key: String) -> Bool { inputs[key] as? Bool ?? false }
      let rows = chatShareSheetRows(
        unavailable: flag("unavailable"), linked: flag("linked"), canPublish: flag("canPublish"),
        audienceOffered: flag("audienceOffered"))
      XCTAssertEqual(
        rows.map(\.rawValue), testCase["expected"] as? [String], testCase["name"] as? String ?? "?")
    }
  }

  /// The lock alone: the bar's actions themselves are the app's, told over
  /// Pigeon. `held` changes what the bar shows, never the lock.
  func testTheBarsSharedTemporaryLockCases() throws {
    let cases = try Self.cases("bar_actions")
    XCTAssertGreaterThan(cases.count, 5, "only \(cases.count) cases")
    for testCase in cases {
      let inputs = testCase["inputs"] as? [String: Any] ?? [:]
      func flag(_ key: String) -> Bool { inputs[key] as? Bool ?? false }
      let locked = chatTemporarySwitchLocked(
        chatId: inputs["chat"] as? String, hasMessages: flag("hasMessages"), temporary: flag("temporary"))
      XCTAssertEqual(
        locked, (testCase["expected"] as? [String: Any])?["temporaryLocked"] as? Bool,
        testCase["name"] as? String ?? "?")
    }
  }
}

final class ChatPageMenuTests: XCTestCase {
  private func detail(
    _ id: String = "c1", menu: ChatMenuAbilities = ChatMenuAbilities(),
    abilities: ChatAbilities = ChatAbilities(), temporary: Bool = false, hermes: Bool = false,
    pinned: Bool = false
  ) -> ChatDetail {
    ChatDetail(
      summary: ChatSummary(id: id, title: "Kite knots", updatedAtMs: 0, pinned: pinned, menu: menu),
      abilities: abilities, temporary: temporary,
      hermes: hermes ? HermesChatDto(sessionId: "s1") : nil)
  }

  func testTheMenuFollowsWhatTheCoreSaidOfTheChat() {
    let open = ChatMenuFacts(
      detail(
        menu: ChatMenuAbilities(share: true, move: true, generateTitle: true),
        abilities: ChatAbilities(export: true), pinned: true))
    XCTAssertEqual(
      chatPageMoreItems(open, chatSettings: .editor),
      [.unpin, .archive, .share, .rename, .generateTitle, .move, .chatSettings, .export, .delete])
    // A Hermes chat whose session no list holds (hidden, or the list could
    // not be read): its context and its export, nothing of its own.
    let hermes = ChatMenuFacts(
      detail(abilities: ChatAbilities(export: true, exportJsonOnly: true, hermesContext: true), hermes: true))
    XCTAssertEqual(chatPageMoreItems(hermes, chatSettings: .none), [.hermesContext, .export])
    // A new chat, or one not read yet.
    XCTAssertEqual(chatPageMoreItems(nil, chatSettings: .applied), [.chatSettingsApplied])
  }

  /// A Hermes chat's own items are its session's, as Hermes lists it, not
  /// the chat summary's: the summary's pin is not the session's.
  func testAHermesChatsOwnItemsFollowItsSessionAsListed() {
    var facts = ChatMenuFacts(
      detail(abilities: ChatAbilities(export: true, hermesContext: true), hermes: true, pinned: true))
    XCTAssertEqual(facts.hermesSessionId, "s1")
    facts.session = HermesSessionDto(id: "s1", chatId: "local:hermes_s1", unread: true)
    XCTAssertEqual(
      chatPageMoreItems(facts, chatSettings: .none),
      [.pin, .archive, .markRead, .rename, .hermesContext, .export, .delete])
    facts.session = HermesSessionDto(id: "s1", chatId: "local:hermes_s1", pinned: true, unread: false)
    XCTAssertEqual(
      chatPageMoreItems(facts, chatSettings: .none),
      [.unpin, .archive, .markUnread, .rename, .hermesContext, .export, .delete])
    // Archived: no pin; a server that keeps no read state: no read mark.
    facts.session = HermesSessionDto(id: "s1", chatId: "local:hermes_s1", archived: true)
    XCTAssertEqual(
      chatPageMoreItems(facts, chatSettings: .none),
      [.unarchive, .rename, .hermesContext, .export, .delete])
  }

  func testAnExportIsWrittenUnderTheLastPartOfItsNameOnly() {
    XCTAssertEqual(ExportFileName.safe("Kite knots 2026-12-11.md"), "Kite knots 2026-12-11.md")
    XCTAssertEqual(ExportFileName.safe("../../Library/Kite.json"), "Kite.json")
    XCTAssertEqual(ExportFileName.safe("notes/Kite.json"), "Kite.json")
    XCTAssertNil(ExportFileName.safe(".."))
    XCTAssertNil(ExportFileName.safe("   "))
    XCTAssertEqual(ExportFileName.safe("Kite/"), "Kite")
    XCTAssertNil(ExportFileName.safe(".hidden"))
  }

  func testTheBarFoldsItsExtrasWhenTheTitleRunsOutOfRoom() {
    // Sidebar, More, New Chat and two extras on a wide phone: room to spare.
    XCTAssertFalse(ChatBarLayout.collapses(barWidth: 393, buttons: 5, accessibilityText: false))
    // The same on the narrowest phone: the title would get under two controls.
    XCTAssertTrue(ChatBarLayout.collapses(barWidth: 320, buttons: 5, accessibilityText: false))
    // At an accessibility text size the title needs the room.
    XCTAssertTrue(ChatBarLayout.collapses(barWidth: 430, buttons: 4, accessibilityText: true))
  }

  func testADuplicateRefusedWhileTheChatAnswersSaysSo() {
    let running = RpcError(code: .conflict, args: ["reason": "responseRunning"], debugMessage: "")
    XCTAssertEqual(ChatActionFailure.duplicate(running), .duplicateWhileAnswering)
    let waiting = RpcError(code: .conflict, args: ["reason": "responseWaiting"], debugMessage: "")
    XCTAssertEqual(ChatActionFailure.duplicate(waiting), .duplicateWhileWaiting)
    XCTAssertEqual(
      ChatActionFailure.duplicate(RpcError(code: .serverError, debugMessage: "")), .duplicate)
  }

  func testAChangeTheServerWasNotReachedForSaysThat() {
    let away = RpcError(code: .connectionFailed, debugMessage: "")
    XCTAssertEqual(ChatActionFailure.failed(.pin, away), .unreachable)
    XCTAssertEqual(ChatActionFailure.duplicate(away), .unreachable)
    XCTAssertEqual(ChatActionFailure.failed(.pin, RpcError(code: .serverError, debugMessage: "")), .pin)
  }
}

@MainActor
final class ChatPageActionsTests: XCTestCase {
  func testAPickActsOnlyOnTheChatItWasBuiltFor() async {
    let host = FakeHost()
    var shown: (chatId: String?, conversation: Int) = ("c1", 1)
    let actions = ChatPageActions(client: host) { shown }
    host.answer(Methods.ChatsSetPinned.self, ChatList())
    actions.bind("c1")
    await actions.setPinned("c1", true)
    XCTAssertEqual(host.params(Methods.ChatsSetPinned.self), [SetChatFlag(id: "c1", value: true)])

    // Another chat opened while the menu was up: nothing is sent.
    shown = ("c2", 2)
    await actions.setPinned("c1", false)
    await actions.delete("c1")
    XCTAssertEqual(host.count(Methods.ChatsSetPinned.self), 1)
    XCTAssertEqual(host.count(Methods.ChatsDelete.self), 0)
  }

  func testADuplicateOpensOnlyWhileItsChatStillShows() async {
    let host = FakeHost()
    var shown: (chatId: String?, conversation: Int) = ("c1", 1)
    let actions = ChatPageActions(client: host) { shown }
    var opened: [String] = []
    actions.onOpenChat = { opened.append($0) }
    host.answer(Methods.ChatsClone.self, ChatForked(chatId: "c9"), ChatForked(chatId: "c10"))
    actions.bind("c1")
    await actions.duplicate("c1")
    XCTAssertEqual(opened, ["c9"])

    host.hold(Methods.ChatsClone.self)
    let copying = Task { await actions.duplicate("c1") }
    _ = await host.untilHeld(Methods.ChatsClone.self)
    shown = ("c1", 2)
    host.release(Methods.ChatsClone.self)
    await copying.value
    XCTAssertEqual(opened, ["c9"])
  }

  func testAFailureIsSaidUnlessTheAccountItWasForHasGone() async {
    let host = FakeHost()
    let actions = ChatPageActions(client: host) { ("c1", 1) }
    var said: [ChatActionFailure] = []
    actions.onFailure = { said.append($0) }
    actions.bind("c1")
    host.fail(Methods.ChatsRename.self, .serverError)
    await actions.rename("c1", to: "Tide tables")
    host.fail(Methods.ChatsRename.self, .sessionExpired)
    await actions.rename("c1", to: "Tide tables")
    XCTAssertEqual(said, [.rename])
  }
}

@MainActor
final class ChatTemporarySwitchTests: XCTestCase {
  func testATapSetsTheAppsSwitchAndALockedOneSendsNothing() async throws {
    let host = FakeHost()
    let toggle = ChatTemporarySwitch(client: host)
    host.answer(Methods.ComposerSetTemporary.self, OkResult(ok: true), OkResult(ok: true))
    let on = try await toggle.set(true, locked: false) { true }
    let off = try await toggle.set(false, locked: false) { true }
    XCTAssertTrue(on)
    XCTAssertTrue(off)
    XCTAssertEqual(host.params(Methods.ComposerSetTemporary.self), [ComposerTemporary(on: true), ComposerTemporary(on: false)])

    let locked = try await toggle.set(true, locked: true) { true }
    XCTAssertFalse(locked, "the first message's chat is still being made")
    XCTAssertEqual(host.count(Methods.ComposerSetTemporary.self), 2)
  }

  func testASecondTapWhileOneIsOutSendsNothingAndAReplyForAChatLeftSaysNothing() async throws {
    let host = FakeHost()
    let toggle = ChatTemporarySwitch(client: host)
    host.answer(Methods.ComposerSetTemporary.self, OkResult(ok: true))
    host.hold(Methods.ComposerSetTemporary.self)
    var shown = 1
    let first = Task { try await toggle.set(true, locked: false) { shown == 1 } }
    let held = await host.untilHeld(Methods.ComposerSetTemporary.self)
    XCTAssertTrue(held)
    // A second call, were one sent, would be answered at once and counted.
    host.unhold(Methods.ComposerSetTemporary.self)
    let second = try await toggle.set(true, locked: false) { true }
    XCTAssertFalse(second)
    XCTAssertEqual(host.count(Methods.ComposerSetTemporary.self), 1)
    // Another chat shows by the time it is answered.
    shown = 2
    host.release(Methods.ComposerSetTemporary.self)
    let said = try await first.value
    XCTAssertFalse(said)
    XCTAssertFalse(toggle.setting)
  }

  func testARefusalChangesNothingAndTheNextTapSends() async throws {
    let host = FakeHost()
    let toggle = ChatTemporarySwitch(client: host)
    host.answers[Methods.ComposerSetTemporary.name] = [
      .failure(RpcError(code: .conflict, args: ["reason": "temporaryLocked"])), .success(OkResult(ok: true)),
    ]
    do {
      _ = try await toggle.set(true, locked: false) { true }
      XCTFail("refused")
    } catch {
      XCTAssertEqual((error as? RpcError)?.args["reason"], "temporaryLocked")
    }
    let again = try await toggle.set(true, locked: false) { true }
    XCTAssertTrue(again)
  }
}
