//! A picture that couldn't be loaded is asked for again.

use super::*;
use conduit_daemon::http::HttpClient;

use crate::stores::connection::ConnectionEvent;
use crate::stores::files::{self, ASKED, FileAccess};
use crate::stores::held_pictures;
use crate::stores::session::SessionEvent;

/// Once as its chat opens and once when the server or the network is back, but
/// never while it only stands there; and a picture that was loaded isn't.
#[gpui_kit::test]
fn a_failed_picture_is_asked_for_as_its_chat_opens_and_the_server_is_back(cx: &mut TestAppContext) {
    let (daemon, stores, _pane, vcx) = bench(cx);
    vcx.update(|_, cx| files::wire(&stores, cx));
    let access = |port: u16, http: Option<HttpClient>, vcx: &mut VisualTestContext| {
        vcx.update(|_, cx| {
            cx.set_global(FileAccess {
                http,
                port: Some(port),
                ..Default::default()
            })
        })
    };
    let open = |id: &str, file: serde_json::Value, vcx: &mut VisualTestContext| {
        daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
            {"id": "u1", "role": "user", "content": "What is this?", "timestampMs": 1, "files": [file]}
        ])));
        stores.navigation.update(vcx, |n, cx| n.open(id, cx));
    };
    // What was asked for since the last look, some frames later.
    let asked = |vcx: &mut VisualTestContext| {
        for _ in 0..4 {
            vcx.run_until_parked();
            vcx.update(|window, _| window.refresh());
        }
        vcx.run_until_parked();
        ASKED.take()
    };
    ASKED.take();

    // One this window has itself, which needs no server.
    let mut png = std::io::Cursor::new(vec![]);
    image::DynamicImage::ImageRgb8(image::RgbImage::new(4, 4))
        .write_to(&mut png, image::ImageFormat::Png)
        .unwrap();
    let bytes = std::sync::Arc::new(png.into_inner());
    let other = std::sync::Arc::new(bytes.to_vec());
    let held = held_pictures::named(&bytes);
    let loaded = serde_json::json!({"name": "pier.png", "image": true, "inChat": held});
    access(1, Some(HttpClient::new(1, "token")), vcx);
    open("chat-a", loaded.clone(), vcx);
    assert_eq!(asked(vcx).len(), 1, "the loaded one");

    // The server is away.
    access(1, None, vcx);
    let away = serde_json::json!({"id": "lamp", "name": "lamp.png", "image": true});
    open("chat-b", away.clone(), vcx);
    assert_eq!(asked(vcx), ["lamp"]);
    assert!(asked(vcx).is_empty(), "while it stands there");
    stores
        .session
        .update(vcx, |_, cx| cx.emit(SessionEvent::ServerBack));
    assert_eq!(asked(vcx), ["lamp"], "the server is back");
    stores
        .connection
        .update(vcx, |_, cx| cx.emit(ConnectionEvent::Reachable));
    assert_eq!(asked(vcx), ["lamp"], "the network is back");

    open("chat-a", loaded, vcx);
    assert!(asked(vcx).is_empty(), "the loaded one again");
    open("chat-b", away.clone(), vcx);
    assert_eq!(asked(vcx), ["lamp"], "its chat opened again");

    // The pane keeps the chat while another area shows.
    let notes = crate::stores::navigation::AreaItem::AllNotes;
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(notes.clone(), cx));
    asked(vcx);
    open("chat-b", away.clone(), vcx);
    assert_eq!(asked(vcx), ["lamp"], "back from Notes");
    open("chat-b", away, vcx);
    assert!(asked(vcx).is_empty(), "the chat already shown");

    // It fails, and loads from the daemon that took the last one's place.
    let quay = held_pictures::named(&other);
    let quay = serde_json::json!({"name": "quay.png", "image": true, "inChat": quay});
    open("chat-c", quay, vcx);
    assert_eq!(asked(vcx).len(), 1);
    access(2, Some(HttpClient::new(1, "token")), vcx);
    assert_eq!(asked(vcx).len(), 1, "the new daemon");
    stores
        .session
        .update(vcx, |_, cx| cx.emit(SessionEvent::ServerBack));
    assert!(asked(vcx).is_empty(), "loaded since");
}

/// The server was away for a moment, which only the message noticed: it waited,
/// went out by itself and was answered, as the services tell it (their test holds
/// them to the same file). Once, not at each read of the chat.
#[gpui_kit::test]
fn a_failed_picture_is_asked_for_once_a_message_that_waited_is_answered(cx: &mut TestAppContext) {
    let told = crate::shared_cases::file("waited_answer.json");
    let (daemon, stores, pane, vcx) = bench(cx);
    vcx.update(|_, cx| {
        cx.set_global(FileAccess {
            port: Some(1),
            ..Default::default()
        })
    });
    let reads = |state: &serde_json::Value| {
        let mut answer = serde_json::json!({"id": "answer", "role": "assistant", "timestampMs": 2});
        let fields = state.as_object().unwrap().clone();
        answer.as_object_mut().unwrap().extend(fields);
        daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
            {"id": "u1", "role": "user", "content": "What is this?", "timestampMs": 1,
                "files": [{"id": "lamp", "name": "lamp.png", "image": true}]},
            answer,
        ])));
    };
    let hear = |name: &str, payload: serde_json::Value, vcx: &mut VisualTestContext| {
        let event = conduit_protocol::Event::decode(name, payload).unwrap();
        stores.connection.update(vcx, |_, cx| {
            cx.emit(ConnectionEvent::Daemon(Box::new(event)))
        });
    };
    let asked = |vcx: &mut VisualTestContext| {
        for _ in 0..4 {
            vcx.run_until_parked();
            vcx.update(|window, _| window.refresh());
        }
        vcx.run_until_parked();
        ASKED.take()
    };
    let changed = || serde_json::json!({"chatId": "chat-a"});
    ASKED.take();

    reads(&told["waits"]);
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    assert_eq!(asked(vcx), ["lamp"]);
    let waits = |vcx: &mut VisualTestContext| {
        pane.read_with(vcx, |p, cx| {
            let chat = p.chat.as_ref().unwrap();
            chat.store.read(cx).answer_queued()
        })
    };
    assert!(waits(vcx), "the answer doesn't wait");
    hear("chats.changed", changed(), vcx);
    assert!(asked(vcx).is_empty(), "while it waits");

    reads(&told["answered"]);
    for event in told["heard"].as_array().unwrap() {
        hear(
            event["event"].as_str().unwrap(),
            event["payload"].clone(),
            vcx,
        );
        vcx.run_until_parked();
    }
    assert_eq!(asked(vcx), ["lamp"], "it is answered");
    assert!(!waits(vcx));
    hear("chats.changed", changed(), vcx);
    assert!(asked(vcx).is_empty(), "a later read");

    // Answered without a word, or refused.
    let calls = serde_json::json!([{"kind": "toolCalls", "calls": []}]);
    let error = serde_json::json!([{"kind": "error", "error": "No such model."}]);
    let chart = serde_json::json!([{"id": "chart", "name": "chart.csv"}]);
    for (what, field, value, again) in [
        ("a file alone", "files", chart, true),
        ("a tool alone", "blocks", calls, true),
        ("an error alone", "blocks", error, false),
    ] {
        reads(&told["waits"]);
        hear("chats.changed", changed(), vcx);
        assert!(asked(vcx).is_empty(), "{what}: while it waits");
        assert!(waits(vcx), "{what}: the answer doesn't wait");
        reads(&serde_json::json!({"content": "", field: value}));
        hear("chats.changed", changed(), vcx);
        assert_eq!(asked(vcx).len(), usize::from(again), "{what}");
        assert!(!waits(vcx), "{what}");
    }
}
