import ConduitProtocol
import XCTest

@testable import ConduitScreens

/// An open folder's rows (`folderChats`): its last answer, and the chats
/// the list files in it that the answer does not hold yet.
final class FolderChatsTests: XCTestCase {
  private func chat(_ id: String, pinned: Bool = false, archived: Bool = false) -> ChatSummary {
    ChatSummary(
      id: id, title: "Paper kites \(id)", updatedAtMs: 1, pinned: pinned, archived: archived,
      folderId: "f")
  }

  func testTheFolderShowsItsAnswerAndTheChatsMovedInSince() {
    let (a, b, p) = (chat("a"), chat("b"), chat("p", pinned: true))
    let cases: [(String, [ChatSummary], [ChatSummary]?, [String])] = [
      ("before it answers: the list's", [a, p], nil, ["a", "p"]),
      ("an answer of none: the list's", [a, p], [], ["a", "p"]),
      ("the answer, in its order", [a], [b, a], ["b", "a"]),
      ("a pinned chat moved in since", [a, p], [b, a], ["b", "a", "p"]),
      ("a chat moved in since", [a, b], [a], ["a", "b"]),
      ("an archived chat the answer still holds", [a], [a, chat("z", archived: true)], ["a"]),
    ]
    for (name, filed, answered, want) in cases {
      let listed = Dictionary(uniqueKeysWithValues: filed.map { ($0.id, $0) })
      XCTAssertEqual(
        folderChats(filed: filed, answered: answered, listed: listed).map(\.id), want, name)
    }
  }
}
