//! Signing in at Hermes again from the chat.

use super::*;
use crate::views::hermes_sign_in;

const CHAT: &str = "local:hermes_s1";

fn signed_out() -> conduit_daemon::RpcError {
    let mut e = conduit_daemon::protocol::error("rpc.unauthorized", "");
    e.args.insert("reason".into(), "signedOut".into());
    e
}

fn in_use(id: &str) -> conduit_protocol::HermesConnections {
    let saved = |id: &str, active: bool| {
        serde_json::json!({
            "id": id, "name": id, "baseUrl": "http://127.0.0.1:20402", "mode": "desktop",
            "desktopAuthKind": "nativePkce", "active": active,
        })
    };
    serde_json::from_value(serde_json::json!({
        "enabled": true, "activeId": id, "connection": format!("0a1b2c3d:{id}"),
        "connections": [saved("quay", id == "quay"), saved("mill", id == "mill")],
    }))
    .unwrap()
}

fn open_chat(daemon: &FakeDaemon, stores: &Stores, vcx: &mut VisualTestContext) {
    daemon.on::<methods::ChatsGet>(|_| {
        Ok(serde_json::json!({"chat": {
            "summary": {"id": CHAT, "title": "Tides", "updatedAtMs": 1, "pinned": false,
                "archived": false, "tags": [], "shared": false, "readOnly": false},
            "readOnly": false,
            "messages": [
                {"id": "u1", "role": "user", "content": "When is low water?", "timestampMs": 1},
                {"id": "a1", "role": "assistant", "content": "", "timestampMs": 2, "blocks": [{
                    "kind": "error", "type": "failure.signedOut",
                    "hermesError": {"kind": "gatewaySignIn", "blocking": true,
                        "actions": ["signInToGateway"]},
                }]},
            ],
        }}))
    });
    daemon.returns::<methods::HermesConnectionsList>(in_use("quay"));
    stores
        .hermes_admin
        .update(vcx, |a, cx| a.adopt_connections(in_use("quay"), cx));
    stores.navigation.update(vcx, |n, cx| n.open(CHAT, cx));
    vcx.run_until_parked();
}

fn card(pane: &Entity<ChatPane>, vcx: &VisualTestContext) -> hermes_sign_in::Card {
    hermes_sign_in::Card {
        store: pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.downgrade()),
        pane: crate::views::chat::rows::RowSink::Pane(pane.downgrade()),
        key: "a1".into(),
    }
}

/// The card's message is sent again after the sign-in it opened, and the words
/// written since stay. Not after one given up or refused, or one another connection took the
/// place of, nor where the chat was left; and never from the sidebar.
#[gpui_kit::test]
fn only_the_cards_own_sign_in_sends_its_message_again(cx: &mut TestAppContext) {
    #[derive(Clone, Copy, Debug, PartialEq)]
    enum Case {
        Done,
        GivenUp,
        Refused,
        AnotherConnection,
        ChatLeft,
        Sidebar,
    }
    for case in [
        Case::Done,
        Case::GivenUp,
        Case::Refused,
        Case::AnotherConnection,
        Case::ChatLeft,
        Case::Sidebar,
    ] {
        let (daemon, stores, pane, vcx) = bench(cx);
        open_chat(&daemon, &stores, vcx);
        daemon.on::<methods::HermesSignIn>(move |_| match case {
            Case::GivenUp => Err(conduit_daemon::protocol::error("rpc.cancelled", "closed")),
            Case::Refused => Err(conduit_daemon::protocol::error("rpc.unauthorized", "no")),
            _ => Ok(serde_json::json!({})),
        });
        let composer = pane.read_with(vcx, |p, _| p.composer.clone());
        composer.update_in(vcx, |c, window, cx| {
            c.set_text("And the tide after?", window, cx)
        });
        let asking = daemon.hold::<methods::HermesSignIn>();
        let _answering = daemon.hold::<methods::TurnsRegenerate>();
        let from = (case != Case::Sidebar).then(|| card(&pane, vcx));
        vcx.update(|window, cx| hermes_sign_in::again(&stores, from, window, cx));
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::HermesSignIn>()[0]["connection"],
            "0a1b2c3d:quay"
        );
        assert!(daemon.calls::<methods::TurnsRegenerate>().is_empty());
        match case {
            Case::AnotherConnection => {
                daemon.returns::<methods::HermesConnectionsList>(in_use("mill"));
            }
            Case::ChatLeft => stores.navigation.update(vcx, |n, cx| n.open("chat-b", cx)),
            _ => {}
        }
        vcx.run_until_parked();
        asking.release();
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::TurnsRegenerate>();
        assert_eq!(sent.len(), usize::from(case == Case::Done), "{case:?}");
        if let Some(sent) = sent.first() {
            assert_eq!(
                (&sent["chatId"], &sent["messageId"]),
                (&CHAT.into(), &"a1".into())
            );
        }
        let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
        assert_eq!(told, usize::from(case == Case::Refused), "{case:?}");
        if case != Case::ChatLeft {
            let words = composer.read_with(vcx, |c, cx| c.text(cx).to_string());
            assert_eq!(words, "And the tide after?", "{case:?}");
        }
    }
}

/// Two sign-ins opened from one card send its message once.
#[gpui_kit::test]
fn a_card_sends_its_message_once(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    open_chat(&daemon, &stores, vcx);
    daemon.on::<methods::HermesSignIn>(|_| Ok(serde_json::json!({})));
    let _answering = daemon.hold::<methods::TurnsRegenerate>();
    for _ in 0..2 {
        let from = card(&pane, vcx);
        vcx.update(|window, cx| hermes_sign_in::again(&stores, Some(from), window, cx));
    }
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::HermesSignIn>().len(), 2);
    assert_eq!(daemon.calls::<methods::TurnsRegenerate>().len(), 1);
}

/// A chat Hermes keeps back is read once somebody signed in, wherever that was.
#[gpui_kit::test]
fn a_chat_kept_back_is_read_after_the_sign_in(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    daemon.once::<methods::ChatsGet>(Err(signed_out()));
    open_chat(&daemon, &stores, vcx);
    let kept_back = |vcx: &VisualTestContext| {
        pane.read_with(vcx, |p, cx| {
            p.chat
                .as_ref()
                .unwrap()
                .store
                .read(cx)
                .load_failed
                .is_some()
        })
    };
    assert!(kept_back(vcx));
    daemon.on::<methods::HermesSignIn>(|_| Ok(serde_json::json!({})));
    vcx.update(|window, cx| hermes_sign_in::again(&stores, None, window, cx));
    vcx.run_until_parked();
    assert!(!kept_back(vcx));
    assert!(daemon.calls::<methods::TurnsRegenerate>().is_empty());
}
