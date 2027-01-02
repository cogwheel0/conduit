//! What is written in a channel's box and its threads' is there again after a quit.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use gpui_kit::{Entity, TestAppContext, VisualTestContext};
use serde_json::{Value, json};

use super::kept_words_tests::{answers, area, show, write, written};
use super::*;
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
    let saves = area.read_with(vcx, |p, cx| {
        crate::views::panes::channels::keep_on_quit(p, cx)
    });
    assert_eq!(saves.len(), 1);
    assert_eq!(kept(&device, "").as_deref(), Some("Kelp on the slipway"));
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
