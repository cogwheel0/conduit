import XCTest

@testable import ConduitScreens

/// The way back from a sub-agent's chat a report's Thread opened. Every chat
/// is invented.
final class ThreadTrailTests: XCTestCase {
  let trail = ThreadTrail(from: "chat-lead", to: "chat-sub-1", topRow: "s1")

  func testBackShowsOnTheChatThreadOpenedOnly() {
    XCTAssertTrue(trail.backShows(on: "chat-sub-1"))
    XCTAssertFalse(trail.backShows(on: "chat-lead"))
    XCTAssertFalse(trail.backShows(on: nil))
  }

  func testItIsKeptUntilThePageShowsAnyOtherChat() {
    // While the opened chat is on its way, and once it shows.
    XCTAssertEqual(ThreadTrail.kept(trail, showing: "chat-lead"), trail)
    XCTAssertEqual(ThreadTrail.kept(trail, showing: "chat-sub-1"), trail)
    // Another chat from the sidebar, or a new chat: no way back.
    XCTAssertNil(ThreadTrail.kept(trail, showing: "chat-other"))
    XCTAssertNil(ThreadTrail.kept(trail, showing: nil))
    XCTAssertNil(ThreadTrail.kept(nil, showing: "chat-sub-1"))
  }
}
