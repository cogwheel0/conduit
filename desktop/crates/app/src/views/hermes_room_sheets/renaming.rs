//! A room's new name, when Room Info changed nothing else: the daemon shows it at once in
//! the room and in the list, so the sheet goes. Refused, a notice opens it again with the
//! name as it was typed.

use conduit_protocol::NoticeLevel;

use super::*;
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
        let rename = HermesRoomRename {
            room_id: self.room_id.clone(),
            name: self.edit.name.trim().to_string(),
            connection: self.connection.clone(),
        };
        send(self.stores.clone(), initial.name.clone(), rename, cx);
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

fn send(stores: Stores, before: String, rename: HermesRoomRename, cx: &mut App) {
    let rooms = stores.hermes_rooms.clone();
    let Some(rpc) = rooms.read(cx).rpc() else {
        return;
    };
    let asked_in = rooms.read(cx).generation();
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = rpc.call::<methods::HermesRoomsRename>(&rename).await;
        cx.update(|cx| match result {
            Ok(room) => rooms.update(cx, |h, cx| h.patch_listed(room, asked_in, cx)),
            Err(e) => {
                log::warn!("hermes.rooms.rename: {e}");
                if rooms.read(cx).generation() == asked_in {
                    offer_again(stores, &before, rename, asked_in, cx);
                }
            }
        });
    })
    .detach();
}

fn offer_again(
    stores: Stores,
    before: &str,
    rename: HermesRoomRename,
    asked_in: u64,
    cx: &mut App,
) {
    let text = cx.l10n().desktop_hermes_room_rename_refused(before);
    let label = cx.l10n().desktop_hermes_room_info_menu();
    let about = format!("hermes-room-rename:{}", rename.room_id);
    let toasts = stores.toasts.clone();
    // Pressed, its window is the active one, and busy until the press is over.
    let run = Retry::new(move |cx| {
        let (stores, rename) = (stores.clone(), rename.clone());
        cx.defer(move |cx| {
            let same = stores.hermes_rooms.read(cx).generation() == asked_in;
            let Some(window) = cx.active_window().filter(|_| same) else {
                return;
            };
            // Only the room on screen has its settings.
            let room = AreaItem::HermesRoom(rename.room_id.clone());
            stores.navigation.update(cx, |n, cx| n.open_item(room, cx));
            let _ = window.update(cx, |_, window, cx| {
                sheet::open(window, WIDTH, cx, move |w, cx| {
                    let mut info = RoomInfoSheet::new(stores, rename.room_id, true, w, cx);
                    info.typed = Some(rename.name);
                    if info.initial.is_some() {
                        info.fill_in_typed(w, cx);
                    }
                    info
                })
            });
        })
    });
    toasts.update(cx, |t, cx| {
        t.show_with_action(NoticeLevel::Error, text, label, run, about, cx)
    });
}

#[cfg(test)]
mod tests {
    use conduit_protocol::Event;
    use gpui_kit::{TestAppContext, VisualTestContext};

    use super::super::tests::room;
    use super::*;

    /// The sheet goes with the press. Refused, a notice names the room, and its button
    /// brings the sheet back with the name typed.
    #[gpui_kit::test]
    fn a_new_name_alone_closes_the_sheet_and_a_refusal_offers_it_again(cx: &mut TestAppContext) {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        daemon.returns::<methods::HermesRoomsWatch>(room());
        stores.hermes_rooms.update(vcx, |h, cx| {
            h.show(Some("r1"), cx);
            h.on_event(&Event::HermesRoomsChanged(room()), cx);
        });
        vcx.update(|window, cx| open_info(stores.clone(), "r1", true, window, cx));
        vcx.run_until_parked();
        let open =
            |vcx: &mut VisualTestContext| vcx.update(|_, cx| sheet::current::<RoomInfoSheet>(cx));
        let held = daemon.hold::<methods::HermesRoomsRename>();
        let info = open(vcx).expect("Room Info");
        let before = info.read_with(vcx, |s, _| s.edit.name.clone());
        info.update_in(vcx, |s, window, cx| {
            s.type_into("name", "Seed swap", window, cx);
            s.save(window, cx);
        });
        vcx.run_until_parked();
        assert!(open(vcx).is_none(), "it waited");

        // No answer was given: refused.
        held.release();
        vcx.run_until_parked();
        let toast = stores
            .toasts
            .read_with(vcx, |t, _| t.toasts.last().cloned())
            .expect("a notice");
        assert!(toast.message.contains(&before), "{}", toast.message);
        vcx.update(|window, cx| {
            window.activate_window();
            (toast.retry.expect("a button").0)(cx)
        });
        vcx.run_until_parked();
        let info = open(vcx).expect("Room Info again");
        info.read_with(vcx, |s, cx| {
            assert_eq!(s.edit.name, "Seed swap");
            assert!(s.unsaved(cx));
        });
    }
}
