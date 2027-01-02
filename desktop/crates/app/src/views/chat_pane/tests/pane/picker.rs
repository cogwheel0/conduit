//! The model picker's place and size, moved out of `chat_pane.rs` whole.

use super::*;
use crate::l10n::ActiveL10n as _;
use crate::stores::connection::ConnectionEvent;

/// The model picker stays inside the pane as it is this frame (a
/// narrow chat beside the side pane), not the window's width or a
/// width measured before: hung from the title block (54) it would
/// end at 374 in a 360 pt pane.
#[gpui_kit::test]
fn the_model_picker_is_clamped_by_this_frames_pane_width(cx: &mut TestAppContext) {
    let (_, _, pane, vcx) = bench(cx);
    vcx.simulate_resize(gpui_kit::size(gpui_kit::px(1000.), gpui_kit::px(700.)));
    vcx.update(|_, cx| {
        cx.set_global(crate::views::main_window::PaneWidth(360.));
    });
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| c.toggle_picker(window, cx))
    });
    vcx.run_until_parked();
    vcx.update(|window, _| window.refresh());
    vcx.run_until_parked();
    let picker = vcx.debug_bounds("model-menu").expect("the picker is open");
    assert!(
        f32::from(picker.right()) <= 360. - 8. + 0.5,
        "the picker ends at {:?}, past the 360 pt pane",
        picker.right()
    );
}

/// Return in a new chat without a model, as while the account's own can't be
/// read: nothing goes, the words stay, the servers are asked again, and the
/// person hears what to do until a model is there. So does the network's
/// return have them asked.
#[gpui_kit::test]
fn return_without_a_model_says_what_to_do(cx: &mut TestAppContext) {
    let (daemon, stores, pane, vcx) = bench(cx);
    let list = |selected: Option<&str>| conduit_protocol::ModelList {
        models: vec![serde_json::from_value(serde_json::json!({"id": "k", "name": "K"})).unwrap()],
        selected_id: selected.map(str::to_string),
        ..Default::default()
    };
    daemon.returns::<methods::ModelsList>(list(None));
    daemon.returns::<methods::ModelsRefresh>(conduit_protocol::NoResult {});
    let changed = |vcx: &mut VisualTestContext| {
        pane.update(vcx, |p, cx| {
            p.composer_store.update(cx, |c, cx| c.models_changed(cx))
        });
        vcx.run_until_parked();
    };
    changed(vcx);
    let toasts = |vcx: &mut VisualTestContext| -> Vec<String> {
        stores.toasts.read_with(vcx, |t, _| {
            t.toasts.iter().map(|t| t.message.to_string()).collect()
        })
    };
    // How often the lists were asked for, and how often New Chat's default was.
    let calls = |new_chat: bool| {
        let all = daemon.calls::<methods::ModelsRefresh>();
        all.iter().filter(|c| c["newChat"] == new_chat).count()
    };
    let asked = || calls(false);

    let before = asked();
    pane.update_in(vcx, |p, window, cx| {
        p.composer.update(cx, |c, cx| {
            c.offline = false;
            c.set_text("Any herons?", window, cx);
            c.submit(window, cx)
        })
    });
    vcx.run_until_parked();
    assert!(daemon.calls::<methods::TurnsSend>().is_empty());
    assert_eq!(asked(), before + 1);
    let words = vcx.update(|_, cx| cx.l10n().no_model_selected());
    assert_eq!(toasts(vcx), [words]);
    let text = pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx));
    assert_eq!(text, "Any herons?");

    pane.update(vcx, |p, cx| {
        p.on_connection(&ConnectionEvent::Reachable, cx)
    });
    vcx.run_until_parked();
    assert_eq!(asked(), before + 2);

    // New Chat again in the one shown, a folder's too; the folder's first one
    // opens another new chat, which has them asked once.
    let defaults = calls(true);
    for (n, folder) in [(3, None), (4, Some("f1")), (5, Some("f1"))] {
        stores.navigation.update(vcx, |s, cx| match folder {
            Some(folder) => s.new_chat_in_folder(folder.into(), cx),
            None => s.new_chat(false, cx),
        });
        vcx.run_until_parked();
        assert_eq!(asked(), before + n, "{folder:?}");
        assert_eq!(calls(true), defaults + n - 2, "{folder:?}");
    }

    daemon.returns::<methods::ModelsList>(list(Some("k")));
    changed(vcx);
    assert!(toasts(vcx).is_empty());
}
