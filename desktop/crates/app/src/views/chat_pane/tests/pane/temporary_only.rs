//! An account that may only have temporary chats
//! (`Capabilities.temporaryChatsOnly`).

use super::*;
use crate::l10n::ActiveL10n as _;
use crate::views::chat::composer::PlusRow;

fn rule(on: bool, stores: &Stores, vcx: &mut VisualTestContext) {
    stores.session.update(vcx, |s, cx| {
        s.system_capabilities = Some(conduit_protocol::Capabilities {
            temporary_chats_only: on,
            ..Default::default()
        });
        cx.notify();
    });
    vcx.run_until_parked();
}

fn is_temporary(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> bool {
    pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary)
}

fn new_chat(stores: &Stores, vcx: &mut VisualTestContext) {
    stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
    vcx.run_until_parked();
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    vcx.run_until_parked();
}

fn drafts(daemon: &FakeDaemon) {
    daemon.on::<methods::DraftsGet>(|_| Ok(serde_json::json!({"text": ""})));
    daemon.on::<methods::DraftsSave>(|p| Ok(serde_json::json!({"text": p["text"]})));
}

fn offers_compare(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> bool {
    pane.update_in(vcx, |p, window, cx| {
        let compare = cx.l10n().chat_compare_models_action();
        p.composer
            .read(cx)
            .plus_rows(window, cx)
            .iter()
            .any(|r| matches!(r, PlusRow::Item { label, .. } if label.contains(&compare)))
    })
}

fn attached(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> Vec<String> {
    let mut names = attachment_names(pane, vcx);
    pane.read_with(vcx, |p, cx| {
        let knowledge = &p.composer_store.read(cx).knowledge;
        names.extend(knowledge.iter().map(|k| k.name.clone()));
    });
    names
}

/// The rule can come while a new chat is written in: it is temporary from
/// then on, whatever its switch is asked, keeps what was written and attached,
/// offers no Compare,
/// and goes out temporary. Without the rule all of it is free again.
#[gpui_kit::test]
fn its_new_chat_is_temporary_and_stays_so(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    drafts(&daemon);
    daemon.on::<methods::ComposerOptions>(|_| {
        Ok(serde_json::json!({
            "compareModels": true,
            "context": true,
            "attachmentRoute": {"destination": "openWebUi"},
        }))
    });
    daemon.on::<methods::TurnsSend>(|_| {
        Ok(serde_json::json!({
            "chatId": "local:t1", "userMessageId": "m1", "assistantMessageId": "a1"
        }))
    });
    new_chat(&stores, vcx);
    pane.update_in(vcx, |p, window, cx| {
        p.composer
            .update(cx, |c, cx| c.set_text("Which beans first?", window, cx));
        p.composer_store.update(cx, |s, cx| {
            s.adopt_attachments(vec![uploaded("beds.md")], cx);
            s.knowledge = vec![
                serde_json::from_value(serde_json::json!({"id": "k1", "name": "Garden"})).unwrap(),
            ];
        });
    });
    wait_past_saves(vcx);
    assert!(!is_temporary(&pane, vcx));
    assert!(offers_compare(&pane, vcx));

    rule(true, &stores, vcx);
    assert!(is_temporary(&pane, vcx));
    assert_eq!(text_of(&pane, vcx), "Which beans first?");
    assert_eq!(attached(&pane, vcx), ["beds.md", "Garden"]);
    assert_eq!(saves(&daemon).last().map(String::as_str), Some(""));
    assert!(!offers_compare(&pane, vcx));
    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
    vcx.run_until_parked();
    assert!(is_temporary(&pane, vcx), "the switch turned it off");

    rule(false, &stores, vcx);
    assert!(!is_temporary(&pane, vcx));
    assert_eq!(text_of(&pane, vcx), "Which beans first?");
    assert_eq!(attached(&pane, vcx), ["beds.md", "Garden"]);

    rule(true, &stores, vcx);
    new_chat(&stores, vcx);
    assert!(is_temporary(&pane, vcx), "the next new chat is not");
    pane.update_in(vcx, |p, window, cx| {
        p.send_text("Which beans first?".into(), vec![], window, cx)
    });
    vcx.run_until_parked();
    let sent = daemon.calls::<methods::TurnsSend>();
    assert_eq!(sent.len(), 1);
    assert_eq!(sent[0]["temporary"], true);
    assert_eq!(sent[0]["fileIds"], serde_json::json!(["file-beds.md"]));
    assert_eq!(sent[0]["knowledge"][0]["id"], "k1");
}

/// A Hermes agent's chats are not that server's.
#[gpui_kit::test]
fn a_hermes_agents_new_chat_stays_free(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    drafts(&daemon);
    daemon.on::<methods::ModelsList>(|_| {
        Ok(serde_json::json!({
            "models": [{"id": "hermes:agent:a", "name": "Agent"}],
            "selectedId": "hermes:agent:a",
        }))
    });
    rule(true, &stores, vcx);
    new_chat(&stores, vcx);
    assert!(!is_temporary(&pane, vcx));
    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
    vcx.run_until_parked();
    assert!(is_temporary(&pane, vcx));
}

/// Save Chat is offered for a temporary chat only where the server would keep
/// it; a stored chat goes on as it is.
#[gpui_kit::test]
fn its_temporary_chat_cannot_be_saved(cx: &mut TestAppContext) {
    for (only, temporary, saveable) in [
        (false, true, true),
        (true, true, false),
        (true, false, false),
    ] {
        let (daemon, stores, pane, vcx) = bench(cx);
        let mut chat = chat_a(serde_json::json!([
            {"id": "u1", "role": "user", "content": "Which beans first?", "timestampMs": 1},
            {"id": "a1", "role": "assistant", "content": "Runner beans.", "timestampMs": 2}
        ]));
        if let Some(d) = chat.chat.as_mut() {
            d.temporary = temporary;
        }
        daemon.returns::<methods::ChatsGet>(chat);
        rule(only, &stores, vcx);
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        assert_eq!(
            pane.read_with(vcx, |p, cx| p.can_save_temporary(cx)),
            saveable,
            "only temporary: {only}, this one temporary: {temporary}"
        );
        assert!(!is_temporary(&pane, vcx));
    }
}
