//! The user's own messages: on the screen from the press on, and what became of each
//! until Hermes has it. The daemon keeps them, and says so with the room's rows.

use conduit_protocol::{HermesRoomSendState, HermesRoomUnsentRef, RpcMethod};
use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::{Action, ClipboardItem, MouseButton, MouseDownEvent};

use super::*;
use crate::stores::hermes_admin::{Opened, follow::tell};
use crate::views::channels::{MessageCommand, MessageMenu, unsent};

impl HermesRoomPane {
    /// Sends what is typed. The field is free at once: the daemon puts the words in the
    /// room, and gives them to Hermes in the order they were written.
    pub fn send(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let typed = self.text(cx);
        let Some(view) = self.view(cx) else {
            return;
        };
        let ready = view.room.is_some() && view.running && !view.gone;
        if typed.trim().is_empty() || !ready {
            return;
        }
        // Sent to the room as it is shown: on the connection it was read on.
        let message = HermesRoomMessage {
            room_id: self.room_id.clone(),
            text: typed.trim().to_string(),
            connection: view.connection.clone(),
        };
        let Some(rpc) = self.stores.hermes_rooms.read(cx).rpc() else {
            return;
        };
        self.input.update(cx, |s, cx| s.set_value("", window, cx));
        self.text_changed(cx);
        self.list.set_follow_mode(FollowMode::Tail);
        self.list.scroll_to_end();
        let call = rpc.call::<methods::HermesRoomsSend>(&message);
        let (stores, key) = (self.stores.clone(), self.key.clone());
        let opened = stores.hermes_admin.read(cx).opened();
        cx.spawn(async move |_, cx: &mut AsyncApp| {
            if let Err(e) = call.await {
                log::warn!("hermes.rooms.send: {e}");
                cx.update(|cx| {
                    (stores.hermes_rooms).update(cx, |h, cx| h.give_back(&key, &typed, cx));
                    say_failed(&stores, &opened, &e, cx);
                });
            }
        })
        .detach();
    }

    /// Runs an item of an own message's menu.
    pub fn run_message(&mut self, menu: &MessageMenu, cx: &mut Context<Self>) {
        let key = menu.message_id.as_str();
        match menu.command {
            MessageCommand::Retry => self.ask::<methods::HermesRoomsSendAgain>(key, cx),
            MessageCommand::LetGo => self.ask::<methods::HermesRoomsDropUnsent>(key, cx),
            MessageCommand::Copy => {
                let item = (self.view(cx)).and_then(|v| v.items.iter().find(|i| i.key == key));
                if let Some(text) = item.map(|i| i.text.clone()) {
                    cx.write_to_clipboard(ClipboardItem::new_string(text));
                }
            }
            _ => {}
        }
    }

    fn ask<M: RpcMethod<Params = HermesRoomUnsentRef>>(&self, key: &str, cx: &mut Context<Self>)
    where
        M::Result: Send + 'static,
    {
        let rooms = self.stores.hermes_rooms.read(cx);
        let Some(rpc) = rooms.rpc() else {
            return;
        };
        let call = rpc.call::<M>(&HermesRoomUnsentRef {
            room_id: self.room_id.clone(),
            key: key.to_string(),
            connection: self.view(cx).and_then(|v| v.connection.clone()),
        });
        let stores = self.stores.clone();
        let opened = stores.hermes_admin.read(cx).opened();
        cx.spawn(async move |_, cx: &mut AsyncApp| {
            if let Err(e) = call.await {
                log::warn!("{}: {e}", M::NAME);
                cx.update(|cx| say_failed(&stores, &opened, &e, cx));
            }
        })
        .detach();
    }

    pub(super) fn own_message(
        &self,
        item: &HermesRoomItemDto,
        t: &ConduitTheme,
        l: &L10n,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let (r, m) = (t.roles, t.metrics);
        let bubble = div()
            .px(px(14.))
            .py(px(9.))
            .rounded(px(18.))
            .bg(r.bubble)
            .text_size(px(m.body))
            .line_height(relative(m.leading - 0.05))
            .text_color(r.text)
            .child(SharedString::from(item.text.clone()))
            .into_any_element();
        let failed = item.send == Some(HermesRoomSendState::Failed);
        let shown = match item.send {
            None => bubble,
            Some(_) => {
                let (pane, key) = (cx.entity().downgrade(), item.key.clone());
                let state = unsent::Unsent {
                    id: &item.key,
                    failed,
                    reason: item.detail.as_deref(),
                    own: true,
                    retry: Rc::new(move |_, _, cx| {
                        let _ = pane
                            .update(cx, |p, cx| p.ask::<methods::HermesRoomsSendAgain>(&key, cx));
                    }),
                };
                unsent::content(bubble, state, l, t)
            }
        };
        div()
            .id(ElementId::Name(
                format!("hermes-room-own-{}", item.key).into(),
            ))
            .role(Role::Article)
            .aria_label(SharedString::from(item.text.clone()))
            .w_full()
            .pt(px(10.))
            .pb(px(4.))
            .pl(px(60.))
            .flex()
            .justify_end()
            .child(div().max_w(relative(0.78)).child(shown))
            .when(item.send.is_some(), |d| {
                let (key, l) = (item.key.clone(), l.clone());
                d.on_mouse_down(MouseButton::Right, move |e: &MouseDownEvent, window, cx| {
                    let position = e.position;
                    let item = |command| -> Box<dyn Action> {
                        Box::new(MessageMenu {
                            message_id: key.clone(),
                            command,
                            in_thread: false,
                            position,
                        })
                    };
                    unsent::menu(NativeMenu::new(), failed, item, &l).show(position, window, cx);
                })
            })
            .into_any_element()
    }
}

fn say_failed(stores: &Stores, opened: &Opened, error: &conduit_daemon::RpcError, cx: &mut App) {
    let text = hermes_rooms::failure_text(error, &cx.l10n().clone());
    tell(stores, opened, NoticeLevel::Warning, text, cx);
}
