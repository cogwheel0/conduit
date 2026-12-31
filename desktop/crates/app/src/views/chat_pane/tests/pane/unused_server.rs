//! New Chat's box beside a server that nobody has signed in to yet: its draft is this
//! computer's, and nobody's.

use std::sync::{Arc, Mutex};

use super::*;

/// New Chat's draft on this computer, and of whoever signs in to the server.
#[derive(Default)]
struct Drafts {
    here: String,
    theirs: String,
    signed_in: bool,
}

fn answers(daemon: &FakeDaemon, drafts: Drafts) -> Arc<Mutex<Drafts>> {
    let drafts = Arc::new(Mutex::new(drafts));
    let there = drafts.clone();
    daemon.on::<methods::DraftsGet>(move |_| {
        let there = there.lock().unwrap();
        let (text, kept_in) = match there.signed_in {
            true => (&there.theirs, "theirs"),
            false => (&there.here, "here"),
        };
        Ok(serde_json::json!({"text": text, "stored": true, "keptIn": kept_in}))
    });
    let there = drafts.clone();
    daemon.on::<methods::DraftsSave>(move |p| {
        let mut there = there.lock().unwrap();
        if let Some(text) = p["text"].as_str() {
            match there.signed_in {
                true => there.theirs = text.into(),
                false => there.here = text.into(),
            }
        }
        Ok(serde_json::json!({"text": p["text"], "stored": true}))
    });
    drafts
}

/// The list of accounts says that the server has a session, or none.
fn told(has_session: bool, stores: &Stores, vcx: &mut VisualTestContext) {
    stores.accounts.update(vcx, |a, cx| {
        let lab = account("lab", "Lab", true, has_session);
        a.adopt(list(vec![lab]), cx)
    });
    vcx.run_until_parked();
}

fn types(words: &str, pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
    vcx.simulate_input(words);
}

#[gpui_kit::test]
fn what_is_typed_there_is_stored_and_is_there_at_the_next_start(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let drafts = answers(&daemon, Drafts::default());
    told(false, &stores, vcx);
    types("High tide", &pane, vcx);
    wait_past_saves(vcx);
    assert_eq!(drafts.lock().unwrap().here, "High tide");
    // The list is told again now and then.
    told(false, &stores, vcx);
    // Right before the end.
    vcx.simulate_input("?");
    let saves = pane.update(vcx, |p, cx| {
        let typed = p.composer.read(cx).text(cx);
        p.composer_store
            .update(cx, |c, cx| c.save_on_quit(&typed, cx))
    });
    assert!(!saves.is_empty());
    vcx.run_until_parked();
    assert_eq!(drafts.lock().unwrap().here, "High tide?");

    let (daemon, stores, pane, vcx) = bench(&mut vcx.cx);
    let here = "High tide?".to_string();
    answers(
        &daemon,
        Drafts {
            here,
            ..Drafts::default()
        },
    );
    told(false, &stores, vcx);
    wait_past_saves(vcx);
    assert_eq!(text_of(&pane, vcx), "High tide?");
}

/// The words stay this computer's: they are not the drafts of the one who signs in.
#[gpui_kit::test]
fn whoever_signs_in_there_has_a_box_of_their_own(cx: &mut TestAppContext) {
    for theirs in ["", "Low tide"] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let drafts = answers(
            &daemon,
            Drafts {
                theirs: theirs.into(),
                ..Drafts::default()
            },
        );
        told(false, &stores, vcx);
        types("High tide?", &pane, vcx);
        wait_past_saves(vcx);

        drafts.lock().unwrap().signed_in = true;
        told(true, &stores, vcx);
        wait_past_saves(vcx);
        assert_eq!(text_of(&pane, vcx), theirs);
        types("!", &pane, vcx);
        wait_past_saves(vcx);
        let there = drafts.lock().unwrap();
        assert_eq!(
            (there.here.as_str(), there.theirs.as_str()),
            ("High tide?", format!("{theirs}!").as_str())
        );
    }
}

/// The first one to sign in there takes nobody's place: what is on screen stays. The next
/// one does.
#[gpui_kit::test]
fn the_first_one_to_sign_in_there_is_no_other_person(cx: &mut TestAppContext) {
    use crate::stores::composer::DraftsRead;
    let (daemon, stores, pane, vcx) = bench(cx);
    vcx.update(|_, cx| crate::stores::chat_list::follow_person(&stores, cx));
    let drafts = answers(&daemon, Drafts::default());
    let says = |word: &'static str, signed_in: bool, vcx: &mut VisualTestContext| {
        let mut lab = account("lab", "Avery", true, signed_in);
        if !signed_in {
            lab.user = None;
        }
        let mut all = list(vec![lab]);
        all.in_charge = word.into();
        daemon.returns::<methods::AccountsList>(all.clone());
        stores.accounts.update(vcx, |a, cx| a.adopt(all, cx));
        vcx.executor()
            .advance_clock(std::time::Duration::from_secs(15));
        wait_past_saves(vcx);
        vcx.update(|_, cx| DraftsRead::person_of(Some("lab"), cx))
    };
    says("nobody", false, vcx);
    types("High tide?", &pane, vcx);
    wait_past_saves(vcx);
    drafts.lock().unwrap().signed_in = true;
    assert_eq!(says("first", true, vcx), 0);
    assert_eq!(text_of(&pane, vcx), "");
    // Another one has other drafts.
    daemon.on::<methods::DraftsGet>(|_| {
        Ok(serde_json::json!({"text": "", "stored": true, "keptIn": "of the next"}))
    });
    assert_eq!(says("second", true, vcx), 1);
}
