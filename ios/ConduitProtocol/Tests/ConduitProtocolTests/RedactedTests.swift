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
      ("AdminUserEdit", AdminUserEdit(accountId: "a", userId: "u-nell", name: "Nell Brightwater")),
      (
        "AdminPasswordChange",
        AdminPasswordChange(accountId: "a", userId: "u-nell", password: "harbour-lantern-42")
      ),
      (
        "AdminUserNew",
        AdminUserNew(
          accountId: "a",
          name: "Nell Brightwater",
          email: "nell.brightwater@example.test",
          password: "harbour-lantern-42",
          role: .user
        )
      ),
      ("AdminAddResult", AdminAddResult(accountId: "a", outcome: .made, userId: "u-nell")),
      ("AdminGroup", AdminGroup(id: "g-harbour", name: "Harbour Crew")),
      ("AdminPermission", AdminPermission(section: "workspace", key: "tools", own: true)),
      (
        "AdminGroupPermissions",
        AdminGroupPermissions(
          accountId: "a",
          groupId: "g-harbour",
          entries: [AdminPermission(section: "workspace", key: "tools", own: true)]
        )
      ),
      (
        "AdminImportPreview",
        AdminImportPreview(
          accountId: "a",
          importId: "u-nell",
          rows: [AdminImportRow(line: 2, name: "Nell Brightwater", email: "nell.brightwater@example.test")]
        )
      ),
      (
        "AdminGroupAccess",
        AdminGroupAccess(
          accountId: "a",
          groupId: "g-harbour",
          models: AdminAccessList(
            items: [AdminAccessItem(id: "u-nell", name: "Harbour Crew")],
            total: 3
          )
        )
      ),
      (
        "AdminDefaultPermissions",
        AdminDefaultPermissions(
          accountId: "a",
          version: 7,
          entries: [AdminPermission(section: "workspace", key: "tools", own: true)]
        )
      ),
      (
        "AdminGroupMember",
        AdminGroupMember(id: "u-nell", name: "Nell Brightwater", email: "nell.brightwater@example.test")
      ),
      (
        "AdminGroupMemberChange",
        AdminGroupMemberChange(accountId: "a", groupId: "g-harbour", userIds: ["u-nell"])
      ),
      (
        "AdminSettings",
        AdminSettings(
          accountId: "a",
          settings: [
            AdminSetting(
              key: "ADMIN_EMAIL",
              value: AdminSettingValue(text: "nell.brightwater@example.test")
            )
          ],
          groups: [AdminGroupRef(id: "harbour-lantern", name: "Harbour Crew")]
        )
      ),
      (
        "AdminSettingsEdit",
        AdminSettingsEdit(
          accountId: "a",
          changes: [
            AdminSettingChange(
              key: "ADMIN_EMAIL",
              value: AdminSettingValue(text: "nell.brightwater@example.test"),
              seen: AdminSettingValue(text: "")
            )
          ]
        )
      ),
    ]
    for (name, value) in all {
      for text in [String(describing: value), String(reflecting: value)] {
        XCTAssertEqual(text, "\(name)(<redacted>)")
        for secret in [
          "Nell", "Brightwater", "example.test", "Harbour Crew", "u-nell", "harbour-lantern",
        ] {
          XCTAssertFalse(text.contains(secret), text)
        }
      }
    }
  }

  /// An opened artifact's page holds the address it was opened at, and what it
  /// saved, which its messages carry too.
  func testAnOpenedArtifactPrintsNothing() {
    let page = ArtifactDocument(
      html: "<base href='https://chat.example.com/made-up-opening/'>", baseUrl: "https://embed.example/",
      webAddress: "https://chat.example.com/artifacts/made-up", pageId: "p1")
    let all: [(String, Any)] = [
      ("ArtifactDocument", page),
      ("ArtifactPageMessage", ArtifactPageMessage(pageId: "p1", payload: "made-up")),
      ("ArtifactPageAnswer", ArtifactPageAnswer(deliver: ["made-up"])),
    ]
    for (name, value) in all {
      for text in [String(describing: value), String(reflecting: value)] {
        XCTAssertEqual(text, "\(name)(<redacted>)")
      }
    }
  }
}
