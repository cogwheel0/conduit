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

    /// Whether an item's form is open, with Save at its lower edge.
    pub fn is_editing(&self) -> bool {
        self.editors.contains_key(&self.section)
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
                .px(px(16.))
                .pb(px(conduit_components::window::TOOLBAR_HEIGHT))
                .text_center()
                .child(icon(section_icon(self.section), 28., r.text_faint))
                .text_size(px(t.metrics.control))
                .text_color(r.text_subtle)
                .says(l.desktop_workspace_select_item())
                .into_any_element(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::shell::sheet::AutoAnswer;
    use conduit_protocol::{WorkspaceKind, methods};

    /// The list's keys go with the list: out of sight, none opens another item or
    /// deletes the one that is open.
    #[gpui_kit::test]
    fn the_lists_keys_rest_while_an_item_stands_alone(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        daemon.returns::<methods::WorkspaceCapabilities>(editor::bench::manages_all());
        daemon.on::<methods::WorkspaceGet>(|asked| {
            let id = asked["id"].clone();
            let detail = editor::bench::detail(
                WorkspaceKind::Skills,
                serde_json::json!({"id": id, "name": "Trail", "content": "Bring a map."}),
            );
            Ok(serde_json::to_value(detail).unwrap())
        });
        // Questions answer "yes" (Delete).
        vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(true))));
        let (pane, page) = vcx.add_window_view(|window, cx| {
            WorkspacePane::new(stores.clone(), WorkspaceSection::Skills, window, cx)
        });
        page.run_until_parked();
        let press = |width: f32, key: &str, page: &mut gpui_kit::VisualTestContext| {
            page.simulate_resize(gpui_kit::size(px(width), px(420.)));
            pane.update_in(page, |p, window, cx| {
                p.list(WorkspaceSection::Skills).items = ["trail", "shore"]
                    .map(|id| WorkspaceItem {
                        kind: WorkspaceKind::Skills,
                        id: id.into(),
                        name: id.into(),
                        subtitle: None,
                        owner_name: None,
                        write_access: true,
                        active: None,
                        public: false,
                        updated_at_ms: None,
                        tags: vec![],
                        external: false,
                        hidden: false,
                        function_count: None,
                    })
                    .into();
                p.open_now(WorkspaceSection::Skills, Some("trail".into()), window, cx);
                window.focus(&p.focus, cx);
            });
            page.run_until_parked();
            page.simulate_keystrokes(key);
            page.run_until_parked();
            let open = pane.read_with(page, |p, cx| {
                let editor = p.editors.get(&WorkspaceSection::Skills)?;
                editor.item_id(cx)
            });
            let deleted = daemon.calls::<methods::WorkspaceDelete>().len();
            (open, deleted)
        };
        let delete = if cfg!(target_os = "macos") {
            "cmd-backspace"
        } else {
            "delete"
        };
        let (trail, shore) = (Some("trail".to_string()), Some("shore".to_string()));
        assert_eq!(press(443., "down", page), (trail.clone(), 0));
        assert_eq!(press(443., delete, page), (trail, 0));
        // Beside the list they act.
        assert_eq!(press(700., "down", page), (shore, 0));
        assert_eq!(press(700., delete, page).1, 1);
    }
}
