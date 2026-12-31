//! A message the server doesn't have yet, or didn't get: fainter on its way, and
//! with Retry under it once it wasn't sent.

use std::rc::Rc;

use conduit_components::theme::ConduitTheme;
use conduit_components::views::kit::Button;
use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::prelude::*;
use gpui_kit::{Action, AnyElement, App, ClickEvent, Context, SharedString, Window, div, px};

use super::{ChannelPane, MessageCommand};
use crate::l10n::L10n;
use crate::stores::channel::sending;

/// What a button of a message does.
pub type Press = Rc<dyn Fn(&ClickEvent, &mut Window, &mut App)>;

/// What became of a message.
pub struct Unsent<'a> {
    pub id: &'a str,
    pub failed: bool,
    /// Why it wasn't sent, in the server's words.
    pub reason: Option<&'a str>,
    /// It stands on the right, as the user's own do there.
    pub own: bool,
    pub retry: Press,
}

/// `content` with what became of it.
pub fn content(content: AnyElement, state: Unsent, l: &L10n, t: &ConduitTheme) -> AnyElement {
    if !state.failed {
        return div().opacity(0.6).child(content).into_any_element();
    }
    let reason = state.reason.map(str::trim).filter(|r| !r.is_empty());
    let text = match reason {
        Some(reason) => format!("{} · {reason}", l.native_chat_page_not_sent()),
        None => l.native_chat_page_not_sent(),
    };
    div()
        .flex()
        .flex_col()
        .when(state.own, |d| d.items_end())
        .gap(px(3.))
        .child(content)
        .child(
            div()
                .flex()
                .items_center()
                .gap(px(8.))
                .child(
                    div()
                        .min_w_0()
                        .text_size(px(t.metrics.caption))
                        .text_color(t.roles.danger)
                        .child(SharedString::from(text)),
                )
                .child(
                    Button::new(format!("send-again-{}", state.id), l.retry())
                        .on_click(state.retry),
                ),
        )
        .into_any_element()
}

/// Its right-click menu.
pub fn menu(
    menu: NativeMenu,
    failed: bool,
    item: impl Fn(MessageCommand) -> Box<dyn Action>,
    l: &L10n,
) -> NativeMenu {
    let copy =
        |menu: NativeMenu| menu.menu(l.desktop_channel_copy_text(), item(MessageCommand::Copy));
    if !failed {
        return copy(menu);
    }
    copy(menu.menu(l.retry(), item(MessageCommand::Retry)))
        .separator()
        .menu(l.channel_message_delete(), item(MessageCommand::LetGo))
}

impl ChannelPane {
    /// The name the user's own message has until the server's copy comes.
    pub(super) fn my_name(&self, cx: &App) -> String {
        let user = (self.stores.accounts.read(cx).active()).and_then(|a| a.user.as_ref());
        (user.and_then(|u| u.name.clone())).unwrap_or_default()
    }

    /// Both stay until it is known what comes of the message, though the pane may
    /// go: its words then go back to its box.
    pub(super) fn follow_post(
        &mut self,
        answer: futures::channel::oneshot::Receiver<Option<sending::Unsent>>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.words.update(cx, |w, _| w.posts());
        let (words, store) = (self.words.clone(), self.store.clone());
        cx.spawn_in(window, async move |_, cx| {
            let unsent = answer.await.ok().flatten();
            drop(store);
            let _ = cx.update(|window, cx| {
                words.update(cx, |w, cx| {
                    w.posted();
                    if let Some(unsent) = unsent {
                        w.not_sent(unsent);
                        if w.shown.is_some() {
                            w.put_back(window, cx);
                        }
                    }
                });
            });
        })
        .detach();
    }

    /// Retry on message `id`, which wasn't sent.
    pub fn send_again(&mut self, id: &str, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(answer) = self.store.update(cx, |s, cx| s.send_again(id, cx)) {
            self.follow_post(answer, window, cx);
        }
    }
}
