//! An account whose server has switched temporary chats off
//! (`Capabilities.temporaryChatsOff`): a model that runs from this computer
//! may have them all the same.

use std::sync::{Arc, Mutex};

use super::*;
use crate::l10n::ActiveL10n as _;
use crate::stores::chat::ChatAction;
use crate::views::chat_pane::failure_text;

const SERVERS: &str = "k";
const OWN: &str = "direct:shed:reed";

/// The daemon's models, the server's picked, with or without one of this
/// computer's own. The pick is one for both kinds of new chat.
fn models(daemon: &FakeDaemon, own: bool) {
    let list = move |picked: &str| {
        let mut models = vec![serde_json::json!({"id": SERVERS, "name": "Kestrel"})];
        if own {
            models.push(serde_json::json!({
                "id": OWN, "name": "Reed", "connection": "Shed", "fromDevice": true,
            }));
        }
        serde_json::json!({"models": models, "selectedId": picked})
    };
    let picked = Arc::new(Mutex::new(SERVERS.to_string()));
    let read = picked.clone();
    daemon.on::<methods::ModelsList>(move |_| Ok(list(&read.lock().unwrap())));
    daemon.on::<methods::ModelsSelect>(move |p| {
        *picked.lock().unwrap() = p["id"].as_str().unwrap().to_string();
        Ok(list(&picked.lock().unwrap()))
    });
    daemon.on::<methods::DraftsGet>(|_| Ok(serde_json::json!({"text": ""})));
    daemon.on::<methods::DraftsSave>(|p| Ok(serde_json::json!({"text": p["text"]})));
}

fn right(off: bool, stores: &Stores, vcx: &mut VisualTestContext) {
    stores.session.update(vcx, |s, cx| {
        s.system_capabilities = Some(conduit_protocol::Capabilities {
            temporary_chats_off: off,
            ..Default::default()
        });
        cx.notify();
    });
    vcx.run_until_parked();
}

fn new_chat(temporary: bool, stores: &Stores, vcx: &mut VisualTestContext) {
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    stores
        .navigation
        .update(vcx, |n, cx| n.new_chat(temporary, cx));
    vcx.run_until_parked();
}

fn pick(model: &str, pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update(vcx, |p, cx| {
        p.composer_store
            .update(cx, |c, cx| c.select_model(model, cx))
    });
    vcx.run_until_parked();
}

/// Whether the new chat is temporary, and whether it shows the switch.
fn shows(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> (bool, bool) {
    pane.read_with(vcx, |p, cx| {
        let shown = p.composer.read(cx).temporary;
        assert_eq!(shown, p.composer_store.read(cx).is_temporary());
        (shown, p.temporary_switch(cx))
    })
}

/// The model and the switch the last question of where files go named.
fn asked_of(daemon: &FakeDaemon) -> (String, bool) {
    let asked = daemon.calls::<methods::ComposerOptions>();
    let last = asked.last().expect("nothing was asked");
    (
        last["modelId"].as_str().unwrap_or_default().to_string(),
        last["temporary"] == true,
    )
}

fn toggle(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
    vcx.run_until_parked();
}

fn by_default(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) {
    pane.update(vcx, |p, cx| {
        p.composer_store
            .update(cx, |c, _| c.prefs.temporary_by_default = true)
    });
}

#[gpui_kit::test]
fn no_model_of_the_server_starts_one(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    models(&daemon, false);
    by_default(&pane, vcx);
    right(true, &stores, vcx);
    new_chat(false, &stores, vcx);
    assert_eq!(shows(&pane, vcx), (false, false), "by the setting");
    toggle(&pane, vcx);
    assert_eq!(shows(&pane, vcx), (false, false), "by its switch");
    assert!(!pane.read_with(vcx, |p, cx| p.offers_temporary(cx)));

    // The right comes back: the setting counts again.
    right(false, &stores, vcx);
    assert_eq!(shows(&pane, vcx), (true, true));
    assert!(pane.read_with(vcx, |p, cx| p.offers_temporary(cx)));
}

#[gpui_kit::test]
fn a_model_of_this_computer_may_have_them(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    models(&daemon, true);
    daemon.on::<methods::TurnsSend>(|_| {
        let mut e = conduit_daemon::protocol::error("capability.unsupported", "refused");
        e.args
            .insert("reason".into(), "temporaryChatNotAllowed".into());
        Err(e)
    });
    right(true, &stores, vcx);
    new_chat(false, &stores, vcx);
    assert!(pane.read_with(vcx, |p, cx| p.offers_temporary(cx)));
    assert_eq!(shows(&pane, vcx), (false, false));
    pick(OWN, &pane, vcx);
    assert_eq!(shows(&pane, vcx), (false, true));
    toggle(&pane, vcx);
    assert_eq!(shows(&pane, vcx), (true, true));

    // Turned on by hand, it stays on with the server's model: the message is
    // refused, never saved instead, and its files are asked about as its.
    pick(SERVERS, &pane, vcx);
    assert_eq!(shows(&pane, vcx), (true, true));
    assert_eq!(asked_of(&daemon), (SERVERS.into(), true));
    pane.update_in(vcx, |p, window, cx| {
        p.send_text("Which beans first?".into(), vec![], window, cx)
    });
    vcx.run_until_parked();
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["temporary"], true);
    assert_eq!(text_of(&pane, vcx), "Which beans first?");
    vcx.update(|_, cx| {
        assert_eq!(
            failure_text(ChatAction::Send, Some("temporaryChatNotAllowed"), cx.l10n()),
            cx.l10n().temporary_chat_not_allowed()
        )
    });
    // The switch turns it off, and is gone then.
    toggle(&pane, vcx);
    assert_eq!(shows(&pane, vcx), (false, false));
    assert_eq!(asked_of(&daemon), (SERVERS.into(), false));

    // The setting alone counts for this computer's model only.
    by_default(&pane, vcx);
    new_chat(false, &stores, vcx);
    assert_eq!(shows(&pane, vcx), (false, false));
    pick(OWN, &pane, vcx);
    assert_eq!(shows(&pane, vcx), (true, true));
    pick(SERVERS, &pane, vcx);
    assert_eq!(shows(&pane, vcx), (false, false));
}

/// What is begun as temporary is never saved unasked: a letter in the box
/// makes the switch the user's own, whatever is said of it afterwards. Only an
/// empty box follows.
#[gpui_kit::test]
fn a_draft_begun_as_temporary_stays_one(cx: &mut TestAppContext) {
    for typed in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        models(&daemon, true);
        by_default(&pane, vcx);
        right(false, &stores, vcx);
        new_chat(false, &stores, vcx);
        assert_eq!(shows(&pane, vcx), (true, true));

        let write = |text: &str, vcx: &mut VisualTestContext| {
            pane.update_in(vcx, |p, window, cx| {
                p.composer.update(cx, |c, cx| c.set_text(text, window, cx))
            });
            vcx.run_until_parked();
        };
        if typed {
            write("W", vcx);
        }
        right(true, &stores, vcx);
        assert_eq!(shows(&pane, vcx), (typed, typed), "typed: {typed}");
        pick(OWN, &pane, vcx);
        pick(SERVERS, &pane, vcx);
        assert_eq!(shows(&pane, vcx), (typed, typed), "after another model");
        write("", vcx);
        right(true, &stores, vcx);
        assert_eq!(shows(&pane, vcx), (typed, typed), "once emptied");

        write("Which beans first?", vcx);
        pane.update_in(vcx, |p, window, cx| {
            p.send_text("Which beans first?".into(), vec![], window, cx)
        });
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::TurnsSend>();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0]["temporary"] == true, typed, "as it was sent");

        // The next new chat starts by the setting again.
        new_chat(false, &stores, vcx);
        assert_eq!(shows(&pane, vcx), (false, false));
    }
}

/// A message on its way leaves the box empty. Refused, it comes back to a chat
/// that is as temporary as it was, whatever changed in the meantime: the right
/// went, or the requirement that made the chat temporary ended.
#[gpui_kit::test]
fn a_refused_message_comes_back_to_a_temporary_chat(cx: &mut TestAppContext) {
    for required in [false, true] {
        let (daemon, stores, pane, vcx) = bench(cx);
        models(&daemon, true);
        let account = |only: bool, off: bool, vcx: &mut VisualTestContext| {
            stores.session.update(vcx, |s, cx| {
                s.system_capabilities = Some(conduit_protocol::Capabilities {
                    temporary_chats_only: only,
                    temporary_chats_off: off,
                    ..Default::default()
                });
                cx.notify();
            });
            vcx.run_until_parked();
        };
        if !required {
            by_default(&pane, vcx);
        }
        account(required, false, vcx);
        new_chat(false, &stores, vcx);
        assert_eq!(shows(&pane, vcx), (true, true));
        daemon.on::<methods::TurnsSend>(|_| {
            Err(conduit_daemon::protocol::error(
                "capability.unsupported",
                "refused",
            ))
        });
        let answer = daemon.hold::<methods::TurnsSend>();
        pane.update_in(vcx, |p, window, cx| {
            p.composer.update(cx, |c, cx| {
                c.set_text("Which beans first?", window, cx);
                c.offline = false;
                c.submit(window, cx)
            })
        });
        vcx.run_until_parked();
        assert_eq!(text_of(&pane, vcx), "", "it is on its way");
        account(false, !required, vcx);
        answer.release();
        vcx.run_until_parked();
        assert_eq!(text_of(&pane, vcx), "Which beans first?");
        assert_eq!(shows(&pane, vcx), (true, true), "required: {required}");
    }
}

/// Turned off by hand in one new chat, the setting counts for the next again.
#[gpui_kit::test]
fn the_setting_counts_again_in_the_next_new_chat(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    models(&daemon, false);
    by_default(&pane, vcx);
    new_chat(false, &stores, vcx);
    assert_eq!(shows(&pane, vcx), (true, true));
    toggle(&pane, vcx);
    assert_eq!(shows(&pane, vcx), (false, true));
    new_chat(false, &stores, vcx);
    assert_eq!(shows(&pane, vcx), (true, true));
}

/// A new chat the user chose to be kept is one, also where a new chat shows
/// already, and that counts for this one only.
#[gpui_kit::test]
fn a_handoff_opens_a_kept_chat_and_the_setting_counts_again_after(cx: &mut TestAppContext) {
    for from_a_chat in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        models(&daemon, false);
        by_default(&pane, vcx);
        new_chat(false, &stores, vcx);
        assert_eq!(shows(&pane, vcx), (true, true));
        if from_a_chat {
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
        }
        pane.update_in(vcx, |p, window, cx| {
            p.open_handoff(None, Some("Carry on from here".into()), window, cx)
        });
        vcx.run_until_parked();
        assert_eq!(text_of(&pane, vcx), "Carry on from here");
        assert_eq!(
            shows(&pane, vcx),
            (false, true),
            "from a chat: {from_a_chat}"
        );
        new_chat(false, &stores, vcx);
        assert_eq!(
            shows(&pane, vcx),
            (true, true),
            "from a chat: {from_a_chat}"
        );
    }
}

/// Turned off by hand while the first message is on its way, the switch stays
/// off, whether that message comes back or something is typed meanwhile.
#[gpui_kit::test]
fn turned_off_while_a_message_is_on_its_way_it_stays_off(cx: &mut TestAppContext) {
    for typed in [None, Some("And egrets?")] {
        let (daemon, stores, pane, vcx) = bench(cx);
        models(&daemon, false);
        new_chat(true, &stores, vcx);
        assert_eq!(shows(&pane, vcx), (true, true));
        daemon.on::<methods::TurnsSend>(|_| {
            Err(conduit_daemon::protocol::error(
                "capability.unsupported",
                "refused",
            ))
        });
        let answer = daemon.hold::<methods::TurnsSend>();
        let write = |text: &str, send: bool, vcx: &mut VisualTestContext| {
            pane.update_in(vcx, |p, window, cx| {
                p.composer.update(cx, |c, cx| {
                    c.set_text(text, window, cx);
                    c.offline = false;
                    if send {
                        c.submit(window, cx)
                    }
                })
            });
            vcx.run_until_parked();
        };
        write("Which beans first?", true, vcx);
        assert_eq!(text_of(&pane, vcx), "", "it is on its way");
        toggle(&pane, vcx);
        if let Some(text) = typed {
            write(text, false, vcx);
        }
        answer.release();
        vcx.run_until_parked();
        assert!(!text_of(&pane, vcx).is_empty());
        assert_eq!(shows(&pane, vcx), (false, true), "typed: {typed:?}");
    }
}

/// While the first message goes out, the page says that the chat isn't saved
/// only where that is so: not to Hermes or LibreChat, picked or named with `@`.
#[gpui_kit::test]
fn a_chat_kept_elsewhere_is_not_called_unsaved_as_it_is_sent(cx: &mut TestAppContext) {
    for (id, not_saved) in [
        (SERVERS, true),
        ("hermes:agent:default", false),
        ("librechat:shore:reed", false),
    ] {
        for named in [false, true] {
            let (daemon, stores, pane, vcx) = bench(cx);
            models(&daemon, false);
            let listed = serde_json::json!({"id": id, "name": "Heron"});
            let model: conduit_protocol::ModelSummary =
                serde_json::from_value(listed.clone()).unwrap();
            if !named {
                daemon.on::<methods::ModelsList>(move |_| {
                    Ok(serde_json::json!({"models": [listed.clone()], "selectedId": id}))
                });
            }
            new_chat(true, &stores, vcx);
            let _answer = daemon.hold::<methods::TurnsSend>();
            pane.update_in(vcx, |p, window, cx| {
                if named {
                    p.composer_store
                        .update(cx, |c, cx| c.set_mention(Some(model), cx));
                }
                p.composer.update(cx, |c, cx| {
                    c.set_text("Which beans first?", window, cx);
                    c.offline = false;
                    c.submit(window, cx)
                });
            });
            vcx.run_until_parked();
            let said = pane.read_with(vcx, |p, _| p.handoff.as_ref().map(|h| h.not_saved()));
            assert_eq!(said, Some(not_saved), "{id}, named: {named}");
        }
    }
}

/// A server's model may be called as Hermes is: only the core's own prefix is
/// an agent's.
#[gpui_kit::test]
fn a_servers_model_named_like_hermes_has_the_accounts_rights(cx: &mut TestAppContext) {
    for (id, agent) in [("hermes:latest", false), ("hermes:agent:default", true)] {
        let (daemon, stores, pane, vcx) = bench(cx);
        models(&daemon, false);
        daemon.on::<methods::ModelsList>(move |_| {
            Ok(serde_json::json!({"models": [{"id": id, "name": id}], "selectedId": id}))
        });
        right(true, &stores, vcx);
        new_chat(false, &stores, vcx);
        assert_eq!(shows(&pane, vcx), (false, false), "{id}");
        // Hermes keeps every chat: its switch is there only to be turned off.
        right(false, &stores, vcx);
        assert_eq!(shows(&pane, vcx), (false, !agent), "{id}");
        new_chat(true, &stores, vcx);
        assert_eq!(shows(&pane, vcx), (true, true), "{id}");
        // Nor does its empty page say that the chat is not saved.
        assert_eq!(pane.read_with(vcx, |p, cx| p.kept_elsewhere(cx)), agent);
        toggle(&pane, vcx);
        assert_eq!(shows(&pane, vcx), (false, !agent), "{id}");
        // Where the server keeps no other chats, its model has no other.
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                temporary_chats_only: true,
                ..Default::default()
            });
            cx.notify();
        });
        vcx.run_until_parked();
        assert_eq!(shows(&pane, vcx).0, !agent, "{id}");
    }
}

/// Where the server allows only temporary chats, a handoff's new chat is one
/// too, and with its words in the box it stays one as that rule ends: nothing
/// of it is stored unasked.
#[gpui_kit::test]
fn a_handoff_stays_temporary_as_the_servers_rule_ends(cx: &mut TestAppContext) {
    for from_a_chat in [true, false] {
        let (daemon, stores, pane, vcx) = bench(cx);
        models(&daemon, false);
        let only = |only: bool, vcx: &mut VisualTestContext| {
            stores.session.update(vcx, |s, cx| {
                s.system_capabilities = Some(conduit_protocol::Capabilities {
                    temporary_chats_only: only,
                    ..Default::default()
                });
                cx.notify();
            });
            vcx.run_until_parked();
        };
        only(true, vcx);
        new_chat(false, &stores, vcx);
        if from_a_chat {
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
        }
        pane.update_in(vcx, |p, window, cx| {
            p.open_handoff(None, Some("Carry on from here".into()), window, cx)
        });
        vcx.run_until_parked();
        assert!(shows(&pane, vcx).0, "from a chat: {from_a_chat}");

        only(false, vcx);
        assert_eq!(text_of(&pane, vcx), "Carry on from here");
        assert_eq!(
            shows(&pane, vcx),
            (true, true),
            "from a chat: {from_a_chat}"
        );
        let stored = daemon.calls::<methods::DraftsSave>();
        assert!(
            stored.iter().all(|d| d["text"] != "Carry on from here"),
            "{stored:?}"
        );
        // The user's to turn off.
        toggle(&pane, vcx);
        assert_eq!(shows(&pane, vcx), (false, true));
    }
}

/// The core's shared cases for the switch of a new chat.
#[gpui_kit::test]
fn a_new_chats_switch_follows_the_shared_cases(cx: &mut TestAppContext) {
    let file = "chat_page/bar_actions.json";
    let mut results = vec![];
    for case in crate::shared_cases::cases(file) {
        let fields = case.take(&["inputs", "expected"]);
        let on = |key: &str| fields["inputs"][key] == true;
        if !fields["inputs"]["chat"].is_null() || on("hasMessages") {
            continue;
        }
        let id = match (on("hermes"), on("libreChat")) {
            (true, _) => "hermes:agent:default",
            (_, true) => "librechat:shore:reed",
            _ => SERVERS,
        };
        let (daemon, stores, pane, vcx) = bench(cx);
        models(&daemon, false);
        daemon.on::<methods::ModelsList>(move |_| {
            Ok(serde_json::json!({"models": [{"id": id, "name": "Heron"}], "selectedId": id}))
        });
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                temporary_chats_off: on("temporaryChatNotAllowed"),
                temporary_chats_only: on("temporaryChatEnforced"),
                ..Default::default()
            });
            cx.notify();
        });
        vcx.run_until_parked();
        new_chat(on("temporary"), &stores, vcx);
        let toggles = fields["expected"]["temporary"] == "toggle";
        let shown = shows(&pane, vcx).1;
        results.push((case.name, crate::shared_cases::same(shown, toggles)));
    }
    crate::shared_cases::verdict(
        file,
        results,
        &[(
            "the server keeping every chat temporary offers neither",
            "the Mac shows the switch, on and fixed",
        )],
    );
}

/// The rule holds a handoff's switch by the model it goes to, not by the one
/// of the chat before: a server's model is held to it, a Hermes agent is not.
#[gpui_kit::test]
fn a_handoff_is_held_to_the_rule_by_the_model_it_goes_to(cx: &mut TestAppContext) {
    const AGENT: &str = "hermes:agent:default";
    for (before, after, from_a_chat, prompt) in [
        (AGENT, SERVERS, true, true),
        (AGENT, SERVERS, false, true),
        (AGENT, SERVERS, false, false),
        (SERVERS, AGENT, true, true),
        (SERVERS, AGENT, false, true),
        (SERVERS, AGENT, false, false),
    ] {
        let case = format!("{before} to {after}, from a chat: {from_a_chat}, text: {prompt}");
        let (daemon, stores, pane, vcx) = bench(cx);
        models(&daemon, false);
        let picked = Arc::new(Mutex::new(before.to_string()));
        let list = |picked: &str| {
            serde_json::json!({
                "models": [
                    {"id": SERVERS, "name": "Kestrel"},
                    {"id": AGENT, "name": "Harbour"},
                ],
                "selectedId": picked,
            })
        };
        let read = picked.clone();
        daemon.on::<methods::ModelsList>(move |_| Ok(list(&read.lock().unwrap())));
        daemon.on::<methods::ModelsSelect>(move |p| {
            *picked.lock().unwrap() = p["id"].as_str().unwrap().to_string();
            Ok(list(&picked.lock().unwrap()))
        });
        let only = |only: bool, vcx: &mut VisualTestContext| {
            stores.session.update(vcx, |s, cx| {
                s.system_capabilities = Some(conduit_protocol::Capabilities {
                    temporary_chats_only: only,
                    ..Default::default()
                });
                cx.notify();
            });
            vcx.run_until_parked();
        };
        only(true, vcx);
        new_chat(false, &stores, vcx);
        if from_a_chat {
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
        }
        pick(before, &pane, vcx);
        let next = pane.read_with(vcx, |p, cx| {
            let store = p.composer_store.read(cx);
            store.next_model().map(|m| m.id.clone())
        });
        assert_eq!(next.as_deref(), Some(before), "{case}, before");
        let text = prompt.then(|| "Carry on from here".to_string());
        pane.update_in(vcx, |p, window, cx| {
            p.open_handoff(Some(after.into()), text, window, cx)
        });
        vcx.run_until_parked();
        let held = after == SERVERS;
        assert_eq!(shows(&pane, vcx).0, held, "{case}");

        // The rule ends. What was begun under it stays temporary; the kept
        // chat the user chose stays kept, whatever the setting says.
        only(false, vcx);
        if !held {
            by_default(&pane, vcx);
            pane.update(vcx, |p, cx| p.start_untouched_again(cx));
            vcx.run_until_parked();
        }
        assert_eq!(shows(&pane, vcx).0, held && prompt, "{case}, afterwards");
    }
}
