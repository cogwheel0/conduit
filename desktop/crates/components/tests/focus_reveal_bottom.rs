//! Keyboard focus reaching a control under something that floats over the
//! list's bottom (the chat's composer, whose room is the list's bottom
//! padding) brings it above that, not only inside the list's edge (patch 7
//! in vendor/gpui-pre/PATCHES.md).

use gpui_kit::{
    AppContext as _, Context, Element as _, FocusHandle, InteractiveElement, IntoElement,
    ListAlignment, ListOffset, ListState, ParentElement, Render, Styled, TestAppContext,
    VisualTestContext, Window, div, list, point, px, size,
};

const ROWS: usize = 10;
const ROW: f32 = 50.;
const VIEWPORT: f32 = 200.;
const INSET: f32 = 24.;
/// What floats over the list's bottom.
const PAD: f32 = 60.;

struct Rows(ListState, Vec<FocusHandle>);

impl Render for Rows {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        let handles = self.1.clone();
        list(self.0.clone(), move |ix, _, _| {
            div()
                .h(px(ROW))
                .w_full()
                .child(div().size_full().track_focus(&handles[ix]))
                .into_any()
        })
        .w_full()
        .h_full()
        .pb(px(PAD))
    }
}

fn draw(state: &ListState, handles: &[FocusHandle], cx: &mut VisualTestContext) {
    let rows = Rows(state.clone(), handles.to_vec());
    cx.draw(
        point(px(0.), px(0.)),
        size(px(100.), px(VIEWPORT)),
        move |_, cx| cx.new(|_| rows).into_any_element(),
    );
}

/// Where `row` sits in the viewport, from the list's scroll position.
fn row_top(state: &ListState, row: usize) -> f32 {
    let ListOffset {
        item_ix,
        offset_in_item,
    } = state.logical_scroll_top();
    (row as f32 - item_ix as f32) * ROW - f32::from(offset_in_item)
}

/// Row 2 (100–150) is inside the 200 pt list but under the 60 pt that
/// floats over its bottom: Tab brings it up until the reveal inset under it
/// clears that.
#[gpui_kit::test]
fn a_control_focused_under_a_floating_composer_is_brought_above_it(cx: &mut TestAppContext) {
    let cx = cx.add_empty_window();
    let handles: Vec<FocusHandle> =
        cx.update(|_, cx| (0..ROWS).map(|_| cx.focus_handle()).collect());
    let state = ListState::new(ROWS, ListAlignment::Top, px(ROW));
    state.splice_focusable(0..ROWS, handles.iter().cloned().map(Some));
    cx.update(|window, _| window.set_focus_reveal_inset(Some(px(INSET))));
    draw(&state, &handles, cx);
    assert_eq!(row_top(&state, 2), 100.);

    cx.simulate_keystrokes("tab");
    cx.update(|window, cx| handles[2].focus(window, cx));
    draw(&state, &handles, cx);

    assert_eq!(row_top(&state, 2) + ROW + INSET, VIEWPORT - PAD);
}
