//! Words written for a model somebody chose go to no other: after a restart, and
//! when that model is gone.

use std::collections::HashMap;

use super::*;

/// What the daemon has on the disk of New Chat's draft (`new`), or a folder's.
#[derive(Clone, Default)]
struct Disk(Arc<Mutex<HashMap<String, (String, String)>>>);

impl Disk {
    fn of(&self, place: &str) -> (String, String) {
        (self.0.lock().unwrap().get(place).cloned()).unwrap_or_default()
    }

    /// The app starts, and is offered the models `ids`, the first of them the
    /// account's.
    fn run(&self, ids: &[&str], cx: &mut TestAppContext) -> (FakeDaemon, Entity<ComposerStore>) {
        let daemon = FakeDaemon::new();
        let place = |p: &serde_json::Value| {
            let of = p["chatId"].as_str().or(p["folderId"].as_str());
            of.unwrap_or("new").to_string()
        };
        let drafts = self.clone();
        daemon.on::<methods::DraftsGet>(move |p| {
            let (text, id) = drafts.of(&place(p));
            let model = (!text.is_empty() && !id.is_empty()).then(|| json!({"id": id}));
            Ok(json!({"text": text, "model": model}))
        });
        let drafts = self.clone();
        daemon.on::<methods::DraftsSave>(move |p| {
            let mut all = drafts.0.lock().unwrap();
            let (text, model) = all.entry(place(p)).or_default();
            for (part, name) in [(text, "text"), (model, "model")] {
                if let Some(now) = p[name].as_str() {
                    *part = now.to_string();
                }
            }
            Ok(json!({"text": ""}))
        });
        offer(&daemon, ids);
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
    offer(&daemon, &["usual", "kite"]);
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
