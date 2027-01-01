//! NotePane's banner and link bar, moved out of pane.rs whole.

use std::cell::Cell;

use gpui_kit::{Div, Pixels, Stateful};

use super::*;

/// What keeps the text in its place as a banner comes and goes.
#[derive(Default)]
pub(super) struct Still {
    /// Whether one lies over the text's lower edge. Decided as the page is first shown,
    /// whatever a banner says later: above the text is only one that was there then and
    /// asked nothing.
    low: Option<bool>,
    /// The room at the text's end for the highest of those. It stays once that is gone,
    /// or a note at its end would move.
    pub(super) room: Rc<Cell<Pixels>>,
    /// The height of the one that lies there now.
    height: Rc<Cell<Pixels>>,
}

impl Still {
    /// Its banner has a place of its own.
    pub(super) fn another_page(&mut self) {
        self.low = None;
    }
}

impl NotePane {
    pub(super) fn ask_link(
        &mut self,
        current: Option<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let placeholder = cx.l10n().desktop_link_placeholder();
        let input = cx.new(|cx| InputState::new(window, cx).placeholder(placeholder));
        if let Some(url) = &current {
            input.update(cx, |i, cx| i.set_value(url.clone(), window, cx));
        }
        let sub = cx.subscribe_in(&input, window, |this, input, e: &InputEvent, window, cx| {
            if let InputEvent::PressEnter { .. } = e {
                let url = input.read(cx).value().to_string();
                this.apply_link(Some(url), window, cx);
            }
        });
        self._subscriptions.push(sub);
        let focus = input.read(cx).focus_handle(cx);
        window.focus(&focus, cx);
        self.link = Some(LinkPrompt { input, current });
        cx.notify();
    }

    pub(super) fn apply_link(
        &mut self,
        url: Option<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.link = None;
        let url = url.map(normalize_url);
        self.editor.update(cx, |e, cx| e.set_link(url, cx));
        let focus = self.editor.read(cx).focus.clone();
        window.focus(&focus, cx);
        cx.notify();
    }

    /// ⌘K's field, while it asks (the E2E).
    pub fn link_field_for_tests(&self) -> Option<Entity<InputState>> {
        self.link.as_ref().map(|l| l.input.clone())
    }

    /// Types `url` into ⌘K's field and applies it (the E2E).
    pub fn apply_link_for_tests(&mut self, url: &str, window: &mut Window, cx: &mut Context<Self>) {
        self.apply_link(Some(url.to_string()), window, cx);
    }

    pub(super) fn cancel_link(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.link = None;
        let focus = self.editor.read(cx).focus.clone();
        window.focus(&focus, cx);
        cx.notify();
    }

    /// [text], with the banner over its lower edge, if there is one to lie there.
    pub(super) fn over_text(
        &mut self,
        text: Stateful<Div>,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> Div {
        let (room, was) = (self.still.room.clone(), self.still.height.clone());
        let pane = cx.entity().downgrade();
        let banner = self.banner(t, true, cx).map(|banner| {
            div()
                .absolute()
                .bottom_0()
                .left_0()
                .right_0()
                .occlude()
                .child(banner)
        });
        div()
            .relative()
            .flex_1()
            .min_h_0()
            .flex()
            .flex_col()
            .on_children_prepainted(move |bounds, window, _| {
                // The text, and the banner.
                let height = bounds.get(1).map(|b| b.size.height).unwrap_or_default();
                if was.replace(height) != height {
                    room.set(room.get().max(height));
                    let pane = pane.clone();
                    window.on_next_frame(move |_, cx| {
                        pane.update(cx, |_, cx| cx.notify()).ok();
                    });
                }
            })
            .child(text)
            .children(banner)
    }

    /// How far above the page's lower edge its own controls reach: the line with the word
    /// count, and a banner on it.
    pub fn free_end(&self) -> f32 {
        super::FOOTER + f32::from(self.still.height.get())
    }

    /// The banner, where it has its place: [low], over the text, or above it.
    pub(super) fn banner(
        &mut self,
        t: &ConduitTheme,
        low: bool,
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
                l.note_recovered(),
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
        } else if self.copy.shown() {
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
            self.still.low = Some(true);
            return None;
        };
        if low != *self.still.low.get_or_insert(!actions.is_empty()) {
            return None;
        }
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
                .map(|d| if low { d.border_t_1() } else { d.border_b_1() })
                .border_color(r.divider)
                .debug_selector(|| "note-banner".into())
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
