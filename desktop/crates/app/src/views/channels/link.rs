//! A link to a channel, or to a thread in it, on the account's own Open
//! WebUI server (`https://server/channels/{id}?thread={message}`): opened
//! here, from words Open WebUI holds.
//!
//! The daemon decides (`channels.resolveLink`) and reads what the link names
//! first; this only acts on its answer. Any other link goes to the browser.

use conduit_protocol::{ChannelLinkRef, ChannelLinkTarget, ErrorCode, NoticeLevel, methods};
use gpui_kit::{App, AsyncApp, Global};

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::media::ServerOrigin;
use crate::stores::navigation::AreaItem;
use crate::views::chat::markdown::open_web_link;
use crate::views::{linked_file, panes, shared_link};

/// What a clicked link does here.
#[derive(Clone, Debug, PartialEq)]
pub enum Plan {
    Open {
        channel_id: String,
        thread_id: Option<String>,
    },
    /// The channel or message is gone, or not for this account.
    Unavailable,
    /// The browser, as any link.
    Web,
}

/// A link clicked, of whatever kind: the newest one decides what opens, and
/// one still being looked up then opens nothing.
#[derive(Clone, Copy)]
pub struct Click(u64);

#[derive(Default)]
struct Clicks(u64);

impl Global for Clicks {}

impl Click {
    pub fn new(cx: &mut App) -> Self {
        let clicks = cx.default_global::<Clicks>();
        clicks.0 += 1;
        Self(clicks.0)
    }

    pub fn is_last(self, cx: &App) -> bool {
        cx.global::<Clicks>().0 == self.0
    }
}

/// The one way a clicked link opens, from every text and button: a chat's
/// here, shared or the account's own, when it is on the user's server; one to
/// a channel of the account's server or to a file on it, or a path alone to a
/// chat there, here too from words Open WebUI holds (`server`); any other in
/// the browser.
pub fn clicked(url: &str, server: bool, cx: &mut App) {
    if shared_link::chat_link(url).is_some() {
        return shared_link::open(url.to_string(), true, cx);
    }
    if server && let Some(url) = shared_link::on_server(url, ServerOrigin::active(cx).as_ref()) {
        return shared_link::open(url, true, cx);
    }
    // Only a link that can be a channel's or a file's is asked about: any other
    // opens at once.
    let stores = cx
        .try_global::<crate::AppState>()
        .filter(|_| server)
        .map(|s| s.stores.clone());
    let Some(stores) = stores else {
        return open_web_link(url, cx);
    };
    if !url.contains("/channels/") {
        return other(&stores, url, cx);
    }
    let link = url.to_string();
    resolve(
        &stores.clone(),
        link.clone(),
        move |plan, cx| match plan {
            Plan::Open {
                channel_id,
                thread_id,
            } => {
                crate::desktop::open_item(AreaItem::Channel(channel_id.clone()), cx);
                if let Some(thread) = thread_id {
                    crate::with_main_view(cx, move |main, window, cx| {
                        main.area_pane.update(cx, |pane, cx| {
                            panes::channels::open_thread(pane, &channel_id, thread, window, cx)
                        });
                    });
                }
            }
            Plan::Unavailable => {
                let text = cx.l10n().channel_link_unavailable();
                stores
                    .toasts
                    .update(cx, |t, cx| t.show(NoticeLevel::Warning, text, cx));
            }
            Plan::Web => other(&stores, &link, cx),
        },
        cx,
    );
}

/// A link in Open WebUI's words that is no channel's: to a file there
/// (`linked_file`), or the browser's.
fn other(stores: &Stores, url: &str, cx: &mut App) {
    if linked_file::may_be_file(url) {
        linked_file::open(stores, url, cx);
    } else {
        open_web_link(url, cx);
    }
}

/// Asks the daemon about `url` and hands `done` what to do. Nothing once
/// another account is in charge than the one the link was clicked under, or
/// another link was clicked since.
pub fn resolve(
    stores: &Stores,
    url: String,
    done: impl FnOnce(Plan, &mut App) + 'static,
    cx: &mut App,
) {
    let call = stores
        .connection
        .read(cx)
        .rpc()
        .call::<methods::ChannelsResolveLink>(&ChannelLinkRef { url });
    let stores = stores.clone();
    let asked = stores.accounts.read(cx).scope_key();
    let click = Click::new(cx);
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        cx.update(|cx| {
            if stores.accounts.read(cx).is_another(&asked) || !click.is_last(cx) {
                return;
            }
            let plan = match result {
                Ok(ChannelLinkTarget {
                    channel_id: Some(channel_id),
                    thread_id,
                }) => Plan::Open {
                    channel_id,
                    thread_id,
                },
                Ok(_) => Plan::Web,
                Err(e) if e.code == ErrorCode::NotFound => Plan::Unavailable,
                Err(e) if e.code == ErrorCode::SessionExpired => return,
                Err(e) => {
                    log::warn!("channels.resolveLink: {e}");
                    Plan::Web
                }
            };
            done(plan, cx);
        });
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::rc::Rc;

    use conduit_daemon::RpcError;

    use super::*;
    use crate::views::sheet::bench::{bench, switch_account};

    const LINK: &str = "/channels/c1?thread=m7";

    /// The core's answer decides: a channel with its thread, a refusal, or
    /// the browser. An answer that comes once another account is in charge
    /// does nothing, nor does one to a link another click has overtaken.
    #[gpui_kit::test]
    fn the_cores_answer_decides(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        let plans: Rc<RefCell<Vec<Plan>>> = Rc::default();
        let click = |vcx: &mut gpui_kit::VisualTestContext| {
            let plans = plans.clone();
            vcx.update(|_, cx| {
                resolve(
                    &stores,
                    LINK.into(),
                    move |plan, _| plans.borrow_mut().push(plan),
                    cx,
                )
            });
            vcx.run_until_parked();
        };
        let open = Plan::Open {
            channel_id: "c1".into(),
            thread_id: Some("m7".into()),
        };
        let target = ChannelLinkTarget {
            channel_id: Some("c1".into()),
            thread_id: Some("m7".into()),
        };
        daemon.returns::<methods::ChannelsResolveLink>(target);
        click(vcx);
        daemon.once::<methods::ChannelsResolveLink>(Ok(ChannelLinkTarget {
            channel_id: None,
            thread_id: None,
        }));
        click(vcx);
        daemon.once::<methods::ChannelsResolveLink>(Err(RpcError::new(ErrorCode::NotFound)));
        click(vcx);
        daemon.once::<methods::ChannelsResolveLink>(Err(RpcError::new(ErrorCode::ServerError)));
        click(vcx);
        daemon.once::<methods::ChannelsResolveLink>(Err(RpcError::new(ErrorCode::SessionExpired)));
        click(vcx);
        let said = vec![open, Plan::Web, Plan::Unavailable, Plan::Web];
        assert_eq!(*plans.borrow(), said);

        let held = daemon.hold::<methods::ChannelsResolveLink>();
        click(vcx);
        switch_account(&stores, vcx);
        held.release();
        vcx.run_until_parked();
        assert_eq!(*plans.borrow(), said, "the next account's screen is left");

        // A slow answer comes after a later link was clicked: one that goes
        // straight to the browser, a shared chat's, or another of these.
        vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
        daemon.returns::<methods::ChatsOpenShared>(
            serde_json::from_value(serde_json::json!({"outcome": "unknown"})).unwrap(),
        );
        for later in ["https://example.com/tides", "https://garden.example/s/abc"] {
            let held = daemon.hold_one::<methods::ChannelsResolveLink>(0);
            click(vcx);
            vcx.update(|_, cx| clicked(later, true, cx));
            held.release();
            vcx.run_until_parked();
            assert_eq!(*plans.borrow(), said, "{later} came later");
        }
        let held = daemon.hold_one::<methods::ChannelsResolveLink>(0);
        click(vcx);
        daemon.returns::<methods::ChannelsResolveLink>(ChannelLinkTarget {
            channel_id: Some("c2".into()),
            thread_id: None,
        });
        click(vcx);
        held.release();
        vcx.run_until_parked();
        let plans = plans.borrow();
        assert_eq!(plans.len(), said.len() + 1, "the last click wins");
        assert!(matches!(plans.last(), Some(Plan::Open { channel_id, .. }) if channel_id == "c2"));
    }

    /// A path alone to a chat is one on the account's server only in words that
    /// server holds.
    #[gpui_kit::test]
    fn a_short_link_to_a_chat_is_on_the_accounts_server(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
        daemon.returns::<methods::ChatsOpenShared>(
            serde_json::from_value(serde_json::json!({"outcome": "unknown"})).unwrap(),
        );
        let server = vcx.update(|_, cx| ServerOrigin::active(cx)).unwrap().url;
        for (held, link) in [
            (false, "/c/chat-9"),
            (true, "/c/chat-9"),
            (true, "/s/share-1"),
        ] {
            vcx.update(|_, cx| clicked(link, held, cx));
            vcx.run_until_parked();
        }
        let asked: Vec<_> = daemon
            .calls::<methods::ChatsOpenShared>()
            .iter()
            .map(|c| c["url"].as_str().unwrap().to_string())
            .collect();
        let on = |path| format!("{}{path}", server.trim_end_matches('/'));
        assert_eq!(asked, [on("/c/chat-9"), on("/s/share-1")]);
    }
}
