//! The page of a chat that couldn't be read.

use std::rc::Rc;

use conduit_components::theme::ConduitTheme;
use conduit_components::views::kit::Button;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, Context, Entity, Global, Role, SharedString, div, px};

use super::{ChatPane, send_refusal};
use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::chat::ChatStore;
use crate::stores::navigation::hermes_session_of;
use crate::views::hermes_sign_in;

/// That `store`'s chat couldn't be read, why where that is known, and what helps:
/// Try Again, or signing in where the sign-in at its Hermes has ended. None while
/// there is something of it to show.
pub(super) fn page(
    stores: &Stores,
    store: &Entity<ChatStore>,
    t: &ConduitTheme,
    cx: &App,
) -> Option<AnyElement> {
    let l10n = cx.l10n();
    let error = store.read(cx).not_loaded()?.clone();
    let signed_out = hermes_session_of(store.read(cx).chat_id()).is_some()
        && crate::stores::hermes_signed_out(&error);
    let failed = l10n.desktop_chat_load_failed();
    let why = match signed_out {
        true => format!("{}.", l10n.hermes_error_gateway_sign_in()),
        false => send_refusal::or_by_code(
            failed.clone(),
            Some(&error.code),
            error.args.get("reason").map(String::as_str),
            l10n,
        ),
    };
    let text = if why == failed {
        failed
    } else {
        format!("{failed} {why}")
    };
    let store = store.downgrade();
    Some(
        div()
            .id("chat-not-loaded")
            .debug_selector(|| "chat-not-loaded".into())
            .flex_1()
            .flex()
            .flex_col()
            .items_center()
            .justify_center()
            .gap(px(10.))
            .child(
                div()
                    .id("chat-not-loaded-text")
                    .role(Role::Status)
                    .aria_label(SharedString::from(text.clone()))
                    .max_w(px(420.))
                    .text_center()
                    .text_size(px(t.metrics.body))
                    .text_color(t.roles.text_subtle)
                    .child(SharedString::from(text)),
            )
            .child(match signed_out {
                true => hermes_sign_in::button("chat-not-loaded-sign-in", stores, cx),
                false => Button::new("chat-not-loaded-retry", l10n.desktop_try_again()).on_click(
                    Rc::new(move |_, _, cx| {
                        let _ = store.update(cx, |s, cx| s.fetch(cx));
                    }),
                ),
            })
            .into_any_element(),
    )
}

/// What the notification clicked last calls its chat.
struct ToldName {
    chat: String,
    name: String,
}

impl Global for ToldName {}

/// A clicked notification opens `chat`, which it calls `name`.
pub(crate) fn told_name(chat: String, name: String, cx: &mut App) {
    cx.set_global(ToldName { chat, name });
}

/// What the sidebar calls the chat of `s`, for its page while the chat itself
/// isn't read; where the sidebar doesn't know it, as after a start, the notification
/// that opened it.
pub(super) fn listed_title(stores: &Stores, s: &ChatStore, cx: &App) -> Option<String> {
    let id = s.chat_id();
    let listed = match hermes_session_of(id) {
        Some(session) => {
            let areas = stores.areas.read(cx);
            areas.hermes_session(session).map(|s| s.title.clone())
        }
        None => stores.chat_list.read(cx).find(id).map(|c| c.title.clone()),
    };
    listed.filter(|title| !title.trim().is_empty()).or_else(|| {
        // It can be older than the chat's id of today.
        let told = cx.try_global::<ToldName>()?;
        (stores.router.read(cx).resolve(&told.chat) == id).then(|| told.name.clone())
    })
}

impl ChatPane {
    /// The connection or the server is back.
    pub(super) fn read_failed_chat_again(&mut self, cx: &mut Context<Self>) {
        if let Some(chat) = &self.chat {
            chat.store.update(cx, |s, cx| s.read_failed_again(cx));
        }
    }
}
