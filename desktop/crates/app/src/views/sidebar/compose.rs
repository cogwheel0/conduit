//! The button at the bottom right of the sidebar.

use super::*;
use crate::actions::NewChatWithModel;
use crate::stores::composer::HERMES_DEFAULT_AGENT;

impl SidebarView {
    /// Beside Hermes's own list the button starts a chat with Hermes, as in
    /// the phones' Hermes tab. With one list (no switcher) it is New Chat.
    pub(in crate::views) fn composes_hermes(&self, cx: &App) -> bool {
        self.shown_history(cx) == Some(History::Hermes)
    }

    pub(super) fn compose(&self, cx: &App) -> ClickHandler {
        if !self.composes_hermes(cx) {
            return Rc::new(|_, window, cx| window.dispatch_action(Box::new(NewChat), cx));
        }
        Rc::new(|_, window, cx| {
            let model_id = HERMES_DEFAULT_AGENT.into();
            window.dispatch_action(Box::new(NewChatWithModel { model_id }), cx)
        })
    }
}
