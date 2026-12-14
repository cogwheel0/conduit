//! `--e2e context-backends`: `#` context is offered only where the
//! message's model takes it (the core's `composer.options`). Signed in to
//! the local Open WebUI, with its fake model also saved as a Direct
//! connection:
//!
//! * On a chat with an Open WebUI model, `#` lists the account's notes.
//! * A note chosen there stays out of the message once its model is the
//!   Direct one: its chip stays, muted, and Send waits.
//! * On a chat with the Direct model, `#` is plain text: no menu opens.
//!
//! Waits end on what they wait for, not on a fixed time, except the last:
//! a menu that does not open has nothing to wait for, once the Direct
//! model's own options have answered.

use std::path::Path;
use std::time::Duration;

use gpui_kit::AsyncApp;

use super::attachments::{direct_model, new_chat_on, save_direct, shown_model};
use super::chat::{in_pane, pane, sign_in, wait_models};
use super::composer::{choose, menu_rows, type_text, wait_row};
use super::*;

const NOTE: &str = "Garden plan for spring";

pub async fn run(inputs: &E2eInputs, dir: &Path, cx: &mut AsyncApp) -> bool {
    let (Some((url, email, password)), Some(openai)) =
        (inputs.owui(), inputs.get("FAKE_OPENAI_URL"))
    else {
        return ok(NO_SERVER, false);
    };
    let mut pass = sign_in(&url, &email, &password, cx).await;
    pass &= ok("models.list answered", wait_models(cx).await);
    let Some(owui_model) = cx.update(shown_model) else {
        return ok("an Open WebUI model is selected", false);
    };
    let rpc = cx.update(|cx| cx.global::<AppState>().stores.connection.read(cx).rpc());
    pass &= ok(
        "the fake model is saved as a Direct connection",
        save_direct(&rpc, openai).await,
    );
    in_pane(cx, |p, _, cx| {
        p.composer_store.update(cx, |c, cx| c.refresh_models(cx))
    });
    wait_until(cx, Duration::from_secs(30), |cx| direct_model(cx).is_some()).await;
    let Some(direct) = cx.update(direct_model) else {
        return ok("the picker offers the Direct model", false);
    };

    // An Open WebUI model: `#` lists the notes.
    pass &= ok(
        "New Chat is on the Open WebUI model",
        new_chat_on(&owui_model, cx).await,
    );
    type_text("Use #", cx).await;
    let note = wait_row(Some("Notes"), NOTE, cx).await;
    pass &= ok("# lists the notes for an Open WebUI model", note.is_some());
    settle(cx, 300).await;
    shoot_main(dir, "context-picker-openwebui", cx).await;
    if let Some(i) = note {
        choose(i, cx).await;
    }

    // Picked away to the Direct model: the note stays, left out.
    let id = direct.id.clone();
    in_pane(cx, move |p, _, cx| {
        p.composer_store.update(cx, |c, cx| c.select_model(&id, cx))
    });
    let left_out = wait_until(cx, Duration::from_secs(20), |cx| {
        pane(cx).is_some_and(|p| {
            let store = p.read(cx).composer_store.read(cx);
            store.context_left_out() && store.send_blocked()
        })
    })
    .await;
    pass &= ok(
        "the note is left out for the Direct model, and Send waits",
        left_out,
    );
    settle(cx, 300).await;
    shoot_main(dir, "context-left-out-direct", cx).await;
    in_pane(cx, |p, window, cx| {
        p.composer_store.update(cx, |c, cx| c.discard_message(cx));
        p.composer.update(cx, |c, cx| c.set_text("", window, cx));
    });

    // A chat with the Direct model: `#` opens nothing.
    pass &= ok(
        "New Chat is on the Direct model",
        new_chat_on(&direct.id, cx).await,
    );
    // Its own answer, not the defaults' (which offer no `#` either).
    let answered = wait_until(cx, Duration::from_secs(20), |cx| {
        pane(cx).is_some_and(|p| p.read(cx).composer_store.read(cx).options_answered())
    })
    .await;
    pass &= ok("the Direct model's options answered", answered);
    type_text("Use #", cx).await;
    settle(cx, 800).await;
    let menu = cx.update(menu_rows);
    pass &= ok(
        &format!("# lists nothing for the Direct model ({menu:?})"),
        menu.is_none(),
    );
    shoot_main(dir, "context-picker-direct", cx).await;
    in_pane(cx, |p, window, cx| {
        p.composer.update(cx, |c, cx| c.set_text("", window, cx));
    });
    pass
}
