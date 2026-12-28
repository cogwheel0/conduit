//! A new chat that the account's rule makes temporary while it is written in.

use super::*;

/// [`drafts`], with what is beside the words given back as it was saved.
fn drafts_with_items(daemon: &FakeDaemon) {
    let items = Arc::new(Mutex::new(std::collections::HashMap::new()));
    let saved = items.clone();
    daemon.on::<methods::DraftsGet>(move |p| {
        let items = items.lock().unwrap().get(&p["chatId"].to_string()).cloned();
        let none = serde_json::json!([]);
        Ok(serde_json::json!({"text": "", "items": items.unwrap_or(none)}))
    });
    daemon.on::<methods::DraftsSave>(move |p| {
        if !p["items"].is_null() {
            let chat = p["chatId"].to_string();
            saved.lock().unwrap().insert(chat, p["items"].clone());
        }
        Ok(serde_json::json!({"text": p["text"].as_str().unwrap_or_default()}))
    });
}

/// The rule can come while a new chat is written in: it is temporary from
/// then on, whatever its switch is asked, keeps what was written and attached,
/// offers no Compare, and goes out temporary. Once the rule ends, its switch
/// is the user's, and all of it is free again once they turn it off.
#[gpui_kit::test]
fn its_new_chat_is_temporary_and_stays_so(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    drafts_with_items(&daemon);
    daemon.on::<methods::ComposerOptions>(|_| {
        Ok(serde_json::json!({
            "compareModels": true,
            "comparedAnswer": true,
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
    assert_eq!(
        saves(&daemon).last().map(String::as_str),
        Some("Which beans first?")
    );
    assert!(!offers_compare(&pane, vcx));
    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
    vcx.run_until_parked();
    assert!(is_temporary(&pane, vcx), "the switch turned it off");

    // Begun under it, it is not saved for the rule's end alone.
    rule(false, &stores, vcx);
    assert!(is_temporary(&pane, vcx));
    pane.update(vcx, |p, cx| p.toggle_temporary(cx));
    vcx.run_until_parked();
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
