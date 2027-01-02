//! Keys on a page of Settings that has nothing for them.

use super::*;

/// On a page with nothing behind it Esc and the key for Back do nothing, and are taken all the same: for
/// a key that is left the Mac beeps. One that means nothing here is left.
#[gpui_kit::test]
fn keys_with_nothing_to_do_are_taken(cx: &mut TestAppContext) {
    let (view, vcx) = open(Tab::Connections, cx);
    vcx.update(|_, cx| {
        crate::register_actions(cx);
        crate::menus::bind_keys(&crate::keymap::Keymap::default(), cx);
    });
    let back = if cfg!(target_os = "macos") {
        "cmd-["
    } else {
        "alt-left"
    };
    for (key, taken) in [("escape", true), (back, true), ("cmd-'", false)] {
        let event = gpui_kit::KeyDownEvent {
            keystroke: gpui_kit::Keystroke::parse(key).unwrap(),
            is_held: false,
            prefer_character_input: false,
        };
        let event = gpui_kit::PlatformInput::KeyDown(event);
        let left = vcx.update(|window, cx| window.dispatch_event(event, cx).propagate);
        assert_eq!(!left, taken, "{key}");
    }
    vcx.run_until_parked();
    assert_eq!(view.read_with(vcx, |v, _| v.tab), Tab::Connections);
}
