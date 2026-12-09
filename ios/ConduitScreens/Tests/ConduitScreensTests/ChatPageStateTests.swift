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
    // Its newest page holds nothing drawn, older pages remain: "Show
    // earlier" is the content.
    XCTAssertEqual(
      TranscriptOverlay.choose(status: .ready, hasRows: false, landed: false, olderRemain: true), .none)
  }
}
