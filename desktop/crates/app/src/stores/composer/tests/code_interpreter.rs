//! The switch for the code interpreter, under what the daemon offers.

use super::*;

/// On only where it is offered, off always. It stays chosen, with why, where it will
/// not run, but not with a terminal, which takes its place.
#[gpui_kit::test]
fn the_code_interpreter_goes_by_what_is_offered(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let store = store(&daemon, Arc::default(), cx);
    store.update(cx, |s, cx| {
        s.toggle_code_interpreter(cx);
        assert!(!s.code_interpreter);
        s.set_options(
            ComposerOptions {
                code_interpreter: true,
                ..Default::default()
            },
            cx,
        );
        s.toggle_code_interpreter(cx);
        assert!(s.code_interpreter);
        // It stays chosen, with why, where it will not run.
        s.set_options(
            ComposerOptions {
                code_interpreter: false,
                code_interpreter_block: Some("unsupportedEngine".into()),
                ..Default::default()
            },
            cx,
        );
        assert!(s.code_interpreter);
        assert_eq!(s.code_interpreter_block(), Some("unsupportedEngine"));
        s.toggle_code_interpreter(cx);
        assert!(!s.code_interpreter);
        // A terminal takes its place, and leaves it off as it goes.
        for (offered, block) in [(true, "terminalActive"), (false, "terminalFixed")] {
            let free = ComposerOptions {
                code_interpreter: true,
                ..Default::default()
            };
            let with_terminal = ComposerOptions {
                code_interpreter: offered,
                code_interpreter_block: Some(block.into()),
                ..Default::default()
            };
            s.set_options(free.clone(), cx);
            s.toggle_code_interpreter(cx);
            assert!(s.code_interpreter, "{block}");
            s.set_options(with_terminal, cx);
            assert!(!s.code_interpreter, "{block}");
            s.set_options(free, cx);
            assert!(!s.code_interpreter, "{block}");
        }
    });
}
