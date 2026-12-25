//! The model picker's footer rows, moved out of `composer.rs` whole.

use super::*;

impl ChatComposer {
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

impl ChatComposer {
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
