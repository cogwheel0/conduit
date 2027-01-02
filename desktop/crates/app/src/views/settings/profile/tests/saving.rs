//! What is saved shows from the press on, and is there again where it is refused.

use conduit_daemon::RpcError;
use conduit_protocol::{ErrorCode, UserVariablesDto};

use super::*;
use crate::views::sheet::bench::{bench, comes_back, switch_account};

const NAME: usize = 0;

fn is(name: &str, bio: &str) -> Result<ProfileDto, RpcError> {
    let profile = serde_json::json!({"id": "a", "name": name, "bio": bio,
                                     "statusEditable": true});
    Ok(serde_json::from_value(profile).unwrap())
}

fn refusal() -> RpcError {
    RpcError::new(ErrorCode::ServerError)
}

fn page(stores: &Stores, vcx: &mut VisualTestContext) -> Entity<ProfilePane> {
    let s = stores.clone();
    let view = vcx.update(|window, cx| cx.new(|cx| ProfilePane::new(s, window, cx)));
    vcx.run_until_parked();
    view
}

fn save(
    view: &Entity<ProfilePane>,
    field: fn(&ProfilePane) -> &Entity<InputState>,
    text: &str,
    vcx: &mut VisualTestContext,
) {
    view.update_in(vcx, |p, window, cx| {
        let input = field(p).clone();
        input.update(cx, |i, cx| i.set_value(text.to_string(), window, cx));
        p.save(window, cx);
    });
    vcx.run_until_parked();
}

fn names(daemon: &FakeDaemon) -> Vec<(serde_json::Value, serde_json::Value)> {
    (daemon.calls::<methods::ProfileUpdate>().into_iter())
        .map(|edit| (edit["name"].clone(), edit["bio"].clone()))
        .collect()
}

fn on_card(stores: &Stores, vcx: &mut VisualTestContext) -> String {
    stores.accounts.read_with(vcx, |a, _| {
        crate::stores::accounts::display_name(a.active().unwrap())
    })
}

fn typed(view: &Entity<ProfilePane>, vcx: &mut VisualTestContext) -> [String; 4] {
    view.read_with(vcx, |p, cx| details(&p.typed(cx)))
}

/// Save, the photo and the status don't wait for each other. A second Save sends only what
/// is new, and what is refused of one leaves the other.
#[gpui_kit::test]
fn nothing_on_the_page_waits_for_a_save(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.once::<methods::ProfileGet>(is("Avery", "Old"));
    let view = page(&stores, vcx);
    daemon.once::<methods::ProfileUpdate>(Err(refusal()));
    daemon.once::<methods::ProfileUpdate>(is("Avery", "New"));
    daemon.once::<methods::ProfileSetImage>(is("Avery", "Old"));
    let answers = daemon.hold::<methods::ProfileUpdate>();
    let others = (
        daemon.hold::<methods::ProfileSetImage>(),
        daemon.hold::<methods::ProfileSetStatus>(),
    );
    save(&view, |p| &p.name, "Avery Q", vcx);
    assert_eq!(on_card(&stores, vcx), "Avery Q", "at the press");
    save(&view, |p| &p.bio, "New", vcx);
    let none = serde_json::Value::Null;
    assert_eq!(
        names(&daemon),
        [("Avery Q".into(), none.clone()), (none, "New".into())]
    );
    view.update_in(vcx, |p, window, cx| {
        p.set_photo(Photo::Initials, cx);
        p.set_status(true, window, cx);
    });
    assert_eq!(daemon.calls::<methods::ProfileSetImage>().len(), 1);
    assert_eq!(daemon.calls::<methods::ProfileSetStatus>().len(), 1);

    answers.release_one();
    vcx.run_until_parked();
    assert_eq!(on_card(&stores, vcx), "Avery", "the one before again");
    assert_eq!(typed(&view, vcx)[..2], ["Avery Q", "New"]);
    answers.release();
    vcx.run_until_parked();
    assert_eq!(typed(&view, vcx)[..2], ["Avery Q", "New"]);
    view.read_with(vcx, |p, _| {
        assert_eq!(p.details_note, Some(ProfileNote::Failed), "said, and stays");
    });
    // The photo's answer is from before the bio: it brings the photo alone.
    drop(others);
    vcx.run_until_parked();
    view.read_with(vcx, |p, _| {
        let profile = p.profile.as_ref().unwrap();
        assert_eq!(profile.bio.as_deref(), Some("New"));
    });

    daemon.once::<methods::ProfileUpdate>(is("Avery Q", "New"));
    view.update_in(vcx, |p, window, cx| p.save(window, cx));
    vcx.run_until_parked();
    assert_eq!(
        names(&daemon)[2],
        ("Avery Q".into(), serde_json::Value::Null)
    );
    assert_eq!(on_card(&stores, vcx), "Avery Q");
}

/// Refused with Settings closed: said once, and the words are in the field as the page is
/// opened next. Nothing of it is another account's.
#[gpui_kit::test]
fn refused_words_wait_for_the_page(cx: &mut TestAppContext) {
    for switched in [false, true] {
        let (daemon, stores, vcx) = bench(cx);
        vcx.update(|_, cx| crate::stores::profile::wire(&stores, cx));
        daemon.on::<methods::ProfileGet>(|_| Ok(serde_json::json!({"id": "a", "name": "Avery"})));
        daemon.once::<methods::ProfileUpdate>(Err(refusal()));
        let answer = daemon.hold::<methods::ProfileUpdate>();
        let view = page(&stores, vcx);
        save(&view, |p| &p.name, "Avery Q", vcx);
        drop(view);
        vcx.run_until_parked();

        // Opened while it is on its way: it is there, and not sent once more.
        let again = page(&stores, vcx);
        assert_eq!(typed(&again, vcx)[NAME], "Avery Q");
        again.update_in(vcx, |p, window, cx| p.save(window, cx));
        assert_eq!(names(&daemon).len(), 1);
        drop(again);
        vcx.run_until_parked();

        if switched {
            switch_account(&stores, vcx);
        }
        answer.release();
        vcx.run_until_parked();
        let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
        assert_eq!(told, usize::from(!switched), "switched {switched}");
        let words = if switched { "Avery" } else { "Avery Q" };
        let again = page(&stores, vcx);
        assert_eq!(typed(&again, vcx)[NAME], words, "switched {switched}");
        let card = if switched { "Blake" } else { "Avery" };
        assert_eq!(on_card(&stores, vcx), card);
        if switched {
            continue;
        }
        daemon.once::<methods::ProfileUpdate>(is("Avery Q", ""));
        again.update_in(vcx, |p, window, cx| p.save(window, cx));
        vcx.run_until_parked();
        assert_eq!(names(&daemon).len(), 2, "Save sends them");
    }
}

/// conduitd ended with a Save on its way: that isn't taken for saved. The words are there
/// once it is back, also on a page opened since, and Save sends them again.
#[gpui_kit::test]
fn a_save_the_daemon_ended_with_is_sent_again(cx: &mut TestAppContext) {
    for reopened in [false, true] {
        let (daemon, stores, vcx) = bench(cx);
        daemon.on::<methods::ProfileGet>(|_| Ok(serde_json::json!({"id": "a", "name": "Avery"})));
        let now = stores
            .accounts
            .read_with(vcx, |a, _| a.list.clone().unwrap());
        daemon.returns::<methods::AccountsList>(now);
        daemon.once::<methods::ProfileUpdate>(Err(RpcError::new(
            conduit_protocol::ErrorCode::Other("transport.closed".into()),
        )));
        let answer = daemon.hold::<methods::ProfileUpdate>();
        let mut view = page(&stores, vcx);
        save(&view, |p| &p.name, "Avery Q", vcx);
        answer.release();
        vcx.run_until_parked();
        view.read_with(vcx, |p, _| {
            assert_eq!(p.details_note, Some(ProfileNote::Failed));
        });
        comes_back(&stores, vcx);
        if reopened {
            drop(view);
            vcx.run_until_parked();
            view = page(&stores, vcx);
        }
        assert_eq!(typed(&view, vcx)[NAME], "Avery Q", "reopened {reopened}");
        view.update_in(vcx, |p, window, cx| p.save(window, cx));
        vcx.run_until_parked();
        assert_eq!(names(&daemon).len(), 2, "reopened {reopened}");
    }
}

/// A photo's answer that comes before the page has read the profile fills the page too.
#[gpui_kit::test]
fn the_first_profile_fills_the_page_whatever_brings_it(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.on::<methods::ProfileGet>(|_| Ok(serde_json::json!({"id": "a", "name": "Avery"})));
    daemon.once::<methods::ProfileSetImage>(is("Avery", "Old"));
    let photo = daemon.hold::<methods::ProfileSetImage>();
    let view = page(&stores, vcx);
    view.update(vcx, |p, cx| p.set_photo(Photo::Initials, cx));
    drop(view);
    vcx.run_until_parked();
    let read = daemon.hold::<methods::ProfileGet>();
    let again = page(&stores, vcx);
    photo.release();
    vcx.run_until_parked();
    assert_eq!(typed(&again, vcx)[..2], ["Avery", "Old"]);
    read.release();
    vcx.run_until_parked();
    assert_eq!(typed(&again, vcx)[..2], ["Avery", "Old"]);
}

/// A chosen picture is on the page before the server has it, and the one before again
/// where it is refused. Of two the last one stays.
#[gpui_kit::test]
fn a_chosen_photo_shows_at_the_press(cx: &mut TestAppContext) {
    const PNG: &str = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
    let (daemon, stores, vcx) = bench(cx);
    daemon.once::<methods::ProfileGet>(is("Avery", ""));
    let scratch = crate::temp_dir_for_test();
    let file = scratch.path().join("garden.png");
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(PNG)
        .unwrap();
    std::fs::write(&file, bytes).unwrap();
    let view = page(&stores, vcx);
    let shown = |vcx: &mut VisualTestContext| {
        stores.profile.read_with(vcx, |s, cx| match s.photo(cx) {
            Some(Picture::File(Some(_))) => "the picture",
            Some(Picture::File(None)) => "not read",
            Some(Picture::Initials) => "initials",
            None => "the server's",
        })
    };
    daemon.once::<methods::ProfileRemoveImage>(is("Avery", ""));
    daemon.once::<methods::ProfileSetImage>(Err(refusal()));
    let removed = daemon.hold::<methods::ProfileRemoveImage>();
    let set = daemon.hold::<methods::ProfileSetImage>();
    view.update(vcx, |p, cx| p.set_photo(Photo::Remove, cx));
    assert_eq!(shown(vcx), "initials");
    let path = file.to_string_lossy().to_string();
    view.update(vcx, |p, cx| p.set_photo(Photo::File(path), cx));
    vcx.run_until_parked();
    assert_eq!(shown(vcx), "the picture");
    removed.release();
    vcx.run_until_parked();
    assert_eq!(shown(vcx), "the picture");
    set.release();
    vcx.run_until_parked();
    assert_eq!(shown(vcx), "the server's");
    view.read_with(vcx, |p, _| {
        assert_eq!(p.details_note, Some(ProfileNote::PhotoFailed))
    });
}

/// A Save pressed while another waits for its user variables comes after it.
#[gpui_kit::test]
fn two_saves_go_in_order_behind_the_variables(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.once::<methods::ProfileGet>(is("Avery", ""));
    daemon.returns::<methods::ProfileVariables>(UserVariablesDto::default());
    let view = page(&stores, vcx);
    daemon.once::<methods::ProfileUpdate>(is("Avery Q", ""));
    daemon.once::<methods::ProfileUpdate>(is("Avery R", ""));
    let rows = daemon.hold::<methods::ProfileVariablesUpdate>();
    view.update_in(vcx, |p, window, cx| {
        p.add_variable(window, cx);
        let row = p.variables.rows[0].name.clone();
        row.update(cx, |i, cx| i.set_value("team", window, cx));
    });
    save(&view, |p| &p.name, "Avery Q", vcx);
    save(&view, |p| &p.name, "Avery R", vcx);
    assert!(names(&daemon).is_empty(), "the variables go first");
    assert_eq!(on_card(&stores, vcx), "Avery R");
    rows.release();
    vcx.run_until_parked();
    let none = serde_json::Value::Null;
    assert_eq!(
        names(&daemon),
        [("Avery Q".into(), none.clone()), ("Avery R".into(), none)]
    );
    assert_eq!(typed(&view, vcx)[NAME], "Avery R");
}

/// User variables that were refused, with Settings closed or open, and the details beside
/// them, are on the page opened next.
#[gpui_kit::test]
fn refused_variables_wait_for_the_page(cx: &mut TestAppContext) {
    let mut at_fault = RpcError::new(ErrorCode::InvalidParams);
    at_fault.args.insert("reason".into(), "tooLarge".into());
    for (closed, error) in [
        (true, at_fault.clone()),
        (false, at_fault),
        (false, refusal()),
    ] {
        refused_variables(closed, error, cx);
    }
}

fn refused_variables(closed: bool, error: RpcError, cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    vcx.update(|_, cx| crate::stores::profile::wire(&stores, cx));
    daemon.on::<methods::ProfileGet>(|_| Ok(serde_json::json!({"id": "a", "name": "Avery"})));
    daemon.returns::<methods::ProfileVariables>(UserVariablesDto::default());
    let stops = error.code == ErrorCode::InvalidParams;
    daemon.once::<methods::ProfileVariablesUpdate>(Err(error));
    daemon.once::<methods::ProfileUpdate>(Err(refusal()));
    let rows = daemon.hold::<methods::ProfileVariablesUpdate>();
    let view = page(&stores, vcx);
    view.update_in(vcx, |p, window, cx| {
        p.add_variable(window, cx);
        let row = p.variables.rows[0].name.clone();
        row.update(cx, |i, cx| i.set_value("team", window, cx));
    });
    save(&view, |p| &p.name, "Avery Q", vcx);
    let view = (!closed).then_some(view);
    vcx.run_until_parked();
    rows.release();
    vcx.run_until_parked();
    assert_eq!(names(&daemon).is_empty(), stops);
    let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
    assert_eq!(told, usize::from(closed));
    drop(view);
    vcx.run_until_parked();
    let again = page(&stores, vcx);
    assert_eq!(typed(&again, vcx)[NAME], "Avery Q");
    again.read_with(vcx, |p, cx| {
        assert_eq!(p.typed_variables(cx), [("team".to_string(), String::new())]);
        assert!(p.variables.save_failed, "the page says so");
        assert_eq!(p.details_note, Some(ProfileNote::Failed));
    });

    // The next one is opened before it is known that the same person is back.
    drop(again);
    let signed_in = stores
        .accounts
        .read_with(vcx, |a, _| a.list.clone().unwrap());
    stores.accounts.update(vcx, |a, cx| {
        a.on_daemon(None);
        a.reset(cx);
    });
    let again = page(&stores, vcx);
    assert_eq!(typed(&again, vcx)[NAME], "Avery");
    again.read_with(vcx, |p, cx| assert!(p.typed_variables(cx).is_empty()));
    (stores.accounts).update(vcx, |a, cx| a.adopt(signed_in, cx));
    vcx.run_until_parked();
    assert_eq!(typed(&again, vcx)[NAME], "Avery Q");
    again.read_with(vcx, |p, cx| {
        assert_eq!(p.typed_variables(cx), [("team".to_string(), String::new())]);
        assert!(p.variables.save_failed);
    });

    // Taken out again and saved so, they are wanted no more.
    again.update_in(vcx, |p, window, cx| {
        p.remove_variable(0, cx);
        p.save(window, cx);
    });
    drop(again);
    vcx.run_until_parked();
    let again = page(&stores, vcx);
    again.read_with(vcx, |p, cx| {
        assert!(p.typed_variables(cx).is_empty() && !p.variables.save_failed);
    });
}

/// Variables refused with another page in view leave the details as they are typed: a name
/// typed back after its save was refused, or after that got no answer, which Save sends.
#[gpui_kit::test]
fn refused_variables_leave_the_details(cx: &mut TestAppContext) {
    for lost in [false, true] {
        let (daemon, stores, vcx) = bench(cx);
        daemon.on::<methods::ProfileGet>(|_| Ok(serde_json::json!({"id": "a", "name": "Avery"})));
        daemon.returns::<methods::ProfileVariables>(UserVariablesDto::default());
        daemon.once::<methods::ProfileUpdate>(Err(match lost {
            true => RpcError::new(ErrorCode::Other("transport.closed".into())),
            false => refusal(),
        }));
        daemon.once::<methods::ProfileVariablesUpdate>(Err(refusal()));
        let name = daemon.hold::<methods::ProfileUpdate>();
        let rows = daemon.hold::<methods::ProfileVariablesUpdate>();
        let view = page(&stores, vcx);
        save(&view, |p| &p.name, "Avery Q", vcx);
        view.update_in(vcx, |p, window, cx| {
            p.add_variable(window, cx);
            let row = p.variables.rows[0].name.clone();
            row.update(cx, |i, cx| i.set_value("team", window, cx));
            p.save(window, cx);
            let name = p.name.clone();
            name.update(cx, |i, cx| i.set_value("Avery", window, cx));
        });
        vcx.run_until_parked();
        assert_eq!(names(&daemon).len(), 1);
        name.release();
        vcx.run_until_parked();
        assert_eq!(typed(&view, vcx)[NAME], "Avery", "lost {lost}");
        stores.profile.update(vcx, |p, _| p.away = true);
        rows.release();
        vcx.run_until_parked();
        view.read_with(vcx, |p, _| assert!(p.variables.save_failed));
        assert_eq!(typed(&view, vcx)[NAME], "Avery", "lost {lost}");
        view.update_in(vcx, |p, window, cx| p.save(window, cx));
        vcx.run_until_parked();
        assert_eq!(names(&daemon).len(), 1 + usize::from(lost), "lost {lost}");
    }
}

/// The answer to a closed page's save says nothing of user variables saved since.
#[gpui_kit::test]
fn newer_variables_outlast_an_older_answer(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    daemon.on::<methods::ProfileGet>(|_| Ok(serde_json::json!({"id": "a", "name": "Avery"})));
    daemon.returns::<methods::ProfileVariables>(UserVariablesDto::default());
    daemon.once::<methods::ProfileVariablesUpdate>(Ok(conduit_protocol::OkResult { ok: true }));
    daemon.once::<methods::ProfileVariablesUpdate>(Err(refusal()));
    let answers = daemon.hold::<methods::ProfileVariablesUpdate>();
    for name in ["team", "city"] {
        let view = page(&stores, vcx);
        view.update_in(vcx, |p, window, cx| {
            if p.variables.rows.is_empty() {
                p.add_variable(window, cx);
            }
            let row = p.variables.rows[0].name.clone();
            row.update(cx, |i, cx| i.set_value(name, window, cx));
            p.save(window, cx);
        });
        drop(view);
        vcx.run_until_parked();
    }
    answers.release_one();
    vcx.run_until_parked();
    answers.release();
    vcx.run_until_parked();
    let view = page(&stores, vcx);
    view.read_with(vcx, |p, cx| {
        assert_eq!(p.typed_variables(cx), [("city".to_string(), String::new())]);
    });
}

/// Nothing of the last person's stays in an open Settings window once somebody else may
/// have signed in to the same account.
#[gpui_kit::test]
fn an_open_page_starts_over_for_another_person(cx: &mut TestAppContext) {
    use crate::stores::settings::SettingsStore;
    use crate::views::settings::{SettingsView, Tab};

    let (_daemon, stores, vcx) = bench(cx);
    let prefs = crate::temp_dir_kept_for_test().join("prefs.json");
    let settings = vcx.new(|_| SettingsStore::load(prefs, false, vec!["en".into()]));
    let s = stores.clone();
    let view = vcx.update(|window, cx| {
        cx.new(|cx| SettingsView::new(settings, s, Tab::Language, window, cx))
    });
    let shown = |word: &str, vcx: &mut VisualTestContext| {
        stores.accounts.update(vcx, |a, cx| {
            let mut list = a.list.clone().unwrap();
            list.in_charge = word.into();
            a.adopt(list, cx)
        });
        vcx.run_until_parked();
        view.read_with(vcx, |v, _| v.profile.is_some())
    };
    view.update_in(vcx, |v, window, cx| {
        v.profile_pane(window, cx);
    });
    let word = stores
        .accounts
        .read_with(vcx, |a, _| a.list.clone().unwrap().in_charge);
    assert!(shown(&word, vcx));
    assert!(!shown("another", vcx));
}
