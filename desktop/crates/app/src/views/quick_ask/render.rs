//! How Quick Ask is drawn.

use super::*;
use crate::stores::composer::is_hermes_agent_id;

impl QuickAskView {
    /// Whether the next answer is saved with the chats: not where the account
    /// may have temporary chats alone, but for a Hermes agent's, which are not
    /// that server's.
    pub(super) fn answer_saved(&self, cx: &App) -> bool {
        let next = self.composer_store.read(cx).next_model();
        let session = self.stores.session.read(cx);
        !session.capabilities().temporary_chats_only
            || next.is_some_and(|m| is_hermes_agent_id(&m.id))
    }
}

impl Render for QuickAskView {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let l10n = cx.l10n().clone();
        self.composer.update(cx, |c, cx| {
            c.set_placeholder(&l10n.message_hint_text(), window, cx)
        });
        if self.composer.read(cx).offline {
            self.sync_offline(cx);
        }
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let tint = panel_tint(&t);
        let hairline = with_alpha(r.text, if t.dark { 0.16 } else { 0.10 });
        // The tint and hairline are a native layer under GPUI's (see
        // PanelChrome), so the transcript can fade into them.
        #[cfg(target_os = "macos")]
        let native_chrome = {
            let mut chrome = self.chrome.borrow_mut();
            if chrome.is_none() {
                *chrome = crate::shell::macos::PanelChrome::new(window, f64::from(PANEL_RADIUS));
            }
            if let Some(chrome) = chrome.as_mut() {
                chrome.sync_tint(tint, hairline);
            }
            chrome.is_some()
        };
        #[cfg(not(target_os = "macos"))]
        let native_chrome = { false };
        let ready = self.ready(cx);
        let has_chat = self.chat.is_some();
        let draft = (!self.composer.read(cx).text(cx).trim().is_empty()
            || self.composer_store.read(cx).has_attachments())
            && !self.composer_store.read(cx).uploading();
        // Key caps as the palette's footer draws them ("esc" in words).
        let hint = |keys: &'static str, label: String| {
            div()
                .flex()
                .items_center()
                .gap(px(5.))
                .child(keycap(keys, &t))
                .child(SharedString::from(label))
        };
        let view = cx.entity().downgrade();
        let new_chat = IconButton::new("quick-ask-new-chat", IconName::SquarePen, l10n.new_chat())
            .size(26., 14.)
            .on_click(Rc::new({
                let view = view.clone();
                move |_, window, cx| {
                    let _ = view.update(cx, |v, cx| v.new_chat(window, cx));
                }
            }));
        let open = Button::new("quick-ask-open", l10n.desktop_open_in_conduit())
            .icon(IconName::ArrowUpRight)
            .disabled(!ready || !(has_chat || draft))
            .on_click(Rc::new({
                let view = view.clone();
                move |_, window, cx| {
                    let _ = view.update(cx, |v, cx| v.open_in_conduit(window, cx));
                }
            }));
        let close = IconButton::new("quick-ask-close", IconName::X, l10n.close())
            .size(26., 14.)
            // Esc closes it too: written "esc", as the footer under it
            // writes it (the ⎋ glyph reads as refresh at this size).
            .shortcut(Some(ESC_KEYCAP.into()))
            .on_click(Rc::new({
                let view = view.clone();
                move |_, _, cx| {
                    let _ = view.update(cx, |_, cx| cx.emit(QuickAskEvent::Hide));
                }
            }));
        let footer_note = self.notice.clone();
        div()
            .id("quick-ask")
            .role(Role::Dialog)
            .aria_label(SharedString::from(l10n.desktop_quick_ask_title()))
            .key_context("ConduitQuickAsk")
            .track_focus(&self.focus)
            .capture_key_down(cx.listener(Self::on_key_down))
            .map(|d| self.request_keys(d, cx))
            .map(|d| self.takes_selection(d, cx))
            // Esc's, or the menu's.
            .on_action(
                cx.listener(|this, _: &crate::actions::StopGenerating, _, cx| {
                    match this.esc_key.pressed() {
                        true => cx.emit(QuickAskEvent::Hide),
                        false => this.stop(cx),
                    }
                }),
            )
            // The main window's button under a Hermes answer that failed.
            .on_action(|_: &crate::actions::OpenHermesSettings, _, cx| {
                crate::open_settings(Some(crate::views::settings::Tab::Hermes), cx)
            })
            .on_action(
                cx.listener(|_, _: &crate::actions::CloseWindow, _, cx| {
                    cx.emit(QuickAskEvent::Hide)
                }),
            )
            .map(|d| crate::menus::app_commands(d, &self.settings, &self.stores.speech, cx))
            .size_full()
            .flex()
            .flex_col()
            .child(crate::views::chat::inline_web::frame_start())
            .font_family(ui_font())
            .text_color(r.text)
            .rounded(px(PANEL_RADIUS))
            .when(!native_chrome, |d| {
                d.bg(tint).border_1().border_color(hairline)
            })
            .overflow_hidden()
            .child(
                div()
                    .h(px(40.))
                    .flex_none()
                    .px(px(14.))
                    .flex()
                    .items_center()
                    .gap(px(8.))
                    // Once the answer has scrolled under it, a hairline
                    // closes the header off (as a window's title bar shows
                    // its separator when content scrolls beneath it); the
                    // answer's top edge fades out below it either way. Always
                    // drawn, clear until then, so nothing moves.
                    .border_b_1()
                    .border_color(if self.scrolled(cx) {
                        hairline
                    } else {
                        with_alpha(hairline, 0.)
                    })
                    .child(icon(IconName::Sparkles, 16., r.text_subtle))
                    .child(
                        div()
                            .flex_1()
                            .text_size(px(m.control))
                            .font_weight(gpui_kit::FontWeight::SEMIBOLD)
                            .text_color(r.text_subtle)
                            .child(SharedString::from(l10n.desktop_quick_ask_title())),
                    )
                    .child(new_chat)
                    .child(open)
                    .child(close),
            )
            .child(self.body(cx))
            .child(
                div()
                    .flex_none()
                    .px(px(12.))
                    .pt(px(6.))
                    .child(self.requests_and_composer(window, cx)),
            )
            .child(
                div()
                    .h(px(28.))
                    .flex_none()
                    .px(px(16.))
                    .flex()
                    .items_center()
                    .gap(px(16.))
                    .text_size(px(m.small))
                    .text_color(r.text_subtle)
                    .child(hint("\u{21a9}", l10n.desktop_quick_ask_ask()))
                    .child(hint(ESC_KEYCAP, l10n.close()))
                    .child(div().flex_1())
                    .children(footer_note.map(|n| {
                        div()
                            .id("quick-ask-notice")
                            .role(Role::Status)
                            .aria_label(SharedString::from(n.clone()))
                            // One line is all there is room for.
                            .when(n.contains('\n'), |d| {
                                d.tooltip(conduit_components::views::focus::tooltip_builder(
                                    n.clone().into(),
                                    None,
                                ))
                            })
                            .truncate()
                            .child(SharedString::from(n.replace('\n', " ")))
                    })),
            )
            .child(crate::views::chat::inline_web::frame_end())
    }
}
