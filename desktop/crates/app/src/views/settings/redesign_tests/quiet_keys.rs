//! Keys on a page of Settings that has nothing for them.

use super::*;

/// Whether the window keeps `key`, which types `types`, from the system.
fn is_taken(key: &'static str, types: Option<&str>, vcx: &mut gpui_kit::VisualTestContext) -> bool {
    let mut keystroke = gpui_kit::Keystroke::parse(key).unwrap();
    keystroke.key_char = types.map(str::to_string);
    let event = gpui_kit::PlatformInput::KeyDown(gpui_kit::KeyDownEvent {
        keystroke,
        is_held: false,
        prefer_character_input: false,
    });
    vcx.update(|window, cx| !window.dispatch_event(event, cx).propagate)
}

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
        assert_eq!(is_taken(key, None, vcx), taken, "{key}");
    }
    vcx.run_until_parked();
    assert_eq!(view.read_with(vcx, |v, _| v.tab), Tab::Connections);
}

/// A field keeps what is its own: Esc ends the text an input method has marked, and a key that
/// types does so, though a command that is greyed here is bound to it.
#[gpui_kit::test]
fn a_field_keeps_its_keys(cx: &mut TestAppContext) {
    use gpui_kit::EntityInputHandler as _;
    let (view, vcx) = open(Tab::Connections, cx);
    vcx.update(|_, cx| {
        crate::register_actions(cx);
        crate::menus::bind_keys(&crate::keymap::Keymap::default(), cx);
        let stop = crate::actions::StopGenerating;
        cx.bind_keys([gpui_kit::KeyBinding::new("alt-s", stop, None)]);
    });
    let search = view.read_with(vcx, |v, _| v.search.clone());
    search.update_in(vcx, |s, window, cx| {
        s.focus(window, cx);
        s.replace_and_mark_text_in_range(None, "か", None, window, cx);
    });
    vcx.run_until_parked();
    is_taken("escape", None, vcx);
    let marked = search.update_in(vcx, |s, window, cx| s.marked_text_range(window, cx));
    assert_eq!(marked, None, "Esc left the marked text");

    assert!(!is_taken("alt-s", Some("ß"), vcx), "nothing typed");
    assert!(
        is_taken("alt-s", None, vcx),
        "the same key where it types nothing"
    );
}
