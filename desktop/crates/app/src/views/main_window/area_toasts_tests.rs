//! What an area other than the chat says, drawn in the window it is said in.

use conduit_protocol::{NoticeLevel, methods};
use gpui_kit::{Entity, Modifiers, TestAppContext, VisualTestContext};
use serde_json::json;

use super::*;
use crate::stores::dictation::Notice;
use crate::stores::navigation::AreaItem;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::notes::pane::tests::bench::detail;
use crate::voice::InputOverride;

/// The main window on note `n1`.
fn note(cx: &mut TestAppContext) -> (Stores, Entity<MainWindow>, &mut VisualTestContext) {
    let (_, stores, view, vcx) = note_of("Ridge at dawn", cx);
    (stores, view, vcx)
}

fn note_of<'a>(
    text: &str,
    cx: &'a mut TestAppContext,
) -> (
    FakeDaemon,
    Stores,
    Entity<MainWindow>,
    &'a mut VisualTestContext,
) {
    let daemon = FakeDaemon::new();
    let text = text.to_string();
    daemon.returns::<methods::NotesList>(serde_json::from_value(json!({"notes": []})).unwrap());
    daemon.returns::<methods::NotesRecordings>(
        serde_json::from_value(json!({"noteId": "n1", "recordings": []})).unwrap(),
    );
    daemon.on::<methods::NotesGet>(move |_| {
        Ok(serde_json::to_value(conduit_protocol::NoteResult {
            note: Some(detail("n1", "main", &text)),
        })
        .unwrap())
    });
    let (stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    vcx.simulate_resize(gpui_kit::size(gpui_kit::px(1100.), gpui_kit::px(700.)));
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Note("n1".into()), cx));
    drawn(&view, vcx);
    // What the chat said meanwhile of a daemon that answers it nothing.
    stores.toasts.update(vcx, |t, _| t.toasts.clear());
    (daemon, stores, view, vcx)
}

/// Draws frames until a message has faded in and reached its place.
pub(super) fn drawn(view: &Entity<MainWindow>, vcx: &mut VisualTestContext) {
    for _ in 0..30 {
        frame_drawn(view, vcx);
    }
}

fn frame_drawn(view: &Entity<MainWindow>, vcx: &mut VisualTestContext) {
    view.update(vcx, |_, cx| cx.notify());
    vcx.run_until_parked();
    vcx.executor()
        .advance_clock(std::time::Duration::from_millis(20));
}

/// Record Audio with the microphone refused, on the note as the window
/// shows it: the message is drawn, and its button opens the settings.
#[gpui_kit::test]
fn a_notes_message_is_drawn_and_its_button_works(cx: &mut TestAppContext) {
    let (stores, view, vcx) = note(cx);
    let pane = view.read_with(vcx, |w, cx| {
        let notes = w.area_pane.read(cx).notes.read(cx);
        notes.note_pane().cloned().expect("a note shown")
    });
    pane.update(vcx, |p, cx| {
        p.record_input = Some(InputOverride::Denied);
        p.record_audio(cx);
    });
    drawn(&view, vcx);
    stores
        .toasts
        .read_with(vcx, |t, _| assert_eq!(t.toasts.len(), 1, "{:?}", t.toasts));
    assert!(vcx.debug_bounds("toast").is_some(), "said, and not drawn");
    let Some(url) = Notice::MicrophoneDenied.settings_url() else {
        return;
    };
    let button = vcx.debug_bounds("toast-action").expect("its button");
    vcx.simulate_click(button.center(), Modifiers::default());
    assert_eq!(vcx.opened_url().as_deref(), Some(url));
}

/// The chat draws its own: a message is never drawn twice, nor lost
/// between the chat and another area.
#[gpui_kit::test]
fn a_message_is_drawn_once_wherever_the_window_is(cx: &mut TestAppContext) {
    let (stores, view, vcx) = note(cx);
    stores.toasts.update(vcx, |t, cx| {
        t.show(conduit_protocol::NoticeLevel::Info, "Saved", cx)
    });
    drawn(&view, vcx);
    assert!(vcx.debug_bounds("toast").is_some(), "drawn on the note");
    stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
    drawn(&view, vcx);
    assert!(vcx.debug_bounds("toast").is_some(), "drawn on the chat");
}

/// The main window on a terminal's page, no message up.
fn terminal(cx: &mut TestAppContext) -> (Stores, Entity<MainWindow>, &mut VisualTestContext) {
    let (_, stores, view, vcx) = terminal_with_daemon(cx);
    (stores, view, vcx)
}

fn terminal_with_daemon(
    cx: &mut TestAppContext,
) -> (
    FakeDaemon,
    Stores,
    Entity<MainWindow>,
    &mut VisualTestContext,
) {
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::TerminalAttach>(
        serde_json::from_value(json!({
            "handle": "handle-avery", "cwd": "/", "supported": true, "portsOpenIn": "preview",
        }))
        .unwrap(),
    );
    let (stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    vcx.simulate_resize(gpui_kit::size(gpui_kit::px(1100.), gpui_kit::px(700.)));
    stores.navigation.update(vcx, |n, cx| {
        n.open_item(AreaItem::Terminal("box".into()), cx)
    });
    drawn(&view, vcx);
    stores.toasts.update(vcx, |t, _| t.toasts.clear());
    drawn(&view, vcx);
    (daemon, stores, view, vcx)
}

/// A message comes and goes over a terminal's bottom edge: its rows stay
/// what the shell was told, at every frame.
#[gpui_kit::test]
fn a_message_leaves_the_terminals_rows_alone(cx: &mut TestAppContext) {
    let (stores, view, vcx) = terminal(cx);
    let console = view.read_with(vcx, |w, cx| {
        let pane = w.area_pane.read(cx).shown_terminal(cx).expect("a terminal");
        pane.read(cx).console.clone()
    });
    let grid = |vcx: &mut VisualTestContext| console.read_with(vcx, |c, _| c.grid());
    let before = grid(vcx);
    assert_ne!(before, (80, 24), "the console was never fitted");
    let mut seen = std::collections::BTreeSet::new();
    stores.toasts.update(vcx, |t, cx| {
        t.show(conduit_protocol::NoticeLevel::Info, "Saved", cx)
    });
    for frame in 0..60 {
        if frame == 30 {
            assert!(vcx.debug_bounds("toast").is_some(), "never drawn");
            stores.toasts.update(vcx, |t, cx| {
                let id = t.toasts[0].id;
                t.dismiss(id, cx)
            });
        }
        frame_drawn(&view, vcx);
        seen.insert(grid(vcx));
    }
    assert!(vcx.debug_bounds("toast").is_none(), "never left");
    assert_eq!(seen.into_iter().collect::<Vec<_>>(), [before]);
}

/// Over a terminal the message lies on the console: a press on it, the X
/// included, is not the console's too.
#[gpui_kit::test]
fn a_press_on_a_message_does_not_reach_the_terminal(cx: &mut TestAppContext) {
    let (stores, view, vcx) = terminal(cx);
    stores.toasts.update(vcx, |t, cx| {
        t.show(conduit_protocol::NoticeLevel::Info, "Saved", cx)
    });
    drawn(&view, vcx);
    let toast = vcx.debug_bounds("toast").expect("the message");
    let blurred = |vcx: &mut VisualTestContext| {
        view.update_in(vcx, |_, window, cx| window.blur(cx));
        drawn(&view, vcx);
    };
    let focused = |vcx: &mut VisualTestContext| {
        view.update_in(vcx, |w, window, cx| {
            let pane = w.area_pane.read(cx).shown_terminal(cx).expect("a terminal");
            let console = pane.read(cx).console.clone();
            console.focus_handle(cx).contains_focused(window, cx)
        })
    };
    blurred(vcx);
    let beside = gpui_kit::point(toast.center().x, toast.top() - gpui_kit::px(30.));
    vcx.simulate_click(beside, Default::default());
    assert!(focused(vcx), "a press beside it is the console's");
    blurred(vcx);
    vcx.simulate_click(toast.center(), Default::default());
    assert!(!focused(vcx), "the press went through the message");
    // A press beside it that is let go over it.
    let pressed = |vcx: &mut VisualTestContext| {
        view.read_with(vcx, |w, cx| {
            let pane = w.area_pane.read(cx).shown_terminal(cx).expect("a terminal");
            pane.read(cx).console.read(cx).is_pressed()
        })
    };
    vcx.simulate_mouse_down(beside, gpui_kit::MouseButton::Left, Default::default());
    assert!(pressed(vcx));
    vcx.simulate_mouse_up(
        toast.center(),
        gpui_kit::MouseButton::Left,
        Default::default(),
    );
    assert!(!pressed(vcx), "the terminal never heard the release");
}

/// Over a terminal the message lies on the console, not on the ports under
/// it: the list, open or closed, stays in sight and takes its own clicks.
#[gpui_kit::test]
fn a_message_leaves_the_terminals_ports_free(cx: &mut TestAppContext) {
    let (daemon, stores, view, vcx) = terminal_with_daemon(cx);
    daemon.returns::<methods::TerminalPorts>(
        serde_json::from_value(json!({"ports": [{"port": 3000}, {"port": 5173}, {"port": 8080}]}))
            .unwrap(),
    );
    let pane = view.read_with(vcx, |w, cx| {
        w.area_pane.read(cx).shown_terminal(cx).expect("a terminal")
    });
    stores
        .toasts
        .update(vcx, |t, cx| t.show(NoticeLevel::Info, "Saved", cx));
    for open in [false, true, false, true] {
        if pane.read_with(vcx, |p, _| p.ports_open()) != open {
            pane.update(vcx, |p, cx| p.toggle_ports(cx));
        }
        drawn(&view, vcx);
        let toast = vcx.debug_bounds("toast").expect("the message");
        let ports = vcx.debug_bounds("terminal-ports").expect("the ports");
        assert!(
            toast.bottom() <= ports.top(),
            "open {open}: {toast:?} over {ports:?}"
        );
    }
    let (toast, ports) = (
        vcx.debug_bounds("toast").unwrap(),
        vcx.debug_bounds("terminal-ports").unwrap(),
    );
    let last_row = gpui_kit::point(toast.center().x, ports.bottom() - gpui_kit::px(20.));
    vcx.simulate_click(last_row, Default::default());
    vcx.run_until_parked();
    let opened = daemon.calls::<methods::TerminalPreviewPort>();
    assert_eq!(opened.len(), 1);
    assert_eq!(opened[0]["port"], 8080);
}

/// A message stands below a page, over nothing of it; only over a
/// terminal's console does it float.
#[gpui_kit::test]
fn a_message_floats_over_a_console_only(cx: &mut TestAppContext) {
    use crate::views::terminal::pane::Mode;
    let (stores, view, vcx) = terminal(cx);
    let pane = view.read_with(vcx, |w, cx| {
        w.area_pane.read(cx).shown_terminal(cx).expect("a terminal")
    });
    stores
        .toasts
        .update(vcx, |t, cx| t.show(NoticeLevel::Info, "Saved", cx));
    let box_page = || AreaItem::Terminal("box".into());
    for (item, mode, floats) in [
        (box_page(), Mode::Console, true),
        (box_page(), Mode::Files, false),
        (AreaItem::Note("n1".into()), Mode::Console, false),
    ] {
        let case = format!("{item:?}, {mode:?}");
        pane.update_in(vcx, |p, window, cx| p.set_mode(mode, window, cx));
        stores.navigation.update(vcx, |n, cx| n.open_item(item, cx));
        drawn(&view, vcx);
        let toast = vcx.debug_bounds("toast").expect("the message");
        let page = vcx.debug_bounds("area-page").expect("the page");
        assert_eq!(toast.top() < page.bottom(), floats, "{case}");
    }
}

/// The core is connected.
pub(super) fn connect(stores: &Stores, vcx: &mut VisualTestContext) {
    use conduit_daemon::rpc::{ConnectionState, Handshake};
    stores.connection.update(vcx, |c, _| {
        c.rpc = ConnectionState::Connected(Handshake {
            protocol_version: "1.0.0".into(),
            daemon_version: "0.1.0".into(),
            session_id: "s".into(),
            platform: "macos".into(),
            needs_onboarding: Some(false),
            response: None,
            raw: json!({}),
        })
    });
}

/// The server is "reachable" or "unreachable", drawn.
pub(super) fn server(
    how: &str,
    stores: &Stores,
    view: &Entity<MainWindow>,
    vcx: &mut VisualTestContext,
) {
    stores.session.update(vcx, |s, cx| {
        s.system_capabilities = Some(conduit_protocol::Capabilities {
            calendar: true,
            automations: true,
            scheduled_tasks: true,
            artifacts: true,
            workspace: true,
            ..Default::default()
        });
        s.server = serde_json::from_value(json!({
            "activeServerId": "a", "reachability": how, "maxSupportedVersion": "0.13.2",
        }))
        .ok();
        cx.notify();
    });
    drawn(view, vcx);
    stores.toasts.update(vcx, |t, _| t.toasts.clear());
    drawn(view, vcx);
}

/// The server goes away and comes back while the calendar is read: its controls and its
/// rows stay where they are, the notice lies over the page's end alone, and the last row
/// can be scrolled clear of it. A message stands below it.
#[gpui_kit::test]
fn an_offline_notice_moves_nothing_on_a_page(cx: &mut TestAppContext) {
    use gpui_kit::{Bounds, Pixels, px};

    let daemon = FakeDaemon::new();
    let items: Vec<_> = (0..30)
        .map(|n| {
            let at = json!({"year": 2026, "month": 11, "day": 12, "hour": 9, "minute": 0});
            json!({"key": format!("k{n}"), "kind": "event", "id": format!("k{n}"),
                "calendarId": "c", "title": format!("Tide {n}"), "start": at,
                "time": {"kind": "allDay"}})
        })
        .collect();
    let day = json!({"year": 2026, "month": 11, "day": 12, "hour": 0, "minute": 0});
    let agenda = json!({"available": true, "firstDay": day, "today": day,
        "days": [{"day": day, "items": items}]});
    daemon.on::<methods::CalendarAgenda>(move |_| Ok(agenda.clone()));
    let (stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    vcx.simulate_resize(gpui_kit::size(px(720.), px(600.)));
    connect(&stores, vcx);
    let server = |how: &str, vcx: &mut VisualTestContext| server(how, &stores, &view, vcx);
    server("reachable", vcx);
    stores
        .navigation
        .update(vcx, |n, cx| n.open_item(AreaItem::Calendar, cx));
    drawn(&view, vcx);
    let at = |what: &'static str, vcx: &mut VisualTestContext| -> Option<Bounds<Pixels>> {
        vcx.debug_bounds(what)
    };
    let places = |vcx: &mut VisualTestContext| {
        [
            "calendar-header",
            "calendar-row-1",
            "calendar-row-9",
            "area-page",
        ]
        .map(|what| at(what, vcx))
    };
    let before = places(vcx);
    assert!(before.iter().all(Option::is_some), "{before:?}");

    server("unreachable", vcx);
    let banner = at("banner", vcx).expect("the notice");
    let page = at("area-page", vcx).expect("the page");
    assert_eq!(places(vcx), before);
    assert!(banner.bottom() <= page.bottom() && banner.top() > page.center().y);

    let over = before[2].expect("a row").center();
    vcx.simulate_event(gpui_kit::ScrollEvent {
        position: over,
        delta: gpui_kit::ScrollDelta::Pixels(gpui_kit::point(px(0.), px(-100_000.))),
        ..Default::default()
    });
    drawn(&view, vcx);
    let last = at("calendar-row-30", vcx).expect("the last row");
    assert!(last.bottom() <= banner.top(), "{last:?} under {banner:?}");
    server("reachable", vcx);
    assert_eq!(
        at("calendar-row-30", vcx),
        Some(last),
        "it fell as the notice went"
    );

    server("unreachable", vcx);
    stores
        .toasts
        .update(vcx, |t, cx| t.show(NoticeLevel::Info, "Saved", cx));
    drawn(&view, vcx);
    let (toast, banner) = (at("toast", vcx).unwrap(), at("banner", vcx).unwrap());
    assert!(banner.bottom() <= toast.top(), "{banner:?} and {toast:?}");
}

/// A note whose change was refused, while the server is away: its card with Save as My Own
/// Note and Discard, and the notice above that. The text stays as either comes and goes, and
/// its end can be scrolled clear of both.
#[gpui_kit::test]
fn an_offline_notice_lies_above_a_notes_own_card(cx: &mut TestAppContext) {
    use gpui_kit::px;

    let text: Vec<_> = (0..80).map(|n| format!("Line {n} of the walk")).collect();
    let (daemon, stores, view, vcx) = note_of(&text.join("\n"), cx);
    connect(&stores, vcx);
    server("reachable", &stores, &view, vcx);
    let pane = view.read_with(vcx, |w, cx| {
        let notes = w.area_pane.read(cx).notes.read(cx);
        notes.note_pane().cloned().expect("a note shown")
    });
    let mut refused = conduit_daemon::protocol::error("notes.refused", "no right to edit");
    refused.args.insert("reason".into(), "readOnly".into());
    daemon.once::<methods::NotesSave>(Err(refused));
    let title = vcx.debug_bounds("note-title").expect("the title");

    // The notice, then the card under it.
    server("unreachable", &stores, &view, vcx);
    let alone = vcx.debug_bounds("banner").expect("the notice");
    pane.update(vcx, |p, cx| {
        p.editor.update(cx, |e, cx| e.insert_text("Cairn ", cx));
        p.save_now(cx);
    });
    drawn(&view, vcx);
    let card = vcx.debug_bounds("note-banner").expect("the card");
    let banner = vcx.debug_bounds("banner").expect("the notice");
    assert!(banner.bottom() <= card.top(), "{banner:?} over {card:?}");
    assert!(card.top() - banner.bottom() < px(24.), "far from {card:?}");
    assert_eq!(vcx.debug_bounds("note-title"), Some(title));

    vcx.simulate_event(gpui_kit::ScrollEvent {
        position: title.center(),
        delta: gpui_kit::ScrollDelta::Pixels(gpui_kit::point(px(0.), px(-100_000.))),
        ..Default::default()
    });
    drawn(&view, vcx);
    let end = vcx.debug_bounds("note-end").expect("the text's end");
    assert!(end.top() <= banner.top(), "{end:?} under {banner:?}");

    // Each goes: the text stays, and the notice comes down as the card is gone.
    server("reachable", &stores, &view, vcx);
    assert_eq!(vcx.debug_bounds("note-banner"), Some(card));
    server("unreachable", &stores, &view, vcx);
    pane.update(vcx, |p, cx| {
        p.refused = None;
        cx.notify();
    });
    drawn(&view, vcx);
    assert_eq!(vcx.debug_bounds("banner"), Some(alone));
    assert_eq!(vcx.debug_bounds("note-end"), Some(end));
}
