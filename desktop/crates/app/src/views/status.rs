//! The designed connection states: a centred status card in the first-run
//! frame (connecting, core starting, failed with Retry, unreadable data with
//! Reset local data, the keychain's question before conduitd starts, no
//! keyring on Linux with Retry and the key file, version mismatch), and the
//! reconnect banner shown over content that is already routed.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::announce::{Priority, live_text};
use conduit_components::assets::{IconName, brand_tile, icon};
use conduit_components::theme::{mono_font, with_alpha};
use conduit_components::views::kit::{Button, ClickHandler, IconButton, heading};
use conduit_components::views::onboarding::first_run_frame;
use conduit_components::views::overlays::card_marker;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Context, Div, Entity, FontWeight, Role, SharedString, Stateful, Subscription,
    div, px, relative,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::stores::connection::{ConnectionStore, Diagnostics, KeychainFailure, Status};
use crate::stores::session::SessionStore;
use crate::views::talks_to::TalksTo;

/// What Send waits for, if for anything of the connection: that there is one, and that
/// the core that came back says whose page the window shows. A message to something on
/// this computer waits for no network.
pub fn send_waits_for(stores: &Stores, to: TalksTo, cx: &App) -> Option<Status> {
    let connection = stores.connection.read(cx);
    let no_network = connection.online() == Some(false) && to != TalksTo::Here;
    if !connection.is_connected() || no_network {
        return Some(connection.status(true, None));
    }
    let coming_back = stores.session.read(cx).is_coming_back(cx);
    coming_back.then_some(Status::CoreStarting)
}

/// Runs `sync` as the core starts to come back, and as it is there ([`send_waits_for`]).
pub fn on_coming_back<V: 'static>(
    stores: &Stores,
    cx: &mut Context<V>,
    sync: fn(&mut V, &mut Context<V>),
) -> Subscription {
    // One made meanwhile has seen the start.
    let mut before = stores.session.read(cx).is_coming_back(cx);
    cx.observe(&stores.session, move |this, session, cx| {
        let now = session.read(cx).is_coming_back(cx);
        if std::mem::replace(&mut before, now) != now {
            sync(this, cx);
        }
    })
}

/// The word beside the composer's Send while it can't send: the state the
/// window's banner shows for the same connection ("Reconnecting…",
/// "Starting Conduit…"), so the two never disagree, else "Offline" (no
/// network, or the helper out of reach with no banner of its own).
pub fn send_state(status: &Status, l10n: &L10n) -> String {
    match status {
        Status::Reconnecting { .. } => l10n.desktop_core_reconnecting(),
        Status::Connecting | Status::CoreStarting => l10n.desktop_core_connecting(),
        _ => l10n.desktop_send_offline(),
    }
}

/// Why Send waits, for its tooltip while it is dimmed: the main window
/// shows the state once (the toolbar's pill), so the button only explains
/// itself.
pub fn send_waits(status: &Status, l10n: &L10n) -> String {
    match status {
        Status::Reconnecting { .. } => l10n.desktop_send_waits_reconnecting(),
        Status::Connecting | Status::CoreStarting => l10n.desktop_send_waits_starting(),
        _ => l10n.desktop_send_waits_offline(),
    }
}

/// The keychain card's title and body: its own for a key that is gone.
pub fn keychain_card_text(missing: bool, l10n: &L10n) -> (String, String) {
    if missing {
        (
            l10n.desktop_keychain_missing_title(),
            l10n.desktop_keychain_missing_body(),
        )
    } else {
        (
            l10n.desktop_keychain_prompt_title(),
            l10n.desktop_keychain_prompt_body(),
        )
    }
}

/// Whether the keychain card offers Continue: not for a key that is gone,
/// nor after Start Fresh moved the profile aside (Continue would open an
/// empty one at its place).
pub fn keychain_card_offers_continue(status: &Status) -> bool {
    matches!(
        status,
        Status::KeychainPrompt {
            moved: false,
            missing: false,
            ..
        }
    )
}

/// The keychain card's line for the choice that failed.
pub fn keychain_failure_line(failure: KeychainFailure, l10n: &L10n) -> String {
    match failure {
        KeychainFailure::NoKey => l10n.desktop_keychain_prompt_failed(),
        KeychainFailure::Move => l10n.desktop_reset_failed(),
        KeychainFailure::NewKey => l10n.desktop_keychain_prompt_fresh_failed(),
    }
}

fn handler(f: impl Fn(&mut App) + 'static) -> ClickHandler {
    Rc::new(move |_, _, cx| f(cx))
}

/// The full-window status card for `status`.
pub fn status_screen(status: &Status, store: &Entity<ConnectionStore>, cx: &App) -> Div {
    let l10n = cx.l10n().clone();
    let t = cx.conduit().clone();
    let r = t.roles;
    let conn = store.read(cx);

    let (title, body, busy, tone): (
        SharedString,
        Option<SharedString>,
        bool,
        Option<gpui_kit::Hsla>,
    ) = match status {
        Status::Connecting => (l10n.desktop_core_connecting().into(), None, true, None),
        Status::CoreStarting | Status::Connected => {
            (l10n.desktop_core_opening_data().into(), None, true, None)
        }
        Status::Reconnecting { .. } => (l10n.desktop_core_reconnecting().into(), None, true, None),
        Status::Failed { .. } => (
            l10n.desktop_core_unavailable().into(),
            Some(l10n.desktop_core_failed_hint().into()),
            false,
            Some(r.danger),
        ),
        Status::StoreUnreadable => (
            l10n.desktop_store_unreadable_title().into(),
            Some(
                crate::l10n::mac_or_pc(
                    l10n.desktop_store_unreadable_body(),
                    l10n.desktop_store_unreadable_body_pc(),
                )
                .into(),
            ),
            false,
            Some(r.danger),
        ),
        Status::NoSecretStore { .. } => (
            l10n.desktop_no_secret_service_title().into(),
            Some(l10n.desktop_no_secret_service_body().into()),
            false,
            Some(r.text_subtle),
        ),
        Status::KeychainPrompt { busy, missing, .. } => {
            let (title, body) = keychain_card_text(*missing, &l10n);
            (title.into(), Some(body.into()), *busy, Some(r.text_subtle))
        }
        Status::VersionMismatch { .. } => (
            l10n.desktop_core_version_mismatch().into(),
            None,
            false,
            Some(r.danger),
        ),
    };
    let detail: Option<SharedString> = match status {
        Status::Failed { detail } | Status::NoSecretStore { detail } => Some(detail.clone().into()),
        Status::VersionMismatch { daemon, app } => {
            Some(format!("conduitd {daemon} · app {app}").into())
        }
        _ => None,
    };

    let mut buttons: Vec<AnyElement> = vec![];
    let logs = conn.paths().logs.clone();
    let show_logs = Button::new("status-logs", l10n.desktop_show_logs())
        .icon(IconName::FolderOpen)
        .on_click(handler(move |cx| cx.reveal_path(&logs)));
    let retry = {
        let s = store.clone();
        Button::new("status-retry", l10n.retry())
            .primary()
            .icon(IconName::RotateCcw)
            .on_click(handler(move |cx| {
                if s.update(cx, |s, cx| s.retry(cx))
                    && let Some(state) = cx.try_global::<crate::AppState>()
                {
                    let session = state.stores.session.clone();
                    session.update(cx, |s, cx| s.refresh(cx));
                }
            }))
    };
    match status {
        Status::Failed { .. } => {
            buttons.push(retry.into_any_element());
            buttons.push(show_logs.into_any_element());
        }
        Status::NoSecretStore { .. } => {
            buttons.push(retry.into_any_element());
            let s = store.clone();
            buttons.push(
                Button::new("status-use-key-file", l10n.desktop_use_key_file())
                    .icon(IconName::KeyRound)
                    .on_click(Rc::new(move |_, window, cx| {
                        choose_key_file(&s, window, cx)
                    }))
                    .into_any_element(),
            );
        }
        Status::StoreUnreadable => {
            let s = store.clone();
            buttons.push(
                Button::new("status-reset", l10n.desktop_reset_local_data())
                    .primary()
                    .on_click(handler(move |cx| {
                        s.update(cx, |s, cx| s.reset_local_data(cx))
                    }))
                    .into_any_element(),
            );
            buttons.push(show_logs.into_any_element());
        }
        Status::KeychainPrompt { busy, .. } => {
            let offers_continue = keychain_card_offers_continue(status);
            if offers_continue {
                let s = store.clone();
                buttons.push(
                    Button::new("status-keychain-continue", l10n.continue_action())
                        .primary()
                        .disabled(*busy)
                        .on_click(handler(move |cx| {
                            s.update(cx, |s, cx| s.keychain_continue(cx))
                        }))
                        .into_any_element(),
                );
            }
            let s = store.clone();
            let start_fresh = Button::new(
                "status-keychain-start-fresh",
                l10n.desktop_keychain_prompt_start_fresh(),
            )
            .disabled(*busy)
            .on_click(handler(move |cx| {
                s.update(cx, |s, cx| s.keychain_start_fresh(cx))
            }));
            buttons.push(
                if offers_continue {
                    start_fresh
                } else {
                    start_fresh.primary()
                }
                .into_any_element(),
            );
            // Start Fresh's failures say why in the log.
            if matches!(
                status,
                Status::KeychainPrompt {
                    busy: false,
                    failure: Some(KeychainFailure::Move | KeychainFailure::NewKey),
                    ..
                }
            ) {
                buttons.push(show_logs.into_any_element());
            }
        }
        Status::VersionMismatch { .. } => {
            buttons.push(show_logs.into_any_element());
            buttons.push(
                Button::new("status-quit", l10n.desktop_menu_quit())
                    .on_click(handler(|cx| cx.defer(super::quitting::quit)))
                    .into_any_element(),
            );
        }
        _ => {}
    }
    // A fixed sentence; the system's reason is in the log (and Show Logs is
    // beside it).
    let keychain_card = matches!(status, Status::KeychainPrompt { .. });
    let reset_error = conn
        .reset_error
        .as_ref()
        .filter(|_| !keychain_card)
        .map(|_| SharedString::from(l10n.desktop_reset_failed()));
    // Spoken as the card comes back, again after each failed choice: the
    // profile that would not move, or the key macOS did not give.
    let keychain_failed = match status {
        Status::KeychainPrompt {
            busy: false,
            failures,
            failure: Some(failure),
            ..
        } => Some((
            SharedString::from(keychain_failure_line(*failure, &l10n)),
            *failures,
        )),
        _ => None,
    };

    let mark = brand_tile(56., 14., &r);

    let card = div()
        .id("connection-status")
        .role(Role::Status)
        .aria_label(title.clone())
        .flex()
        .flex_col()
        .items_center()
        .gap(px(14.))
        .child(mark)
        .child(
            div()
                .flex()
                .items_center()
                .gap(px(8.))
                .when_some(tone, |d, c| d.child(icon(IconName::CircleAlert, 18., c)))
                .child(heading(
                    "status-title",
                    title,
                    1,
                    20.,
                    FontWeight::SEMIBOLD,
                    r.text,
                )),
        )
        .when(busy, |d| {
            d.child(gpui_kit::component::spinner::Spinner::new().color(r.text_subtle))
        })
        .when_some(body, |d, b| {
            d.child(
                div()
                    .text_size(px(t.metrics.control + 1.))
                    .line_height(relative(1.45))
                    .text_color(r.text_subtle)
                    .text_center()
                    .child(b),
            )
        })
        .when_some(detail, |d, text| {
            d.child(
                div()
                    .id("status-detail")
                    .role(Role::Note)
                    .aria_label(text.clone())
                    .max_w_full()
                    .px(px(10.))
                    .py(px(6.))
                    .rounded(t.control_radius())
                    .bg(with_alpha(r.text, if t.dark { 0.08 } else { 0.05 }))
                    .font_family(mono_font())
                    .text_size(px(t.metrics.small))
                    .text_color(r.text_subtle)
                    .child(text),
            )
        })
        .when_some(reset_error, |d, e| {
            d.child(
                div()
                    .text_size(px(t.metrics.small))
                    .text_color(r.danger)
                    .child(e),
            )
        })
        .when_some(keychain_failed, |d, (e, failures)| {
            d.child(
                div()
                    .id("status-keychain-failed")
                    .role(Role::Alert)
                    .aria_label(e.clone())
                    .text_size(px(t.metrics.small))
                    .text_color(r.danger)
                    .text_center()
                    .child(e.clone())
                    .child(live_text("live", Some(e), Priority::High).attempt(u64::from(failures))),
            )
        })
        .when(!buttons.is_empty(), |d| {
            d.child(div().pt(px(6.)).flex().gap(px(10.)).children(buttons))
        });
    first_run_frame(card, cx)
}

/// "Use a Key File…": the warning first; its confirm keeps the key in a file
/// (`ConnectionStore::use_key_file`). Data saved with a keyring's key then
/// fails to open, and the unreadable-data screen offers Reset Local Data.
fn choose_key_file(store: &Entity<ConnectionStore>, window: &mut gpui_kit::Window, cx: &mut App) {
    let l = cx.l10n().clone();
    let spec = SheetSpec::new(
        l.desktop_key_file_warning_title(),
        l.desktop_key_file_warning_body(),
        l.desktop_key_file_warning_confirm(),
        l.cancel(),
    )
    .destructive();
    let ask = present_sheet(window, spec, cx);
    let store = store.clone();
    cx.spawn(async move |cx| {
        if ask.await {
            store.update(cx, |s, cx| s.use_key_file(cx));
        }
    })
    .detach();
}

/// The pill of a banner over the window's content ([`over_content`]), which
/// `label` names. Its text goes in a box with `min_w_0`, to wrap rather than
/// push what follows it out of the window.
pub fn banner_pill(id: &'static str, label: SharedString, radius: f32, cx: &App) -> Stateful<Div> {
    let t = cx.conduit();
    let r = t.roles;
    div()
        .id(id)
        .debug_selector(|| "banner".into())
        .role(Role::Status)
        .aria_label(label)
        .min_w_0()
        .max_w(px(560.))
        .min_h(px(2. * radius))
        .px(px(12.))
        .flex()
        .items_center()
        .gap(px(8.))
        .rounded(px(radius))
        // A hairline and a small shadow, as the toolbar's capsules: lifted
        // off the page without a halo around it.
        .bg(conduit_components::views::kit::raised_fill(t))
        .border_1()
        .border_color(r.border)
        .shadow(conduit_components::views::kit::pill_shadow(t))
        .text_size(px(t.metrics.small))
        .text_color(r.text)
        .child(card_marker(px(radius)))
}

/// Puts a [`banner_pill`] under the toolbar, centred, with room at both sides.
/// The main window adds its sidebar's width in front.
pub fn over_content(pill: Stateful<Div>, cx: &App) -> Div {
    div()
        .absolute()
        .top(px(conduit_components::views::shell::header::height_for(
            &cx.conduit().metrics,
        ) + 6.))
        .left_0()
        .right_0()
        .flex()
        .child(
            div()
                .flex_1()
                .min_w_0()
                .px(px(16.))
                .flex()
                .justify_center()
                .child(pill),
        )
}

/// A banner ([`over_content`]) as a row of a page, which makes room for it.
pub fn in_layout(banner: Div) -> Div {
    banner.relative().top_0().flex_none().py(px(6.))
}

/// A banner ([`over_content`]) over a page's lower edge, or `above` it.
pub fn at_the_end(banner: Div, above: f32) -> Div {
    banner.top(gpui_kit::auto()).bottom(px(above + 12.))
}

/// This frame's banner for an editor, which has its Save at the page's lower edge: left by
/// the main window before the editor is drawn.
#[derive(Default)]
pub struct Docked(pub Option<Div>);

impl gpui_kit::Global for Docked {}

/// `bar`, with that banner above it, whatever it grows to.
pub fn with_notice(bar: Div, cx: &mut App) -> Div {
    let banner = cx.default_global::<Docked>().0.take();
    let banner = banner.map(|b| b.top(gpui_kit::auto()).bottom(relative(1.)).pb(px(12.)));
    bar.relative().flex_none().w_full().children(banner)
}

/// A banner ([`over_content`]) over messages that have controls at the top: a thread's X,
/// Try Again for earlier ones, and the day being read. It stands below those.
pub fn over_messages(banner: Div, cx: &App) -> Div {
    let header = conduit_components::views::shell::header::height_for(&cx.conduit().metrics);
    banner.top(px(header + 50.))
}

/// The room a page leaves under its last row for a banner over its lower edge, set by the
/// main window before it draws. The page keeps it until it is left, so that nothing moves
/// as the banner goes either.
#[derive(Clone, Copy, Debug, Default)]
pub struct EndRoom(pub f32);

impl EndRoom {
    /// A banner of three lines, and what is around it.
    pub const OF_A_BANNER: f32 = 92.;

    pub fn of(cx: &App) -> gpui_kit::Pixels {
        px(cx.try_global::<Self>().map_or(0., |room| room.0))
    }

    /// The last row of a list that draws only the rows in sight: the room, and nothing in
    /// it. As padding, such a list would draw no rows there.
    pub fn row(width: f32, cx: &App) -> Option<gpui_kit::Size<gpui_kit::Pixels>> {
        let room = Self::of(cx);
        (room > px(0.)).then(|| gpui_kit::size(px(width), room))
    }

    /// Scrolls a row that ends at `bottom` in such a list up until it is clear of the
    /// banner. False if it ends above that already.
    pub fn clear(scroll: &gpui_kit::ScrollHandle, bottom: gpui_kit::Pixels, cx: &App) -> bool {
        let (height, room) = (scroll.bounds().size.height, Self::of(cx));
        let mut offset = scroll.offset();
        let over = bottom + offset.y - (height - room);
        if room == px(0.) || height <= room || over <= px(0.) {
            return false;
        }
        offset.y -= over;
        scroll.set_offset(offset);
        true
    }
}

impl gpui_kit::Global for EndRoom {}

/// A pill over routed content while the connection recovers.
pub fn reconnect_banner(text: SharedString, cx: &App) -> Div {
    let subtle = cx.conduit().roles.text_subtle;
    over_content(
        banner_pill("reconnect-banner", text.clone(), 14., cx)
            .py(px(3.))
            .child(gpui_kit::component::spinner::Spinner::new().color(subtle))
            .child(div().min_w_0().child(text)),
        cx,
    )
}

/// The banner over the main frame while the active server is out of reach:
/// what is shown is what the daemon stored, and sending waits.
pub fn offline_banner(text: SharedString, cx: &App) -> Div {
    let danger = cx.conduit().roles.danger;
    notice_banner(
        "offline-banner",
        icon(IconName::CloudOff, 14., danger),
        text,
        None,
        cx,
    )
}

/// The banner over the main frame while the account's server is newer than
/// this app is known to work with, in the phone's words, until it is put away.
pub fn server_version_banner(session: &Entity<SessionStore>, cx: &App) -> Option<Div> {
    let (version, max_supported) = session.read(cx).version_notice(cx)?;
    let l10n = cx.l10n();
    let close = IconButton::new(
        "server-version-dismiss",
        IconName::X,
        l10n.desktop_release_dismiss(),
    )
    .size(22., 12.)
    .on_click(Rc::new({
        let session = session.clone();
        move |_, _, cx| session.update(cx, |s, cx| s.dismiss_version_notice(cx))
    }));
    Some(notice_banner(
        "server-version-banner",
        icon(IconName::TriangleAlert, 14., cx.conduit().roles.warning),
        l10n.server_incompatible_message(version, max_supported)
            .into(),
        Some(close.into_any_element()),
        cx,
    ))
}

/// [`banner_pill`] over the content, spoken, with what `close` offers.
pub(crate) fn notice_banner(
    id: &'static str,
    mark: gpui_kit::Svg,
    text: SharedString,
    close: Option<AnyElement>,
    cx: &App,
) -> Div {
    over_content(
        banner_pill(id, text.clone(), 14., cx)
            .when(close.is_some(), |d| d.pr(px(5.)))
            .py(px(5.))
            .child(mark.flex_none())
            // A status alone is silent: this one is heard.
            .child(live_text("live", Some(text.clone()), Priority::Medium))
            .child(div().min_w_0().child(text))
            .children(close.map(|c| div().flex_none().child(c))),
        cx,
    )
}

/// "Export diagnostics" with its state line, for Settings › About.
pub fn diagnostics_state(diagnostics: &Diagnostics, cx: &App) -> Option<SharedString> {
    let l10n = cx.l10n();
    match diagnostics {
        Diagnostics::Idle => None,
        Diagnostics::Exporting => Some(l10n.desktop_exporting().into()),
        Diagnostics::Saved(path) => Some(
            l10n.desktop_diagnostics_saved(
                &path
                    .file_name()
                    .map(|n| n.to_string_lossy().to_string())
                    .unwrap_or_default(),
            )
            .into(),
        ),
        Diagnostics::Failed(_) => Some(l10n.desktop_diagnostics_failed().into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A key the profile records that went has a card of its own, which goes
    /// on by Start Fresh alone, as a card after Start Fresh moved the
    /// profile does; a key that would prompt keeps the usual card.
    #[test]
    fn a_missing_key_has_its_own_card_with_start_fresh_alone() {
        let l10n = L10n::new("en");
        let card = |moved, missing| Status::KeychainPrompt {
            busy: false,
            failures: 0,
            failure: None,
            moved,
            missing,
        };
        assert_eq!(
            keychain_card_text(true, &l10n).0,
            "Conduit Can't Find Its Key"
        );
        assert_eq!(
            keychain_card_text(false, &l10n).0,
            "Conduit Needs Your Keychain Password"
        );
        assert!(!keychain_card_offers_continue(&card(false, true)));
        assert!(!keychain_card_offers_continue(&card(true, false)));
        assert!(keychain_card_offers_continue(&card(false, false)));
    }

    /// Each failed choice gets its own line: a key Continue didn't get, a
    /// profile that wouldn't move, and a key Start Fresh couldn't make.
    #[test]
    fn the_keychain_card_says_which_choice_failed() {
        let l10n = L10n::new("en");
        assert_eq!(
            keychain_failure_line(KeychainFailure::NoKey, &l10n),
            "macOS didn't give Conduit the key. Try again, or click \u{201c}Start Fresh\u{201d}."
        );
        assert_eq!(
            keychain_failure_line(KeychainFailure::Move, &l10n),
            "Couldn't move the old data aside. Try again, or click \u{201c}Show Logs\u{201d} for details."
        );
        assert_eq!(
            keychain_failure_line(KeychainFailure::NewKey, &l10n),
            "Conduit couldn't make a new key. Try again, or click \u{201c}Show Logs\u{201d} for details."
        );
    }

    #[test]
    fn the_composer_says_what_the_banner_says() {
        let l10n = L10n::new("en");
        assert_eq!(
            send_state(&Status::Reconnecting { attempt: 2 }, &l10n),
            "Reconnecting\u{2026}"
        );
        assert_eq!(
            send_state(&Status::Connecting, &l10n),
            "Starting Conduit\u{2026}"
        );
        // Connected but no network: the one word for it.
        assert_eq!(send_state(&Status::Connected, &l10n), "Offline");
        // The main window's dimmed Send says why in its tooltip instead.
        assert_eq!(
            send_waits(&Status::Reconnecting { attempt: 1 }, &l10n),
            "You can send once Conduit reconnects."
        );
        assert_eq!(
            send_waits(&Status::CoreStarting, &l10n),
            "You can send once Conduit has started."
        );
        assert_eq!(
            send_waits(&Status::Connected, &l10n),
            "You can send once you're back online."
        );
    }
}

#[cfg(test)]
mod coming_back_tests {
    use gpui_kit::TestAppContext;

    use super::*;

    /// What is opened while the core comes back hears that it is there, too: Send would wait
    /// for ever otherwise.
    #[gpui_kit::test]
    fn one_made_while_the_core_comes_back_hears_its_end(cx: &mut TestAppContext) {
        let daemon = crate::stores::rpc::fake::FakeDaemon::new();
        let scratch = crate::temp_dir_for_test();
        let stores = cx.update(|cx| Stores::for_test(daemon.rpc(), scratch.path(), cx));
        let comes_back = |is: bool, cx: &mut TestAppContext| {
            stores
                .session
                .update(cx, |s, cx| s.comes_back_for_test(is, cx));
            cx.run_until_parked();
        };
        comes_back(true, cx);
        let heard = cx.new(|_| Vec::new());
        let _followed = heard.update(cx, |_, cx| {
            on_coming_back(&stores, cx, |heard: &mut Vec<()>, _| heard.push(()))
        });
        for (is, times) in [(true, 0), (false, 1), (false, 1), (true, 2)] {
            comes_back(is, cx);
            assert_eq!(heard.read_with(cx, |h, _| h.len()), times);
        }
    }
}
