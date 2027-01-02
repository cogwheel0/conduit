//! What is typed on the page and not saved.

use conduit_protocol::AppSettingsPatch;
use gpui_kit::{App, Context, Window};

use super::{PROMPT, PersonalizationPane};
use crate::stores::unsaved;
use crate::views::forms;

impl PersonalizationPane {
    pub(super) fn prompt_typed(&self, cx: &App) -> bool {
        self.system_prompt.read(cx).value() != self.stored_prompt.as_str()
    }

    pub(super) fn take_prompt(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if let Some([typed, stored]) = unsaved::take(&self.typist, PROMPT, cx).as_deref() {
            self.stored_prompt = stored.clone();
            (self.system_prompt).update(cx, |s, cx| s.set_value(typed, window, cx));
        }
    }

    /// The memory editor holds other words than it opened with.
    pub(super) fn memory_typed(&self, cx: &App) -> bool {
        let settings = self.stores.app_settings.read(cx).settings();
        // The path is shown, and sent, with Advanced on.
        let path = (settings.advanced_features_enabled).then(|| self.memory_path.read(cx).value());
        (self.editor.as_ref()).is_some_and(|editor| {
            editor.failed
                || editor.opened_with != *self.memory_input.read(cx).value()
                || path.is_some_and(|path| path != editor.opened_path.as_str())
        })
    }

    pub(super) fn image_typed(&self, cx: &App) -> bool {
        let typed = forms::text(&self.image_model, cx);
        if self.image_sent.as_ref() == Some(&typed) {
            return false;
        }
        let settings = self.stores.app_settings.read(cx).settings();
        let saved = settings.open_router_image_generation_model.as_deref();
        // Until the settings are there, it was empty.
        let saved = saved.filter(|_| self.image_filled).unwrap_or_default();
        typed != saved.trim()
    }

    /// Settings closes, or is somebody else's now.
    pub(super) fn keep_prompt(&self, cx: &mut App) {
        if self.prompt_typed(cx) {
            let typed = self.system_prompt.read(cx).value().to_string();
            let words = vec![typed, self.stored_prompt.clone()];
            unsaved::keep(self.typist.clone(), PROMPT, words, cx);
        }
    }

    pub fn save_image_model(&mut self, cx: &mut Context<Self>) {
        let model = forms::text(&self.image_model, cx);
        // Before the settings are in, an empty field is no choice: nothing
        // is cleared.
        if model.is_empty() && !self.stores.app_settings.read(cx).loaded {
            return;
        }
        let patch = if model.is_empty() {
            AppSettingsPatch {
                clear: vec!["openRouterImageGenerationModel".into()],
                ..Default::default()
            }
        } else {
            AppSettingsPatch {
                open_router_image_generation_model: Some(model.clone()),
                ..Default::default()
            }
        };
        self.image_sent = Some(model.clone());
        let saved = (self.stores.app_settings).update(cx, |s, cx| s.save(patch, cx));
        cx.spawn(async move |this, cx| {
            let _ = saved.await;
            // Saved, the settings have it by now; refused, it is unsaved.
            let _ = this.update(cx, |s: &mut Self, _| {
                s.image_sent.take_if(|sent| *sent == model);
            });
        })
        .detach();
    }
}
