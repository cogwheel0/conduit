//! The editor's fields as it follows them, and its header rows.

use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::{Context, Entity, Subscription, Window};

use super::HermesConnectionSheet;
use crate::views::forms::{self, HeaderRow};

impl HermesConnectionSheet {
    /// Follows `input`: Return saves, an edit clears what was said about the
    /// form and, when it changes who asks, reads the profiles again.
    pub(super) fn watch(
        &mut self,
        input: &Entity<InputState>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Subscription {
        cx.subscribe_in(
            input,
            window,
            |this: &mut Self, _, e: &InputEvent, window, cx| match e {
                InputEvent::PressEnter { .. } if this.can_save(cx) => this.save(window, cx),
                InputEvent::Change => {
                    this.note = None;
                    this.error = None;
                    this.header_error = None;
                    this.header_error_row = None;
                    this.profiles_changed(window, cx);
                    cx.notify();
                }
                _ => {}
            },
        )
    }

    /// A new header row (name, then its value, masked as on a phone).
    pub(super) fn header_row(&mut self, window: &mut Window, cx: &mut Context<Self>) -> HeaderRow {
        // The fields are labelled; no placeholders restating the labels.
        let name = forms::input("", false, window, cx);
        let value = forms::input("", true, window, cx);
        let watched = vec![
            self.watch(&name, window, cx),
            self.watch(&value, window, cx),
        ];
        HeaderRow {
            name,
            value,
            watched,
        }
    }
}
