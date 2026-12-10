//! The main window's header (slice R2): where its pieces sit (SPEC.md
//! "Header"), that the title block gives way before the trailing pair at
//! the narrowest pane, and that the floating header leaves the transcript
//! under its fade its own clicks.

use std::cell::Cell;
use std::rc::Rc;

use gpui_kit::prelude::*;
use gpui_kit::{
    Bounds, Context, Modifiers, Pixels, TestAppContext, VisualTestContext, Window, div, point, px,
    size,
};

use super::{MainHeader, header};
use crate::assets::IconName;
use crate::theme::{ActiveConduitTheme as _, ConduitTheme, Density, DesignPrefs};
use crate::views::primitives::{GlassButton, GlassPair, PairItem, TitleBlock};
use crate::window::TRAFFIC_LIGHTS_WIDTH;

const LONG_TITLE: &str = "Regex for ISO dates and timestamps in rotated server logs \
     from the overnight batch, with time zones";
const LONG_MODEL: &str = "Llama 4 Scout 17B 16E Instruct, Q4_K_M quant, local build 12";

/// A header as the chat pane draws it, in a pane `width` wide, floating
/// over a content area that counts its clicks.
struct Bench {
    title: &'static str,
    model: &'static str,
    /// How much of the sidebar covers the traffic lights' room (none: the
    /// sidebar shows whole).
    covered: Option<f32>,
    clicks: Rc<Cell<usize>>,
    /// Presses the header's controls took.
    pressed: Rc<Cell<usize>>,
}

impl Render for Bench {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        let clicks = self.clicks.clone();
        let count = |c: &Rc<Cell<usize>>| -> crate::views::kit::ClickHandler {
            let c = c.clone();
            Rc::new(move |_, _, _| c.set(c.get() + 1))
        };
        let mut header = MainHeader::new("chat-toolbar", "Chat")
            .floating(true)
            .leading(
                GlassButton::new("show-sidebar", IconName::PanelLeft, "Hide Sidebar")
                    .on_click(count(&self.pressed)),
            )
            .title(TitleBlock::new("model-picker", self.title, self.model))
            .trailing(GlassPair::new(
                "chat-pair",
                PairItem::new("new-chat-toolbar", IconName::SquarePen, "New Chat")
                    .on_click(count(&self.pressed)),
                PairItem::new("chat-more", IconName::Ellipsis, "More"),
            ));
        if let Some(covered) = self.covered {
            header = header.sidebar_cover(covered);
        }
        div()
            .relative()
            .size_full()
            .child(
                div()
                    .id("transcript")
                    .size_full()
                    .on_click(move |_, _, _| clicks.set(clicks.get() + 1)),
            )
            .child(header)
    }
}

fn open(
    cx: &mut TestAppContext,
    density: Density,
    width: f32,
    bench: Bench,
) -> &mut VisualTestContext {
    cx.update(|cx| {
        cx.set_global(ConduitTheme::new_on(
            "conduit",
            false,
            DesignPrefs {
                density,
                ..DesignPrefs::default()
            },
            gpui_kit::blue(),
            true,
        ));
        cx.set_global(crate::strings::Strings::default());
    });
    let (_, vcx) = cx.add_window_view(|_, _| bench);
    vcx.simulate_resize(size(px(width), px(480.)));
    vcx.run_until_parked();
    vcx
}

fn bench(title: &'static str, model: &'static str) -> Bench {
    Bench {
        title,
        model,
        covered: None,
        clicks: Rc::new(Cell::new(0)),
        pressed: Rc::new(Cell::new(0)),
    }
}

fn slot(vcx: &mut VisualTestContext, name: &'static str) -> Bounds<Pixels> {
    vcx.debug_bounds(name)
        .unwrap_or_else(|| panic!("{name} is drawn"))
}

fn approx(a: Pixels, b: f32) -> bool {
    (f32::from(a) - b).abs() < 0.5
}

/// SPEC "Header": the toggle 14 in and 12 down, the title block 8 after
/// it (10 down; Comfortable 11), the pair 14 from the trailing edge and 12
/// down, 60 × 32 (Comfortable 68 × 36).
#[gpui_kit::test]
fn the_header_places_its_pieces_where_the_spec_does(cx: &mut TestAppContext) {
    for (density, glass, title_top, pair_width) in [
        (Density::Standard, 32., 10., 60.),
        (Density::Comfortable, 36., 11., 68.),
    ] {
        let mut cx = cx.clone();
        let vcx = open(
            &mut cx,
            density,
            1000.,
            bench("Regex for ISO dates", "Llama 4 Scout"),
        );
        let lead = slot(vcx, "header-leading");
        assert!(approx(lead.origin.x, 14.), "{density:?} toggle at {lead:?}");
        assert!(approx(lead.origin.y, 12.), "{density:?} toggle at {lead:?}");
        assert!(
            approx(lead.size.width, glass),
            "{density:?} toggle {lead:?}"
        );
        let title = slot(vcx, "header-title");
        assert!(
            approx(title.origin.x, 14. + glass + 8.),
            "{density:?} title at {title:?}"
        );
        assert!(
            approx(title.origin.y, title_top),
            "{density:?} title at {title:?}"
        );
        let trail = slot(vcx, "header-trailing");
        assert!(
            approx(trail.right(), 1000. - 14.),
            "{density:?} pair at {trail:?}"
        );
        assert!(approx(trail.origin.y, 12.), "{density:?} pair at {trail:?}");
        assert!(
            approx(trail.size.width, pair_width),
            "{density:?} pair {trail:?}"
        );
        assert!(
            approx(trail.size.height, glass),
            "{density:?} pair {trail:?}"
        );
    }
}

/// The worst case (`v3-chat-worst-light`): at the window's minimum width
/// (720) with the sidebar at its widest (480), the pane is 240 wide. The
/// title block gives way (both lines end in an ellipsis); it never pushes
/// the pair off the pane or runs under it.
#[gpui_kit::test]
fn a_long_title_gives_way_before_the_pair_at_the_narrowest_pane(cx: &mut TestAppContext) {
    for density in [Density::Standard, Density::Comfortable] {
        let mut cx = cx.clone();
        let vcx = open(&mut cx, density, 240., bench(LONG_TITLE, LONG_MODEL));
        // The block itself, not its slot: a block that will not shrink
        // spills out of its slot over the pair.
        let title = slot(vcx, "title-block");
        let trail = slot(vcx, "header-trailing");
        assert!(
            approx(trail.right(), 240. - 14.),
            "{density:?}: the pair was pushed to {trail:?}"
        );
        assert!(
            f32::from(title.right()) <= f32::from(trail.origin.x) - 8. + 0.5,
            "{density:?}: the title {title:?} reaches the pair {trail:?}"
        );
        // It still shows something of the title.
        assert!(f32::from(title.size.width) > 40., "{title:?}");
    }
}

/// With the sidebar hidden, the toggle keeps the traffic lights' room on
/// the Mac (`v3-sidebar-hidden-light`: 8 after it); while the sidebar
/// slides in, the room it covers comes off, down to the 14 pt edge.
#[gpui_kit::test]
fn a_hidden_sidebar_leaves_the_traffic_lights_their_room(cx: &mut TestAppContext) {
    for (covered, x) in [
        (0., TRAFFIC_LIGHTS_WIDTH + 8.),
        (40., TRAFFIC_LIGHTS_WIDTH + 8. - 40.),
        (280., header::EDGE),
    ] {
        let mut b = bench("New Chat", "Llama 4 Scout");
        b.covered = Some(covered);
        let mut cx = cx.clone();
        let vcx = open(&mut cx, Density::Standard, 1000., b);
        let lead = slot(vcx, "header-leading");
        assert!(approx(lead.origin.x, x), "covered {covered}: {lead:?}");
    }
}

/// The header floats over the transcript, but the fade under it is paint
/// only: a click in the fade below the header's row reaches the
/// transcript. (The row itself is the window's drag region, which the test
/// platform cannot start.)
#[gpui_kit::test]
fn the_fade_under_the_header_leaves_clicks_to_the_transcript(cx: &mut TestAppContext) {
    let b = bench("Regex for ISO dates", "Llama 4 Scout");
    let clicks = b.clicks.clone();
    let vcx = open(cx, Density::Standard, 1000., b);
    let at = point(px(500.), px(header::height(32.) + 6.));
    vcx.simulate_click(at, Modifiers::default());
    vcx.run_until_parked();
    assert_eq!(clicks.get(), 1, "the fade swallowed a click");
}

/// Text scrolled under the header is never readable behind its controls:
/// the fade is the page colour, fully opaque, from the top down past the
/// title block's and the glass buttons' bottoms, and clear only at its end
/// (64; Comfortable 80). SPEC's "solid to 40%" (55%) stopped at 25.6 (44)
/// and left text behind the title block at up to ~40% strength.
#[test]
fn the_fade_is_solid_behind_the_header_controls() {
    for density in [Density::Standard, Density::Comfortable] {
        let m = crate::theme::Metrics::for_density(density);
        let (height, solid) = header::fade(&m, density);
        assert_eq!(
            height,
            if density == Density::Comfortable {
                80.
            } else {
                64.
            }
        );
        let solid_to = height * solid;
        let title_bottom = header::title_top(density) + header::title_height(&m);
        let glass_bottom = header::GLASS_TOP + m.glass_button;
        assert!(
            solid_to >= title_bottom && solid_to >= glass_bottom,
            "{density:?}: solid to {solid_to}, title ends at {title_bottom}, glass at {glass_bottom}"
        );
        assert!(solid < 1., "{density:?}: the fade must still fade");
    }
}

/// A press on a header control is the control's alone: it never also
/// reaches the row behind it, which would start a window drag (or zoom on
/// a double-click). The test platform cannot move a window and panics if
/// the row's drag starts.
#[gpui_kit::test]
fn a_press_on_a_header_control_never_drags_the_window(cx: &mut TestAppContext) {
    let b = bench("Regex for ISO dates", "Llama 4 Scout");
    let pressed = b.pressed.clone();
    let vcx = open(cx, Density::Standard, 1000., b);
    // The toggle (14 + 16, 12 + 16) and New Chat (the pair's first
    // button, 1000 − 14 − 60 + 2 + 14).
    for (x, y) in [(30., 28.), (942., 28.)] {
        vcx.simulate_click(point(px(x), px(y)), Modifiers::default());
        vcx.run_until_parked();
    }
    assert_eq!(pressed.get(), 2);
}

/// GNOME, decorated, the sidebar hidden: ☰ joins the window controls at the
/// header's trailing end, and the trailing pair keeps clear of both, also
/// when the caller sets the leading inset itself (the gallery's
/// `leading_reveal`).
struct GnomeBench {
    menu: gpui_kit::Entity<crate::chrome::MainMenu>,
    reveal: bool,
}

impl Render for GnomeBench {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        cx.set_global(crate::chrome::ActiveChrome(Some(gnome_chrome(
            self.menu.clone(),
        ))));
        let mut toolbar = super::ChatToolbar::new("A chat", "Kestrel 8B");
        toolbar = if self.reveal {
            toolbar.leading_reveal(60., 1.)
        } else {
            toolbar.inset_for_traffic_lights()
        };
        div().relative().size_full().child(toolbar)
    }
}

fn gnome_chrome(menu: gpui_kit::Entity<crate::chrome::MainMenu>) -> crate::chrome::Chrome {
    crate::chrome::Chrome {
        style: crate::chrome::ChromeStyle::Gnome,
        buttons: crate::chrome::ButtonLayout::gnome(),
        decorations: gpui_kit::Decorations::Client {
            tiling: gpui_kit::Tiling::default(),
        },
        maximized: false,
        menu,
        labels: crate::chrome::ControlLabels {
            minimize: "Minimize".into(),
            maximize: "Maximize".into(),
            restore: "Restore".into(),
            close: "Close".into(),
        },
        title: "Conduit".into(),
        on_close: None,
    }
}

#[gpui_kit::test]
fn with_the_sidebar_hidden_the_pair_keeps_clear_of_gnomes_menu(cx: &mut TestAppContext) {
    for reveal in [false, true] {
        let mut cx = cx.clone();
        cx.update(|cx| {
            cx.set_global(ConduitTheme::new_on(
                "conduit",
                false,
                DesignPrefs::default(),
                gpui_kit::blue(),
                false,
            ));
            cx.set_global(crate::strings::Strings::default());
        });
        let (_, vcx) = cx.add_window_view(move |window, cx| {
            let build: crate::chrome::MenuItems = Rc::new(|_, _| vec![]);
            let menu = cx.new(|cx| {
                crate::chrome::MainMenu::new(
                    crate::chrome::ChromeStyle::Gnome,
                    "Main Menu",
                    build,
                    window,
                    cx,
                )
            });
            GnomeBench { menu, reveal }
        });
        vcx.simulate_resize(size(px(1000.), px(480.)));
        vcx.run_until_parked();
        let menu = vcx.update(|_, cx| {
            gnome_chrome(
                cx.global::<crate::chrome::ActiveChrome>()
                    .0
                    .as_ref()
                    .unwrap()
                    .menu
                    .clone(),
            )
        });
        let room = menu.rooms(false).end;
        assert!(room > 0.);
        let trail = slot(vcx, "header-trailing");
        assert!(
            f32::from(trail.right()) <= 1000. - room - 14. + 0.5,
            "reveal {reveal}: the pair ends at {:?}, the controls and ☰ take {room}",
            trail.right()
        );
    }
}

/// How many collapsible trailing controls fold into the overflow button:
/// none while everything fits beside the title's minimum; else the fewest
/// (earliest added first) that make the rest and the overflow button fit;
/// all of them when even that is not enough.
#[test]
fn collapsible_controls_fold_away_earliest_first_once_the_title_is_at_its_least() {
    use super::header::collapse_count;
    // room 300: fixed 60 + two collapsible (100, 120) + gaps 8 each.
    assert_eq!(collapse_count(300., 60., &[100., 120.], 32.), 0);
    // room 250: 60 + 100 + 120 + 16 = 296 > 250; folding the first leaves
    // 60 + 120 + overflow 32 + 16 = 228.
    assert_eq!(collapse_count(250., 60., &[100., 120.], 32.), 1);
    // room 150: both fold: 60 + 32 + 8 = 100.
    assert_eq!(collapse_count(150., 60., &[100., 120.], 32.), 2);
    // Nothing collapsible: nothing folds.
    assert_eq!(collapse_count(10., 60., &[], 32.), 0);
    // Into a More the header already has (overflow 0): folding adds no
    // button and no gap. 100 + 32 + 8 = 140 fits once one has folded.
    assert_eq!(collapse_count(140., 100., &[32., 32.], 0.), 1);
}

/// A page's foldable group: its known width and the More items it turns
/// into when folded.
#[derive(Clone, Copy)]
struct Group {
    width: f32,
    items: &'static [&'static str],
}

/// A terminal's controls (300) and a note's (186).
const TERMINAL: Group = Group {
    width: 300.,
    items: &["Terminal", "Files", "Connect"],
};
const NOTE: Group = Group {
    width: 186.,
    items: &["Attach File…", "Start Dictation", "Share Access…"],
};

/// A page's header as the app builds one: the group folds into the More
/// menu (the pair's) by [`header::fold_count`] on this frame's pane width,
/// with nothing carried from one frame to the next. `menu` is what More
/// would list this frame.
struct NarrowBench {
    style: Option<crate::chrome::ChromeStyle>,
    menu: gpui_kit::Entity<crate::chrome::MainMenu>,
    group: Group,
    more_items: Rc<std::cell::RefCell<Vec<&'static str>>>,
}

impl Render for NarrowBench {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let chrome = self.style.map(|style| {
            let mut c = gnome_chrome(self.menu.clone());
            c.style = style;
            if style == crate::chrome::ChromeStyle::Windows {
                c.buttons = crate::chrome::ButtonLayout::windows();
            }
            c
        });
        cx.set_global(crate::chrome::ActiveChrome(chrome));
        let m = cx.conduit().metrics;
        let pane = f32::from(window.viewport_size().width);
        let folded = header::fold_count(
            pane,
            header::EDGE,
            header::end_room(true, cx),
            &m,
            60.,
            &[self.group.width],
            0.,
        );
        *self.more_items.borrow_mut() = if folded > 0 {
            self.group.items.to_vec()
        } else {
            vec![]
        };
        let mut header = MainHeader::new("area-pane-toolbar", "Terminal")
            .leading(GlassButton::new(
                "show-sidebar",
                IconName::PanelLeft,
                "Hide Sidebar",
            ))
            .title(TitleBlock::new("area-pane-title", LONG_TITLE, LONG_MODEL));
        if folded == 0 {
            header = header.trailing(
                div()
                    .debug_selector(|| "wide-controls".into())
                    .w(px(self.group.width))
                    .h(px(32.)),
            );
        }
        header = header.trailing(GlassPair::new(
            "chat-pair",
            PairItem::new("new-chat-toolbar", IconName::SquarePen, "New Chat"),
            PairItem::new("chat-more", IconName::Ellipsis, "More").opens_menu(),
        ));
        div().relative().size_full().child(header)
    }
}

fn narrow(
    cx: &mut TestAppContext,
    style: Option<crate::chrome::ChromeStyle>,
    density: Density,
    group: Group,
) -> (
    gpui_kit::Entity<NarrowBench>,
    Rc<std::cell::RefCell<Vec<&'static str>>>,
    &mut VisualTestContext,
) {
    cx.update(|cx| {
        cx.set_global(ConduitTheme::new_on(
            "conduit",
            false,
            DesignPrefs {
                density,
                ..DesignPrefs::default()
            },
            gpui_kit::blue(),
            style.is_none(),
        ));
        cx.set_global(crate::strings::Strings::default());
    });
    let more_items = Rc::new(std::cell::RefCell::new(vec![]));
    let items = more_items.clone();
    let (view, vcx) = cx.add_window_view(move |window, cx| {
        let build: crate::chrome::MenuItems = Rc::new(|_, _| vec![]);
        let menu = cx.new(|cx| {
            crate::chrome::MainMenu::new(
                crate::chrome::ChromeStyle::Gnome,
                "Main Menu",
                build,
                window,
                cx,
            )
        });
        NarrowBench {
            style,
            menu,
            group,
            more_items: items,
        }
    });
    (view, more_items, vcx)
}

fn draw_at(vcx: &mut VisualTestContext, width: f32) {
    vcx.simulate_resize(size(px(width), px(480.)));
    vcx.update(|window, _| window.refresh());
    vcx.run_until_parked();
}

/// At the narrowest pane (444: the content keeps that much at the window's
/// minimum width, the sidebar giving way) on each platform's chrome, both
/// densities: the title gives way, a terminal's controls fold into More
/// (listed there), and nothing overlaps the window's controls or the title.
#[gpui_kit::test]
fn at_the_narrowest_pane_nothing_overlaps_on_any_platform(cx: &mut TestAppContext) {
    use crate::chrome::ChromeStyle;
    for style in [None, Some(ChromeStyle::Windows), Some(ChromeStyle::Gnome)] {
        for density in [Density::Standard, Density::Comfortable] {
            let mut cx = cx.clone();
            let (_, items, vcx) = narrow(&mut cx, style, density, TERMINAL);
            draw_at(vcx, 444.);
            let end =
                vcx.update(|_, cx| crate::chrome::active(cx).map_or(0., |c| c.rooms(true).end));
            let what = format!("{style:?} {density:?}");
            let trail = slot(vcx, "header-trailing");
            let title = slot(vcx, "title-block");
            assert!(
                f32::from(trail.right()) <= 444. - end - 14. + 0.5,
                "{what}: the controls end at {:?}, past the window's controls ({end})",
                trail.right()
            );
            assert!(
                f32::from(title.right()) <= f32::from(trail.origin.x) - 8. + 0.5,
                "{what}: the title {title:?} runs under the controls {trail:?}"
            );
            assert!(
                vcx.debug_bounds("wide-controls").is_none(),
                "{what}: the terminal's controls should have folded"
            );
            assert_eq!(
                *items.borrow(),
                TERMINAL.items.to_vec(),
                "{what}: More does not list the folded controls"
            );
        }
    }
}

/// Folding is decided from this frame's width alone: the same header made
/// wide again after being narrow shows its controls, and More lists
/// nothing folded (no width kept from before).
#[gpui_kit::test]
fn widened_again_nothing_stays_folded(cx: &mut TestAppContext) {
    let (_, items, vcx) = narrow(
        cx,
        Some(crate::chrome::ChromeStyle::Windows),
        Density::Standard,
        TERMINAL,
    );
    draw_at(vcx, 444.);
    assert!(!items.borrow().is_empty());
    draw_at(vcx, 1000.);
    assert!(vcx.debug_bounds("wide-controls").is_some(), "still folded");
    assert!(
        items.borrow().is_empty(),
        "More still lists {:?}",
        items.borrow()
    );
}

/// Another page in the same header at the same width folds by its own
/// controls' sizes: a terminal's fold where a note's fit.
#[gpui_kit::test]
fn another_page_folds_by_its_own_controls(cx: &mut TestAppContext) {
    let (view, items, vcx) = narrow(cx, None, Density::Standard, TERMINAL);
    draw_at(vcx, 444.);
    assert_eq!(*items.borrow(), TERMINAL.items.to_vec());
    view.update(vcx, |b, cx| {
        b.group = NOTE;
        cx.notify();
    });
    draw_at(vcx, 444.);
    assert!(
        vcx.debug_bounds("wide-controls").is_some(),
        "the note's controls folded"
    );
    assert!(items.borrow().is_empty());
}

/// The title slot's room (the Workspace switcher's, and what folding
/// measures against) is the pane's width less the header's leading inset,
/// the toggle and its gap, the drag room and the trailing reservation: one
/// rule for both, from the same pane width.
#[test]
fn the_title_room_is_one_rule_for_folding_and_the_workspace_switcher() {
    let m = crate::theme::Metrics::for_density(Density::Standard);
    // 444 pane, 14 in, 14 + 138 (Windows' caption buttons) at the end.
    let room = header::title_room(444., 14., 152., &m);
    assert_eq!(room, 444. - 14. - 152. - (32. + 8.) - 8.);
    // Folding leaves the title its least out of that same room.
    assert_eq!(
        header::fold_count(
            444.,
            14.,
            152.,
            &m,
            0.,
            &[room - header::TITLE_MIN - 7.],
            0.
        ),
        0
    );
    assert_eq!(
        header::fold_count(
            444.,
            14.,
            152.,
            &m,
            0.,
            &[room - header::TITLE_MIN + 1.],
            0.
        ),
        1
    );
}
