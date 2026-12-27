//! A LibreChat server's sheet on Settings: its address, and whether inbuilt
//! Tailscale carries it, for every account on it.
//!
//! A routing picked is sent at once (`librechat.setRouting`): conduitd checks
//! that the server answers that way before it saves it. Meanwhile the row
//! shows the pick and waits; a refusal says why and shows what is saved. An
//! answer still being written is asked about before it is stopped.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::{Button, heading, settings_row};
use conduit_components::views::settings::form_section;
use conduit_protocol::{
    LibreChatAccountSummary, LibreChatSetRouting, LibreChatSetRoutingOutcome, methods,
};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, AsyncWindowContext, Context, Entity, FontWeight, SharedString, Subscription,
    WeakEntity, Window, div, px,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::views::forms::form_error;
use crate::views::settings::tailscale::server_routing_row;
use crate::views::sheet::{self, SheetBody};
use crate::views::{privacy, words};

/// The sheet's width.
const WIDTH: f32 = 520.;

/// The sheet asking before another routing stops the reply that arrives.
fn reply_spec(l10n: &L10n) -> SheetSpec {
    SheetSpec::new(
        l10n.accounts_reply_in_progress_title(),
        l10n.libre_chat_connection_change_stops_reply(),
        l10n.accounts_address_change_anyway(),
        l10n.cancel(),
    )
    .destructive()
}

pub struct LibreChatServerSheet {
    stores: Stores,
    account_id: String,
    /// The account as last listed: shown while the list is read again (a new
    /// daemon session).
    listed: Option<LibreChatAccountSummary>,
    /// The routing being checked.
    pub checking: Option<String>,
    /// Why the last pick was not saved.
    pub error: Option<String>,
    _accounts: Subscription,
}

/// Opens the sheet of the server LibreChat account `account_id` is on, over
/// `window` (Settings). None when another sheet is down.
pub fn open(
    stores: &Stores,
    account_id: &str,
    window: &mut Window,
    cx: &mut App,
) -> Option<Entity<LibreChatServerSheet>> {
    let stores = stores.clone();
    let account_id = account_id.to_string();
    sheet::open(window, WIDTH, cx, move |_, cx| {
        LibreChatServerSheet::new(stores, account_id, cx)
    })
}

fn listed(stores: &Stores, id: &str, cx: &App) -> Option<LibreChatAccountSummary> {
    let mut accounts = stores.accounts.read(cx).libre_chat_accounts().iter();
    accounts.find(|a| a.id == id).cloned()
}

impl LibreChatServerSheet {
    pub fn new(stores: Stores, account_id: String, cx: &mut Context<Self>) -> Self {
        // Its account signed out of elsewhere: there is nothing to set. Not
        // while the list is only being read again.
        let accounts = cx.observe(&stores.accounts, |this: &mut Self, accounts, cx| {
            if accounts.read(cx).list.is_some() {
                this.listed = listed(&this.stores, &this.account_id, cx);
                if this.listed.is_none() {
                    sheet::dismiss(cx);
                }
            }
            cx.notify();
        });
        Self {
            listed: listed(&stores, &account_id, cx),
            stores,
            account_id,
            checking: None,
            error: None,
            _accounts: accounts,
        }
    }

    /// The routing the row shows: the one being checked, else the saved one.
    pub fn shown(&self) -> String {
        self.checking
            .clone()
            .or_else(|| self.listed.as_ref().map(|a| a.tailscale_routing.clone()))
            .unwrap_or_else(|| "auto".into())
    }

    pub fn pick(&mut self, routing: String, window: &mut Window, cx: &mut Context<Self>) {
        if self.checking.is_some() || routing == self.shown() {
            return;
        }
        self.checking = Some(routing.clone());
        self.error = None;
        cx.notify();
        let rpc = self.stores.connection.read(cx).rpc();
        let account_id = self.account_id.clone();
        let set = move |force| {
            rpc.call::<methods::LibrechatSetRouting>(&LibreChatSetRouting {
                account_id: account_id.clone(),
                tailscale_routing: routing.clone(),
                force,
            })
        };
        let call = set(false);
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let mut result = call.await;
                if matches!(&result, Ok(r) if r.outcome == LibreChatSetRoutingOutcome::BlockedByActiveReply)
                {
                    let Ok(ask) = cx.update(|window, cx| {
                        let spec = reply_spec(cx.l10n());
                        present_sheet(window, spec, cx)
                    }) else {
                        return;
                    };
                    if !ask.await {
                        // The list that came with the question is old by now.
                        let _ = this.update(cx, |s, cx| {
                            s.checking = None;
                            cx.notify();
                        });
                        return;
                    }
                    result = set(true).await;
                }
                let _ = this.update(cx, |s, cx| {
                    s.checking = None;
                    let l10n = cx.l10n().clone();
                    match result {
                        Ok(answer) => {
                            s.error = match answer.outcome {
                                LibreChatSetRoutingOutcome::Unreachable => {
                                    Some(l10n.libre_chat_routing_not_saved_unreachable())
                                }
                                LibreChatSetRoutingOutcome::NotLibreChat => {
                                    Some(l10n.libre_chat_routing_not_saved_not_libre_chat())
                                }
                                _ => None,
                            };
                            // Read once more: a change since conduitd made
                            // the answer may have been told, and read, before
                            // it came.
                            s.stores.accounts.update(cx, |a, cx| {
                                if a.adopt(answer.accounts, cx) {
                                    a.refresh(cx);
                                }
                            });
                        }
                        Err(e) => {
                            log::warn!("librechat.setRouting: {e}");
                            s.error = Some(
                                words::tailscale_always_not_saved(&e, &l10n)
                                    .unwrap_or_else(|| l10n.error_message()),
                            );
                        }
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }
}

impl SheetBody for LibreChatServerSheet {
    fn cancel(&mut self, _: &mut Window, cx: &mut Context<Self>) {
        if self.checking.is_none() {
            sheet::dismiss(cx);
        }
    }

    fn label(&self, cx: &App) -> SharedString {
        let title = self.listed.as_ref().map_or("", |a| a.title.as_str());
        privacy::host(title, cx).into()
    }

    fn busy(&self, _: &App) -> bool {
        self.checking.is_some()
    }

    fn footer(&mut self, _: &mut Window, cx: &mut Context<Self>) -> Option<AnyElement> {
        let this = cx.entity().downgrade();
        let done = Button::new("librechat-server-done", cx.l10n().done())
            .primary()
            .disabled(self.checking.is_some())
            .on_click(Rc::new(move |_, window, cx| {
                let _ = this.update(cx, |s, cx| s.cancel(window, cx));
            }));
        Some(
            div()
                .w_full()
                .flex()
                .items_center()
                .child(div().flex_1())
                .child(done)
                .into_any_element(),
        )
    }
}

impl Render for LibreChatServerSheet {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let l10n = cx.l10n().clone();
        let account = self.listed.clone();
        let (title, address) = account.map(|a| (a.title, a.base_url)).unwrap_or_default();
        let this = cx.entity().downgrade();
        let shown = self.shown();
        let routing = server_routing_row(
            "librechat-tailscale-routing",
            &shown,
            self.checking.is_some(),
            Rc::new(move |routing, window, cx| {
                let _ = this.update(cx, |s, cx| s.pick(routing, window, cx));
            }),
            cx,
        );
        let address = settings_row(
            Some(IconName::Link),
            l10n.desktop_server_address(),
            None,
            div()
                .text_size(px(t.metrics.control))
                .text_color(t.roles.text_subtle)
                .child(privacy::host(&address, cx)),
            cx,
        )
        .into_any_element();
        div()
            .p(px(20.))
            .flex()
            .flex_col()
            .gap(px(14.))
            .child(heading(
                "librechat-server-title",
                privacy::host(&title, cx),
                1,
                t.metrics.control + 3.,
                FontWeight::SEMIBOLD,
                t.roles.text,
            ))
            .child(form_section("", None, vec![address, routing], cx))
            .when_some(self.error.clone(), |d, e| {
                d.child(form_error("librechat-server-error", e, cx))
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::views::sheet::bench::bench;
    use conduit_daemon::RpcError;
    use conduit_protocol::{AccountList, ErrorCode, LibreChatSetRoutingResult};
    use gpui_kit::{TestAppContext, VisualTestContext};

    fn accounts(routing: &str) -> AccountList {
        let mut list = AccountList::default();
        for name in ["wren", "finch"] {
            list.libre_chat_accounts.push(
                serde_json::from_value(serde_json::json!({
                    "id": format!("librechat:{name}"),
                    "baseUrl": "https://reef.example.org",
                    "title": "Reef",
                    "tailscaleRouting": routing,
                }))
                .unwrap(),
            );
        }
        list
    }

    fn answers(daemon: &FakeDaemon, outcome: LibreChatSetRoutingOutcome, routing: &str) {
        daemon.returns::<methods::LibrechatSetRouting>(LibreChatSetRoutingResult {
            outcome,
            accounts: accounts(routing),
        });
    }

    fn sheet<'a>(
        stores: &Stores,
        vcx: &'a mut VisualTestContext,
    ) -> (Entity<LibreChatServerSheet>, &'a mut VisualTestContext) {
        stores
            .accounts
            .update(vcx, |a, cx| a.adopt(accounts("auto"), cx));
        let stores = stores.clone();
        let view = vcx.update(|_, cx| {
            cx.new(|cx| LibreChatServerSheet::new(stores, "librechat:wren".into(), cx))
        });
        (view, vcx)
    }

    #[gpui_kit::test]
    fn a_pick_shows_while_it_is_checked_and_a_refusal_goes_back(cx: &mut TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        let (view, vcx) = sheet(&stores, vcx);
        answers(&daemon, LibreChatSetRoutingOutcome::Saved, "never");
        let held = daemon.hold::<methods::LibrechatSetRouting>();
        view.update_in(vcx, |s, window, cx| s.pick("never".into(), window, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.shown(), "never");
            assert!(s.busy(cx), "it closes before the answer");
        });
        held.release();
        vcx.run_until_parked();
        view.read_with(vcx, |s, cx| {
            assert_eq!(s.shown(), "never");
            assert!(!s.busy(cx) && s.error.is_none());
        });

        // It speaks of the change: the row shows the saved routing again.
        let l10n = vcx.update(|_, cx| cx.l10n().clone());
        for (reason, said) in [
            ("off", l10n.tailscale_always_not_saved_not_connected()),
            ("notInBuild", l10n.tailscale_always_not_saved_not_in_build()),
            ("noRoute", l10n.tailscale_always_not_saved_no_route()),
        ] {
            daemon.once::<methods::LibrechatSetRouting>(Err(RpcError {
                code: ErrorCode::TailscaleNotConnected,
                args: [("routing", "always"), ("reason", reason)]
                    .map(|(k, v)| (k.to_string(), v.to_string()))
                    .into(),
                debug_message: None,
                retryable: true,
            }));
            view.update_in(vcx, |s, window, cx| s.pick("always".into(), window, cx));
            vcx.run_until_parked();
            view.read_with(vcx, |s, _| {
                assert_eq!(s.shown(), "never", "shown as saved, which it is not");
                assert_eq!(s.error, Some(said), "{reason}");
            });
        }

        for (outcome, said) in [
            (
                LibreChatSetRoutingOutcome::Unreachable,
                l10n.libre_chat_routing_not_saved_unreachable(),
            ),
            (
                LibreChatSetRoutingOutcome::NotLibreChat,
                l10n.libre_chat_routing_not_saved_not_libre_chat(),
            ),
        ] {
            answers(&daemon, outcome, "never");
            view.update_in(vcx, |s, window, cx| s.pick("auto".into(), window, cx));
            vcx.run_until_parked();
            view.read_with(vcx, |s, _| {
                assert_eq!(s.shown(), "never");
                assert_eq!(s.error, Some(said));
            });
        }
    }

    /// The accounts of the answer can be older than those here: an account
    /// removed meanwhile doesn't come back with them.
    #[gpui_kit::test]
    fn an_account_removed_meanwhile_stays_away(cx: &mut TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        let (view, vcx) = sheet(&stores, vcx);
        answers(&daemon, LibreChatSetRoutingOutcome::Saved, "never");
        let mut without = accounts("never");
        without
            .libre_chat_accounts
            .retain(|a| a.id != "librechat:finch");
        daemon.returns::<methods::AccountsList>(without);
        view.update_in(vcx, |s, window, cx| s.pick("never".into(), window, cx));
        vcx.run_until_parked();
        stores.accounts.read_with(vcx, |a, _| {
            let left: Vec<&str> = a
                .libre_chat_accounts()
                .iter()
                .map(|a| a.id.as_str())
                .collect();
            assert_eq!(left, ["librechat:wren"]);
        });
    }

    /// A new daemon session reads the accounts again: the sheet stays, as it
    /// was, until the list says its account is gone.
    #[gpui_kit::test]
    fn it_closes_for_a_removed_account_not_for_an_unread_list(cx: &mut TestAppContext) {
        let (_, stores, vcx) = bench(cx);
        stores
            .accounts
            .update(vcx, |a, cx| a.adopt(accounts("never"), cx));
        let s = stores.clone();
        vcx.update(|window, cx| open(&s, "librechat:wren", window, cx));
        vcx.run_until_parked();
        stores.accounts.update(vcx, |a, cx| a.reset(cx));
        vcx.run_until_parked();
        let sheet = vcx
            .update(|_, cx| sheet::current::<LibreChatServerSheet>(cx))
            .expect("it closed while the list was read again");
        sheet.read_with(vcx, |s, _| assert_eq!(s.shown(), "never"));

        let mut without = accounts("never");
        without
            .libre_chat_accounts
            .retain(|a| a.id != "librechat:wren");
        stores.accounts.update(vcx, |a, cx| a.adopt(without, cx));
        vcx.run_until_parked();
        assert!(!vcx.update(|_, cx| sheet::is_open(cx)));
    }

    #[gpui_kit::test]
    fn an_answer_being_written_is_stopped_only_once_agreed(cx: &mut TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        let (view, vcx) = sheet(&stores, vcx);
        for (agreed, calls) in [(false, vec![false]), (true, vec![false, false, true])] {
            vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(agreed))));
            answers(
                &daemon,
                LibreChatSetRoutingOutcome::BlockedByActiveReply,
                "always",
            );
            view.update_in(vcx, |s, window, cx| s.pick("never".into(), window, cx));
            vcx.run_until_parked();
            let forced: Vec<bool> = daemon
                .calls::<methods::LibrechatSetRouting>()
                .iter()
                .map(|c| c["force"].as_bool().unwrap_or_default())
                .collect();
            assert_eq!(forced, calls);
            // Cancel takes nothing over: the list that came with the
            // question may be older than the one here.
            if !agreed {
                view.read_with(vcx, |s, cx| {
                    assert_eq!(s.shown(), "auto");
                    assert!(!s.busy(cx));
                });
            }
        }
    }

    #[gpui_kit::test]
    fn server_settings_opens_a_libre_chat_server_by_its_account(cx: &mut TestAppContext) {
        let (_, stores, vcx) = bench(cx);
        let (_, vcx) = sheet(&stores, vcx);
        stores.accounts.read_with(vcx, |a, _| {
            assert!(a.is_libre_chat("librechat:wren") && !a.is_libre_chat("a"));
            let (_, target) = a.named("librechat:wren").unwrap();
            assert_eq!(target, "librechat:wren");
            assert!(a.named("gone").is_none());
        });
    }
}
