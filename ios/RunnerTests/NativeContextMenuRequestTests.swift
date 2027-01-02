import XCTest
@testable import Runner

final class NativeContextMenuRequestTests: XCTestCase {
  private var told: [String] = []

  private func request() -> NativeContextMenuRequest {
    told = []
    let request = NativeContextMenuRequest(7) { [self] result in
      told.append("answer \((try? result.get()) ?? "none")")
    }
    request.whenItCloses(gone: false) { [self] in told.append("closing") }
    request.whenItCloses(gone: true) { [self] in told.append("gone") }
    return request
  }

  func testAChoiceIsToldBeforeTheMenuIsGone() {
    let request = request()
    request.startClosing()
    request.choose("2")
    XCTAssertEqual(told, ["closing", "answer 2"])
    request.end()
    XCTAssertEqual(told, ["closing", "answer 2", "gone"])
  }

  func testAChoiceMadeBeforeTheMenuClosesIsToldOnce() {
    let request = request()
    request.choose("2")
    request.startClosing()
    request.choose("3")
    request.end()
    XCTAssertEqual(told, ["answer 2", "closing", "gone"])
  }

  func testWithoutAChoiceTheAnswerWaitsUntilTheMenuIsGone() {
    let request = request()
    XCTAssertFalse(request.isLeaving)
    request.startClosing()
    XCTAssertTrue(request.isLeaving)
    XCTAssertEqual(told, ["closing"])
    request.end()
    request.end()
    XCTAssertEqual(told, ["closing", "answer none", "gone"])
  }

  func testWhoAsksLateIsToldAtOnce() {
    let request = request()
    request.end()
    told = []
    request.whenItCloses(gone: false) { [self] in told.append("closing") }
    request.whenItCloses(gone: true) { [self] in told.append("gone") }
    XCTAssertEqual(told, ["closing", "gone"])
  }
}
