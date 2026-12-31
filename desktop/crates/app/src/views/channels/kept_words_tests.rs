//! What is written in a channel stays there while something else is shown.

use gpui_kit::{Entity, TestAppContext, VisualTestContext};

use super::*;
use crate::stores::layout::LayoutStore;
use crate::views::panes::AreaPane;
use crate::views::sheet::bench::bench;

fn area<'a>(
    stores: &Stores,
    vcx: &'a mut VisualTestContext,
) -> (Entity<AreaPane>, &'a mut VisualTestContext) {
    let temp = crate::temp_dir_kept_for_test();
    let layout = vcx.new(|_| LayoutStore::load(temp.join("layout.json")));
    let s = stores.clone();
    vcx.add_window_view(move |window, cx| AreaPane::new(s, layout, window, cx))
}

/// Shows channel `id`, or a chat.
fn show(
    stores: &Stores,
    area: &Entity<AreaPane>,
    id: Option<&str>,
    vcx: &mut VisualTestContext,
) -> Option<Entity<ChannelPane>> {
    stores.navigation.update(vcx, |n, cx| match id {
        Some(id) => n.open_item(AreaItem::Channel(id.into()), cx),
        None => n.open("chat-a", cx),
    });
    vcx.run_until_parked();
    let item = id.map(|id| AreaItem::Channel(id.into()));
    vcx.update(|window, cx| {
        area.update(cx, |p, cx| {
            crate::views::panes::channels::sync(p, item.as_ref(), window, cx)
        })
    });
    vcx.run_until_parked();
    area.read_with(vcx, |p, _| p.channel.clone())
}

fn write(pane: &Entity<ChannelPane>, text: &str, vcx: &mut VisualTestContext) {
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| c.set_text(text, window, cx))
    });
    vcx.run_until_parked();
}

fn written(pane: &Entity<ChannelPane>, vcx: &mut VisualTestContext) -> String {
    pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx))
}

/// The message the next post answers.
fn answers(pane: &Entity<ChannelPane>, vcx: &mut VisualTestContext) -> Option<String> {
    pane.read_with(vcx, |p, cx| p.store.read(cx).replying_to.clone())
}

fn posts(pane: &Entity<ChannelPane>, can_post: bool, vcx: &mut VisualTestContext) {
    let mut details = crate::stores::channel::tests::details("c1");
    details.channel.can_post = can_post;
    pane.update(vcx, |p, cx| {
        p.store.update(cx, |s, cx| {
            s.details = Some(details);
            cx.notify();
        })
    });
    vcx.run_until_parked();
}

#[gpui_kit::test]
fn a_channels_words_are_there_again_when_it_is(cx: &mut TestAppContext) {
    let (_daemon, stores, vcx) = bench(cx);
    let (area, vcx) = area(&stores, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    write(&pane, "Kelp on the slipway", vcx);

    let other = show(&stores, &area, Some("c2"), vcx).unwrap();
    assert_eq!(written(&other, vcx), "");
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    assert_eq!(written(&pane, vcx), "Kelp on the slipway");

    // A chat in between, and the channel read-only by then.
    show(&stores, &area, None, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    posts(&pane, false, vcx);
    assert_eq!(written(&pane, vcx), "Kelp on the slipway");
    pane.read_with(vcx, |p, cx| {
        assert!(!p.composer.read(cx).can_send(cx), "a post that is refused")
    });
}

#[gpui_kit::test]
fn a_file_for_an_https_address_says_why_in_a_channel_too(cx: &mut TestAppContext) {
    use crate::stores::composer::ComposerEvent;

    let (_daemon, stores, vcx) = bench(cx);
    let (area, vcx) = area(&stores, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    let words = vcx.update(|_, cx| cx.l10n().server_takes_files_https_only());
    let boxes = pane.read_with(vcx, |p, _| {
        [p.composer_store.clone(), p.thread_store.clone()]
    });
    for store in boxes {
        for (event, said) in [
            (
                ComposerEvent::AttachmentFailed {
                    id: Some(7),
                    name: "slipway.pdf".into(),
                    https_only: Some(crate::stores::composer::HttpsOnly::OpenWebUi),
                    said: None,
                },
                vec![words.clone()],
            ),
            (ComposerEvent::FileGone { id: 7 }, vec![]),
        ] {
            store.update(vcx, |_, cx| cx.emit(event));
            vcx.run_until_parked();
            let shown: Vec<String> = stores.toasts.read_with(vcx, |t, _| {
                t.toasts.iter().map(|t| t.message.clone()).collect()
            });
            assert_eq!(shown, said);
        }
    }
}

/// A file is refused once another account is in use, whether its channel was left
/// before or is still shown: the next account hears nothing of it.
#[gpui_kit::test]
fn a_file_refused_after_a_switch_is_not_named_to_the_next_account(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::composer::{ComposerEvent, HttpsOnly};
    use crate::views::sheet::bench::switch_account;

    let mut said = conduit_daemon::protocol::error("rpc.serverError", "upload failed");
    for (key, value) in [("name", "Harbour"), ("detail", "Not a type we take")] {
        said.args.insert(key.into(), value.into());
    }
    let refusals = [
        (None, Some(Box::new(said))),
        (Some(HttpsOnly::OpenWebUi), None),
    ];
    for left in [true, false] {
        let (_daemon, stores, vcx) = bench(cx);
        let (area, vcx) = area(&stores, vcx);
        let accounts = vec![
            account("a", "Avery", true, true),
            account("b", "Blake", false, true),
        ];
        (stores.accounts).update(vcx, |a, cx| a.adopt(list(accounts), cx));
        vcx.run_until_parked();
        let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
        write(&pane, "Kelp on the slipway", vcx);
        let boxes = pane.read_with(vcx, |p, _| {
            [p.composer_store.clone(), p.thread_store.clone()]
        });
        drop(pane);
        // One after the other: no more than three notices show at once.
        let refuse = |vcx: &mut VisualTestContext| {
            let mut told = 0;
            for store in &boxes {
                for (id, (https_only, said)) in refusals.iter().cloned().enumerate() {
                    store.update(vcx, |_, cx| {
                        cx.emit(ComposerEvent::AttachmentFailed {
                            id: Some(id as u64),
                            name: "slipway.pdf".into(),
                            https_only,
                            said,
                        })
                    });
                    vcx.run_until_parked();
                    told += stores
                        .toasts
                        .update(vcx, |t, _| std::mem::take(&mut t.toasts).len());
                }
            }
            told
        };
        assert_eq!(refuse(vcx), 4, "its own account in use, left {left}");
        if left {
            show(&stores, &area, None, vcx);
        }
        switch_account(&stores, vcx);
        assert_eq!(refuse(vcx), 0, "another one in use, left {left}");
    }
}

#[gpui_kit::test]
fn a_thread_a_file_and_an_edit_are_there_again_too(cx: &mut TestAppContext) {
    use crate::stores::composer::Attachment;

    let (_daemon, stores, vcx) = bench(cx);
    let (area, vcx) = area(&stores, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    pane.update_in(vcx, |p, window, cx| {
        p.composer_store.update(cx, |c, _| {
            c.attachments
                .push(Attachment::uploaded_for_test(7, "slipway.pdf", "f7"))
        });
        p.open_thread("m1".into(), window, cx);
    });
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| {
        p.thread_composer
            .update(cx, |c, cx| c.set_text("In the thread", window, cx));
        p.store.update(cx, |s, cx| {
            s.start_editing(Some("m2".into()), false, cx);
            s.edit_draft = Some("Kelp, all of it".into());
            s.reply_to(Some("m3".into()), cx);
        });
    });
    vcx.run_until_parked();

    show(&stores, &area, Some("c2"), vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    pane.read_with(vcx, |p, cx| {
        let files = &p.composer_store.read(cx).attachments;
        assert_eq!(files.len(), 1);
        assert_eq!(files[0].name, "slipway.pdf");
        let store = p.store.read(cx);
        assert_eq!(store.editing.as_deref(), Some("m2"));
        assert_eq!(store.edit_draft.as_deref(), Some("Kelp, all of it"));
        assert_eq!(store.replying_to.as_deref(), Some("m3"));
    });
    let in_thread = |id: &str, vcx: &mut VisualTestContext| {
        pane.update_in(vcx, |p, window, cx| p.open_thread(id.into(), window, cx));
        vcx.run_until_parked();
        pane.read_with(vcx, |p, cx| p.thread_composer.read(cx).text(cx))
    };
    assert_eq!(in_thread("m9", vcx), "");
    assert_eq!(in_thread("m1", vcx), "In the thread");
}

#[gpui_kit::test]
fn words_stay_with_the_account_they_were_written_in(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    use crate::views::sheet::bench::switch_account;

    let (_daemon, stores, vcx) = bench(cx);
    let (area, vcx) = area(&stores, vcx);
    let use_a = |vcx: &mut VisualTestContext| {
        let accounts = vec![
            account("a", "Avery", true, true),
            account("b", "Blake", false, true),
        ];
        stores
            .accounts
            .update(vcx, |a, cx| a.adopt(list(accounts), cx));
        vcx.run_until_parked();
    };
    use_a(vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    write(&pane, "Avery's", vcx);

    show(&stores, &area, None, vcx);
    switch_account(&stores, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    assert_eq!(written(&pane, vcx), "", "one account's words under another");
    write(&pane, "Blake's", vcx);

    show(&stores, &area, None, vcx);
    use_a(vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    assert_eq!(written(&pane, vcx), "Avery's");

    // An account that is removed takes its words along.
    show(&stores, &area, None, vcx);
    stores.accounts.update(vcx, |a, cx| {
        a.adopt(list(vec![account("b", "Blake", true, true)]), cx)
    });
    vcx.run_until_parked();
    use_a(vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    assert_eq!(written(&pane, vcx), "");
}

/// Somebody else signs in to the same saved account: whether the channel was
/// left or is still shown, they find nothing. The same person does.
#[gpui_kit::test]
fn words_are_not_there_for_the_next_person_of_an_account(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};

    let (_daemon, stores, vcx) = bench(cx);
    let (area, vcx) = area(&stores, vcx);
    let signs_in = |name: &str, vcx: &mut VisualTestContext| {
        for session in [false, true] {
            // A session that ran out leaves its person's name.
            let name = if session { name } else { "Avery" };
            stores.accounts.update(vcx, |a, cx| {
                a.adopt(list(vec![account("a", name, true, session)]), cx)
            });
            vcx.run_until_parked();
        }
    };
    for left in [true, false] {
        signs_in("Avery", vcx);
        let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
        write(&pane, "Kelp on the slipway", vcx);
        drop(pane);
        for (name, found) in [("Avery", "Kelp on the slipway"), ("Blake", "")] {
            if left {
                show(&stores, &area, None, vcx);
            }
            signs_in(name, vcx);
            let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
            assert_eq!(written(&pane, vcx), found, "{name}, left: {left}");
        }
    }
}

/// The list doesn't always say who is signed in. Written under whoever it was,
/// the words stay only while it can't be anybody else.
#[gpui_kit::test]
fn words_of_a_person_not_known_go_with_the_sign_in(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};

    let (_daemon, stores, vcx) = bench(cx);
    let (area, vcx) = area(&stores, vcx);
    let is = |(name, session): (Option<&str>, bool), vcx: &mut VisualTestContext| {
        let mut a = account("a", name.unwrap_or_default(), true, session);
        a.user = a.user.filter(|_| name.is_some());
        stores
            .accounts
            .update(vcx, |s, cx| s.adopt(list(vec![a]), cx));
        vcx.run_until_parked();
    };
    let unknown = (None, true);
    let avery = (Some("Avery"), true);
    let blake = (Some("Blake"), true);
    let kept = "Kelp on the slipway";
    for (steps, found) in [
        // Learned while the sign-in lasts, and compared from then on.
        (vec![unknown, avery], kept),
        (vec![unknown, avery, (Some("Avery"), false), avery], kept),
        (vec![unknown, avery, (Some("Avery"), false), blake], ""),
        // Never known, and signed out.
        (vec![unknown, (None, false), blake], ""),
        (vec![unknown, (None, false), unknown], ""),
        // Known, and now it could be anybody.
        (vec![avery, unknown], ""),
    ] {
        for left in [true, false] {
            is(steps[0], vcx);
            let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
            write(&pane, kept, vcx);
            drop(pane);
            if left {
                show(&stores, &area, None, vcx);
            }
            for step in &steps[1..] {
                is(*step, vcx);
            }
            let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
            assert_eq!(written(&pane, vcx), found, "{steps:?}, left: {left}");
            write(&pane, "", vcx);
            show(&stores, &area, None, vcx);
        }
    }
}

#[gpui_kit::test]
fn a_reply_chosen_and_nothing_written_is_there_again(cx: &mut TestAppContext) {
    let (_daemon, stores, vcx) = bench(cx);
    let (area, vcx) = area(&stores, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    pane.update_in(vcx, |p, window, cx| p.reply_to("m3".into(), window, cx));
    drop(pane);
    show(&stores, &area, Some("c2"), vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    assert_eq!(answers(&pane, vcx).as_deref(), Some("m3"));
}

/// The channel is open again by the time its post is refused: what the post
/// answered comes back with its words, unless another reply was chosen.
#[gpui_kit::test]
fn a_refused_reply_reaches_the_channel_opened_again(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.on::<methods::ChannelsPost>(|_| {
        Err(conduit_daemon::protocol::error("rpc.timeout", "slow"))
    });
    let (area, vcx) = area(&stores, vcx);
    // Chosen in the channel opened again; an empty one is taken back at once.
    for (chosen, left_again, then) in [
        (None, false, Some("m3")),
        (Some("m5"), false, Some("m5")),
        (Some(""), false, None),
        (None, true, Some("m3")),
        (Some("m5"), true, Some("m5")),
        (Some(""), true, None),
    ] {
        let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
        write(&pane, "Kelp on the slipway", vcx);
        let held = daemon.hold_one::<methods::ChannelsPost>(0);
        pane.update_in(vcx, |p, window, cx| {
            p.reply_to("m3".into(), window, cx);
            p.composer.update(cx, |c, cx| c.submit(window, cx));
        });
        vcx.run_until_parked();
        assert_eq!(answers(&pane, vcx), None);
        drop(pane);
        show(&stores, &area, Some("c2"), vcx);
        let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
        if let Some(id) = chosen {
            pane.update_in(vcx, |p, window, cx| {
                p.reply_to("m5".into(), window, cx);
                if id.is_empty() {
                    p.store.update(cx, |s, cx| s.reply_to(None, cx));
                }
            });
        }
        drop(pane);
        if left_again {
            show(&stores, &area, Some("c2"), vcx);
        }
        held.release();
        vcx.run_until_parked();
        let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
        assert_eq!(written(&pane, vcx), "Kelp on the slipway");
        assert_eq!(answers(&pane, vcx).as_deref(), then, "{chosen:?}");
        write(&pane, "", vcx);
        pane.update(vcx, |p, cx| {
            p.store.update(cx, |s, cx| s.reply_to(None, cx))
        });
        drop(pane);
        show(&stores, &area, Some("c2"), vcx);
    }
}

/// A thread's first message has a field in the channel and one in the thread:
/// the words typed last stay.
#[gpui_kit::test]
fn an_edit_begun_in_two_places_keeps_the_words_typed_last(cx: &mut TestAppContext) {
    let (_daemon, stores, vcx) = bench(cx);
    let (area, vcx) = area(&stores, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    pane.update_in(vcx, |p, window, cx| p.open_thread("m1".into(), window, cx));
    vcx.run_until_parked();
    pane.update(vcx, |p, cx| {
        p.store
            .update(cx, |s, cx| s.start_editing(Some("m1".into()), false, cx))
    });
    let sides = pane.read_with(vcx, |p, _| [p.timeline.clone(), p.thread.clone().unwrap()]);
    let fields =
        sides.map(|t| t.update_in(vcx, |t, window, cx| t.edit_field("m1", "Kelp", window, cx)));
    vcx.run_until_parked();
    fields[1].update_in(vcx, |s, window, cx| s.insert(" and moss", window, cx));
    vcx.run_until_parked();
    drop(pane);
    show(&stores, &area, Some("c2"), vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    let kept = pane.read_with(vcx, |p, cx| p.store.read(cx).edit_draft.clone());
    assert!(kept.is_some_and(|text| text.contains(" and moss")));
}

/// Somebody else signed in to the account while a post was out: refused, its
/// words come back to nobody, and no file goes out from there.
#[gpui_kit::test]
fn words_that_went_with_their_person_stay_gone(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list};

    let (daemon, stores, vcx) = bench(cx);
    daemon.on::<methods::ChannelsPost>(|_| {
        Err(conduit_daemon::protocol::error("rpc.timeout", "slow"))
    });
    let (area, vcx) = area(&stores, vcx);
    let signs_in = |name: &str, vcx: &mut VisualTestContext| {
        stores.accounts.update(vcx, |a, cx| {
            a.adopt(list(vec![account("a", name, true, true)]), cx)
        });
        vcx.run_until_parked();
    };
    signs_in("Avery", vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    write(&pane, "Kelp on the slipway", vcx);
    let held = daemon.hold_one::<methods::ChannelsPost>(0);
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| c.submit(window, cx))
    });
    vcx.run_until_parked();
    let words = pane.read_with(vcx, |p, _| p.words.clone());
    drop(pane);
    show(&stores, &area, Some("c2"), vcx);
    signs_in("Blake", vcx);
    held.release();
    vcx.run_until_parked();
    let composer = words.read_with(vcx, |w, _| w.composer.clone());
    assert_eq!(composer.read_with(vcx, |c, cx| c.text(cx)), "");
    assert!(words.read_with(vcx, |w, _| w.sends_no_file()));
}

/// A refused thread post gives back no reply of the channel's own box, taken
/// back since.
#[gpui_kit::test]
fn a_refused_thread_post_leaves_the_channels_reply(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.on::<methods::ChannelsPost>(|_| {
        Err(conduit_daemon::protocol::error("rpc.timeout", "slow"))
    });
    let (area, vcx) = area(&stores, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    pane.update_in(vcx, |p, window, cx| {
        p.open_thread("m1".into(), window, cx);
        p.reply_to("m3".into(), window, cx);
    });
    vcx.run_until_parked();
    let held = daemon.hold_one::<methods::ChannelsPost>(0);
    pane.update_in(vcx, |p, window, cx| {
        p.thread_composer.update(cx, |c, cx| {
            c.set_text("In the thread", window, cx);
            c.submit(window, cx)
        });
    });
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::ChannelsPost>().len(), 1);
    drop(pane);
    show(&stores, &area, Some("c2"), vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    pane.update(vcx, |p, cx| {
        p.store.update(cx, |s, cx| s.reply_to(None, cx))
    });
    held.release();
    vcx.run_until_parked();
    assert_eq!(answers(&pane, vcx), None);
}

#[gpui_kit::test]
fn a_post_refused_after_the_channel_was_left_gives_its_words_back(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.on::<methods::ChannelsPost>(|_| {
        Err(conduit_daemon::protocol::error("rpc.timeout", "slow"))
    });
    let (area, vcx) = area(&stores, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    write(&pane, "Kelp on the slipway", vcx);
    let held = daemon.hold_one::<methods::ChannelsPost>(0);
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| c.submit(window, cx))
    });
    vcx.run_until_parked();
    assert_eq!(written(&pane, vcx), "");
    drop(pane);

    show(&stores, &area, Some("c2"), vcx);
    held.release();
    vcx.run_until_parked();
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    assert_eq!(written(&pane, vcx), "Kelp on the slipway");
}

/// What wasn't sent goes back to its own box as the channel goes, behind what is
/// written there by then: at once or, still on its way, as it fails.
#[gpui_kit::test]
fn a_message_that_was_not_sent_goes_back_behind_the_words_there(cx: &mut TestAppContext) {
    use crate::stores::channel::sending::tests::written as message;

    let (daemon, stores, vcx) = bench(cx);
    let (area, vcx) = area(&stores, vcx);
    let away = || conduit_daemon::protocol::error("net.connectionFailed", "away");
    for late in [false, true] {
        let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
        write(&pane, "", vcx);
        daemon.on::<conduit_protocol::methods::ChannelsPost>(move |_| Err(away()));
        let held = late.then(|| daemon.hold::<conduit_protocol::methods::ChannelsPost>());
        pane.update_in(vcx, |p, window, cx| {
            p.store
                .update(cx, |s, cx| s.reply_to(Some("m1".into()), cx));
            let mut written = message("Low tide at six", None);
            written.used = p.composer_store.read(cx).one_shot();
            let answer = p
                .store
                .update(cx, |s, cx| s.post(written, "Robin".into(), cx));
            p.follow_post(answer, window, cx);
        });
        vcx.run_until_parked();
        assert_eq!(answers(&pane, vcx), None);
        write(&pane, "Bring boots", vcx);

        let other = show(&stores, &area, Some("c2"), vcx).unwrap();
        if let Some(held) = held {
            held.release();
            vcx.run_until_parked();
        }
        assert_eq!(written(&other, vcx), "");
        let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
        assert_eq!(
            written(&pane, vcx),
            "Bring boots\n\nLow tide at six",
            "late: {late}"
        );
        assert_eq!(answers(&pane, vcx).as_deref(), Some("m1"));
        pane.update_in(vcx, |p, _, cx| {
            p.store.update(cx, |s, cx| s.reply_to(None, cx))
        });
    }
}

#[gpui_kit::test]
fn who_types_in_a_thread_doesnt_type_in_the_channel(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    let (area, vcx) = area(&stores, vcx);
    let pane = show(&stores, &area, Some("c1"), vcx).unwrap();
    pane.update_in(vcx, |p, window, cx| p.open_thread("m1".into(), window, cx));
    vcx.run_until_parked();
    for (in_thread, told) in [(true, 0), (false, 1)] {
        pane.update_in(vcx, |p, window, cx| {
            let composer = match in_thread {
                true => &p.thread_composer,
                false => &p.composer,
            };
            composer.update(cx, |c, cx| {
                c.set_text("Kelp", window, cx);
                // As a key does it.
                c.input.update(cx, |_, cx| cx.emit(InputEvent::Change));
            })
        });
        vcx.run_until_parked();
        let typing = daemon.calls::<methods::ChannelsTyping>().len();
        assert_eq!(typing, told, "in the thread: {in_thread}");
    }
}
