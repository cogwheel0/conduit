use std::cell::RefCell;
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use gpui_kit::{KeyBinding, TestAppContext};

use super::*;
use crate::actions::{GoBack, MoveFocusToNextArea, NewTemporaryChat, RegenerateLastAnswer};
use crate::keymap::{KeyOs, Keymap};

struct Host {
    console: Entity<Console>,
    _keys: gpui_kit::Subscription,
}

impl Render for Host {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        div().size_full().child(view(&self.console, &t, window, cx))
    }
}

/// Off the Mac a terminal with the keyboard lets the app's chords
/// through to the app (Ctrl+Shift, F6, Alt+←, and its own Ctrl+Shift+C
/// Copy) and still gives the shell Ctrl and a letter. The Mac's console
/// keeps every key it can send, as before.
#[gpui_kit::test]
fn off_the_mac_a_terminal_lets_the_apps_chords_through(cx: &mut TestAppContext) {
    cx.update(crate::views::test_globals);
    let ran: Rc<RefCell<Vec<&'static str>>> = Rc::default();
    cx.update(|cx| {
        // These chords as `menus::bind_keys` binds them off the Mac.
        cx.bind_keys([
            KeyBinding::new("ctrl-shift-n", NewTemporaryChat, None),
            KeyBinding::new("ctrl-r", RegenerateLastAnswer, None),
            KeyBinding::new("f6", MoveFocusToNextArea, None),
            KeyBinding::new("alt-left", GoBack, None),
        ]);
        crate::menus::bind_console_keys(KeyOs::Linux, &Keymap::default(), None, cx);
        let log = |name: &'static str, ran: &Rc<RefCell<Vec<&'static str>>>| {
            let ran = ran.clone();
            move || ran.borrow_mut().push(name)
        };
        let new_temporary = log("new temporary chat", &ran);
        cx.on_action(move |_: &NewTemporaryChat, _| new_temporary());
        let regenerate = log("regenerate", &ran);
        cx.on_action(move |_: &RegenerateLastAnswer, _| regenerate());
        let next_area = log("next area", &ran);
        cx.on_action(move |_: &MoveFocusToNextArea, _| next_area());
        let back = log("back", &ran);
        cx.on_action(move |_: &GoBack, _| back());
    });
    let (host, vcx) = cx.add_window_view(|_, cx| {
        let console = cx.new(Console::new);
        let keys = intercept_keys(console.downgrade(), cx);
        Host {
            console,
            _keys: keys,
        }
    });
    let console = vcx.update(|_, cx| host.read(cx).console.clone());
    vcx.update(|window, cx| {
        let focus = console.read(cx).focus.clone();
        window.focus(&focus, cx);
    });
    vcx.run_until_parked();

    vcx.simulate_keystrokes("ctrl-shift-n f6 alt-left");
    vcx.run_until_parked();
    assert_eq!(*ran.borrow(), ["new temporary chat", "next area", "back"]);
    vcx.simulate_keystrokes("ctrl-r");
    vcx.run_until_parked();
    assert_eq!(ran.borrow().len(), 3, "Ctrl+R is the shell's");

    // The terminal's own Copy, not ^C to the shell.
    vcx.update(|_, cx| {
        console.update(cx, |c, _| {
            c.emulator().feed(b"synthetic output");
            c.emulator().select_all();
        })
    });
    vcx.simulate_keystrokes("ctrl-shift-c");
    vcx.run_until_parked();
    let copied = vcx.update(|_, cx| cx.read_from_clipboard().and_then(|c| c.text()));
    assert!(
        copied.is_some_and(|t| t.contains("synthetic output")),
        "Ctrl+Shift+C copies the selection"
    );

    // The Mac's console sends every key it can, as it always has.
    vcx.update(|_, cx| crate::menus::bind_console_keys(KeyOs::Mac, &Keymap::default(), None, cx));
    vcx.simulate_keystrokes("ctrl-shift-n");
    vcx.run_until_parked();
    assert_eq!(ran.borrow().len(), 3, "the Mac's console keeps ⌃⇧N");
}
