//! A chat list that could not be read is asked for again by itself, of
//! whichever account is in charge: soon at first, then once a minute, and only
//! while the main window is on screen. The daemon has no trigger of its own; a
//! window's `chats.list` is what has it pull. Hermes's lists likewise, while the
//! sidebar shows them: nothing else tells that the gateway is back. One of them
//! read then has the others that failed read at once.
//!
//! A list that was read ends it, and so does another account or a sign-out
//! (the store starts over without a sync state).

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

use conduit_protocol::SyncState;
use gpui_kit::{App, AsyncApp, Context, Entity, Task, WeakEntity};

use super::Stores;
use super::areas::AreasStore;
use super::hermes_admin::HermesAdminStore;
use super::hermes_rooms::HermesRoomsStore;
use super::navigation::Area;

/// What `sync.status` says of a list that could not be read.
const LIST_FAILED: &str = "net.connectionFailed";

const WAITS: [u64; 4] = [5, 10, 20, 40];
const LONGEST: u64 = 60;

/// Whether the main window is on screen.
type Visible = fn(&mut App) -> bool;

/// Follows the lists of `stores` for as long as they live.
pub fn wire(stores: &Stores, cx: &mut App) {
    wire_in(stores, crate::desktop::main_visible, cx);
}

pub(crate) fn wire_in(stores: &Stores, visible: Visible, cx: &mut App) {
    follow(
        &stores.chat_list,
        |list| list.sync.as_ref().is_some_and(list_failed),
        |list, cx| list.refresh(cx),
        visible,
        cx,
    );
    let admin = stores.hermes_admin.clone();
    let shown = move |cx: &mut App| visible(cx) && admin.read(cx).lists_shown;
    follow(
        &stores.areas,
        conversations_failed,
        |areas, cx| areas.read_failed_hermes_again(false, cx),
        shown.clone(),
        cx,
    );
    follow(
        &stores.hermes_rooms,
        HermesRoomsStore::lists_failed,
        |rooms, cx| rooms.read_failed_lists_again(false, cx),
        shown.clone(),
        cx,
    );
    follow(
        &stores.hermes_admin,
        HermesAdminStore::jobs_failed,
        HermesAdminStore::read_failed_jobs_again,
        shown,
        cx,
    );
    follow_hermes_back(stores, cx);
}

/// Where a list of Hermes's that had failed stands as the gateway comes back: it is
/// read at once, and once more if that fails, without a word. Then it is told. The
/// core's `hermesListsReturningProvider` has it so on the phones.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Returning {
    #[default]
    No,
    First,
    Last,
}

impl Returning {
    /// The gateway is back. `failed`: otherwise than by an ended sign-in, which is told
    /// at once. What is under way goes on: it gets no third read.
    pub fn begin(&mut self, failed: bool) {
        if failed && *self == Self::No {
            *self = Self::First;
        }
    }

    /// A read ended, and `failed` as in [`Self::begin`]. Whether the next is due now.
    pub fn read(&mut self, failed: bool) -> bool {
        let again = failed && *self == Self::First;
        *self = if again { Self::Last } else { Self::No };
        again
    }

    pub fn quiet(self) -> bool {
        self != Self::No
    }
}

/// One of Hermes's lists that is read after it had failed has the others that
/// failed read at once ([`Returning`]). The bots or the rooms that can't be read where
/// they could have the conversations read, and are told only after those: where the
/// gateway has gone, one message tells of it, the conversations'.
fn follow_hermes_back(stores: &Stores, cx: &mut App) {
    let (areas, rooms) = (stores.areas.clone(), stores.hermes_rooms.clone());
    let back = Rc::new(move |cx: &mut App| {
        areas.update(cx, |a, cx| a.hermes_is_back(cx));
        rooms.update(cx, |r, cx| r.hermes_is_back(cx));
    });
    let (is_back, failed) = (back.clone(), Cell::new((false, false)));
    let waiting = stores.hermes_rooms.clone();
    cx.observe(&stores.areas, move |areas, cx| {
        let areas = areas.read(cx);
        let archived = areas.hermes.as_ref().is_some_and(|h| h.archived_failed);
        let now = (areas.failed.contains(&Area::Hermes), archived);
        let had = failed.replace(now);
        let (read, reading) = (areas.hermes.is_some(), areas.hermes_reading());
        if (had.0 && !now.0 || had.1 && !now.1) && read {
            is_back(cx);
        }
        if !reading {
            waiting.update(cx, |r, cx| r.conversations_answered(cx));
        }
    })
    .detach();
    let (conversations, failed) = (stores.areas.clone(), Cell::new((false, false)));
    cx.observe(&stores.hermes_rooms, move |rooms, cx| {
        let store = rooms.read(cx);
        let (now, other) = (store.failed_lists(), store.failed_otherwise());
        let had = failed.replace(now);
        if had.0 && !now.0 && store.bots.is_some() || had.1 && !now.1 && store.rooms.is_some() {
            back(cx);
        }
        let went = (!had.0 && other.0, !had.1 && other.1);
        if went != (false, false) && conversations.update(cx, |a, cx| a.hermes_checked(cx)) {
            rooms.update(cx, |r, cx| r.wait_for_conversations(went, cx));
        }
    })
    .detach();
}

/// Whether [`AreasStore::read_failed_hermes_again`] has something to read.
fn conversations_failed(areas: &AreasStore) -> bool {
    areas.failed.contains(&Area::Hermes)
        || areas.hermes.as_ref().is_some_and(|h| h.archived_failed)
        || matches!(areas.hermes_hidden, Some(Err(_)))
}

/// While what `store` lists has `failed`, it is `asked` for again, where it is
/// `shown`.
fn follow<T: 'static>(
    store: &Entity<T>,
    failed: fn(&T) -> bool,
    ask: fn(&mut T, &mut Context<T>),
    shown: impl Fn(&mut App) -> bool + Clone + 'static,
    cx: &mut App,
) {
    let retry: Rc<RefCell<Option<Task<()>>>> = Rc::default();
    cx.observe(store, move |store, cx| {
        let mut retry = retry.borrow_mut();
        if !failed(store.read(cx)) {
            *retry = None;
        } else if retry.is_none() {
            let (store, shown) = (store.downgrade(), shown.clone());
            *retry = Some(cx.spawn(async move |cx| again(store, ask, shown, cx).await));
        }
    })
    .detach();
}

/// Not without a network: with its return, the waits begin anew.
fn list_failed(sync: &SyncState) -> bool {
    sync.online && sync.last_error.as_deref() == Some(LIST_FAILED)
}

async fn again<T: 'static>(
    store: WeakEntity<T>,
    ask: fn(&mut T, &mut Context<T>),
    shown: impl Fn(&mut App) -> bool,
    cx: &mut AsyncApp,
) {
    for wait in WAITS.into_iter().chain(std::iter::repeat(LONGEST)) {
        cx.background_executor()
            .timer(Duration::from_secs(wait))
            .await;
        if !cx.update(&shown) {
            continue;
        }
        if store.update(cx, ask).is_err() {
            return;
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicBool, Ordering};

    use conduit_protocol::methods;
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::*;
    use crate::stores::chat_list::ChatListStore;
    use crate::stores::rpc::fake::FakeDaemon;

    static SHOWN: AtomicBool = AtomicBool::new(true);

    fn sync(error: Option<&str>) -> SyncState {
        SyncState {
            running: false,
            progress: None,
            ever_completed: true,
            last_error: error.map(Into::into),
            online: true,
        }
    }

    #[gpui_kit::test]
    fn a_failed_list_is_asked_for_again_until_it_is_read(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::ChatsList>(|_| Ok(serde_json::json!({})));
        let list = cx.new(|_| ChatListStore::new(daemon.rpc()));
        cx.update(|cx| {
            follow(
                &list,
                |list| list.sync.as_ref().is_some_and(list_failed),
                |list, cx| list.refresh(cx),
                |_| SHOWN.load(Ordering::SeqCst),
                cx,
            )
        });
        let mut seen = 0;
        let mut asked = |seconds: u32, cx: &mut TestAppContext| {
            for _ in 0..seconds {
                cx.executor().advance_clock(Duration::from_secs(1));
                cx.run_until_parked();
            }
            let all = daemon.calls::<methods::ChatsList>().len();
            all - std::mem::replace(&mut seen, all)
        };
        let says = |error: Option<&str>, cx: &mut TestAppContext| {
            list.update(cx, |list, cx| list.on_sync_status(sync(error), cx));
            cx.run_until_parked();
        };

        // Nothing is wrong, or only single chats were missed.
        says(None, cx);
        assert_eq!(asked(300, cx), 0);
        says(Some("pull failed (2 fetch failures)"), cx);
        assert_eq!(asked(300, cx), 0);

        // Away for five minutes: at 5, 15, 35, 75 s, then once a minute.
        says(Some(LIST_FAILED), cx);
        assert_eq!(asked(4, cx), 0);
        assert_eq!(asked(1, cx), 1);
        assert_eq!(asked(70, cx), 3);
        assert_eq!(asked(225, cx), 3);
        // Nobody sees the list: nothing is asked. Seen again, within a minute.
        SHOWN.store(false, Ordering::SeqCst);
        assert_eq!(asked(300, cx), 0);
        SHOWN.store(true, Ordering::SeqCst);
        assert_eq!(asked(60, cx), 1);
        // Read: that was the last.
        says(None, cx);
        assert_eq!(asked(300, cx), 0);

        // Another account, or none, ends it too.
        says(Some(LIST_FAILED), cx);
        assert_eq!(asked(5, cx), 1);
        list.update(cx, |list, cx| list.reset(cx));
        assert_eq!(asked(300, cx), 0);
    }

    /// As the gateway comes back, which any of Hermes's lists shows, what failed is read
    /// at once and once more, without a word, and told after that. An ended sign-in is
    /// told all along.
    #[gpui_kit::test]
    fn what_failed_has_two_quiet_reads_as_hermes_comes_back(cx: &mut TestAppContext) {
        use conduit_protocol::{HermesBots, HermesRooms, HermesSessions};

        use crate::stores::event_tests::unreachable;
        use crate::views::sidebar_model::AreaHint;

        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            let stores = Stores::for_test(daemon.rpc(), temp.path(), cx);
            wire_in(&stores, |_| true, cx);
            stores
        });
        let (areas, rooms) = (stores.areas.clone(), stores.hermes_rooms.clone());
        let held = (
            daemon.hold::<methods::HermesSessions>(),
            daemon.hold::<methods::HermesBotsList>(),
            daemon.hold::<methods::HermesRoomsList>(),
        );
        // The next answer to each read of a list, asked for from here on.
        let archived = |failed| {
            Ok(HermesSessions {
                archived_failed: failed,
                ..Default::default()
            })
        };
        let signed_out = || {
            let mut error = conduit_daemon::protocol::error("rpc.unauthorized", "");
            error.args.insert("reason".into(), "signedOut".into());
            error
        };
        let told = |cx: &mut TestAppContext| {
            cx.run_until_parked();
            cx.read(|cx| {
                let (areas, rooms) = (areas.read(cx), rooms.read(cx));
                let unread = areas.failed.contains(&Area::Hermes);
                let archived = areas.hermes.as_ref().is_some_and(|h| h.archived_failed);
                [
                    ("chats", unread && !areas.hermes_asked()),
                    ("archived", !unread && archived && !areas.hermes_asked()),
                    ("bots", rooms.bots_missing()),
                    ("rooms", rooms.rooms_missing()),
                ]
                .into_iter()
                .filter_map(|(list, told)| told.then_some(list))
                .collect::<Vec<_>>()
            })
        };
        let reads = || {
            (
                daemon.calls::<methods::HermesSessions>().len(),
                daemon.calls::<methods::HermesBotsList>().len(),
                daemon.calls::<methods::HermesRoomsList>().len(),
            )
        };
        let chats = |cx: &mut TestAppContext| {
            held.0.release_one();
            cx.run_until_parked();
        };
        let bots = |cx: &mut TestAppContext| {
            held.1.release_one();
            cx.run_until_parked();
        };
        let room = |cx: &mut TestAppContext| {
            held.2.release_one();
            cx.run_until_parked();
        };
        // Each list's answers in turn: the first is the outage's.
        daemon
            .once::<methods::HermesSessions>(Err(unreachable()))
            .once::<methods::HermesSessions>(Ok(HermesSessions::default()))
            .once::<methods::HermesSessions>(Err(unreachable()))
            .once::<methods::HermesSessions>(Err(unreachable()))
            .once::<methods::HermesSessions>(Err(unreachable()))
            .once::<methods::HermesSessions>(archived(true))
            .once::<methods::HermesSessions>(archived(true))
            .once::<methods::HermesSessions>(archived(true))
            .once::<methods::HermesSessions>(archived(true))
            .once::<methods::HermesSessions>(archived(false))
            .once::<methods::HermesSessions>(Err(unreachable()))
            .once::<methods::HermesSessions>(Err(signed_out()))
            .once::<methods::HermesSessions>(Err(signed_out()))
            .once::<methods::HermesSessions>(Err(signed_out()));
        daemon
            .once::<methods::HermesBotsList>(Err(unreachable()))
            .once::<methods::HermesBotsList>(Ok(HermesBots::default()))
            .once::<methods::HermesBotsList>(Err(signed_out()))
            .once::<methods::HermesBotsList>(Err(signed_out()))
            .once::<methods::HermesBotsList>(Ok(HermesBots::default()));
        daemon.on::<methods::HermesRoomsList>(|_| Err(unreachable()));
        areas.update(cx, |a, cx| a.set_wanted(&[Area::Hermes], cx));
        rooms.update(cx, |r, cx| r.set_wanted(true, cx));
        chats(cx);
        bots(cx);
        room(cx);
        assert_eq!(told(cx), ["chats", "bots", "rooms"]);

        // The chats are read: the bots and the rooms are at once. The bots come back
        // while the rooms have their second read, which gets them no third.
        areas.update(cx, |a, cx| a.refresh(Area::Hermes, cx));
        chats(cx);
        assert_eq!(told(cx), [""; 0]);
        assert_eq!(reads(), (2, 2, 2));
        room(cx);
        assert_eq!(reads(), (2, 2, 3));
        bots(cx);
        assert_eq!(told(cx), [""; 0]);
        room(cx);
        assert_eq!(told(cx), ["rooms"]);
        assert_eq!(reads(), (2, 2, 3), "no third read");

        // The sign-in has ended for the bots, and the chats fail. The rooms come back.
        daemon.returns::<methods::HermesRoomsList>(HermesRooms::default());
        areas.update(cx, |a, cx| a.refresh(Area::Hermes, cx));
        rooms.update(cx, |r, cx| r.refresh(cx));
        chats(cx);
        bots(cx);
        assert_eq!(told(cx), ["chats", "bots", "rooms"]);
        room(cx);
        assert_eq!(told(cx), ["bots"], "the sign-in is told all along");
        chats(cx);
        assert_eq!(told(cx), ["bots"], "the chats' second read");
        chats(cx);
        bots(cx);
        assert_eq!(told(cx), ["chats", "bots"]);
        assert_eq!(reads(), (5, 4, 4));

        // The chats are back without the archived ones, which are read twice more.
        areas.update(cx, |a, cx| a.refresh(Area::Hermes, cx));
        chats(cx);
        assert_eq!(told(cx), ["bots"]);
        bots(cx);
        chats(cx);
        chats(cx);
        assert_eq!(told(cx), ["archived"]);
        assert_eq!(reads(), (8, 5, 4));

        // The archived ones, back, have the rooms read at once.
        daemon.once::<methods::HermesRoomsList>(Err(unreachable()));
        rooms.update(cx, |r, cx| r.refresh(cx));
        room(cx);
        // The conversations are read at once, to say if it is the gateway: it isn't.
        assert_eq!(told(cx), ["archived"]);
        assert_eq!(reads().0, 9);
        chats(cx);
        assert_eq!(told(cx), ["archived", "rooms"]);
        let before = reads().2;
        areas.update(cx, |a, cx| a.refresh(Area::Hermes, cx));
        chats(cx);
        assert_eq!(told(cx), [""; 0]);
        assert_eq!(reads().2, before + 1);
        room(cx);
        assert_eq!(told(cx), [""; 0]);

        // The gateway goes, and the rooms are the first to fail: nothing is told of that
        // before the conversations fail, whose message then tells of it for both.
        daemon.once::<methods::HermesRoomsList>(Err(unreachable()));
        rooms.update(cx, |r, cx| r.refresh(cx));
        room(cx);
        assert_eq!(told(cx), [""; 0]);
        assert_eq!(reads().0, 11);
        chats(cx);
        assert_eq!(told(cx), ["chats", "rooms"]);

        // The sign-in has ended, as a look at them tells. Read again as the rooms come
        // back, or by another look, they go on saying so; pressed, they don't.
        cx.update(|cx| stores.look_at_hermes(cx));
        assert_eq!(told(cx), [""; 0]);
        chats(cx);
        room(cx);
        assert_eq!(reads().0, 13);
        assert_eq!(told(cx), ["chats"]);
        chats(cx);
        cx.update(|cx| stores.look_at_hermes(cx));
        assert_eq!(reads().0, 14);
        assert_eq!(told(cx), ["chats"]);
        cx.update(|cx| stores.try_area_again(Area::Hermes, AreaHint::SignedOut, cx));
        assert_eq!(told(cx), [""; 0]);
    }
}
