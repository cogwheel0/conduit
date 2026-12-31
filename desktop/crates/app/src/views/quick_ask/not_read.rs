//! Quick Ask's chat after a read of it failed.

use gpui_kit::{Context, Subscription};

use super::QuickAskView;
use crate::stores::Stores;
use crate::stores::session::SessionEvent;

/// The server is back while the network never went.
pub(super) fn follow_server(stores: &Stores, cx: &mut Context<QuickAskView>) -> Subscription {
    cx.subscribe(&stores.session, |this, _, event, cx| match event {
        SessionEvent::ServerBack => this.read_failed_chat_again(cx),
    })
}

impl QuickAskView {
    /// What kept its chat from being read may be over: it is read again, and says
    /// so anew if that fails too.
    pub(super) fn read_failed_chat_again(&mut self, cx: &mut Context<Self>) {
        if let Some(chat) = &self.chat
            && chat.store.read(cx).load_failed.is_some()
        {
            self.notice = None;
            chat.store.update(cx, |s, cx| s.read_failed_again(cx));
            cx.notify();
        }
    }
}
