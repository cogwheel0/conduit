//! The account's status: its emoji and message, set and cleared.

use super::*;

impl ProfilePane {
    /// The status fields as typed.
    pub(super) fn typed_status(&self, cx: &App) -> (String, String) {
        (
            forms::raw(&self.status_emoji, cx),
            forms::raw(&self.status_message, cx),
        )
    }

    pub(super) fn fill_status(
        &self,
        profile: &ProfileDto,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let values = [
            (&self.status_emoji, profile.status_emoji.clone()),
            (&self.status_message, profile.status_message.clone()),
        ];
        for (input, value) in values {
            input.update(cx, |s, cx| {
                s.set_value(value.unwrap_or_default(), window, cx)
            });
        }
    }

    /// Set Status (the emoji and message as typed), or Clear Status. It shows at once;
    /// refused, the one before does, and what was typed is there again.
    pub fn set_status(&mut self, clear: bool, window: &mut Window, cx: &mut Context<Self>) {
        if self.busy || self.status_out {
            return;
        }
        let Some(before) = self.profile.clone().filter(|p| p.status_editable) else {
            return;
        };
        let edit = if clear {
            ProfileStatusEdit::default()
        } else {
            ProfileStatusEdit {
                emoji: forms::text(&self.status_emoji, cx),
                message: forms::text(&self.status_message, cx),
            }
        };
        let call = self.rpc(cx).call::<methods::ProfileSetStatus>(&edit);
        let typed = self.typed_status(cx);
        self.status_out = true;
        self.status_note = None;
        if let Some(profile) = &mut self.profile {
            let given = |text: &String| Some(text.clone()).filter(|t| !t.is_empty());
            profile.status_emoji = given(&edit.emoji);
            profile.status_message = given(&edit.message);
            let shown = profile.clone();
            self.fill_status(&shown, window, cx);
        }
        let sent = self.typed_status(cx);
        cx.notify();
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = call.await;
                let _ = this.update_in(cx, |s, window, cx| {
                    s.status_out = false;
                    match result {
                        Ok(profile) => {
                            // Typed over while it was out: the typing stays.
                            if s.typed_status(cx) == sent {
                                s.fill_status(&profile, window, cx);
                            }
                            // The rest of it can be from before another change.
                            if let Some(shown) = &mut s.profile {
                                shown.status_emoji = profile.status_emoji;
                                shown.status_message = profile.status_message;
                            }
                            s.status_note = Some(true);
                            s.stores.accounts.update(cx, |a, cx| a.refresh(cx));
                        }
                        Err(e) => {
                            log::warn!("profile.setStatus: {e}");
                            let written = crate::stores::rpc::was_written(&e);
                            s.status_note = Some(written);
                            if !written {
                                let inputs =
                                    [(&s.status_emoji, &typed.0), (&s.status_message, &typed.1)];
                                if s.typed_status(cx) == sent {
                                    for (input, text) in inputs {
                                        input.update(cx, |i, cx| {
                                            i.set_value(text.clone(), window, cx)
                                        });
                                    }
                                }
                                if let Some(profile) = &mut s.profile {
                                    profile.status_emoji = before.status_emoji;
                                    profile.status_message = before.status_message;
                                }
                            }
                        }
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    /// Status: its emoji and message, Set Status and Clear Status. Only
    /// where the server lets accounts set one.
    pub(super) fn status_group(
        &self,
        p: &ProfileDto,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        if !p.status_editable {
            return None;
        }
        let rows = vec![
            field(
                l10n.desktop_status_emoji(),
                &self.status_emoji,
                None,
                None,
                window,
                cx,
            )
            .into_any_element(),
            field(
                l10n.desktop_status_message(),
                &self.status_message,
                None,
                None,
                window,
                cx,
            )
            .into_any_element(),
        ];
        let view = cx.entity().downgrade();
        let set = Button::new("profile-status-set", l10n.desktop_set_status())
            .primary()
            .disabled(self.busy || self.status_out)
            .on_click(Rc::new({
                let view = view.clone();
                move |_, window, cx| {
                    let _ = view.update(cx, |v, cx| v.set_status(false, window, cx));
                }
            }));
        let has_status = p
            .status_emoji
            .as_deref()
            .is_some_and(|e| !e.trim().is_empty())
            || p.status_message
                .as_deref()
                .is_some_and(|m| !m.trim().is_empty());
        let clear = Button::new("profile-status-clear", l10n.desktop_clear_status())
            .disabled(self.busy || self.status_out || !has_status)
            .on_click(Rc::new(move |_, window, cx| {
                let _ = view.update(cx, |v, cx| v.set_status(true, window, cx));
            }));
        let note = self.status_note.map(|ok| match ok {
            true => forms::form_note(l10n.desktop_status_updated(), true, cx),
            false => forms::form_error("profile-status-error", l10n.desktop_action_failed(), cx),
        });
        Some(
            div()
                .flex()
                .flex_col()
                .gap(px(8.))
                .child(conduit_components::views::kit::group_title(
                    l10n.account_status(),
                    cx,
                ))
                .child(form_group(rows, cx))
                .children(note)
                .child(controls::buttons(vec![
                    clear.into_any_element(),
                    set.into_any_element(),
                ]))
                .into_any_element(),
        )
    }
}
