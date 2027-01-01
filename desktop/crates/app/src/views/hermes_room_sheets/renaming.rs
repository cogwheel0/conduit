//! A room's new name, when Room Info changed nothing else: the daemon shows it at once in
//! the room and in the list, so the sheet goes. Refused, a notice opens it again with the
//! name as it was typed.

use conduit_protocol::NoticeLevel;

use super::*;
use crate::stores::hermes_admin::follow::unless_left;
use crate::stores::hermes_rooms::RoomKey;
use crate::stores::rpc::Rpc;
use crate::stores::toasts::Retry;

impl RoomInfoSheet {
    /// Whether the name was all there was to save, and the sheet is gone.
    pub(super) fn renames(&mut self, cx: &mut Context<Self>) -> bool {
        let Some(initial) = self.initial.as_ref() else {
            return false;
        };
        if self.edit.context() != initial.context() {
            return false;
        }
        let Some(rpc) = self.stores.hermes_rooms.read(cx).rpc() else {
            return false;
        };
        let rename = HermesRoomRename {
            room_id: self.room_id.clone(),
            name: self.edit.name.trim().to_string(),
            connection: self.connection.clone(),
        };
        send(self.stores.clone(), rpc, initial.name.clone(), rename, cx);
        // The press can come twice before the sheet is gone.
        self.saving = true;
        sheet::dismiss(cx);
        true
    }

    /// The name typed before, over the settings that are there now.
    pub(super) fn fill_in_typed(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(name) = self.typed.take() {
            self.type_into("name", &name, window, cx);
        }
    }

    /// Types into a field, as the user would (the E2E).
    pub fn type_into(
        &mut self,
        field: &str,
        text: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let value = text.to_string();
        match field {
            "name" => {
                self.name.update(cx, |s, cx| s.set_value(value, window, cx));
                self.edit.name = text.to_string();
            }
            "purpose" => {
                self.purpose
                    .update(cx, |s, cx| s.set_value(value, window, cx));
                self.edit.purpose = text.to_string();
            }
            _ => {
                self.notes
                    .update(cx, |s, cx| s.set_value(value, window, cx));
                self.edit.notes = text.to_string();
            }
        }
        cx.notify();
    }
}

fn send(stores: Stores, rpc: Rpc, before: String, rename: HermesRoomRename, cx: &mut App) {
    let rooms = stores.hermes_rooms.clone();
    let asked_in = rooms.read(cx).generation();
    // The same after a reconnect, which the generation isn't.
    let of = rooms.read(cx).room_key(&rename.room_id);
    let opened = stores.hermes_admin.read(cx).opened();
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = rpc.call::<methods::HermesRoomsRename>(&rename).await;
        cx.update(|cx| match result {
            Ok(room) => rooms.update(cx, |h, cx| h.patch_listed(room, asked_in, cx)),
            Err(e) => {
                log::warn!("hermes.rooms.rename: {e}");
                let again = stores.clone();
                let say = move |cx: &mut App| {
                    if rooms.read(cx).room_key(&rename.room_id) == of {
                        offer_again(again, before, rename.name, of, cx);
                    }
                };
                unless_left(&stores, &opened, say, cx);
            }
        });
    })
    .detach();
}

/// The notice of a refused `name`, for the room `of`. Its button opens Room Info with
/// that. Where it can't, as with another sheet down, the notice is there again.
fn offer_again(stores: Stores, before: String, name: String, of: RoomKey, cx: &mut App) {
    let text = cx.l10n().desktop_hermes_room_rename_refused(&before);
    let label = cx.l10n().desktop_hermes_room_info_menu();
    let about = format!("hermes-room-rename:{}", of.room);
    let toasts = stores.toasts.clone();
    // Pressed, its window is the active one, and busy until the press is over.
    let run = Retry::new(move |cx| {
        let (stores, before) = (stores.clone(), before.clone());
        let (name, of) = (name.clone(), of.clone());
        cx.defer(move |cx| {
            // In another account or connection there is nothing to open any more.
            let same = stores.hermes_rooms.read(cx).room_key(&of.room) == of;
            if same && !open_with(&stores, &name, &of, cx) {
                offer_again(stores, before, name, of, cx);
            }
        })
    });
    toasts.update(cx, |t, cx| {
        t.show_with_action(NoticeLevel::Error, text, label, run, about, cx)
    });
}

/// Opens Room Info of the room `of` with `name` typed. Whether it is open.
fn open_with(stores: &Stores, name: &str, of: &RoomKey, cx: &mut App) -> bool {
    let Some(window) = cx.active_window() else {
        return false;
    };
    if sheet::refuse_another(cx) {
        return false;
    }
    // Only the room on screen has its settings.
    let room = AreaItem::HermesRoom(of.room.clone());
    stores.navigation.update(cx, |n, cx| n.open_item(room, cx));
    let (stores, id, name) = (stores.clone(), of.room.clone(), name.to_string());
    let opened = window.update(cx, |_, window, cx| {
        sheet::open(window, WIDTH, cx, move |w, cx| {
            let mut info = RoomInfoSheet::new(stores, id, true, w, cx);
            info.typed = Some(name);
            if info.initial.is_some() {
                info.fill_in_typed(w, cx);
            }
            info
        })
    });
    matches!(opened, Ok(Some(_)))
}

#[cfg(test)]
mod tests {
    use conduit_protocol::Event;
    use gpui_kit::{TestAppContext, VisualTestContext};

    use super::super::tests::room;
    use super::*;

    fn open(vcx: &mut VisualTestContext) -> Option<gpui_kit::Entity<RoomInfoSheet>> {
        vcx.update(|_, cx| sheet::current::<RoomInfoSheet>(cx))
    }

    /// The sheet goes with the press, and a second one sends nothing. Refused, a notice
    /// names the room, and its button brings the sheet back with the name typed: also
    /// after a reconnect to the same gateway, and once a sheet that was in the way is gone.
    #[gpui_kit::test]
    fn a_new_name_alone_closes_the_sheet_and_a_refusal_offers_it_again(cx: &mut TestAppContext) {
        #[derive(Clone, Copy, Debug, PartialEq)]
        enum Meanwhile {
            Nothing,
            ReconnectsBeforeTheAnswer,
            ReconnectsBeforeThePress,
            HasASheetDown,
        }
        use Meanwhile::*;
        for meanwhile in [
            Nothing,
            ReconnectsBeforeTheAnswer,
            ReconnectsBeforeThePress,
            HasASheetDown,
        ] {
            let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
            daemon.returns::<methods::HermesRoomsWatch>(room());
            let shows = |vcx: &mut VisualTestContext| {
                stores.hermes_rooms.update(vcx, |h, cx| {
                    h.show(Some("r1"), cx);
                    h.on_event(&Event::HermesRoomsChanged(room()), cx);
                })
            };
            let reconnects = |vcx: &mut VisualTestContext| {
                stores
                    .hermes_rooms
                    .update(vcx, |h, cx| h.connection_lost(cx));
                vcx.run_until_parked();
                shows(vcx);
                vcx.run_until_parked();
            };
            shows(vcx);
            vcx.update(|window, cx| open_info(stores.clone(), "r1", true, window, cx));
            vcx.run_until_parked();
            let held = daemon.hold::<methods::HermesRoomsRename>();
            let info = open(vcx).expect("Room Info");
            let before = info.read_with(vcx, |s, _| s.edit.name.clone());
            info.update_in(vcx, |s, window, cx| {
                s.type_into("name", "Seed swap", window, cx);
                s.save(window, cx);
                s.save(window, cx);
            });
            vcx.run_until_parked();
            assert!(open(vcx).is_none(), "it waited");
            assert_eq!(daemon.calls::<methods::HermesRoomsRename>().len(), 1);

            if meanwhile == ReconnectsBeforeTheAnswer {
                reconnects(vcx);
            }
            // No answer was given: refused.
            held.release();
            vcx.run_until_parked();
            if meanwhile == ReconnectsBeforeThePress {
                reconnects(vcx);
            }
            let presses = |vcx: &mut VisualTestContext| {
                let toast = (stores.toasts)
                    .read_with(vcx, |t, _| t.toasts.last().cloned())
                    .unwrap_or_else(|| panic!("{meanwhile:?}: a notice"));
                assert!(toast.message.contains(&before), "{}", toast.message);
                // As its button does.
                stores.toasts.update(vcx, |t, cx| t.dismiss(toast.id, cx));
                vcx.update(|window, cx| {
                    window.activate_window();
                    (toast.retry.expect("a button").0)(cx)
                });
                vcx.run_until_parked();
            };
            if meanwhile == HasASheetDown {
                vcx.update(|window, cx| open_info(stores.clone(), "r2", false, window, cx));
                vcx.run_until_parked();
                presses(vcx);
                let down = open(vcx).expect("the other sheet");
                down.read_with(vcx, |s, _| assert_eq!(s.room_id, "r2"));
                vcx.update(|_, cx| sheet::dismiss(cx));
                vcx.run_until_parked();
            }
            presses(vcx);
            let info = open(vcx).unwrap_or_else(|| panic!("{meanwhile:?}: Room Info again"));
            info.read_with(vcx, |s, cx| {
                assert_eq!((&*s.room_id, &*s.edit.name), ("r1", "Seed swap"));
                assert!(s.unsaved(cx));
            });
            vcx.update(|_, cx| sheet::dismiss(cx));
            vcx.run_until_parked();
        }
    }

    /// A name refused, and settings saved, are told under the room's own connection.
    #[gpui_kit::test]
    fn what_room_info_sent_is_told_under_its_own_connection(cx: &mut TestAppContext) {
        use crate::views::sheet::bench::{LEAVING, bench, wrongly_told};
        let mut wrong = vec![];
        for (field, leaving) in ["name", "purpose"]
            .iter()
            .flat_map(|f| LEAVING.map(|l| (f, l)))
        {
            let (daemon, stores, vcx) = bench(cx);
            daemon.returns::<methods::HermesRoomsWatch>(room());
            daemon.returns::<methods::HermesRoomsSaveContext>(Default::default());
            let found = wrongly_told(&daemon, &stores, leaving, vcx, |vcx| {
                stores.hermes_rooms.update(vcx, |h, cx| {
                    h.show(Some("r1"), cx);
                    h.on_event(&Event::HermesRoomsChanged(room()), cx);
                });
                vcx.update(|window, cx| open_info(stores.clone(), "r1", true, window, cx));
                vcx.run_until_parked();
                let answer = match *field {
                    "name" => daemon.hold::<methods::HermesRoomsRename>(),
                    _ => daemon.hold::<methods::HermesRoomsSaveContext>(),
                };
                let info = open(vcx).expect("Room Info");
                info.update_in(vcx, |s, window, cx| {
                    s.type_into(field, "Seed swap", window, cx);
                    s.save(window, cx);
                });
                vcx.run_until_parked();
                answer
            });
            let sent = daemon.calls::<methods::HermesRoomsRename>().len()
                + daemon.calls::<methods::HermesRoomsSaveContext>().len();
            assert_eq!(sent, 1, "{field}");
            wrong.extend(found.map(|found| format!("{field}, {found}")));
        }
        assert!(wrong.is_empty(), "{}", wrong.join("\n"));
    }
}
