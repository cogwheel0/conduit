//! The admin types hold other people's names, emails and groups (and a
//! search, which may be an email): printed with `{:?}`, they name the type
//! and nothing else.

use conduit_protocol::{
    AdminAccessItem, AdminAccessList, AdminAddResult, AdminChangeResult, AdminDefaultPermissions,
    AdminDefaultPermissionsEdit, AdminDefaultPermissionsResult, AdminGroup, AdminGroupAccess,
    AdminGroupChangeResult, AdminGroupDetail, AdminGroupEdit, AdminGroupKey, AdminGroupList,
    AdminGroupListQuery, AdminGroupMember, AdminGroupMemberChange, AdminGroupMembersPage,
    AdminGroupMembersQuery, AdminGroupNew, AdminGroupPermissions, AdminGroupRef, AdminImportFile,
    AdminImportKey, AdminImportPreview, AdminImportRow, AdminImportRowKey, AdminImportRowResult,
    AdminModelRef, AdminPasswordChange, AdminPermission, AdminPermissionChange, AdminRoleChange,
    AdminSetting, AdminSettingChange, AdminSettingValue, AdminSettings, AdminSettingsEdit,
    AdminSettingsResult, AdminUserDetail, AdminUserEdit, AdminUserNew, AdminUserPage,
    AdminUserQuery, AdminUserRef, AdminUserRow, ArtifactDocument, ArtifactPageAnswer,
    ArtifactPageMessage,
};
use serde::de::DeserializeOwned;
use serde_json::{Value, json};

const PRIVATE: [&str; 6] = [
    "Nell",
    "Brightwater",
    "example.test",
    "Harbour Crew",
    "u-nell",
    "harbour-lantern",
];

fn row() -> Value {
    json!({
        "id": "u-nell",
        "name": "Nell Brightwater",
        "email": "nell.brightwater@example.test",
        "role": "pending",
    })
}

fn printed<T: DeserializeOwned + std::fmt::Debug>(value: Value) -> String {
    format!("{:?}", serde_json::from_value::<T>(value).unwrap())
}

#[test]
fn every_admin_type_prints_its_name_and_nothing_else() {
    let group = json!({"id": "g-harbour", "name": "Harbour Crew"});
    let detail = json!({"accountId": "a", "userId": "u-nell", "user": row(), "groups": [group]});
    let all = [
        ("AdminUserRow", printed::<AdminUserRow>(row())),
        (
            "AdminUserQuery",
            printed::<AdminUserQuery>(
                json!({"accountId": "a", "query": "nell.brightwater@example.test"}),
            ),
        ),
        (
            "AdminUserPage",
            printed::<AdminUserPage>(json!({"accountId": "a", "items": [row()]})),
        ),
        (
            "AdminUserRef",
            printed::<AdminUserRef>(json!({"accountId": "a", "userId": "u-nell"})),
        ),
        ("AdminGroupRef", printed::<AdminGroupRef>(group)),
        (
            "AdminModelRef",
            printed::<AdminModelRef>(json!({"id": "model-lark", "name": "Lark"})),
        ),
        (
            "AdminUserDetail",
            printed::<AdminUserDetail>(detail.clone()),
        ),
        (
            "AdminRoleChange",
            printed::<AdminRoleChange>(
                json!({"accountId": "a", "userId": "u-nell", "role": "user"}),
            ),
        ),
        (
            "AdminChangeResult",
            printed::<AdminChangeResult>(json!({"outcome": "made", "detail": detail})),
        ),
        (
            "AdminUserEdit",
            printed::<AdminUserEdit>(
                json!({"accountId": "a", "userId": "u-nell", "name": "Nell Brightwater"}),
            ),
        ),
        (
            "AdminPasswordChange",
            printed::<AdminPasswordChange>(
                json!({"accountId": "a", "userId": "u-nell", "password": "harbour-lantern-42"}),
            ),
        ),
        (
            "AdminUserNew",
            printed::<AdminUserNew>(json!({
                "accountId": "a",
                "name": "Nell Brightwater",
                "email": "nell.brightwater@example.test",
                "password": "harbour-lantern-42",
                "role": "user",
            })),
        ),
        (
            "AdminAddResult",
            printed::<AdminAddResult>(
                json!({"accountId": "a", "outcome": "made", "userId": "u-nell"}),
            ),
        ),
        (
            "AdminGroup",
            printed::<AdminGroup>(json!({"id": "g-harbour", "name": "Harbour Crew"})),
        ),
        (
            "AdminGroupListQuery",
            printed::<AdminGroupListQuery>(json!({"accountId": "a"})),
        ),
        (
            "AdminGroupList",
            printed::<AdminGroupList>(
                json!({"accountId": "a", "groups": [{"id": "g-harbour", "name": "Harbour Crew"}]}),
            ),
        ),
        (
            "AdminGroupKey",
            printed::<AdminGroupKey>(json!({"accountId": "a", "groupId": "g-harbour"})),
        ),
        (
            "AdminGroupDetail",
            printed::<AdminGroupDetail>(json!({
                "accountId": "a",
                "groupId": "g-harbour",
                "group": {"id": "g-harbour", "name": "Harbour Crew"},
            })),
        ),
        (
            "AdminGroupNew",
            printed::<AdminGroupNew>(json!({"accountId": "a", "name": "Harbour Crew"})),
        ),
        (
            "AdminPermissionChange",
            printed::<AdminPermissionChange>(
                json!({"section": "workspace", "key": "tools", "value": true}),
            ),
        ),
        (
            "AdminPermission",
            printed::<AdminPermission>(
                json!({"section": "workspace", "key": "tools", "own": true}),
            ),
        ),
        (
            "AdminGroupPermissions",
            printed::<AdminGroupPermissions>(json!({
                "accountId": "a",
                "groupId": "g-harbour",
                "entries": [{"section": "workspace", "key": "tools", "own": true}],
            })),
        ),
        (
            "AdminImportFile",
            printed::<AdminImportFile>(
                json!({"accountId": "a", "path": "/tmp/harbour-lantern.csv"}),
            ),
        ),
        (
            "AdminImportRow",
            printed::<AdminImportRow>(
                json!({"line": 2, "name": "Nell Brightwater", "email": "nell.brightwater@example.test", "hasPassword": true}),
            ),
        ),
        (
            "AdminImportPreview",
            printed::<AdminImportPreview>(json!({
                "accountId": "a",
                "importId": "u-nell",
                "rows": [{"line": 2, "name": "Nell Brightwater", "email": "nell.brightwater@example.test"}],
            })),
        ),
        (
            "AdminImportRowKey",
            printed::<AdminImportRowKey>(
                json!({"accountId": "a", "importId": "u-nell", "line": 2}),
            ),
        ),
        (
            "AdminImportRowResult",
            printed::<AdminImportRowResult>(
                json!({"accountId": "a", "importId": "u-nell", "line": 2, "outcome": "made"}),
            ),
        ),
        (
            "AdminImportKey",
            printed::<AdminImportKey>(json!({"accountId": "a", "importId": "u-nell"})),
        ),
        (
            "AdminAccessItem",
            printed::<AdminAccessItem>(json!({"id": "u-nell", "name": "Harbour Crew"})),
        ),
        (
            "AdminAccessList",
            printed::<AdminAccessList>(json!({
                "items": [{"id": "u-nell", "name": "Harbour Crew"}],
                "total": 3,
            })),
        ),
        (
            "AdminGroupAccess",
            printed::<AdminGroupAccess>(json!({
                "accountId": "a",
                "groupId": "g-harbour",
                "models": {"items": [{"id": "u-nell", "name": "Harbour Crew"}], "total": 3},
            })),
        ),
        (
            "AdminDefaultPermissions",
            printed::<AdminDefaultPermissions>(json!({
                "accountId": "a",
                "version": 7,
                "entries": [{"section": "workspace", "key": "tools", "own": true}],
                "stock": [{"section": "workspace", "key": "tools", "value": false}],
            })),
        ),
        (
            "AdminDefaultPermissionsEdit",
            printed::<AdminDefaultPermissionsEdit>(json!({
                "accountId": "a",
                "seenVersion": 7,
                "permissionChanges": [{"section": "workspace", "key": "tools", "value": true}],
            })),
        ),
        (
            "AdminDefaultPermissionsResult",
            printed::<AdminDefaultPermissionsResult>(json!({
                "accountId": "a",
                "outcome": "made",
                "read": {"accountId": "a", "version": 8},
            })),
        ),
        (
            "AdminGroupEdit",
            printed::<AdminGroupEdit>(json!({
                "accountId": "a",
                "groupId": "g-harbour",
                "seenUpdatedAt": 1,
                "name": "Harbour Crew",
            })),
        ),
        (
            "AdminGroupChangeResult",
            printed::<AdminGroupChangeResult>(json!({
                "accountId": "a",
                "outcome": "made",
                "groupId": "g-harbour",
                "droppedUserIds": ["u-nell"],
            })),
        ),
        (
            "AdminGroupMembersQuery",
            printed::<AdminGroupMembersQuery>(json!({
                "accountId": "a",
                "groupId": "g-harbour",
                "query": "nell.brightwater@example.test",
            })),
        ),
        ("AdminGroupMember", printed::<AdminGroupMember>(row())),
        (
            "AdminGroupMembersPage",
            printed::<AdminGroupMembersPage>(
                json!({"accountId": "a", "groupId": "g-harbour", "items": [row()]}),
            ),
        ),
        (
            "AdminSettingValue",
            printed::<AdminSettingValue>(json!({"text": "nell.brightwater@example.test"})),
        ),
        (
            "AdminSetting",
            printed::<AdminSetting>(json!({
                "key": "ADMIN_EMAIL",
                "value": {"text": "nell.brightwater@example.test"},
            })),
        ),
        (
            "AdminSettings",
            printed::<AdminSettings>(json!({
                "accountId": "a",
                "settings": [{"key": "ADMIN_EMAIL", "value": {"text": "nell.brightwater@example.test"}}],
                "groups": [{"id": "harbour-lantern", "name": "Harbour Crew"}],
            })),
        ),
        (
            "AdminSettingChange",
            printed::<AdminSettingChange>(json!({
                "key": "ADMIN_EMAIL",
                "value": {"text": "nell.brightwater@example.test"},
                "seen": {"text": ""},
            })),
        ),
        (
            "AdminSettingsEdit",
            printed::<AdminSettingsEdit>(json!({
                "accountId": "a",
                "changes": [{
                    "key": "ADMIN_EMAIL",
                    "value": {"text": "nell.brightwater@example.test"},
                    "seen": {"text": ""},
                }],
            })),
        ),
        (
            "AdminSettingsResult",
            printed::<AdminSettingsResult>(json!({
                "accountId": "a",
                "outcome": "made",
                "read": {"accountId": "a", "groups": [{"id": "harbour-lantern", "name": "Harbour Crew"}]},
            })),
        ),
        (
            "AdminGroupMemberChange",
            printed::<AdminGroupMemberChange>(
                json!({"accountId": "a", "groupId": "g-harbour", "userIds": ["u-nell"]}),
            ),
        ),
    ];
    for (name, text) in &all {
        assert_eq!(text, &format!("{name}(<redacted>)"));
        for private in PRIVATE {
            assert!(!text.contains(private), "{text}");
        }
    }
}

/// A type added to `admin.*` later gets the same: every generated `Admin*`
/// struct has the redacted `Debug` the marker writes, and none derives it.
#[test]
fn every_generated_admin_struct_is_redacted() {
    let source = include_str!("../src/generated.rs");
    let structs: Vec<&str> = source
        .lines()
        .filter_map(|l| l.strip_prefix("pub struct Admin"))
        .map(|rest| rest.trim_end_matches(" {"))
        .collect();
    assert_eq!(structs.len(), 48, "{structs:?}");
    for name in structs {
        assert!(
            source.contains(&format!("impl std::fmt::Debug for Admin{name} {{")),
            "Admin{name} has no redacted Debug"
        );
    }
}

/// An opened artifact's page holds the address it was opened at, and what it
/// saved, which its messages carry too.
#[test]
fn an_opened_artifact_prints_nothing() {
    let page = printed::<ArtifactDocument>(json!({
        "html": "<base href='https://chat.example.com/made-up-opening/'>",
        "baseUrl": "https://embed.example/",
        "webAddress": "https://chat.example.com/artifacts/made-up",
        "pageId": "p1",
    }));
    assert_eq!(page, "ArtifactDocument(<redacted>)");
    let message = json!({"pageId": "p1", "payload": "made-up"});
    assert_eq!(
        printed::<ArtifactPageMessage>(message),
        "ArtifactPageMessage(<redacted>)"
    );
    assert_eq!(
        printed::<ArtifactPageAnswer>(json!({"deliver": ["made-up"]})),
        "ArtifactPageAnswer(<redacted>)"
    );
}
