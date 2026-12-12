import UniformTypeIdentifiers
import XCTest

@testable import ConduitScreens

final class ChatComposerPasteTests: XCTestCase {
  private var folder: URL!

  override func setUpWithError() throws {
    folder = FileManager.default.temporaryDirectory.appendingPathComponent(
      "paste-tests-\(UUID().uuidString)", isDirectory: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: folder)
  }

  private func image(_ type: UTType, bytes: Int = 64) -> NSItemProvider {
    NSItemProvider(item: Data(repeating: 7, count: bytes) as NSData, typeIdentifier: type.identifier)
  }

  private func staged(_ providers: [NSItemProvider]) -> [(URL, String)] {
    let done = expectation(description: "staged")
    var result: [(URL, String)] = []
    PastedImages.stage(
      PastedImages.taken(providers), into: folder, at: Date(timeIntervalSince1970: 1_800_000_000)
    ) {
      result = $0
      done.fulfill()
    }
    wait(for: [done], timeout: 5)
    return result
  }

  /// Flutter's field takes the same pastes: its image types, at most four;
  /// text alone is the field's own.
  func testThePasteTakesImagesOnlyAndAtMostFour() {
    let text = NSItemProvider(item: "Tide tables" as NSString, typeIdentifier: UTType.plainText.identifier)
    XCTAssertTrue(PastedImages.taken([text]).isEmpty)
    let taken = PastedImages.taken([text, image(.png), image(.heic), image(.jpeg), image(.gif), image(.png)])
    XCTAssertEqual(taken.map(\.1), [.png, .heic, .jpeg, .gif])
  }

  func testEachImageIsCopiedInOrderUnderTheNameItIsShownBy() {
    let copies = staged([image(.png), image(.jpeg)])
    XCTAssertEqual(copies.count, 2)
    XCTAssertTrue(copies[0].1.hasSuffix(".png"), copies[0].1)
    XCTAssertTrue(copies[1].1.hasSuffix(".jpeg"), copies[1].1)
    XCTAssertNotEqual(copies[0].1, copies[1].1)
    for (copy, name) in copies {
      XCTAssertEqual(copy.deletingLastPathComponent().standardizedFileURL, folder.standardizedFileURL)
      XCTAssertTrue(copy.lastPathComponent.hasSuffix(name))
      XCTAssertEqual(try Data(contentsOf: copy).count, 64)
    }
  }

  func testAnImageOverTwentyMegabytesIsLeftOut() {
    let copies = staged([image(.png, bytes: PastedImages.maxBytes + 1), image(.png)])
    XCTAssertEqual(copies.count, 1)
  }

  /// Another chat shows, or the page went, while the images were copied:
  /// nothing is handed on, and the copies go.
  func testAPasteForAChatNoLongerShownIsDroppedWithItsCopies() {
    let owner = PastedImages.Owner(chatId: "chat-ebb", conversation: 3, generation: 7)
    let copies = staged([image(.png)])
    XCTAssertTrue(PastedImages.keeps(copies, pastedFor: owner, shown: owner, folder: folder))
    XCTAssertTrue(FileManager.default.fileExists(atPath: copies[0].0.path))

    XCTAssertFalse(
      PastedImages.keeps(
        copies, pastedFor: owner, shown: PastedImages.Owner(chatId: "chat-ebb", conversation: 4, generation: 7),
        folder: folder))
    XCTAssertFalse(FileManager.default.fileExists(atPath: copies[0].0.path))

    let more = staged([image(.png)])
    XCTAssertFalse(PastedImages.keeps(more, pastedFor: owner, shown: nil, folder: folder), "the page has gone")
    XCTAssertFalse(FileManager.default.fileExists(atPath: more[0].0.path))
  }

  /// New Chat from a new chat keeps the chat (none) and the transcript's
  /// conversation: the app's attach generation tells the drafts apart.
  func testAPasteForADraftLeftByNewChatIsDroppedWithItsCopies() {
    let owner = PastedImages.Owner(chatId: nil, conversation: 0, generation: 2)
    let copies = staged([image(.png)])
    XCTAssertFalse(
      PastedImages.keeps(
        copies, pastedFor: owner, shown: PastedImages.Owner(chatId: nil, conversation: 0, generation: 3),
        folder: folder))
    XCTAssertFalse(FileManager.default.fileExists(atPath: copies[0].0.path))
  }

  /// A question edit began while the images were copied, whether it is
  /// still open or was cancelled already: the edit takes no attachments,
  /// and one added under it could not be seen or removed.
  func testAPasteOverWhichAQuestionEditBeganIsDroppedWithItsCopies() {
    var edits = ComposerEditing()
    let owner = PastedImages.Owner(chatId: "chat-ebb", conversation: 3, generation: 7, edits: edits.begun)
    var shown = owner
    XCTAssertTrue(PastedImages.keeps(staged([image(.png)]), pastedFor: owner, shown: shown, folder: folder))

    let open = staged([image(.png)])
    edits.begin("q1", original: "Tides?", conversation: 3)
    shown.edits = edits.begun
    XCTAssertFalse(PastedImages.keeps(open, pastedFor: owner, shown: shown, folder: folder), "an edit is open")
    XCTAssertFalse(FileManager.default.fileExists(atPath: open[0].0.path))

    let cancelled = staged([image(.png)])
    edits.end()
    shown.edits = edits.begun
    XCTAssertFalse(
      PastedImages.keeps(cancelled, pastedFor: owner, shown: shown, folder: folder), "begun, then cancelled")
    XCTAssertFalse(FileManager.default.fileExists(atPath: cancelled[0].0.path))
  }
}
