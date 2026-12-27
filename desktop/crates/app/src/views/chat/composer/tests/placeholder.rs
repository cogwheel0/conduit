//! What the empty message box says.

use conduit_protocol::{ComposerOptions, methods};

use super::*;

/// The core's name for the chat's model, or its Hermes bot, with the setting
/// on; the app's own words without one, and while the answer for another chat
/// is out. A bot renamed is read again, another chat's change is not.
#[gpui_kit::test]
fn the_empty_box_asks_by_the_cores_name(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let named = |name: Option<&str>| ComposerOptions {
        placeholder_name: name.map(Into::into),
        ..Default::default()
    };
    daemon.returns::<methods::ComposerOptions>(named(Some("Harbour Pilot")));
    let (view, cx, _) = composer_on(daemon.clone(), cx);
    let store = view.read_with(cx, |c, _| c.composer.clone());
    let says = |cx: &mut VisualTestContext| {
        cx.run_until_parked();
        view.read_with(cx, |c, _| c.shown_placeholder().to_string())
    };
    let plain = L10n::new("en").message_hint_text();
    assert_eq!(says(cx), plain, "off");
    let mut prefs = store.read_with(cx, |s, _| s.prefs.clone());
    prefs.show_model_name = true;
    store.update(cx, |s, cx| s.set_prefs(prefs, cx));
    assert_eq!(says(cx), "Ask Harbour Pilot");

    // A Hermes bot's chat.
    daemon.returns::<methods::ModelsList>(
        serde_json::from_value(serde_json::json!({
            "models": [{"id": "hermes:agent:default", "name": "Hermes"}],
            "selectedId": "hermes:agent:default",
        }))
        .unwrap(),
    );
    daemon.returns::<methods::ComposerOptions>(named(Some("Tide Keeper")));
    let held = daemon.hold::<methods::ComposerOptions>();
    store.update(cx, |s, cx| {
        let chat = crate::stores::composer::DraftKey {
            chat_id: Some("local:hermes_s1".into()),
            folder_id: None,
        };
        s.switch_draft(Some(chat), "", cx);
    });
    assert_eq!(says(cx), plain, "the last chat's model");
    held.release();
    assert_eq!(says(cx), "Ask Tide Keeper");

    daemon.returns::<methods::ComposerOptions>(named(Some("Ebb Keeper")));
    store.update(cx, |s, cx| s.chats_changed(Some("another"), cx));
    assert_eq!(says(cx), "Ask Tide Keeper");
    store.update(cx, |s, cx| s.chats_changed(Some("local:hermes_s1"), cx));
    assert_eq!(says(cx), "Ask Ebb Keeper");

    daemon.returns::<methods::ComposerOptions>(named(None));
    store.update(cx, |s, cx| s.refresh_options(cx));
    assert_eq!(says(cx), plain, "no name");
}
