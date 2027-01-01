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

/// Mark as Unread on the Hermes chat that is open: its row, the list's
/// selection, shows the dot and says "Unread", until the chat is opened again.
#[gpui_kit::test]
fn the_open_hermes_chat_marked_unread_shows_it_on_its_selected_row(cx: &mut TestAppContext) {
    use crate::stores::connection::ConnectionEvent;
    use crate::views::hermes_sessions::{self, HermesCommand};
    use conduit_components::views::sidebar::{RowMark, chat_row_label, row_mark};
    use conduit_protocol::{Event, HermesChanged, HermesSessionRef, HermesSessions, methods};
    let listed = |unread: bool| -> HermesSessions {
        serde_json::from_value(serde_json::json!({"sessions": [{
            "id": "s1", "chatId": "local:hermes_s1", "title": "Ferry times", "unread": unread,
        }]}))
        .unwrap()
    };
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::HermesSessionsUpdate>(listed(true));
    let (stores, view, vcx) = bench_on(daemon.clone(), cx);
    let item = AreaItem::HermesSession("s1".into());
    daemon.returns::<methods::HermesSessions>(listed(false));
    (stores.areas).update(vcx, |a, cx| a.set_wanted(&[Area::Hermes], cx));
    (stores.navigation).update(vcx, |n, cx| n.open_item(item.clone(), cx));
    vcx.run_until_parked();
    let shows = |vcx: &mut VisualTestContext| {
        view.update(vcx, |s, cx| {
            s.selected_row = s.selection(cx);
            let session = s.stores.areas.read(cx).hermes_session("s1").cloned();
            let (row, state) = s.hermes_row_model(&session.unwrap(), &Local::now(), cx);
            assert!(state.selected, "the open chat's row is not the selection");
            (row_mark(&row, state), chat_row_label(&row, state))
        })
    };
    assert_eq!(shows(vcx), (RowMark::None, "Ferry times".to_string()));

    let s1 = HermesSessionRef {
        id: "s1".into(),
        connection: None,
    };
    let held = daemon.hold::<methods::HermesSessionsUpdate>();
    vcx.update(|window, cx| {
        hermes_sessions::run(&stores, &s1, HermesCommand::MarkUnread, window, cx)
    });
    vcx.run_until_parked();
    // While Hermes is asked, the daemon tells of its list, which has the mark.
    daemon.returns::<methods::HermesSessions>(listed(true));
    stores.connection.update(vcx, |_, cx| {
        let event = Event::HermesChanged(HermesChanged { connection: None });
        cx.emit(ConnectionEvent::Daemon(Box::new(event)))
    });
    vcx.run_until_parked();
    let marked = (RowMark::Unread, "Ferry times, Unread".to_string());
    assert_eq!(shows(vcx), marked, "it waited for the answer");
    held.release();
    vcx.run_until_parked();
    assert_eq!(shows(vcx), marked);

    daemon.returns::<methods::HermesSessionsUpdate>(listed(false));
    view.update(vcx, |s, cx| s.open_hermes_item(item, cx));
    vcx.run_until_parked();
    assert_eq!(shows(vcx), (RowMark::None, "Ferry times".to_string()));
}

/// Ordering: the open Hermes chat is marked twice before Hermes answers, and the first
/// mark is refused, before or after the second is kept. The second stands. With both
/// refused it is as it was.
#[gpui_kit::test]
fn a_refused_mark_leaves_a_later_one_of_the_open_hermes_chat(cx: &mut TestAppContext) {
    use crate::views::hermes_sessions::{self, HermesCommand};
    use conduit_protocol::{HermesSessionRef, HermesSessions, methods};
    let listed: HermesSessions = serde_json::from_value(serde_json::json!({"sessions": [{
        "id": "s1", "chatId": "local:hermes_s1", "title": "Ferry times", "unread": true,
    }]}))
    .unwrap();
    let daemon = FakeDaemon::new();
    let (stores, view, vcx) = bench_on(daemon.clone(), cx);
    let refused = || {
        Err(conduit_daemon::protocol::error(
            "rpc.serverError",
            "refused",
        ))
    };
    for (first, second_kept, refusal_last, dot) in [
        (HermesCommand::MarkUnread, true, false, true),
        (HermesCommand::MarkUnread, true, true, true),
        (HermesCommand::MarkRead, true, true, true),
        (HermesCommand::MarkRead, false, false, false),
    ] {
        let case = format!("{first:?}, kept {second_kept}, refusal last {refusal_last}");
        (stores.navigation).update(vcx, |n, cx| n.new_chat(false, cx));
        (stores.navigation).update(vcx, |n, cx| {
            n.open_item(AreaItem::HermesSession("s1".into()), cx)
        });
        vcx.run_until_parked();
        daemon.once::<methods::HermesSessionsUpdate>(refused());
        daemon.once::<methods::HermesSessionsUpdate>(match second_kept {
            true => Ok(listed.clone()),
            false => refused(),
        });
        let held = daemon.hold::<methods::HermesSessionsUpdate>();
        for command in [first, HermesCommand::MarkUnread] {
            let s1 = HermesSessionRef {
                id: "s1".into(),
                connection: None,
            };
            vcx.update(|window, cx| hermes_sessions::run(&stores, &s1, command, window, cx));
            vcx.run_until_parked();
        }
        let shows = |vcx: &mut VisualTestContext| {
            view.read_with(vcx, |s, cx| s.hermes_shows_unread(&listed.sessions[0], cx))
        };
        assert!(shows(vcx), "{case}: at the press");
        if refusal_last {
            held.release_newest();
            vcx.run_until_parked();
        }
        held.release();
        vcx.run_until_parked();
        assert_eq!(shows(vcx), dot, "{case}");
    }
}

/// Ordering: the open chat, marked unread, is marked read, then Mark All as Read is
/// pressed, and Hermes refuses both: its dot is back.
#[gpui_kit::test]
fn a_mark_and_mark_all_refused_bring_the_open_chats_dot_back(cx: &mut TestAppContext) {
    use crate::views::hermes_sessions::{self, HermesCommand};
    use conduit_protocol::{HermesSessionRef, HermesSessions, methods};
    let daemon = FakeDaemon::new();
    let (stores, _, vcx) = bench_on(daemon.clone(), cx);
    daemon.returns::<methods::HermesSessionsUpdate>(HermesSessions::default());
    let run = |command, vcx: &mut VisualTestContext| {
        let s1 = HermesSessionRef {
            id: "s1".into(),
            connection: None,
        };
        vcx.update(|window, cx| hermes_sessions::run(&stores, &s1, command, window, cx));
        vcx.run_until_parked();
    };
    let marked = |vcx: &mut VisualTestContext| {
        (stores.areas).read_with(vcx, |a, _| a.hermes_unread_while_open("s1"))
    };
    run(HermesCommand::MarkUnread, vcx);
    assert!(marked(vcx));

    let refused = || {
        Err(conduit_daemon::protocol::error(
            "rpc.serverError",
            "refused",
        ))
    };
    daemon.once::<methods::HermesSessionsUpdate>(refused());
    let one = daemon.hold::<methods::HermesSessionsUpdate>();
    daemon.once::<methods::HermesMarkAllRead>(Err(conduit_daemon::protocol::error(
        "rpc.serverError",
        "refused",
    )));
    let all = daemon.hold::<methods::HermesMarkAllRead>();
    run(HermesCommand::MarkRead, vcx);
    let _asked = (stores.areas).update(vcx, |a, cx| a.mark_all_hermes_read(cx));
    vcx.run_until_parked();
    assert!(!marked(vcx));
    all.release();
    vcx.run_until_parked();
    assert!(!marked(vcx), "the mark still out went with the refused one");
    one.release();
    vcx.run_until_parked();
    assert!(marked(vcx), "its dot is gone for good");
}
