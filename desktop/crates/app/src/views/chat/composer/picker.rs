//! The model picker's rows, and the room a menu has.

use super::*;

impl ChatComposer {
    /// The picker's rows as drawn ([`crate::stores::composer::picker_rows`]).
    pub(super) fn picker_rows(&self, cx: &App) -> Vec<crate::stores::composer::PickerRow> {
        let Some(picker) = self.picker.as_ref().or(self.leaving_picker.as_ref()) else {
            return vec![];
        };
        let query = picker.search.read(cx).value().to_string();
        let Some(list) = self.composer.read(cx).picker_list() else {
            return vec![];
        };
        crate::stores::composer::picker_rows(
            list,
            &query,
            picker.more,
            &cx.l10n().model_picker_coding_agents(),
            cx.l10n(),
        )
    }

    /// The models the arrows step through, in the order drawn.
    pub(super) fn picker_models(&self, cx: &App) -> Vec<ModelSummary> {
        self.picker_rows(cx)
            .into_iter()
            .filter_map(|r| match r {
                crate::stores::composer::PickerRow::Model(m) => Some(m),
                crate::stores::composer::PickerRow::Heading(_) => None,
            })
            .collect()
    }

    /// A row under the picker's list: a label, its value, a trailing glyph.
    pub(super) fn picker_footer_row(
        &self,
        id: impl Into<ElementId>,
        label: String,
        value: Option<String>,
        glyph: IconName,
        t: &ConduitTheme,
        on_click: impl Fn(&gpui_kit::ClickEvent, &mut Window, &mut App) + 'static,
    ) -> AnyElement {
        let r = t.roles;
        let m = t.metrics;
        let name = match &value {
            Some(v) => format!("{label}: {v}"),
            None => label.clone(),
        };
        div()
            .id(id)
            .role(Role::Button)
            .aria_label(SharedString::from(name))
            .min_h(px(m.row_height + 6.))
            .px(px(8.))
            .flex()
            .flex_none()
            .items_center()
            .gap(px(8.))
            .rounded(px(7.))
            .cursor_pointer()
            .hover(|s| s.bg(r.overlay_hover))
            .child(
                div()
                    .flex_1()
                    .text_size(px(m.control))
                    .text_color(r.text)
                    .child(SharedString::from(label)),
            )
            .when_some(value, |d, v| {
                d.child(
                    div()
                        .text_size(px(m.control))
                        .text_color(r.text_subtle)
                        .child(SharedString::from(v)),
                )
            })
            .child(icon(glyph, 13., r.text_subtle))
            .on_click(on_click)
            .into_any_element()
    }
}

/// What a drawn menu keeps clear of the message box and of the window's edge, together.
const MENU_MARGINS: f32 = 14.;

/// How high a menu may be that would like `most`, with `room` from the window's edge to
/// what it hangs from: what doesn't fit scrolls in it.
pub(crate) fn menu_height(room: f32, most: f32) -> f32 {
    (room - MENU_MARGINS).clamp(0., most)
}

/// The least height of the model picker: its search, a model or two and a footer row. With
/// less room over a tall draft it covers the message box's upper lines.
const PICKER_LEAST: f32 = 200.;

/// How high the model picker may be with `room`, and how far that takes it past its place.
pub(super) fn picker_height(room: f32) -> (f32, f32) {
    let fits = menu_height(room, 460.);
    let height = fits.max(PICKER_LEAST);
    (height, height - fits)
}

impl ChatComposer {
    /// The room over what hangs `bottom` above the composer's lower edge, its gap included.
    pub(super) fn room_over(&self, bottom: f32) -> f32 {
        let frame = self.frame_bounds.get();
        frame.map_or(f32::MAX, |frame| f32::from(frame.bottom()) - bottom + 6.)
    }

    /// The room over the message box, as last drawn.
    pub(super) fn room_above(&self) -> f32 {
        let frame = self.frame_bounds.get();
        frame.map_or(f32::MAX, |frame| f32::from(frame.top()))
    }

    /// The `/`, `@`, `#` or `$` menu in its place over the message box. A
    /// click beside it closes it, as one beside the model picker does.
    pub(super) fn hung_menu(
        at: gpui_kit::Point<gpui_kit::Pixels>,
        menu: impl IntoElement,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        conduit_components::views::overlays::popover_above(at, t.overlay_radius(), menu)
            .on_mouse_down_out(cx.listener(|this, _: &gpui_kit::MouseDownEvent, _, cx| {
                this.menu = None;
                cx.notify();
            }))
            .into_any_element()
    }
}
