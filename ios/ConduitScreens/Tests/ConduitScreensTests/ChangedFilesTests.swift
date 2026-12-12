import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// A Hermes reply's changed files on the chat page: the path each is listed
/// under (the core's shared cases), and a file's lines as its diff sheet
/// shows and copies them. Every path and line is invented.
final class ChangedFilesTests: XCTestCase {
  func testTheShownPathsSharedCases() throws {
    let url = TranscriptGroupingTests.fixture.deletingLastPathComponent()
      .appendingPathComponent("changed_file_path.json")
    let file = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let cases = try XCTUnwrap(file["cases"] as? [[String: Any]])
    XCTAssertGreaterThan(cases.count, 15, "only \(cases.count) cases")
    for testCase in cases {
      XCTAssertEqual(
        ChangedFiles.shownPath(
          testCase["path"] as! String, workingDirectory: testCase["workingDirectory"] as? String),
        testCase["expected"] as? String, testCase["name"] as? String ?? "?")
    }
  }

  func testAListedFileIsItsNameThenItsFolders() {
    let shown = ChangedFiles.shownPath("/home/dev/app/src/tide.py", workingDirectory: "/home/dev/app")
    XCTAssertEqual(ChangedFiles.name("/home/dev/app/src/tide.py"), "tide.py")
    XCTAssertEqual(ChangedFiles.folder(shown), "src/")
    XCTAssertEqual(ChangedFiles.name(#"C:\dev\app\notes.md"#), "notes.md")
    XCTAssertEqual(ChangedFiles.folder("notes.md"), "", "a file at the directory's top has no folder")
  }

  /// Two files of one name are told apart by the folders seen beside them.
  func testAListedFileIsSpokenWithItsFolder() {
    let counts = "Lines added: 1, removed: 0"
    func spoken(_ path: String) -> String {
      ChangedFiles.spoken(path, workingDirectory: "/home/dev/app", unnamed: "Changed file", counts: counts)
    }
    XCTAssertEqual(spoken("/home/dev/app/src/a.py"), "a.py, src/, \(counts)")
    XCTAssertEqual(spoken("/home/dev/app/tests/a.py"), "a.py, tests/, \(counts)")
    XCTAssertEqual(spoken("/home/dev/app/a.py"), "a.py, \(counts)", "no folder: none said")
    XCTAssertEqual(spoken(""), "Changed file, \(counts)")
  }

  private let file = ChangedFileDto(
    path: "src/tide.py", added: 2, removed: 1,
    lines: [
      DiffLineDto(kind: .hunk, text: "@@ -3,3 +3,4 @@ def low_tide(hours):"),
      DiffLineDto(kind: .context, text: "    start = hours[0]", oldNumber: 3, newNumber: 3),
      DiffLineDto(kind: .removed, text: "    return start", oldNumber: 4),
      DiffLineDto(kind: .added, text: "    end = hours[-1]", newNumber: 4),
      DiffLineDto(kind: .added, text: "    return (start, end)", newNumber: 5),
      DiffLineDto(kind: .note, text: ""),
      DiffLineDto(kind: .note, text: "… 12 lines omitted"),
    ])

  /// Each line says its kind by a sign as well as its colour, and its
  /// number is the one in the file it is from.
  func testALinesSignAndNumberSayWhatChanged() {
    let (lines, numbered) = ChangedFiles.lines(file)
    XCTAssertTrue(numbered)
    XCTAssertEqual(lines.map(\.sign), ["", " ", "\u{2212}", "+", "+", "", ""])
    XCTAssertEqual(lines.map(\.number), [nil, 3, 4, 4, 5, nil, nil])
    XCTAssertEqual(lines.map(\.separator), [false, false, false, false, false, true, false])
    XCTAssertFalse(
      ChangedFiles.lines(ChangedFileDto(path: "a.txt", lines: [DiffLineDto(kind: .added, text: "x")])).numbered,
      "no hunk header gave numbers: no column for them")
  }

  /// Copy and Select Text take the file as a patch holds it.
  func testAFileIsCopiedAsAPatch() {
    XCTAssertEqual(
      ChangedFiles.text(file),
      """
      @@ -3,3 +3,4 @@ def low_tide(hours):
           start = hours[0]
      -    return start
      +    end = hours[-1]
      +    return (start, end)

      … 12 lines omitted
      """)
  }
}
