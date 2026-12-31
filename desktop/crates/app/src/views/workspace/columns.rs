//! The list and the open item beside each other, or, where there is no room for
//! both, the item alone with a way back, as Notes has it.

use conduit_components::views::kit::Button;

use super::*;

/// The narrowest an item's form gets beside the list.
const FORM_MIN: f32 = 360.;

impl WorkspacePane {
    /// Whether the open item stands without the list.
    pub(super) fn item_alone(&self, window: &Window, cx: &App) -> bool {
        self.editors.contains_key(&self.section)
            && crate::views::main_window::PaneWidth::of(window, cx) < LIST_WIDTH + FORM_MIN
    }

    fn back_to_list(&self, cx: &mut Context<Self>) -> impl IntoElement + use<> {
        let section = self.section;
        let label = crate::views::sidebar::workspace_label(section, cx.l10n());
        let pane = cx.entity().downgrade();
        div().flex_none().flex().px(px(24.)).pt(px(10.)).child(
            Button::new("workspace-back", label)
                .icon(IconName::ChevronLeft)
                .on_click(Rc::new(move |_, window, cx| {
                    let _ = pane.update(cx, |p, cx| {
                        p.after_discard(window, cx, move |p, window, cx| {
                            p.editors.remove(&section);
                            p.selected.remove(&section);
                            window.focus(&p.focus, cx);
                            cx.notify();
                        })
                    });
                })),
        )
    }

    pub(super) fn editor_column(&mut self, alone: bool, cx: &mut Context<Self>) -> AnyElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let l = cx.l10n().clone();
        match self.editors.get(&self.section).cloned() {
            Some(editor) => div()
                .flex_1()
                .min_w_0()
                .h_full()
                .flex()
                .flex_col()
                .when(alone, |d| d.child(self.back_to_list(cx)))
                // The form fills what it is given: what the way back leaves.
                .child(div().flex_1().min_h_0().child(editor.any()))
                .into_any_element(),
            None => div()
                .id("workspace-no-selection")
                .role(Role::Status)
                .flex_1()
                .min_w_0()
                .h_full()
                .flex()
                .flex_col()
                .items_center()
                .justify_center()
                .gap(px(8.))
                .pb(px(conduit_components::window::TOOLBAR_HEIGHT))
                .child(icon(section_icon(self.section), 28., r.text_faint))
                .text_size(px(t.metrics.control))
                .text_color(r.text_subtle)
                .says(l.desktop_workspace_select_item())
                .into_any_element(),
        }
    }
}
