//! The content security policy the admin of the account's Open WebUI server set
//! for pages made of someone else's HTML (`Capabilities::embed_rule`): a tool's,
//! a preview of code, a terminal's file. It stands in the page beside the
//! policy of the app's own, before anything of the page.

use gpui_kit::App;

use super::preview::escape_html;
use crate::stores::areas::is_hermes_chat;
use crate::stores::chat::ChatStore;

/// The rule for a page of the account's server; empty for none, as without an
/// Open WebUI account. `None` while it isn't known: such a page is not shown
/// then.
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

/// [`of_account`] for a page in `chat`: none for one of a Direct connection,
/// an Apple model, Hermes or LibreChat, which no Open WebUI server has.
/// `None` too for a chat of an account that is no longer in charge.
pub fn of_chat(chat: &ChatStore, cx: &App) -> Option<String> {
    let id = chat.chat_id();
    // The list says it of a chat that isn't read yet; a temporary one is in
    // no list.
    let others = is_hermes_chat(id)
        || match chat.is_open_web_ui() {
            Some(open_web_ui) => !open_web_ui,
            None => cx.try_global::<crate::AppState>().is_some_and(|state| {
                let list = state.stores.chat_list.read(cx);
                list.find(id).is_some_and(|chat| chat.on_device)
            }),
        };
    if others {
        return Some(String::new());
    }
    chat.same_account(cx).then(|| of_account(cx)).flatten()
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

#[cfg(test)]
mod tests {
    use std::rc::Rc;

    use conduit_protocol::{Capabilities, ChatResult, methods};
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::*;
    use crate::stores::chat::Subscribe;
    use crate::stores::rpc::fake::FakeDaemon;

    #[gpui_kit::test]
    fn a_chat_is_under_the_rule_of_its_own_server(cx: &mut TestAppContext) {
        let rule = "script-src 'none'";
        let none = Some(String::new());
        let theirs = Some(rule.to_string());
        let direct = serde_json::json!({});
        let of_server = serde_json::json!({"openWebUi": true, "runCode": true});
        // Its abilities (none: not read yet), what the account's server said,
        // and what the chat's pages are under. The chat is temporary, in no
        // list.
        for (abilities, said, under) in [
            // Without an Open WebUI account.
            (Some(&direct), none.clone(), none.clone()),
            (None, none.clone(), none.clone()),
            // With one.
            (Some(&direct), None, none.clone()),
            (Some(&direct), theirs.clone(), none.clone()),
            (Some(&of_server), None, None),
            (Some(&of_server), theirs.clone(), theirs.clone()),
            (None, None, None),
            (None, theirs.clone(), theirs.clone()),
        ] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::ChatsGet>(ChatResult {
                chat: abilities.map(|abilities| {
                    serde_json::from_value(serde_json::json!({
                        "summary": {"id": "local:harbour", "title": "Tides", "updatedAtMs": 1},
                        "abilities": abilities,
                        "messages": [],
                        "temporary": true,
                    }))
                    .unwrap()
                }),
            });
            let temp = crate::temp_dir_for_test();
            let stores =
                cx.update(|cx| crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx));
            stores.session.update(cx, |s, _| {
                s.system_capabilities = Some(Capabilities {
                    embed_rule: said.clone(),
                    ..Default::default()
                });
            });
            cx.update(|cx| crate::install_state_for_test(stores, cx));
            let subscribe: Subscribe = Rc::new(|_, _| {});
            let rpc = daemon.rpc();
            let chat = cx.new(|cx| ChatStore::new(rpc, subscribe, "local:harbour".into(), cx));
            cx.run_until_parked();
            let found = chat.read_with(cx, of_chat);
            assert_eq!(found, under, "{abilities:?}, {said:?}");
        }
    }
}
