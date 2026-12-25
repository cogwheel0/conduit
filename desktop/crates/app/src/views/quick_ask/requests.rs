//! What waits on the user in Quick Ask's chat, above its message box: the
//! cards of `ui.request` that name it ([`ApprovalsView`]) and Open WebUI's own
//! questions ([`PromptCard`]). The main window shows them only with that chat
//! open.

use gpui_kit::prelude::*;
use gpui_kit::{Context, Div, Entity, Stateful, Window, div};

use super::QuickAskView;
use crate::actions::{AllowRequest, DenyRequest};
use crate::stores::Stores;
use crate::views::approvals::ApprovalsView;
use crate::views::chat::prompt::PromptCard;

pub struct Requests {
    pub approvals: Entity<ApprovalsView>,
    pub prompt: Entity<PromptCard>,
}

impl Requests {
    pub fn new(stores: &Stores, window: &mut Window, cx: &mut Context<QuickAskView>) -> Self {
        let approvals = cx.new(|cx| {
            let mut view = ApprovalsView::new(stores.clone(), window, cx);
            view.quick_ask = true;
            view
        });
        let prompt = cx.new(|cx| PromptCard::new(window, cx));
        Self { approvals, prompt }
    }
}

impl QuickAskView {
    /// The cards follow the chat Quick Ask has, also under a new id and while
    /// the panel is hidden.
    pub(super) fn follow_requests(&mut self, cx: &mut Context<Self>) {
        let chat = self.chat_id(cx);
        (self.stores.ui_requests).update(cx, |u, cx| u.set_quick_chat(chat, cx));
        let store = self.chat.as_ref().map(|c| c.store.clone());
        (self.requests.prompt).update(cx, |p, cx| p.follow(store, cx));
    }

    /// ⌥⌘↩ / ⌥⌘⌫, as in the main window: the first card on screen.
    fn answer_request(&mut self, allow: bool, cx: &mut Context<Self>) {
        let answered = (self.requests.approvals)
            .update(cx, |a, cx| if allow { a.allow(cx) } else { a.deny(cx) });
        if !answered {
            self.requests.prompt.update(cx, |p, cx| {
                if allow {
                    p.primary(cx)
                } else {
                    p.secondary(cx)
                }
            });
        }
    }

    pub(super) fn request_keys(&self, panel: Stateful<Div>, cx: &Context<Self>) -> Stateful<Div> {
        panel
            .on_action(cx.listener(|this, _: &AllowRequest, _, cx| this.answer_request(true, cx)))
            .on_action(cx.listener(|this, _: &DenyRequest, _, cx| this.answer_request(false, cx)))
    }

    pub(super) fn request_cards(&self) -> Div {
        div()
            .child(self.requests.approvals.clone())
            .when(self.chat.is_some(), |d| {
                d.child(self.requests.prompt.clone())
            })
    }
}
