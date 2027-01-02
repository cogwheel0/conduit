//! The app's views, built from `conduit-components`.

pub mod a11y;
pub mod access_sheet;
pub mod account_menu;
pub mod accounts;
pub mod add_account;
pub mod admin;
pub mod approvals;
pub mod artifacts;
#[cfg(test)]
mod attached_file_tests;
pub mod calendar;
pub mod channels;
pub mod chat;
pub mod chat_pane;
pub mod chat_settings;
#[cfg(test)]
mod connection_filled_with_tests;
pub mod connection_issue;
#[cfg(test)]
mod controls_tests;
pub mod dates;
pub mod direct;
mod esc_key;
pub mod folder_settings;
pub mod forms;
pub mod held_file;
pub mod hermes;
pub mod hermes_cards;
pub mod hermes_checkpoints_sheet;
pub mod hermes_connection;
pub mod hermes_context_sheet;
pub mod hermes_diff_sheet;
pub mod hermes_faces;
pub mod hermes_job;
pub mod hermes_mcp;
pub mod hermes_room;
pub mod hermes_room_sheets;
pub mod hermes_rooms;
pub mod hermes_sessions;
pub mod hermes_sign_in;
pub mod hermes_work_sheet;
pub mod https_address;
pub mod image_viewer;
#[cfg(all(test, target_os = "macos"))]
mod left_sign_in_tests;
mod librechat_address;
pub mod librechat_sign_in;
#[cfg(test)]
mod link_entries_tests;
pub mod linked_file;
pub mod main_window;
pub mod model_logo;
pub mod not_loaded;
#[cfg(test)]
mod not_loaded_tests;
pub mod notes;
pub mod onboarding;
pub mod palette;
pub mod panes;
pub mod privacy;
pub mod proxy_sign_in_again;
pub mod quick_ask;
pub mod quitting;
pub mod refused_chats;
pub mod release_notes;
pub mod server_files;
pub mod server_form;
#[cfg(test)]
mod server_name_tests;
pub mod settings;
pub mod setup_window;
pub mod shared_link;
pub mod sheet;
pub mod side_pane;
pub mod sidebar;
pub mod sidebar_keys;
pub mod sidebar_model;
pub mod sign_in;
pub mod status;
#[cfg(test)]
mod tailscale_always_tests;
pub mod talks_to;
pub mod tasks;
pub mod terminal;
pub mod timeline_days;
pub mod toasts;
pub mod two_step;
pub mod valves;
pub mod words;
pub mod workspace;

/// The globals a view needs to draw in a test window: GPUI Kit, Conduit's
/// light theme, the components' strings and English.
#[cfg(test)]
pub(crate) fn test_globals(cx: &mut gpui_kit::App) {
    use conduit_components::theme::{ConduitTheme, DesignPrefs, install};
    gpui_kit::init(cx);
    install(
        ConduitTheme::new("conduit", false, DesignPrefs::default(), gpui_kit::black()),
        cx,
    );
    cx.set_global(conduit_components::Strings::default());
    cx.set_global(crate::l10n::L10n::new("en"));
    // The proxy's window is tested on every system; a test without one says so.
    cx.set_global(crate::shell::sso::proxy_sign_in::SignInOs(
        crate::keymap::KeyOs::Mac,
    ));
}

/// What a screen reader finds in the window, as roles with their labels, in the order
/// it goes through them: the second one drawn, once the window knows that somebody
/// reads it.
#[cfg(test)]
pub(crate) fn test_nodes(vcx: &mut gpui_kit::VisualTestContext) -> Vec<(String, String)> {
    vcx.update(|window, _| window.simulate_a11y_activation());
    for _ in 0..2 {
        vcx.update(|window, _| window.refresh());
        vcx.run_until_parked();
    }
    let tree = vcx.update(|window, _| window.debug_a11y_tree_json());
    let tree: serde_json::Value = serde_json::from_str(&tree.expect("a tree")).unwrap();
    let text = |v: &serde_json::Value| v.as_str().unwrap_or("").to_string();
    let mut found = vec![];
    let mut next = vec![text(&tree["root"])];
    while let Some(id) = next.pop() {
        let node = &tree["nodes"][&id];
        found.push((text(&node["aria"]["role"]), text(&node["aria"]["label"])));
        let children = node["children"].as_array().into_iter().flatten();
        next.extend(children.rev().map(text));
    }
    found
}

/// Whether a pane's list commands (the arrows, Return, ⌘⌫) take the keys
/// now: the pane or anything in it has focus (a row Tab reached), but not
/// one of its text `fields`, whose keys are typed.
pub fn list_has_keys(
    pane: &gpui_kit::FocusHandle,
    fields: &[gpui_kit::FocusHandle],
    window: &gpui_kit::Window,
    cx: &gpui_kit::App,
) -> bool {
    pane.contains_focused(window, cx) && !fields.iter().any(|f| f.contains_focused(window, cx))
}
