//! What a chat's row marks: unread, waiting for the user, or both.

use conduit_protocol::ChatSummary;
use gpui_kit::App;

use super::SidebarView;

impl SidebarView {
    /// Whether chat `chat` waits for the user's answer.
    pub(super) fn chat_waits(&self, chat: &ChatSummary, cx: &App) -> bool {
        chat.awaiting_approval || self.stores.ui_requests.read(cx).waits_in_chat(&chat.id)
    }

    /// Whether chat `chat`'s row marks it: unread (its dot), or an answer
    /// waiting on a card in it.
    pub(super) fn chat_marked(&self, chat: &ChatSummary, cx: &App) -> bool {
        self.shows_unread(chat, cx) || self.chat_waits(chat, cx)
    }

    /// Whether chat `chat`'s row shows the Unread dot: not on the chat on
    /// screen, which is being read, whichever row the keyboard stands on,
    /// unless it was marked unread here, until it is read again.
    pub(super) fn shows_unread(&self, chat: &ChatSummary, cx: &App) -> bool {
        chat.unread
            && (self.stores.navigation.read(cx).selected_chat() != Some(chat.id.as_str())
                || self
                    .stores
                    .chat_list
                    .read(cx)
                    .marked_unread_here
                    .contains(&chat.id))
    }
}
