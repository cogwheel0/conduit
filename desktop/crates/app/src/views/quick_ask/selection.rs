//! The words selected in an answer: what its menu's Ask Conduit and Copy do here.

use gpui_kit::{Div, Stateful};

use super::*;
use crate::actions::{AskConduit, CopySelection};

impl QuickAskView {
    /// The app's own handlers are the main window's.
    pub(super) fn takes_selection(
        &self,
        panel: Stateful<Div>,
        cx: &Context<Self>,
    ) -> Stateful<Div> {
        panel
            .on_action(cx.listener(|this, _: &AskConduit, window, cx| {
                if let Some(text) = this.selected(cx) {
                    this.composer
                        .update(cx, |c, cx| c.give_text(&text, window, cx));
                }
            }))
            .on_action(cx.listener(|this, _: &CopySelection, _, cx| {
                if let Some(text) = this.selected(cx) {
                    cx.write_to_clipboard(gpui_kit::ClipboardItem::new_string(text));
                }
            }))
    }

    fn selected(&self, cx: &App) -> Option<String> {
        self.shown_transcript()?.read(cx).selected_reply_text(cx)
    }
}
