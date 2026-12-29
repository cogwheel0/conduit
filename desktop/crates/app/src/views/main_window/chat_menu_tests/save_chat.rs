//! Chat › Save Chat, as AppKit asks.

use super::*;
use crate::menus::appkit_enables;
use crate::stores::session::Route;

/// On in a temporary chat with messages, and off while another view has taken
/// the main one's place.
#[gpui_kit::test]
fn save_chat_is_on_only_while_its_chat_is_on_screen(cx: &mut TestAppContext) {
    use conduit_protocol::methods;
    let daemon = chats();
    daemon.on::<methods::ChatsGet>(|_| {
        Ok(serde_json::json!({"chat": {
            "temporary": true,
            "summary": {"id": "chat-a", "title": "Tide tables", "updatedAtMs": 2},
            "messages": [
                {"id": "u1", "role": "user", "content": "When is low tide?", "timestampMs": 1},
                {"id": "a1", "role": "assistant", "content": "At noon.", "timestampMs": 2},
            ],
        }}))
    });
    let (stores, main, vcx) = bench(&daemon, cx);
    vcx.cx.update(crate::register_actions);
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    let pane = main.read_with(vcx, |m, _| m.chat_pane.clone());
    assert!(pane.read_with(vcx, |p, cx| p.can_save_temporary(cx)));
    for (route, on) in [
        (Route::Main, true),
        (Route::ConnectionIssue, false),
        (Route::Main, true),
    ] {
        stores
            .session
            .update(vcx, |s, cx| s.preview_route(Some(route), cx));
        redraw(vcx);
        assert_eq!(appkit_enables(vcx, &SaveTemporaryChat), on, "{route:?}");
    }
}
