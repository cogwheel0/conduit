//! The folder tree's rows and counts (moved whole from `sidebar_model.rs`).

use super::*;

#[test]
fn with_folders_off_a_filed_chat_is_dated() {
    let mut l = list(vec![filed("a", "f1")], vec![folder("f1", "Work", None)]);
    l.folders_enabled = false;
    let model = build_sidebar(&l, &now());
    assert!(model.folders.is_empty());
    assert_eq!(model.recent[0].1[0].id, "a");
}

#[test]
fn a_pinned_chat_is_also_in_its_folder() {
    let mut a = filed("a", "f1");
    a.pinned = true;
    let model = build_sidebar(&list(vec![a], vec![folder("f1", "W", None)]), &now());
    assert_eq!(model.pinned[0].id, "a");
    assert_eq!(model.folders[0].chats[0].id, "a");
}

#[test]
fn a_chat_in_an_unknown_folder_is_not_lost() {
    let model = build_sidebar(&list(vec![filed("a", "gone")], vec![]), &now());
    assert_eq!(model.recent.len(), 1);
    assert_eq!(model.recent[0].1[0].id, "a");
}

#[test]
fn folders_nest_and_sort_by_name_at_every_level() {
    let model = build_sidebar(
        &list(
            vec![],
            vec![
                folder("z", "zeta", None),
                folder("a", "Alpha", None),
                folder("a2", "beta", Some("a")),
                folder("a1", "Aardvark", Some("a")),
            ],
        ),
        &now(),
    );
    let names = |nodes: &[FolderNode]| -> Vec<String> {
        nodes.iter().map(|n| n.folder.name.clone()).collect()
    };
    assert_eq!(names(&model.folders), ["Alpha", "zeta"]);
    assert_eq!(names(&model.folders[0].children), ["Aardvark", "beta"]);
}

#[test]
fn an_orphaned_or_cyclic_folder_surfaces_at_the_top() {
    // Both are states a half-applied sync can briefly produce, and
    // following a cycle would hang the window.
    let model = build_sidebar(
        &list(
            vec![],
            vec![
                folder("orphan", "Orphan", Some("missing")),
                folder("x", "X", Some("y")),
                folder("y", "Y", Some("x")),
            ],
        ),
        &now(),
    );
    assert!(model.folders.iter().any(|f| f.folder.id == "orphan"));
    fn count(level: &[FolderNode]) -> usize {
        level.iter().map(|n| 1 + count(&n.children)).sum()
    }
    // Every folder is reachable from the roots.
    assert_eq!(count(&model.folders), 3);
}

#[test]
fn a_folder_counts_what_is_inside_its_subfolders() {
    let model = build_sidebar(
        &list(
            vec![filed("a", "parent"), filed("b", "child")],
            vec![
                folder("parent", "P", None),
                folder("child", "C", Some("parent")),
            ],
        ),
        &now(),
    );
    assert_eq!(model.folders.len(), 1);
    assert_eq!(model.folders[0].total_chats(), 2);
}

#[test]
fn folder_path_names_the_folders_around_a_chat_outermost_first() {
    let model = build_sidebar(
        &list(
            vec![filed("deep", "inner"), chat("loose")],
            vec![
                folder("outer", "Outer", None),
                folder("inner", "Inner", Some("outer")),
            ],
        ),
        &now(),
    );
    assert_eq!(
        folder_path_to("deep", &model.folders),
        Some(vec!["outer".to_string(), "inner".to_string()])
    );
    assert_eq!(folder_path_to("loose", &model.folders), None);
}

#[test]
fn folder_contents_fill_in_past_the_loaded_page() {
    let l = list(vec![filed("a", "f")], vec![folder("f", "F", None)]);
    let mut pinned = filed("p", "f");
    pinned.pinned = true;
    let contents = HashMap::from([(
        "f".to_string(),
        vec![
            filed("a", "f"),
            filed("b", "f"),
            pinned,
            filed("elsewhere", "g"),
        ],
    )]);
    let merged = with_folder_contents(&l, &contents);
    let ids: Vec<&str> = merged.chats.iter().map(|c| c.id.as_str()).collect();
    assert_eq!(ids, ["a", "b"]);
}

#[test]
fn a_shared_folder_holds_its_owners_chats_read_only() {
    // Another user's chats never come in `chats.list`; the shared
    // folder's `chats.folder` answer brings them, read-only, as a
    // phone's drawer lists them (issue #710).
    let mut shared = folder("s", "Trip planning", None);
    shared.shared = true;
    shared.owner_name = Some("Riley Example".into());
    shared.can_write = false;
    let l = list(vec![dated("mine", now())], vec![shared]);
    let foreign = |id: &str| ChatSummary {
        read_only: true,
        ..filed(id, "s")
    };
    let contents = HashMap::from([("s".to_string(), vec![foreign("r1"), foreign("r2")])]);
    let merged = with_folder_contents(&l, &contents);
    let sections = build_sidebar(&merged, &now());
    let open = BTreeSet::from(["s".to_string()]);
    let rows = folder_rows(&sections, &open, &HashMap::new());
    let in_folder: Vec<(&str, usize, bool)> = rows
        .iter()
        .filter_map(|r| match r {
            SidebarItem::Chat { chat, depth } if chat.folder_id.as_deref() == Some("s") => {
                Some((chat.id.as_str(), *depth, chat.read_only))
            }
            _ => None,
        })
        .collect();
    assert_eq!(in_folder, [("r1", 1, true), ("r2", 1, true)]);
    assert!(rows.iter().any(|r| matches!(
        r,
        SidebarItem::Folder { folder, count: 2, .. } if folder.shared && !folder.can_write
    )));
    // Only the account's own chat is in the dated sections.
    let recent: Vec<&str> = sections
        .recent
        .iter()
        .flat_map(|(_, chats)| chats.iter().map(|c| c.id.as_str()))
        .collect();
    assert_eq!(recent, ["mine"]);
}

#[test]
fn a_new_folder_row_goes_where_the_folder_will_be() {
    let mut garden = folder("garden", "Garden", None);
    garden.expanded = true;
    let l = list(vec![chat("a")], vec![garden]);
    let now = chrono::Local::now();
    let open: BTreeSet<String> = ["garden".to_string()].into();
    let rows = folder_rows(&build_sidebar(&l, &now), &open, &HashMap::new());
    // At the top level: first of the folders.
    let top = with_new_folder(rows.clone(), None).unwrap();
    assert_eq!(
        top[0],
        SidebarItem::NewFolder {
            parent: None,
            depth: 0
        }
    );
    // In an open folder: first inside it, a level in.
    let inside = with_new_folder(rows.clone(), Some("garden")).unwrap();
    let at = inside
        .iter()
        .position(|r| matches!(r, SidebarItem::Folder { folder, .. } if folder.id == "garden"))
        .unwrap();
    assert_eq!(
        inside[at + 1],
        SidebarItem::NewFolder {
            parent: Some("garden".into()),
            depth: 1
        }
    );
    // A closed or unknown parent: nowhere to show it.
    assert!(with_new_folder(rows, Some("elsewhere")).is_none());
    // No folders yet: the row alone, which brings the Folders section.
    let first = with_new_folder(vec![], None).unwrap();
    assert!(matches!(first[..], [SidebarItem::NewFolder { .. }]));
    // Beside it, only an empty list's hint goes.
    assert!(beside_new_folder(vec![SidebarItem::Hint(Hint::NoChats)]).is_empty());
    for kept in [Hint::Loading, Hint::Syncing, Hint::Failed] {
        let rows = vec![SidebarItem::Hint(kept)];
        assert_eq!(beside_new_folder(rows.clone()), rows);
    }
}

/// An open folder with nothing in it says so, once its contents have
/// come; the row is quiet (the keyboard passes it).
#[test]
fn an_open_empty_folder_says_so_once_its_contents_have_come() {
    let l = list(vec![chat("a")], vec![folder("e", "Seeds", None)]);
    let sections = build_sidebar(&l, &now());
    let open = BTreeSet::from(["e".to_string()]);
    let answered = HashMap::from([("e".to_string(), vec![])]);
    let rows = folder_rows(&sections, &open, &answered);
    assert_eq!(rows.len(), 2, "{rows:?}");
    assert_eq!(
        rows[1],
        SidebarItem::FolderEmpty {
            folder: "e".into(),
            depth: 1
        }
    );
    assert_eq!(crate::views::sidebar_keys::KeyRow::of(&rows[1]), None);
    // Not answered yet, or closed: nothing under it.
    assert_eq!(folder_rows(&sections, &open, &HashMap::new()).len(), 1);
    assert_eq!(folder_rows(&sections, &BTreeSet::new(), &answered).len(), 1);
    // A chat in it: no placeholder.
    let l = list(vec![filed("x", "e")], vec![folder("e", "Seeds", None)]);
    let rows = folder_rows(&build_sidebar(&l, &now()), &open, &answered);
    assert!(
        !rows
            .iter()
            .any(|r| matches!(r, SidebarItem::FolderEmpty { .. }))
    );
}

/// A folder whose only chat is pinned (listed under Pinned and in it) or
/// archived (shown in its own section) still holds a chat: it is not called
/// empty. Its count counts what is listed under it: the pinned chat, not
/// the archived one.
#[test]
fn a_folder_holding_only_a_pinned_or_archived_chat_is_not_called_empty() {
    let open = BTreeSet::from(["f".to_string()]);
    let mut pinned = filed("p", "f");
    pinned.pinned = true;
    let mut archived = filed("x", "f");
    archived.archived = true;
    for only in [pinned, archived] {
        let sections = build_sidebar(
            &list(vec![only.clone()], vec![folder("f", "Seeds", None)]),
            &now(),
        );
        let reply = HashMap::from([("f".to_string(), vec![only.clone()])]);
        let rows = folder_rows(&sections, &open, &reply);
        assert!(
            !rows
                .iter()
                .any(|r| matches!(r, SidebarItem::FolderEmpty { .. })),
            "{} chat: {rows:?}",
            if only.pinned { "pinned" } else { "archived" }
        );
        assert_eq!(sections.folders[0].total_chats(), usize::from(only.pinned));
    }
}

/// With Show Archived off the list leaves an archived chat out, but the
/// folder's own reply still holds it: the folder is not called empty.
#[test]
fn a_folder_whose_reply_holds_an_unlisted_archived_chat_is_not_called_empty() {
    let open = BTreeSet::from(["f".to_string()]);
    let mut archived = filed("x", "f");
    archived.archived = true;
    let sections = build_sidebar(&list(vec![], vec![folder("f", "Seeds", None)]), &now());
    let reply = HashMap::from([("f".to_string(), vec![archived])]);
    let rows = folder_rows(&sections, &open, &reply);
    assert!(
        !rows
            .iter()
            .any(|r| matches!(r, SidebarItem::FolderEmpty { .. })),
        "{rows:?}"
    );
}

/// Revealing a pinned chat opens no folder: its row under Pinned stands
/// for it (`sidebar_keys::chat_home`).
#[test]
fn a_pinned_chat_is_revealed_without_opening_its_folder() {
    let mut a = filed("a", "f1");
    a.pinned = true;
    let model = build_sidebar(&list(vec![a], vec![folder("f1", "W", None)]), &now());
    assert_eq!(folder_path_to("a", &model.folders), None);
}

/// The core's shared cases for an open folder's rows
/// (`sidebar_folder_rows.json`, the core's `sidebarFolderRows`): which
/// chats the folder draws. The desktop orders a folder's chats as the list
/// does, its read's other chats after them, so this compares sets.
#[test]
fn the_core_shared_folder_row_cases() {
    use crate::shared_cases::{cases, same, strings_at, verdict};
    use serde_json::json;

    let summaries = |value: &serde_json::Value| -> Vec<ChatSummary> {
        value
            .as_array()
            .map(|chats| {
                chats
                    .iter()
                    .map(|c| {
                        let mut c = c.clone();
                        let o = c.as_object_mut().unwrap();
                        o.entry("title").or_insert(json!(""));
                        o.entry("updatedAtMs").or_insert(json!(0));
                        serde_json::from_value(c).unwrap()
                    })
                    .collect()
            })
            .unwrap_or_default()
    };
    let results = cases("sidebar_folder_rows.json")
        .iter()
        .map(|case| {
            let f = case.take(&[
                "folderId",
                "listed",
                "answered",
                "folderChatIds",
                "search",
                "expected",
            ]);
            let folder_id = f["folderId"].as_str().unwrap();
            let list = list(summaries(&f["listed"]), vec![folder(folder_id, "F", None)]);
            let mut contents = HashMap::new();
            if !f["answered"].is_null() {
                contents.insert(folder_id.to_string(), summaries(&f["answered"]));
            }
            let model = build_sidebar(&with_folder_contents(&list, &contents), &now());
            let mut got: Vec<String> = model.folders[0]
                .chats
                .iter()
                .map(|c| c.id.clone())
                .collect();
            got.sort();
            let mut want = strings_at(f, "expected");
            want.sort();
            (case.name.clone(), same(got, want))
        })
        .collect();
    verdict(
        "sidebar_folder_rows.json",
        results,
        &[(
            "before its read, a stand-in for each chat of its own list the list holds nowhere",
            "the desktop's folders carry no id list (FolderSummary), so it draws no stand-ins",
        )],
    );
}
