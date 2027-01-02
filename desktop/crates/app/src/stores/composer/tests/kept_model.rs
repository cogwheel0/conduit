//! Words written for a model somebody chose go to no other: after a restart, and
//! when that model is gone.

use std::collections::HashMap;

use super::*;

/// Another person's chat: nothing of it is stored.
const SHARED: &str = "chat-of-wren";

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
    /// The account has no session: which drafts it has can't be told.
    is_out: bool,
    /// The models that the services they were picked from offer.
    offers: Vec<String>,
    /// The ids it looked up for a draft: each is that of the model listed then.
    looked_up: Vec<String>,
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
            if place(p) == SHARED {
                return Ok(json!({"text": "", "stored": false}));
            }
            let (text, id) = drafts.of(&place(p));
            let offered = drafts.1.lock().unwrap().offers.contains(&id);
            let state = if offered { "offered" } else { "gone" };
            let model =
                (!text.is_empty() && !id.is_empty()).then(|| json!({"id": id, "state": state}));
            let kept_in = (!drafts.1.lock().unwrap().is_out).then_some("1");
            Ok(json!({"text": text, "model": model, "keptIn": kept_in}))
        });
        let drafts = self.clone();
        daemon.on::<methods::DraftsSave>(move |p| {
            if drafts.1.lock().unwrap().refuses {
                return Err(RpcError::new(conduit_protocol::ErrorCode::Timeout));
            }
            if place(p) == SHARED {
                return Ok(json!({"text": p["text"], "stored": false}));
            }
            let mut all = drafts.0.lock().unwrap();
            let (text, model) = all.entry(place(p)).or_default();
            // One the draft has under that id stays, unless it is picked: alone.
            let picked = p["text"].is_null() && p["items"].is_null();
            if let Some(id) = p["model"].as_str().filter(|id| picked || id != model) {
                *model = id.to_string();
                drafts.1.lock().unwrap().looked_up.push(id.to_string());
            }
            if let Some(now) = p["text"].as_str() {
                *text = now.to_string();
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
        s.choose_own(super::super::kept_model::WordsFor::Nobody);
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
    // More words don't make it the other's.
    let before = disk.1.lock().unwrap().looked_up.clone();
    write(&store, "When is it low there?", cx);
    let looked_up = disk.1.lock().unwrap().looked_up.clone();
    assert_eq!(looked_up, before, "the one stored is still the first one's");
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
        s.draft_changed("Shared, and changed", vec![], cx);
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

fn go_to(store: &Entity<ComposerStore>, chat: &str, words: &str, cx: &mut TestAppContext) {
    store.update(cx, |s, cx| s.switch_draft(Some(key(Some(chat))), words, cx));
    cx.run_until_parked();
}

fn new_chat(
    store: &Entity<ComposerStore>,
    folder: Option<&str>,
    words: &str,
    cx: &mut TestAppContext,
) {
    let folder = folder.map(str::to_string);
    store.update(cx, |s, cx| {
        s.switch_new_chat(folder, false, false, words, cx)
    });
    cx.run_until_parked();
}

/// Back in New Chat before its words are saved: they are still for their model, on the
/// page and as they are saved.
#[gpui_kit::test]
fn words_not_saved_yet_keep_their_model(cx: &mut TestAppContext) {
    for fails in [true, false] {
        let disk = Disk::default();
        let (daemon, store) = disk.run(&["usual", "kite"], cx);
        pick(&store, "kite", cx);
        write(&store, "When is it low?", cx);
        disk.refuses(fails);
        let out = (!fails).then(|| daemon.hold::<methods::DraftsSave>());
        go_to(&store, "a", "When is it low there?", cx);
        new_chat(&store, None, "", cx);
        assert_eq!(shown(&store, cx).as_deref(), Some("kite"), "{fails}");
        disk.refuses(false);
        drop(out);
        store.update(cx, |s, cx| s.save_owed(cx));
        cx.run_until_parked();
        let stored = ("When is it low there?".into(), "kite".into());
        assert_eq!(disk.of("new"), stored, "{fails}");
        assert_eq!(shown(&store, cx).as_deref(), Some("kite"), "{fails}");
    }
}

/// The daemon calls every coding agent gone: only the window's list has them.
#[gpui_kit::test]
fn a_coding_agents_words_stay_its(cx: &mut TestAppContext) {
    let agent = "agent:owl";
    let disk = Disk::default();
    let start = |cx: &mut TestAppContext| {
        let (daemon, store) = disk.run(&["usual"], cx);
        let list = move |selected: &str| ModelList {
            models: vec![model("usual", "usual")],
            agents: vec![model(agent, agent)],
            selected_id: Some(selected.into()),
            ..Default::default()
        };
        daemon.returns::<methods::ModelsList>(list("usual"));
        daemon.on::<methods::ModelsSelect>(move |p| {
            Ok(serde_json::to_value(list(p["id"].as_str().unwrap())).unwrap())
        });
        store.update(cx, |s, cx| s.models_changed(cx));
        cx.run_until_parked();
        store
    };
    let store = start(cx);
    pick(&store, agent, cx);
    write(&store, "Tidy the tables", cx);
    let store = start(cx);
    assert_eq!(shown(&store, cx).as_deref(), Some(agent));
    assert!(store.read_with(cx, |s, _| !s.must_choose_model()));
    write(&store, "", cx);
    write(&store, "Sort the tables", cx);
    assert_eq!(disk.of("new"), ("Sort the tables".into(), agent.into()));
    let store = start(cx);
    assert_eq!(shown(&store, cx).as_deref(), Some(agent));
}

/// Words for two models stay for neither as one types on: the save leaves that as it
/// is, and doesn't say that nobody chose one.
#[gpui_kit::test]
fn typing_on_decides_for_none_of_two(cx: &mut TestAppContext) {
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
    daemon.returns::<methods::DraftsSave>(Draft::default());
    offer(&daemon, &["usual"]);
    daemon.returns::<methods::ModelsRefresh>(conduit_protocol::NoResult {});
    daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
    let store = store(&daemon, Arc::default(), cx);
    store.update(cx, |s, cx| {
        cx.observe_self(ComposerStore::keep_new_chats_model)
            .detach();
        s.switch_new_chat(None, false, false, "", cx);
    });
    cx.run_until_parked();
    write(&store, "One\n\nTwo\n\nThree", cx);
    let said = daemon.calls::<methods::DraftsSave>();
    assert_eq!(said.len(), 1, "{said:?}");
    assert!(said[0]["model"].is_null(), "{said:?}");
    assert!(store.read_with(cx, |s, _| s.must_choose_model()));
}

/// Over an empty box a pick that is gone gives way, and the first words are for the
/// model shown. Offered again before that, it is back.
#[gpui_kit::test]
fn a_pick_without_words_gives_way(cx: &mut TestAppContext) {
    for back in [true, false] {
        let disk = Disk::default();
        let (daemon, store) = disk.run(&["usual", "kite"], cx);
        pick(&store, "kite", cx);
        let list = |ids: &[&str], cx: &mut TestAppContext| {
            disk.offer(&daemon, ids);
            daemon.returns::<methods::ModelsList>(ModelList {
                models: ids.iter().map(|id| model(id, id)).collect(),
                // The pick is the account's, too, while it is offered.
                selected_id: ids.last().map(|id| id.to_string()),
                // Read after the pick.
                revision: 2,
                ..Default::default()
            });
            store.update(cx, |s, cx| s.models_changed(cx));
            cx.run_until_parked();
            shown(&store, cx)
        };
        assert_eq!(list(&["usual"], cx).as_deref(), Some("usual"));
        assert!(store.read_with(cx, |s, _| !s.must_choose_model()));
        let is_for = if back { "kite" } else { "usual" };
        if back {
            assert_eq!(list(&["usual", "kite"], cx).as_deref(), Some("kite"));
        }
        write(&store, "When is it low?", cx);
        assert_eq!(disk.of("new"), ("When is it low?".into(), is_for.into()));
        let shows = if back { "kite" } else { "usual" };
        let now = list(&["usual", "kite"], cx);
        assert_eq!(now.as_deref(), Some(shows), "the words have decided");
    }
}

/// New Chat and a folder's page are two boxes, each for its own model.
#[gpui_kit::test]
fn each_box_has_its_own_model(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store) = disk.run(&["usual", "kite", "owl"], cx);
    pick(&store, "kite", cx);
    write(&store, "When is it low?", cx);
    new_chat(&store, Some("boats"), "When is it low?", cx);
    let turn = |cx: &mut TestAppContext| {
        store.read_with(cx, |s, _| {
            let turn = s.turn_options(vec![]);
            (turn.model.unwrap_or_default(), turn.picked)
        })
    };
    assert_ne!(turn(cx).0, "owl");
    assert_eq!(turn(cx).1.as_deref(), Some(""));
    pick(&store, "owl", cx);
    write(&store, "Paint the hull", cx);
    for _ in 0..2 {
        assert_eq!(turn(cx).0, "owl");
        new_chat(&store, None, "Paint the hull", cx);
        assert_eq!(turn(cx).0, "kite");
        new_chat(&store, Some("boats"), "When is it low?", cx);
    }
    assert_eq!(disk.of("new"), ("When is it low?".into(), "kite".into()));
    assert_eq!(disk.of("boats"), ("Paint the hull".into(), "owl".into()));
}

/// A reply that comes back to another person's chat, once, and New Chat's words
/// for a picked model: each is where it was, however often one goes between them.
#[gpui_kit::test]
fn a_reply_that_comes_back_leaves_new_chats_model(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store) = disk.run(&["usual", "kite"], cx);
    store.update(cx, |s, cx| s.select_model("kite", cx));
    write(&store, "When is it low?", cx);
    daemon.once::<methods::DraftsGet>(Ok(Draft {
        text: "And storks?".into(),
        stored: false,
        returned: None,
        items: Some(vec![conduit_protocol::DraftItemDto {
            file: Some(conduit_protocol::DraftFileDto {
                name: "Tides.pdf".into(),
                size: 3,
                kept: None,
                file_id: Some("tides".into()),
                destination: Some("openWebUi".into()),
                account: None,
                failed: false,
                error: None,
            }),
            context: None,
        }]),
        model: None,
        mentions: None,
        kept_in: None,
        ..Default::default()
    }));
    for _ in 0..2 {
        store.update(cx, |s, cx| {
            s.switch_draft(Some(key(Some(SHARED))), "When is it low?", cx)
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.draft_saved, "And storks?");
            let files: Vec<_> = s.attachments.iter().map(|f| f.name.as_str()).collect();
            assert_eq!(files, ["Tides.pdf"]);
        });
        store.update(cx, |s, cx| {
            s.switch_new_chat(None, false, false, "And storks?", cx)
        });
        cx.run_until_parked();
        assert_eq!(shown(&store, cx).as_deref(), Some("kite"));
        store.read_with(cx, |s, _| {
            assert_eq!(s.draft_saved, "When is it low?");
            assert!(s.attachments.is_empty());
        });
        assert_eq!(disk.of("new"), ("When is it low?".into(), "kite".into()));
        assert_eq!(disk.of(SHARED), Default::default());
    }
}

/// A message on its way keeps its model until it is taken itself, whatever becomes of
/// one that went out from the same box before.
#[gpui_kit::test]
fn a_message_on_its_way_keeps_its_model(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store) = disk.run(&["usual", "kite"], cx);
    pick(&store, "kite", cx);
    let sends = ["When is it low?", "And high?"].map(|words| {
        write(&store, words, cx);
        store.update(cx, |s, cx| s.clear_draft(cx))
    });
    daemon.returns::<methods::ModelsList>(ModelList {
        models: vec![model("usual", "usual")],
        selected_id: Some("usual".into()),
        // Read after the pick.
        revision: 2,
        ..Default::default()
    });
    store.update(cx, |s, cx| s.models_changed(cx));
    cx.run_until_parked();
    for (send, shows) in sends.iter().zip([None, Some("usual")]) {
        assert_eq!(shown(&store, cx), None);
        store.update(cx, |s, cx| s.draft_settled(send, true, cx));
        cx.run_until_parked();
        assert_eq!(shown(&store, cx).as_deref(), shows);
    }
}

/// Words that the daemon didn't take any more as their account was left come back with
/// it, for the model they were written for, and so does a pick made at the last moment.
/// No other account sees either.
#[gpui_kit::test]
fn words_left_with_an_account_keep_their_model(cx: &mut TestAppContext) {
    let nothing = ("", "");
    for (stored, picked, words, since, back) in [
        // Nothing of them was stored.
        (nothing, "kite", "One", nothing, ("One", "kite")),
        (
            ("One", "kite"),
            "",
            "One two",
            ("One", "kite"),
            ("One two", "kite"),
        ),
        // The words were, the pick wasn't.
        (("One", ""), "kite", "One", ("One", ""), ("One", "kite")),
        // A message that waited for the same model was put behind them.
        (
            ("One", "kite"),
            "",
            "One two",
            ("One\n\nWaited", "kite"),
            ("One two\n\nWaited", "kite"),
        ),
        // They were stored all the same.
        (nothing, "kite", "One", ("One", "kite"), ("One", "kite")),
        // Written elsewhere since, for another model: somebody has to say which.
        (nothing, "kite", "One", ("Beans", ""), ("One\n\nBeans", "?")),
        // For nobody's, as before.
        (nothing, "", "One", nothing, ("One", "")),
    ] {
        let disk = Disk::default();
        let set = |(text, model): (&str, &str)| {
            let draft = (text.to_string(), model.to_string());
            disk.0.lock().unwrap().insert("new".into(), draft);
        };
        set(stored);
        let (_daemon, store) = disk.run(&["usual", "kite"], cx);
        let goes_to = |account: &str, cx: &mut TestAppContext| {
            store.update(cx, |s, cx| {
                s.reset(cx);
                s.accounts.in_charge = Some(account.into());
                s.switch_new_chat(None, false, false, "", cx);
                s.take_up_left_behind(cx);
            });
            cx.run_until_parked();
        };
        store.update(cx, |s, _| s.accounts.in_charge = Some("a".into()));
        disk.refuses(true);
        if !picked.is_empty() {
            store.update(cx, |s, cx| s.suggest_model(picked, cx));
        }
        write(&store, words, cx);
        disk.refuses(false);

        set(nothing);
        goes_to("b", cx);
        assert_eq!(shown(&store, cx).as_deref(), Some("usual"), "{back:?}");
        assert_eq!(disk.of("new"), Default::default(), "{back:?}");

        set(since);
        goes_to("a", cx);
        let said = store.read_with(cx, |s, _| s.draft_saved.to_string());
        assert_eq!(said, back.0);
        let undecided = back.1 == "?";
        let must = store.read_with(cx, |s, _| s.must_choose_model());
        assert_eq!(must, undecided, "{back:?}");
        if !undecided {
            let is_for = Some(back.1).filter(|id| !id.is_empty());
            assert_eq!(shown(&store, cx).as_deref(), is_for.or(Some("usual")));
            assert_eq!(disk.of("new"), (back.0.into(), back.1.into()));
        }
    }
}

/// A model picked while its account has no session is stored once it has one again, and
/// nothing before.
#[gpui_kit::test]
fn a_model_picked_without_a_session_is_stored_later(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (_daemon, store) = disk.run(&["usual", "kite"], cx);
    store.update(cx, |s, _| s.accounts.in_charge = Some("a".into()));
    write(&store, "One", cx);
    assert_eq!(disk.of("new"), ("One".into(), String::new()));

    disk.1.lock().unwrap().is_out = true;
    store.update(cx, |s, cx| s.session_ended("a", cx));
    pick(&store, "kite", cx);
    assert_eq!(shown(&store, cx).as_deref(), Some("kite"));
    assert_eq!(disk.of("new"), ("One".into(), String::new()));

    disk.1.lock().unwrap().is_out = false;
    store.update(cx, |s, cx| s.sessions_are(&[], "", cx));
    cx.run_until_parked();
    assert_eq!(shown(&store, cx).as_deref(), Some("kite"));
    assert_eq!(disk.of("new"), ("One".into(), "kite".into()));
}

/// A new daemon puts words that waited in the last one's queue into New Chat's draft,
/// with the model they are for: the box that is open is for that one, also while it isn't
/// offered. Words that nobody chose a model for end a pick over an empty box.
#[gpui_kit::test]
fn words_that_waited_bring_their_model(cx: &mut TestAppContext) {
    for (picked, is_for, offered, shows) in [
        ("", "kite", true, Some("kite")),
        ("", "kite", false, None),
        ("kite", "", true, Some("usual")),
    ] {
        let disk = Disk::default();
        let ids: &[&str] = if offered {
            &["usual", "kite"]
        } else {
            &["usual"]
        };
        let (_daemon, store) = disk.run(ids, cx);
        if !picked.is_empty() {
            pick(&store, picked, cx);
        }
        let waited = ("When is it low?".to_string(), is_for.to_string());
        (disk.0.lock().unwrap()).insert("new".into(), waited.clone());
        store.update(cx, |s, cx| s.reconnected(cx));
        cx.run_until_parked();
        let said = format!("{picked:?} {is_for:?} {offered}");
        assert_eq!(shown(&store, cx).as_deref(), shows, "{said}");
        // As the box has them, and as more is written.
        write(&store, &waited.0, cx);
        assert_eq!(disk.of("new"), waited, "{said}");
        write(&store, "When is it low? And high?", cx);
        assert_eq!(disk.of("new").1, is_for, "{said}");
        assert_eq!(shown(&store, cx).as_deref(), shows, "{said}");
    }
}

/// A folder's two models are nobody's choice: words written under them are stored for
/// none, and are for both again. A model chosen for the words answers alone, also
/// where that is read after the folder named its two.
#[gpui_kit::test]
fn words_under_a_folders_two_models_are_for_both(cx: &mut TestAppContext) {
    const HULL: &str = "Paint the hull";
    let disk = Disk::default();
    let start = |cx: &mut TestAppContext| {
        let (daemon, store) = disk.run(&["usual", "kite", "owl"], cx);
        daemon.on::<methods::FoldersDraftModel>(|p| {
            Ok(json!({"folderId": p["folderId"], "modelIds": ["kite", "owl"], "compare": true}))
        });
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions {
            compared_answer: true,
            ..Default::default()
        }));
        (daemon, store)
    };
    let goes_to = |store: &Entity<ComposerStore>, cx: &mut TestAppContext| {
        store.read_with(cx, |s, _| {
            let turn = s.turn_options(vec![]);
            (turn.model.unwrap_or_default(), turn.compare_models)
        })
    };
    let both = || ("kite".to_string(), vec!["kite".into(), "owl".into()]);
    let alone = |id: &str| (id.to_string(), Vec::<String>::new());

    let (daemon, store) = start(cx);
    new_chat(&store, Some("boats"), "", cx);
    assert_eq!(goes_to(&store, cx), both());
    write(&store, HULL, cx);
    go_to(&store, "a", HULL, cx);
    new_chat(&store, Some("boats"), "", cx);
    assert_eq!(goes_to(&store, cx), both(), "back from another chat");
    let saves = daemon.calls::<methods::DraftsSave>();
    assert!(!saves.is_empty());
    let named = |save: &serde_json::Value| save["model"].as_str().is_some_and(|m| !m.is_empty());
    assert!(!saves.iter().any(named), "{saves:?}");

    let (daemon, store) = start(cx);
    new_chat(&store, Some("boats"), "", cx);
    store.read_with(cx, |s, _| assert_eq!(s.draft_saved, HULL));
    assert_eq!(goes_to(&store, cx), both(), "after a restart");

    // A pick that is refused leaves both.
    daemon.once::<methods::ModelsSelect>(Err(RpcError::new(conduit_protocol::ErrorCode::Timeout)));
    pick(&store, "usual", cx);
    assert_eq!(goes_to(&store, cx), both(), "refused");
    assert_eq!(disk.of("boats"), (HULL.into(), "".into()));
    pick(&store, "owl", cx);
    assert_eq!(goes_to(&store, cx), alone("owl"), "picked");
    assert_eq!(disk.of("boats"), (HULL.into(), "owl".into()));

    let (daemon, store) = start(cx);
    let read = daemon.hold::<methods::DraftsGet>();
    new_chat(&store, Some("boats"), "", cx);
    assert_eq!(goes_to(&store, cx), both(), "not read yet");
    read.release();
    cx.run_until_parked();
    assert_eq!(goes_to(&store, cx), alone("owl"), "read late");

    // Chosen for nobody again, from another window.
    go_to(&store, "a", HULL, cx);
    let words = (HULL.to_string(), String::new());
    disk.0.lock().unwrap().insert("boats".into(), words);
    new_chat(&store, Some("boats"), "", cx);
    assert_eq!(goes_to(&store, cx), both(), "nobody's again");
}

/// A model picked under a shared text is stored at once, also where New Chat's draft
/// was still read as the text came.
#[gpui_kit::test]
fn a_pick_under_a_shared_text_is_stored_at_once(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store) = disk.run(&["usual", "owl"], cx);
    go_to(&store, "a", "", cx);
    store.update(cx, |s, _| s.kept_models.forget());
    let read = daemon.hold::<methods::DraftsGet>();
    new_chat(&store, None, "", cx);
    store.update(cx, |s, cx| {
        s.begin_outside("", vec![], cx);
        s.outside_landed("Shared");
        s.draft_changed("Shared, and changed", vec![], cx);
    });
    cx.run_until_parked();
    read.release();
    for _ in 0..3 {
        cx.run_until_parked();
        cx.executor().advance_clock(Duration::from_millis(400));
    }
    cx.run_until_parked();
    let text = "Shared, and changed".to_string();
    assert_eq!(disk.of("new"), (text.clone(), String::new()));
    pick(&store, "owl", cx);
    assert_eq!(disk.of("new"), (text, "owl".into()));
}

/// The first words after Temporary Chat is switched off, while the list shown is still
/// the one without coding agents, are for the agent all the same.
#[gpui_kit::test]
fn the_last_chats_list_ends_no_choice(cx: &mut TestAppContext) {
    let agent = "agent:owl";
    let disk = Disk::default();
    let (daemon, store) = disk.run(&["usual"], cx);
    let list = move |selected: &str| ModelList {
        models: vec![model("usual", "usual")],
        agents: vec![model(agent, agent)],
        selected_id: Some(selected.into()),
        ..Default::default()
    };
    daemon.returns::<methods::ModelsList>(list("usual"));
    daemon.on::<methods::ModelsSelect>(move |p| {
        Ok(serde_json::to_value(list(p["id"].as_str().unwrap())).unwrap())
    });
    store.update(cx, |s, cx| s.models_changed(cx));
    cx.run_until_parked();
    pick(&store, agent, cx);
    store.update(cx, |s, cx| s.set_temporary(true, cx));
    cx.run_until_parked();
    assert_eq!(shown(&store, cx).as_deref(), Some("usual"));

    let listed = daemon.hold::<methods::ModelsList>();
    store.update(cx, |s, cx| s.set_temporary(false, cx));
    cx.run_until_parked();
    store.read_with(cx, |s, _| {
        assert!(!s.list_answered() && s.draft_reading.is_none());
        assert_eq!(s.own_model().map(|own| own.id.as_str()), Some(agent));
    });
    write(&store, "Tidy the tables", cx);
    listed.release();
    cx.run_until_parked();
    assert_eq!(shown(&store, cx).as_deref(), Some(agent));
    assert_eq!(disk.of("new"), ("Tidy the tables".into(), agent.into()));
}

/// A model picked while a draft is read is for all that the read brings, also for the
/// words that were left with the account.
#[gpui_kit::test]
fn a_pick_during_the_read_counts_over_what_was_left(cx: &mut TestAppContext) {
    for picks in [false, true] {
        let disk = Disk::default();
        let (daemon, store) = disk.run(&["usual", "kite", "owl"], cx);
        let goes_to = |account: &str, cx: &mut TestAppContext| {
            store.update(cx, |s, cx| {
                s.reset(cx);
                s.accounts.in_charge = Some(account.into());
                s.switch_new_chat(None, false, false, "", cx);
                s.take_up_left_behind(cx);
            });
            cx.run_until_parked();
        };
        store.update(cx, |s, _| s.accounts.in_charge = Some("a".into()));
        disk.refuses(true);
        store.update(cx, |s, cx| s.suggest_model("kite", cx));
        write(&store, "One", cx);
        disk.refuses(false);
        goes_to("b", cx);

        let read = daemon.hold::<methods::DraftsGet>();
        goes_to("a", cx);
        if picks {
            pick(&store, "owl", cx);
        }
        read.release();
        cx.run_until_parked();
        let is_for = if picks { "owl" } else { "kite" };
        assert_eq!(shown(&store, cx).as_deref(), Some(is_for));
        assert_eq!(disk.of("new"), ("One".into(), is_for.into()));
    }
}

/// A chat on another Hermes connection than the one in use says its own
/// name, until another model is picked in it.
#[gpui_kit::test]
fn a_chat_says_its_own_hermes_connection(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    daemon.on_unless_set::<methods::ComposerOptions>(verdicts(None));
    daemon.returns::<methods::ModelsList>(ModelList {
        models: vec![
            model("kestrel", "Kestrel"),
            model("hermes:agent:default", "Harbour"),
        ],
        selected_id: Some("hermes:agent:default".into()),
        selected_name: Some("Skerry".into()),
        ..Default::default()
    });
    daemon.returns::<methods::DraftsGet>(Draft::default());
    let _pick = daemon.hold::<methods::ModelsSelect>();
    let rpc = daemon.rpc();
    let store = cx.new(|_| ComposerStore::new(rpc, None));
    store.update(cx, |s, cx| {
        s.switch_draft(Some(key(Some("c1"))), "", cx);
        s.refresh_models(cx);
    });
    cx.run_until_parked();
    let name = |cx: &mut TestAppContext| store.read_with(cx, |s, _| s.selected_model_name());
    assert_eq!(name(cx).as_deref(), Some("Skerry"));
    // The one in use has the same id.
    store.update(cx, |s, cx| s.select_model("hermes:agent:default", cx));
    assert_eq!(name(cx).as_deref(), Some("Harbour"));
    store.update(cx, |s, cx| s.select_model("kestrel", cx));
    assert_eq!(name(cx).as_deref(), Some("Kestrel"));
}

/// New Chat from a chat on another model names its own from the first frame,
/// though the list there is still the other chat's; one that was never read
/// names none.
#[gpui_kit::test]
fn new_chat_never_names_the_last_chats_model(cx: &mut TestAppContext) {
    for known in [true, false] {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DraftsGet>(Draft::default());
        // The chat's list has its own service's models alone.
        models_by_chat(&daemon, &[("", &["harbour", "storm"]), ("c1", &["storm"])]);
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, None));
        let open = |chat: Option<&str>, cx: &mut TestAppContext| {
            store.update(cx, |s, cx| {
                s.switch_draft(Some(key(chat)), "", cx);
                s.refresh_models(cx);
            })
        };
        let named = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| s.selected_model().map(|m| m.id.clone()))
        };
        if known {
            open(None, cx);
            cx.run_until_parked();
            assert_eq!(named(cx).as_deref(), Some("harbour"));
        }
        open(Some("c1"), cx);
        cx.run_until_parked();
        assert_eq!(named(cx).as_deref(), Some("storm"));

        open(None, cx);
        assert_eq!(named(cx).as_deref(), known.then_some("harbour"), "at once");
        cx.run_until_parked();
        assert_eq!(named(cx).as_deref(), Some("harbour"));
    }
}

/// A model picked in a chat is New Chat's from its first frame where the daemon has it
/// so: with no Default Model, and none picked in New Chat itself.
#[gpui_kit::test]
fn new_chat_is_on_the_last_pick_at_once(cx: &mut TestAppContext) {
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum With {
        Nothing,
        DefaultModel,
        OwnPick,
        OwnPickSent,
        OwnPickSentWithDefault,
        OwnPickAndATemporaryChatSent,
        LeftMeanwhile,
        ListedAgainMeanwhile,
        Refused,
        CodingAgent,
        ListedForItsChat,
    }
    for (with, then) in [
        (With::Nothing, "storm"),
        (With::DefaultModel, "harbour"),
        (With::OwnPick, "kite"),
        (With::OwnPickSent, "storm"),
        (With::OwnPickSentWithDefault, "harbour"),
        (With::OwnPickAndATemporaryChatSent, "kite"),
        (With::LeftMeanwhile, "storm"),
        (With::ListedAgainMeanwhile, "harbour"),
        (With::Refused, "harbour"),
        (With::CodingAgent, "harbour"),
        (With::ListedForItsChat, "harbour"),
    ] {
        let daemon = FakeDaemon::new();
        daemon.on_unless_set::<methods::ComposerOptions>(verdicts(None));
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.returns::<methods::DraftsSave>(Draft::default());
        let list = move |selected: &str| {
            let mut storm = model("storm", "storm");
            if with == With::CodingAgent {
                storm.agent = Some(conduit_protocol::TerminalAgentDto {
                    terminal_id: "bench".into(),
                    terminal_name: Some("Bench".into()),
                    agent: "codex".into(),
                    agent_name: "Codex".into(),
                    model: "storm".into(),
                });
            }
            let mut featured_ids = vec!["harbour".to_string(), "kite".into()];
            if with != With::ListedForItsChat {
                featured_ids.push("storm".into());
            }
            ModelList {
                models: vec![model("harbour", "harbour"), model("kite", "kite"), storm],
                selected_id: Some(selected.into()),
                default_id: matches!(with, With::DefaultModel | With::OwnPickSentWithDefault)
                    .then(|| "harbour".into()),
                featured_ids,
                ..Default::default()
            }
        };
        daemon.returns::<methods::ModelsList>(list("harbour"));
        daemon.on::<methods::ModelsSelect>(move |p| {
            if with == With::Refused {
                return Err(RpcError::new(conduit_protocol::ErrorCode::Timeout));
            }
            Ok(serde_json::to_value(list(p["id"].as_str().unwrap())).unwrap())
        });
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, None));
        store.update(cx, |_, cx| {
            cx.observe_self(ComposerStore::keep_new_chats_model)
                .detach()
        });
        let open = |chat: Option<&str>, cx: &mut TestAppContext| {
            store.update(cx, |s, cx| {
                s.switch_draft(Some(key(chat)), "", cx);
                s.refresh_models(cx);
            })
        };
        open(None, cx);
        cx.run_until_parked();
        if matches!(
            with,
            With::OwnPick
                | With::OwnPickSent
                | With::OwnPickSentWithDefault
                | With::OwnPickAndATemporaryChatSent
        ) {
            store.update(cx, |s, cx| s.select_model("kite", cx));
            cx.run_until_parked();
            assert_eq!(shown(&store, cx).as_deref(), Some("kite"));
        }
        if matches!(with, With::OwnPickSent | With::OwnPickSentWithDefault) {
            store.update(cx, |s, _| s.own_model_sent());
        }
        if with == With::OwnPickAndATemporaryChatSent {
            store.update(cx, |s, cx| s.set_temporary(true, cx));
            cx.run_until_parked();
            store.update(cx, |s, _| s.own_model_sent());
        }
        open(Some("c1"), cx);
        cx.run_until_parked();
        let answer = daemon.hold::<methods::ModelsSelect>();
        store.update(cx, |s, cx| s.select_model("storm", cx));
        cx.run_until_parked();
        match with {
            With::LeftMeanwhile => open(Some("c2"), cx),
            With::ListedAgainMeanwhile => store.update(cx, |s, cx| s.refresh_models(cx)),
            _ => {}
        }
        cx.run_until_parked();
        answer.release();
        cx.run_until_parked();

        let _list = daemon.hold::<methods::ModelsList>();
        open(None, cx);
        cx.run_until_parked();
        assert_eq!(shown(&store, cx).as_deref(), Some(then), "{with:?}");
    }
}

/// What is begun in a new chat stays with the model it was begun under, whatever the
/// daemon has the next ones on meanwhile, and goes to that one. An empty one follows.
#[gpui_kit::test]
fn a_begun_chat_keeps_the_model_shown(cx: &mut TestAppContext) {
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum Chat {
        New,
        Temporary,
        QuickAsk,
    }
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum With {
        Nothing,
        Words,
        AnItem,
        WordsTakenOut,
    }
    for chat in [Chat::New, Chat::Temporary, Chat::QuickAsk] {
        for with in [
            With::Nothing,
            With::Words,
            With::AnItem,
            With::WordsTakenOut,
        ] {
            let daemon = FakeDaemon::new();
            daemon.on_unless_set::<methods::ComposerOptions>(verdicts(None));
            daemon.returns::<methods::DraftsGet>(Draft::default());
            daemon.returns::<methods::DraftsSave>(Draft::default());
            let has = |selected: &str| {
                daemon.returns::<methods::ModelsList>(ModelList {
                    models: ["first", "later", "last"].map(|id| model(id, id)).to_vec(),
                    selected_id: Some(selected.into()),
                    ..Default::default()
                });
            };
            has("first");
            let store = store(&daemon, Arc::default(), cx);
            store.update(cx, |s, cx| {
                cx.observe_self(ComposerStore::keep_new_chats_model)
                    .detach();
                match chat {
                    Chat::QuickAsk => s.saves_without_draft = true,
                    _ => s.switch_new_chat(None, false, false, "", cx),
                }
                if chat == Chat::Temporary {
                    s.set_temporary(true, cx);
                }
                s.refresh_models(cx);
            });
            cx.run_until_parked();
            if with == With::AnItem {
                store.update(cx, |s, cx| {
                    s.add_knowledge(
                        serde_json::from_value(json!({"id": "tides", "name": "Tides"})).unwrap(),
                        cx,
                    )
                });
            } else if with != With::Nothing {
                write(&store, "When is it", cx);
            }
            let listed = |selected: &str, cx: &mut TestAppContext| {
                has(selected);
                store.update(cx, |s, cx| s.refresh_models(cx));
                cx.run_until_parked();
                let turn = store.read_with(cx, |s, _| s.turn_options(vec![]).model);
                assert_eq!(turn, shown(&store, cx), "it goes to the one shown");
                turn
            };
            let first = listed("later", cx);
            let kept = with != With::Nothing;
            let then = if kept { "first" } else { "later" };
            assert_eq!(first.as_deref(), Some(then), "{chat:?} {with:?}");
            // What waits for the next new chat was picked in another box, not here.
            let picked = store.read_with(cx, |s, _| s.turn_options(vec![]).picked);
            assert_eq!(picked.as_deref(), kept.then_some(""), "{chat:?} {with:?}");
            if with == With::WordsTakenOut {
                write(&store, "", cx);
                assert_eq!(shown(&store, cx).as_deref(), Some("later"), "{chat:?}");
                write(&store, "How deep", cx);
                assert_eq!(listed("last", cx).as_deref(), Some("later"), "{chat:?}");
            }
        }
    }
}

/// Back from another chat, the words are still for the model they were begun under, and
/// an empty box is on the one the daemon has by then, both from the first frame.
#[gpui_kit::test]
fn a_begun_chat_keeps_its_model_while_another_is_open(cx: &mut TestAppContext) {
    for words in ["When is it", ""] {
        let disk = Disk::default();
        let (daemon, store) = disk.run(&["first", "later"], cx);
        write(&store, "When is it", cx);
        disk.offer(&daemon, &["later", "first"]);
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        assert_eq!(shown(&store, cx).as_deref(), Some("first"));
        write(&store, words, cx);
        store.update(cx, |s, cx| s.switch_draft(Some(key(Some("a"))), words, cx));
        cx.run_until_parked();

        let read = daemon.hold::<methods::DraftsGet>();
        store.update(cx, |s, cx| s.switch_new_chat(None, false, false, "", cx));
        let then = if words.is_empty() { "later" } else { "first" };
        assert_eq!(shown(&store, cx).as_deref(), Some(then), "at once");
        cx.run_until_parked();
        read.release();
        cx.run_until_parked();
        assert_eq!(shown(&store, cx).as_deref(), Some(then));
        assert_eq!(disk.of("new").1, "", "nobody picked one");
    }
}

/// Nothing that only passes by changes the model of what was begun: a pick that is
/// refused, a look at New Chat before its draft is read, a while as a temporary chat.
#[gpui_kit::test]
fn a_begun_chat_keeps_its_model_through(cx: &mut TestAppContext) {
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum Through {
        ARefusedPick,
        ALookBeforeTheRead,
        Temporary,
    }
    for through in [
        Through::ARefusedPick,
        Through::ALookBeforeTheRead,
        Through::Temporary,
    ] {
        let disk = Disk::default();
        let (daemon, store) = disk.run(&["first", "later", "last"], cx);
        write(&store, "When is it", cx);
        disk.offer(&daemon, &["later", "first", "last"]);
        let listed = |cx: &mut TestAppContext| {
            store.update(cx, |s, cx| s.refresh_models(cx));
            cx.run_until_parked();
        };
        listed(cx);
        assert_eq!(shown(&store, cx).as_deref(), Some("first"));
        let mut then = "first";
        match through {
            Through::ARefusedPick => {
                daemon.on::<methods::ModelsSelect>(|_| {
                    Err(RpcError::new(conduit_protocol::ErrorCode::Timeout))
                });
                let held = daemon.hold::<methods::ModelsSelect>();
                pick(&store, "last", cx);
                listed(cx);
                assert_eq!(shown(&store, cx).as_deref(), Some("last"));
                held.release();
                cx.run_until_parked();
            }
            Through::ALookBeforeTheRead => {
                go_to(&store, "a", "When is it", cx);
                let read = daemon.hold::<methods::DraftsGet>();
                new_chat(&store, None, "", cx);
                go_to(&store, "b", "", cx);
                read.release();
                new_chat(&store, None, "", cx);
            }
            Through::Temporary => {
                // Written anew there, under the one shown by then.
                store.update(cx, |s, cx| {
                    s.ask_temporary(true);
                    s.set_temporary(true, cx)
                });
                cx.run_until_parked();
                write(&store, "", cx);
                then = "later";
                // Another new chat's place: the model that went along ends with it.
                let place = crate::stores::navigation::NewChatPlace {
                    id: 2,
                    usually: true,
                    ..Default::default()
                };
                store.update(cx, |s, cx| s.file_new_chat(place, cx));
                assert_eq!(shown(&store, cx).as_deref(), Some(then));
                write(&store, "How deep", cx);
                store.update(cx, |s, cx| {
                    s.ask_temporary(false);
                    s.set_temporary(false, cx)
                });
                cx.run_until_parked();
            }
        }
        listed(cx);
        assert_eq!(shown(&store, cx).as_deref(), Some(then), "{through:?}");
    }
}

/// With the last of what was in the box, the model it was begun under gives way, and the
/// daemon is asked what the one shown then takes: a file added next waits for that.
#[gpui_kit::test]
fn an_emptied_box_asks_what_the_model_shown_takes(cx: &mut TestAppContext) {
    #[derive(Clone, Copy, Debug)]
    enum Was {
        Knowledge,
        Context,
        Words,
        WordsTyped,
    }
    for was in [Was::Knowledge, Was::Context, Was::Words, Was::WordsTyped] {
        let disk = Disk::default();
        let (daemon, store) = disk.run(&["first", "later"], cx);
        let says = |text: &str, cx: &mut TestAppContext| match was {
            Was::WordsTyped => {
                store.update(cx, |s, cx| s.draft_changed(text, vec![], cx));
                cx.executor().advance_clock(Duration::from_millis(500));
                cx.run_until_parked();
            }
            _ => write(&store, text, cx),
        };
        match was {
            Was::Knowledge => store.update(cx, |s, cx| {
                let item = json!({"id": "tides", "name": "Tides"});
                s.add_knowledge(serde_json::from_value(item).unwrap(), cx)
            }),
            Was::Context => store.update(cx, |s, cx| {
                let item = json!({"id": "pond", "kind": "note", "name": "Pond"});
                s.add_context(serde_json::from_value(item).unwrap(), cx)
            }),
            Was::Words | Was::WordsTyped => says("When is it", cx),
        }
        disk.offer(&daemon, &["later", "first"]);
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        assert_eq!(shown(&store, cx).as_deref(), Some("first"), "{was:?}");
        match was {
            Was::Knowledge => store.update(cx, |s, cx| s.remove_knowledge("tides", cx)),
            Was::Context => store.update(cx, |s, cx| s.remove_context("pond", cx)),
            Was::Words | Was::WordsTyped => says("", cx),
        }
        cx.run_until_parked();
        assert_eq!(shown(&store, cx).as_deref(), Some("later"), "{was:?}");
        assert!(store.read_with(cx, |s, _| s.options_answered()), "{was:?}");
    }
}

/// New Chat opened, and left before its draft is read, has begun nothing: back in it,
/// it is on the model the account is on by then, also while the draft is read.
#[gpui_kit::test]
fn a_look_at_an_unread_new_chat_begins_nothing(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store) = disk.run(&["first", "later"], cx);
    go_to(&store, "a", "", cx);
    let read = daemon.hold::<methods::DraftsGet>();
    new_chat(&store, None, "", cx);
    assert_eq!(shown(&store, cx).as_deref(), Some("first"));
    go_to(&store, "a", "", cx);
    disk.offer(&daemon, &["later", "first"]);
    new_chat(&store, None, "", cx);
    assert!(store.read_with(cx, |s, _| s.draft_reading()));
    assert_eq!(shown(&store, cx).as_deref(), Some("later"));
    read.release();
    cx.run_until_parked();
    assert_eq!(shown(&store, cx).as_deref(), Some("later"));
}

/// Nor does one in which everything was deleted again, where its draft couldn't be read.
#[gpui_kit::test]
fn words_deleted_from_an_unread_new_chat_begin_nothing(cx: &mut TestAppContext) {
    let disk = Disk::default();
    let (daemon, store) = disk.run(&["first", "later"], cx);
    go_to(&store, "a", "", cx);
    daemon.once::<methods::DraftsGet>(Err(RpcError::new(conduit_protocol::ErrorCode::Timeout)));
    new_chat(&store, None, "", cx);
    assert!(!store.read_with(cx, |s, _| s.draft_reading()));
    write(&store, "When is it", cx);
    write(&store, "", cx);
    go_to(&store, "a", "", cx);
    disk.offer(&daemon, &["later", "first"]);
    let read = daemon.hold::<methods::DraftsGet>();
    new_chat(&store, None, "", cx);
    assert!(store.read_with(cx, |s, _| s.draft_reading()));
    assert_eq!(shown(&store, cx).as_deref(), Some("later"));
    read.release();
    cx.run_until_parked();
    assert_eq!(shown(&store, cx).as_deref(), Some("later"));
}
