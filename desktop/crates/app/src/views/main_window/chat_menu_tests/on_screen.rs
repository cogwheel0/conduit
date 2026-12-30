//! Commands for what is on screen, as AppKit asks: Chat › Save Chat, Chat
//! Settings…, Tool Settings… and Start Voice Call, and View › Show or Hide Side
//! Pane.

use super::*;
use crate::actions::ToggleSidePane;
use crate::menus::appkit_enables;
use crate::stores::navigation::WorkspaceSection;
use crate::stores::session::Route;

/// All are on in a temporary chat with messages. They are off while an area, or
/// a status screen, has taken its place, and leave what they would act on as it
/// is. Only a call that is on can be ended from anywhere.
#[gpui_kit::test]
fn a_chats_commands_are_on_only_while_the_chat_is_on_screen(cx: &mut TestAppContext) {
    use conduit_protocol::{Capabilities, methods};
    let daemon = chats();
    offer_everything(&daemon);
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
    let (stores, main, vcx) = bench_on_a_chat(&daemon, cx);
    stores.session.update(vcx, |s, cx| {
        s.system_capabilities = Some(Capabilities {
            notes: true,
            artifacts: true,
            channels: true,
            terminal: true,
            workspace: true,
            workspace_models: true,
            calendar: true,
            scheduled_tasks: true,
            ..Default::default()
        });
        cx.notify();
    });
    let pane = main.read_with(vcx, |m, _| m.chat_pane.clone());
    list_models_online(&pane, vcx);
    let layout = main.read_with(vcx, |m, _| m.layout.clone());
    let chat = || Selection::Chat("chat-a".into());
    let area = Selection::Area;
    for (shown, route, on) in [
        (chat(), Route::Main, true),
        (area(AreaItem::AllNotes), Route::Main, false),
        (area(AreaItem::Artifacts), Route::Main, false),
        (area(AreaItem::Channel("tides".into())), Route::Main, false),
        (area(AreaItem::TerminalServers), Route::Main, false),
        (
            area(AreaItem::Workspace(WorkspaceSection::Models)),
            Route::Main,
            false,
        ),
        (area(AreaItem::Calendar), Route::Main, false),
        (area(AreaItem::Automations), Route::Main, false),
        (chat(), Route::ConnectionIssue, false),
        (chat(), Route::Main, true),
    ] {
        stores.navigation.update(vcx, |n, cx| match shown.clone() {
            Selection::Area(item) => n.open_item(item, cx),
            _ => n.open("chat-a", cx),
        });
        stores
            .session
            .update(vcx, |s, cx| s.preview_route(Some(route), cx));
        redraw(vcx);
        let at = format!("{shown:?}, {route:?}");
        assert_eq!(
            stores
                .navigation
                .read_with(vcx, |n, _| n.selection().clone()),
            shown
        );
        assert_eq!(appkit_enables(vcx, &SaveTemporaryChat), on, "Save: {at}");
        for (name, action) in [
            ("Chat Settings", &ChatSettings as &dyn Action),
            ("Tool Settings", &ToolSettings),
            ("Start Voice Call", &VoiceCall),
        ] {
            assert_eq!(appkit_enables(vcx, action), on, "{name}: {at}");
        }
        let pane_on = on && cfg!(target_os = "macos");
        assert_eq!(appkit_enables(vcx, &ToggleSidePane), pane_on, "Pane: {at}");
        let open =
            |vcx: &mut VisualTestContext| layout.read_with(vcx, |l, _| l.state.side_pane_open);
        let before = open(vcx);
        vcx.dispatch_action(ToggleSidePane);
        vcx.run_until_parked();
        assert_eq!(open(vcx) != before, pane_on, "⌥⌘0: {at}");
    }

    daemon.returns::<methods::CallsStart>(
        serde_json::from_value(serde_json::json!({"phase": "starting", "call": 1})).unwrap(),
    );
    vcx.dispatch_action(VoiceCall);
    vcx.run_until_parked();
    assert!(stores.call.read_with(vcx, |c, _| c.is_active()));
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
    redraw(vcx);
    assert!(appkit_enables(vcx, &VoiceCall), "End Voice Call over Notes");
}

/// The demo's chats are stored nowhere: neither their row's menu nor the Chat menu
/// offers to change one.
#[gpui_kit::test]
fn the_demos_chats_offer_no_change(cx: &mut TestAppContext) {
    let daemon = chats();
    let (stores, main, vcx) = bench(&daemon, cx);
    stores.navigation.update(vcx, |n, cx| n.open("chat-c", cx));
    let changes: [(&str, Box<dyn Action>); 3] = [
        ("Rename…", Box::new(RenameChat)),
        ("Pin", Box::new(TogglePinChat)),
        ("Archive", Box::new(ArchiveChat)),
    ];
    for demo in [false, true] {
        stores.session.update(vcx, |s, cx| {
            let auth = serde_json::json!({"phase": "unauthenticated", "isReviewerMode": demo});
            s.auth = Some(serde_json::from_value(auth).unwrap());
            cx.notify();
        });
        vcx.run_until_parked();
        for (name, action) in &changes {
            assert_eq!(available(vcx, action.as_ref()), !demo, "{name}");
        }
        let row = main.read_with(vcx, |m, cx| {
            let chat = stores.chat_list.read(cx).find("chat-c").cloned().unwrap();
            m.sidebar.read(cx).menu_items(&chat, cx).len()
        });
        assert_eq!(row == 0, demo, "{row}");
    }
}
