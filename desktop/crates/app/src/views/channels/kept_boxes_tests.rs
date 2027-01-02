//! What is written in a channel's box and its threads' is there again after a quit.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use futures::FutureExt as _;
use gpui_kit::{Entity, TestAppContext, VisualTestContext};
use serde_json::{Value, json};

use super::kept_words_tests::{answers, area, show, write, written};
use super::*;
use crate::stores::channel::tests::{details, message, page};
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::panes::AreaPane;
use crate::views::sheet::bench::{bench, switch_account};

/// The boxes as the device has them: by account, channel and thread.
type Device = Arc<Mutex<HashMap<[String; 3], Value>>>;

fn key(params: &Value) -> [String; 3] {
    ["account", "channelId", "threadId"].map(|k| params[k].as_str().unwrap_or_default().into())
}

fn on_device(device: &Device, daemon: &FakeDaemon) {
    let boxes = device.clone();
    daemon.on::<methods::DraftsGet>(move |p| {
        let kept = boxes.lock().unwrap().get(&key(p)).cloned();
        Ok(kept.unwrap_or_else(|| json!({"text": ""})))
    });
    let boxes = device.clone();
    daemon.on::<methods::DraftsSave>(move |p| {
        let mut kept = p.clone();
        kept.as_object_mut()
            .unwrap()
            .retain(|k, _| ["text", "mentions", "answers"].contains(&k.as_str()));
        boxes.lock().unwrap().insert(key(p), kept);
        Ok(json!({"text": p["text"]}))
    });
}

/// The words kept of channel `c1`, or of a thread in it.
fn kept(device: &Device, thread: &str) -> Option<String> {
    let of = ["a", "c1", thread].map(String::from);
    let kept = device.lock().unwrap().get(&of)?["text"]
        .as_str()?
        .to_string();
    Some(kept).filter(|text| !text.is_empty())
}

fn pause(vcx: &mut VisualTestContext) {
    vcx.executor().advance_clock(Duration::from_millis(500));
    vcx.run_until_parked();
}

fn in_thread(
    pane: &Entity<ChannelPane>,
    parent: &str,
    words: Option<&str>,
    vcx: &mut VisualTestContext,
) -> String {
    pane.update_in(vcx, |p, window, cx| {
        p.open_thread(parent.into(), window, cx)
    });
    vcx.run_until_parked();
    if let Some(words) = words {
        pane.update_in(vcx, |p, window, cx| {
            p.thread_composer
                .update(cx, |c, cx| c.set_text(words, window, cx))
        });
        vcx.run_until_parked();
    }
    pane.read_with(vcx, |p, cx| p.thread_composer.read(cx).text(cx))
}

fn leave(stores: &Stores, area: &Entity<AreaPane>, vcx: &mut VisualTestContext) {
    show(stores, area, Some("c2"), vcx);
}

#[gpui_kit::test]
fn the_words_and_what_they_answer_are_there_after_a_quit(cx: &mut TestAppContext) {
    let device = Device::default();
    {
        let (daemon, stores, vcx) = bench(cx);
        on_device(&device, &daemon);
        let (area, vcx) = area(&stores, vcx);
        let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
        pane.update_in(vcx, |p, window, cx| p.reply_to("m3".into(), window, cx));
        write(&pane, "Yes, at six", vcx);
        assert_eq!(kept(&device, ""), None, "typing has not stopped yet");
        pause(vcx);
        assert_eq!(kept(&device, "").as_deref(), Some("Yes, at six"));
        in_thread(&pane, "m1", Some("In the first"), vcx);
        // Another thread, and another channel: nothing waits for the pause.
        in_thread(&pane, "m2", Some("In the second"), vcx);
        assert_eq!(kept(&device, "m1").as_deref(), Some("In the first"));
        drop(pane);
        leave(&stores, &area, vcx);
        assert_eq!(kept(&device, "m2").as_deref(), Some("In the second"));
        // Shown again, it stands as it is stored.
        let saves = daemon.calls::<methods::DraftsSave>().len();
        show(&stores, &area, Some("c1"), vcx);
        pause(vcx);
        assert_eq!(daemon.calls::<methods::DraftsSave>().len(), saves);
    }

    let (daemon, stores, vcx) = bench(cx);
    on_device(&device, &daemon);
    let (area, vcx) = area(&stores, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    assert_eq!(written(&pane, vcx), "Yes, at six");
    assert_eq!(answers(&pane, vcx).as_deref(), Some("m3"));
    assert_eq!(in_thread(&pane, "m1", None, vcx), "In the first");
    assert_eq!(in_thread(&pane, "m2", None, vcx), "In the second");
    assert_eq!(in_thread(&pane, "m9", None, vcx), "");
    pause(vcx);
    assert!(
        daemon.calls::<methods::DraftsSave>().is_empty(),
        "nothing changed"
    );
}

#[gpui_kit::test]
fn what_is_sent_or_cleared_is_not_kept(cx: &mut TestAppContext) {
    let device = Device::default();
    let (daemon, stores, vcx) = bench(cx);
    on_device(&device, &daemon);
    let (area, vcx) = area(&stores, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    for sent in [true, false] {
        write(&pane, "Kelp on the slipway", vcx);
        pause(vcx);
        assert!(kept(&device, "").is_some());
        pane.update_in(vcx, |p, window, cx| {
            p.composer.update(cx, |c, cx| match sent {
                true => c.submit(window, cx),
                false => c.set_text("", window, cx),
            })
        });
        // At once: the app can end before a pause is over.
        vcx.run_until_parked();
        assert_eq!(kept(&device, ""), None, "sent: {sent}");
    }
}

/// A slow read: what is stored goes above what was typed meanwhile, and is not written
/// over before.
#[gpui_kit::test]
fn nothing_is_stored_over_words_not_read_yet(cx: &mut TestAppContext) {
    let device = Device::default();
    let of = ["a", "c1", ""].map(String::from);
    (device.lock().unwrap()).insert(of, json!({"text": "Low tide"}));
    let (daemon, stores, vcx) = bench(cx);
    on_device(&device, &daemon);
    let (area, vcx) = area(&stores, vcx);
    let read = daemon.hold::<methods::DraftsGet>();
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    write(&pane, "at six", vcx);
    pause(vcx);
    assert_eq!(kept(&device, "").as_deref(), Some("Low tide"));
    read.release();
    vcx.run_until_parked();
    assert_eq!(written(&pane, vcx), "Low tide\n\nat six");
    pause(vcx);
    assert_eq!(kept(&device, "").as_deref(), Some("Low tide\n\nat six"));
}

/// Another account comes into use before a box could be read: it isn't asked for again
/// until its channel is shown, and nothing was written over it.
#[gpui_kit::test]
fn a_box_not_read_yet_rests_while_another_account_is_in_use(cx: &mut TestAppContext) {
    let device = Device::default();
    for (thread, text) in [("", "Low tide"), ("m1", "In the thread")] {
        let of = ["a", "c1", thread].map(String::from);
        (device.lock().unwrap()).insert(of, json!({"text": text}));
    }
    let (daemon, stores, vcx) = bench(cx);
    on_device(&device, &daemon);
    daemon
        .on::<methods::DraftsGet>(|_| Err(conduit_daemon::protocol::error("rpc.timeout", "slow")));
    let (area, vcx) = area(&stores, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    write(&pane, "at six", vcx);
    in_thread(&pane, "m1", Some("too"), vcx);
    drop(pane);
    show(&stores, &area, None, vcx);
    switch_account(&stores, vcx);
    let asked = daemon.calls::<methods::DraftsGet>().len();
    vcx.executor().advance_clock(Duration::from_secs(60));
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::DraftsGet>().len(), asked);

    on_device(&device, &daemon);
    use crate::stores::accounts::tests::two;
    stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
    vcx.run_until_parked();
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    assert_eq!(written(&pane, vcx), "Low tide\n\nat six");
    let in_it = in_thread(&pane, "m1", None, vcx);
    assert_eq!(in_it, "In the thread\n\ntoo");
    pause(vcx);
    assert_eq!(kept(&device, "").as_deref(), Some("Low tide\n\nat six"));
}

/// A save that failed is made again, and a quit waits for what is not stored yet.
#[gpui_kit::test]
fn the_words_typed_last_are_kept(cx: &mut TestAppContext) {
    let device = Device::default();
    let (daemon, stores, vcx) = bench(cx);
    on_device(&device, &daemon);
    let (area, vcx) = area(&stores, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    daemon.once::<methods::DraftsSave>(Err(conduit_daemon::protocol::error("rpc.timeout", "slow")));
    write(&pane, "Kelp", vcx);
    pause(vcx);
    assert_eq!(kept(&device, ""), None);
    vcx.executor().advance_clock(Duration::from_secs(6));
    vcx.run_until_parked();
    assert_eq!(kept(&device, "").as_deref(), Some("Kelp"));

    write(&pane, "Kelp on the slipway", vcx);
    let answers = daemon.hold::<methods::DraftsSave>();
    assert!(!is_kept_by_a_quit(&area, vcx, || {}), "not answered yet");
    assert!(is_kept_by_a_quit(&area, vcx, || answers.release()));
    assert_eq!(kept(&device, "").as_deref(), Some("Kelp on the slipway"));
}

/// Whether a quit has nothing left to wait for after `then`.
fn is_kept_by_a_quit(
    area: &Entity<AreaPane>,
    vcx: &mut VisualTestContext,
    then: impl FnOnce(),
) -> bool {
    let saves = vcx.update(|_, cx| crate::views::panes::channels::keep_before_leaving(area, cx));
    then();
    futures::future::join_all(saves).now_or_never().is_some()
}

/// The daemon took words whose answer is late, or lost. The box is back at what it said
/// it had before: that is stored again, also by a quit.
#[gpui_kit::test]
fn a_box_put_back_is_stored_so_whatever_was_told_between(cx: &mut TestAppContext) {
    for (lost, quits) in [(false, false), (false, true), (true, false), (true, true)] {
        let device = Device::default();
        let (daemon, stores, vcx) = bench(cx);
        on_device(&device, &daemon);
        let (area, vcx) = area(&stores, vcx);
        let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
        write(&pane, "Kelp", vcx);
        pause(vcx);

        let late = (!lost).then(|| daemon.hold_one::<methods::DraftsSave>(0));
        if lost {
            let boxes = device.clone();
            daemon.on::<methods::DraftsSave>(move |p| {
                (boxes.lock().unwrap()).insert(key(p), json!({"text": p["text"]}));
                Err(conduit_daemon::protocol::error("rpc.timeout", "slow"))
            });
        }
        write(&pane, "Kelp on the slipway", vcx);
        pause(vcx);
        assert_eq!(kept(&device, "").as_deref(), Some("Kelp on the slipway"));
        if lost {
            on_device(&device, &daemon);
        }
        write(&pane, "Kelp", vcx);
        if quits {
            assert!(is_kept_by_a_quit(&area, vcx, || {}));
        } else {
            pause(vcx);
        }
        assert_eq!(kept(&device, "").as_deref(), Some("Kelp"), "lost: {lost}");

        // What comes late says nothing of what was told since.
        if let Some(late) = late {
            late.release();
            vcx.run_until_parked();
            let saves = daemon.calls::<methods::DraftsSave>().len();
            assert!(is_kept_by_a_quit(&area, vcx, || {}));
            assert_eq!(daemon.calls::<methods::DraftsSave>().len(), saves);
            write(&pane, "Kelp on the slipway", vcx);
            pause(vcx);
            assert_eq!(kept(&device, "").as_deref(), Some("Kelp on the slipway"));
        }
    }
}

/// Words are on their way as others are typed and taken back again. Their save fails
/// then: it is made again all the same.
#[gpui_kit::test]
fn a_save_that_fails_after_a_change_taken_back_is_made_again(cx: &mut TestAppContext) {
    let device = Device::default();
    let (daemon, stores, vcx) = bench(cx);
    on_device(&device, &daemon);
    let (area, vcx) = area(&stores, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    daemon.once::<methods::DraftsSave>(Err(conduit_daemon::protocol::error("rpc.timeout", "slow")));
    let out = daemon.hold_one::<methods::DraftsSave>(0);
    write(&pane, "Kelp", vcx);
    pause(vcx);
    write(&pane, "Kelp on the slipway", vcx);
    write(&pane, "Kelp", vcx);
    pause(vcx);
    out.release();
    vcx.run_until_parked();
    assert_eq!(kept(&device, ""), None);
    vcx.executor().advance_clock(Duration::from_secs(6));
    vcx.run_until_parked();
    assert_eq!(kept(&device, "").as_deref(), Some("Kelp"));
}

/// Before the account is left, as the daemon takes nothing for it afterwards.
#[gpui_kit::test]
fn a_switch_waits_for_what_was_typed_last(cx: &mut TestAppContext) {
    use crate::stores::accounts::AccountChange;
    let device = Device::default();
    let (daemon, stores, vcx) = bench(cx);
    on_device(&device, &daemon);
    let (area, vcx) = area(&stores, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    write(&pane, "Kelp", vcx);
    in_thread(&pane, "m1", Some("In the thread"), vcx);
    let answers = daemon.hold::<methods::DraftsSave>();
    let account_id = "b".to_string();
    let switch = AccountChange::Switch { account_id };
    (stores.accounts).update(vcx, |a, cx| a.change(switch, false, cx).detach());
    vcx.run_until_parked();
    assert_eq!(kept(&device, "").as_deref(), Some("Kelp"));
    assert_eq!(kept(&device, "m1").as_deref(), Some("In the thread"));
    assert!(daemon.calls::<methods::AccountsSwitch>().is_empty());
    answers.release();
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::AccountsSwitch>().len(), 1);
}

/// The first read of a box isn't back as the app quits, or the account is left: it is
/// read once more, and what was typed is stored below what is there, once.
#[gpui_kit::test]
fn words_typed_before_the_box_was_read_are_not_lost(cx: &mut TestAppContext) {
    use crate::stores::accounts::AccountChange;
    for (switches, fails) in [(false, false), (true, false), (false, true)] {
        let device = Device::default();
        let of = ["a", "c1", ""].map(String::from);
        (device.lock().unwrap()).insert(of, json!({"text": "Low tide"}));
        let (daemon, stores, vcx) = bench(cx);
        on_device(&device, &daemon);
        let (area, vcx) = area(&stores, vcx);
        let first = daemon.hold_one::<methods::DraftsGet>(0);
        let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
        write(&pane, "at six", vcx);
        if fails {
            let slow = conduit_daemon::protocol::error("rpc.timeout", "slow");
            daemon.once::<methods::DraftsGet>(Err(slow));
        }
        if switches {
            let account_id = "b".to_string();
            let switch = AccountChange::Switch { account_id };
            (stores.accounts).update(vcx, |a, cx| a.change(switch, false, cx).detach());
        } else {
            assert!(is_kept_by_a_quit(&area, vcx, || {}));
        }
        let now = if fails {
            "Low tide"
        } else {
            "Low tide\n\nat six"
        };
        if !switches {
            assert_eq!(kept(&device, "").as_deref(), Some(now));
        }
        first.release();
        vcx.run_until_parked();
        pause(vcx);
        assert_eq!(written(&pane, vcx), "Low tide\n\nat six");
        assert_eq!(kept(&device, "").as_deref(), Some("Low tide\n\nat six"));
    }
}

/// The channel is left before the pause is over: the message that is answered is kept as
/// it is there.
#[gpui_kit::test]
fn a_reply_keeps_what_it_answers_as_its_channel_is_left(cx: &mut TestAppContext) {
    let device = Device::default();
    let (daemon, stores, vcx) = bench(cx);
    on_device(&device, &daemon);
    daemon.returns::<methods::ChannelsOpen>(details("c1"));
    let asked = message("m3", 1, "When is low tide?");
    daemon.returns::<methods::ChannelsMessages>(page(vec![asked], false));
    let (area, vcx) = area(&stores, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    pane.update_in(vcx, |p, window, cx| p.reply_to("m3".into(), window, cx));
    write(&pane, "At six", vcx);
    drop(pane);
    leave(&stores, &area, vcx);
    let of = ["a", "c1", ""].map(String::from);
    let answers = device.lock().unwrap()[&of]["answers"].clone();
    assert_eq!(answers["id"], "m3");
    assert_eq!(answers["text"], "When is low tide?");
}

/// The save that empties a box fails, and again as its channel is left: what was sent is
/// not in it when it is shown again, nor after a quit.
#[gpui_kit::test]
fn a_box_emptied_as_nothing_can_be_stored_is_stored_as_empty(cx: &mut TestAppContext) {
    let device = Device::default();
    let (daemon, stores, vcx) = bench(cx);
    on_device(&device, &daemon);
    let (area, vcx) = area(&stores, vcx);
    for other_account in [false, true] {
        let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
        write(&pane, "Kelp on the slipway", vcx);
        pause(vcx);
        assert!(kept(&device, "").is_some());
        for _ in 0..2 {
            let slow = conduit_daemon::protocol::error("rpc.timeout", "slow");
            daemon.once::<methods::DraftsSave>(Err(slow));
        }
        write(&pane, "", vcx);
        drop(pane);
        leave(&stores, &area, vcx);
        // Its words go as another channel is left, if they hold nothing.
        show(&stores, &area, Some("c3"), vcx);
        assert!(kept(&device, "").is_some(), "neither save got there");
        if other_account {
            switch_account(&stores, vcx);
        }
        vcx.executor().advance_clock(Duration::from_secs(6));
        vcx.run_until_parked();
        assert_eq!(kept(&device, "").is_some(), other_account);
        if other_account {
            use crate::stores::accounts::tests::two;
            stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
            vcx.run_until_parked();
        }
        assert_eq!(kept(&device, ""), None, "another account: {other_account}");
        let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
        assert_eq!(written(&pane, vcx), "");
    }
}

/// conduitd comes back: who is in charge isn't known for a moment, and a channel opened
/// then belongs to the account it was all the same.
#[gpui_kit::test]
fn a_channel_opened_while_the_accounts_are_read_keeps_its_words(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::two;
    for stays in [true, false] {
        let device = Device::default();
        let (daemon, stores, vcx) = bench(cx);
        on_device(&device, &daemon);
        let (area, vcx) = area(&stores, vcx);
        stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
        vcx.run_until_parked();
        stores.accounts.update(vcx, |a, cx| a.reset(cx));
        vcx.run_until_parked();
        let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
        write(&pane, "Kelp", vcx);
        if stays {
            stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
        } else {
            switch_account(&stores, vcx);
        }
        vcx.run_until_parked();
        if !stays {
            // Nothing of it is the next account's.
            leave(&stores, &area, vcx);
            let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
            assert_eq!(written(&pane, vcx), "");
            continue;
        }
        write(&pane, "Kelp on the slipway", vcx);
        pause(vcx);
        assert_eq!(kept(&device, "").as_deref(), Some("Kelp on the slipway"));
        drop(pane);
        leave(&stores, &area, vcx);
        let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
        assert_eq!(written(&pane, vcx), "Kelp on the slipway");
    }
}

#[gpui_kit::test]
fn the_words_are_their_accounts_alone(cx: &mut TestAppContext) {
    let device = Device::default();
    let (daemon, stores, vcx) = bench(cx);
    on_device(&device, &daemon);
    let (area, vcx) = area(&stores, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    write(&pane, "Kelp on the slipway", vcx);
    pause(vcx);
    drop(pane);
    show(&stores, &area, None, vcx);
    switch_account(&stores, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    assert_eq!(written(&pane, vcx), "");
    write(&pane, "Blake was here", vcx);
    pause(vcx);
    assert_eq!(kept(&device, "").as_deref(), Some("Kelp on the slipway"));
    let asked = daemon.calls::<methods::DraftsGet>().pop().unwrap();
    assert_eq!(asked["account"], "b");
}
