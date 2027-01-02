//! NotePane's recording and playback tests, moved whole.

use super::*;

/// The pane's player holds recording `key` (loading, as one from the
/// server would be).
fn hold_recording(pane: &Entity<NotePane>, vcx: &mut gpui_kit::VisualTestContext) {
    let audio = pane.read_with(vcx, |p, _| p.audio.clone());
    audio.update(vcx, |a, cx| {
        let source = super::super::super::audio::AudioSource::File {
            server_id: "server".into(),
            file_id: "trail-sounds".into(),
        };
        a.toggle("trail-sounds", source, None, Some("a".into()), cx)
    });
    assert_eq!(
        audio.read_with(vcx, |a, _| a.current_key().map(str::to_string)),
        Some("trail-sounds".into())
    );
}

fn held_recording(
    pane: &Entity<NotePane>,
    vcx: &mut gpui_kit::VisualTestContext,
) -> Option<String> {
    let audio = pane.read_with(vcx, |p, _| p.audio.clone());
    audio.read_with(vcx, |a, _| a.current_key().map(str::to_string))
}

/// A note left while its save is still out stays alive a while: its
/// recording stops with the leaving, not when the save lands.
#[gpui_kit::test]
fn leaving_a_note_stops_its_recording(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::navigation::AreaItem;
    let (daemon, stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let held = daemon.hold::<methods::NotesSave>();
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx))
    });
    hold_recording(&pane, vcx);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    vcx.run_until_parked();
    assert_eq!(
        held_recording(&pane, vcx),
        None,
        "the note's recording went on playing after it was left"
    );
    drop(held);
    vcx.run_until_parked();
}

/// A recording belongs to the account in charge when it started, even
/// in a pane opened before any account was: another account taking
/// charge stops it, whether it is loading or already held.
#[gpui_kit::test]
fn another_account_stops_a_recording_in_a_pane_opened_with_none(cx: &mut gpui_kit::TestAppContext) {
    use std::sync::{Arc, Mutex};

    use conduit_protocol::{NoteRecordingDto, NoteRecordings};

    use crate::stores::accounts::tests::{account, list};
    use crate::stores::navigation::AreaItem;
    let (daemon, stores, area, vcx) = bench::open(cx);
    let rec = |id: &str| NoteRecordingDto {
        id: id.into(),
        name: format!("{id}.m4a"),
        state: NoteRecordingState::Waiting,
        size: 1,
        created_at_ms: 1,
        page_id: None,
        needs_https: false,
    };
    let listed: Arc<Mutex<Vec<NoteRecordingDto>>> = Arc::default();
    {
        let listed = listed.clone();
        daemon.on::<methods::NotesRecordings>(move |p| {
            Ok(serde_json::to_value(NoteRecordings {
                note_id: p["id"].as_str().unwrap_or("n2").into(),
                recordings: listed.lock().unwrap().clone(),
            })
            .unwrap())
        });
    }
    let accounts = |active: Option<&str>| {
        list(vec![
            account("a", "Avery", active == Some("a"), true),
            account("b", "Blair", active == Some("b"), true),
        ])
    };
    // No account in charge yet: the next note opens under none.
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts(None), cx));
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n2".into()), cx));
    vcx.run_until_parked();
    let pane = bench::pane(&area, vcx);
    assert_eq!(pane.read_with(vcx, |p, _| p.opened_under.clone()), None);
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts(Some("a")), cx));
    *listed.lock().unwrap() = vec![rec("r1"), rec("r2")];
    pane.update(vcx, |p, cx| p.refresh_recordings(cx));
    vcx.run_until_parked();
    let audio = pane.read_with(vcx, |p, _| p.audio.clone());
    // Loading under A when B takes charge.
    pane.update(vcx, |p, cx| p.toggle_waiting("r1", cx));
    assert_eq!(
        audio.read_with(vcx, |a, _| a.state("waiting:r1").map(|s| s.phase)),
        Some(super::super::super::audio::Phase::Loading)
    );
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts(Some("b")), cx));
    assert_eq!(
        held_recording(&pane, vcx),
        None,
        "A's recording kept loading after B took charge"
    );
    vcx.run_until_parked();
    assert_eq!(held_recording(&pane, vcx), None);
    // Held (its load done) under A when B takes charge.
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts(Some("a")), cx));
    pane.update(vcx, |p, cx| p.toggle_waiting("r2", cx));
    vcx.run_until_parked();
    assert_eq!(held_recording(&pane, vcx), Some("waiting:r2".into()));
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts(Some("b")), cx));
    assert_eq!(
        held_recording(&pane, vcx),
        None,
        "A's recording went on playing after B took charge"
    );
}

/// A note deleted elsewhere shows no Play/Pause any more: its recording
/// stops when a refresh finds it missing.
#[gpui_kit::test]
fn a_note_found_missing_stops_its_recording(cx: &mut gpui_kit::TestAppContext) {
    use conduit_protocol::NoteResult;
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    // The stored note gains a recording card (another device attached it).
    daemon.on::<methods::NotesGet>(|_| {
        let mut detail = bench::detail("n1", "main", "First page");
        detail.ops = vec![
            serde_json::json!({ "insert": "First page\n" }),
            serde_json::json!({
                "insert": "tide.wav",
                "attributes": { "link": "/api/v1/files/f1/content" }
            }),
            serde_json::json!({ "insert": "\n" }),
        ];
        Ok(serde_json::to_value(conduit_protocol::NoteResult { note: Some(detail) }).unwrap())
    });
    pane.update(vcx, |p, cx| p.changed_elsewhere(cx));
    vcx.run_until_parked();
    assert_eq!(
        pane.read_with(vcx, |p, cx| p.editor.read(cx).cards().len()),
        1,
        "the stored card was taken in"
    );
    let audio = pane.read_with(vcx, |p, _| p.audio.clone());
    audio.update(vcx, |a, cx| {
        let source = super::super::super::audio::AudioSource::File {
            server_id: "server".into(),
            file_id: "f1".into(),
        };
        a.toggle("f1", source, None, Some("a".into()), cx)
    });
    assert_eq!(held_recording(&pane, vcx), Some("f1".into()));
    // Deleted elsewhere: the refresh finds no note.
    daemon
        .on::<methods::NotesGet>(|_| Ok(serde_json::to_value(NoteResult { note: None }).unwrap()));
    pane.update(vcx, |p, cx| p.changed_elsewhere(cx));
    vcx.run_until_parked();
    assert_eq!(pane.read_with(vcx, |p, _| p.load.clone()), Load::Missing);
    assert_eq!(
        held_recording(&pane, vcx),
        None,
        "a missing note's recording went on playing with no control"
    );
}

/// An attachment plays only while the note offers Play for it: removing
/// the one playing stops it; removing another leaves it playing.
#[gpui_kit::test]
fn removing_the_playing_attachment_stops_it(cx: &mut gpui_kit::TestAppContext) {
    use std::sync::{Arc, Mutex};

    use conduit_protocol::NoteFile;
    let file = |id: &str, name: &str| NoteFile {
        id: id.into(),
        name: name.into(),
        size: None,
        content_type: None,
    };
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let attached = Arc::new(Mutex::new(vec![
        file("f1", "tide.wav"),
        file("f2", "gull.wav"),
    ]));
    {
        let attached = attached.clone();
        daemon.on::<methods::NotesDetach>(move |p| {
            let gone = p["fileId"].as_str().unwrap_or_default().to_string();
            let mut files = attached.lock().unwrap();
            files.retain(|f| f.id != gone);
            let mut detail = bench::detail("n1", "main", "kept");
            detail.files = files.clone();
            Ok(serde_json::to_value(detail).unwrap())
        });
    }
    daemon.on::<methods::NotesSave>(|_| {
        Ok(serde_json::to_value(bench::detail("n1", "main", "kept")).unwrap())
    });
    let pane = bench::pane(&area, vcx);
    let links = [
        FileLink {
            id: "f1".into(),
            name: "tide.wav".into(),
        },
        FileLink {
            id: "f2".into(),
            name: "gull.wav".into(),
        },
    ];
    pane.update(vcx, |p, cx| {
        if let Some(d) = &mut p.detail {
            d.files = attached.lock().unwrap().clone();
        }
        p.editor.update(cx, |e, cx| e.append_cards(&links, cx));
    });
    vcx.run_until_parked();
    let audio = pane.read_with(vcx, |p, _| p.audio.clone());
    audio.update(vcx, |a, cx| {
        let source = super::super::super::audio::AudioSource::File {
            server_id: "server".into(),
            file_id: "f1".into(),
        };
        a.toggle("f1", source, None, Some("a".into()), cx)
    });
    pane.update(vcx, |p, cx| p.remove_file(links[1].clone(), cx));
    vcx.run_until_parked();
    assert_eq!(
        held_recording(&pane, vcx),
        Some("f1".into()),
        "removing another attachment stopped this one"
    );
    pane.update(vcx, |p, cx| p.remove_file(links[0].clone(), cx));
    assert_eq!(
        held_recording(&pane, vcx),
        None,
        "a removed attachment went on playing with no control"
    );
    vcx.run_until_parked();
    assert_eq!(held_recording(&pane, vcx), None);
}

/// A waiting recording plays only while its row offers Play: the list
/// read again keeps it playing while it stays playable, and stops it
/// once it uploads (no control left) or has gone.
#[gpui_kit::test]
fn a_waiting_recording_stops_once_its_row_offers_no_play(cx: &mut gpui_kit::TestAppContext) {
    use std::sync::{Arc, Mutex};

    use conduit_protocol::NoteRecordings;
    let rec = |id: &str, state: NoteRecordingState| NoteRecordingDto {
        id: id.into(),
        name: format!("{id}.m4a"),
        state,
        size: 1,
        created_at_ms: 1,
        page_id: None,
        needs_https: false,
    };
    let (daemon, _stores, area, vcx) = bench::open(cx);
    let listed: Arc<Mutex<Vec<NoteRecordingDto>>> = Arc::default();
    {
        let listed = listed.clone();
        daemon.on::<methods::NotesRecordings>(move |_| {
            Ok(serde_json::to_value(NoteRecordings {
                note_id: "n1".into(),
                recordings: listed.lock().unwrap().clone(),
            })
            .unwrap())
        });
    }
    let pane = bench::pane(&area, vcx);
    let list_again = |now: Vec<NoteRecordingDto>, vcx: &mut gpui_kit::VisualTestContext| {
        *listed.lock().unwrap() = now;
        pane.update(vcx, |p, cx| p.refresh_recordings(cx));
        vcx.run_until_parked();
    };
    use NoteRecordingState::{Uploading, Waiting};
    list_again(vec![rec("r1", Waiting), rec("r2", Waiting)], vcx);
    pane.update(vcx, |p, cx| p.toggle_waiting("r1", cx));
    assert_eq!(held_recording(&pane, vcx), Some("waiting:r1".into()));
    // Another one starts uploading; this one still offers Play.
    list_again(vec![rec("r1", Waiting), rec("r2", Uploading)], vcx);
    assert_eq!(
        held_recording(&pane, vcx),
        Some("waiting:r1".into()),
        "a recording still playable was stopped"
    );
    // It uploads: its row has no Play/Pause left.
    list_again(vec![rec("r1", Uploading), rec("r2", Uploading)], vcx);
    assert_eq!(
        held_recording(&pane, vcx),
        None,
        "an uploading recording went on playing with no control"
    );
    // One that goes from the list stops too.
    list_again(vec![rec("r3", Waiting)], vcx);
    pane.update(vcx, |p, cx| p.toggle_waiting("r3", cx));
    list_again(vec![], vcx);
    assert_eq!(
        held_recording(&pane, vcx),
        None,
        "a recording gone from the list went on playing"
    );
}

/// Another account taking charge stops a recording the note opened
/// under the last one was playing.
#[gpui_kit::test]
fn another_account_stops_the_notes_recording(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    let (_daemon, stores, area, vcx) = bench::open(cx);
    let accounts = |active: &str| {
        list(vec![
            account("a", "Avery", active == "a", true),
            account("b", "Blair", active == "b", true),
        ])
    };
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts("a"), cx));
    vcx.run_until_parked();
    let pane = bench::pane(&area, vcx);
    hold_recording(&pane, vcx);
    stores
        .accounts
        .update(vcx, |a, cx| a.adopt(accounts("b"), cx));
    vcx.run_until_parked();
    assert_eq!(
        held_recording(&pane, vcx),
        None,
        "the last account's recording went on playing"
    );
}

/// Record Audio with the microphone refused offers the OS's microphone
/// settings, as dictation and calls do; pressed again, after another
/// message too, it is still one notice.
#[gpui_kit::test]
fn a_refused_microphone_offers_its_settings(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::dictation::{Notice, open_settings_label};
    use crate::voice::InputOverride;
    let (_daemon, stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let l10n = vcx.update(|_, cx| cx.l10n().clone());
    let url = Notice::MicrophoneDenied.settings_url();
    let refused = |vcx: &mut gpui_kit::VisualTestContext| {
        pane.update(vcx, |p, cx| {
            assert!(p.recorder.is_none(), "the last refusal is still out");
            p.record_input = Some(InputOverride::Denied);
            p.record_audio(cx);
            assert!(p.recorder.is_some());
        });
        vcx.run_until_parked();
        let toasts = stores.toasts.read_with(vcx, |t, _| t.toasts.clone());
        let words = l10n.desktop_microphone_unavailable();
        let mut said = toasts.into_iter().filter(|t| t.message == words);
        let toast = said.next().expect("the refusal said");
        assert!(said.next().is_none(), "said twice");
        assert_eq!(
            toast.action_label,
            url.map(|_| open_settings_label(&l10n)),
            "a button where there is a page to open"
        );
        toast
    };
    let first = refused(vcx);
    stores.toasts.update(vcx, |t, cx| {
        t.show(conduit_protocol::NoticeLevel::Error, "Another message", cx)
    });
    let second = refused(vcx);
    assert_ne!(first.id, second.id, "the second refusal was not said");
}

/// A recording in the note that the server takes at its https address only
/// says that when it is to be written down.
#[gpui_kit::test]
fn a_transcript_refused_for_the_servers_address_says_so(cx: &mut gpui_kit::TestAppContext) {
    let (_daemon, stores, area, vcx) = bench::open(cx);
    let l10n = vcx.update(|_, cx| cx.l10n().clone());
    let pane = bench::pane(&area, vcx);
    for (https_only, words) in [
        (false, l10n.desktop_transcription_failed()),
        (true, l10n.server_takes_files_https_only()),
    ] {
        let mut refused = conduit_daemon::protocol::error("rpc.serverError", "redirected");
        if https_only {
            refused.args.insert("httpsOnly".into(), "true".into());
        }
        pane.update(vcx, |p, cx| {
            let asked = Transcription {
                block: None,
                page: p.page_asked,
            };
            p.transcribed(asked, Err(refused), cx)
        });
        assert_eq!(said(&stores, vcx).last(), Some(&(words, None)));
    }
}

/// A file the server didn't take for a note says why, as in a message, but not
/// where the note was opened under no account: another one may be in use by now.
#[gpui_kit::test]
fn a_file_refused_for_a_note_says_what_the_server_said(cx: &mut gpui_kit::TestAppContext) {
    let (_daemon, stores, area, vcx) = bench::open(cx);
    let l10n = vcx.update(|_, cx| cx.l10n().clone());
    let pane = bench::pane(&area, vcx);
    let mut refused = conduit_daemon::protocol::error("rpc.serverError", "upload failed");
    for (key, value) in [("name", "Harbour"), ("detail", "Not a type we take")] {
        refused.args.insert(key.into(), value.into());
    }
    let tides = l10n.desktop_attachment_failed("tides.txt");
    let heron = l10n.desktop_attachment_failed("heron.png");
    let says = l10n.answer_error_server_says("Harbour", "Not a type we take");
    for (account, words) in [
        (Some("a".to_string()), format!("{tides}\n{says}")),
        (None, tides.clone()),
    ] {
        let files = vec![
            ("tides.txt".to_string(), Some(refused.clone())),
            ("heron.png".to_string(), None),
        ];
        stores.toasts.update(vcx, |t, _| t.toasts.clear());
        pane.update(vcx, |p, cx| {
            p.opened_under = account;
            p.say_not_attached(files, false, cx)
        });
        assert_eq!(said(&stores, vcx), [(words, None), (heron.clone(), None)]);
    }
}

/// A file for a note that isn't taken, through the pane's own path: told while its
/// account is in use, gone with that notice as another takes charge, and told to
/// nobody where it is refused only after the switch.
#[gpui_kit::test]
fn a_file_refused_for_the_last_accounts_note_is_not_told_to_the_next(
    cx: &mut gpui_kit::TestAppContext,
) {
    use crate::views::sheet::bench::switch_account;
    for late in [false, true] {
        let (daemon, stores, area, vcx) = bench::open(cx);
        let pane = bench::pane(&area, vcx);
        daemon.on::<methods::NotesSave>(|p| {
            let page = p["pageId"].as_str().unwrap_or("main").to_string();
            Ok(serde_json::to_value(bench::detail("n1", &page, "kept")).unwrap())
        });
        // The file goes up once the note is saved, and there is no server to take it.
        let saving = daemon.hold::<methods::NotesSave>();
        pane.update(vcx, |p, cx| {
            p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx));
            p.attach_paths(vec!["tides.txt".into()], cx);
        });
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::NotesSave>().len(), 1, "late {late}");
        if late {
            switch_account(&stores, vcx);
        }
        drop(saving);
        vcx.run_until_parked();
        if !late {
            let failed = vcx.update(|_, cx| cx.l10n().desktop_attachment_failed("tides.txt"));
            assert_eq!(said(&stores, vcx), [(failed, None)]);
            switch_account(&stores, vcx);
        }
        assert_eq!(said(&stores, vcx), [], "late {late}");
    }
}

/// A recording kept only after a switch is not told to the next account; that one
/// is lost is, as nothing says so later.
#[gpui_kit::test]
fn after_a_switch_only_a_lost_recording_is_told(cx: &mut gpui_kit::TestAppContext) {
    use crate::views::sheet::bench::switch_account;
    for (late, kept) in [(false, true), (true, true), (false, false), (true, false)] {
        let (daemon, stores, area, vcx) = bench::open(cx);
        let pane = bench::pane(&area, vcx);
        daemon.once::<methods::NotesAddRecording>(if kept {
            Ok(conduit_protocol::NoteRecordings {
                note_id: "n1".into(),
                recordings: vec![],
            })
        } else {
            Err(conduit_daemon::protocol::error("x", "no"))
        });
        let keeping = daemon.hold::<methods::NotesAddRecording>();
        pane.update(vcx, |p, cx| {
            p.keep_recording(bench::take(p, "main", cx), cx)
        });
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::NotesAddRecording>().len(), 1);
        if late {
            switch_account(&stores, vcx);
        }
        drop(keeping);
        let told = said(&stores, vcx).len();
        assert_eq!(
            told,
            usize::from(!late || !kept),
            "late {late}, kept {kept}"
        );
        // Quit no longer waits for it, told or not.
        assert_eq!(pane.read_with(vcx, |p, _| p.recordings_out), 0);
    }
}

/// Why a dictation stopped is for the account it was made under.
#[gpui_kit::test]
fn why_dictation_stopped_is_not_told_to_the_next_account(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::dictation::Notice;
    let (_daemon, stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let dictation = pane.read_with(vcx, |p, _| p.dictation.clone());
    for (switched, told) in [(false, 1), (true, 0)] {
        if switched {
            crate::views::sheet::bench::switch_account(&stores, vcx);
            stores.toasts.update(vcx, |t, _| t.toasts.clear());
        }
        dictation.update(vcx, |d, cx| {
            d.notice = Some(Notice::TranscriptionFailed(None));
            cx.emit(DictationEvent::Ended { restore: false });
        });
        assert_eq!(said(&stores, vcx).len(), told, "switched {switched}");
    }
}

/// A recording that ends, or reaches conduitd, only as another account is in
/// charge is not lost: its note, left meanwhile, hands it over once its own
/// account is back, and nothing says before that it couldn't be saved.
#[gpui_kit::test]
fn a_recording_is_kept_once_its_account_is_back(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::navigation::AreaItem;
    use crate::views::sheet::bench::switch_account;
    // When its account is back: before conduitd's refusal is in, or after.
    for (ends_after_switch, back_before_answer) in [(true, false), (false, false), (false, true)] {
        let case = format!("ends after {ends_after_switch}, back before {back_before_answer}");
        let (daemon, stores, area, vcx) = bench::open(cx);
        let back = |vcx: &mut gpui_kit::VisualTestContext| {
            stores.accounts.update(vcx, |a, cx| {
                a.adopt(
                    list(vec![
                        account("a", "Avery", true, true),
                        account("b", "Blake", false, true),
                    ]),
                    cx,
                )
            });
            vcx.run_until_parked();
        };
        back(vcx);
        let pane = bench::pane(&area, vcx);
        daemon.on::<methods::NotesAddRecording>(|_| {
            Ok(serde_json::to_value(conduit_protocol::NoteRecordings {
                note_id: "n1".into(),
                recordings: vec![],
            })
            .unwrap())
        });
        let asked = || daemon.calls::<methods::NotesAddRecording>();
        let keep = |vcx: &mut gpui_kit::VisualTestContext| {
            pane.update(vcx, |p, cx| p.keep_recording(bench::take(p, "p2", cx), cx));
            vcx.run_until_parked();
        };
        let mut sent = 0;
        if ends_after_switch {
            switch_account(&stores, vcx);
            keep(vcx);
            assert_eq!(asked().len(), 0, "{case}: handed to another account");
        } else {
            let mut refused = conduit_daemon::protocol::error("auth.sessionExpired", "another");
            refused.args.insert("reason".into(), "account".into());
            daemon.once::<methods::NotesAddRecording>(Err(refused));
            let answer = daemon.hold::<methods::NotesAddRecording>();
            keep(vcx);
            switch_account(&stores, vcx);
            if back_before_answer {
                back(vcx);
            }
            drop(answer);
            vcx.run_until_parked();
            sent = 1;
            assert_eq!(asked().len(), sent, "{case}");
        }
        assert_eq!(said(&stores, vcx), [], "{case}");
        let left = pane.downgrade();
        if !back_before_answer {
            stores
                .navigation
                .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
            vcx.run_until_parked();
            assert_eq!(asked().len(), sent, "{case}: handed to another account");
            back(vcx);
        } else {
            vcx.executor().advance_clock(RETRY_DELAY);
            vcx.run_until_parked();
        }
        let calls = asked();
        assert_eq!(calls.len(), sent + 1, "{case}: not handed over again");
        let last = calls.last().unwrap();
        assert_eq!(
            (last["path"].as_str(), last["pageId"].as_str()),
            (Some("/tmp/take.wav"), Some("p2"))
        );
        let saved = vcx.update(|_, cx| cx.l10n().audio_recording_saved());
        assert_eq!(said(&stores, vcx), [(saved, None)], "{case}");
        assert!(!left.upgrade().unwrap().read_with(vcx, |p, _| p.is_busy()));
    }
}

/// The note was deleted while its recording was on its way, or before that ended:
/// nothing is kept for an account that is back later, and the pane can go.
#[gpui_kit::test]
fn a_deleted_notes_recording_waits_for_nothing(cx: &mut gpui_kit::TestAppContext) {
    use crate::views::sheet::bench::switch_account;
    let (daemon, stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let mut refused = conduit_daemon::protocol::error("auth.sessionExpired", "another");
    refused.args.insert("reason".into(), "account".into());
    daemon.once::<methods::NotesAddRecording>(Err(refused));
    let answer = daemon.hold::<methods::NotesAddRecording>();
    let ended = pane.read_with(vcx, |p, cx| bench::take(p, "main", cx));
    pane.update(vcx, |p, cx| {
        p.keep_recording(bench::take(p, "main", cx), cx)
    });
    vcx.run_until_parked();
    pane.update(vcx, |p, cx| p.forget_edits(cx));
    switch_account(&stores, vcx);
    drop(answer);
    vcx.run_until_parked();
    pane.update(vcx, |p, cx| p.keep_recording(ended, cx));
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::NotesAddRecording>().len(), 1);
    assert!(!pane.read_with(vcx, |p, _| p.is_busy()));
    assert_eq!(said(&stores, vcx), []);
}

/// What `notes.addRecording` answers is no list to show: it is empty where the
/// account changed as the recording was stored, though it be back by now.
#[gpui_kit::test]
fn the_waiting_recordings_are_read_again_once_one_is_kept(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    use crate::views::sheet::bench::switch_account;
    for back_before_answer in [true, false] {
        let (daemon, stores, area, vcx) = bench::open(cx);
        let back = |vcx: &mut gpui_kit::VisualTestContext| {
            let avery = list(vec![
                account("a", "Avery", true, true),
                account("b", "Blake", false, true),
            ]);
            (stores.accounts).update(vcx, |a, cx| a.adopt(avery, cx));
            vcx.run_until_parked();
        };
        back(vcx);
        let pane = bench::pane(&area, vcx);
        let of_note = |recordings| conduit_protocol::NoteRecordings {
            note_id: "n1".into(),
            recordings,
        };
        daemon.returns::<methods::NotesAddRecording>(of_note(vec![]));
        let answer = daemon.hold::<methods::NotesAddRecording>();
        pane.update(vcx, |p, cx| {
            p.keep_recording(bench::take(p, "main", cx), cx)
        });
        vcx.run_until_parked();
        switch_account(&stores, vcx);
        daemon.returns::<methods::NotesRecordings>(of_note(vec![NoteRecordingDto {
            id: "r1".into(),
            name: "take.wav".into(),
            state: NoteRecordingState::Waiting,
            size: 1,
            created_at_ms: 1,
            page_id: None,
            needs_https: false,
        }]));
        if back_before_answer {
            back(vcx);
        }
        drop(answer);
        vcx.run_until_parked();
        if !back_before_answer {
            back(vcx);
        }
        let shown = pane.read_with(vcx, |p, _| p.recordings.len());
        assert_eq!(shown, 1, "back before the answer: {back_before_answer}");
    }
}

/// A note opened before the accounts were known: its recording is for the account
/// it was made under all the same.
#[gpui_kit::test]
fn a_recording_in_a_pane_opened_with_none_is_kept_too(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::accounts::tests::{account, list};
    use crate::views::sheet::bench::switch_account;
    let (daemon, stores, area, vcx) = bench::open(cx);
    let back = |vcx: &mut gpui_kit::VisualTestContext| {
        let avery = list(vec![
            account("a", "Avery", true, true),
            account("b", "Blake", false, true),
        ]);
        (stores.accounts).update(vcx, |a, cx| a.adopt(avery, cx));
        vcx.run_until_parked();
    };
    back(vcx);
    let pane = bench::pane(&area, vcx);
    pane.update(vcx, |p, _| p.opened_under = None);
    let ended = pane.read_with(vcx, |p, cx| bench::take(p, "main", cx));
    switch_account(&stores, vcx);
    pane.update(vcx, |p, cx| p.keep_recording(ended, cx));
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::NotesAddRecording>().len(), 0);
    assert_eq!(said(&stores, vcx), []);
    back(vcx);
    assert_eq!(daemon.calls::<methods::NotesAddRecording>().len(), 1);

    // Refused, as another account was in charge while it was sent; its own is back.
    let mut refused = conduit_daemon::protocol::error("auth.sessionExpired", "another");
    refused.args.insert("reason".into(), "account".into());
    daemon.once::<methods::NotesAddRecording>(Err(refused));
    let answer = daemon.hold::<methods::NotesAddRecording>();
    stores.toasts.update(vcx, |t, _| t.toasts.clear());
    pane.update(vcx, |p, cx| {
        p.keep_recording(bench::take(p, "main", cx), cx)
    });
    vcx.run_until_parked();
    switch_account(&stores, vcx);
    back(vcx);
    drop(answer);
    vcx.run_until_parked();
    assert_eq!(said(&stores, vcx), []);
    vcx.executor().advance_clock(RETRY_DELAY);
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::NotesAddRecording>().len(), 3);
}

/// Avery's account in charge, or Blake's, as the list says once it is read again.
fn in_charge(stores: &Stores, id: &str, vcx: &mut gpui_kit::VisualTestContext) {
    use crate::stores::accounts::tests::{account, list};
    let now = list(vec![
        account("a", "Avery", id == "a", true),
        account("b", "Blake", id == "b", true),
    ]);
    (stores.accounts).update(vcx, |a, cx| a.adopt(now, cx));
    vcx.run_until_parked();
}

/// Nobody is known to be in charge while the accounts are read again, as after
/// conduitd started anew: a recording waits for its own account, and goes once. One
/// made under none goes at once.
#[gpui_kit::test]
fn a_held_recording_waits_until_its_account_is_known(cx: &mut gpui_kit::TestAppContext) {
    for blake_first in [false, true] {
        let (daemon, stores, area, vcx) = bench::open(cx);
        in_charge(&stores, "a", vcx);
        let pane = bench::pane(&area, vcx);
        daemon.returns::<methods::NotesAddRecording>(conduit_protocol::NoteRecordings {
            note_id: "n1".into(),
            recordings: vec![],
        });
        let sent = || daemon.calls::<methods::NotesAddRecording>().len();
        let ended = pane.read_with(vcx, |p, cx| bench::take(p, "main", cx));
        in_charge(&stores, "b", vcx);
        pane.update(vcx, |p, cx| p.keep_recording(ended, cx));
        stores.accounts.update(vcx, |a, cx| a.reset(cx));
        pane.update(vcx, |p, cx| p.save_now(cx));
        vcx.run_until_parked();
        assert_eq!(sent(), 0, "sent with nobody known");
        if blake_first {
            in_charge(&stores, "b", vcx);
            pane.update(vcx, |p, cx| p.save_now(cx));
            vcx.run_until_parked();
            assert_eq!(sent(), 0, "sent to Blake");
        }
        in_charge(&stores, "a", vcx);
        pane.update(vcx, |p, cx| p.save_now(cx));
        vcx.run_until_parked();
        assert_eq!(sent(), 1, "Blake first: {blake_first}");

        stores.accounts.update(vcx, |a, cx| a.reset(cx));
        pane.update(vcx, |p, cx| {
            let nobodys = recordings::Recording {
                account: None,
                ..bench::take(p, "main", cx)
            };
            p.keep_recording(nobodys, cx)
        });
        vcx.run_until_parked();
        assert_eq!(sent(), 2, "one made under no account");
    }
}

/// A refusal that stands though the recording's own account is in charge all along is
/// told once; the recording stays, is tried again, and is kept in the end.
#[gpui_kit::test]
fn a_refusal_that_stands_is_told_once(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    in_charge(&stores, "a", vcx);
    let l10n = vcx.update(|_, cx| cx.l10n().clone());
    let pane = bench::pane(&area, vcx);
    daemon.on::<methods::NotesAddRecording>(|_| {
        let mut refused = conduit_daemon::protocol::error("auth.sessionExpired", "another");
        refused.args.insert("reason".into(), "account".into());
        Err(refused)
    });
    pane.update(vcx, |p, cx| {
        p.keep_recording(bench::take(p, "main", cx), cx)
    });
    assert_eq!(
        said(&stores, vcx),
        [],
        "the first can be from a switch and back"
    );
    let again = |vcx: &mut gpui_kit::VisualTestContext| {
        vcx.executor().advance_clock(RETRY_DELAY);
        vcx.run_until_parked();
    };
    again(vcx);
    let not_kept = (l10n.desktop_recording_save_failed(), None);
    assert_eq!(said(&stores, vcx), [not_kept]);
    stores.toasts.update(vcx, |t, _| t.toasts.clear());
    again(vcx);
    again(vcx);
    assert_eq!(said(&stores, vcx), [], "told again");
    assert_eq!(daemon.calls::<methods::NotesAddRecording>().len(), 4);
    assert!(pane.read_with(vcx, |p, _| p.is_busy()), "given up");

    daemon.returns::<methods::NotesAddRecording>(conduit_protocol::NoteRecordings {
        note_id: "n1".into(),
        recordings: vec![],
    });
    again(vcx);
    let saved = (l10n.audio_recording_saved(), None);
    assert_eq!(said(&stores, vcx), [saved]);
    assert!(!pane.read_with(vcx, |p, _| p.is_busy()));
}

/// The notice that a recording isn't saved goes as that one is, also while the accounts
/// are read again; what was said since about something else stays.
#[gpui_kit::test]
fn only_its_own_recording_takes_a_refusal_away(cx: &mut gpui_kit::TestAppContext) {
    for (accounts_unread, said_since) in [(false, false), (true, false), (false, true)] {
        let case = format!("accounts unread {accounts_unread}, something since {said_since}");
        let (daemon, stores, area, vcx) = bench::open(cx);
        in_charge(&stores, "a", vcx);
        let l10n = vcx.update(|_, cx| cx.l10n().clone());
        let pane = bench::pane(&area, vcx);
        daemon.on::<methods::NotesAddRecording>(|_| {
            let mut refused = conduit_daemon::protocol::error("auth.sessionExpired", "another");
            refused.args.insert("reason".into(), "account".into());
            Err(refused)
        });
        let again = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.executor().advance_clock(RETRY_DELAY);
            vcx.run_until_parked();
        };
        pane.update(vcx, |p, cx| {
            p.keep_recording(bench::take(p, "main", cx), cx)
        });
        vcx.run_until_parked();
        again(vcx);
        let not_kept = (l10n.desktop_recording_save_failed(), None);
        assert_eq!(said(&stores, vcx), [not_kept], "{case}");
        let since = (l10n.recording_failed(), None);
        if said_since {
            pane.update(vcx, |p, cx| p.say_microphone(since.0.clone(), None, cx));
            assert_eq!(said(&stores, vcx), std::slice::from_ref(&since), "{case}");
        }
        daemon.returns::<methods::NotesAddRecording>(conduit_protocol::NoteRecordings {
            note_id: "n1".into(),
            recordings: vec![],
        });
        let storing = daemon.hold::<methods::NotesAddRecording>();
        again(vcx);
        if accounts_unread {
            stores.accounts.update(vcx, |a, cx| a.reset(cx));
        }
        let before = said(&stores, vcx).len();
        drop(storing);
        vcx.run_until_parked();
        let saved = (l10n.audio_recording_saved(), None);
        let left = match (accounts_unread, said_since) {
            (true, _) => vec![],
            (_, true) => vec![since, saved],
            _ => vec![saved],
        };
        assert_eq!(said(&stores, vcx), left, "{case}, {before} before");
    }
}

/// A note is deleted while it records, and left; the recorder ends after that. The
/// pane goes then, and Quit doesn't wait for it.
#[gpui_kit::test]
fn a_deleted_note_goes_once_its_recorder_has_ended(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::navigation::AreaItem;
    use crate::views::notes::recorder::Phase;
    let (_daemon, stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    pane.update(vcx, |p, cx| {
        p.record_input = Some(crate::voice::InputOverride::Denied);
        p.record_audio(cx);
    });
    let recorder = pane.read_with(vcx, |p, _| p.recorder.clone().unwrap());
    // Told to stop, it still has its file to write.
    recorder.update(vcx, |r, _| r.phase = Phase::Saving);
    pane.update(vcx, |p, cx| p.forget_edits(cx));
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    let over = std::rc::Rc::new(std::cell::Cell::new(false));
    let quit = pane.update(vcx, |p, cx| p.finish_for_quit(cx));
    let ended = over.clone();
    vcx.update(|_, cx| {
        cx.spawn(async move |_| {
            quit.await;
            ended.set(true);
        })
        .detach()
    });
    assert!(pane.read_with(vcx, |p, _| p.is_busy()), "it still records");
    recorder.update(vcx, |_, cx| {
        cx.emit(RecorderEvent::Saved("/tmp/take.wav".into()))
    });
    vcx.run_until_parked();
    assert!(over.get(), "Quit waits on");
    let left = pane.downgrade();
    drop(pane);
    vcx.run_until_parked();
    assert!(left.upgrade().is_none(), "the pane stays");
}

/// A pane kept for its recording never takes another account's copy of a shared note:
/// its next save would put that one's words there, on that one's base.
#[gpui_kit::test]
fn a_kept_pane_takes_no_other_accounts_copy(cx: &mut gpui_kit::TestAppContext) {
    use std::sync::{Arc, Mutex};

    use crate::stores::navigation::AreaItem;
    let (daemon, stores, area, vcx) = bench::open(cx);
    in_charge(&stores, "a", vcx);
    let active = Arc::new(Mutex::new("a"));
    let copies = active.clone();
    daemon.on::<methods::NotesGet>(move |p| {
        let active = *copies.lock().unwrap();
        // conduitd's rule: one that names its account gets its own copy or none.
        if p["accountId"].as_str().is_some_and(|of| of != active) {
            let mut refused = conduit_daemon::protocol::error("auth.sessionExpired", "another");
            refused.args.insert("reason".into(), "account".into());
            return Err(refused);
        }
        let detail = bench::detail("n1", "main", &format!("The copy of {active}"));
        Ok(serde_json::to_value(conduit_protocol::NoteResult { note: Some(detail) }).unwrap())
    });
    daemon.on::<methods::NotesSave>(|_| {
        Ok(serde_json::to_value(bench::detail("n1", "main", "kept")).unwrap())
    });
    let open = |item: AreaItem, vcx: &mut gpui_kit::VisualTestContext| {
        stores.navigation.update(vcx, |n, cx| n.open_item(item, cx));
        vcx.run_until_parked();
    };
    open(AreaItem::AllNotes, vcx);
    open(AreaItem::Note("n1".into()), vcx);
    let pane = bench::pane(&area, vcx);
    let text = |vcx: &mut gpui_kit::VisualTestContext| {
        pane.read_with(vcx, |p, cx| p.editor.read(cx).doc.plain_text())
    };
    assert!(text(vcx).contains("The copy of a"), "{}", text(vcx));

    let _storing = daemon.hold::<methods::NotesAddRecording>();
    pane.update(vcx, |p, cx| {
        p.keep_recording(bench::take(p, "main", cx), cx)
    });
    open(AreaItem::AllNotes, vcx);
    *active.lock().unwrap() = "b";
    in_charge(&stores, "b", vcx);
    let reads = daemon.calls::<methods::NotesGet>().len();
    pane.update(vcx, |p, cx| p.changed_elsewhere(cx));
    vcx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::NotesGet>().len(),
        reads + 1,
        "asked"
    );

    *active.lock().unwrap() = "a";
    in_charge(&stores, "a", vcx);
    open(AreaItem::Note("n1".into()), vcx);
    assert_eq!(bench::pane(&area, vcx), pane, "the one that was kept");
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx));
        p.save_now(cx);
    });
    vcx.run_until_parked();
    let saves = daemon.calls::<methods::NotesSave>();
    let sent = saves.last().expect("a save");
    for what in ["ops", "baseOps"] {
        let text = sent[what].to_string();
        assert!(text.contains("The copy of a"), "{what}: {text}");
    }
}

/// A note opened while the accounts are read again, as after conduitd started anew, is the
/// one's that was in charge: it names it from its first read on, and is shown to no other.
#[gpui_kit::test]
fn a_note_opened_before_the_accounts_are_read_has_its_account(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::navigation::AreaItem;
    let (daemon, stores, area, vcx) = bench::open(cx);
    in_charge(&stores, "a", vcx);
    let open = |item: AreaItem, vcx: &mut gpui_kit::VisualTestContext| {
        stores.navigation.update(vcx, |n, cx| n.open_item(item, cx));
        vcx.run_until_parked();
    };
    open(AreaItem::AllNotes, vcx);
    stores.accounts.update(vcx, |a, cx| a.reset(cx));
    open(AreaItem::Note("n1".into()), vcx);
    let pane = bench::pane(&area, vcx);
    let read = daemon.calls::<methods::NotesGet>();
    assert_eq!(read.last().unwrap()["accountId"], "a");

    // Kept for its recording, as another account takes charge.
    let _storing = daemon.hold::<methods::NotesAddRecording>();
    in_charge(&stores, "a", vcx);
    pane.update(vcx, |p, cx| {
        p.keep_recording(bench::take(p, "main", cx), cx)
    });
    open(AreaItem::AllNotes, vcx);
    in_charge(&stores, "b", vcx);
    open(AreaItem::Note("n1".into()), vcx);
    assert_ne!(bench::pane(&area, vcx), pane, "shown to another account");
    open(AreaItem::AllNotes, vcx);
    in_charge(&stores, "a", vcx);
    open(AreaItem::Note("n1".into()), vcx);
    assert_eq!(bench::pane(&area, vcx), pane, "its own account's again");
}

/// What a pane asks about its note names the note's account, which another may have in
/// charge by the time it is asked, or have opened the same note under.
#[gpui_kit::test]
fn a_note_asks_under_its_own_account(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    in_charge(&stores, "a", vcx);
    vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
    daemon.on::<methods::NotesSave>(|_| {
        Ok(serde_json::to_value(bench::detail("n1", "main", "kept")).unwrap())
    });
    let pane = bench::pane(&area, vcx);
    pane.update_in(vcx, |p, window, cx| {
        p.keep_recording(bench::take(p, "main", cx), cx);
        p.refresh_recordings(cx);
        p.retry_recording("r1".into(), cx);
        p.remove_recording("r1".into(), window, cx);
        let link = FileLink {
            id: "f1".into(),
            name: "tide.wav".into(),
        };
        p.remove_file(link, cx);
    });
    vcx.run_until_parked();
    pane.update_in(vcx, |p, window, cx| {
        p.refused = Some(Refusal::ReadOnly);
        p.discard_changes(window, cx);
        crate::views::notes::run(
            &p.stores.clone(),
            "n1",
            crate::views::notes::NoteCommand::Delete,
            window,
            cx,
        );
    });
    vcx.run_until_parked();
    for (what, asked) in [
        ("add", daemon.calls::<methods::NotesAddRecording>()),
        ("list", daemon.calls::<methods::NotesRecordings>()),
        ("retry", daemon.calls::<methods::NotesRetryRecording>()),
        ("remove", daemon.calls::<methods::NotesRemoveRecording>()),
        ("detach", daemon.calls::<methods::NotesDetach>()),
        ("discard", daemon.calls::<methods::NotesDiscardDraft>()),
        ("delete", daemon.calls::<methods::NotesDelete>()),
    ] {
        let last = asked.last().unwrap_or_else(|| panic!("{what}: not asked"));
        assert_eq!(last["accountId"], "a", "{what}");
    }
}

/// A recording that could not be discarded, or tried again, says so: refused, or in the
/// list still that the daemon answers with.
#[gpui_kit::test]
fn a_recording_that_stays_says_so(cx: &mut gpui_kit::TestAppContext) {
    let (daemon, stores, area, vcx) = bench::open(cx);
    in_charge(&stores, "a", vcx);
    vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
    let pane = bench::pane(&area, vcx);
    let left = |ids: &[&str]| conduit_protocol::NoteRecordings {
        note_id: "n1".into(),
        recordings: (ids.iter())
            .map(|id| NoteRecordingDto {
                id: id.to_string(),
                name: "take.wav".into(),
                state: NoteRecordingState::Failed,
                size: 1,
                created_at_ms: 1,
                page_id: None,
                needs_https: false,
            })
            .collect(),
    };
    let refused = || {
        Err(conduit_daemon::protocol::error(
            "rpc.serverError",
            "refused",
        ))
    };
    let words = |vcx: &mut gpui_kit::VisualTestContext| {
        let told = said(&stores, vcx).into_iter().map(|(words, _)| words);
        told.collect::<Vec<_>>()
    };
    let stays = "Could not discard this recording. Try again.";
    for (answer, told) in [
        (Ok(left(&["r2"])), vec![]),
        (Ok(left(&["r1", "r2"])), vec![stays]),
        (refused(), vec![stays]),
    ] {
        stores.toasts.update(vcx, |t, _| t.toasts.clear());
        daemon.once::<methods::NotesRemoveRecording>(answer);
        pane.update_in(vcx, |p, window, cx| {
            p.remove_recording("r1".into(), window, cx)
        });
        vcx.run_until_parked();
        assert_eq!(words(vcx), told);
    }
    stores.toasts.update(vcx, |t, _| t.toasts.clear());
    daemon.once::<methods::NotesRetryRecording>(refused());
    pane.update(vcx, |p, cx| p.retry_recording("r1".into(), cx));
    vcx.run_until_parked();
    assert_eq!(words(vcx), ["That didn't work. Try again."]);
}

/// Quit waits for the accounts where a recording waits for them, and no longer: the
/// recording is handed over, or is another account's now.
#[gpui_kit::test]
fn quit_waits_until_a_recordings_account_is_known(cx: &mut gpui_kit::TestAppContext) {
    for (then, handed_over) in [("a", 1), ("b", 0)] {
        let (daemon, stores, area, vcx) = bench::open(cx);
        in_charge(&stores, "a", vcx);
        let pane = bench::pane(&area, vcx);
        daemon.returns::<methods::NotesAddRecording>(conduit_protocol::NoteRecordings {
            note_id: "n1".into(),
            recordings: vec![],
        });
        let storing = daemon.hold::<methods::NotesAddRecording>();
        stores.accounts.update(vcx, |a, cx| a.reset(cx));
        pane.update(vcx, |p, cx| {
            p.keep_recording(bench::take(p, "main", cx), cx)
        });
        let over = std::rc::Rc::new(std::cell::Cell::new(false));
        let quit = pane.update(vcx, |p, cx| p.finish_for_quit(cx));
        let ended = over.clone();
        vcx.update(|_, cx| {
            cx.spawn(async move |_| {
                quit.await;
                ended.set(true);
            })
            .detach()
        });
        vcx.run_until_parked();
        assert!(!over.get(), "{then}: quit with the accounts unread");
        in_charge(&stores, then, vcx);
        assert_eq!(over.get(), handed_over == 0, "{then}: before it is stored");
        drop(storing);
        vcx.run_until_parked();
        assert!(over.get(), "{then}: Quit waits on");
        let sent = daemon.calls::<methods::NotesAddRecording>().len();
        assert_eq!(sent, handed_over, "{then}");
    }
}

/// What the note says about its microphone: the message and its button.
fn said(stores: &Stores, vcx: &mut gpui_kit::VisualTestContext) -> Vec<(String, Option<String>)> {
    vcx.run_until_parked();
    stores.toasts.read_with(vcx, |t, _| {
        t.toasts
            .iter()
            .map(|t| (t.message.clone(), t.action_label.clone()))
            .collect()
    })
}

/// The Dictate shortcut held down in a note is pressed once.
#[gpui_kit::test]
fn a_held_shortcut_dictates_once(cx: &mut gpui_kit::TestAppContext) {
    use crate::hold::{keys::KeyEvent, tests::EVENT};
    let (daemon, _, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let _asked = daemon.hold::<methods::DictationStatus>();
    let focus = pane.read_with(vcx, |p, cx| p.editor.read(cx).focus.clone());
    vcx.update(|window, cx| window.focus(&focus, cx));
    vcx.run_until_parked();
    let active = |vcx: &mut gpui_kit::VisualTestContext| {
        pane.read_with(vcx, |p, cx| p.dictation.read(cx).is_active())
    };
    for repeat in [false, true, true, false] {
        EVENT.set(Some(KeyEvent::Down {
            key: 37,
            with: 0b11,
            at: 1.,
            repeat,
        }));
        let before = active(vcx);
        vcx.dispatch_action(crate::actions::Dictate);
        vcx.run_until_parked();
        assert_eq!(active(vcx) == before, repeat, "a repeat: {repeat}");
    }
    EVENT.set(None);
}

/// A note is left, or its page is, while its last words are being transcribed: they come
/// into the page they were said for, and are saved there.
#[gpui_kit::test]
fn the_last_words_come_after_the_note_was_left(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::navigation::AreaItem;
    for another_page in [false, true] {
        let (daemon, stores, area, vcx) = bench::open(cx);
        daemon.on::<methods::NotesSave>(|p| {
            let page = p["pageId"].as_str().unwrap_or("main").to_string();
            Ok(serde_json::to_value(bench::detail("n1", &page, "kept")).unwrap())
        });
        let pane = bench::pane(&area, vcx);
        let _asked = daemon.hold::<methods::DictationStatus>();
        pane.update_in(vcx, |p, window, cx| p.toggle_dictation(window, cx));
        let dictation = pane.read_with(vcx, |p, _| p.dictation.clone());
        dictation.update(vcx, |d, _| d.phase = DictationPhase::Transcribing);
        if another_page {
            pane.update_in(vcx, |p, window, cx| p.show_page("p2".into(), window, cx));
        } else {
            stores
                .navigation
                .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
        }
        drop(pane);
        vcx.run_until_parked();
        let goes_on = dictation.read_with(vcx, |d, _| d.is_active());
        assert!(goes_on, "another page: {another_page}: dropped");
        dictation.update(vcx, |d, cx| {
            d.phase = DictationPhase::Idle;
            cx.emit(DictationEvent::Text {
                text: "Cairn on the left".into(),
                done: true,
            });
            cx.emit(DictationEvent::Ended { restore: false });
        });
        vcx.run_until_parked();
        let saves = daemon.calls::<methods::NotesSave>();
        let its = saves
            .iter()
            .find(|s| s["ops"].to_string().contains("Cairn on the left"));
        let its = its.unwrap_or_else(|| panic!("another page: {another_page}: not saved"));
        assert_eq!(its["pageId"], "main");
    }
}

/// Dictation in a note that stops says why, one message at a time, with
/// what chat dictation offers; the next start takes the message away.
#[gpui_kit::test]
fn dictation_that_stops_says_why(cx: &mut gpui_kit::TestAppContext) {
    use conduit_protocol::DictationStatus;
    let (daemon, stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let l10n = vcx.update(|_, cx| cx.l10n().clone());
    let press = |vcx: &mut gpui_kit::VisualTestContext| {
        pane.update_in(vcx, |p, window, cx| p.toggle_dictation(window, cx))
    };
    let audio = Some(l10n.desktop_audio_settings_button());

    daemon.returns::<methods::DictationStatus>(DictationStatus {
        engine: "local".into(),
        ..Default::default()
    });
    press(vcx);
    let whisper = (l10n.desktop_whisper_needs_model(), audio);
    assert_eq!(said(&stores, vcx), std::slice::from_ref(&whisper));

    let held = daemon.hold::<methods::DictationStatus>();
    press(vcx);
    assert!(said(&stores, vcx).is_empty(), "the last message stayed");
    drop(held);
    assert_eq!(said(&stores, vcx), [whisper]);

    daemon.once::<methods::DictationStatus>(Err(conduit_daemon::protocol::error(
        "rpc.daemonUnavailable",
        "busy",
    )));
    press(vcx);
    let failed = (l10n.desktop_transcription_failed(), None);
    assert_eq!(said(&stores, vcx), [failed]);

    // A recording that could not be kept is one of these messages too.
    daemon.once::<methods::NotesAddRecording>(Err(conduit_daemon::protocol::error(
        "rpc.daemonUnavailable",
        "busy",
    )));
    let lose_recording = |vcx: &mut gpui_kit::VisualTestContext| {
        pane.update(vcx, |p, cx| {
            p.keep_recording(bench::take(p, "main", cx), cx)
        });
    };
    lose_recording(vcx);
    let not_kept = [(l10n.desktop_recording_save_failed(), None)];
    assert_eq!(said(&stores, vcx), not_kept);
    let held = daemon.hold::<methods::DictationStatus>();
    press(vcx);
    assert!(said(&stores, vcx).is_empty(), "the failed save stayed");
    // Only the note's own server is asked for, whatever model is selected.
    for asked in daemon.calls::<methods::DictationStatus>() {
        assert_eq!(asked["note"], true);
    }

    // So is that nothing was heard, which hides no failure of this run.
    vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
    let dictation = pane.read_with(vcx, |p, _| p.dictation.clone());
    dictation.update(vcx, |d, cx| d.say_nothing_heard(cx));
    let silence = (l10n.desktop_nothing_heard(), None);
    assert_eq!(said(&stores, vcx), [silence]);
    daemon.once::<methods::NotesAddRecording>(Err(conduit_daemon::protocol::error(
        "rpc.daemonUnavailable",
        "busy",
    )));
    lose_recording(vcx);
    assert_eq!(said(&stores, vcx), not_kept);
    dictation.update(vcx, |d, cx| d.say_nothing_heard(cx));
    assert_eq!(said(&stores, vcx), not_kept);
    drop(held);
}

/// The permissions' own notices, which the store takes from the OS or the
/// voice thread, open the page that turns each on.
#[gpui_kit::test]
fn dictation_without_a_permission_opens_its_settings(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::dictation::{Notice, open_settings_label};
    let (_daemon, stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let l10n = vcx.update(|_, cx| cx.l10n().clone());
    let dictation = pane.read_with(vcx, |p, _| p.dictation.clone());
    for (notice, words) in [
        (
            Notice::MicrophoneDenied,
            l10n.desktop_microphone_unavailable(),
        ),
        (Notice::SpeechDenied, l10n.desktop_speech_recognition_off()),
    ] {
        dictation.update(vcx, |d, cx| {
            d.notice = Some(notice.clone());
            cx.emit(DictationEvent::Ended { restore: false });
        });
        let label = match (notice.settings_url(), &notice) {
            (Some(_), _) => Some(open_settings_label(&l10n)),
            (None, Notice::SpeechDenied) => Some(l10n.desktop_audio_settings_button()),
            (None, _) => None,
        };
        assert_eq!(said(&stores, vcx), [(words, label)]);
        let Some(url) = notice.settings_url() else {
            continue;
        };
        let open = stores
            .toasts
            .read_with(vcx, |t, _| t.toasts[0].retry.clone().unwrap());
        vcx.update(|_, cx| (open.0)(cx));
        assert_eq!(vcx.opened_url().as_deref(), Some(url));
    }
}

/// A dictation that ends as it should says nothing, and a message goes with
/// the note it is about. One that fails after the note was left is said:
/// its words were lost, and no other note takes that away.
#[gpui_kit::test]
fn the_message_is_the_shown_notes(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::dictation::Notice;
    use crate::stores::navigation::AreaItem;
    let (_daemon, stores, area, vcx) = bench::open(cx);
    let pane = bench::pane(&area, vcx);
    let l10n = vcx.update(|_, cx| cx.l10n().clone());
    let dictation = pane.read_with(vcx, |p, _| p.dictation.clone());
    let end = |notice: Option<Notice>, vcx: &mut gpui_kit::VisualTestContext| {
        dictation.update(vcx, |d, cx| {
            d.notice = notice;
            cx.emit(DictationEvent::Ended { restore: false });
        })
    };
    end(None, vcx);
    assert!(said(&stores, vcx).is_empty());

    end(Some(Notice::MicrophoneDenied), vcx);
    assert_eq!(said(&stores, vcx).len(), 1);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    assert!(
        said(&stores, vcx).is_empty(),
        "the message outlived its note"
    );

    end(Some(Notice::TranscriptionFailed(None)), vcx);
    let lost = (l10n.desktop_transcription_failed(), None);
    assert_eq!(said(&stores, vcx), std::slice::from_ref(&lost));

    // Another note has its own message: neither takes the other's away.
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n2".into()), cx));
    vcx.run_until_parked();
    let other = bench::pane(&area, vcx);
    assert_ne!(other, pane);
    other.update(vcx, |p, cx| {
        p.record_input = Some(crate::voice::InputOverride::Denied);
        p.record_audio(cx);
    });
    let refused = (
        l10n.desktop_microphone_unavailable(),
        Notice::MicrophoneDenied
            .settings_url()
            .map(|_| crate::stores::dictation::open_settings_label(&l10n)),
    );
    assert_eq!(said(&stores, vcx), [lost.clone(), refused.clone()]);
    end(Some(Notice::TranscriptionFailed(None)), vcx);
    assert_eq!(said(&stores, vcx), [refused.clone(), lost.clone()]);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    assert_eq!(said(&stores, vcx), [lost]);

    // The first note opened again, in a new pane, starts afresh.
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n1".into()), cx));
    vcx.run_until_parked();
    let again = bench::pane(&area, vcx);
    assert_ne!(again, pane);
    again.update(vcx, |p, cx| {
        p.record_input = Some(crate::voice::InputOverride::Denied);
        p.record_audio(cx);
    });
    assert_eq!(said(&stores, vcx), [refused]);
}

/// The question before a file or a recording is taken off a note closes as another
/// account takes charge.
#[gpui_kit::test]
fn what_is_taken_off_a_note_is_asked_of_one_account(cx: &mut gpui_kit::TestAppContext) {
    use crate::stores::accounts::tests::other;
    use crate::views::sheet::bench::wrongly_asked;
    let mut wrong = vec![];
    for file in [true, false] {
        for next in [None, Some(other())] {
            let (daemon, stores, area, vcx) = bench::open(cx);
            daemon.on::<methods::NotesSave>(|_| {
                Ok(serde_json::to_value(bench::detail("n1", "main", "kept")).unwrap())
            });
            let pane = bench::pane(&area, vcx);
            let sent = || {
                daemon.calls::<methods::NotesDetach>().len()
                    + daemon.calls::<methods::NotesRemoveRecording>().len()
            };
            let found = wrongly_asked(&stores, next, sent, vcx, |vcx| {
                let link = FileLink {
                    id: "f1".into(),
                    name: "tide.wav".into(),
                };
                pane.update_in(vcx, |p, window, cx| match file {
                    true => p.confirm_remove(link, window, cx),
                    false => p.remove_recording("r1".into(), window, cx),
                })
            });
            wrong.extend(found.map(|w| format!("file {file}, {w}")));
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}
