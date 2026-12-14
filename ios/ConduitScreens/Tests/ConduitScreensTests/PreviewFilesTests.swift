import XCTest

@testable import ConduitScreens

/// A preview's file is the person's own: it goes when its preview ends,
/// however it ends, and only its own.
@MainActor
final class PreviewFilesTests: XCTestCase {
  private var root: URL!

  override func setUp() async throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("preview-files-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  override func tearDown() async throws {
    try? FileManager.default.removeItem(at: root)
  }

  private func exists(_ file: PreviewFiles.File) -> Bool {
    FileManager.default.fileExists(atPath: file.folder.path)
  }

  /// Written in a folder of its own; its preview ending removes it, and
  /// saying so again (the callback after the page's own dismissal) changes
  /// nothing.
  func testAFileGoesWhenItsPreviewEnds() throws {
    let files = PreviewFiles(root: root)
    let tides = try files.write(Data("tides".utf8), name: "tide-table.pdf")
    XCTAssertEqual(try Data(contentsOf: tides.url), Data("tides".utf8))
    XCTAssertEqual(files.current, tides)
    files.ended(tides)
    XCTAssertFalse(exists(tides))
    XCTAssertNil(files.current)
    files.ended(tides)
    XCTAssertNil(files.current)
  }

  /// A late ending of an earlier preview (its dismissal completing after a
  /// newer one showed) leaves the newer file alone.
  func testALateEndingLeavesANewerPreviewsFile() throws {
    let files = PreviewFiles(root: root)
    let tides = try files.write(Data("tides".utf8), name: "tide-table.pdf")
    files.ended(tides)
    let ferry = try files.write(Data("ferry".utf8), name: "ferry-times.pdf")
    files.ended(tides)
    XCTAssertTrue(exists(ferry))
    XCTAssertEqual(files.current, ferry)
  }

  /// An ending that never came (Quick Look skipped its callback): the
  /// file goes when the next is written, or when the page lets go.
  func testAFileWhoseEndingNeverCameGoesWithTheNextOrThePage() throws {
    var files: PreviewFiles? = PreviewFiles(root: root)
    let tides = try XCTUnwrap(files).write(Data("tides".utf8), name: "tide-table.pdf")
    let ferry = try XCTUnwrap(files).write(Data("ferry".utf8), name: "ferry-times.pdf")
    XCTAssertFalse(exists(tides))
    XCTAssertTrue(exists(ferry))
    files = nil
    XCTAssertFalse(exists(ferry))
  }

  /// A preview UIKit would not show (a sheet still closing under it): its
  /// file goes at once. One it showed keeps its file until it ends.
  func testAFileWhosePreviewNeverAppearedGoesAtOnce() throws {
    let files = PreviewFiles(root: root)
    let tides = try files.write(Data("tides".utf8), name: "tide-table.pdf")
    files.presented(tides, accepted: false)
    XCTAssertFalse(exists(tides))
    XCTAssertNil(files.current)
    let ferry = try files.write(Data("ferry".utf8), name: "ferry-times.pdf")
    files.presented(ferry, accepted: true)
    XCTAssertTrue(exists(ferry))
    XCTAssertEqual(files.current, ferry)
  }

  /// A file asked for before another chat showed is not written for the
  /// new one (a show waiting on a closing sheet); one asked for now is.
  func testAFileAskedForInAnEarlierTurnIsNotWritten() throws {
    let files = PreviewFiles(root: root)
    let asked = files.turn
    files.leave()
    XCTAssertNil(try files.write(Data("tides".utf8), name: "tide-table.pdf", turn: asked))
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    XCTAssertNil(files.current)
    let now = try XCTUnwrap(files.write(Data("ferry".utf8), name: "ferry-times.pdf", turn: files.turn))
    XCTAssertTrue(exists(now))
  }
}
