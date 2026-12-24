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

  /// The app ended while a file was open: its folder goes before the first
  /// file of this run is written. Another page's open file stays, and so does
  /// all that is not a preview's folder.
  func testWhatAnEarlierRunLeftGoesWithTheFirstFile() throws {
    let manager = FileManager.default
    let left = ["conduit-preview-9E1B6A52-0000-4000-8000-000000000001", "conduit-preview-0-1"]
    let others = ["conduit-export-1", "a-conduit-preview-1"]
    for name in left + others {
      let folder = root.appendingPathComponent(name, isDirectory: true)
      try manager.createDirectory(at: folder, withIntermediateDirectories: false)
      try Data("tides".utf8).write(to: folder.appendingPathComponent("tide-table.pdf"))
    }
    try Data("tides".utf8).write(to: root.appendingPathComponent("conduit-preview-file"))
    let linked = root.appendingPathComponent("conduit-preview-link")
    try manager.createSymbolicLink(at: linked, withDestinationURL: root.appendingPathComponent(others[0]))

    let files = PreviewFiles(root: root)
    let otherPage = PreviewFiles(root: root)
    let tides = try files.write(Data("tides".utf8), name: "tide-table.pdf")
    let ferry = try otherPage.write(Data("ferry".utf8), name: "ferry-times.pdf")

    XCTAssertTrue(exists(tides))
    XCTAssertTrue(exists(ferry))
    XCTAssertEqual(
      Set(try manager.contentsOfDirectory(atPath: root.path)),
      Set(others + ["conduit-preview-file", "conduit-preview-link"]
        + [tides, ferry].map(\.folder.lastPathComponent)))
    XCTAssertEqual(
      try manager.contentsOfDirectory(atPath: root.appendingPathComponent(others[0]).path), ["tide-table.pdf"])
  }

  /// Quick Look comes up a second after it is asked for. Nothing else asked
  /// for meanwhile: the file is there, shown, and stays when the page's turn
  /// ends, until its preview does.
  func testAFileIsKeptWhileItsPreviewIsOnItsWay() throws {
    let files = PreviewFiles(root: root)
    let tides = try files.write(Data("tides".utf8), name: "tide-table.pdf")
    XCTAssertTrue(exists(tides))
    XCTAssertTrue(files.shown(tides))
    files.leave()
    XCTAssertTrue(exists(tides), "on screen until its preview has gone")
    files.ended(tides)
    XCTAssertFalse(exists(tides))
  }

  /// Another tap, or another chat, while a preview is on its way: its file
  /// goes at once, and the preview is told to go as it comes up. It takes
  /// nothing from the one asked for since.
  func testAPreviewThatComesUpTooLateIsNotShown() throws {
    let files = PreviewFiles(root: root)
    let tides = try files.write(Data("tides".utf8), name: "tide-table.pdf")
    files.leave()
    XCTAssertFalse(exists(tides))
    XCTAssertNil(files.current)
    XCTAssertFalse(files.shown(tides))
    let ferry = try files.write(Data("ferry".utf8), name: "ferry-times.pdf")
    XCTAssertFalse(files.shown(tides))
    files.ended(tides)
    XCTAssertTrue(exists(ferry))
    XCTAssertTrue(files.shown(ferry))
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
