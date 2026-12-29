//! Words written for a model somebody chose go to no other: after a restart, and
//! when that model is gone.

use std::collections::HashMap;

use super::*;

/// What the daemon has on the disk of New Chat's draft (`new`), or a folder's.
#[derive(Clone, Default)]
struct Disk(
    Arc<Mutex<HashMap<String, (String, String)>>>,
    Arc<Mutex<Daemon>>,
);

/// How the daemon stands to it.
#[derive(Default)]
struct Daemon {
    /// Every save is refused.
    refuses: bool,
    /// The models that the services they were picked from offer.
    offers: Vec<String>,
}

impl Disk {
    fn of(&self, place: &str) -> (String, String) {
        (self.0.lock().unwrap().get(place).cloned()).unwrap_or_default()
    }

    fn offer(&self, daemon: &FakeDaemon, ids: &[&str]) {
        self.1.lock().unwrap().offers = ids.iter().map(|id| id.to_string()).collect();
        offer(daemon, ids);
    }

    fn refuses(&self, on: bool) {
        self.1.lock().unwrap().refuses = on;
    }

    /// The app starts, and is offered the models `ids`, the first of them the
    /// account's.
    fn run(&self, ids: &[&str], cx: &mut TestAppContext) -> (FakeDaemon, Entity<ComposerStore>) {
        let daemon = FakeDaemon::new();
        let place = |p: &serde_json::Value| {
            let of = p["chatId"].as_str().or(p["folderId"].as_str());
            of.unwrap_or("new").to_string()
        };
        self.offer(&daemon, ids);
        let drafts = self.clone();
        daemon.on::<methods::DraftsGet>(move |p| {
            let (text, id) = drafts.of(&place(p));
            let offered = drafts.1.lock().unwrap().offers.contains(&id);
            let state = if offered { "offered" } else { "gone" };
            let model =
                (!text.is_empty() && !id.is_empty()).then(|| json!({"id": id, "state": state}));
            Ok(json!({"text": text, "model": model}))
        });
        let drafts = self.clone();
        daemon.on::<methods::DraftsSave>(move |p| {
            if drafts.1.lock().unwrap().refuses {
                return Err(RpcError::new(conduit_protocol::ErrorCode::Timeout));
            }
            let mut all = drafts.0.lock().unwrap();
            let (text, model) = all.entry(place(p)).or_default();
            for (part, name) in [(text, "text"), (&mut *model, "model")] {
                if let Some(now) = p[name].as_str() {
                    *part = now.to_string();
                }
            }
            // It goes with the last of the words.
            if p["text"] == "" {
                model.clear();
            }
            Ok(json!({"text": ""}))
        });
        daemon.returns::<methods::ModelsRefresh>(conduit_protocol::NoResult {});
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            cx.observe_self(ComposerStore::keep_new_chats_model)
                .detach();
            s.switch_new_chat(None, false, false, "", cx);
        });
        cx.run_until_parked();
        (daemon, store)
    }
}

fn offer(daemon: &FakeDaemon, ids: &[&str]) {
    let models: Vec<ModelSummary> = ids.iter().map(|id| model(id, id)).collect();
    let list = move |selected: Option<String>, revision| ModelList {
        models: models.clone(),
        selected_id: selected.or(models.first().map(|m| m.id.clone())),
        revision,
        ..Default::default()
    };
    daemon.returns::<methods::ModelsList>(list(None, 0));
    daemon.on::<methods::ModelsSelect>(move |p| {
        let id = p["id"].as_str().map(str::to_string);
        Ok(serde_json::to_value(list(id, 1)).unwrap())
    });
}

fn shown(store: &Entity<ComposerStore>, cx: &TestAppContext) -> Option<String> {
    store.read_with(cx, |s, _| s.selected_model().map(|m| m.id.clone()))
}

fn write(store: &Entity<ComposerStore>, text: &str, cx: &mut TestAppContext) {
    store.update(cx, |s, cx| s.save_typed(text, cx));
    cx.run_until_parked();
}

#[gpui_kit::test]
fn a_picked_model_is_there_again_with_the_words(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store) = disk.run(&["usual", "kite"], cx);
    write(&store, "When is it low?", cx);
    assert_eq!(disk.of("new").1, "", "nobody picked one");
    store.update(cx, |s, cx| s.select_model("kite", cx));
    cx.run_until_parked();
    assert_eq!(disk.of("new"), ("When is it low?".into(), "kite".into()));

    let (_daemon, store) = disk.run(&["usual", "kite"], cx);
    assert_eq!(shown(&store, cx).as_deref(), Some("kite"));
    // Back from another chat, too.
    store.update(cx, |s, cx| {
        s.switch_draft(Some(key(Some("a"))), "When is it low?", cx)
    });
    cx.run_until_parked();
    store.update(cx, |s, cx| s.switch_new_chat(None, false, false, "", cx));
    cx.run_until_parked();
    assert_eq!(shown(&store, cx).as_deref(), Some("kite"));
    // Sent: the next words are for the usual one.
    disk.0.lock().unwrap().remove("new");
    store.update(cx, |s, cx| s.new_chat_sent(cx));
    store.update(cx, |s, cx| s.switch_draft(Some(key(Some("b"))), "", cx));
    store.update(cx, |s, cx| s.switch_new_chat(None, false, false, "", cx));
    cx.run_until_parked();
    write(&store, "And high?", cx);
    assert_eq!(disk.of("new"), ("And high?".into(), "".into()));
}

#[gpui_kit::test]
fn a_picked_model_that_is_gone_leaves_none_chosen(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store) = disk.run(&["usual", "kite"], cx);
    store.update(cx, |s, cx| s.select_model("kite", cx));
    write(&store, "When is it low?", cx);

    let (daemon, store) = disk.run(&["usual"], cx);
    let refused = |cx: &mut TestAppContext| {
        assert_eq!(shown(&store, cx), None);
        store.read_with(cx, |s, _| {
            // Send names it: the daemon waits for its list, or says it is gone.
            assert!(s.can_name_model());
            assert_eq!(s.turn_options(vec![]).model.as_deref(), Some("kite"));
            let call = s.call_goes_to().unwrap();
            assert_eq!(call.model.as_deref(), Some("kite"), "nor a call");
        });
    };
    refused(cx);
    // A list read again brings the usual one, and changes nothing.
    store.update(cx, |s, cx| s.models_changed(cx));
    cx.run_until_parked();
    refused(cx);
    assert_eq!(disk.of("new"), ("When is it low?".into(), "kite".into()));

    // It is listed late.
    disk.offer(&daemon, &["usual", "kite"]);
    store.update(cx, |s, cx| s.models_changed(cx));
    cx.run_until_parked();
    assert_eq!(shown(&store, cx).as_deref(), Some("kite"));
    assert!(store.read_with(cx, |s, _| s.can_name_model()));

    // Another one is picked.
    let (_daemon, store) = disk.run(&["usual"], cx);
    store.update(cx, |s, cx| s.select_model("usual", cx));
    cx.run_until_parked();
    assert!(store.read_with(cx, |s, _| s.can_name_model()));
    assert_eq!(disk.of("new").1, "usual");
}

/// Two texts for different models met: the daemon names none.
#[gpui_kit::test]
fn words_for_two_models_are_for_none(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::DraftsGet>(Draft {
        text: "One\n\nTwo".into(),
        model: Some(conduit_protocol::DraftModelDto {
            id: String::new(),
            name: String::new(),
            state: "gone".into(),
        }),
        ..Draft::default()
    });
    offer(&daemon, &["usual"]);
    daemon.returns::<methods::ModelsRefresh>(conduit_protocol::NoResult {});
    daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
    let store = store(&daemon, Arc::default(), cx);
    store.update(cx, |s, cx| s.switch_new_chat(None, false, false, "", cx));
    cx.run_until_parked();
    assert_eq!(shown(&store, cx), None);
    assert!(store.read_with(cx, |s, _| !s.can_name_model()));
}

/// The draft put aside keeps its model while a shared text is in front of it.
#[gpui_kit::test]
fn a_shared_text_leaves_the_drafts_model(cx: &mut TestAppContext) {
    for own in ["When is it low?", ""] {
        let disk = Disk::default();
        let (_daemon, store) = disk.run(&["usual", "kite", "owl"], cx);
        if !own.is_empty() {
            store.update(cx, |s, cx| s.select_model("kite", cx));
            write(&store, own, cx);
        }
        store.update(cx, |s, cx| {
            s.begin_outside(own, vec![], cx);
            s.outside_landed("Shared");
            s.suggest_model("owl", cx);
        });
        write(&store, "Shared, and changed", cx);
        let expected = if own.is_empty() { "owl" } else { "kite" };
        assert_eq!(disk.of("new").1, expected, "{own:?}");
    }
}

fn pick(store: &Entity<ComposerStore>, id: &str, cx: &mut TestAppContext) {
    store.update(cx, |s, cx| s.select_model(id, cx));
    cx.run_until_parked();
}

fn quit(store: &Entity<ComposerStore>, text: &str, cx: &mut TestAppContext) {
    let saves = store.update(cx, |s, cx| s.save_on_quit(text, cx));
    let saves = cx.background_spawn(futures::future::join_all(saves));
    cx.run_until_parked();
    drop(saves);
}

/// A choice whose save failed is saved once the daemon is back, also from another
/// chat, and as the app quits.
#[gpui_kit::test]
fn a_choice_that_was_not_stored_is_stored_later(cx: &mut TestAppContext) {
    for how in [
        "back",
        "back, in another chat",
        "quit",
        "quit, in another chat",
    ] {
        let disk = Disk::default();
        let (_daemon, store) = disk.run(&["usual", "kite"], cx);
        write(&store, "When is it low?", cx);
        disk.refuses(true);
        pick(&store, "kite", cx);
        if how.ends_with("another chat") {
            store.update(cx, |s, cx| {
                s.switch_draft(Some(key(Some("a"))), "When is it low?", cx)
            });
            cx.run_until_parked();
        }
        assert_eq!(disk.of("new").1, "", "{how}");
        disk.refuses(false);
        if how.starts_with("back") {
            store.update(cx, |s, cx| s.save_owed(cx));
            cx.run_until_parked();
        } else {
            let shown = if how == "quit" { "When is it low?" } else { "" };
            quit(&store, shown, cx);
        }
        assert_eq!(
            disk.of("new"),
            ("When is it low?".into(), "kite".into()),
            "{how}"
        );
    }
}

/// That nobody's choice counts any more is stored as the app quits, too.
#[gpui_kit::test]
fn a_choice_taken_back_is_not_there_after_a_quit(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store) = disk.run(&["usual", "kite"], cx);
    write(&store, "When is it low?", cx);
    pick(&store, "kite", cx);
    assert_eq!(disk.of("new").1, "kite");
    disk.refuses(true);
    store.update(cx, |s, cx| {
        s.new_chat_model.own = None;
        cx.notify();
    });
    cx.run_until_parked();
    disk.refuses(false);
    quit(&store, "When is it low?", cx);
    assert_eq!(disk.of("new"), ("When is it low?".into(), "".into()));
}

/// Words never stand there without their model, though its own save is lost.
#[gpui_kit::test]
fn words_take_their_model_along(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store) = disk.run(&["usual", "kite"], cx);
    pick(&store, "kite", cx);
    // Another window's word.
    disk.0.lock().unwrap().remove("new");
    write(&store, "When is it low?", cx);
    assert_eq!(disk.of("new"), ("When is it low?".into(), "kite".into()));
}

/// Brought back, a choice is the draft's alone: the switch to a temporary chat
/// gives it to no other new chat.
#[gpui_kit::test]
fn a_model_brought_back_is_no_new_pick(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store) = disk.run(&["usual", "kite"], cx);
    write(&store, "When is it low?", cx);
    store.update(cx, |s, cx| s.suggest_model("kite", cx));
    cx.run_until_parked();

    let (daemon, store) = disk.run(&["usual", "kite"], cx);
    for on in [true, false] {
        store.update(cx, |s, cx| {
            s.ask_temporary(on);
            s.set_temporary(on, cx);
        });
        cx.run_until_parked();
        assert_eq!(shown(&store, cx).as_deref(), Some("kite"), "{on}");
    }
    assert_eq!(daemon.calls::<methods::ModelsSelect>().len(), 0);
}

/// Another service, or another Hermes connection, has a model of the same id: the
/// words go to none by themselves.
#[gpui_kit::test]
fn a_model_of_the_same_id_is_not_the_one(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store) = disk.run(&["usual", "kite"], cx);
    pick(&store, "kite", cx);
    write(&store, "When is it low?", cx);

    let (daemon, store) = disk.run(&["usual"], cx);
    offer(&daemon, &["usual", "kite"]);
    store.update(cx, |s, cx| s.models_changed(cx));
    cx.run_until_parked();
    assert_eq!(shown(&store, cx), None);
    store.read_with(cx, |s, _| {
        assert!(!s.can_name_model());
        assert!(s.must_choose_model());
        assert_eq!(s.turn_options(vec![]).model, None);
    });
    // More words don't make it the other's: an id alone would.
    write(&store, "When is it low there?", cx);
    let said = daemon.calls::<methods::DraftsSave>();
    assert!(said.iter().all(|save| save["model"].is_null()), "{said:?}");
    // Its own service offers it again.
    disk.offer(&daemon, &["usual", "kite"]);
    store.update(cx, |s, cx| s.models_changed(cx));
    cx.run_until_parked();
    assert_eq!(shown(&store, cx).as_deref(), Some("kite"));
    assert!(store.read_with(cx, |s, _| s.can_name_model()));
}

/// A shared text for a model, over an empty draft, and another chat right after.
#[gpui_kit::test]
fn a_shared_text_left_at_once_keeps_its_model(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store) = disk.run(&["usual", "owl"], cx);
    store.update(cx, |s, cx| {
        s.begin_outside("", vec![], cx);
        s.outside_landed("Shared");
        s.suggest_model("owl", cx);
    });
    cx.run_until_parked();
    store.update(cx, |s, cx| {
        s.draft_changed("Shared, and changed", cx);
        s.switch_draft(Some(key(Some("a"))), "Shared, and changed", cx);
    });
    cx.run_until_parked();
    assert_eq!(disk.of("new"), ("Shared, and changed".into(), "owl".into()));
}

/// The Hermes connection is changed under words for a model of the last one.
#[gpui_kit::test]
fn a_picked_model_goes_with_its_connection(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store) = disk.run(&["usual", "kite"], cx);
    pick(&store, "kite", cx);
    write(&store, "When is it low?", cx);
    assert!(store.read_with(cx, |s, _| !s.must_choose_model()));
    // The other one lists the same id.
    disk.1.lock().unwrap().offers.clear();
    store.update(cx, |s, cx| s.models_changed(cx));
    cx.run_until_parked();
    assert!(store.read_with(cx, |s, _| s.must_choose_model()));
    // Chosen anew, it is that one's.
    disk.1.lock().unwrap().offers.push("kite".into());
    let before = daemon.calls::<methods::DraftsSave>().len();
    pick(&store, "kite", cx);
    assert!(store.read_with(cx, |s, _| s.can_name_model()));
    let said = daemon.calls::<methods::DraftsSave>().split_off(before);
    assert!(said.iter().any(|save| save["model"] == "kite"), "{said:?}");
}

/// The daemon forgets a draft's model with its words; the new chat shown is on it
/// still, and so are the next.
#[gpui_kit::test]
fn the_next_words_are_for_the_model_shown(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store) = disk.run(&["usual", "kite"], cx);
    pick(&store, "kite", cx);
    write(&store, "When is it low?", cx);
    let (_daemon, store) = disk.run(&["usual", "kite"], cx);
    write(&store, "", cx);
    assert_eq!(disk.of("new"), Default::default());
    write(&store, "And high?", cx);
    assert_eq!(shown(&store, cx).as_deref(), Some("kite"));
    assert_eq!(disk.of("new"), ("And high?".into(), "kite".into()));
}
