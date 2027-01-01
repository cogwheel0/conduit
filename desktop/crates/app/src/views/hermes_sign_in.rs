//! Signing in at the Hermes in use: again, from where its ended sign-in shows
//! (an answer's card, the sidebar, a chat that can't be read), and for the
//! connection's own sheet.

use std::cell::Cell;
use std::rc::Rc;

use conduit_components::views::kit::Button;
use conduit_daemon::RpcError;
use conduit_protocol::{
    HermesConnectionDto, HermesConnections, HermesDashboardStart, HermesSignInRequest, NoParams,
    NoticeLevel, methods,
};
use gpui_kit::{App, AsyncApp, ElementId, Global, WeakEntity};

use crate::l10n::ActiveL10n as _;
use crate::shell::sso::attempt::{Attempt, InCharge};
use crate::shell::sso::{self, DashboardOutcome};
use crate::stores::Stores;
use crate::stores::chat::ChatStore;
use crate::stores::hermes_admin::{HermesAdminEvent, HermesAdminStore, Loaded, follow};
use crate::stores::navigation::Area;
use crate::stores::rpc::Rpc;
use crate::stores::toasts::Retry;
use crate::views::chat::rows::RowSink;
use crate::views::hermes_connection::Auth;
use crate::views::words;

/// Why nobody is signed in, in words; None where the sign-in was closed.
pub type Refused = Option<String>;

/// How the connection in use is signed in to from here. None where only its
/// settings help: a session token, headers a browser can't send, and the
/// dashboard's page, which has a window on the Mac alone.
pub fn way(admin: &HermesAdminStore) -> Option<Auth> {
    let c = admin.active()?;
    if c.mode != "desktop" || !c.access_header_names.is_empty() {
        return None;
    }
    match Auth::from_kind(&c.desktop_auth_kind) {
        Auth::Token => None,
        Auth::Dashboard if !cfg!(target_os = "macos") => None,
        way => Some(way),
    }
}

/// Hermes's own sign-in for `connection`, in the browser.
pub async fn browser(
    rpc: &Rpc,
    connection: Option<String>,
    cx: &mut AsyncApp,
) -> Result<(), Refused> {
    let request = HermesSignInRequest { connection };
    match rpc.call::<methods::HermesSignIn>(&request).await {
        Ok(_) => Ok(()),
        // Closed: nothing to say, as on a phone.
        Err(e) if e.code.as_str() == "rpc.cancelled" => Err(None),
        Err(e) => Err(Some(cx.update(|cx| browser_refusal(&e, cx)))),
    }
}

/// What to say of `e`, which kept the browser's sign-in from ending.
pub fn browser_refusal(e: &RpcError, cx: &App) -> String {
    let l = cx.l10n();
    match e.code.as_str() {
        "rpc.unauthorized" => l.desktop_hermes_test_unauthorized(),
        _ => words::connect_error(e, l),
    }
}

/// The dashboard's own sign-in for saved connection `id`, in use as
/// `connection`, in a window of the app's. Leaving `attempt` closes it.
pub async fn dashboard(
    rpc: &Rpc,
    id: String,
    connection: Option<String>,
    attempt: Attempt,
    cx: &mut AsyncApp,
) -> Result<(), Refused> {
    let start = HermesDashboardStart {
        id: id.clone(),
        connection: connection.clone(),
    };
    let plan = match rpc.call::<methods::HermesDashboardStart>(&start).await {
        Ok(plan) => plan,
        Err(e) => return Err(Some(cx.update(|cx| words::connect_error(&e, cx.l10n())))),
    };
    if !plan.supported {
        let said = cx.update(|cx| crate::l10n::dashboard_headers_unsupported(cx.l10n()));
        return Err(Some(said));
    }
    let rpc = rpc.clone();
    let page = cx.update(|cx| {
        let title = cx.l10n().desktop_hermes_dashboard_window_title();
        sso::run_hermes_dashboard(plan, id, connection, title, rpc, attempt, cx)
    });
    let outcome = page.await;
    cx.update(|cx| dashboard_ended(outcome, cx))
}

fn dashboard_ended(outcome: DashboardOutcome, cx: &App) -> Result<(), Refused> {
    let l = cx.l10n();
    Err(match outcome {
        DashboardOutcome::SignedIn(_) => return Ok(()),
        // Closed: nothing to say, as on a phone.
        DashboardOutcome::Cancelled => None,
        DashboardOutcome::TimedOut => Some(l.desktop_hermes_dashboard_timed_out()),
        DashboardOutcome::ServersUnread => Some(l.desktop_embed_servers_unread()),
        DashboardOutcome::Blocked(host) => Some(l.desktop_sign_in_page_blocked(&host)),
        DashboardOutcome::Failed(e) => {
            log::info!("hermes dashboard: {e}");
            Some(l.desktop_hermes_dashboard_failed())
        }
    })
}

/// The answer whose card asked to sign in again. Its message is sent once more
/// after that, as on the phones: it never reached Hermes.
pub struct Card {
    pub store: WeakEntity<ChatStore>,
    pub pane: RowSink,
    pub key: String,
}

impl Card {
    /// Not where the chat was left meanwhile, or the card is gone.
    fn send_again(self, cx: &mut App) {
        if !self.pane.has_open(&self.store, cx) {
            return;
        }
        let _ = self.store.update(cx, |s, cx| {
            if s.waits_for_hermes_sign_in(&self.key) {
                s.regenerate_whole(&self.key, None, cx);
            }
        });
    }
}

/// The dashboard's window open for [`again`], which the next one takes the place
/// of.
#[derive(Default)]
struct OpenDashboard(Attempt);

impl Global for OpenDashboard {}

/// Sign In Again: signs in to the connection in use, and reads what its ended
/// sign-in kept back. With `card`, sends that message again, if the sign-in was
/// for the connection still in use. Where somebody is signed in again already, no
/// sign-in opens for it. Opens the settings where [`way`] is none.
pub fn again(stores: &Stores, card: Option<Card>, cx: &mut App) {
    let admin = stores.hermes_admin.read(cx);
    let (Some(way), Some(id)) = (way(admin), admin.active().map(|c| c.id.clone())) else {
        return crate::open_settings(Some(crate::views::settings::Tab::Hermes), cx);
    };
    let (connection, opened) = (admin.connection(), admin.opened());
    let rpc = stores.connection.read(cx).rpc();
    let attempt = Attempt::default();
    if way == Auth::Dashboard {
        let last = std::mem::replace(&mut cx.default_global::<OpenDashboard>().0, attempt.clone());
        last.end(cx);
    }
    // Another account in charge leaves it.
    let mut in_charge = InCharge::new(stores.accounts.read(cx));
    let left = attempt.clone();
    let accounts = cx.observe(&stores.accounts, move |accounts, cx| {
        if in_charge.changed(accounts.read(cx)) {
            left.end(cx);
        }
    });
    let stores = stores.clone();
    cx.spawn(async move |cx: &mut AsyncApp| {
        let _accounts = accounts;
        let before = connections(&rpc).await;
        if attempt.ended() {
            return;
        }
        let signed_in = match way {
            _ if is_signed_in(before.as_ref(), &id) => Ok(()),
            Auth::Dashboard => dashboard(&rpc, id.clone(), connection, attempt.clone(), cx).await,
            _ => browser(&rpc, connection, cx).await,
        };
        let in_use = match signed_in {
            Ok(()) => connections(&rpc).await,
            Err(_) => None,
        };
        cx.update(|cx| {
            if attempt.ended() {
                return;
            }
            match signed_in {
                Ok(()) => {
                    signed_in_again(&stores, cx);
                    if let Some(card) = card
                        && is_in_use(in_use.as_ref(), &id)
                    {
                        card.send_again(cx);
                    }
                }
                Err(Some(why)) => follow::tell(&stores, &opened, NoticeLevel::Error, why, cx),
                Err(None) => {}
            }
        });
    })
    .detach();
}

/// What [`again`] is called: Sign In Again, or Open Settings where it can't be
/// done from here.
fn label(stores: &Stores, cx: &App) -> String {
    let l = cx.l10n();
    match way(stores.hermes_admin.read(cx)) {
        Some(_) => l.hermes_gateway_sign_in_again(),
        None => l.open_settings(),
    }
}

pub fn button(id: impl Into<ElementId>, stores: &Stores, cx: &App) -> Button {
    let label = label(stores, cx);
    let stores = stores.clone();
    Button::new(id, label).on_click(Rc::new(move |_, _, cx| again(&stores, None, cx)))
}

/// Says that what somebody asked for needs the sign-in, and offers it.
pub fn tell(stores: &Stores, cx: &mut App) {
    let (words, label) = (cx.l10n().hermes_error_gateway_sign_in(), label(stores, cx));
    let run = Retry::new({
        let stores = stores.clone();
        move |cx| again(&stores, None, cx)
    });
    stores.toasts.update(cx, |t, cx| {
        t.show_with_action(
            NoticeLevel::Warning,
            words,
            label,
            run,
            "hermes-sign-in",
            cx,
        )
    });
}

async fn connections(rpc: &Rpc) -> Option<HermesConnections> {
    rpc.call::<methods::HermesConnectionsList>(&NoParams)
        .await
        .ok()
}

/// Whether connection `id` is in use and has a sign-in Hermes hasn't refused.
fn is_signed_in(connections: Option<&HermesConnections>, id: &str) -> bool {
    is_in_use(connections, id)
        && connections.is_some_and(|list| {
            let signed_in = |c: &HermesConnectionDto| match Auth::from_kind(&c.desktop_auth_kind) {
                Auth::Native => c.desktop_signed_in,
                Auth::Dashboard => c.dashboard_signed_in,
                Auth::Token => false,
            };
            list.connections.iter().any(|c| c.id == id && signed_in(c))
        })
}

fn is_in_use(connections: Option<&HermesConnections>, id: &str) -> bool {
    connections.is_some_and(|c| c.enabled && c.active_id.as_deref() == Some(id))
}

/// Whether one of Hermes's lists says that the sign-in there has ended.
pub fn has_ended(stores: &Stores, cx: &App) -> bool {
    let areas = stores.areas.read(cx);
    areas.hermes_signed_out && areas.failed.contains(&Area::Hermes)
        || stores.hermes_rooms.read(cx).signed_out()
}

/// Hermes's lists say that the sign-in there has ended, or that it holds again:
/// what Settings shows of the connection is read again. So is the connection,
/// whose sign-in may be why, once Hermes can't be reached.
pub fn wire(stores: &Stores, cx: &mut App) {
    fn follow(stores: &Stores, was: &Cell<bool>, cx: &mut App) {
        let now = has_ended(stores, cx);
        if was.replace(now) == now {
            return;
        }
        // With its sign-in gone, the store reads its status again as well.
        stores
            .hermes_admin
            .update(cx, |a, cx| a.refresh_connections(cx));
    }
    let was = Rc::new(Cell::new(false));
    let (s, w) = (stores.clone(), was.clone());
    cx.observe(&stores.areas, move |_, cx| follow(&s, &w, cx))
        .detach();
    let s = stores.clone();
    cx.observe(&stores.hermes_rooms, move |_, cx| follow(&s, &was, cx))
        .detach();
    let mut answered = 0;
    cx.observe(&stores.hermes_admin, move |admin, cx| {
        admin.update(cx, |a, cx| {
            let away = matches!(&a.status, Some(Loaded::Ready(s)) if s.configured && !s.reachable);
            if std::mem::replace(&mut answered, a.status_answers) != a.status_answers && away {
                a.refresh_connections(cx);
            }
        });
    })
    .detach();
}

/// Somebody signed in at Hermes: what could not be read is read again.
pub fn signed_in_again(stores: &Stores, cx: &mut App) {
    stores.hermes_admin.update(cx, |a, cx| {
        a.refresh_connections(cx);
        cx.emit(HermesAdminEvent::SignedIn);
    });
    stores.read_hermes_again(cx);
    stores
        .hermes_rooms
        .update(cx, |h, cx| h.read_failed_room_again(cx));
}

#[cfg(test)]
mod tests;
