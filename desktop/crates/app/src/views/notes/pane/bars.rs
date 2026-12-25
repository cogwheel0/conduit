//! NotePane's banner and link bar, moved out of pane.rs whole.

use super::*;

impl NotePane {
    pub(super) fn banner(
        &mut self,
        t: &ConduitTheme,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let l = self.l(cx);
        let r = t.roles;
        let entity = cx.entity().downgrade();
        let (text, actions): (String, Vec<AnyElement>) = if let Some(refusal) = self.refused {
            let text = match refusal {
                Refusal::ReadOnly => l.note_access_revoked_notice(),
                Refusal::PageMissing => l.note_page_missing_notice(),
            };
            let (keep, discard) = (entity.clone(), entity.clone());
            (
                text,
                vec![
                    Button::new("note-save-own", l.note_save_as_own_note())
                        .primary()
                        .on_click(Rc::new(move |_, _, cx| {
                            keep.update(cx, |p, cx| p.save_as_own_note(cx)).ok();
                        }))
                        .into_any_element(),
                    Button::new("note-discard", l.note_discard_changes())
                        .on_click(Rc::new(move |_, window, cx| {
                            discard
                                .update(cx, |p, cx| p.discard_changes(window, cx))
                                .ok();
                        }))
                        .into_any_element(),
                ],
            )
        } else if self.recovered {
            let dismiss = entity.clone();
            (
                l.desktop_note_recovered(),
                vec![
                    Button::new("note-recovered-ok", l.desktop_done())
                        .on_click(Rc::new(move |_, _, cx| {
                            dismiss
                                .update(cx, |p, cx| {
                                    p.recovered = false;
                                    cx.notify();
                                })
                                .ok();
                        }))
                        .into_any_element(),
                ],
            )
        } else if self.copy_shown() {
            let (open, dismiss) = (entity.clone(), entity.clone());
            (
                l.desktop_note_copy_kept(),
                vec![
                    Button::new("note-copy-open", l.desktop_note_open_copy())
                        .on_click(Rc::new(move |_, _, cx| {
                            open.update(cx, |p, cx| p.open_copy(cx)).ok();
                        }))
                        .into_any_element(),
                    Button::new("note-copy-ok", l.desktop_done())
                        .on_click(Rc::new(move |_, _, cx| {
                            dismiss.update(cx, |p, cx| p.dismiss_copy(cx)).ok();
                        }))
                        .into_any_element(),
                ],
            )
        } else if let Some(detail) = &self.detail
            && !detail.summary.can_edit
        {
            let text = match &detail.summary.owner {
                _ if detail.summary.access_unverified => l.note_access_unverified_notice(),
                Some(owner) => l.library_note_shared_by(owner),
                None => l.note_read_only_notice(),
            };
            (text, vec![])
        } else {
            return None;
        };
        let _ = window;
        Some(
            div()
                .id("note-banner")
                .role(Role::Status)
                .aria_label(SharedString::from(text.clone()))
                .w_full()
                .flex()
                .items_center()
                .gap(px(10.))
                .px(px(16.))
                .py(px(8.))
                .bg(raised_fill(t))
                .border_b_1()
                .border_color(r.divider)
                .child(icon(IconName::Info, 15., r.text_subtle))
                .child(
                    div()
                        .flex_1()
                        .min_w_0()
                        .text_size(px(t.metrics.control))
                        .text_color(r.text)
                        .child(text),
                )
                .children(actions)
                .into_any_element(),
        )
    }

    pub(super) fn link_bar(
        &mut self,
        t: &ConduitTheme,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let prompt = self.link.as_ref()?;
        let l = self.l(cx);
        let r = t.roles;
        let input = prompt.input.clone();
        let has_link = prompt.current.is_some();
        let focused = input.read(cx).focus_handle(cx).is_focused(window);
        let entity = cx.entity().downgrade();
        let (apply, remove, cancel) = (entity.clone(), entity.clone(), entity.clone());
        let value = input.clone();
        Some(
            div()
                .id("note-link-bar")
                .role(Role::Group)
                // Esc cancels, as in the Find bar (Stop Generating's).
                .capture_action(cx.listener(|this, _: &StopGenerating, window, cx| {
                    this.cancel_link(window, cx);
                    cx.stop_propagation();
                }))
                .aria_label(l.desktop_note_link())
                .w_full()
                .flex()
                .items_center()
                .gap(px(8.))
                .px(px(16.))
                .py(px(6.))
                .border_b_1()
                .border_color(r.divider)
                .child(icon(IconName::Link, 14., r.text_subtle))
                .child(
                    div().flex_1().min_w_0().max_w(px(420.)).child(
                        field_frame(focused, t.metrics.control_height - 4., cx).child(
                            div().flex_1().min_w_0().child(
                                bare_input(&input, l.desktop_link_placeholder(), t.metrics.control)
                                    .accessibility_id("note-link-field"),
                            ),
                        ),
                    ),
                )
                .when(has_link, |d| {
                    d.child(
                        Button::new("note-link-remove", l.desktop_remove_link()).on_click(Rc::new(
                            move |_, window, cx| {
                                remove
                                    .update(cx, |p, cx| p.apply_link(None, window, cx))
                                    .ok();
                            },
                        )),
                    )
                })
                .child(
                    Button::new("note-link-cancel", l.cancel()).on_click(Rc::new(
                        move |_, window, cx| {
                            cancel.update(cx, |p, cx| p.cancel_link(window, cx)).ok();
                        },
                    )),
                )
                .child(
                    Button::new("note-link-apply", l.desktop_add_link())
                        .primary()
                        .on_click(Rc::new(move |_, window, cx| {
                            let url = value.read(cx).value().to_string();
                            apply
                                .update(cx, |p, cx| p.apply_link(Some(url), window, cx))
                                .ok();
                        })),
                )
                .into_any_element(),
        )
    }
}
