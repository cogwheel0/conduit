//! The machine that a chat is held to, in the + menu as AppKit shows it.

use conduit_protocol::{FolderTerminal, TerminalServerDto};

use super::*;
use crate::shell::continuity_camera::Entry;

/// The + menu's items as (label, whether it can be chosen, whether it is ticked).
fn items(options: ComposerOptions, cx: &mut TestAppContext) -> Vec<(String, bool, bool)> {
    let daemon = FakeDaemon::new();
    daemon.returns::<conduit_protocol::methods::ComposerOptions>(options);
    let temp = crate::temp_dir_for_test();
    cx.update(|cx| {
        let stores = crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx);
        stores.areas.update(cx, |areas, _| {
            areas.terminals = Some(
                [
                    ("loom", "Loom room", false),
                    ("quay", "Quay", false),
                    ("ferry", "Ferry", true),
                ]
                .map(|(id, name, device)| TerminalServerDto {
                    id: id.into(),
                    name: name.into(),
                    kind: "system".into(),
                    requires_saved_chat: false,
                    device,
                    page_only: false,
                })
                .into(),
            );
            areas.terminal_selected = Some("quay".into());
        });
        crate::install_state_for_test(stores, cx);
    });
    let (view, cx, _) = composer_on(daemon, cx);
    let rows = cx.update(|window, cx| view.read(cx).plus_rows(window, cx));
    let (entries, actions) = plus_entries::entries(rows);
    entries
        .into_iter()
        .filter_map(|entry| match entry {
            Entry::Item {
                label,
                checked,
                action,
                ..
            } => {
                assert!(action.is_none_or(|at| at < actions.len()));
                Some((label, action.is_some(), checked))
            }
            _ => None,
        })
        .collect()
}

/// It is ticked, not the one chosen for chats, and none can be chosen; the line over
/// them says whether its folder or its agent holds the chat there.
#[gpui_kit::test]
fn the_machine_a_chat_is_held_to_is_ticked_and_none_can_be_chosen(cx: &mut TestAppContext) {
    let l10n = L10n::new("en");
    for (held, ticked) in [
        (None, Some("Quay")),
        (Some((Some("loom"), "Loom room", false)), Some("Loom room")),
        (Some((Some("ferry"), "Ferry", false)), Some("Ferry")),
        (Some((Some("loom"), "Loom room", true)), Some("Loom room")),
        // Made for each chat, and not there yet, or one the account can't use.
        (Some((None, "kiln", false)), None),
        (Some((None, "kiln", true)), None),
    ] {
        let options = ComposerOptions {
            context: true,
            folder_terminal: held.map(|(id, name, of_agent): (Option<&str>, &str, bool)| {
                FolderTerminal {
                    id: id.map(String::from),
                    name: name.into(),
                    of_agent,
                }
            }),
            ..Default::default()
        };
        let items = items(options, cx);
        for name in ["Loom room", "Quay", "Ferry"] {
            let row = items.iter().find(|(label, ..)| label == name);
            assert_eq!(
                row.map(|(_, chosen, on)| (*chosen, *on)),
                Some((held.is_none(), ticked == Some(name))),
                "{name} with {held:?}"
            );
        }
        let says = |line: String| items.iter().any(|(label, ..)| *label == line);
        for name in ["Loom room", "Ferry", "kiln"] {
            let is = |agent: bool| held.is_some_and(|(_, it, of)| it == name && of == agent);
            assert_eq!(says(l10n.folder_machine_only(name)), is(false), "{held:?}");
            assert_eq!(says(l10n.agent_machine_only(name)), is(true), "{held:?}");
        }
    }
}

/// A switch that is locked because it can't run is off.
#[gpui_kit::test]
fn a_switch_that_cannot_run_is_not_ticked(cx: &mut TestAppContext) {
    let options = ComposerOptions {
        code_interpreter: true,
        code_interpreter_block: Some("unsupportedEngine".into()),
        ..Default::default()
    };
    let label = L10n::new("en").code_interpreter();
    assert!(items(options, cx).contains(&(label, false, false)));
}
