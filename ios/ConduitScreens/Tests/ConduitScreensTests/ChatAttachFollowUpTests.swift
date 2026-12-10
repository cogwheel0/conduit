import ConduitProtocol
import XCTest

@testable import ConduitScreens

final class PageNoticesTests: XCTestCase {
  func testANoticeThatArrivesWhileAPickerGoesWaitsAndIsSaidOnce() {
    var notices = PageNotices()
    notices.composer("Voice input is not available", action: nil, revision: 1)
    // A picker is still going away: nothing can be presented yet.
    XCTAssertNil(notices.next(canPresent: false))
    // The same facts come again meanwhile.
    notices.composer("Voice input is not available", action: nil, revision: 1)
    XCTAssertEqual(
      notices.next(canPresent: true), PageNotices.Notice(text: "Voice input is not available", revision: 1))
    XCTAssertNil(notices.next(canPresent: true))
  }

  func testTheComposersRetryAndThePagesOwnNoticesWaitInTurn() {
    var notices = PageNotices()
    notices.page("2 files you picked couldn't be attached.")
    notices.composer("The draft could not be read", action: "Retry", revision: 4)
    XCTAssertEqual(notices.next(canPresent: true)?.text, "2 files you picked couldn't be attached.")
    XCTAssertEqual(
      notices.next(canPresent: true),
      PageNotices.Notice(text: "The draft could not be read", action: "Retry", revision: 4))
    // Gone with the page (no words): nothing to say, nothing waits.
    notices.composer(nil, action: nil, revision: 5)
    XCTAssertTrue(notices.isEmpty)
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
