//! The sign-in proxy in front of the account's server asks for its sign-in
//! (`AuthSnapshot.proxyAsks`): the account stays signed in and its chats stay
//! open, a banner over them says so in the phone's words, and Sign In to Proxy
//! Again opens the proxy's page in its own window (`shell/sso.rs`). What waited
//! goes out once the proxy lets the app through: the daemon sees to that.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::views::kit::Button;
use conduit_daemon::RpcError;
use conduit_protocol::{AuthSnapshot, ExternalAuthCompletion, methods};
use gpui_kit::prelude::*;
use gpui_kit::{App, AsyncWindowContext, Context, Div, Entity, Task, WeakEntity, Window};

use crate::l10n::ActiveL10n as _;
use crate::shell::sheet::SheetSpec;
use crate::shell::sso::{SsoOutcome, proxy_sign_in, run_proxy_sso};
use crate::stores::Stores;
use crate::stores::rpc::Rpc;
use crate::views::status::notice_banner;
use crate::views::words;

/// What a sign-in at the proxy came to.
pub enum Renewal {
    /// The window was closed, or nobody waits for it any more.
    Cancelled,
    /// The proxy's window failed, or never opened: [`SsoOutcome::why`] says why.
    Failed(SsoOutcome),
    Answered(Box<Result<AuthSnapshot, RpcError>>),
}

/// Saves what the proxy's window `captured` into `account`, unless it is no
/// longer `wanted`: a sign-in there can take minutes. The daemon refuses it for
/// any other account.
pub async fn renew(
    captured: Task<SsoOutcome>,
    account: Option<String>,
    rpc: Rpc,
    wanted: impl FnOnce() -> bool,
) -> Renewal {
    let completion = match captured.await {
        SsoOutcome::Captured {
            origin,
            cookies,
            token,
        } => ExternalAuthCompletion {
            origin,
            cookies,
            token,
            account,
        },
        SsoOutcome::Cancelled => return Renewal::Cancelled,
        failed => return Renewal::Failed(failed),
    };
    if !wanted() {
        return Renewal::Cancelled;
    }
    let answer = rpc.call::<methods::AuthRenewProxy>(&completion).await;
    Renewal::Answered(Box::new(answer))
}

pub struct ProxySignInAgain {
    stores: Stores,
    /// The sign-in under way, and the account it is for.
    trying: Option<(u64, Option<String>)>,
    tries: u64,
    /// Why the last one didn't work.
    pub failed: Option<String>,
}

impl ProxySignInAgain {
    pub fn new(stores: Stores, cx: &mut Context<Self>) -> Self {
        cx.observe(&stores.session, |s: &mut Self, session, cx| {
            if !session.read(cx).proxy_asks(cx) {
                s.failed = None;
            }
            cx.notify();
        })
        .detach();
        cx.observe(&stores.accounts, |s: &mut Self, _, cx| {
            // Another account took over: that sign-in is not this one's.
            let account = s.account(cx);
            if s.trying.as_ref().is_some_and(|(_, of)| *of != account) {
                s.trying = None;
                s.failed = None;
                cx.notify();
            }
        })
        .detach();
        Self {
            stores,
            trying: None,
            tries: 0,
            failed: None,
        }
    }

    fn account(&self, cx: &App) -> Option<String> {
        let accounts = self.stores.accounts.read(cx);
        accounts.active().map(|a| a.id.clone())
    }

    fn running(&self, id: u64) -> bool {
        self.trying.as_ref().is_some_and(|(now, _)| *now == id)
    }

    /// Sign In to Proxy Again.
    pub fn sign_in(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.trying.is_some() {
            return;
        }
        let Some((name, url)) = self
            .stores
            .accounts
            .read(cx)
            .active()
            .map(|a| (a.connection.name.clone(), a.connection.url.clone()))
        else {
            return;
        };
        let title = cx.l10n().desktop_sso_window_title(&name);
        let captured = run_proxy_sso(&url, None, title, cx);
        self.follow(captured, window, cx);
    }

    fn follow(&mut self, captured: Task<SsoOutcome>, window: &mut Window, cx: &mut Context<Self>) {
        self.tries += 1;
        let id = self.tries;
        let account = self.account(cx);
        self.trying = Some((id, account.clone()));
        self.failed = None;
        cx.notify();
        let rpc = self.stores.connection.read(cx).rpc();
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let renewal = renew(captured, account, rpc, || {
                    this.update(cx, |s, _| s.running(id)).unwrap_or(false)
                })
                .await;
                let _ = this.update(cx, |s, cx| {
                    if s.running(id) {
                        s.settle(renewal, cx);
                    }
                });
            },
        )
        .detach();
    }

    fn settle(&mut self, renewal: Renewal, cx: &mut Context<Self>) {
        self.trying = None;
        cx.notify();
        let l10n = cx.l10n();
        let failed = l10n.desktop_proxy_sign_in_failed();
        let answer = match renewal {
            Renewal::Cancelled => return,
            Renewal::Failed(outcome) => {
                self.failed = Some(outcome.why(failed, l10n));
                return;
            }
            Renewal::Answered(answer) => *answer,
        };
        self.failed = match &answer {
            Ok(snapshot) if snapshot.is_authenticated && !snapshot.proxy_asks => None,
            Err(e) => Some(words::tailscale_always_refusal(e, l10n).unwrap_or(failed)),
            Ok(_) => Some(failed),
        };
        if let Ok(snapshot) = answer {
            self.stores
                .session
                .update(cx, |s, cx| s.adopt_auth(snapshot, cx));
        }
    }
}

/// The way through a proxy that asks for its sign-in.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Way {
    /// Its page, where the account signed in before.
    Again,
    /// Its page, for one put in front of the server since the account was added.
    First,
    /// A custom header, where its page has no window.
    Header,
}

impl Way {
    /// The one for the account in use.
    pub fn now(cx: &App) -> Self {
        let state = cx.try_global::<crate::AppState>();
        let auth = state.and_then(|s| s.stores.session.read(cx).auth.as_ref());
        Self::of(auth, cx)
    }

    fn of(auth: Option<&AuthSnapshot>, cx: &App) -> Self {
        if !proxy_sign_in::has_window(proxy_sign_in::os(cx)) {
            Self::Header
        } else if auth.is_none_or(|a| a.can_renew_proxy) {
            Self::Again
        } else {
            Self::First
        }
    }

    /// What is said while the proxy asks.
    pub fn asks(self, l10n: &crate::l10n::L10n) -> String {
        match self {
            Self::Again => l10n.proxy_sign_in_ended(),
            Self::First => l10n.proxy_auth_required(),
            Self::Header => l10n.desktop_proxy_needs_header(),
        }
    }

    /// The button beside it.
    pub fn button(self, l10n: &crate::l10n::L10n) -> String {
        match self {
            Self::Again => l10n.proxy_auth_sign_in_again(),
            Self::First => l10n.authenticate_through_proxy(),
            Self::Header => l10n.desktop_server_settings_ellipsis(),
        }
    }
}

/// Asks whether to go to the page of the proxy that a server's address leads to.
pub fn question(l10n: &crate::l10n::L10n) -> SheetSpec {
    SheetSpec::new(
        l10n.proxy_auth_required(),
        l10n.proxy_auth_required_description(),
        l10n.authenticate_through_proxy(),
        l10n.cancel(),
    )
}

/// Settings on the server of the account in use, whose addresses carry the
/// custom headers.
pub fn open_server_settings(cx: &mut App) {
    // Once the window the click was in is free again.
    cx.defer(|cx| {
        let Some(server) = cx.try_global::<crate::AppState>().and_then(|state| {
            let accounts = state.stores.accounts.read(cx);
            accounts.active().map(|a| a.server_id.clone())
        }) else {
            return;
        };
        crate::open_settings(Some(crate::views::settings::Tab::Accounts), cx);
        let Some((handle, view)) = cx.global::<crate::AppState>().settings_window.clone() else {
            return;
        };
        let _ = handle.update(cx, |_, window, cx| {
            view.update(cx, |v, cx| v.open_server(&server, window, cx));
        });
    });
}

/// Sign In to Proxy Again, asked for in a chat, Quick Ask's too: the main
/// window's, which says how it went: shown first where it was closed, or never
/// opened at a hidden start.
pub fn ask(cx: &mut App) {
    // Once the window the click was in is free again.
    cx.defer(|cx| {
        if !crate::desktop::main_visible(cx) {
            crate::desktop::show_main(cx);
        }
        let Some(state) = cx.try_global::<crate::AppState>() else {
            return;
        };
        let (Some(handle), Some(view)) = (state.main_window, state.main_view.clone()) else {
            return;
        };
        let _ = handle.update(cx, |_, window, cx| {
            let proxy = view.read(cx).proxy.clone();
            proxy.update(cx, |p, cx| p.sign_in(window, cx));
        });
    });
}

/// The banner over the main frame while the proxy asks.
pub fn banner(view: &Entity<ProxySignInAgain>, cx: &App) -> Option<Div> {
    let s = view.read(cx);
    if !s.stores.session.read(cx).proxy_asks(cx) {
        return None;
    }
    let l10n = cx.l10n();
    let way = Way::of(s.stores.session.read(cx).auth.as_ref(), cx);
    let (text, button) = if way == Way::Header {
        let button = Button::new("proxy-server-settings", way.button(l10n))
            .on_click(Rc::new(|_, _, cx| open_server_settings(cx)));
        (way.asks(l10n), button)
    } else {
        let busy = s.trying.is_some();
        let label = if busy {
            l10n.desktop_signing_in()
        } else {
            way.button(l10n)
        };
        let view = view.clone();
        let button = Button::new("proxy-sign-in-again", label)
            .disabled(busy)
            .on_click(Rc::new(move |_, window, cx| {
                view.update(cx, |s, cx| s.sign_in(window, cx))
            }));
        let text = s.failed.clone().unwrap_or_else(|| way.asks(l10n));
        (text, button)
    };
    Some(notice_banner(
        "proxy-sign-in-banner",
        icon(IconName::TriangleAlert, 14., cx.conduit().roles.warning),
        text.into(),
        Some(button.ghost().into_any_element()),
        cx,
    ))
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;

    use gpui_kit::TestAppContext;
    use serde_json::json;

    use super::*;
    use crate::keymap::KeyOs;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::stores::session::Route;

    fn snapshot(proxy_asks: bool) -> AuthSnapshot {
        serde_json::from_value(json!({
            "phase": "authenticated", "isAuthenticated": true, "hasToken": true,
            "isLoading": false, "canRenewProxy": true, "proxyAsks": proxy_asks,
        }))
        .unwrap()
    }

    fn captured() -> SsoOutcome {
        SsoOutcome::Captured {
            origin: "https://harbour.example".into(),
            cookies: BTreeMap::from([("proxy_session".into(), "invented".into())]),
            token: None,
        }
    }

    /// The proxy asking for its sign-in keeps the chats in the main window,
    /// under a banner that offers the sign-in; a try that fails says so and can
    /// be made again, and the banner goes with the one that works.
    #[gpui_kit::test]
    fn the_chats_stay_and_the_proxys_sign_in_is_offered(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon
            .returns::<methods::AuthStatus>(snapshot(true))
            .once::<methods::AuthRenewProxy>(Err(RpcError {
                code: conduit_protocol::ErrorCode::ConnectionFailed,
                args: Default::default(),
                debug_message: None,
                retryable: true,
            }))
            .once::<methods::AuthRenewProxy>(Ok(snapshot(false)));
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        let s = stores.clone();
        let (_, vcx) = cx.add_window_view(|_, _| gpui_kit::Empty);
        let view = vcx.update(|_, cx| cx.new(|cx| ProxySignInAgain::new(s, cx)));
        stores.session.update(vcx, |s, cx| {
            s.auth = Some(snapshot(true));
            cx.notify();
        });
        vcx.run_until_parked();
        let shows =
            |vcx: &mut gpui_kit::VisualTestContext| vcx.update(|_, cx| banner(&view, cx).is_some());
        assert_eq!(
            stores.session.read_with(vcx, |s, cx| s.route(cx)),
            Route::Main
        );
        assert!(shows(vcx));

        view.update_in(vcx, |v, window, cx| {
            v.follow(Task::ready(captured()), window, cx)
        });
        vcx.run_until_parked();
        assert!(shows(vcx));
        let failed = vcx.update(|_, cx| cx.l10n().desktop_proxy_sign_in_failed());
        assert_eq!(view.read_with(vcx, |v, _| v.failed.clone()), Some(failed));

        // A window that got no page says why.
        let l10n = vcx.update(|_, cx| cx.l10n().clone());
        for (ended, why) in [
            (
                SsoOutcome::ServersUnread,
                l10n.desktop_embed_servers_unread(),
            ),
            (
                SsoOutcome::NotLoaded,
                l10n.desktop_sign_in_page_not_loaded(),
            ),
            (
                SsoOutcome::Blocked("login.example".into()),
                l10n.desktop_sign_in_page_blocked("login.example"),
            ),
        ] {
            view.update_in(vcx, |v, window, cx| {
                v.follow(Task::ready(ended), window, cx)
            });
            vcx.run_until_parked();
            assert!(shows(vcx));
            assert_eq!(view.read_with(vcx, |v, _| v.failed.clone()), Some(why));
        }

        daemon.returns::<methods::AuthStatus>(snapshot(false));
        view.update_in(vcx, |v, window, cx| {
            v.follow(Task::ready(captured()), window, cx)
        });
        vcx.run_until_parked();
        assert!(!shows(vcx));
        let sent = daemon.calls::<methods::AuthRenewProxy>();
        assert_eq!(sent.len(), 2);
        assert_eq!(sent[1]["account"], "a");
    }

    /// Where the proxy's page has no window, no sign-in is offered: the banner
    /// and the Connection Issue page say what gets through, and lead to the
    /// server's settings, which carry it.
    #[gpui_kit::test]
    fn without_a_window_the_servers_settings_are_offered(cx: &mut TestAppContext) {
        use crate::views::connection_issue::ConnectionIssueView;
        use crate::views::settings::server_sheet::ServerSheet;

        struct Shown(Entity<ProxySignInAgain>, Entity<ConnectionIssueView>);
        impl Render for Shown {
            fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
                gpui_kit::div()
                    .children(banner(&self.0, cx))
                    .child(self.1.clone())
            }
        }

        let daemon = crate::views::main_window::chat_menu_tests::chats();
        daemon.returns::<methods::ServersAddressesList>(
            serde_json::from_value(json!({
                "serverId": "srv", "name": "Harbour", "removable": true,
                "addresses": [{"id": "e1", "url": "https://harbour.example", "inUse": true}],
            }))
            .unwrap(),
        );
        let (stores, _, vcx) =
            crate::views::main_window::chat_menu_tests::bench_on_a_chat(&daemon, cx);
        stores.session.update(vcx, |s, cx| {
            s.auth = Some(snapshot(true));
            cx.notify();
        });
        let mut cx = vcx.cx.clone();
        let s = stores.clone();
        let (_, vcx) = cx.add_window_view(move |window, cx| {
            let again = cx.new(|cx| ProxySignInAgain::new(s.clone(), cx));
            Shown(again, cx.new(|cx| ConnectionIssueView::new(s, window, cx)))
        });
        let l10n = vcx.update(|_, cx| cx.l10n().clone());
        let buttons = |vcx: &mut gpui_kit::VisualTestContext, label: &str| {
            let nodes = crate::views::test_nodes(vcx);
            let of = |(role, name): &&(String, String)| role == "Button" && name == label;
            nodes.iter().filter(of).count()
        };
        let sign_in = l10n.proxy_auth_sign_in_again();
        let settings = l10n.desktop_server_settings_ellipsis();
        assert_eq!((buttons(vcx, &sign_in), buttons(vcx, &settings)), (2, 0));
        // One put in front of the server since is no sign-in to make again.
        let renewable = |vcx: &mut gpui_kit::VisualTestContext, yes: bool| {
            stores.session.update(vcx, |s, cx| {
                s.auth.as_mut().unwrap().can_renew_proxy = yes;
                cx.notify();
            });
        };
        renewable(vcx, false);
        let authenticate = l10n.authenticate_through_proxy();
        let shown = (buttons(vcx, &sign_in), buttons(vcx, &authenticate));
        assert_eq!(shown, (0, 1));
        renewable(vcx, true);
        vcx.update(|_, cx| cx.set_global(proxy_sign_in::SignInOs(KeyOs::Linux)));
        assert_eq!((buttons(vcx, &sign_in), buttons(vcx, &settings)), (0, 2));

        vcx.update(|_, cx| open_server_settings(cx));
        vcx.run_until_parked();
        let sheet = vcx.update(|_, cx| crate::views::sheet::current::<ServerSheet>(cx));
        assert!(sheet.is_some(), "the server's sheet is open");
    }

    /// Quick Ask's card offers the sign-in too, and stays when the main window
    /// is closed or was never opened: the main window opens for it, and only
    /// where there is none.
    #[gpui_kit::test]
    fn the_sign_in_asked_for_elsewhere_opens_the_main_window(cx: &mut TestAppContext) {
        let daemon = crate::views::main_window::chat_menu_tests::chats();
        // No window of the proxy's opens.
        let _held = daemon.hold::<methods::TailscaleWebviewProxy>();
        let (_stores, first, vcx) =
            crate::views::main_window::chat_menu_tests::bench_on_a_chat(&daemon, cx);
        let asked = |cx: &mut TestAppContext| {
            cx.update(ask);
            cx.run_until_parked();
            cx.update(|cx| {
                assert!(crate::main_window_alive(cx), "no main window");
                let view = cx.global::<crate::AppState>().main_view.clone().unwrap();
                (view.entity_id(), view.read(cx).proxy.read(cx).tries)
            })
        };
        let mut cx = vcx.cx.clone();
        let cx = &mut cx;
        assert_eq!(asked(cx), (first.entity_id(), 1), "it was open");

        let close = |cx: &mut TestAppContext| {
            let handle = cx.update(|cx| cx.global::<crate::AppState>().main_window.unwrap());
            cx.update(|cx| handle.update(cx, |_, window, _| window.remove_window()))
                .unwrap();
            cx.run_until_parked();
            assert!(!cx.update(crate::main_window_alive));
        };
        close(cx);
        let (second, tries) = asked(cx);
        assert_ne!(second, first.entity_id());
        assert_eq!(tries, 1, "closed: the sign-in did not start");

        close(cx);
        cx.update(|cx| {
            let state = cx.global_mut::<crate::AppState>();
            state.main_window = None;
            state.main_view = None;
        });
        assert_eq!(asked(cx).1, 1, "never opened: the sign-in did not start");
    }
}
