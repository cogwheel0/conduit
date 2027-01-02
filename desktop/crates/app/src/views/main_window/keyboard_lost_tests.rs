//! What had the keyboard goes away with it.

use std::cell::Cell;
use std::rc::Rc;

use conduit_protocol::methods;
use gpui_kit::base::Root;
use gpui_kit::{Entity, Modifiers, TestAppContext, VisualTestContext, px};

use super::MainWindow;
use super::chat_menu_tests::{bench_on_a_chat, redraw};
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::chat::transcript::Transcript;
use crate::views::chat_pane::ChatPane;
use crate::views::notes::pane::tests::bench::detail;

/// A chat of two turns, the first answer `long` paragraphs, its last question open for
/// editing.
fn editing<'a>(
    daemon: &FakeDaemon,
    long: usize,
    cx: &'a mut TestAppContext,
) -> (
    Entity<MainWindow>,
    Entity<ChatPane>,
    Entity<Transcript>,
    &'a mut VisualTestContext,
) {
    let told = vec!["The water turns at noon."; long].join("\n\n");
    daemon.on::<methods::ChatsGet>(move |params| {
        Ok(serde_json::json!({"chat": {
            "summary": {"id": params["id"], "title": "Tide tables", "updatedAtMs": 1},
            "abilities": {"branch": true},
            "messages": [
                {"id": "u1", "role": "user", "content": "Tell of the tides.", "timestampMs": 1},
                {"id": "a1", "role": "assistant", "content": told, "timestampMs": 2,
                 "blocks": [{"kind": "text", "markdown": told}]},
                {"id": "u2", "role": "user", "content": "When is low tide?", "timestampMs": 3},
                {"id": "a2", "role": "assistant", "content": "At noon.", "timestampMs": 4},
            ],
        }}))
    });
    daemon.returns::<methods::ModelsList>(Default::default());
    daemon.returns::<methods::ComposerOptions>(Default::default());
    daemon.returns::<methods::TurnsEdit>(conduit_protocol::SendTurnAccepted {
        chat_id: "chat-a".into(),
        user_message_id: "u3".into(),
        assistant_message_id: "a3".into(),
    });
    let (_stores, view, vcx) = bench_on_a_chat(daemon, cx);
    // As the app's window has it: it keeps what was typed in last.
    let content = view.clone();
    vcx.update(|window, cx| window.replace_root(cx, |window, cx| Root::new(content, window, cx)));
    redraw(vcx);
    let pane = view.read_with(vcx, |v, _| v.chat_pane.clone());
    let transcript = pane
        .read_with(vcx, |p, _| p.chat.as_ref().map(|c| c.transcript.clone()))
        .unwrap();
    assert!(transcript.update_in(vcx, |t, window, cx| t.edit_last_message(window, cx)));
    redraw(vcx);
    assert!(the_menus_reach_the_window(vcx));
    (view, pane, transcript, vcx)
}

fn the_menus_reach_the_window(vcx: &mut VisualTestContext) -> bool {
    let switch = crate::actions::HermesSwitchConnection {
        connection_id: "b".into(),
    };
    crate::menus::appkit_enables(vcx, &switch)
}

/// Opens another chat and the first again, which makes the field anew.
fn away_and_back(view: &Entity<MainWindow>, vcx: &mut VisualTestContext) {
    let navigation = view.read_with(vcx, |v, _| v.stores.navigation.clone());
    for chat in ["chat-b", "chat-a"] {
        navigation.update(vcx, |n, cx| n.open(chat, cx));
        redraw(vcx);
    }
    redraw(vcx);
}

fn keys(key: &str, times: usize, vcx: &mut VisualTestContext) {
    vcx.simulate_keystrokes(&vec![key; times].join(" "));
}

/// The words in the question's field, as the chat keeps them.
fn question(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> String {
    pane.read_with(vcx, |p, cx| {
        let chat = p.chat.as_ref().unwrap().store.read(cx);
        chat.question_edit().expect("an edit").1.to_string()
    })
}

/// The cursor, or the selection with its moving end, stands where it was as the chat is
/// opened again.
#[gpui_kit::test]
fn an_edit_in_a_chat_opened_again_has_its_cursor(cx: &mut TestAppContext) {
    let daemon: FakeDaemon = super::chat_menu_tests::chats();
    let (view, pane, _, vcx) = editing(&daemon, 1, cx);
    keys("left", 5, vcx);
    away_and_back(&view, vcx);
    vcx.simulate_input("ebb ");
    assert_eq!(question(&pane, vcx), "When is low ebb tide?");

    keys("shift-left", 4, vcx);
    away_and_back(&view, vcx);
    keys("shift-left", 4, vcx);
    vcx.simulate_input("high ");
    assert_eq!(question(&pane, vcx), "When is high tide?");
}

/// So does an edited answer's.
#[gpui_kit::test]
fn an_answers_edit_in_a_chat_opened_again_has_its_cursor(cx: &mut TestAppContext) {
    let daemon: FakeDaemon = super::chat_menu_tests::chats();
    let (view, pane, _, vcx) = editing(&daemon, 1, cx);
    let cancel = vcx.debug_bounds("edit-cancel-u2-button").expect("Cancel");
    vcx.simulate_click(cancel.center(), Modifiers::none());
    redraw(vcx);
    let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
    store.update(vcx, |s, cx| {
        s.begin_answer_edit("a2", "a2", "At noon.".into(), cx)
    });
    redraw(vcx);
    keys("right", 3, vcx);
    away_and_back(&view, vcx);
    vcx.simulate_input("high ");
    let words = pane.read_with(vcx, |p, cx| {
        let chat = p.chat.as_ref().unwrap().store.read(cx);
        chat.answer_draft().map(str::to_string)
    });
    assert_eq!(words.as_deref(), Some("At high noon."));
}

/// Opened again from the sidebar, which has the keyboard until the field takes it: a screen
/// reader is told of one of them, never of both in one frame. What is typed goes into the edit.
#[gpui_kit::test]
fn an_edit_in_a_chat_opened_again_takes_the_keyboard_from_the_sidebar(cx: &mut TestAppContext) {
    let daemon: FakeDaemon = super::chat_menu_tests::chats();
    let (view, pane, _, vcx) = editing(&daemon, 1, cx);
    vcx.update(|window, _| window.simulate_a11y_activation());
    redraw(vcx);
    let from_the_sidebar = |vcx: &mut VisualTestContext| {
        let (navigation, sidebar) =
            view.read_with(vcx, |v, _| (v.stores.navigation.clone(), v.sidebar.clone()));
        navigation.update(vcx, |n, cx| n.open("chat-b", cx));
        redraw(vcx);
        sidebar.update_in(vcx, |s, window, cx| s.focus_search(window, cx));
        redraw(vcx);
        navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        redraw(vcx);
        redraw(vcx);
    };
    from_the_sidebar(vcx);
    vcx.simulate_input(" Or high?");
    assert_eq!(question(&pane, vcx), "When is low tide? Or high?");

    let cancel = vcx.debug_bounds("edit-cancel-u2-button").expect("Cancel");
    vcx.simulate_click(cancel.center(), Modifiers::none());
    redraw(vcx);
    let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
    store.update(vcx, |s, cx| {
        s.begin_answer_edit("a2", "a2", "At noon.".into(), cx)
    });
    redraw(vcx);
    from_the_sidebar(vcx);
    vcx.simulate_input("Now. ");
    let words = pane.read_with(vcx, |p, cx| {
        let chat = p.chat.as_ref().unwrap().store.read(cx);
        chat.answer_draft().map(str::to_string)
    });
    assert_eq!(words.as_deref(), Some("Now. At noon."));
}

/// A question opens with the cursor at its end. Sent and refused, its field comes back with
/// the cursor where it was.
#[gpui_kit::test]
fn a_refused_edit_comes_back_with_its_cursor(cx: &mut TestAppContext) {
    let daemon: FakeDaemon = super::chat_menu_tests::chats();
    let (_view, pane, _, vcx) = editing(&daemon, 1, cx);
    vcx.simulate_input(" And high tide?");
    assert_eq!(question(&pane, vcx), "When is low tide? And high tide?");
    keys("left", 5, vcx);
    let mut refused = conduit_daemon::protocol::error("rpc.conflict", "not sent");
    refused.args.insert("reason".into(), "generating".into());
    daemon.once::<methods::TurnsEdit>(Err(refused));
    vcx.simulate_keystrokes("enter");
    redraw(vcx);
    assert_eq!(daemon.calls::<methods::TurnsEdit>().len(), 1);
    vcx.simulate_input("spring ");
    assert_eq!(
        question(&pane, vcx),
        "When is low tide? And high spring tide?"
    );
}

/// The field of an edited question closes as it is sent or given up. The keyboard goes to
/// the message box, and the menus' commands, which start where it is, still reach the window.
#[gpui_kit::test]
fn a_closed_edit_leaves_the_keyboard_to_the_message_box(cx: &mut TestAppContext) {
    for (closed_by, sends) in [
        ("enter", true),
        ("edit-send-u2-button", true),
        ("edit-cancel-u2-button", false),
    ] {
        let daemon: FakeDaemon = super::chat_menu_tests::chats();
        let (_view, pane, _, vcx) = editing(&daemon, 1, cx);
        vcx.simulate_input(" And high tide?");
        redraw(vcx);
        if closed_by == "enter" {
            vcx.simulate_keystrokes(closed_by);
        } else {
            let button = vcx.debug_bounds(closed_by).expect(closed_by);
            vcx.simulate_click(button.center(), Modifiers::none());
        }
        redraw(vcx);
        let sent = daemon.calls::<methods::TurnsEdit>().len();
        assert_eq!(sent, usize::from(sends), "{closed_by}");

        assert!(
            the_menus_reach_the_window(vcx),
            "{closed_by}: the menus are greyed"
        );
        vcx.simulate_input("Thanks");
        let words = pane.read_with(vcx, |p, cx| p.composer.read(cx).input.read(cx).value());
        assert_eq!(
            words.to_string(),
            "Thanks",
            "{closed_by}: what is typed goes nowhere"
        );
    }
}

/// Whether what has the keyboard is drawn in the window.
fn draws_the_keyboards_place(view: &Entity<MainWindow>, vcx: &mut VisualTestContext) -> bool {
    let root = view.read_with(vcx, |v, _| v.focus.clone());
    vcx.update(|window, cx| root.contains_focused(window, cx))
}

/// A field that is only scrolled off the page is still there to type on in.
#[gpui_kit::test]
fn a_field_scrolled_off_the_page_keeps_the_keyboard(cx: &mut TestAppContext) {
    let daemon: FakeDaemon = super::chat_menu_tests::chats();
    let (view, pane, transcript, vcx) = editing(&daemon, 200, cx);
    let scroll = |by: f32, vcx: &mut VisualTestContext| {
        transcript.update(vcx, |t, cx| t.scroll_by(px(by), cx));
        redraw(vcx);
    };
    scroll(-3000., vcx);
    assert!(!draws_the_keyboards_place(&view, vcx), "still on the page");
    scroll(3000., vcx);
    vcx.simulate_input(" And high tide?");
    let held = pane.read_with(vcx, |p, cx| {
        let chat = p.chat.as_ref().unwrap().store.read(cx);
        chat.question_edit().map(|(_, words)| words.to_string())
    });
    assert!(held.unwrap().contains("And high tide?"), "typed elsewhere");
    let box_has = pane.read_with(vcx, |p, cx| p.composer.read(cx).input.read(cx).value());
    assert_eq!(box_has.to_string(), "");
}

/// With that field off the page, as the answer below is followed, the window's commands work:
/// Esc stops the answer, and Go to Message Field brings the keyboard to the message box.
#[gpui_kit::test]
fn a_field_scrolled_off_the_page_leaves_the_commands(cx: &mut TestAppContext) {
    use super::note_stop_tests::{chat_stops, read_aloud};
    use crate::actions::{
        CopyLastCodeBlock, CopyLastResponse, Dictate, ExpandEditor, FocusComposer,
        FocusModelPicker, StopGenerating, ToggleSidebar,
    };
    let daemon: FakeDaemon = super::chat_menu_tests::chats();
    let (view, pane, transcript, vcx) = editing(&daemon, 200, cx);
    vcx.update(|_, cx| crate::menus::bind_keys(&crate::keymap::Keymap::default(), cx));
    let stores = view.read_with(vcx, |v, _| v.stores.clone());
    read_aloud(&daemon, &stores, vcx);
    transcript.update(vcx, |t, cx| t.scroll_by(px(-3000.), cx));
    redraw(vcx);
    assert!(!draws_the_keyboards_place(&view, vcx), "still on the page");

    let commands: [&dyn gpui_kit::Action; 8] = [
        &FocusComposer,
        &FocusModelPicker,
        &StopGenerating,
        &CopyLastResponse,
        &CopyLastCodeBlock,
        &Dictate,
        &ExpandEditor,
        &ToggleSidebar,
    ];
    for command in commands {
        let name = command.name();
        assert!(
            crate::menus::appkit_enables(vcx, command),
            "{name} is greyed"
        );
    }
    vcx.simulate_keystrokes("escape");
    redraw(vcx);
    assert_eq!(chat_stops(&daemon), 1, "Esc did not stop the answer");
    // Space is the field's, not a call's.
    assert!(!view.update_in(vcx, |v, window, cx| v.space_talks(window, cx)));

    vcx.dispatch_action(FocusComposer);
    redraw(vcx);
    vcx.simulate_input("Thanks");
    let words = pane.read_with(vcx, |p, cx| p.composer.read(cx).input.read(cx).value());
    assert_eq!(words.to_string(), "Thanks");
}

/// New Note from the chat shown: the note the server makes.
fn makes_a_note(daemon: &FakeDaemon, view: &Entity<MainWindow>, vcx: &mut VisualTestContext) {
    daemon.on::<methods::NotesSave>(|_| {
        Ok(serde_json::to_value(detail("made", "main", "")).unwrap())
    });
    let stores = view.read_with(vcx, |v, _| v.stores.clone());
    vcx.update(|_, cx| crate::views::notes::new_note(&stores, cx));
    vcx.run_until_parked();
}

fn words_of_the_note(view: &Entity<MainWindow>, vcx: &mut VisualTestContext) -> String {
    view.read_with(vcx, |v, cx| {
        let notes = v.area_pane.read(cx).notes.read(cx);
        let note = notes.note_pane().expect("the note").read(cx);
        note.editor.read(cx).doc.plain_text().trim_end().to_string()
    })
}

/// Lets the window's next frame begin once `of` has changed and isn't drawn yet. One only:
/// each frame is drawn before the next begins. Counts what waited for it.
fn frame_begins_undrawn<T: 'static>(
    of: &Entity<T>,
    vcx: &mut VisualTestContext,
) -> Rc<Cell<usize>> {
    let ran = Rc::new(Cell::new(0));
    let (counted, of) = (ran.clone(), of.clone());
    vcx.update(|window, cx| {
        let window = window.window_handle();
        cx.observe(&of, move |_, cx| {
            if counted.get() > 0 {
                return;
            }
            let _ = window.update(cx, |_, window, cx| {
                counted.set(counted.get() + window.simulate_next_frame(cx));
            });
        })
        .detach();
    });
    ran
}

/// A new note's text has the keyboard from its first frame: nothing is read first.
#[gpui_kit::test]
fn a_new_note_takes_what_is_typed_at_once(cx: &mut TestAppContext) {
    let daemon: FakeDaemon = super::chat_menu_tests::chats();
    let (_stores, view, vcx) = bench_on_a_chat(&daemon, cx);
    let _unread = daemon.hold::<methods::NotesGet>();
    makes_a_note(&daemon, &view, vcx);
    vcx.simulate_input("Ridge ");
    redraw(vcx);
    vcx.simulate_input("walk");
    assert_eq!(words_of_the_note(&view, vcx), "Ridge walk");
}

/// A page shown a moment before looks, a frame later, for who has the keyboard: a note made
/// in between, and not drawn yet, keeps it.
#[gpui_kit::test]
fn a_new_note_keeps_the_keyboard_from_the_page_before(cx: &mut TestAppContext) {
    let daemon: FakeDaemon = super::chat_menu_tests::chats();
    let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
    let notes = view.read_with(vcx, |v, cx| v.area_pane.read(cx).notes.clone());
    stores.navigation.update(vcx, |n, cx| n.open("chat-b", cx));
    vcx.run_until_parked();
    let ran = frame_begins_undrawn(&notes, vcx);
    makes_a_note(&daemon, &view, vcx);
    assert!(ran.get() > 0, "the page before had looked already");
    redraw(vcx);
    vcx.simulate_input("Ridge walk");
    assert_eq!(words_of_the_note(&view, vcx), "Ridge walk");
}
