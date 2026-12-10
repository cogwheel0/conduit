//! Settings' rows and native-style controls at SPEC's sizes (the
//! redesign's "Settings Row", "Mac Switch" and "Mac Popup"): Settings has
//! one density, so its rows don't grow with the chat's.

use conduit_components::assets::IconName;
use conduit_components::theme::{ConduitTheme, Density, DesignPrefs, install};
use conduit_components::views::focus::KeyboardAccess;
use conduit_components::views::kit::{Switch, setting_row, settings_row};
use conduit_components::views::settings::popup_button;
use gpui_kit::prelude::*;
use gpui_kit::{TestAppContext, VisualTestContext, div, point, px, size};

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

/// The height of what `build` draws, wrapped in a box named "probe", in a
/// 600 × 200 window.
fn height_of(
    vcx: &mut VisualTestContext,
    selector: &'static str,
    build: impl Fn(&mut gpui_kit::App) -> gpui_kit::AnyElement + 'static,
) -> f32 {
    vcx.draw(
        point(px(0.), px(0.)),
        size(px(600.), px(200.)),
        move |_, cx| {
            div()
                .size_full()
                .flex()
                .flex_col()
                .child(div().debug_selector(|| "probe".into()).child(build(cx)))
        },
    );
    let bounds = vcx
        .debug_bounds(selector)
        .unwrap_or_else(|| panic!("{selector} was not drawn"));
    f32::from(bounds.size.height)
}

#[gpui_kit::test]
fn a_settings_row_is_40_tall_at_either_density(cx: &mut TestAppContext) {
    for density in [Density::Standard, Density::Comfortable] {
        setup(cx, density);
        let vcx = cx.add_empty_window();
        let h = height_of(vcx, "probe", |cx| {
            setting_row("Open at Login", None, div(), cx).into_any_element()
        });
        assert_eq!(h, 40., "{density:?}: the row was {h} tall");
        let noted = height_of(vcx, "probe", |cx| {
            setting_row(
                "Open at Login",
                Some("Opens when you log in.".into()),
                div(),
                cx,
            )
            .into_any_element()
        });
        assert_eq!(noted, 54., "{density:?}: the noted row was {noted} tall");
    }
}

/// A switch and a pop-up, in a view of their own (they keep focus state).
struct Controls;

impl Render for Controls {
    fn render(
        &mut self,
        _: &mut gpui_kit::Window,
        cx: &mut gpui_kit::Context<Self>,
    ) -> impl IntoElement {
        div()
            .size_full()
            .flex()
            .flex_col()
            .items_start()
            .child(Switch::new("sync", "Sync", true))
            .child(div().debug_selector(|| "popup".into()).child(popup_button(
                "model",
                "Default Model",
                "Synthetic Model",
                cx,
            )))
    }
}

#[gpui_kit::test]
fn a_switch_has_spec_knob_and_a_pop_up_is_22_tall(cx: &mut TestAppContext) {
    setup(cx, Density::Standard);
    let (_, vcx) = cx.add_window_view(|_, _| Controls);
    vcx.update(|window, cx| window.draw(cx).clear(cx));
    vcx.run_until_parked();
    let knob = f32::from(
        vcx.debug_bounds("switch-knob")
            .expect("knob drawn")
            .size
            .height,
    );
    assert_eq!(knob, 16., "the knob was {knob}");
    let popup = f32::from(vcx.debug_bounds("popup").expect("pop-up drawn").size.height);
    assert_eq!(popup, 22., "the pop-up was {popup} tall");
}

/// A Settings page's row keeps SPEC's 40 pt icon column whether or not it
/// has a glyph, so its label starts at 40 either way (nothing moves when a
/// glyph or a value comes later); a sheet's form row keeps its 12 pt inset.
#[gpui_kit::test]
fn a_settings_rows_label_starts_after_the_icon_column(cx: &mut TestAppContext) {
    setup(cx, Density::Standard);
    let vcx = cx.add_empty_window();
    let label_x = |vcx: &mut VisualTestContext, icon: Option<Option<IconName>>| {
        vcx.draw(
            point(px(0.), px(0.)),
            size(px(600.), px(200.)),
            move |_, cx| match icon {
                Some(icon) => settings_row(icon, "Open at Login", None, div(), cx),
                None => setting_row("Open at Login", None, div(), cx),
            },
        );
        f32::from(
            vcx.debug_bounds("setting-row-label")
                .expect("label")
                .origin
                .x,
        )
    };
    assert_eq!(label_x(vcx, Some(Some(IconName::Bell))), 40.);
    assert_eq!(
        label_x(vcx, Some(None)),
        40.,
        "an empty column keeps its room"
    );
    assert_eq!(label_x(vcx, None), 12., "a sheet's row");
}

/// A row that opens a page (Data › Data Controls) starts its label at 40
/// as the rows around it do, its glyph centred in the column.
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

#[gpui_kit::test]
fn a_rows_label_that_opens_a_page_starts_at_40_too(cx: &mut TestAppContext) {
    setup(cx, Density::Standard);
    let (_, vcx) = cx.add_window_view(|_, _| Nav);
    vcx.update(|window, cx| window.draw(cx).clear(cx));
    vcx.run_until_parked();
    let x = f32::from(
        vcx.debug_bounds("setting-row-label")
            .expect("label")
            .origin
            .x,
    );
    assert_eq!(x, 40., "the label started at {x}");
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
