//! The content security policy the admin of the account's Open WebUI server set
//! for pages made of someone else's HTML (`Capabilities::embed_rule`): a tool's,
//! a preview of code, a terminal's file. It stands in the page beside the
//! policy of the app's own, before anything of the page.

use std::time::Duration;

use conduit_protocol::{EmbedDocumentQuery, EmbedDto, EmbedKind, methods};
use gpui_kit::{App, Task};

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

/// Whether `chat` is the account's server's, and not a Direct connection's, an
/// Apple model's, Hermes's or LibreChat's; `None` while that isn't known.
pub fn is_servers(chat: &ChatStore, cx: &App) -> Option<bool> {
    let id = chat.chat_id();
    if is_hermes_chat(id) {
        return Some(false);
    }
    // The list says it of a chat that isn't read yet; a temporary one is in
    // no list.
    chat.is_open_web_ui().or_else(|| {
        let state = cx.try_global::<crate::AppState>()?;
        let on_device = state.stores.chat_list.read(cx).find(id)?.on_device;
        on_device.then_some(false)
    })
}

/// [`of_account`] for a page in `chat`: none where its server has no such chat
/// ([`is_servers`]). `None` too for a chat of an account that is no longer in
/// charge.
pub fn of_chat(chat: &ChatStore, cx: &App) -> Option<String> {
    if is_servers(chat, cx) == Some(false) {
        return Some(String::new());
    }
    chat.same_account(cx).then(|| of_account(cx)).flatten()
}

/// Held by a page for as long as it waits for the rule: the daemon asks the
/// server again and again meanwhile. It knows of the page by a request for one,
/// which it answers once the rule is known, or refuses after a minute. The answer
/// itself isn't used: the page is made here, once the session has the rule.
#[must_use]
pub fn wait(cx: &App) -> Option<Task<()>> {
    let rpc = cx
        .try_global::<crate::AppState>()?
        .stores
        .connection
        .read(cx)
        .rpc();
    let page = EmbedDocumentQuery {
        embed: EmbedDto {
            kind: EmbedKind::Html,
            source: Some("<p></p>".into()),
            args_text: String::new(),
            app: None,
        },
        reports_height: false,
        under_server_rule: true,
        asks_to_send: false,
    };
    Some(cx.spawn(async move |cx| {
        while rpc
            .call_with_timeout::<methods::EmbedsDocument>(&page, LONGEST_WAIT)
            .await
            .is_err()
        {
            // The daemon may be gone for a moment.
            cx.background_executor().timer(PAUSE).await;
        }
    }))
}

/// Longer than the daemon lets a page wait.
const LONGEST_WAIT: Duration = Duration::from_secs(75);
const PAUSE: Duration = Duration::from_secs(1);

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
    fn a_page_that_waits_has_the_daemon_ask_until_it_goes(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::EmbedsDocument>(|_| {
            Err(conduit_daemon::protocol::error(
                conduit_daemon::protocol::codes::DISCONNECTED,
                "not known",
            ))
        });
        let temp = crate::temp_dir_for_test();
        let stores = cx.update(|cx| crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx));
        cx.update(|cx| crate::install_state_for_test(stores, cx));
        let asks = || daemon.calls::<methods::EmbedsDocument>().len();
        let page = cx.update(|cx| wait(cx));
        cx.run_until_parked();
        assert_eq!(asks(), 1);
        cx.executor().advance_clock(PAUSE);
        cx.run_until_parked();
        assert_eq!(asks(), 2);
        drop(page);
        cx.executor().advance_clock(PAUSE * 10);
        cx.run_until_parked();
        assert_eq!(asks(), 2);

        daemon
            .on::<methods::EmbedsDocument>(|_| Ok(serde_json::json!({"html": "", "baseUrl": ""})));
        let _page = cx.update(|cx| wait(cx));
        cx.run_until_parked();
        cx.executor().advance_clock(PAUSE * 10);
        cx.run_until_parked();
        assert_eq!(asks(), 3, "asked on although the rule is known");
    }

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
