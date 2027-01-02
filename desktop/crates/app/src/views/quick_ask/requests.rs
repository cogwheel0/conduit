//! What waits on the user in Quick Ask's chat, above its message box: the
//! cards of `ui.request` that name it ([`ApprovalsView`]) and Open WebUI's own
//! questions ([`PromptCard`]). The main window shows them only with that chat
//! open.

use std::cell::Cell;
use std::rc::Rc;

use gpui_kit::prelude::*;
use gpui_kit::{
    App, Context, Div, Entity, FocusHandle, Stateful, Subscription, Window, canvas, div, px,
};

use super::QuickAskView;
use crate::actions::{AllowRequest, DenyRequest, FocusComposer};
use crate::stores::Stores;
use crate::stores::session::{Backend, SessionStore};
use crate::views::approvals::ApprovalsView;
use crate::views::chat::prompt::PromptCard;

/// What the panel's height holds beside a card and the message box: the
/// header, the footer, the padding over the card, the gap under it and the
/// panel's hairline.
const AROUND: f32 = 40. + 28. + 6. + ApprovalsView::DOCK_GAP + 2.;
/// A card's buttons and a line of what it asks.
const LEAST_ROOM: f32 = 96.;

pub struct Requests {
    pub approvals: Entity<ApprovalsView>,
    pub prompt: Entity<PromptCard>,
    /// Holds the cards: whether the keyboard is in one.
    pub focus: FocusHandle,
    /// The message box's height as last drawn.
    composer_height: Rc<Cell<f32>>,
}

impl Requests {
    pub fn new(stores: &Stores, window: &mut Window, cx: &mut Context<QuickAskView>) -> Self {
        let approvals = cx.new(|cx| {
            let mut view = ApprovalsView::new(stores.clone(), window, cx);
            view.quick_ask = true;
            view
        });
        let prompt = cx.new(|cx| PromptCard::new(window, cx));
        Self {
            approvals,
            prompt,
            focus: cx.focus_handle(),
            composer_height: Rc::default(),
        }
    }
}

/// The demo's exchange goes with it: ended by a connection, it changes no account.
pub(super) fn follow_session(
    stores: &Stores,
    window: &mut Window,
    cx: &mut Context<QuickAskView>,
) -> Subscription {
    let in_demo = |session: &SessionStore, cx: &App| session.backend(cx) == Some(Backend::Demo);
    let mut demo = in_demo(stores.session.read(cx), cx);
    cx.observe_in(&stores.session, window, move |this, session, window, cx| {
        let was = demo;
        demo = in_demo(session.read(cx), cx);
        if was && !demo {
            this.forget(window, cx);
        }
        // Where its model answers can be another place now.
        this.sync_offline(cx);
        cx.notify();
    })
}

/// Which of the cards is on screen: one at a time.
#[derive(Clone, Copy, PartialEq)]
enum ShownCard {
    Approval,
    Prompt,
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

    /// The one card that is drawn, and that the shortcuts go to.
    fn shown_card(&self, cx: &App) -> Option<ShownCard> {
        if self.requests.approvals.read(cx).has_request(cx) {
            Some(ShownCard::Approval)
        } else if self.chat.is_some() && self.requests.prompt.read(cx).has_prompt(cx) {
            Some(ShownCard::Prompt)
        } else {
            None
        }
    }

    /// Whether the keyboard is in the card on screen.
    pub(super) fn card_has_keyboard(&self, window: &Window, cx: &App) -> bool {
        self.shown_card(cx).is_some() && self.requests.focus.contains_focused(window, cx)
    }

    /// ⌥⌘↩ / ⌥⌘⌫, as in the main window: the card on screen. One it can't
    /// take (a form not filled in yet) does nothing.
    fn answer_request(&mut self, allow: bool, cx: &mut Context<Self>) {
        match self.shown_card(cx) {
            Some(ShownCard::Approval) => {
                (self.requests.approvals)
                    .update(cx, |a, cx| if allow { a.allow(cx) } else { a.deny(cx) });
            }
            Some(ShownCard::Prompt) => {
                self.requests.prompt.update(cx, |p, cx| {
                    if allow {
                        p.primary(cx)
                    } else {
                        p.secondary(cx)
                    }
                });
            }
            None => {}
        }
    }

    pub(super) fn request_keys(&self, panel: Stateful<Div>, cx: &Context<Self>) -> Stateful<Div> {
        panel
            .on_action(cx.listener(|this, _: &AllowRequest, _, cx| this.answer_request(true, cx)))
            .on_action(cx.listener(|this, _: &DenyRequest, _, cx| this.answer_request(false, cx)))
            // A card's editor closed: typing goes to this message box, not
            // the main window's.
            .on_action(
                cx.listener(|this, _: &FocusComposer, window, cx| this.focus_composer(window, cx)),
            )
    }

    /// The first waiting card over the message box. The window doesn't grow
    /// for it, so it gets the room the message box leaves, and the message
    /// box stays small beside it.
    pub(super) fn requests_and_composer(&mut self, window: &Window, cx: &mut Context<Self>) -> Div {
        let shown = self.shown_card(cx);
        (self.composer).update(cx, |c, cx| c.set_crowded(shown.is_some(), cx));
        let height = self.requests.composer_height.clone();
        let room = f32::from(window.viewport_size().height) - AROUND - height.get();
        let room = Some(px(room.max(LEAST_ROOM)));
        self.requests.approvals.update(cx, |a, _| a.room = room);
        self.requests.prompt.update(cx, |p, _| p.room = room);
        let view = cx.entity().downgrade();
        let measured = canvas(
            move |bounds, _, cx| {
                let now = f32::from(bounds.size.height);
                if height.replace(now) != now {
                    let view = view.clone();
                    cx.defer(move |cx| {
                        let _ = view.update(cx, |_, cx| cx.notify());
                    });
                }
            },
            |_, _, _, _| {},
        );
        let prompt = self.chat.is_some() && shown != Some(ShownCard::Approval);
        div()
            .child(
                div()
                    .track_focus(&self.requests.focus)
                    .child(self.requests.approvals.clone())
                    .when(prompt, |d| d.child(self.requests.prompt.clone())),
            )
            .child(
                div()
                    .relative()
                    .debug_selector(|| "quick-ask-composer".into())
                    .child(self.composer.clone())
                    .child(measured.absolute().inset_0()),
            )
    }
}
