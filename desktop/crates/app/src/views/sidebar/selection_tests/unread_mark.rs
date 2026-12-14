//! Mark as Unread on the chat on screen (moved whole from `sidebar.rs`).

use super::*;

/// Mark as Unread on the chat on screen shows its mark, the dot and
/// VoiceOver's "Unread", whenever its row is not the list's selection,
/// until it is read again. A selected row draws no mark, as before.
#[gpui_kit::test]
fn a_chat_on_screen_marked_unread_shows_its_mark(cx: &mut TestAppContext) {
    use conduit_protocol::methods;
    let now = Local::now().timestamp_millis();
    let listed = |unread: bool| -> conduit_protocol::ChatList {
        serde_json::from_value(serde_json::json!({
            "chats": [
                {"id": "chat-a", "title": "Tide tables", "updatedAtMs": now, "unread": unread},
                {"id": "chat-b", "title": "Bread starter", "updatedAtMs": now - 1},
            ],
            "folders": [],
        }))
        .unwrap()
    };
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::ChatsList>(listed(false));
    daemon.returns::<methods::ChatsMarkUnread>(listed(true));
    let (stores, view, vcx) = bench_on(daemon, cx);
    stores.session.update(vcx, |s, cx| {
        s.system_capabilities = Some(conduit_protocol::Capabilities {
            channels: true,
            ..Default::default()
        });
        s.preview_route(Some(crate::stores::session::Route::Main), cx)
    });
    stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
    stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
    vcx.run_until_parked();
    let label = |vcx: &mut VisualTestContext| {
        view.read_with(vcx, |s, cx| {
            let chat = s.stores.chat_list.read(cx).find("chat-a").cloned().unwrap();
            let (row, state) = s.chat_row_model(&chat, 0, &Local::now(), cx);
            conduit_components::views::sidebar::chat_row_label(&row, state)
        })
    };

    view.update_in(vcx, |s, window, cx| {
        s.run("chat-a", ChatCommand::MarkUnread, window, cx)
    });
    vcx.run_until_parked();
    view.update_in(vcx, |s, window, cx| {
        s.go_to_area(Area::Channels, window, cx)
    });
    vcx.run_until_parked();
    let (marked, time) = (
        label(vcx),
        dates::stamp_in(
            now,
            &Local::now(),
            dates::Dated::ByHeading,
            &L10n::new("en"),
        )
        .1,
    );
    assert_eq!(
        marked,
        format!("Tide tables, {time}, Unread"),
        "the chat on screen marked unread showed no mark"
    );

    view.update_in(vcx, |s, window, cx| s.go_to_area(Area::Chats, window, cx));
    vcx.run_until_parked();
    assert_eq!(
        label(vcx),
        format!("Tide tables, {time}"),
        "the selected row drew a mark"
    );
}
