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

/// One of Hermes's lists that is read after it had failed has the others that
/// failed read at once, and what they said of the outage goes.
fn follow_hermes_back(stores: &Stores, cx: &mut App) {
    let rooms = stores.hermes_rooms.clone();
    let failed = Cell::new(false);
    cx.observe(&stores.areas, move |areas, cx| {
        let areas = areas.read(cx);
        let had = failed.replace(areas.failed.contains(&Area::Hermes));
        if had && !failed.get() && areas.hermes.is_some() {
            rooms.update(cx, |r, cx| r.hermes_is_back(cx));
        }
    })
    .detach();
    let areas = stores.areas.clone();
    let failed = Cell::new((false, false));
    cx.observe(&stores.hermes_rooms, move |rooms, cx| {
        let store = rooms.read(cx);
        let now = store.failed_lists();
        let had = failed.replace(now);
        if had.0 && !now.0 && store.bots.is_some() || had.1 && !now.1 && store.rooms.is_some() {
            rooms.update(cx, |r, cx| r.hermes_is_back(cx));
            if areas.read(cx).failed.contains(&Area::Hermes) {
                areas.update(cx, |a, cx| a.read_failed_hermes_again(true, cx));
            }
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
}
