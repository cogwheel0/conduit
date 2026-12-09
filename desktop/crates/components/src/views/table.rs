//! A sortable table as AppKit's `NSTableView` draws one: a header whose
//! columns sort (a click sorts ascending, a second click on the same
//! column reverses it), rows that select by id, and a pager under it for a
//! list the server hands out a page at a time.
//!
//! The pieces take plain values. The view that holds the rows decides
//! which is selected and what a sort or a page asks for; these only draw
//! it and say what was clicked.

use std::rc::Rc;

use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Div, ElementId, FontWeight, Hsla, MouseButton, Role, SharedString, Stateful,
    Window, div, px,
};

use crate::assets::{IconName, icon};
use crate::theme::{ActiveConduitTheme, ConduitTheme};
use crate::views::focus::{
    ControlExt as _, Ring, key_selection_ring, on_selection, pressed_fill, selection_fill,
};
use crate::views::kit::{Button, ClickHandler};
use crate::views::sidebar::spoken_selection;

/// Which column the rows are sorted by, and which way.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Sort {
    pub column: usize,
    pub descending: bool,
}

/// Whether `key` presses a focused column header: Space or Return, alone.
pub fn activates(key: &gpui_kit::Keystroke) -> bool {
    !key.modifiers.modified() && matches!(key.key.as_str(), "space" | "enter")
}

/// The sort after a click on `clicked`'s header: the same column turns
/// round, another starts ascending (as Finder's list view).
pub fn next_sort(current: Sort, clicked: usize) -> Sort {
    if current.column == clicked {
        Sort {
            column: clicked,
            descending: !current.descending,
        }
    } else {
        Sort {
            column: clicked,
            descending: false,
        }
    }
}

/// The row a key moves the selection to in a list of `len` rows (`at` the
/// selected one, if any). No wrapping, as AppKit's tables; `None` when the
/// key moves nothing.
pub fn row_step(key: &str, at: Option<usize>, len: usize) -> Option<usize> {
    if len == 0 {
        return None;
    }
    let last = len - 1;
    let next = match (key, at) {
        ("down", None) | ("home", _) => 0,
        ("up", None) | ("end", _) => last,
        ("down", Some(i)) => (i + 1).min(last),
        ("up", Some(i)) => i.saturating_sub(1),
        _ => return None,
    };
    (Some(next) != at).then_some(next)
}

/// The 1-based first and last row of `page` (from 1), for the pager's
/// "1–30 of 36"; `(0, 0)` with no rows.
pub fn page_range(page: usize, page_size: usize, total: usize) -> (usize, usize) {
    if total == 0 || page_size == 0 {
        return (0, 0);
    }
    let start = (page.max(1) - 1) * page_size + 1;
    if start > total {
        return (0, 0);
    }
    (start, (start + page_size - 1).min(total))
}

/// The last page there is for `total` rows (1 when there are none).
pub fn last_page(page_size: usize, total: usize) -> usize {
    if page_size == 0 || total == 0 {
        1
    } else {
        total.div_ceil(page_size)
    }
}

/// One column: its title, and its share of the row's width.
#[derive(Clone, Debug)]
pub struct Column {
    pub title: SharedString,
    pub grow: f32,
}

/// A sort or page asked for by a click.
pub type IndexHandler = Rc<dyn Fn(usize, &mut Window, &mut App) + 'static>;

/// The header row: each column a button that sorts by it, the sorted one
/// marked with its direction's chevron.
pub fn header(
    id: &'static str,
    columns: &[Column],
    sort: Sort,
    // What VoiceOver says of the sorted column: (ascending, descending).
    sorted_words: (SharedString, SharedString),
    on_sort: IndexHandler,
    window: &mut Window,
    cx: &mut App,
) -> Stateful<Div> {
    let t = cx.conduit().clone();
    let r = t.roles;
    let m = t.metrics;
    let count = columns.len();
    let mut cells: Vec<AnyElement> = Vec::with_capacity(count);
    for (i, col) in columns.iter().enumerate() {
        let sorted = sort.column == i;
        let click = on_sort.clone();
        cells.push(
            cell(col.grow)
                .id(ElementId::NamedInteger(id.into(), i as u64))
                .role(Role::ColumnHeader)
                .aria_label(col.title.clone())
                .aria_column_index(i + 1)
                .aria_column_count(count)
                .when(sorted, |d| {
                    d.aria_description(if sort.descending {
                        sorted_words.1.clone()
                    } else {
                        sorted_words.0.clone()
                    })
                })
                // A keyboard reaches each column, as it reaches the rows.
                // Space or Return sorts by it through the click GPUI makes
                // of the key's release; the press is only kept from the
                // table's own keys.
                .keyboard_list_item(Ring::Inset(4.), window, cx)
                .on_key_down(move |ev: &gpui_kit::KeyDownEvent, _, cx| {
                    if activates(&ev.keystroke) {
                        cx.stop_propagation();
                    }
                })
                .h_full()
                .gap(px(4.))
                .cursor_pointer()
                .hover(|s| s.bg(r.hover))
                .text_size(px(m.small))
                .font_weight(if sorted {
                    FontWeight::SEMIBOLD
                } else {
                    FontWeight::NORMAL
                })
                .text_color(if sorted { r.text } else { r.text_subtle })
                .child(div().truncate().child(col.title.clone()))
                .when(sorted, |d| {
                    d.child(icon(
                        if sort.descending {
                            IconName::ChevronDown
                        } else {
                            IconName::ChevronUp
                        },
                        10.,
                        r.text_subtle,
                    ))
                })
                .on_click(move |_, window, cx| click(i, window, cx))
                .into_any_element(),
        );
    }
    div()
        .id(id)
        .role(Role::Row)
        .w_full()
        .h(px(m.row_height))
        .flex_none()
        .flex()
        .items_center()
        .border_b_1()
        .border_color(r.divider)
        .children(cells)
}

/// A cell `grow` parts wide, its text cut with an ellipsis.
pub fn cell(grow: f32) -> Div {
    div()
        .flex_grow(grow)
        .flex_shrink(1.)
        .flex_basis(px(0.))
        .min_w_0()
        .px(px(8.))
        .flex()
        .items_center()
}

/// What a row says: its cells' texts (each in its column's share), and
/// what VoiceOver reads for the whole row.
pub struct RowContent {
    pub cells: Vec<(f32, SharedString, bool)>,
    pub spoken: SharedString,
}

/// One row. `selected` draws the selection, darker while the table has the
/// keyboard (`key`), as a source list does; the third value of each cell
/// marks text drawn subdued.
#[allow(clippy::too_many_arguments)]
pub fn row(
    id: impl Into<ElementId>,
    content: RowContent,
    index: usize,
    count: usize,
    selected: bool,
    key: bool,
    t: &ConduitTheme,
) -> Stateful<Div> {
    let r = t.roles;
    let m = t.metrics;
    let fill = selection_fill(t, key);
    let ink = |c: Hsla| on_selection(c, t, selected && key);
    div()
        .id(id)
        .role(Role::Row)
        .aria_label(content.spoken)
        .aria_row_index(index + 1)
        .aria_row_count(count)
        .aria_selected(spoken_selection(selected, key))
        .when(selected && key, |d| d.aria_active_descendant())
        .w_full()
        .h(px(m.row_height))
        .flex_none()
        .flex()
        .items_center()
        .rounded(t.row_radius())
        .cursor_pointer()
        .when(selected, |d| d.bg(fill))
        .when(selected && key, |d| {
            d.relative()
                .child(key_selection_ring(f32::from(t.row_radius()), t))
        })
        .when(!selected, |d| d.hover(|s| s.bg(r.hover)))
        .active(|s| s.bg(pressed_fill(if selected { fill } else { r.hover }, t)))
        .text_size(px(m.control))
        .children(content.cells.into_iter().map(|(grow, text, subdued)| {
            cell(grow)
                .text_color(ink(match (subdued, selected) {
                    (false, _) => r.text,
                    (true, false) => r.text_subtle,
                    // The sidebar's date tone on a selection.
                    (true, true) => r.selected_text_subtle,
                }))
                .child(div().truncate().child(text))
        }))
}

/// The pager under a table: where the page sits in the whole ("1–30 of
/// 36") and Previous/Next, each greyed at its end.
pub struct Pager {
    pub range: SharedString,
    pub previous: SharedString,
    pub next: SharedString,
    pub has_previous: bool,
    pub has_next: bool,
    pub on_previous: ClickHandler,
    pub on_next: ClickHandler,
}

impl Pager {
    pub fn render(self, cx: &App) -> Div {
        let t = cx.conduit();
        div()
            .w_full()
            .flex_none()
            .h(px(t.metrics.control_height + 12.))
            .px(px(8.))
            .flex()
            .items_center()
            .gap(px(8.))
            .border_t_1()
            .border_color(t.roles.divider)
            .child(
                div()
                    .flex_1()
                    .text_size(px(t.metrics.small))
                    .text_color(t.roles.text_subtle)
                    .child(self.range),
            )
            .child(
                Button::new("table-pager-previous", self.previous)
                    .icon(IconName::ChevronLeft)
                    .disabled(!self.has_previous)
                    .on_click(self.on_previous),
            )
            .child(
                Button::new("table-pager-next", self.next)
                    .icon(IconName::ChevronRight)
                    .disabled(!self.has_next)
                    .on_click(self.on_next),
            )
    }
}

/// The table's own keys (arrows, Home, End, Return), only while the
/// keyboard is on the table itself: a header or a button inside it keeps
/// its own. `on_key` answers whether it took the key.
pub fn own_keys(
    table: Stateful<Div>,
    focus: &gpui_kit::FocusHandle,
    on_key: impl Fn(&gpui_kit::KeyDownEvent, &mut Window, &mut App) -> bool + 'static,
) -> Stateful<Div> {
    let own = focus.clone();
    table
        .track_focus(focus)
        .on_key_down(move |ev: &gpui_kit::KeyDownEvent, window, cx| {
            if own.is_focused(window) && on_key(ev, window, cx) {
                cx.stop_propagation();
            }
        })
}

/// A row is pressed as the button goes down, as AppKit selects on mouse
/// down (the click stays for VoiceOver's press).
pub fn selects_on_press(row: Stateful<Div>, index: usize, on_select: IndexHandler) -> AnyElement {
    let press = on_select.clone();
    row.on_mouse_down(MouseButton::Left, move |_, window, cx| {
        press(index, window, cx)
    })
    .on_click(move |_, window, cx| on_select(index, window, cx))
    .into_any_element()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::theme::contrast::contrast_ratio;

    #[test]
    fn a_header_click_sorts_up_then_turns_round_and_another_column_starts_up() {
        let by_name = Sort {
            column: 0,
            descending: false,
        };
        assert_eq!(
            next_sort(by_name, 0),
            Sort {
                column: 0,
                descending: true
            }
        );
        assert_eq!(next_sort(next_sort(by_name, 0), 0), by_name);
        let by_role_down = Sort {
            column: 1,
            descending: true,
        };
        assert_eq!(
            next_sort(by_role_down, 3),
            Sort {
                column: 3,
                descending: false
            }
        );
    }

    #[test]
    fn space_or_return_alone_sorts_by_a_focused_column() {
        let k = |s: &'static str| gpui_kit::Keystroke::parse(s).unwrap();
        assert!(activates(&k("space")));
        assert!(activates(&k("enter")));
        assert!(!activates(&k("cmd-enter")));
        assert!(!activates(&k("down")));
        assert!(!activates(&k("a")));
    }

    struct Headers {
        sorts: Rc<std::cell::Cell<usize>>,
    }

    impl gpui_kit::Render for Headers {
        fn render(
            &mut self,
            window: &mut Window,
            cx: &mut gpui_kit::Context<Self>,
        ) -> impl IntoElement {
            let sorts = self.sorts.clone();
            let columns = [
                Column {
                    title: "Name".into(),
                    grow: 1.,
                },
                Column {
                    title: "Role".into(),
                    grow: 1.,
                },
            ];
            div().size_full().child(header(
                "headers",
                &columns,
                Sort {
                    column: 0,
                    descending: false,
                },
                ("up".into(), "down".into()),
                Rc::new(move |_, _, _| sorts.set(sorts.get() + 1)),
                window,
                cx,
            ))
        }
    }

    /// A press is a key going down and coming up, as the Mac sends it.
    fn press(vcx: &mut gpui_kit::VisualTestContext, key: &'static str) {
        let keystroke = gpui_kit::Keystroke::parse(key).unwrap();
        vcx.simulate_event(gpui_kit::KeyDownEvent {
            keystroke: keystroke.clone(),
            is_held: false,
            prefer_character_input: false,
        });
        vcx.simulate_event(gpui_kit::KeyUpEvent { keystroke });
    }

    #[gpui_kit::test]
    fn one_press_of_space_or_return_on_a_focused_column_sorts_once(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        cx.update(|cx| {
            cx.set_global(crate::theme::ConduitTheme::new(
                "conduit",
                false,
                crate::theme::DesignPrefs::default(),
                gpui_kit::blue(),
            ));
        });
        let sorts = Rc::new(std::cell::Cell::new(0));
        let (_, vcx) = cx.add_window_view({
            let sorts = sorts.clone();
            move |_, _| Headers { sorts }
        });
        vcx.update(|window, cx| window.focus_next(cx));
        vcx.run_until_parked();
        press(vcx, "space");
        assert_eq!(sorts.get(), 1);
        press(vcx, "enter");
        assert_eq!(sorts.get(), 2);
    }

    /// A table holding a focusable button (as its pager's Next Page).
    struct TableWithButton {
        table: gpui_kit::FocusHandle,
        button: gpui_kit::FocusHandle,
        table_keys: Rc<std::cell::Cell<usize>>,
        clicks: Rc<std::cell::Cell<usize>>,
    }

    impl gpui_kit::Render for TableWithButton {
        fn render(&mut self, _: &mut Window, _: &mut gpui_kit::Context<Self>) -> impl IntoElement {
            let (keys, clicks) = (self.table_keys.clone(), self.clicks.clone());
            own_keys(
                div().id("table").size_full(),
                &self.table,
                move |_, _, _| {
                    keys.set(keys.get() + 1);
                    true
                },
            )
            .child(
                div()
                    .id("next-page")
                    .size(px(40.))
                    .track_focus(&self.button)
                    .on_click(move |_, _, _| clicks.set(clicks.get() + 1)),
            )
        }
    }

    #[gpui_kit::test]
    fn return_on_a_focused_button_in_the_table_is_the_button_s(cx: &mut gpui_kit::TestAppContext) {
        let (table_keys, clicks) = (
            Rc::new(std::cell::Cell::new(0)),
            Rc::new(std::cell::Cell::new(0)),
        );
        let (view, vcx) = cx.add_window_view({
            let (table_keys, clicks) = (table_keys.clone(), clicks.clone());
            move |_, cx| TableWithButton {
                table: cx.focus_handle(),
                button: cx.focus_handle(),
                table_keys,
                clicks,
            }
        });
        let button = vcx.read(|cx| view.read(cx).button.clone());
        vcx.update(|window, cx| window.focus(&button, cx));
        vcx.run_until_parked();
        press(vcx, "enter");
        assert_eq!((clicks.get(), table_keys.get()), (1, 0));
        // With the keyboard on the table itself, its keys are its own.
        let table = vcx.read(|cx| view.read(cx).table.clone());
        vcx.update(|window, cx| window.focus(&table, cx));
        vcx.run_until_parked();
        press(vcx, "enter");
        assert_eq!((clicks.get(), table_keys.get()), (1, 1));
    }

    #[test]
    fn arrows_move_the_selection_and_stop_at_the_ends() {
        assert_eq!(row_step("down", None, 3), Some(0));
        assert_eq!(row_step("up", None, 3), Some(2));
        assert_eq!(row_step("down", Some(0), 3), Some(1));
        assert_eq!(row_step("down", Some(2), 3), None);
        assert_eq!(row_step("up", Some(0), 3), None);
        assert_eq!(row_step("home", Some(2), 3), Some(0));
        assert_eq!(row_step("end", Some(0), 3), Some(2));
        assert_eq!(row_step("end", Some(2), 3), None);
        assert_eq!(row_step("down", None, 0), None);
        assert_eq!(row_step("left", Some(1), 3), None);
    }

    #[test]
    fn the_pager_counts_from_one_and_never_past_the_total() {
        assert_eq!(page_range(1, 30, 36), (1, 30));
        assert_eq!(page_range(2, 30, 36), (31, 36));
        assert_eq!(page_range(3, 30, 36), (0, 0));
        assert_eq!(page_range(1, 30, 0), (0, 0));
        assert_eq!(page_range(0, 30, 5), (1, 5));
        assert_eq!(last_page(30, 36), 2);
        assert_eq!(last_page(30, 30), 1);
        assert_eq!(last_page(30, 0), 1);
    }

    #[test]
    fn rows_and_headers_read_in_both_themes() {
        for dark in [false, true] {
            let t = ConduitTheme::new(
                "conduit",
                dark,
                crate::theme::DesignPrefs::default(),
                gpui_kit::rgb(crate::theme::DEFAULT_SYSTEM_ACCENT).into(),
            );
            let page = crate::views::kit::grouped_tones(&t).0;
            // The header's quieter column titles still read on the page.
            assert!(contrast_ratio(t.roles.text_subtle, page) >= 4.5, "{dark}");
            // A selected row's text, and its subdued cells, read on the
            // selection while the table has the keyboard and while it has
            // not.
            for key in [false, true] {
                // Drawn over the pane the table sits on.
                let fill = crate::theme::composite(selection_fill(&t, key), page);
                let text = on_selection(t.roles.text, &t, key);
                let subdued = on_selection(t.roles.selected_text_subtle, &t, key);
                assert!(contrast_ratio(text, fill) >= 4.5, "{dark} {key}");
                assert!(contrast_ratio(subdued, fill) >= 3., "{dark} {key}");
            }
        }
    }
}
