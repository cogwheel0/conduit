//! The content security policy the admin of the account's Open WebUI server set
//! for pages made of someone else's HTML (`Capabilities::embed_rule`): a tool's,
//! a preview of code, a terminal's file. It stands in the page beside the
//! policy of the app's own, before anything of the page.

use gpui_kit::App;

use super::preview::escape_html;
use crate::stores::areas::is_hermes_chat;

/// The rule for a page of the account's server; empty for none. `None` while it
/// isn't known: such a page is not shown then.
pub fn of_account(cx: &App) -> Option<String> {
    let Some(state) = cx.try_global::<crate::AppState>() else {
        return Some(String::new());
    };
    state
        .stores
        .session
        .read(cx)
        .capabilities()
        .embed_rule
        .clone()
}

/// [`of_account`] for a page in chat `id`: none for one of a Direct connection,
/// Hermes or LibreChat, which no Open WebUI server has.
pub fn of_chat(id: &str, cx: &App) -> Option<String> {
    let others = cx.try_global::<crate::AppState>().is_some_and(|state| {
        let stores = &state.stores;
        is_hermes_chat(id)
            || stores.session.read(cx).capabilities().libre_chat.is_some()
            || stores
                .chat_list
                .read(cx)
                .find(id)
                .is_some_and(|chat| chat.on_device)
    });
    if others {
        Some(String::new())
    } else {
        of_account(cx)
    }
}

/// `rule` as an element of the page's head.
pub fn element(rule: &str) -> String {
    if rule.is_empty() {
        return String::new();
    }
    format!(
        "<meta http-equiv=\"Content-Security-Policy\" content=\"{}\">",
        escape_html(rule)
    )
}
