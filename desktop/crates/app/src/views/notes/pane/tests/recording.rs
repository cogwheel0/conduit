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
        Ok(serde_json::to_value(NoteResult { note: Some(detail) }).unwrap())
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
