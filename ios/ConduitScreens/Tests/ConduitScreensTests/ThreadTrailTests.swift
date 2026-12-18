import XCTest

@testable import ConduitScreens

/// The way back from a sub-agent's chat a report's Thread opened, a step for
/// each Thread. Every chat is invented.
final class ThreadTrailTests: XCTestCase {
  func testBackShowsOnTheChatThreadOpenedOnly() {
    var trail = ThreadTrail()
    trail.opened("chat-sub-1", from: "chat-lead", topRow: "s1")
    // While the opened chat is on its way: no Back yet, the trail kept.
    trail.shows("chat-lead")
    XCTAssertFalse(trail.backShows(on: "chat-lead"))
    trail.shows("chat-sub-1")
    XCTAssertTrue(trail.backShows(on: "chat-sub-1"))
  }

  func testBackKeepsItsWayUntilTheChatItGoesToShows() {
    var trail = ThreadTrail()
    trail.opened("chat-sub-1", from: "chat-lead", topRow: "s1")
    trail.shows("chat-sub-1")
    XCTAssertEqual(trail.back(), ThreadTrail.Step(from: "chat-lead", to: "chat-sub-1", topRow: "s1"))
    // The open was cancelled or failed: still on the sub-agent's chat, Back
    // still there.
    trail.shows("chat-sub-1")
    XCTAssertTrue(trail.backShows(on: "chat-sub-1"))
    // Back again, and this time the chat it came from shows: the step is done.
    _ = trail.back()
    trail.shows("chat-lead")
    XCTAssertFalse(trail.backShows(on: "chat-lead"))
    XCTAssertNil(trail.back())
  }

  func testEachThreadIsAStepBackToTheRoot() {
    var trail = ThreadTrail()
    trail.opened("chat-sub-1", from: "chat-lead", topRow: "s1")
    trail.shows("chat-sub-1")
    // A report inside the sub-agent's chat opens its own sub-agent's.
    trail.opened("chat-sub-2", from: "chat-sub-1", topRow: "r1")
    trail.shows("chat-sub-2")
    XCTAssertEqual(trail.back()?.from, "chat-sub-1")
    trail.shows("chat-sub-1")
    XCTAssertTrue(trail.backShows(on: "chat-sub-1"), "one more step to the root")
    XCTAssertEqual(trail.back(), ThreadTrail.Step(from: "chat-lead", to: "chat-sub-1", topRow: "s1"))
    trail.shows("chat-lead")
    XCTAssertNil(trail.back())
  }

  func testAnyOtherChatEndsTheTrail() {
    var trail = ThreadTrail()
    trail.opened("chat-sub-1", from: "chat-lead", topRow: "s1")
    trail.shows("chat-sub-1")
    // Another chat from the sidebar, or a new chat: no way back.
    trail.shows("chat-other")
    XCTAssertNil(trail.back())
    trail.opened("chat-sub-1", from: "chat-lead", topRow: nil)
    trail.shows(nil)
    XCTAssertNil(trail.back())
  }

  func testBackReturnsWithTheRowsThatWereOpen() {
    var trail = ThreadTrail()
    trail.opened("chat-sub-1", from: "chat-lead", topRow: "s1", open: ["s1/p0"])
    trail.shows("chat-sub-1")
    XCTAssertEqual(trail.back()?.open, ["s1/p0"], "the report Thread was tapped in, still open")
  }

  func testANestedThreadOnItsWayLeavesBackAsItWas() {
    var trail = ThreadTrail()
    trail.opened("chat-sub-1", from: "chat-lead", topRow: "s1")
    trail.shows("chat-sub-1")
    // Thread inside the sub-agent's chat, its chat slow or failing to open.
    trail.opened("chat-sub-2", from: "chat-sub-1", topRow: "r1")
    trail.shows("chat-sub-1")
    XCTAssertTrue(trail.backShows(on: "chat-sub-1"), "Back still there while it opens")
    XCTAssertEqual(trail.back()?.from, "chat-lead", "Back still goes to the root")
  }

  func testANestedThreadCountsOnceItsChatShows() {
    var trail = ThreadTrail()
    trail.opened("chat-sub-1", from: "chat-lead", topRow: "s1")
    trail.shows("chat-sub-1")
    trail.opened("chat-sub-2", from: "chat-sub-1", topRow: "r1")
    trail.shows("chat-sub-2")
    XCTAssertTrue(trail.backShows(on: "chat-sub-2"))
    XCTAssertEqual(trail.back()?.from, "chat-sub-1")
  }

  func testThreadTappedTwiceBeforeItsChatOpensKeepsTheWayToTheRoot() {
    var trail = ThreadTrail()
    trail.opened("chat-sub-1", from: "chat-lead", topRow: "s1")
    trail.shows("chat-sub-1")
    // Thread to the next sub-agent's chat, tapped twice before it opens.
    trail.opened("chat-sub-2", from: "chat-sub-1", topRow: "r1")
    trail.opened("chat-sub-2", from: "chat-sub-1", topRow: "r1")
    trail.shows("chat-sub-2")
    XCTAssertEqual(trail.back()?.from, "chat-sub-1")
    trail.shows("chat-sub-1")
    XCTAssertEqual(trail.back()?.from, "chat-lead", "the way to the root, kept")
    trail.shows("chat-lead")
    XCTAssertNil(trail.back())
  }

  func testASecondThreadTappedBeforeTheFirstShowsKeepsTheWayToTheRoot() {
    var trail = ThreadTrail()
    trail.opened("chat-sub-1", from: "chat-lead", topRow: "s1")
    trail.shows("chat-sub-1")
    // Two reports' Threads tapped while the first's chat is on its way.
    trail.opened("chat-sub-2", from: "chat-sub-1", topRow: "r1")
    trail.opened("chat-sub-3", from: "chat-sub-1", topRow: "r2")
    trail.shows("chat-sub-2")
    XCTAssertTrue(trail.backShows(on: "chat-sub-2"))
    // The second lands after it: it takes the first's place, from the same chat.
    trail.shows("chat-sub-3")
    XCTAssertEqual(trail.back()?.from, "chat-sub-1")
    trail.shows("chat-sub-1")
    XCTAssertEqual(trail.back()?.from, "chat-lead", "the way to the root, kept")
  }

  func testABackGivenUpOnSaysSoOnlyThen() {
    var trail = ThreadTrail()
    trail.opened("chat-sub-1", from: "chat-lead", topRow: "s1")
    trail.shows("chat-sub-1")
    _ = trail.back()
    XCTAssertFalse(trail.shows("chat-sub-1"), "still on its way")
    XCTAssertTrue(trail.shows("chat-other"), "another chat: the return is given up")
    trail.opened("chat-sub-1", from: "chat-lead", topRow: "s1")
    trail.shows("chat-sub-1")
    _ = trail.back()
    XCTAssertFalse(trail.shows("chat-lead"), "it arrived")
  }
}
