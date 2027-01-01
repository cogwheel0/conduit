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
/// place of, whose box is another one, too, nor where the chat was left; and never from the
/// sidebar.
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
        vcx.update(|_, cx| hermes_sign_in::again(&stores, from, cx));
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
            let stay = case != Case::AnotherConnection;
            assert_eq!(words == "And the tide after?", stay, "{case:?}");
            assert_eq!(words.is_empty(), !stay, "{case:?}");
        }
    }
}

/// Another account in charge before the connection is read: no sign-in begins, and
/// nothing is said.
#[gpui_kit::test]
fn another_account_begins_no_sign_in(cx: &mut TestAppContext) {
    use crate::stores::accounts::tests::{account, list, two};

    let dashboard = cfg!(target_os = "macos").then_some("dashboardCookie");
    for kind in ["nativePkce"].into_iter().chain(dashboard) {
        let (daemon, stores, pane, vcx) = bench(cx);
        open_chat(&daemon, &stores, vcx);
        let mut used = in_use("quay");
        for c in &mut used.connections {
            c.desktop_auth_kind = kind.into();
        }
        daemon.returns::<methods::HermesConnectionsList>(used.clone());
        stores
            .hermes_admin
            .update(vcx, |a, cx| a.adopt_connections(used, cx));
        stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
        vcx.run_until_parked();
        let from = card(&pane, vcx);
        let reading = daemon.hold::<methods::HermesConnectionsList>();
        vcx.update(|_, cx| hermes_sign_in::again(&stores, Some(from), cx));
        vcx.run_until_parked();
        let other = list(vec![
            account("a", "Avery", false, true),
            account("b", "Blake", true, true),
        ]);
        stores.accounts.update(vcx, |a, cx| a.adopt(other, cx));
        vcx.run_until_parked();
        reading.release();
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::HermesSignIn>().is_empty(), "{kind}");
        assert!(
            daemon.calls::<methods::HermesDashboardStart>().is_empty(),
            "{kind}"
        );
        assert!(daemon.calls::<methods::TurnsRegenerate>().is_empty());
        assert_eq!(stores.toasts.read_with(vcx, |t, _| t.toasts.len()), 0);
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
        vcx.update(|_, cx| hermes_sign_in::again(&stores, Some(from), cx));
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
    vcx.update(|_, cx| hermes_sign_in::again(&stores, None, cx));
    vcx.run_until_parked();
    assert!(!kept_back(vcx));
    assert!(daemon.calls::<methods::TurnsRegenerate>().is_empty());
}

/// Signed in again elsewhere, a card sends at once; with another connection in use
/// by then it doesn't.
#[gpui_kit::test]
fn a_card_sends_at_once_where_somebody_is_signed_in(cx: &mut TestAppContext) {
    for (id, sent) in [("quay", 1), ("mill", 0)] {
        let (daemon, stores, pane, vcx) = bench(cx);
        open_chat(&daemon, &stores, vcx);
        let mut list = in_use(id);
        for c in &mut list.connections {
            c.desktop_signed_in = true;
        }
        daemon.returns::<methods::HermesConnectionsList>(list);
        // The daemon signs in to no connection but the one in use.
        daemon.on::<methods::HermesSignIn>(|_| {
            Err(conduit_daemon::protocol::error(
                "auth.sessionExpired",
                "another",
            ))
        });
        let _answering = daemon.hold::<methods::TurnsRegenerate>();
        let from = card(&pane, vcx);
        vcx.update(|_, cx| hermes_sign_in::again(&stores, Some(from), cx));
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::HermesSignIn>().len(),
            1 - sent,
            "{id}"
        );
        assert_eq!(
            daemon.calls::<methods::TurnsRegenerate>().len(),
            sent,
            "{id}"
        );
    }
}

/// A bot that can't be opened offers the sign-in, and a room is read again after
/// it.
#[gpui_kit::test]
fn a_bot_and_a_room_offer_the_sign_in(cx: &mut TestAppContext) {
    let (daemon, stores, _pane, vcx) = bench(cx);
    open_chat(&daemon, &stores, vcx);
    daemon.on::<methods::HermesSignIn>(|_| Ok(serde_json::json!({})));
    daemon.once::<methods::HermesRoomsWatch>(Err(signed_out()));
    daemon.once::<methods::HermesBotsOpen>(Err(signed_out()));
    let failed = |vcx: &VisualTestContext| {
        (stores.hermes_rooms).read_with(vcx, |h, _| h.room.as_ref().unwrap().failed)
    };
    stores
        .hermes_rooms
        .update(vcx, |h, cx| h.show(Some("room-1"), cx));
    vcx.run_until_parked();
    assert_eq!(
        failed(vcx),
        Some(crate::stores::hermes_rooms::Failure::SignedOut)
    );
    vcx.update(|_, cx| crate::views::hermes_rooms::open_bot(&stores, "fern", cx));
    vcx.run_until_parked();
    let offered = stores.toasts.read_with(vcx, |t, _| {
        assert_eq!(t.toasts.len(), 1);
        t.toasts[0].retry.clone().unwrap()
    });

    daemon.on::<methods::HermesRoomsWatch>(|_| {
        Ok(serde_json::json!({"roomId": "room-1", "loaded": true}))
    });
    vcx.update(|_, cx| (offered.0)(cx));
    vcx.run_until_parked();
    assert_eq!(daemon.calls::<methods::HermesSignIn>().len(), 1);
    assert_eq!(failed(vcx), None);
}

/// `/compress` that came to nothing is told under the chat's own connection.
#[gpui_kit::test]
fn a_failed_compress_is_told_under_its_own_connection(cx: &mut TestAppContext) {
    use crate::views::sheet::bench::{LEAVING, wrongly_told};
    let mut wrong = vec![];
    for leaving in LEAVING {
        let (daemon, stores, pane, vcx) = bench(cx);
        wrong.extend(wrongly_told(&daemon, &stores, leaving, vcx, |vcx| {
            let answer = daemon.hold::<methods::HermesContextCompact>();
            pane.update_in(vcx, |p, window, cx| {
                p.compress(CHAT.into(), String::new(), None, window, cx)
            });
            vcx.run_until_parked();
            assert_eq!(daemon.calls::<methods::HermesContextCompact>().len(), 1);
            answer
        }));
    }
    assert!(wrong.is_empty(), "{}", wrong.join("\n"));
}
