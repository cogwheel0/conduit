//! Whom an empty chat greets.

use super::*;

/// The person whose account has the chats, by name; nobody without an account, in the
/// demo, or where the server knows no name. An account on its way in is not greeted by
/// the last one's name.
#[gpui_kit::test]
fn an_empty_chat_greets_whose_chats_they_are(cx: &mut TestAppContext) {
    let (_daemon, stores, pane, vcx) = bench(cx);
    let greeting =
        |vcx: &mut VisualTestContext| pane.read_with(vcx, |p, cx| p.greeting(cx).to_string());
    let adopt = |list: conduit_protocol::AccountList, vcx: &mut VisualTestContext| {
        stores.accounts.update(vcx, |a, cx| a.adopt(list, cx));
        vcx.run_until_parked();
    };
    assert_eq!(greeting(vcx), "Hello, Avery");

    stores
        .accounts
        .update(vcx, |a, cx| a.told_active(Some("b"), cx));
    assert_eq!(greeting(vcx), "");
    let blake = || {
        list(vec![
            account("a", "Avery", false, true),
            account("b", "Blake", true, true),
        ])
    };
    adopt(blake(), vcx);
    assert_eq!(greeting(vcx), "Hello, Blake");

    let mut libre = blake();
    libre.primary = conduit_protocol::PrimaryAccount::LibreChat;
    libre.active_libre_chat_account_id = Some("librechat:r".into());
    libre.libre_chat_accounts = vec![
        serde_json::from_value(serde_json::json!({
            "id": "librechat:r", "baseUrl": "https://libre.example.org", "title": "Libre",
            "user": {"name": "Rowan Vale", "greetingName": "Rowan"}, "isActive": true,
            "hasSession": true,
        }))
        .unwrap(),
    ];
    adopt(libre, vcx);
    assert_eq!(greeting(vcx), "Hello, Rowan");

    let mut nameless = blake();
    nameless.accounts[1].user = None;
    adopt(nameless, vcx);
    assert_eq!(greeting(vcx), "Start Chatting");

    adopt(blake(), vcx);
    stores.session.update(vcx, |s, cx| {
        let auth = serde_json::json!({"phase": "unauthenticated", "isReviewerMode": true});
        s.auth = Some(serde_json::from_value(auth).unwrap());
        cx.notify();
    });
    assert_eq!(greeting(vcx), "Start Chatting");

    adopt(list(vec![]), vcx);
    stores.session.update(vcx, |s, _| s.auth = None);
    assert_eq!(greeting(vcx), "Start Chatting");
}
