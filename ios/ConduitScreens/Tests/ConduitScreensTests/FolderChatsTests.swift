import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// Runs the core's shared cases for an open folder's rows
/// (`packages/conduit_core/test/fixtures/sidebar_folder_rows.json`, the
/// core's `sidebarFolderRows`) over `folderChats`. This sidebar has no
/// folder id list, so it skips the cases that give one.
final class FolderChatsTests: XCTestCase {
  static let fixture = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()  // ConduitScreensTests
    .deletingLastPathComponent()  // Tests
    .deletingLastPathComponent()  // ConduitScreens
    .deletingLastPathComponent()  // ios
    .deletingLastPathComponent()  // the repository
    .appendingPathComponent("packages/conduit_core/test/fixtures/sidebar_folder_rows.json")

  private static func chat(_ json: [String: Any]) throws -> ChatSummary {
    let object = ["title": "", "updatedAtMs": 0].merging(json) { $1 }
    return try JSONDecoder().decode(
      ChatSummary.self, from: JSONSerialization.data(withJSONObject: object))
  }

  func testTheSharedCases() throws {
    let file = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.fixture))
    let cases = try XCTUnwrap((file as? [String: Any])?["cases"] as? [[String: Any]])
    var ran = 0
    for testCase in cases where testCase["folderChatIds"] == nil {
      let name = testCase["name"] as? String ?? "?"
      let folderId = try XCTUnwrap(testCase["folderId"] as? String)
      let listed = try (testCase["listed"] as? [[String: Any]] ?? []).map(Self.chat)
      let answered = try (testCase["answered"] as? [[String: Any]])?.map(Self.chat)
      let got = folderChats(
        folderId: folderId,
        filed: listed.filter { $0.folderId == folderId && !$0.archived },
        answered: answered,
        listed: Dictionary(listed.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }))
      XCTAssertEqual(got.map(\.id), testCase["expected"] as? [String], name)
      ran += 1
    }
    XCTAssertGreaterThan(ran, 4, "only \(ran) cases")
  }
}
