//! Settings' rows and native-style controls (the redesign's "Settings
//! Row", "Mac Switch" and "Mac Popup"): how they take the keyboard and what
//! they say.

use conduit_components::assets::IconName;
use conduit_components::theme::{ConduitTheme, Density, DesignPrefs, install};
use conduit_components::views::focus::KeyboardAccess;
use gpui_kit::prelude::*;
use gpui_kit::{TestAppContext, div};

fn setup(cx: &mut TestAppContext, density: Density) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        let prefs = DesignPrefs {
            density,
            ..DesignPrefs::default()
        };
        install(
            ConduitTheme::new("conduit", false, prefs, gpui_kit::black()),
            cx,
        );
        cx.set_global(conduit_components::Strings::default());
        cx.set_global(KeyboardAccess { all_controls: true });
    });
}

/// A row that opens a page (Data › Data Controls).
struct Nav;

impl Render for Nav {
    fn render(
        &mut self,
        window: &mut gpui_kit::Window,
        cx: &mut gpui_kit::Context<Self>,
    ) -> impl IntoElement {
        div().size_full().child(
            conduit_components::views::kit::nav_row(
                "data-controls",
                IconName::DatabaseBackup,
                "Data Controls".into(),
                None,
                window,
                cx,
            )
            .on_click(|_, _, _| {}),
        )
    }
}

/// A row that opens a page is a keyboard stop: Tab reaches it, and it
/// wears the focus ring there.
#[gpui_kit::test]
fn a_row_that_opens_a_page_is_a_keyboard_stop(cx: &mut TestAppContext) {
    setup(cx, Density::Standard);
    let (_, vcx) = cx.add_window_view(|_, _| Nav);
    vcx.update(|window, cx| window.draw(cx).clear(cx));
    vcx.run_until_parked();
    vcx.update(|window, cx| window.focus_next(cx));
    vcx.update(|window, cx| window.draw(cx).clear(cx));
    vcx.run_until_parked();
    assert!(
        vcx.update(|window, cx| window.focused(cx)).is_some(),
        "Tab passed it by"
    );
    assert!(vcx.debug_bounds("focus-ring").is_some(), "no focus ring");
}

/// An unbound shortcut (an empty chord) still draws an edit target as wide
/// as a recording field, not six points of padding.
struct Unbound;

impl Render for Unbound {
    fn render(
        &mut self,
        _: &mut gpui_kit::Window,
        _: &mut gpui_kit::Context<Self>,
    ) -> impl IntoElement {
        div().size_full().flex().items_start().child(
            div().debug_selector(|| "unbound".into()).child(
                conduit_components::views::shortcut_field::ShortcutField::new(
                    "palette",
                    "",
                    "Change the shortcut for Search",
                    "Type Shortcut",
                ),
            ),
        )
    }
}

#[gpui_kit::test]
fn an_unbound_shortcut_keeps_its_edit_target(cx: &mut TestAppContext) {
    setup(cx, Density::Standard);
    let (_, vcx) = cx.add_window_view(|_, _| Unbound);
    vcx.update(|window, cx| window.draw(cx).clear(cx));
    vcx.run_until_parked();
    let w = f32::from(vcx.debug_bounds("unbound").expect("drawn").size.width);
    assert!(
        w >= conduit_components::views::shortcut_field::SHORTCUT_FIELD_WIDTH,
        "the unbound field was {w} wide"
    );
}

/// Two accounts without a session: one signing in (its first sign-in, or a
/// switch running), one whose session expired.
struct Signing;

impl Render for Signing {
    fn render(
        &mut self,
        _: &mut gpui_kit::Window,
        cx: &mut gpui_kit::Context<Self>,
    ) -> impl IntoElement {
        use conduit_components::views::model::{Account, Backend};
        use conduit_components::views::settings::{AccountActions, accounts_list_with};
        let account = |id: &str| Account {
            id: id.to_string().into(),
            name: "Riley Example".into(),
            email: "riley@example.test".into(),
            server: "garden.example.test".into(),
            backend: Backend::OpenWebUi,
            active: id == "a",
            needs_sign_in: true,
        };
        let busy = AccountActions {
            busy: Some("a".into()),
            signing_in: Some("a".into()),
            ..Default::default()
        };
        let which = cx.global::<Which>().0;
        div().size_full().child(if which {
            accounts_list_with(&[account("a")], &busy, cx)
        } else {
            accounts_list_with(&[account("b")], &AccountActions::default(), cx)
        })
    }
}

struct Which(bool);
impl gpui_kit::Global for Which {}

#[gpui_kit::test]
fn an_account_signing_in_is_not_shown_as_expired(cx: &mut TestAppContext) {
    setup(cx, Density::Standard);
    cx.update(|cx| cx.set_global(Which(false)));
    let (_, vcx) = cx.add_window_view(|_, _| Signing);
    vcx.update(|window, cx| window.draw(cx).clear(cx));
    vcx.run_until_parked();
    assert!(
        vcx.debug_bounds("account-expired").is_some(),
        "an expired session says so"
    );
    assert!(
        vcx.debug_bounds("account-reauth").is_some(),
        "and offers Sign In Again"
    );
    vcx.update(|window, cx| {
        cx.set_global(Which(true));
        window.refresh();
    });
    vcx.update(|window, cx| window.draw(cx).clear(cx));
    vcx.run_until_parked();
    assert!(
        vcx.debug_bounds("account-expired").is_none(),
        "signing in, not expired"
    );
    assert!(
        vcx.debug_bounds("account-reauth").is_none(),
        "no Sign In Again while signing in"
    );
}
