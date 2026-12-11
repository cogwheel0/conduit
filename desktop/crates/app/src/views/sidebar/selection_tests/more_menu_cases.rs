//! A chat's menu (the sidebar row's, which the Chat menu and the toolbar's
//! More menu share) held to the core's `chat_page/more_items.json`.
//!
//! Which of the phone's items the Mac offers is held to the file. Not held:
//! the order (every Mac chat menu shares `CHAT_COMMAND_ORDER`, the menu
//! bar's), and the Mac's own items (Mark as Unread, Tags…, Select Chats,
//! Remove from Folder, Export's two formats in one submenu). Cases about
//! the open chat rather than its row (no chat, a temporary or Hermes chat,
//! Context & Usage) are the toolbar's, which no wire verdict feeds yet: they
//! are not run here. The Chat Settings entry is the open chat's too, so a
//! case that offers it runs with that one entry left out.

use std::collections::BTreeSet;

use super::*;
use crate::shared_cases::{bool_at, cases_at, same, strings_at, verdict};

const FILE: &str = "chat_page/more_items.json";

/// The inputs only the open chat has: a case that sets any is not run.
const OPEN_CHAT_ONLY: [&str; 3] = ["temporary", "hermes", "hermesContext"];

/// The open chat's own entries, left out of a row's comparison.
const OPEN_CHAT_ITEMS: [&str; 2] = ["chatSettings", "chatSettingsApplied"];

/// The file's name for a Mac menu item; none for the Mac's own.
fn name(command: &ChatCommand) -> Option<&'static str> {
    Some(match command {
        ChatCommand::Pin => "pin",
        ChatCommand::Unpin => "unpin",
        ChatCommand::Archive => "archive",
        ChatCommand::Unarchive => "unarchive",
        ChatCommand::Share => "share",
        ChatCommand::Rename => "rename",
        ChatCommand::GenerateTitle => "generateTitle",
        ChatCommand::Duplicate => "duplicate",
        ChatCommand::MoveTo(_) => "move",
        ChatCommand::Export(_) => "export",
        ChatCommand::Delete => "delete",
        ChatCommand::MarkUnread
        | ChatCommand::MarkRead
        | ChatCommand::Tags
        | ChatCommand::Select
        | ChatCommand::RemoveFromFolder => return None,
    })
}

#[gpui_kit::test]
fn the_core_shared_more_menu_cases(cx: &mut TestAppContext) {
    let (_, view, vcx) = bench(cx);
    let mut results = vec![];
    for case in cases_at(FILE, "cases") {
        let f = case.take(&["inputs", "expected"]);
        let inputs = f["inputs"].as_object().expect("inputs");
        for input in inputs.keys() {
            assert!(
                [
                    "chat",
                    "temporary",
                    "hermes",
                    "readOnly",
                    "pinned",
                    "archived",
                    "share",
                    "generateTitle",
                    "duplicate",
                    "move",
                    "export",
                    "chatSettings",
                    "hermesContext",
                ]
                .contains(&input.as_str()),
                "{}: an input this test does not read: {input}",
                case.name
            );
        }
        if !bool_at(inputs, "chat", false)
            || OPEN_CHAT_ONLY.iter().any(|k| bool_at(inputs, k, false))
        {
            continue;
        }
        let chat: ChatSummary = serde_json::from_value(serde_json::json!({
            "id": "c1",
            "title": "Trail map",
            "updatedAtMs": 0,
            "pinned": bool_at(inputs, "pinned", false),
            "archived": bool_at(inputs, "archived", false),
            "readOnly": bool_at(inputs, "readOnly", false),
            "menu": {
                "share": bool_at(inputs, "share", false),
                "duplicate": bool_at(inputs, "duplicate", false),
                "move": bool_at(inputs, "move", false),
                "generateTitle": bool_at(inputs, "generateTitle", false),
                "export": bool_at(inputs, "export", false),
            },
        }))
        .expect("a synthetic chat");
        let mut got: BTreeSet<&str> = view.read_with(vcx, |s, cx| {
            s.menu_items(&chat, cx)
                .iter()
                .filter_map(|(_, c)| name(c))
                .collect()
        });
        // Move To is the menu's own submenu, offered where the core's rule
        // offers moving and there is a folder to move to.
        if chat.menu.r#move && !chat.read_only {
            got.insert("move");
        }
        let want: BTreeSet<String> = strings_at(f, "expected").into_iter().collect();
        let want: BTreeSet<&str> = want
            .iter()
            .map(String::as_str)
            .filter(|item| !OPEN_CHAT_ITEMS.contains(item))
            .collect();
        results.push((case.name.clone(), same(got, want)));
    }
    verdict(
        FILE,
        results,
        &[(
            "another user's chat may still be exported",
            "the Mac offers no menu on another user's chat row, so Export there is owed",
        )],
    );
}
