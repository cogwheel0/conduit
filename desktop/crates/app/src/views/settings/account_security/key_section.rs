//! How the API key's section is drawn.

use super::*;

impl AccountSecurityPane {
    pub(super) fn api_key_section(
        &self,
        l10n: &L10n,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let security = self.security.as_ref()?;
        let unknown = (self.unknown).then(|| l10n.desktop_account_change_outcome_unknown());
        let outcome: Vec<AnyElement> = [
            ("api-key-note-unknown", 0, unknown),
            ("api-key-note-told", self.key_actions, self.key_told(l10n)),
        ]
        .into_iter()
        .filter_map(|(id, attempt, text)| Some(note_row(id, text?, attempt, cx)))
        .collect();
        if !security.api_key_offered {
            // What the last action came to stays, without controls.
            return (!outcome.is_empty()).then(|| {
                settings_section(l10n.api_key(), None, outcome, cx)
                    .debug_selector(|| "api-key-outcome".into())
                    .into_any_element()
            });
        }
        if self.key_unread {
            return Some(self.key_unread_section(l10n, cx));
        }
        // A change whose outcome is not known: nothing is shown as current
        // until the read after it lands.
        if self.unknown && self.key_checking {
            return None;
        }
        let view = cx.entity().downgrade();
        let on = |f: fn(&mut Self, &mut Window, &mut Context<Self>)| -> ClickHandler {
            let view = view.clone();
            Rc::new(move |_: &ClickEvent, window: &mut Window, cx: &mut App| {
                let _ = view.update(cx, |v, cx| f(v, window, cx));
            })
        };
        let t = cx.conduit().clone();
        let busy = self.key_busy();
        let mut note = None;
        let control = if security.has_api_key {
            let shown = self.key.clone();
            let kind = shown.as_ref().map(|_| self.key_is);
            // What is shown, or what a read would show, is a hint.
            let hint = match kind {
                Some(kind) => kind == Shown::Hint,
                None => security.api_key_shown_once,
            };
            note = match kind {
                Some(Shown::NewOnce) => Some(l10n.desktop_account_api_key_shown_once()),
                _ if hint => Some(l10n.desktop_account_api_key_hint_note()),
                _ => None,
            };
            let value = div()
                .id("account-api-key-value")
                .min_w_0()
                .font_family(mono_font())
                .text_size(px(t.metrics.control))
                .line_height(relative(1.4))
                .text_color(if shown.is_some() {
                    t.roles.text
                } else {
                    t.roles.text_subtle
                })
                // Hidden to VoiceOver too: only the word for it is read.
                .role(Role::Label)
                .aria_label(match &shown {
                    Some(key) => SharedString::from(key.clone()),
                    None => l10n.desktop_account_api_key_hidden().into(),
                })
                .child(match &shown {
                    Some(key) => SharedString::from(key.clone()),
                    None => SharedString::from("••••••••••••••••"),
                });
            let reveal = Button::new(
                "account-api-key-show",
                match kind {
                    // Nothing shows it again: it goes for good.
                    Some(Shown::NewOnce) => l10n.desktop_done(),
                    Some(Shown::Hint) => l10n.desktop_account_api_key_hide_hint(),
                    Some(Shown::Key) => l10n.desktop_account_api_key_hide(),
                    None if hint => l10n.desktop_account_api_key_show_hint(),
                    None => l10n.desktop_account_api_key_show(),
                },
            )
            .disabled(busy)
            .on_click(on(|s, _, cx| s.toggle_key(cx)));
            let copy = self.can_copy().then(|| {
                Button::new("account-api-key-copy", l10n.desktop_account_api_key_copy())
                    .icon(conduit_components::assets::IconName::Copy)
                    .disabled(busy)
                    .on_click(on(|s, _, cx| s.copy_key(cx)))
            });
            let buttons = div().flex().flex_wrap().justify_end().gap(px(8.));
            // Copy comes first for a key that can only be copied now.
            let buttons = if kind == Some(Shown::NewOnce) {
                buttons.children(copy).child(reveal)
            } else {
                buttons.child(reveal).children(copy)
            };
            div()
                .debug_selector(|| "api-key-held".into())
                .flex()
                .flex_col()
                .items_end()
                .gap(px(8.))
                .child(value)
                .child(
                    buttons
                        .child(
                            Button::new(
                                "account-api-key-new",
                                l10n.desktop_account_api_key_create_new(),
                            )
                            .disabled(busy)
                            .on_click(on(|s, _, cx| s.create_key(cx))),
                        )
                        .child(
                            Button::new("account-api-key-delete", l10n.desktop_delete_ellipsis())
                                .disabled(busy)
                                .on_click(on(|s, window, cx| s.delete_key(window, cx))),
                        ),
                )
                .into_any_element()
        } else {
            Button::new(
                "account-api-key-create",
                l10n.desktop_account_api_key_create(),
            )
            .disabled(busy)
            .on_click(on(|s, _, cx| s.create_key(cx)))
            .into_any_element()
        };
        let note = note.map(|text| note_row("api-key-note-shown", text, 0, cx));
        let row = settings_row(
            Some(IconName::KeyRound),
            l10n.api_key(),
            Some(l10n.desktop_account_api_key_description().into()),
            control,
            cx,
        )
        .debug_selector(|| "api-key-row".into())
        .into_any_element();
        Some(
            settings_section(
                l10n.api_key(),
                None,
                std::iter::once(row)
                    .chain(outcome)
                    .chain(note)
                    .chain(self.key_sign_in_rows(l10n, cx))
                    .collect(),
                cx,
            )
            .into_any_element(),
        )
    }

    /// Create API Key was refused for a sign-in too old: the line with Sign
    /// In Again, and that one failing. Shown whether or not the status could
    /// be read.
    pub(super) fn key_sign_in_rows(&self, l10n: &L10n, cx: &mut Context<Self>) -> Vec<AnyElement> {
        if !self.key_sign_in_first {
            return vec![];
        }
        let view = cx.entity().downgrade();
        let again = Button::new(
            "account-api-key-sign-in-again",
            l10n.desktop_two_step_sign_in_again(),
        )
        .disabled(!self.can_sign_in_again())
        .on_click(Rc::new(
            move |_: &ClickEvent, _: &mut Window, cx: &mut App| {
                let _ = view.update(cx, |v, cx| v.sign_in_again(cx));
            },
        ));
        let text = l10n.desktop_account_api_key_sign_in_again();
        // Shown to everyone: the refusal doesn't say how they signed in.
        let sso = l10n.desktop_account_api_key_sign_in_again_sso();
        let row = settings_row(None, text, Some(sso.into()), again, cx)
            .debug_selector(|| "key-sign-in-first".into())
            .into_any_element();
        let failed = self.key_sign_in_failed.then(|| {
            div()
                .debug_selector(|| "key-sign-in-failed".into())
                .child(note_row(
                    "api-key-note-sign-in",
                    l10n.desktop_action_failed(),
                    0,
                    cx,
                ))
                .into_any_element()
        });
        std::iter::once(row).chain(failed).collect()
    }

    /// What the last key action came to.
    fn key_told(&self, l10n: &L10n) -> Option<String> {
        Some(match self.key_note? {
            KeyNote::Created => l10n.desktop_account_api_key_created(),
            KeyNote::Deleted => l10n.desktop_account_api_key_deleted(),
            KeyNote::Copied => l10n.desktop_copied(),
            KeyNote::Failed => l10n.desktop_action_failed(),
        })
    }

    /// The key's status could not be read after a key action: its own Try
    /// Again in place of controls that may be out of date.
    fn key_unread_section(&self, l10n: &L10n, cx: &mut Context<Self>) -> AnyElement {
        let view = cx.entity().downgrade();
        let retry = Button::new("account-api-key-retry", l10n.desktop_try_again())
            .disabled(self.key_busy())
            .on_click(Rc::new(
                move |_: &ClickEvent, _: &mut Window, cx: &mut App| {
                    let _ = view.update(cx, |v, cx| v.read_key_status(cx));
                },
            ));
        let text = if self.unknown {
            l10n.desktop_account_change_unverified()
        } else {
            l10n.desktop_server_status_failed()
        };
        // One failure is told at a time: the action's shows once this is read.
        let told = (self.key_note != Some(KeyNote::Failed))
            .then(|| self.key_told(l10n))
            .flatten()
            .map(|text| note_row("api-key-note-told", text, self.key_actions, cx));
        let row = settings_row(None, text, None, retry.into_any_element(), cx)
            .debug_selector(|| "api-key-unread".into())
            .into_any_element();
        let rows = told
            .into_iter()
            .chain([row])
            .chain(self.key_sign_in_rows(l10n, cx))
            .collect();
        settings_section(l10n.api_key(), None, rows, cx).into_any_element()
    }
}

/// `id` is the note's own: VoiceOver hears each again only when it changes,
/// or answers another `attempt`.
fn note_row(id: &'static str, text: String, attempt: u64, cx: &App) -> AnyElement {
    div()
        .id(id)
        .px(px(12.))
        .py(px(10.))
        .child(forms::form_note_answered(text, false, attempt, cx))
        .into_any_element()
}
