//! What a refused action on all chats says, and where.

use gpui_kit::TestAppContext;

use super::*;
use crate::stores::accounts::tests::{account, list};
use crate::stores::rpc::fake::FakeDaemon;
use crate::stores::settings::SettingsStore;
use crate::views::settings::{SettingsView, Tab};

/// An action the server refused is named, with the reason, whichever it was: said
/// in the window, above the shared chats, however many there are.
#[gpui_kit::test]
fn a_refused_action_is_named_in_view(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let summary = serde_json::json!({
        "available": true, "canExport": true, "canImport": true, "canDelete": true,
    });
    daemon.on::<methods::DataSummary>(move |_| Ok(summary.clone()));
    let chat = |n: i64| SharedChatDto {
        chat_id: format!("c{n}"),
        title: format!("Tide table {n}"),
        url: None,
        updated_at_ms: n,
    };
    daemon.returns::<methods::ChatsShared>(conduit_protocol::SharedChatList {
        chats: (0..20).map(chat).collect(),
    });
    let refused = |failure: &str| DataActionResult {
        failure: Some(failure.into()),
        ..Default::default()
    };
    // The page is Advanced's.
    daemon.on::<methods::SettingsGet>(|_| Ok(serde_json::json!({"advancedFeaturesEnabled": true})));
    daemon.returns::<methods::DataArchiveAll>(refused("serverRefused"));
    daemon.returns::<methods::DataUnarchiveAll>(refused("forbidden"));
    daemon.returns::<methods::DataUnshareAll>(refused("somethingNew"));
    daemon.returns::<methods::DataDeleteAll>(refused("responseRunning"));
    let temp = crate::temp_dir_for_test();
    let scratch = temp.path().to_path_buf();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        Stores::for_test(daemon.rpc(), &scratch, cx)
    });
    stores.accounts.update(cx, |a, cx| {
        a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
    });
    (stores.app_settings).update(cx, |a, cx| a.refresh(cx));
    cx.run_until_parked();
    let prefs = scratch.join("prefs.json");
    let settings = cx.new(|_| SettingsStore::load(prefs, false, vec!["en".into()]));
    let (view, vcx) = cx.add_window_view(move |window, cx| {
        SettingsView::new(settings, stores, Tab::DataControls, window, cx)
    });
    vcx.simulate_resize(gpui_kit::size(px(780.), px(640.)));
    let frames = |vcx: &mut gpui_kit::VisualTestContext| {
        for _ in 0..8 {
            vcx.run_until_parked();
            vcx.update(|window, cx| {
                window.refresh();
                window.draw(cx).clear(cx);
            });
        }
    };
    frames(vcx);
    let pane = view.read_with(vcx, |v, _| v.data_controls.clone().expect("the page"));
    for (action, says) in [
        (
            Bulk::Archive,
            "Archive All Chats: The server could not do that. Nothing changed.",
        ),
        (
            Bulk::Unarchive,
            "Unarchive All Chats: This account is not allowed to do that.",
        ),
        (
            Bulk::Unshare,
            "“Remove All Share Links” didn't work. Try again.",
        ),
        (
            Bulk::Delete,
            "Delete All Chats: A reply is still running. Stop it, then try again.",
        ),
    ] {
        vcx.update(|_, cx| cx.set_global(crate::shell::sheet::HeldAnswers::default()));
        pane.update_in(vcx, |p, window, cx| p.bulk(action, window, cx));
        frames(vcx);
        vcx.update(|_, cx| {
            let held = &mut cx.global_mut::<crate::shell::sheet::HeldAnswers>().0;
            for answer in std::mem::take(held) {
                let _ = answer.send(true);
            }
        });
        frames(vcx);
        let said = pane.read_with(vcx, |p, _| p.outcome.clone().expect("a word of it"));
        assert_eq!((said.ok, said.text.as_str()), (false, says));
        let place = vcx.debug_bounds("form-answer").expect(says);
        assert!(
            place.top() > px(0.) && place.bottom() < px(640.),
            "{says} {place:?}"
        );
    }
}
