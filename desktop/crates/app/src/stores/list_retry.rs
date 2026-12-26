//! A chat list that could not be read is asked for again by itself, of
//! whichever account is in charge: soon at first, then once a minute, and only
//! while the main window is on screen. The daemon has no trigger of its own; a
//! window's `chats.list` is what has it pull.
//!
//! A list that was read ends it, and so does another account or a sign-out
//! (the store starts over without a sync state).

use std::cell::RefCell;
use std::rc::Rc;
use std::time::Duration;

use conduit_protocol::SyncState;
use gpui_kit::{App, AsyncApp, Entity, Task, WeakEntity};

use super::Stores;
use super::chat_list::ChatListStore;

/// What `sync.status` says of a list that could not be read.
const LIST_FAILED: &str = "net.connectionFailed";

const WAITS: [u64; 4] = [5, 10, 20, 40];
const LONGEST: u64 = 60;

/// Follows the chat list of `stores` for as long as they live.
pub fn wire(stores: &Stores, cx: &mut App) {
    follow(&stores.chat_list, crate::desktop::main_visible, cx);
}

fn follow(list: &Entity<ChatListStore>, shown: fn(&mut App) -> bool, cx: &mut App) {
    let retry: Rc<RefCell<Option<Task<()>>>> = Rc::default();
    cx.observe(list, move |list, cx| {
        let failed = list.read(cx).sync.as_ref().is_some_and(list_failed);
        let mut retry = retry.borrow_mut();
        if !failed {
            *retry = None;
        } else if retry.is_none() {
            let list = list.downgrade();
            *retry = Some(cx.spawn(async move |cx| again(list, shown, cx).await));
        }
    })
    .detach();
}

/// Not without a network: with its return, the waits begin anew.
fn list_failed(sync: &SyncState) -> bool {
    sync.online && sync.last_error.as_deref() == Some(LIST_FAILED)
}

async fn again(list: WeakEntity<ChatListStore>, shown: fn(&mut App) -> bool, cx: &mut AsyncApp) {
    for wait in WAITS.into_iter().chain(std::iter::repeat(LONGEST)) {
        cx.background_executor()
            .timer(Duration::from_secs(wait))
            .await;
        if !cx.update(shown) {
            continue;
        }
        if list.update(cx, |list, cx| list.refresh(cx)).is_err() {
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
        cx.update(|cx| follow(&list, |_| SHOWN.load(Ordering::SeqCst), cx));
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
