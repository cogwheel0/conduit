//! Hermes Bot Mode and Group Chats' commands, wherever they are asked: a
//! bot's row (open its Bot Chat), a room's row and its context menu, the
//! Rooms heading's New Room, the room's toolbar, its Info sheet and its
//! timeline (Continue, a decision card).
//!
//! As the phone's (`hermes_bot_tile.dart`, `hermes_rooms_section.dart`,
//! `hermes_room_page.dart`): a bot opens its permanent Bot Chat; a room
//! opens in the main pane; Room Info… shows its purpose, notes, who
//! answers and its bots; Stop All Work stops what its bots are doing;
//! Disband Room… asks first, then ends it for good. The daemon does the
//! work (`hermes.bots.*`, `hermes.rooms.*`); here a command is sent and a
//! failure said in the phone's words ("Hermes refused: …" with Hermes's
//! own reason when it gave one).

use conduit_daemon::RpcError;
use conduit_protocol::{
    HermesBotRef, HermesRoomAnswer, HermesRoomContinue, HermesRoomRef, NoticeLevel, methods,
};
use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::{Action, App, AsyncApp, Window};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::stores::hermes_admin::follow::{tell, unless_left};
use crate::stores::navigation::{AreaItem, Selection};

/// One command on a room.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum RoomCommand {
    /// Room Info… (its sheet).
    Info,
    /// Rename… (the Info sheet, its name field first).
    Rename,
    StopWork,
    Disband,
}

impl RoomCommand {
    pub fn label(self, l: &L10n) -> String {
        match self {
            Self::Info => l.desktop_hermes_room_info_menu(),
            Self::Rename => l.desktop_rename_ellipsis(),
            Self::StopWork => l.hermes_room_stop_work(),
            Self::Disband => l.desktop_hermes_disband_room_menu(),
        }
    }
}

/// A room's menu command: `command` on room `room_id`.
#[derive(Clone, Debug, PartialEq, Action)]
#[action(namespace = conduit_sidebar, no_json)]
pub struct RoomMenu {
    pub room_id: String,
    pub command: RoomCommand,
}

/// New Room… (the Rooms heading's "+", a room's menu).
#[derive(Clone, Debug, PartialEq, Default, Action)]
#[action(namespace = conduit_sidebar, no_json)]
pub struct NewRoom;

/// Opens a bot's Bot Chat (its row's menu).
#[derive(Clone, Debug, PartialEq, Action)]
#[action(namespace = conduit_sidebar, no_json)]
pub struct OpenBotChat {
    pub name: String,
}

/// What room `room_id` offers now: Stop only while its bots work, nothing
/// but Info on a room the gateway no longer runs.
pub fn commands(stores: &Stores, room_id: &str, cx: &App) -> Vec<RoomCommand> {
    let rooms = stores.hermes_rooms.read(cx);
    let view = rooms.view(room_id);
    let working = view.map_or_else(
        || rooms.room(room_id).is_some_and(|r| r.working),
        |v| v.working,
    );
    let gone = view.is_some_and(|v| v.gone);
    let mut out = vec![RoomCommand::Info];
    if gone {
        return out;
    }
    out.push(RoomCommand::Rename);
    if working {
        out.push(RoomCommand::StopWork);
    }
    out.push(RoomCommand::Disband);
    out
}

/// Room `room_id`'s context menu: Open is the row itself; New Room… heads
/// it, Disband Room… stands apart at the end.
pub fn native_menu(stores: &Stores, room_id: &str, cx: &App) -> NativeMenu {
    let l = cx.l10n();
    let mut menu = NativeMenu::new();
    for command in commands(stores, room_id, cx) {
        if command == RoomCommand::Disband {
            menu = menu.separator();
        }
        menu = menu.menu(
            command.label(l),
            Box::new(RoomMenu {
                room_id: room_id.to_string(),
                command,
            }),
        );
    }
    if stores.hermes_rooms.read(cx).can_create() {
        menu = menu
            .separator()
            .menu(l.desktop_hermes_new_room_menu(), Box::new(NewRoom));
    }
    menu
}

/// A bot's context menu.
pub fn bot_menu(name: &str, l: &L10n) -> NativeMenu {
    NativeMenu::new().menu(
        l.desktop_hermes_open_bot_chat(),
        Box::new(OpenBotChat {
            name: name.to_string(),
        }),
    )
}

/// What a failed room action says: Hermes's own reason when it gave one.
pub fn failure_text(error: &RpcError, l: &L10n) -> String {
    match error.args.get("detail") {
        Some(detail) if !detail.trim().is_empty() => l.hermes_room_refused(detail),
        _ => l.hermes_room_action_failed(),
    }
}

/// What a failed Bot Chat open says: Hermes's own reason when it gave one.
pub fn bot_open_failure_text(error: &RpcError, l: &L10n) -> String {
    match error.args.get("detail").map(|d| d.trim()) {
        Some(detail) if !detail.is_empty() => l.hermes_session_load_failed_detail(detail),
        _ => l.hermes_session_load_failed(),
    }
}

/// Opens bot `name`'s Bot Chat (made when it has none): its session opens
/// in the chat pane, and its row is selected.
pub fn open_bot(stores: &Stores, name: &str, cx: &mut App) {
    let rooms = stores.hermes_rooms.clone();
    // The chat opens once the daemon has bound its session to the bot's
    // profile: before that, a message would go to the connection's own.
    let Some(rpc) = rooms.read(cx).rpc() else {
        return;
    };
    let Some(token) = rooms.update(cx, |r, cx| r.begin_opening_bot(name, cx)) else {
        return;
    };
    let call = rpc.call::<methods::HermesBotsOpen>(&HermesBotRef {
        name: name.to_string(),
        connection: rooms.read(cx).connection(),
    });
    let opened = stores.hermes_admin.read(cx).opened();
    let stores = stores.clone();
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        cx.update(|cx| {
            // Asked under another account or connection: nothing of it is
            // kept, opened or said.
            let session = result.as_ref().ok().map(|s| s.id.as_str());
            let current = stores
                .hermes_rooms
                .update(cx, |r, cx| r.finish_opening_bot(token, session, cx));
            if !current {
                return;
            }
            match result {
                Ok(session) => {
                    let chat = session.chat_id.clone();
                    let shown = stores.navigation.read(cx).selection().chat_id();
                    if shown.as_deref() != Some(chat.as_str()) {
                        stores.navigation.update(cx, |n, cx| n.open(chat, cx));
                    }
                }
                Err(e) => {
                    log::warn!("hermes.bots.open: {e}");
                    if crate::stores::hermes_signed_out(&e) {
                        let of = stores.clone();
                        let say = move |cx: &mut App| crate::views::hermes_sign_in::tell(&of, cx);
                        return unless_left(&stores, &opened, say, cx);
                    }
                    let text = bot_open_failure_text(&e, cx.l10n());
                    tell(&stores, &opened, NoticeLevel::Warning, text, cx);
                }
            }
        });
    })
    .detach();
}

/// Carries out `command` on room `room_id`.
pub fn run(
    stores: &Stores,
    room_id: &str,
    command: RoomCommand,
    window: &mut Window,
    cx: &mut App,
) {
    match command {
        RoomCommand::Info => {
            crate::views::hermes_room_sheets::open_info(stores.clone(), room_id, false, window, cx)
        }
        RoomCommand::Rename => {
            crate::views::hermes_room_sheets::open_info(stores.clone(), room_id, true, window, cx)
        }
        RoomCommand::StopWork => stop(stores, room_id, cx),
        RoomCommand::Disband => confirm_disband(stores, room_id, window, cx),
    }
}

/// Stops what room `room_id`'s bots are doing, and says how much stopped.
pub fn stop(stores: &Stores, room_id: &str, cx: &mut App) {
    let Some(rpc) = stores.hermes_rooms.read(cx).rpc() else {
        return;
    };
    let call = rpc.call::<methods::HermesRoomsStop>(&HermesRoomRef {
        room_id: room_id.to_string(),
        connection: stores.hermes_rooms.read(cx).connection(),
    });
    let opened = stores.hermes_admin.read(cx).opened();
    let stores = stores.clone();
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        cx.update(|cx| {
            let l = cx.l10n().clone();
            match result {
                Ok(stopped) => tell(
                    &stores,
                    &opened,
                    NoticeLevel::Info,
                    l.hermes_room_stopped_count(stopped.stopped),
                    cx,
                ),
                Err(e) => {
                    log::warn!("hermes.rooms.stop: {e}");
                    tell(
                        &stores,
                        &opened,
                        NoticeLevel::Warning,
                        failure_text(&e, &l),
                        cx,
                    );
                }
            }
        });
    })
    .detach();
}

/// Disband Room…: asks, then ends room `room_id` for good; the pane goes
/// back to a new chat if it showed the room.
pub fn confirm_disband(stores: &Stores, room_id: &str, window: &mut Window, cx: &mut App) {
    confirm_disband_then(stores, room_id, window, cx, |_| {});
}

/// [`confirm_disband`], running `asked` with the yes. The room is gone from then on;
/// refused, it is in the list again, and that is told.
pub fn confirm_disband_then(
    stores: &Stores,
    room_id: &str,
    window: &mut Window,
    cx: &mut App,
    asked: impl FnOnce(&mut App) + 'static,
) {
    let l = cx.l10n().clone();
    let name = stores
        .hermes_rooms
        .read(cx)
        .room(room_id)
        .map(|r| r.name.clone())
        .unwrap_or_default();
    let spec = SheetSpec::new(
        l.hermes_room_disband_title(&name),
        l.hermes_room_disband_message(),
        l.hermes_room_disband(),
        l.cancel(),
    )
    .destructive();
    // Asked of the room on this connection: the daemon refuses it once
    // another one is in use, and nothing is sent or shown once the store
    // moved on (another account, gateway or connection).
    let connection = stores.hermes_rooms.read(cx).connection();
    let bound = stores.hermes_rooms.read(cx).generation();
    let opened = stores.hermes_admin.read(cx).opened();
    let ask = present_sheet(window, spec, cx);
    let stores = stores.clone();
    let room_id = room_id.to_string();
    cx.spawn(async move |cx: &mut AsyncApp| {
        if !ask.await {
            return;
        }
        let current =
            |cx: &mut AsyncApp| cx.update(|cx| stores.hermes_rooms.read(cx).generation() == bound);
        if !current(cx) {
            return;
        }
        let call = cx.update(|cx| {
            stores.hermes_rooms.read(cx).rpc().map(|rpc| {
                rpc.call::<methods::HermesRoomsDisband>(&HermesRoomRef {
                    room_id: room_id.clone(),
                    connection,
                })
            })
        });
        let Some(call) = call else {
            return;
        };
        let first = cx.update(|cx| {
            let rooms = &stores.hermes_rooms;
            if !rooms.update(cx, |r, cx| r.room_leaves(&room_id, cx)) {
                return false;
            }
            let shown = Selection::Area(AreaItem::HermesRoom(room_id.clone()));
            if *stores.navigation.read(cx).selection() == shown {
                stores.navigation.update(cx, |n, cx| n.new_chat(false, cx));
            }
            asked(cx);
            true
        });
        if !first {
            return;
        }
        let result = call.await;
        if !current(cx) {
            return;
        }
        cx.update(|cx| match result {
            Ok(_) => stores.hermes_rooms.update(cx, |r, cx| r.refresh(cx)),
            Err(e) => {
                log::warn!("hermes.rooms.disband: {e}");
                (stores.hermes_rooms).update(cx, |r, cx| r.room_stays(&room_id, cx));
                let l = cx.l10n().clone();
                let text = format!("{}\n{}", l.delete_refused(&name), failure_text(&e, &l));
                tell(&stores, &opened, NoticeLevel::Warning, text, cx);
            }
        });
    })
    .detach();
}

/// Continue on a paused discussion.
pub fn continue_discussion(stores: &Stores, room_id: &str, discussion: &str, cx: &mut App) {
    let Some(rpc) = stores.hermes_rooms.read(cx).rpc() else {
        return;
    };
    let call = rpc.call::<methods::HermesRoomsContinue>(&HermesRoomContinue {
        room_id: room_id.to_string(),
        discussion_event_id: discussion.to_string(),
        connection: stores.hermes_rooms.read(cx).connection(),
    });
    let opened = stores.hermes_admin.read(cx).opened();
    let stores = stores.clone();
    cx.spawn(async move |cx: &mut AsyncApp| {
        if let Err(e) = call.await {
            log::warn!("hermes.rooms.continue: {e}");
            cx.update(|cx| {
                let text = failure_text(&e, &cx.l10n().clone());
                tell(&stores, &opened, NoticeLevel::Warning, text, cx);
            });
        }
    })
    .detach();
}

/// Answers a room's approval (`once`, `deny`) or retries its work (no
/// choice). `done` runs once the daemon answered (the card's spinner).
pub fn answer(
    stores: &Stores,
    answer: HermesRoomAnswer,
    done: impl FnOnce(&mut App) + 'static,
    cx: &mut App,
) {
    let Some(rpc) = stores.hermes_rooms.read(cx).rpc() else {
        return;
    };
    let call = rpc.call::<methods::HermesRoomsAnswer>(&answer);
    let opened = stores.hermes_admin.read(cx).opened();
    let stores = stores.clone();
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        cx.update(|cx| {
            done(cx);
            if let Err(e) = result {
                log::warn!("hermes.rooms.answer: {e}");
                let text = failure_text(&e, &cx.l10n().clone());
                tell(&stores, &opened, NoticeLevel::Warning, text, cx);
            }
        });
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{OkResult, methods};
    use gpui_kit::TestAppContext;

    use crate::stores::navigation::{AreaItem, Selection};

    #[gpui_kit::test]
    fn a_disband_answered_after_the_store_moved_on_changes_nothing_shown(cx: &mut TestAppContext) {
        // The room's page is left with the yes.
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
        daemon.returns::<methods::HermesRoomsDisband>(OkResult { ok: true });
        let shown = Selection::Area(AreaItem::HermesRoom("r1".into()));
        stores.navigation.update(vcx, |n, cx| {
            n.open_item(AreaItem::HermesRoom("r1".into()), cx)
        });
        let held = daemon.hold::<methods::HermesRoomsDisband>();
        vcx.update(|window, cx| super::confirm_disband(&stores, "r1", window, cx));
        vcx.run_until_parked();
        assert_ne!(
            stores
                .navigation
                .read_with(vcx, |n, _| n.selection().clone()),
            shown
        );
        // Another account (or gateway) takes charge while it is out, and
        // shows a room of the same id.
        stores.hermes_rooms.update(vcx, |h, cx| h.reset(cx));
        stores.navigation.update(vcx, |n, cx| {
            n.open_item(AreaItem::HermesRoom("r1".into()), cx)
        });
        drop(held);
        vcx.run_until_parked();
        assert_eq!(
            stores
                .navigation
                .read_with(vcx, |n, _| n.selection().clone()),
            shown
        );
    }

    /// A room disbanded is out of the list with the yes, also of one read meanwhile, and
    /// back in its place, which is told, where that is refused.
    #[gpui_kit::test]
    fn a_room_disbanded_is_gone_at_once(cx: &mut TestAppContext) {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
        let list: conduit_protocol::HermesRooms = serde_json::from_value(serde_json::json!({
            "available": true,
            "rooms": [{"id": "r1", "name": "Seed swap"}, {"id": "r2", "name": "Compost"}],
        }))
        .unwrap();
        daemon.returns::<methods::HermesRoomsList>(list.clone());
        daemon.once::<methods::HermesRoomsDisband>(Err(conduit_daemon::RpcError::internal("no")));
        (stores.hermes_rooms).update(vcx, |h, cx| h.adopt_rooms(list.clone(), cx));
        let shown = |vcx: &mut gpui_kit::VisualTestContext| {
            stores.hermes_rooms.read_with(vcx, |h, _| {
                let ids: Vec<_> = h.room_list().iter().map(|r| r.id.clone()).collect();
                ids.join(" ")
            })
        };
        let held = daemon.hold::<methods::HermesRoomsDisband>();
        vcx.update(|window, cx| super::confirm_disband(&stores, "r1", window, cx));
        vcx.run_until_parked();
        assert_eq!(shown(vcx), "r2");
        (stores.hermes_rooms).update(vcx, |h, cx| h.adopt_rooms(list, cx));
        assert_eq!(shown(vcx), "r2", "a list read meanwhile");
        drop(held);
        vcx.run_until_parked();
        assert_eq!(shown(vcx), "r1 r2", "refused");
        let told = stores
            .toasts
            .read_with(vcx, |t, _| t.toasts.last().map(|t| t.message.clone()));
        assert!(told.is_some_and(|t| t.contains("Seed swap")));
    }

    /// What a gateway said of a room is told while its connection is in use, not under
    /// the next one: its words can name a bot or a room.
    #[gpui_kit::test]
    fn a_rooms_refusal_is_not_told_under_another_connection(cx: &mut TestAppContext) {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        let connect = |id: &str, vcx: &mut gpui_kit::VisualTestContext| {
            let list = serde_json::from_value(serde_json::json!({
                "enabled": true, "activeId": id, "connection": format!("run1:{id}"),
                "connections": [
                    {"id": "a", "name": "Potting shed", "active": id == "a"},
                    {"id": "b", "name": "Greenhouse", "active": id == "b"},
                ],
            }));
            (stores.hermes_admin).update(vcx, |h, cx| h.adopt_connections(list.unwrap(), cx));
            vcx.run_until_parked();
        };
        let refused = || {
            let mut e = conduit_daemon::protocol::error("resource.conflict", "refused");
            e.args.insert("detail".into(), "Heron is busy".into());
            e
        };
        for late in [false, true] {
            connect("a", vcx);
            stores.toasts.update(vcx, |t, _| t.toasts.clear());
            daemon.once::<methods::HermesRoomsStop>(Err(refused()));
            daemon.once::<methods::HermesRoomsContinue>(Err(refused()));
            daemon.once::<methods::HermesRoomsAnswer>(Err(refused()));
            let held = (
                daemon.hold::<methods::HermesRoomsStop>(),
                daemon.hold::<methods::HermesRoomsContinue>(),
                daemon.hold::<methods::HermesRoomsAnswer>(),
            );
            let over = std::rc::Rc::new(std::cell::Cell::new(false));
            let done = over.clone();
            let answer = conduit_protocol::HermesRoomAnswer {
                room_id: "r1".into(),
                task_id: "t1".into(),
                execution_generation: 1,
                choice: Some("once".into()),
                connection: None,
            };
            vcx.update(|_, cx| {
                super::stop(&stores, "r1", cx);
                super::continue_discussion(&stores, "r1", "d1", cx);
                super::answer(&stores, answer, move |_| done.set(true), cx);
            });
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::HermesRoomsStop>().len(),
                1 + usize::from(late)
            );
            if late {
                connect("b", vcx);
            }
            drop(held);
            vcx.run_until_parked();
            // The same words one after another show as one.
            let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
            assert_eq!(told, usize::from(!late), "late {late}");
            assert!(over.get(), "its card waits on");
        }
    }

    #[gpui_kit::test]
    fn open_bot_surfaces_rpc_detail_and_falls_back_when_absent(cx: &mut TestAppContext) {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        let l = crate::l10n::L10n::new("en");

        let mut with_detail = conduit_daemon::protocol::error("resource.conflict", "refused");
        with_detail
            .args
            .insert("detail".into(), "profile_mismatch (4001)".into());
        daemon.once::<methods::HermesBotsOpen>(Err(with_detail));

        vcx.update(|_, cx| super::open_bot(&stores, "sibling", cx));
        vcx.run_until_parked();

        let messages: Vec<String> = stores.toasts.read_with(vcx, |t, _| {
            t.toasts.iter().map(|m| m.message.clone()).collect()
        });
        assert_eq!(
            messages,
            vec![l.hermes_session_load_failed_detail("profile_mismatch (4001)")]
        );

        stores.toasts.update(vcx, |t, _| t.toasts.clear());
        let mut blank_detail = conduit_daemon::protocol::error("connection.failed", "timed out");
        blank_detail.args.insert("detail".into(), "   ".into());
        daemon.once::<methods::HermesBotsOpen>(Err(blank_detail));

        vcx.update(|_, cx| super::open_bot(&stores, "sibling", cx));
        vcx.run_until_parked();

        let fallback_messages: Vec<String> = stores.toasts.read_with(vcx, |t, _| {
            t.toasts.iter().map(|m| m.message.clone()).collect()
        });
        assert_eq!(fallback_messages, vec![l.hermes_session_load_failed()]);
    }
}
