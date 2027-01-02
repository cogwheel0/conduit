//! What is open over the message box, and whose Esc it is.

use super::*;

impl ChatComposer {
    /// A `/`, `@`, `#` or `$` menu, a prompt's form, a panel or the model
    /// picker is open, or the editor is expanded (Esc closes that first).
    pub fn has_popup(&self) -> bool {
        self.menu.is_some()
            || self.form.is_some()
            || self.picker.is_some()
            || self.panel.is_some()
            || self.expanded
    }

    /// Whether something open over the composer is drawn, a picker that fades out too.
    pub fn popup_drawn(&self) -> bool {
        self.has_popup() || self.picker_drawn.get()
    }

    /// Whether the keyboard is in the prompt's form or the panel that is open.
    pub fn form_has_keyboard(&self, window: &Window, cx: &App) -> bool {
        (self.form.is_some() || self.panel.is_some())
            && self.form_focus.contains_focused(window, cx)
    }

    /// What the Web Page panel's field says, while that is open.
    #[cfg(test)]
    pub fn web_page_url(&self, cx: &App) -> Option<String> {
        match &self.panel {
            Some(Panel::WebPage(panel)) => Some(panel.url.read(cx).value().to_string()),
            _ => None,
        }
    }

    /// Closes the model picker and the `/`, `@`, `#` or `$` menu, wherever the keyboard is
    /// and without moving it.
    pub fn close_lists(&mut self, cx: &mut Context<Self>) {
        let menu = self.menu.take().is_some();
        let picker = self.picker.take();
        if picker.is_some() {
            self.leaving_picker = picker;
            cx.emit(ChatComposerEvent::PickerChanged);
        } else if !menu {
            return;
        }
        cx.notify();
    }

    /// Whether Esc is for something here: open now, or closed by the very press that is being
    /// dispatched. A key taken before everyone else still reaches the window's first listener.
    pub fn takes_esc(&self) -> bool {
        self.has_popup() || self.esc_taken.get()
    }

    /// `key`, being dispatched, was for something here.
    pub(super) fn keep_key(&self, key: &str, cx: &mut App) {
        if key == "escape" {
            self.esc_taken.set(true);
            let taken = self.esc_taken.clone();
            // Until this key's dispatch is over.
            cx.defer(move |_| taken.set(false));
        }
    }
}
