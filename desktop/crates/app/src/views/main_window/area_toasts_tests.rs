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
    let daemon = FakeDaemon::new();
    daemon.returns::<methods::NotesList>(serde_json::from_value(json!({"notes": []})).unwrap());
    daemon.returns::<methods::NotesRecordings>(
        serde_json::from_value(json!({"noteId": "n1", "recordings": []})).unwrap(),
    );
    daemon.on::<methods::NotesGet>(|_| {
        Ok(serde_json::to_value(conduit_protocol::NoteResult {
            note: Some(detail("n1", "main", "Ridge at dawn")),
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
    (stores, view, vcx)
}

/// Draws frames until a message has faded in and reached its place.
fn drawn(view: &Entity<MainWindow>, vcx: &mut VisualTestContext) {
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

/// With the most messages showing, a new one about the same thing as the
/// oldest pushes it out: it joins below the others, as in the store, and
/// does not take the place of the one that made room.
#[gpui_kit::test]
fn a_message_that_pushes_one_out_is_drawn_last(cx: &mut TestAppContext) {
    let (stores, view, vcx) = note(cx);
    // Each as wide as its words: the drawn order, by width.
    let say = |words: &str, about: &str, vcx: &mut VisualTestContext| {
        stores.toasts.update(vcx, |t, cx| {
            let open = crate::stores::toasts::Retry::new(|_| {});
            t.show_with_action(NoticeLevel::Info, words, "Open", open, about, cx)
        });
    };
    say("Avery in Garden", "channel:garden", vcx);
    say("Robin in Kiln", "channel:kiln", vcx);
    say("Sam in Tides", "channel:tides", vcx);
    drawn(&view, vcx);
    let newest = "Avery in Garden, again and at greater length than the others";
    say(newest, "channel:garden", vcx);
    drawn(&view, vcx);
    let last = vcx.debug_bounds("toast").expect("the last one drawn");
    stores.toasts.update(vcx, |t, cx| {
        assert_eq!(t.toasts.last().unwrap().message, newest);
        let id = t.toasts.last().unwrap().id;
        t.dismiss(id, cx)
    });
    drawn(&view, vcx);
    let before_it = vcx.debug_bounds("toast").expect("the others");
    assert!(
        last.size.width > before_it.size.width,
        "the newest was not the last: {last:?}, {before_it:?}"
    );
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
