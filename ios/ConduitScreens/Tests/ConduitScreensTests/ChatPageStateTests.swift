import ConduitProtocol
import ConduitStrings
import XCTest

@testable import ConduitScreens

final class ChatPageStateTests: XCTestCase {
  private let english = ConduitStrings(languageTag: "en", preferredLanguages: [])

  func testTheBarNamesTheChatANewChatOrAnUntitledOne() {
    XCTAssertEqual(
      ChatPageContent(ChatPageFacts(chatId: "chat-ebb", title: " Tide tables "), strings: english)
        .title,
      "Tide tables")
    XCTAssertEqual(ChatPageContent(ChatPageFacts(), strings: english).title, english.newChat)
    XCTAssertEqual(
      ChatPageContent(ChatPageFacts(chatId: "chat-ebb", title: "  "), strings: english).title,
      english.untitled)
  }

  func testTheModelShowsWhereFlutterShowsItsPill() {
    let shown = ChatPageContent(ChatPageFacts(model: "Gull 4"), strings: english)
    XCTAssertEqual(shown.model, "Gull 4")
    XCTAssertEqual(shown.modelAccessibilityLabel, "\(english.chooseModel): Gull 4")
    // A Hermes bot's chat, or a single-agent Hermes-only setup.
    let hidden = ChatPageContent(
      ChatPageFacts(model: "Kestrel", showsModel: false), strings: english)
    XCTAssertNil(hidden.model)
    XCTAssertNil(hidden.modelAccessibilityLabel)
  }

  func testTheStatusSaysWhatAppliesInOneOrder() {
    XCTAssertNil(ChatPageContent(ChatPageFacts(), strings: english).status)
    let all = ChatPageContent(
      ChatPageFacts(readOnly: true, temporary: true, hermes: true, answering: true),
      strings: english)
    XCTAssertEqual(
      all.status,
      [english.temporaryChat, english.readOnly, english.sidebarHermesTab,
        english.chatComparisonSlotResponding].joined(separator: " · "))
    XCTAssertEqual(
      ChatPageContent(ChatPageFacts(answering: true), strings: english).status,
      english.chatComparisonSlotResponding)
  }

  func testTheMenuAndItsRevisionPassThroughAndThePageKnowsItsShade() {
    let items = [
      ChatPageFacts.MoreItem(label: "Pin", symbol: "pin"),
      ChatPageFacts.MoreItem(label: "Delete", symbol: "trash", destructive: true, enabled: false),
    ]
    let content = ChatPageContent(
      ChatPageFacts(moreItems: items, moreRevision: 7, rightToLeft: true, pageColor: 0xFF10_1418),
      strings: english)
    XCTAssertEqual(content.moreItems, items)
    XCTAssertEqual(content.moreRevision, 7)
    XCTAssertTrue(content.rightToLeft)
    XCTAssertTrue(content.dark)
    XCTAssertFalse(ChatPageContent(ChatPageFacts(), strings: english).dark)
  }
}

final class ChatPagePanGateTests: XCTestCase {
  private func opens(
    _ x: Double, _ y: Double = 0, rightToLeft: Bool = false, inTextField: Bool = false,
    scrollers: [ChatPagePanGate.Scroller] = []
  ) -> Bool {
    ChatPagePanGate.opensDrawer(
      velocityX: x, velocityY: y, rightToLeft: rightToLeft, inTextField: inTextField,
      scrollers: scrollers)
  }

  func testASidewaysDragTowardOpenOpensTheDrawer() {
    XCTAssertTrue(opens(400))
    XCTAssertTrue(opens(-400, rightToLeft: true))
    // Away from open, or upright: the page keeps it.
    XCTAssertFalse(opens(-400))
    XCTAssertFalse(opens(400, rightToLeft: true))
    XCTAssertFalse(opens(200, 300))
    XCTAssertFalse(opens(0, 0))
  }

  func testAFieldKeepsItsDrags() {
    XCTAssertFalse(opens(400, inTextField: true))
  }

  /// A code block or a table that scrolls sideways (none in the placeholder
  /// page yet): it scrolls while it can, and the drawer opens from its end.
  func testAScrollerUnderTheFingerWinsWhileItCanStillScrollThatWay() {
    let midway = ChatPagePanGate.Scroller(fingerRight: 120, fingerLeft: 80)
    XCTAssertFalse(opens(400, scrollers: [midway]))
    let atItsStart = ChatPagePanGate.Scroller(fingerRight: 0, fingerLeft: 200)
    XCTAssertTrue(opens(400, scrollers: [atItsStart]))
    // Nested: any one that can still scroll keeps it.
    XCTAssertFalse(opens(400, scrollers: [atItsStart, midway]))
    // Right to left the drawer opens with the finger moving left.
    let atItsEnd = ChatPagePanGate.Scroller(fingerRight: 200, fingerLeft: 0.2)
    XCTAssertTrue(opens(-400, rightToLeft: true, scrollers: [atItsEnd]))
    XCTAssertFalse(opens(-400, rightToLeft: true, scrollers: [midway]))
  }

  func testTheJumpButtonShowsPastFortyEightAndHidesUnderTwelve() {
    XCTAssertFalse(JumpToLatest.shows(distanceFromEnd: 0, showing: false))
    XCTAssertFalse(JumpToLatest.shows(distanceFromEnd: 30, showing: false), "not yet")
    XCTAssertTrue(JumpToLatest.shows(distanceFromEnd: 49, showing: false))
    XCTAssertTrue(JumpToLatest.shows(distanceFromEnd: 30, showing: true), "stays between")
    XCTAssertTrue(JumpToLatest.shows(distanceFromEnd: 12, showing: true))
    XCTAssertFalse(JumpToLatest.shows(distanceFromEnd: 11, showing: true))
  }

  func testAFailureBeforeTheTranscriptShowsSaysSoAndOneAfterStaysSilent() {
    func overlay(_ status: TranscriptModel.Status, rows: Bool, landed: Bool) -> TranscriptOverlay {
      TranscriptOverlay.choose(status: status, hasRows: rows, landed: landed)
    }
    // Live rows came, then the first read failed: the list never showed.
    XCTAssertEqual(overlay(.failed(.internal), rows: true, landed: false), .failed)
    XCTAssertEqual(overlay(.failed(.internal), rows: false, landed: false), .failed)
    XCTAssertEqual(overlay(.failed(.internal), rows: true, landed: true), .none, "a refresh of what shows")
    XCTAssertEqual(overlay(.loading, rows: true, landed: false), .loading, "rows not shown yet")
    XCTAssertEqual(overlay(.loading, rows: true, landed: true), .none)
    XCTAssertEqual(overlay(.loading, rows: false, landed: false), .loading)
    XCTAssertEqual(overlay(.ready, rows: false, landed: false), .newChat)
    XCTAssertEqual(overlay(.ready, rows: true, landed: false), .none)
    XCTAssertEqual(overlay(.newChat, rows: false, landed: false), .newChat)
    XCTAssertEqual(overlay(.newChat, rows: true, landed: false), .none, "its first question, sent from here")
    // Its newest page holds nothing drawn, older pages remain: "Show
    // earlier" is the content.
    XCTAssertEqual(
      TranscriptOverlay.choose(status: .ready, hasRows: false, landed: false, olderRemain: true), .none)
  }

}

/// The native page's composer: the send table's rules, the draft it shares
/// with Flutter's composer, and Regenerate by the core's footer rule.
final class ChatComposerRulesTests: XCTestCase {

  func testTheButtonIsStopOnlyWhileAnAnswerRunsAndNothingIsTyped() {
    XCTAssertEqual(ComposerRules.button(text: "  ", answering: false), .send(enabled: false))
    XCTAssertEqual(ComposerRules.button(text: "Tides?", answering: false), .send(enabled: true))
    XCTAssertEqual(ComposerRules.button(text: " \n", answering: true), .stop)
    XCTAssertEqual(ComposerRules.button(text: "Tides?", answering: true), .send(enabled: true))
  }

  func testATapSendsTheTrimmedTextStopsOrStepsAsideWithItWhileAnAnswerRuns() {
    XCTAssertEqual(ComposerRules.tap(text: "  Tides?\n", answering: false), .send("Tides?"))
    XCTAssertEqual(ComposerRules.tap(text: " ", answering: false), .none)
    XCTAssertEqual(ComposerRules.tap(text: "", answering: true), .stop)
    XCTAssertEqual(
      ComposerRules.tap(text: "Next one", answering: true), .stepAside,
      "queue, send next or steer: the standard page's")
  }

  func testReturnSendsByTheSettingCommandReturnAlwaysShiftReturnNever() {
    XCTAssertTrue(ComposerRules.sends(.command, sendOnEnter: false))
    XCTAssertFalse(ComposerRules.sends(.plain, sendOnEnter: false))
    XCTAssertTrue(ComposerRules.sends(.plain, sendOnEnter: true))
    XCTAssertFalse(ComposerRules.sends(.shift, sendOnEnter: true))
  }

  func testARefusalSaysWhy() {
    func reason(_ code: ErrorCode, _ args: [String: String] = [:]) -> NotSent {
      NotSent(RpcError(code: code, args: args))
    }
    XCTAssertEqual(reason(.conflict, ["reason": "composerHolds"]), .composerHolds)
    XCTAssertEqual(reason(.conflict, ["reason": "closed"]), .chatClosed)
    XCTAssertEqual(reason(.conflict), .replyRunning)
    XCTAssertEqual(reason(.unsupported), .noModels)
    XCTAssertEqual(reason(.unauthenticated), .notReady)
    XCTAssertEqual(reason(.notFound), .notReady)
    XCTAssertEqual(reason(.serverError), .failed)
    XCTAssertEqual(NotSent(CancellationError()), .failed)
  }

  func testTheSharedDraftTakesWhatFlutterHoldsOnlyOnceFlutterHasEveryEditMadeHere() {
    var draft = SharedDraft()
    XCTAssertFalse(draft.show(chat: "chat-tide"))
    XCTAssertEqual(draft.told(draft: "Saved words", chatId: "chat-tide", revision: 0), "Saved words")
    XCTAssertEqual(draft.edit("Saved words a"), 1)
    XCTAssertEqual(draft.edit("Saved words ab"), 2)
    XCTAssertNil(
      draft.told(draft: "Saved words a", chatId: "chat-tide", revision: 1),
      "an echo of an older edit never overwrites newer typing")
    XCTAssertNil(draft.told(draft: "Saved words ab", chatId: "chat-tide", revision: 2), "the same text")
    XCTAssertEqual(
      draft.told(draft: "From a share", chatId: "chat-tide", revision: 2), "From a share",
      "changed in Flutter after every edit here")
    XCTAssertNil(draft.told(draft: "Reef draft", chatId: "chat-reef", revision: 2), "another chat's")
    XCTAssertTrue(draft.show(chat: "chat-reef"), "another chat clears what showed")
    XCTAssertEqual(draft.text, "")
    XCTAssertEqual(draft.told(draft: "Reef draft", chatId: "chat-reef", revision: 2), "Reef draft")
  }

  func testRegenerateFollowsTheCoresFooterRule() throws {
    let url = TranscriptGroupingTests.fixture.deletingLastPathComponent()
      .appendingPathComponent("footer_actions.json")
    let file = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    let base = file["base"] as! [String: Any]
    let cases = file["cases"] as! [[String: Any]]
    XCTAssertEqual(cases.count, 28)
    for testCase in cases {
      let name = testCase["name"] as! String
      let facts = base.merging(testCase["facts"] as! [String: Any]) { $1 }
      func fact(_ key: String) -> Bool { facts[key] as! Bool }
      let expected = (testCase["expected"] as! [[String: Any]]).first {
        ["regenerate", "retry"].contains($0["id"] as! String)
      }
      let offer = RegenerateOffer.choose(
        readOnly: fact("readOnly"), voiceReply: fact("voiceReply"),
        allowsRegenerate: fact("allowsRegenerate"), regenerateAvailable: fact("regenerateAvailable"),
        chatStreaming: fact("chatStreaming"), rowStreaming: fact("rowStreaming"),
        responseCompleted: fact("responseCompleted"),
        isError: fact("hasError") || fact("textLooksLikeError"))
      if let expected {
        XCTAssertEqual(
          offer,
          .offered(enabled: expected["enabled"] as! Bool, retry: expected["id"] as! String == "retry"),
          name)
      } else {
        XCTAssertEqual(offer, .hidden, name)
      }
    }
  }

  func testACodingAgentsAnswerIsNotRegenerated() {
    XCTAssertTrue(RegenerateOffer.isTerminalAgentModelId("agent:box-1:codex:gpt-5"))
    XCTAssertTrue(RegenerateOffer.isTerminalAgentModelId("agent:my%20box:claude:sonnet"))
    XCTAssertFalse(RegenerateOffer.isTerminalAgentModelId("agent::codex:gpt"))
    XCTAssertFalse(RegenerateOffer.isTerminalAgentModelId("agent:box::gpt"))
    XCTAssertFalse(RegenerateOffer.isTerminalAgentModelId("agent:box:codex:"))
    XCTAssertFalse(RegenerateOffer.isTerminalAgentModelId("agent:box%zz:codex:gpt"))
    XCTAssertFalse(RegenerateOffer.isTerminalAgentModelId("tide-model"))
    XCTAssertFalse(RegenerateOffer.allows(chatRegenerates: false, answerModel: "tide-model"))
    XCTAssertTrue(RegenerateOffer.allows(chatRegenerates: true, answerModel: nil))
  }
}
