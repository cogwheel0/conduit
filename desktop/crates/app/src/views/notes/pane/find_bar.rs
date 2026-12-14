//! The note's Find bar, moved out of `pane.rs` whole.

use super::*;

impl NotePane {
    pub(super) fn find_bar(
        &mut self,
        t: &ConduitTheme,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let input = self.find.clone()?;
        let l = self.l(cx);
        crate::views::forms::follow_placeholder(&input, l.desktop_find_in_note(), window, cx);
        let r = t.roles;
        let (count, current) = {
            let e = self.editor.read(cx);
            (e.find.matches.len(), e.find.current)
        };
        let query = input.read(cx).value().to_string();
        let status = if query.is_empty() {
            String::new()
        } else if count == 0 {
            l.desktop_find_no_matches()
        } else {
            l.desktop_position_of(&(current + 1).to_string(), &count.to_string())
        };
        let focused = input.read(cx).focus_handle(cx).is_focused(window);
        let editor = self.editor.downgrade();
        let step = |forward: bool| -> ClickHandler {
            let editor = editor.clone();
            Rc::new(move |_, _, cx| {
                editor.update(cx, |e, cx| e.find_step(forward, cx)).ok();
            })
        };
        let entity = cx.entity().downgrade();
        Some(
            div()
                .id("note-find-bar")
                .role(Role::Search)
                // Esc is Stop Generating's (bound after Kit's, and its
                // app listener ends the dispatch): taken first here, as
                // the chat's Find bar does, so Esc in the field closes it.
                .capture_action(cx.listener(|this, _: &StopGenerating, window, cx| {
                    this.close_find(window, cx);
                    cx.stop_propagation();
                }))
                .w_full()
                .flex()
                .items_center()
                .gap(px(8.))
                .px(px(16.))
                .py(px(6.))
                .border_b_1()
                .border_color(r.divider)
                .child(
                    div()
                        .w(px(260.))
                        .child(conduit_components::views::sidebar::search_pill(
                            Some(
                                bare_input(&input, l.desktop_find_in_note(), t.metrics.control)
                                    .accessibility_id("note-find-field")
                                    .into_any_element(),
                            ),
                            focused,
                            t,
                            cx.strings(),
                            None,
                        )),
                )
                .child(
                    div()
                        .min_w(px(80.))
                        .text_size(px(t.metrics.small + 0.5))
                        .text_color(r.text_subtle)
                        .child(status),
                )
                .child(
                    IconButton::new(
                        "note-find-previous",
                        IconName::ChevronUp,
                        l.desktop_find_previous(),
                    )
                    .size(26., 14.)
                    .shortcut(Some(
                        crate::keymap::shown(&crate::keymap::fixed_stroke(
                            crate::keymap::FixedCommand::FindPrevious,
                        ))
                        .into(),
                    ))
                    .disabled(count == 0)
                    .on_click(step(false)),
                )
                .child(
                    IconButton::new(
                        "note-find-next",
                        IconName::ChevronDown,
                        l.desktop_find_next(),
                    )
                    .size(26., 14.)
                    .shortcut(Some(
                        crate::keymap::shown(&crate::keymap::fixed_stroke(
                            crate::keymap::FixedCommand::FindNext,
                        ))
                        .into(),
                    ))
                    .disabled(count == 0)
                    .on_click(step(true)),
                )
                .child(div().flex_1())
                .child(
                    Button::new("note-find-done", l.desktop_done()).on_click(Rc::new(
                        move |_, window, cx| {
                            entity.update(cx, |p, cx| p.close_find(window, cx)).ok();
                        },
                    )),
                )
                .into_any_element(),
        )
    }
}
