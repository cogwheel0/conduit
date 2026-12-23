//! `--e2e attachments-librechat`: where a LibreChat model's files go,
//! checked from the receiving ends. Signed in to the local Open WebUI, with
//! the fake model saved as a Direct connection, then to the fake LibreChat
//! (`tool/local_librechat`), which takes charge of the chats:
//!
//! * On a chat with a LibreChat model, a note added by path goes up to the
//!   fake LibreChat, which holds it byte for byte (its SHA-256, in
//!   `/__fake/state`); sent, the turn names it.
//! * On a LibreChat chat with the Direct model named (`@`), a note is held
//!   on this Mac, and the fake LibreChat never gets it.
//! * Back on the Open WebUI account, a note goes up to Open WebUI, and the
//!   fake LibreChat never gets it.
//!
//! The driver checks the other ends: no Open WebUI upload and no Direct
//! request holds the LibreChat note's marker. The files are invented here,
//! each with its own marker. Waits end on what they wait for.

use std::path::Path;
use std::time::Duration;

use conduit_protocol::{
    AccountRef, LibreChatSignIn, LibreChatSignInOutcome, ModelSummary, NoParams, methods,
};
use gpui_kit::{App, AsyncApp};
use serde_json::Value;

use super::attachments::{
    attachments, clear_attachments, direct_model, folder, lines, new_chat_on, requests,
    save_direct, server_files, shown_model,
};
use super::chat::{chat_store, in_pane, pane, send, sign_in, wait_models};
use super::librechat::fake_state;
use super::*;
use crate::stores::composer::UploadState;

/// What the pass says when a rig is missing.
const NO_RIGS: &str = "the --e2e-env names the local Open WebUI, its fake model and the fake \
     LibreChat (tool/local_owui/owui.sh start, tool/local_librechat/librechat.sh start)";

pub async fn run(inputs: &E2eInputs, dir: &Path, cx: &mut AsyncApp) -> bool {
    let (
        Some((url, email, password)),
        Some(openai),
        Some(log),
        Some(lc_url),
        Some(lc_email),
        Some(lc_password),
    ) = (
        inputs.owui(),
        inputs.get("FAKE_OPENAI_URL"),
        inputs.get("FAKE_MODEL_LOG").map(std::path::PathBuf::from),
        inputs.get("LIBRECHAT_URL"),
        inputs.get("LIBRECHAT_EMAIL"),
        inputs.get("LIBRECHAT_PASSWORD"),
    )
    else {
        return ok(NO_RIGS, false);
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
    let owui_account = rpc
        .call::<methods::AccountsList>(&NoParams)
        .await
        .ok()
        .and_then(|l| l.active_account_id);
    pass &= ok("the Open WebUI account is known", owui_account.is_some());
    let before = server_files(&rpc).await;
    pass &= ok("the server's file list is read", before.is_some());
    let before = before.unwrap_or_default();

    let files = folder();
    let pid = std::process::id();
    let lc_marker = format!("ZQX-S4-LC-{pid}");
    let direct_marker = format!("ZQX-S4-DIRECT-{pid}");
    let owui_marker = format!("ZQX-S4-OWUI-{pid}");
    let harbour = files.join("harbour-notes.txt");
    let heron = files.join("heron-notes-s4.txt");
    let egret = files.join("egret-notes-s4.txt");
    let written = std::fs::write(&harbour, format!("Harbour lights at dusk. {lc_marker}\n"))
        .is_ok()
        && std::fs::write(&heron, format!("Heron count at dawn. {direct_marker}\n")).is_ok()
        && std::fs::write(&egret, format!("Egret count at noon. {owui_marker}\n")).is_ok();
    pass &= ok("the synthetic files are written", written);

    // LibreChat signs in and takes charge of the chats.
    let signed = rpc
        .call::<methods::LibrechatSignIn>(&LibreChatSignIn {
            url: lc_url.clone(),
            email: lc_email,
            password: lc_password,
            tailscale_routing: None,
            force: true,
        })
        .await
        .ok()
        .filter(|r| r.outcome == LibreChatSignInOutcome::SignedIn);
    pass &= ok("signed in to the fake LibreChat", signed.is_some());
    let lc_account = signed.and_then(|r| r.account_id);
    in_pane(cx, |p, _, cx| {
        p.composer_store.update(cx, |c, cx| c.refresh_models(cx))
    });
    wait_until(cx, Duration::from_secs(30), |cx| {
        librechat_model(cx).is_some()
    })
    .await;
    let Some(lc_model) = cx.update(librechat_model) else {
        return ok("the picker offers a LibreChat model", false);
    };

    // A LibreChat chat: the note goes up to LibreChat, and the turn names it.
    pass &= ok(
        "New Chat is on the LibreChat model",
        new_chat_on(&lc_model.id, cx).await,
    );
    let one = vec![harbour.clone()];
    in_pane(cx, move |p, _, cx| {
        p.composer_store.update(cx, |c, cx| c.add_paths(&one, cx))
    });
    let up = wait_until(cx, Duration::from_secs(30), |cx| done_id(cx).is_some()).await;
    pass &= ok("the note goes up for the LibreChat model", up);
    let file_id = cx.update(done_id).unwrap_or_default();
    let held = held_files(&lc_url, cx).await;
    let sent_bytes = std::fs::read(&harbour).unwrap_or_default();
    pass &= ok(
        "the fake LibreChat holds it, byte for byte",
        held.as_ref().is_some_and(|held| {
            held.iter()
                .any(|(name, data)| name == "harbour-notes.txt" && *data == sent_bytes)
        }),
    );
    shoot_main(dir, "s4-librechat-uploaded", cx).await;
    send("What does the harbour note say?", cx).await;
    pass &= ok(
        "the sent LibreChat message shows its file",
        shows_sent_file("harbour-notes.txt", cx).await,
    );
    let named = wait_for_turn_naming(&lc_url, &file_id, cx).await;
    pass &= ok("the turn names the file LibreChat holds", named);
    shoot_main(dir, "s4-librechat-sent", cx).await;

    // The Direct model named in a LibreChat chat: held on this Mac.
    pass &= ok(
        "New Chat is on the LibreChat model (for the `@` Direct note)",
        new_chat_on(&lc_model.id, cx).await,
    );
    wait_until(cx, Duration::from_secs(30), |cx| direct_model(cx).is_some()).await;
    let Some(direct) = cx.update(direct_model) else {
        return ok("the picker offers the Direct model", false);
    };
    let asked_before = lines(&log);
    let one = vec![heron.clone()];
    in_pane(cx, move |p, _, cx| {
        p.composer_store.update(cx, |c, cx| {
            c.set_mention(Some(direct), cx);
            c.add_paths(&one, cx);
        })
    });
    let on_mac = wait_until(cx, Duration::from_secs(30), |cx| {
        attachments(cx).is_some_and(|a| a.len() == 1 && a[0].on_device())
    })
    .await;
    pass &= ok(
        "a note for the `@` Direct model is held on this Mac",
        on_mac,
    );
    shoot_main(dir, "s4-librechat-at-direct-held", cx).await;
    send("What does the heron note say?", cx).await;
    pass &= ok(
        "the sent `@` Direct message shows its file",
        shows_sent_file("heron-notes-s4.txt", cx).await,
    );
    shoot_main(dir, "s4-direct-sent", cx).await;
    let carried = wait_until(cx, Duration::from_secs(30), {
        let log = log.clone();
        let marker = direct_marker.clone();
        move |_| {
            lines(&log) > asked_before
                && requests(&log)
                    .iter()
                    .any(|r| r.to_string().contains(&marker))
        }
    })
    .await;
    pass &= ok("the Direct endpoint's request carries the note", carried);
    pass &= ok(
        "and no Direct request carries the LibreChat note",
        !requests(&log)
            .iter()
            .any(|r| r.to_string().contains(&lc_marker)),
    );
    let held = held_files(&lc_url, cx).await;
    pass &= ok(
        "and the fake LibreChat never got it",
        held.is_some_and(|held| !held.iter().any(|(name, _)| name.starts_with("heron-notes"))),
    );

    // Back on Open WebUI: the note goes there, and never to LibreChat.
    // Asked over the LibreChat account in charge, as Settings asks it.
    let switched = match owui_account {
        Some(id) => rpc
            .call::<methods::AccountsSwitch>(&AccountRef {
                account_id: id,
                force: true,
                asked_over: lc_account,
            })
            .await
            .inspect_err(|e| log::warn!("accounts.switch: {e}"))
            .is_ok(),
        None => false,
    };
    pass &= ok("the Open WebUI account is in charge again", switched);
    if !switched {
        // The note would go with a LibreChat message: not this check.
        return false;
    }
    pass &= ok("models.list answered again", wait_models(cx).await);
    pass &= ok(
        "New Chat is on the Open WebUI model",
        new_chat_on(&owui_model, cx).await,
    );
    clear_attachments(cx);
    let one = vec![egret.clone()];
    in_pane(cx, move |p, _, cx| {
        p.composer_store.update(cx, |c, cx| c.add_paths(&one, cx))
    });
    let up = wait_until(cx, Duration::from_secs(30), |cx| done_id(cx).is_some()).await;
    pass &= ok("the note goes up for the Open WebUI model", up);
    let after = server_files(&rpc).await;
    pass &= ok(
        "the server's list grew by that file",
        after.is_some_and(|a| a.len() == before.len() + 1),
    );
    shoot_main(dir, "s4-openwebui-uploaded", cx).await;
    send("What does the egret note say?", cx).await;
    pass &= ok(
        "the sent Open WebUI message shows its file",
        shows_sent_file("egret-notes-s4.txt", cx).await,
    );
    shoot_main(dir, "s4-openwebui-sent", cx).await;
    // Read once everything was sent: the LibreChat note alone, still.
    let held = held_files(&lc_url, cx).await;
    pass &= ok(
        "the fake LibreChat holds the LibreChat note alone",
        held.is_some_and(|held| {
            held.len() == 1 && held.iter().all(|(name, _)| name == "harbour-notes.txt")
        }),
    );
    pass
}

/// Waits until the open chat's newest sent message shows a file `name`.
async fn shows_sent_file(name: &str, cx: &mut AsyncApp) -> bool {
    let name = name.to_string();
    wait_until(cx, Duration::from_secs(20), move |cx| {
        chat_store(cx).is_some_and(|store| {
            store
                .read(cx)
                .messages()
                .iter()
                .rev()
                .find(|m| m.role == "user")
                .is_some_and(|m| m.files.iter().any(|f| f.name == name))
        })
    })
    .await
}

fn librechat_model(cx: &mut App) -> Option<ModelSummary> {
    pane(cx)?
        .read(cx)
        .composer_store
        .read(cx)
        .models
        .as_ref()?
        .models
        .iter()
        .find(|m| m.id.starts_with("librechat:"))
        .cloned()
}

/// The id of the one file shown, once it is attached.
fn done_id(cx: &mut App) -> Option<String> {
    let shown = attachments(cx)?;
    match &shown.first()?.state {
        UploadState::Done { file_id } if shown.len() == 1 => Some(file_id.clone()),
        _ => None,
    }
}

/// The files the fake LibreChat holds, by name, with a small one's bytes;
/// None when its state cannot be read.
async fn held_files(url: &str, cx: &mut AsyncApp) -> Option<Vec<(String, Vec<u8>)>> {
    use base64::Engine as _;
    let state = fake_state(url, cx).await?;
    let files = state["files"].as_array()?;
    Some(
        files
            .iter()
            .map(|f| {
                let name = f["filename"].as_str().unwrap_or_default().to_string();
                let data = f["data"]
                    .as_str()
                    .and_then(|d| base64::engine::general_purpose::STANDARD.decode(d).ok())
                    .unwrap_or_default();
                (name, data)
            })
            .collect(),
    )
}

/// Waits until a turn the fake LibreChat took names `file_id` in `files`.
async fn wait_for_turn_naming(url: &str, file_id: &str, cx: &mut AsyncApp) -> bool {
    for _ in 0..60 {
        if let Some(state) = fake_state(url, cx).await
            && state["turns"]
                .as_array()
                .is_some_and(|turns| turns.iter().any(|t| names_file(t, file_id)))
        {
            return true;
        }
        cx.background_executor()
            .timer(Duration::from_millis(500))
            .await;
    }
    false
}

/// Whether a turn body names `file_id` in any `files` list it holds.
fn names_file(turn: &Value, file_id: &str) -> bool {
    match turn {
        Value::Object(map) => map.iter().any(|(k, v)| {
            (k == "files"
                && v.as_array().is_some_and(|files| {
                    files.iter().any(|f| f["file_id"].as_str() == Some(file_id))
                }))
                || names_file(v, file_id)
        }),
        Value::Array(items) => items.iter().any(|v| names_file(v, file_id)),
        _ => false,
    }
}
