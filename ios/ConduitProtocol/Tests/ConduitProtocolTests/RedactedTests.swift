import XCTest

@testable import ConduitProtocol

/// The admin types hold other people's names, emails and groups: printed,
/// they name the type and nothing else, as the Rust crate's
/// `tests/redacted.rs`.
final class RedactedTests: XCTestCase {
  func testEveryAdminTypePrintsItsNameAndNothingElse() {
    let row = AdminUserRow(
      id: "u-nell",
      name: "Nell Brightwater",
      email: "nell.brightwater@example.test",
      role: "pending"
    )
    let group = AdminGroupRef(id: "g-harbour", name: "Harbour Crew")
    let detail = AdminUserDetail(accountId: "a", userId: "u-nell", user: row, groups: [group])
    let all: [(String, Any)] = [
      ("AdminUserRow", row),
      ("AdminUserQuery", AdminUserQuery(accountId: "a", query: "nell.brightwater@example.test")),
      ("AdminUserPage", AdminUserPage(accountId: "a", items: [row])),
      ("AdminUserRef", AdminUserRef(accountId: "a", userId: "u-nell")),
      ("AdminGroupRef", group),
      ("AdminUserDetail", detail),
      ("AdminRoleChange", AdminRoleChange(accountId: "a", userId: "u-nell", role: .user)),
      ("AdminChangeResult", AdminChangeResult(outcome: .made, detail: detail)),
    ]
    for (name, value) in all {
      for text in [String(describing: value), String(reflecting: value)] {
        XCTAssertEqual(text, "\(name)(<redacted>)")
        for secret in ["Nell", "Brightwater", "example.test", "Harbour Crew", "u-nell"] {
          XCTAssertFalse(text.contains(secret), text)
        }
      }
    }
  }
}
