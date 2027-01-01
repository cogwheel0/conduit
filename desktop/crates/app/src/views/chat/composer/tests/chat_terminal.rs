//! The terminal each saved chat has of its own, in the + menu of its window.

use conduit_protocol::{ChatTerminal, TerminalServerDto, TerminalServers, methods};

use super::*;
use crate::stores::composer::DraftKey;

fn terminal(id: &str, name: &str) -> TerminalServerDto {
    TerminalServerDto {
        id: id.into(),
        name: name.into(),
        kind: "system".into(),
        requires_saved_chat: false,
        device: false,
        page_only: false,
    }
}

/// The terminals that the menu ticks.
fn ticked(view: &Entity<ChatComposer>, cx: &mut VisualTestContext) -> Vec<String> {
    let rows = cx.update(|window, cx| view.read(cx).plus_rows(window, cx));
    (rows.into_iter())
        .filter_map(|row| match row {
            PlusRow::Item {
                label,
                checked: Some(true),
                action: ComposerMenu::Terminal(_),
                ..
            } => Some(label.to_string()),
            _ => None,
        })
        .collect()
}

/// A daemon where each saved chat has a terminal: `chat-loom` is on the loom, and
/// any other says nothing. A pick is kept as the daemon keeps it, unless `refuses`.
fn daemon(refuses: bool) -> FakeDaemon {
    daemon_on(refuses).0
}

/// [`daemon`], and what `chat-loom` is on.
fn daemon_on(refuses: bool) -> (FakeDaemon, std::sync::Arc<std::sync::Mutex<Option<String>>>) {
    let daemon = FakeDaemon::new();
    let on: std::sync::Arc<std::sync::Mutex<Option<String>>> =
        std::sync::Arc::new(std::sync::Mutex::new(Some("loom".into())));
    let now = on.clone();
    let kept = on.clone();
    daemon.on::<methods::ComposerOptions>(move |query| {
        let own = (query["chatId"] == "chat-loom").then(|| ChatTerminal {
            id: now.lock().unwrap().clone(),
        });
        Ok(serde_json::to_value(ComposerOptions {
            context: true,
            chat_terminal: own,
            ..Default::default()
        })
        .unwrap())
    });
    daemon.on::<methods::TerminalSelect>(move |params| {
        if refuses {
            return Err(conduit_daemon::protocol::error("x", "no"));
        }
        *on.lock().unwrap() = params["serverId"].as_str().map(String::from);
        Ok(serde_json::to_value(TerminalServers::default()).unwrap())
    });
    (daemon, kept)
}

fn opened<'a>(
    daemon: &FakeDaemon,
    chat: Option<&str>,
    cx: &'a mut TestAppContext,
) -> (Entity<ChatComposer>, &'a mut VisualTestContext) {
    let temp = crate::temp_dir_for_test();
    cx.update(|cx| {
        let stores = crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx);
        stores.areas.update(cx, |areas, _| {
            areas.terminals = Some(vec![
                terminal("loom", "Loom room"),
                terminal("quay", "Quay"),
            ]);
            areas.terminal_selected = Some("quay".into());
        });
        crate::install_state_for_test(stores, cx);
    });
    let (view, cx, _) = composer_on(daemon.clone(), cx);
    let store = view.read_with(cx, |c, _| c.composer.clone());
    store.update(cx, |s, cx| {
        let key = DraftKey {
            chat_id: chat.map(String::from),
            folder_id: None,
        };
        s.switch_draft(Some(key), "", cx);
        s.refresh_options(cx);
    });
    cx.run_until_parked();
    (view, cx)
}

fn press(view: &Entity<ChatComposer>, id: &str, cx: &mut VisualTestContext) {
    view.update_in(cx, |c, window, cx| {
        c.on_menu(&ComposerMenu::Terminal(id.into()), window, cx)
    });
}

fn for_all(cx: &mut VisualTestContext) -> Option<String> {
    cx.update(|_, cx| {
        let stores = &cx.global::<crate::AppState>().stores;
        stores.areas.read(cx).terminal_selected.clone()
    })
}

/// A chat with its own ticks that one, and a press there changes that chat alone: at
/// once, and for as long as the daemon takes it.
#[gpui_kit::test]
fn a_chat_ticks_its_own_terminal_and_a_press_is_that_chats_alone(cx: &mut TestAppContext) {
    for refuses in [false, true] {
        let daemon = daemon(refuses);
        let (view, cx) = opened(&daemon, Some("chat-loom"), cx);
        assert_eq!(ticked(&view, cx), ["Loom room"]);

        press(&view, "quay", cx);
        assert_eq!(ticked(&view, cx), ["Quay"], "before any answer");
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::TerminalSelect>(),
            [serde_json::json!({"serverId": "quay", "scopeId": "chat-loom"})]
        );
        let after = if refuses { "Loom room" } else { "Quay" };
        assert_eq!(ticked(&view, cx), [after]);
        assert_eq!(for_all(cx).as_deref(), Some("quay"));

        // Pressed again it is off, and the one for all does not step in.
        press(&view, if refuses { "loom" } else { "quay" }, cx);
        assert!(ticked(&view, cx).is_empty());
        cx.run_until_parked();
        assert_eq!(ticked(&view, cx).is_empty(), !refuses);
        assert_eq!(for_all(cx).as_deref(), Some("quay"));
    }
}

/// A new chat, and one on a server that keeps none with its chats, go by the one for
/// all.
#[gpui_kit::test]
fn a_chat_without_its_own_goes_by_the_one_for_all(cx: &mut TestAppContext) {
    for chat in [None, Some("chat-plain")] {
        let daemon = daemon(false);
        let (view, cx) = opened(&daemon, chat, cx);
        assert_eq!(ticked(&view, cx), ["Quay"]);
        press(&view, "loom", cx);
        assert_eq!(ticked(&view, cx), ["Loom room"]);
        assert_eq!(for_all(cx).as_deref(), Some("loom"));
    }
}

/// One that the chat was put on elsewhere is ticked when the daemon says that the
/// chat changed.
#[gpui_kit::test]
fn a_terminal_chosen_elsewhere_is_ticked_when_its_chat_changed(cx: &mut TestAppContext) {
    let daemon = daemon(false);
    let (view, cx) = opened(&daemon, Some("chat-loom"), cx);
    daemon.on::<methods::ComposerOptions>(|_| {
        Ok(serde_json::to_value(ComposerOptions {
            context: true,
            chat_terminal: Some(ChatTerminal {
                id: Some("quay".into()),
            }),
            ..Default::default()
        })
        .unwrap())
    });
    let store = view.read_with(cx, |c, _| c.composer.clone());
    for (changed, terminal) in [("another", "Loom room"), ("chat-loom", "Quay")] {
        store.update(cx, |s, cx| s.chats_changed(Some(changed), cx));
        let lists = daemon.calls::<methods::ModelsList>().len();
        cx.run_until_parked();
        assert_eq!(ticked(&view, cx), [terminal], "{changed}");
        // The coding agents are another terminal's.
        let asked = daemon.calls::<methods::ModelsList>().len() > lists;
        assert_eq!(asked, changed == "chat-loom", "{changed}");
    }
}

/// Options that were asked for before a pick say where the chat was: the pick stays
/// ticked, and a second press goes by it.
#[gpui_kit::test]
fn options_from_before_a_pick_do_not_untick_it(cx: &mut TestAppContext) {
    let daemon = daemon(false);
    let (view, cx) = opened(&daemon, Some("chat-loom"), cx);
    let options = daemon.hold::<methods::ComposerOptions>();
    let store = view.read_with(cx, |c, _| c.composer.clone());
    store.update(cx, |s, cx| s.refresh_options(cx));
    cx.run_until_parked();
    let select = daemon.hold::<methods::TerminalSelect>();
    press(&view, "quay", cx);
    options.release();
    cx.run_until_parked();
    assert_eq!(ticked(&view, cx), ["Quay"]);
    press(&view, "quay", cx);
    assert!(ticked(&view, cx).is_empty());
    select.release();
    cx.run_until_parked();
    assert!(ticked(&view, cx).is_empty());
}

/// Quick Ask keeps no draft: it goes by the chat that its first message made.
#[gpui_kit::test]
fn quick_ask_picks_for_the_chat_it_follows(cx: &mut TestAppContext) {
    let daemon = daemon(false);
    let (view, cx) = opened(&daemon, None, cx);
    let store = view.read_with(cx, |c, _| c.composer.clone());
    store.update(cx, |s, cx| {
        s.switch_draft(None, "", cx);
        s.follow_chat(Some("chat-loom".into()), cx);
        s.refresh_options(cx);
    });
    cx.run_until_parked();
    assert_eq!(ticked(&view, cx), ["Loom room"]);
    press(&view, "quay", cx);
    cx.run_until_parked();
    assert_eq!(ticked(&view, cx), ["Quay"]);
    press(&view, "quay", cx);
    cx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::TerminalSelect>(),
        [
            serde_json::json!({"serverId": "quay", "scopeId": "chat-loom"}),
            serde_json::json!({"scopeId": "chat-loom"}),
        ]
    );
    assert_eq!(for_all(cx).as_deref(), Some("quay"));
}

/// Taken, and only the list after it could not be read: nothing says that it failed.
#[gpui_kit::test]
fn a_pick_that_was_taken_is_no_failure(cx: &mut TestAppContext) {
    for taken in [true, false] {
        let (daemon, on) = daemon_on(false);
        let (view, cx) = opened(&daemon, Some("chat-loom"), cx);
        daemon.on::<methods::TerminalSelect>(move |_| {
            let mut error = conduit_daemon::protocol::error("x", "no");
            if taken {
                *on.lock().unwrap() = Some("quay".into());
                error.args.insert("selectedId".into(), "quay".into());
            }
            Err(error)
        });
        press(&view, "quay", cx);
        cx.run_until_parked();
        let said = cx.update(|_, cx| {
            let toasts = &cx.global::<crate::AppState>().stores.toasts;
            toasts.read(cx).toasts.len()
        });
        assert_eq!(said, usize::from(!taken));
        assert_eq!(
            ticked(&view, cx),
            [if taken { "Quay" } else { "Loom room" }]
        );
    }
}
