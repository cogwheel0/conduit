use std::time::Duration;

use gpui_kit::prelude::*;
use gpui_kit::{
    Context, Modifiers, MouseButton, TestAppContext, VisualTestContext, Window, div, point, px,
};

use super::GlassButton;
use crate::assets::IconName;

/// One glass button at the window's top-left corner, 32 pt (the default
/// density's size).
struct OneButton;

impl Render for OneButton {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        div().size_full().child(GlassButton::new(
            "press-me",
            IconName::PanelLeft,
            "Hide Sidebar",
        ))
    }
}

fn open(cx: &mut TestAppContext, reduce_motion: bool) -> &mut VisualTestContext {
    cx.update(|cx| {
        cx.set_reduce_motion(reduce_motion);
        cx.set_global(crate::theme::ConduitTheme::new_on(
            "conduit",
            false,
            crate::theme::DesignPrefs::default(),
            gpui_kit::blue(),
            true,
        ));
    });
    let (_, vcx) = cx.add_window_view(|_, _| OneButton);
    vcx.run_until_parked();
    vcx
}

/// The face's width after `ms` milliseconds more, drawn afresh.
fn face_after(vcx: &mut VisualTestContext, ms: u64) -> f32 {
    vcx.executor().advance_clock(Duration::from_millis(ms));
    vcx.update(|window, _| window.refresh());
    vcx.run_until_parked();
    let bounds = vcx.debug_bounds("press-face").expect("the face is drawn");
    f32::from(bounds.size.width)
}

/// Holding the pointer on a glass button shrinks its face to 0.97 within
/// the press's 100 ms; letting go brings it back within 160 ms. The box it
/// sits in keeps its size, so nothing beside it moves.
#[gpui_kit::test]
fn a_press_shrinks_the_face_and_a_release_brings_it_back(cx: &mut TestAppContext) {
    let vcx = open(cx, false);
    assert_eq!(face_after(vcx, 0), 32.);
    let at = point(px(16.), px(16.));
    vcx.simulate_mouse_down(at, MouseButton::Left, Modifiers::default());
    vcx.run_until_parked();
    // 32 × 0.97 = 31.04, which layout lays out on a whole point.
    let pressed = face_after(vcx, 150);
    assert!((pressed - 32. * 0.97).abs() < 0.5, "pressed face {pressed}");
    vcx.simulate_mouse_up(at, MouseButton::Left, Modifiers::default());
    vcx.run_until_parked();
    assert_eq!(face_after(vcx, 200), 32.);
}

/// Under Reduce Motion a press does not scale (the brief: press feedback
/// off); the pressed fill alone shows it.
#[gpui_kit::test]
fn under_reduce_motion_a_press_does_not_scale(cx: &mut TestAppContext) {
    let vcx = open(cx, true);
    let at = point(px(16.), px(16.));
    vcx.simulate_mouse_down(at, MouseButton::Left, Modifiers::default());
    vcx.run_until_parked();
    assert_eq!(face_after(vcx, 50), 32.);
    assert_eq!(face_after(vcx, 150), 32.);
}

use std::cell::{Cell, RefCell};
use std::rc::Rc;

use super::{CardRow, GlassPair, HeadingAction, PairItem, SectionHeading, Status, status_line};
use crate::theme::{ConduitTheme, DesignPrefs};

fn theme(cx: &mut TestAppContext, reduce_motion: bool) {
    cx.update(|cx| {
        cx.set_reduce_motion(reduce_motion);
        cx.set_global(ConduitTheme::new_on(
            "conduit",
            false,
            DesignPrefs::default(),
            gpui_kit::blue(),
            true,
        ));
    });
}

fn redraw(vcx: &mut VisualTestContext, ms: u64) {
    vcx.executor().advance_clock(Duration::from_millis(ms));
    vcx.update(|window, _| window.refresh());
    vcx.run_until_parked();
}

fn width(vcx: &mut VisualTestContext, selector: &'static str) -> f32 {
    f32::from(vcx.debug_bounds(selector).expect(selector).size.width)
}

/// A glass button whose `disabled` the test flips.
struct Switchable(Rc<Cell<bool>>);

impl Render for Switchable {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        div().size_full().child(
            GlassButton::new("flips", IconName::PanelLeft, "Hide Sidebar").disabled(self.0.get()),
        )
    }
}

/// Becoming disabled releases a press: a button disabled while held, and
/// released while disabled, is not drawn pressed once it is enabled again
/// (round 1, 4862772157).
#[gpui_kit::test]
fn a_button_disabled_mid_press_is_released(cx: &mut TestAppContext) {
    theme(cx, false);
    let disabled = Rc::new(Cell::new(false));
    let shown = disabled.clone();
    let (_, vcx) = cx.add_window_view(move |_, _| Switchable(shown));
    vcx.run_until_parked();
    let at = point(px(16.), px(16.));
    vcx.simulate_mouse_down(at, MouseButton::Left, Modifiers::default());
    vcx.run_until_parked();
    redraw(vcx, 150);
    disabled.set(true);
    redraw(vcx, 16);
    vcx.simulate_mouse_up(at, MouseButton::Left, Modifiers::default());
    vcx.run_until_parked();
    redraw(vcx, 16);
    disabled.set(false);
    redraw(vcx, 300);
    assert_eq!(width(vcx, "press-face"), 32.);
}

/// A pair whose second button opens a menu.
struct Pair;

impl Render for Pair {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        div().size_full().child(GlassPair::new(
            "pair",
            PairItem::new("pair-new", IconName::SquarePen, "New Chat"),
            PairItem::new("pair-more", IconName::Ellipsis, "More").opens_menu(),
        ))
    }
}

/// The pair's More opens a menu, so held it shows the pressed fill but
/// keeps its size (round 1, 4862772256).
#[gpui_kit::test]
fn the_pairs_menu_button_does_not_shrink(cx: &mut TestAppContext) {
    theme(cx, false);
    let (_, vcx) = cx.add_window_view(|_, _| Pair);
    vcx.run_until_parked();
    // The capsule: 2 of padding, then two 28 pt buttons; More is the second.
    let at = point(px(2. + 28. + 14.), px(16.));
    vcx.simulate_mouse_down(at, MouseButton::Left, Modifiers::default());
    vcx.run_until_parked();
    redraw(vcx, 150);
    assert_eq!(width(vcx, "press-face-menu"), 28.);
}

/// A section heading with a trailing action, counting both handlers.
struct Heading {
    toggles: Rc<Cell<u32>>,
    actions: Rc<Cell<u32>>,
}

impl Render for Heading {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        let (toggles, actions) = (self.toggles.clone(), self.actions.clone());
        div().w(px(300.)).child(
            SectionHeading::new("folders", "Folders", true)
                .action(HeadingAction {
                    id: "folders-new".into(),
                    icon: IconName::FolderPlus,
                    label: "New Folder".into(),
                    on_click: Some(Rc::new(move |_, _, _| actions.set(actions.get() + 1))),
                })
                .on_toggle(Rc::new(move |_, _, _| toggles.set(toggles.get() + 1))),
        )
    }
}

/// Clicking a heading's trailing action runs the action only; the heading
/// itself does not open or close (round 1, 4862772169).
#[gpui_kit::test]
fn a_headings_action_does_not_toggle_it(cx: &mut TestAppContext) {
    theme(cx, false);
    let (toggles, actions) = (Rc::new(Cell::new(0)), Rc::new(Cell::new(0)));
    let (t2, a2) = (toggles.clone(), actions.clone());
    let (_, vcx) = cx.add_window_view(move |_, _| Heading {
        toggles: t2,
        actions: a2,
    });
    vcx.run_until_parked();
    // The action: a 22 pt button 8 in from the heading's trailing edge.
    vcx.simulate_click(point(px(300. - 8. - 11.), px(14.)), Modifiers::default());
    vcx.run_until_parked();
    assert_eq!((actions.get(), toggles.get()), (1, 0));
    // The heading's own label still toggles it.
    vcx.simulate_click(point(px(40.), px(14.)), Modifiers::default());
    vcx.run_until_parked();
    assert_eq!((actions.get(), toggles.get()), (1, 1));
}

/// One card row with a long explanation in a narrow card.
struct LongRow(Rc<RefCell<&'static str>>);

impl Render for LongRow {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        div().w(px(320.)).child(
            CardRow::new("long", "Erinnerungen")
                .sublabel(*self.0.borrow())
                .last(true),
        )
    }
}

/// A row's explanation wraps and the row grows with it (SPEC: 54 with a
/// sub-label is its least), so a long translation never spills into the
/// next row (round 1, 4862772247).
#[gpui_kit::test]
fn a_long_sublabel_grows_its_row(cx: &mut TestAppContext) {
    theme(cx, false);
    let text = Rc::new(RefCell::new("Kurz."));
    let shown = text.clone();
    let (_, vcx) = cx.add_window_view(move |_, _| LongRow(shown));
    vcx.run_until_parked();
    let short = f32::from(vcx.debug_bounds("card-row").expect("row").size.height);
    assert_eq!(short, 54.);
    *text.borrow_mut() = "Conduit merkt sich Fakten, die du ihm in Unterhaltungen erzählst, \
        und nutzt sie in allen weiteren Unterhaltungen auf diesem und deinen anderen Geräten.";
    redraw(vcx, 16);
    let long = f32::from(vcx.debug_bounds("card-row").expect("row").size.height);
    assert!(long > 54., "the row stayed {long} tall");
}

/// The working status turns its spinner, and holds it still under Reduce
/// Motion (round 1, 4862772268).
struct Working;

impl Render for Working {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        div()
            .size_full()
            .child(status_line(Status::Working, "Signing in…", cx))
    }
}

#[gpui_kit::test]
fn the_working_status_spins_unless_motion_is_reduced(cx: &mut TestAppContext) {
    for (reduce, selector) in [(false, "spinner-turning"), (true, "spinner-still")] {
        theme(cx, reduce);
        let (_, vcx) = cx.add_window_view(|_, _| Working);
        vcx.run_until_parked();
        assert!(
            vcx.debug_bounds(selector).is_some(),
            "reduce motion {reduce}"
        );
    }
}

/// A disabled glass button still shows its tooltip on hover (saying why it
/// is off), as the icon buttons did: only its press and click go.
struct DisabledWithTip;

impl Render for DisabledWithTip {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        div().size_full().child(
            GlassButton::new("save-chat", IconName::Save, "Save Chat")
                .tooltip("Wait for the current answer to finish, or stop it.")
                .disabled(true),
        )
    }
}

#[gpui_kit::test]
fn a_disabled_glass_button_keeps_its_tooltip(cx: &mut TestAppContext) {
    cx.update(|cx| {
        cx.set_global(crate::theme::ConduitTheme::new_on(
            "conduit",
            false,
            crate::theme::DesignPrefs::default(),
            gpui_kit::blue(),
            true,
        ));
    });
    let (_, vcx) = cx.add_window_view(|_, _| DisabledWithTip);
    vcx.run_until_parked();
    vcx.simulate_mouse_move(point(px(16.), px(16.)), None, Modifiers::default());
    vcx.executor().advance_clock(Duration::from_millis(2000));
    vcx.run_until_parked();
    vcx.update(|window, _| window.refresh());
    vcx.run_until_parked();
    assert!(
        vcx.debug_bounds("tooltip").is_some(),
        "a disabled button lost its tooltip"
    );
}

/// A status row (Connection Health) is named with its state, which it
/// draws as text beside it: VoiceOver says "Connection Health, Connected".
#[test]
fn a_status_rows_name_carries_its_state() {
    use super::{Status, Trailing, card_row_spoken};
    let label = gpui_kit::SharedString::from("Connection Health");
    let spoken = card_row_spoken(
        &label,
        &Trailing::Status(Status::Connected, "Connected".into()),
    );
    assert_eq!(spoken.as_ref(), "Connection Health, Connected");
    assert_eq!(
        card_row_spoken(&label, &Trailing::Chevron).as_ref(),
        "Connection Health"
    );
}
