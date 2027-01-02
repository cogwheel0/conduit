//! How the crate is used. Tests of their own and not doc tests: for those Cargo compiles the
//! crate a second time, with other features of its dependencies.

use conduit_protocol::{ChatRef, Event, EventEnvelope, Request, Response, methods};

#[test]
fn calling_a_method() {
    // The method's type fixes the name, the params and the result.
    let request = Request::call::<methods::ChatsGet>(7, &ChatRef { id: "c1".into() }).unwrap();
    assert_eq!(request.method, "chats.get");

    // The reply decodes as that method's result, or as the daemon's error.
    let frame = r#"{"jsonrpc":"2.0","id":7,"result":{"chat":null}}"#;
    let response: Response = serde_json::from_str(frame).unwrap();
    let result = response.into_result::<methods::ChatsGet>().unwrap();
    assert_eq!(result.chat, None);
}

#[test]
fn handling_an_event() {
    let frame = r#"{"event":"turn.delta","seq":3,"scope":"c1",
        "payload":{"chatId":"c1","messageId":"m1","text":"Hel"}}"#;
    let envelope: EventEnvelope = serde_json::from_str(frame).unwrap();
    match Event::try_from(envelope).unwrap() {
        Event::TurnDelta(delta) => assert_eq!(delta.text, "Hel"),
        other => panic!("{other:?}"),
    }
}
