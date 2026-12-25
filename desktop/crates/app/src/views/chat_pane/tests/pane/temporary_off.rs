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
