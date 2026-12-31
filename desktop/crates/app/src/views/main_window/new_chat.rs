//! A new chat on a model of its own.

use super::*;
use crate::stores::composer::HERMES_DEFAULT_AGENT;
use crate::stores::navigation::{HermesChatLeft, NavigationStore};

impl MainWindow {
    /// A pinned model in the sidebar: a new chat, with that model picked
    /// once the composer shows the new chat.
    pub fn new_chat_with_model(
        &mut self,
        model_id: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if !self.shows_main(cx) {
            return;
        }
        self.new_chat(false, window, cx);
        self.pick_for_new_chat(model_id, cx);
    }

    /// The new chat in place of a deleted Hermes chat is the one the sidebar's own
    /// button would start.
    pub(super) fn hermes_chat_left(
        &mut self,
        _: Entity<NavigationStore>,
        _: &HermesChatLeft,
        cx: &mut Context<Self>,
    ) {
        if self.sidebar.read(cx).composes_hermes(cx) {
            self.pick_for_new_chat(HERMES_DEFAULT_AGENT, cx);
        }
    }

    fn pick_for_new_chat(&self, model_id: &str, cx: &mut Context<Self>) {
        let store = self.chat_pane.read(cx).composer.read(cx).composer.clone();
        let id = model_id.to_string();
        // The pin is the model the message goes to: a one-message `@` model
        // and a comparison chosen before go.
        cx.defer(move |cx| {
            store.update(cx, |c, cx| {
                c.set_mention(None, cx);
                c.clear_compare(cx);
                c.select_model(&id, cx)
            })
        });
    }
}
