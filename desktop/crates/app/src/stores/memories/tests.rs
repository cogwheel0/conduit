use gpui_kit::{AppContext as _, Entity, TestAppContext};
use serde_json::{Value, json};

use super::*;
use crate::stores::rpc::fake::FakeDaemon;

fn listed(items: &[(&str, &str)]) -> Value {
    let items: Vec<Value> = items
        .iter()
        .map(|(id, content)| json!({"id": id, "content": content, "updatedAt": 5}))
        .collect();
    json!({"available": true, "enabled": true, "items": items})
}

const TWO: [(&str, &str); 2] = [("m1", "Tea"), ("m2", "Sea")];

fn store(daemon: &FakeDaemon, cx: &mut TestAppContext) -> Entity<MemoriesStore> {
    daemon.on::<methods::MemoriesList>(|_| Ok(listed(&TWO)));
    let store = cx.new(|_| MemoriesStore::new(daemon.rpc()));
    store.update(cx, |s, cx| s.refresh(cx));
    cx.run_until_parked();
    store
}

fn shown(store: &Entity<MemoriesStore>, cx: &TestAppContext) -> Vec<String> {
    store.read_with(cx, |s, _| {
        let list = s.list().unwrap();
        list.items.iter().map(|m| m.content.clone()).collect()
    })
}

fn enabled(store: &Entity<MemoriesStore>, cx: &TestAppContext) -> bool {
    store.read_with(cx, |s, _| s.list().unwrap().enabled)
}

fn refusal() -> RpcError {
    RpcError::new(conduit_daemon::protocol::ErrorCode::ConnectionFailed)
}

fn words(id: Option<&str>, content: &str) -> MemoryEdit {
    MemoryEdit {
        id: id.map(Into::into),
        content: content.into(),
        r#type: None,
        path: None,
    }
}

type Press = fn(&mut MemoriesStore, &mut Context<MemoriesStore>);

/// Each change of the list is shown at once and stays, also through a read from
/// before it; refused, the list is as it was, and the words are kept.
#[gpui_kit::test]
fn a_change_shows_at_once_and_goes_back_when_refused(cx: &mut TestAppContext) {
    let table: [(Tried, Press, &[&str], Option<MemoryEdit>); 4] = [
        (
            Tried::Add,
            |s, cx| s.save(words(None, "New"), cx),
            &["New", "Tea", "Sea"],
            Some(words(None, "New")),
        ),
        (
            Tried::Edit,
            |s, cx| s.save(words(Some("m2"), "Hills"), cx),
            &["Hills", "Tea"],
            Some(words(Some("m2"), "Hills")),
        ),
        (
            Tried::Delete,
            |s, cx| s.delete("m1".into(), cx),
            &["Sea"],
            None,
        ),
        (Tried::Clear, |s, cx| s.clear(cx), &[], None),
    ];
    for (what, press, at_once, kept) in table {
        for taken in [true, false] {
            let daemon = FakeDaemon::new();
            let store = store(&daemon, cx);
            let after = at_once.to_vec();
            let answer = move |_: &Value| {
                if !taken {
                    return Err(refusal());
                }
                let items: Vec<_> = after.iter().map(|c| (*c, *c)).collect();
                Ok(listed(&items))
            };
            daemon.on::<methods::MemoriesAdd>(answer.clone());
            daemon.on::<methods::MemoriesUpdate>(answer.clone());
            daemon.on::<methods::MemoriesDelete>(answer.clone());
            daemon.on::<methods::MemoriesClear>(answer);
            let held = [
                daemon.hold::<methods::MemoriesAdd>(),
                daemon.hold::<methods::MemoriesUpdate>(),
                daemon.hold::<methods::MemoriesDelete>(),
                daemon.hold::<methods::MemoriesClear>(),
            ];
            store.update(cx, |s, cx| {
                s.refresh(cx);
                press(s, cx);
            });
            assert_eq!(shown(&store, cx), at_once, "{what:?}");
            cx.run_until_parked();
            assert_eq!(shown(&store, cx), at_once, "{what:?}, read meanwhile");
            for held in held {
                held.release();
            }
            cx.run_until_parked();
            let end = if taken { at_once } else { &["Tea", "Sea"][..] };
            assert_eq!(shown(&store, cx), end, "{what:?}, taken: {taken}");
            store.update(cx, |s, _| {
                let failed = (!taken).then_some(Refused::List(what));
                assert_eq!(s.failed, failed, "{what:?}");
                assert_eq!(
                    s.take_refused(),
                    kept.clone().filter(|_| !taken),
                    "{what:?}"
                );
            });
        }
    }
}

/// The switch moves at once, beside a change of the list that is still out, and is as
/// pressed last.
#[gpui_kit::test]
fn the_switch_is_as_pressed_last(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = store(&daemon, cx);
    daemon.on::<methods::MemoriesDelete>(|_| Ok(listed(&TWO[1..])));
    daemon.on::<methods::MemoriesSetEnabled>(|p| {
        let mut list = listed(&TWO[1..]);
        list["enabled"] = p["enabled"].clone();
        Ok(list)
    });
    let deleting = daemon.hold::<methods::MemoriesDelete>();
    let switching = daemon.hold::<methods::MemoriesSetEnabled>();
    store.update(cx, |s, cx| {
        s.delete("m1".into(), cx);
        s.set_enabled(false, cx);
    });
    assert!(!enabled(&store, cx));
    store.update(cx, |s, cx| s.set_enabled(true, cx));
    assert!(enabled(&store, cx));
    deleting.release();
    cx.run_until_parked();
    // The one asked for last answers first, where there are two.
    for _ in 0..2 {
        switching.release_newest();
        cx.run_until_parked();
        assert!(enabled(&store, cx));
        assert_eq!(shown(&store, cx), ["Sea"]);
    }
}

/// A list can have a memory before its add is answered: what was done to it since
/// stays, and the same words added twice are two memories.
#[gpui_kit::test]
fn a_list_read_before_the_add_is_answered_undoes_nothing(cx: &mut TestAppContext) {
    let had = [("m3", "New"), TWO[0], TWO[1]];
    let table: [(&str, Press, &[&str]); 3] = [
        (
            "edited",
            |s, cx| s.save(words(Some("local:1"), "Newer"), cx),
            &["Newer", "Tea", "Sea"],
        ),
        (
            "deleted",
            |s, cx| s.delete("local:1".into(), cx),
            &["Tea", "Sea"],
        ),
        (
            "added twice",
            |s, cx| s.save(words(None, "New"), cx),
            &["New", "New", "Tea", "Sea"],
        ),
    ];
    for (what, press, after) in table {
        let daemon = FakeDaemon::new();
        let store = store(&daemon, cx);
        daemon.on::<methods::MemoriesAdd>(move |_| Ok(listed(&had)));
        let _held = daemon.hold::<methods::MemoriesAdd>();
        store.update(cx, |s, cx| {
            s.save(words(None, "New"), cx);
            press(s, cx);
        });
        assert_eq!(shown(&store, cx), after, "{what}");
        daemon.on::<methods::MemoriesList>(move |_| Ok(listed(&had)));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        assert_eq!(shown(&store, cx), after, "{what}, read meanwhile");
    }
}

/// Refused, the switch goes back and says so, unless it was pressed again since.
#[gpui_kit::test]
fn a_refused_switch_counts_only_as_the_last_press(cx: &mut TestAppContext) {
    for refused_last in [false, true] {
        let daemon = FakeDaemon::new();
        let store = store(&daemon, cx);
        // Pressed off and on again; one of them is refused.
        daemon.on::<methods::MemoriesSetEnabled>(move |p| {
            let on = p["enabled"] == true;
            let mut list = listed(&TWO);
            list["enabled"] = p["enabled"].clone();
            (on != refused_last).then_some(list).ok_or_else(refusal)
        });
        store.update(cx, |s, cx| {
            s.set_enabled(false, cx);
            s.set_enabled(true, cx);
        });
        cx.run_until_parked();
        assert_eq!(enabled(&store, cx), !refused_last);
        store.read_with(cx, |s, _| {
            assert_eq!(s.failed, refused_last.then_some(Refused::Switch))
        });
    }
}

/// A memory that is still being added can be changed: that goes out under the id it
/// got. Refused, neither its words nor the later ones are lost.
#[gpui_kit::test]
fn a_memory_still_being_added_can_be_changed(cx: &mut TestAppContext) {
    for taken in [true, false] {
        let daemon = FakeDaemon::new();
        let store = store(&daemon, cx);
        daemon.on::<methods::MemoriesAdd>(move |_| {
            taken
                .then(|| listed(&[("m3", "New"), TWO[0], TWO[1]]))
                .ok_or_else(refusal)
        });
        daemon.on::<methods::MemoriesUpdate>(|_| Ok(listed(&[("m3", "Newer"), TWO[0], TWO[1]])));
        let held = daemon.hold::<methods::MemoriesAdd>();
        store.update(cx, |s, cx| s.save(words(None, "New"), cx));
        let own = store.read_with(cx, |s, _| s.list().unwrap().items[0].id.clone());
        store.update(cx, |s, cx| s.save(words(Some(&own), "Newer"), cx));
        assert_eq!(shown(&store, cx), ["Newer", "Tea", "Sea"]);
        held.release();
        cx.run_until_parked();
        let ids: Vec<_> = daemon
            .calls::<methods::MemoriesUpdate>()
            .iter()
            .map(|call| call["id"].clone())
            .collect();
        let refused = store.update(cx, |s, _| [s.take_refused(), s.take_refused()]);
        if taken {
            assert_eq!(ids, ["m3"]);
            assert_eq!(shown(&store, cx), ["Newer", "Tea", "Sea"]);
            assert_eq!(refused, [None, None]);
        } else {
            assert!(ids.is_empty());
            assert_eq!(shown(&store, cx), ["Tea", "Sea"]);
            let kept = ["New", "Newer"].map(|w| Some(words(None, w)));
            assert_eq!(refused, kept);
        }
    }
}

/// What the server has, but whose list couldn't be read, isn't told as refused.
#[gpui_kit::test]
fn a_change_written_but_not_read_back_stays(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = store(&daemon, cx);
    daemon.on::<methods::MemoriesAdd>(|_| {
        let mut written = refusal();
        written.args.insert("written".into(), "true".into());
        Err(written)
    });
    daemon.on::<methods::MemoriesList>(|_| Err(refusal()));
    store.update(cx, |s, cx| s.save(words(None, "New"), cx));
    cx.run_until_parked();
    assert_eq!(shown(&store, cx), ["New", "Tea", "Sea"]);
    store.update(cx, |s, _| {
        assert_eq!(s.failed, None);
        assert_eq!(s.take_refused(), None);
    });
}

/// Another account: nothing of the last one's is shown or kept, nor what comes for it.
#[gpui_kit::test]
fn another_account_has_nothing_of_it(cx: &mut TestAppContext) {
    use crate::stores::accounts::AccountsStore;
    use crate::stores::accounts::tests::two;
    let daemon = FakeDaemon::new();
    let store = store(&daemon, cx);
    let accounts = cx.new(|_| AccountsStore::new(daemon.rpc()));
    let follow = |cx: &mut TestAppContext| {
        let session = cx.update(|cx| InSession::now(&accounts, cx));
        store.update(cx, |s, cx| s.follow(session, cx));
    };
    accounts.update(cx, |a, cx| a.adopt(two(), cx));
    follow(cx);
    daemon.on::<methods::MemoriesAdd>(|_| Err(refusal()));
    let held = daemon.hold::<methods::MemoriesAdd>();
    store.update(cx, |s, cx| s.save(words(None, "New"), cx));
    // A renamed server is the same account.
    follow(cx);
    assert_eq!(shown(&store, cx), ["New", "Tea", "Sea"]);
    accounts.update(cx, |a, cx| a.told_active(Some("b"), cx));
    follow(cx);
    held.release();
    cx.run_until_parked();
    store.update(cx, |s, _| {
        assert!(s.list().is_none());
        assert_eq!(s.failed, None);
        assert_eq!(s.take_refused(), None);
    });
}
