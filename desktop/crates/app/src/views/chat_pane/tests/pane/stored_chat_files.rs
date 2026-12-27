//! What a stored chat's + menu offers, from the services' own answers.

use super::*;
use crate::l10n::ActiveL10n as _;
use crate::views::chat::composer::PlusRow;

/// The window opens a chat and asks for its models, then for the options of
/// the one they name. The answers are the services' (their test holds them to
/// the same file), each given only to the question it answers.
#[gpui_kit::test]
fn a_stored_chat_offers_its_models_files(cx: &mut TestAppContext) {
    const CHAT: &str = "tide-log";
    let answers = crate::shared_cases::file("stored_chat_composer.json");
    let (daemon, stores, pane, vcx) = bench(cx);
    let list = answers["list"].clone();
    daemon.on::<methods::ModelsList>(move |p| {
        Ok(if p["chatId"] == CHAT {
            list.clone()
        } else {
            serde_json::json!({"models": []})
        })
    });
    let (model, options) = (
        answers["list"]["selectedId"].clone(),
        answers["options"].clone(),
    );
    daemon.on::<methods::ComposerOptions>(move |p| {
        Ok(if p["chatId"] == CHAT && p["modelId"] == model {
            options.clone()
        } else {
            serde_json::json!({})
        })
    });
    stores.navigation.update(vcx, |n, cx| n.open(CHAT, cx));
    vcx.run_until_parked();

    let rows: Vec<(String, bool)> = pane.update_in(vcx, |p, window, cx| {
        let rows = p.composer.read(cx).plus_rows(window, cx);
        rows.into_iter()
            .filter_map(|row| match row {
                PlusRow::Item {
                    label, disabled, ..
                } => Some((label, disabled)),
                _ => None,
            })
            .collect()
    });
    let l10n = vcx.update(|_, cx| cx.l10n().clone());
    for label in [
        l10n.desktop_attach_files(),
        l10n.composer_attach_server_files(),
        l10n.web_page(),
    ] {
        let row = (format!("{label}\u{2026}"), false);
        assert!(rows.contains(&row), "no {row:?} in {rows:?}");
    }
    // Off until there is something to ask.
    let compare = (
        format!("{}\u{2026}", l10n.chat_compare_models_action()),
        true,
    );
    assert!(rows.contains(&compare), "no {compare:?} in {rows:?}");
    // Dropped and pasted files, and a picture from a phone, go by where the
    // message's files go.
    assert!(pane.read_with(vcx, |p, cx| p.composer_store.read(cx).takes_files()));
}
