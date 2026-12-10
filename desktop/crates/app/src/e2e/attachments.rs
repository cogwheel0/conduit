//! `--e2e attachments-direct`: where an attached file's bytes go, checked
//! from the server's side. Signed in to the local Open WebUI, with the fake
//! model saved as a Direct connection:
//!
//! * On a chat with the Direct model, a text file and a PNG added by path
//!   (as the plus panel and a drop add them) and a pasted PNG are refused
//!   with the notice (or held, then refused once New Chat's pick settles);
//!   none is taken for the model, and the server's file list
//!   (`files.list`, read from the server) does not grow.
//! * On a chat with an Open WebUI model, a file goes up (the list grows by
//!   that one). With the Direct model named for the message (`@`) it is
//!   left out, Send waits, and a Send then reaches neither the server nor
//!   the Direct endpoint (its request log). With the `@` model gone it is
//!   attached again.
//!
//! The files are invented here, each with its own marker.

use std::path::{Path, PathBuf};
use std::time::Duration;

use conduit_protocol::{
    ComposerSearch, DirectApiMode, DirectConnectionEdit, DirectKind, ModelSummary, methods,
};
use gpui_kit::{App, AsyncApp, Entity, Image, ImageFormat};

use super::chat::{in_pane, pane, send, sign_in, wait_models};
use super::*;
use crate::l10n::ActiveL10n as _;
use crate::stores::composer::{ComposerStore, Refusal, UploadState};

const PROVIDER: &str = "Routing probe";
const MODEL: &str = "probe-direct";

/// A 1×1 PNG.
const PNG: &[u8] = &[
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4,
    0x89, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0x60, 0x60, 0x60, 0xf8,
    0x0f, 0x00, 0x01, 0x04, 0x01, 0x00, 0x5f, 0xe5, 0xc3, 0x4b, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45,
    0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
];

pub async fn run(inputs: &E2eInputs, dir: &Path, cx: &mut AsyncApp) -> bool {
    let (Some((url, email, password)), Some(openai)) =
        (inputs.owui(), inputs.get("FAKE_OPENAI_URL"))
    else {
        return ok(NO_SERVER, false);
    };
    let log = inputs.get("FAKE_MODEL_LOG").map(PathBuf::from);
    let mut pass = sign_in(&url, &email, &password, cx).await;
    pass &= ok("models.list answered", wait_models(cx).await);
    let Some(owui_model) = cx.update(shown_model) else {
        return ok("an Open WebUI model is selected", false);
    };
    let rpc = cx.update(|cx| cx.global::<AppState>().stores.connection.read(cx).rpc());
    let saved = rpc
        .call::<methods::DirectSave>(&DirectConnectionEdit {
            id: None,
            name: PROVIDER.into(),
            kind: DirectKind::Openai,
            base_url: openai,
            api_mode: DirectApiMode::Chat,
            api_version: None,
            api_key_header: false,
            model_id_prefix: None,
            enabled: true,
            open_web_ui: false,
            api_key: None,
            custom_headers: None,
            manual_model_ids: vec![MODEL.into()],
            allow_self_signed_certificates: false,
            tailscale_routing: "auto".into(),
            tags: vec![],
            certificate_pem: None,
            certificate_label: None,
            private_key_pem: None,
            private_key_label: None,
            private_key_password: None,
        })
        .await
        .is_ok_and(|l| l.connections.iter().any(|c| c.name == PROVIDER));
    pass &= ok("the fake model is saved as a Direct connection", saved);
    in_pane(cx, |p, _, cx| {
        p.composer_store.update(cx, |c, cx| c.refresh_models(cx))
    });
    wait_until(cx, Duration::from_secs(30), |cx| direct_model(cx).is_some()).await;
    let Some(direct) = cx.update(direct_model) else {
        return ok("the picker offers the Direct model", false);
    };

    let files = folder();
    let marker = format!("ZQX-S1-{}", std::process::id());
    let notes = files.join("heron-notes.txt");
    let tile = files.join("teal-tile.png");
    let written = std::fs::write(&notes, format!("Heron count at dawn. {marker}\n")).is_ok()
        && std::fs::write(&tile, PNG).is_ok();
    pass &= ok("the synthetic files are written", written);
    let before = server_files(&rpc).await;
    pass &= ok("the server's file list is read", before.is_some());
    let before = before.unwrap_or_default();
    let requests_before = log.as_deref().map(lines);

    // A chat with the Direct model: every file refused, none uploaded.
    pass &= ok(
        "New Chat is on the Direct model",
        new_chat_on(&direct.id, cx).await,
    );
    let paths = vec![notes.clone(), tile.clone()];
    in_pane(cx, move |p, _, cx| {
        p.composer_store.update(cx, |c, cx| {
            c.add_paths(&paths, cx);
            c.add_image(&Image::from_bytes(ImageFormat::Png, PNG.to_vec()), cx);
        })
    });
    settle(cx, 1500).await;
    let notice = cx.update(|cx| cx.l10n().desktop_direct_files_unavailable());
    // Refused at once, or (added while New Chat's pick still settled) held
    // and refused once it did: either way nothing is taken for the model.
    let (refused, takes) = cx.update(|cx| {
        composer(cx).map_or((false, true), |c| {
            let c = c.read(cx);
            let refused = c
                .attachments
                .iter()
                .all(|a| a.refusal() == Some(Refusal::NotYetForModel));
            (refused, c.takes_files())
        })
    });
    pass &= ok("no file is taken for the Direct model", refused);
    pass &= ok("the + menu offers no files", !takes);
    pass &= ok("the refusal says why", cx.update(toasts).contains(&notice));
    shoot_main(dir, "s1-direct-refused", cx).await;
    let after = server_files(&rpc).await.unwrap_or_default();
    pass &= ok(
        &format!(
            "no file reached Open WebUI from the Direct chat ({} → {})",
            before.len(),
            after.len()
        ),
        after == before,
    );
    // Removed, so the next chat starts with none.
    in_pane(cx, |p, _, cx| {
        p.composer_store.update(cx, |c, cx| {
            let ids: Vec<u64> = c.attachments.iter().map(|a| a.local_id).collect();
            for id in ids {
                c.remove_attachment(id, cx);
            }
        })
    });

    // A chat with an Open WebUI model: the file goes up there, and never
    // rides along to the Direct model named for the message.
    pass &= ok(
        "New Chat is on the Open WebUI model",
        new_chat_on(&owui_model, cx).await,
    );
    let one = vec![notes.clone()];
    in_pane(cx, move |p, _, cx| {
        p.composer_store.update(cx, |c, cx| c.add_paths(&one, cx))
    });
    let uploaded = wait_until(cx, Duration::from_secs(30), |cx| {
        composer(cx).is_some_and(|c| {
            c.read(cx)
                .attachments
                .iter()
                .any(|a| matches!(a.state, UploadState::Done { .. }))
        })
    })
    .await;
    pass &= ok("the file goes up for the Open WebUI model", uploaded);
    let with_one = server_files(&rpc).await.unwrap_or_default();
    pass &= ok(
        "the server's list grew by that file",
        with_one.len() == before.len() + 1,
    );
    let named = direct.clone();
    in_pane(cx, move |p, _, cx| {
        p.composer_store
            .update(cx, |c, cx| c.set_mention(Some(named), cx))
    });
    settle(cx, 600).await;
    let (left_out, blocked) = cx.update(|cx| {
        let left_out = composer(cx).is_some_and(|c| {
            c.read(cx)
                .attachments
                .iter()
                .any(|a| a.refusal() == Some(Refusal::OpenWebUiOnly))
        });
        let blocked = pane(cx).is_some_and(|p| !p.read(cx).composer.read(cx).can_send(cx));
        (left_out, blocked)
    });
    pass &= ok(
        "the Open WebUI file is left out for the Direct model",
        left_out,
    );
    // The text typed: Send shows, dimmed, while the file is left out.
    const ASK: &str = "What does the heron note say?";
    in_pane(cx, |p, window, cx| {
        p.composer.update(cx, |c, cx| c.set_text(ASK, window, cx))
    });
    settle(cx, 400).await;
    let blocked = blocked
        && cx.update(|cx| pane(cx).is_some_and(|p| !p.read(cx).composer.read(cx).can_send(cx)));
    shoot_main(dir, "s1-left-out-send-waits", cx).await;
    // Send anyway (Enter): refused while the file is shown left out.
    send(ASK, cx).await;
    settle(cx, 2000).await;
    pass &= ok("Send waits while the file is left out", blocked);
    pass &= ok(
        "nothing more reached Open WebUI",
        server_files(&rpc).await.unwrap_or_default() == with_one,
    );
    if let (Some(log), Some(n)) = (log.as_deref(), requests_before) {
        pass &= ok("the Direct endpoint got no request", lines(log) == n);
    }
    in_pane(cx, |p, _, cx| {
        p.composer_store.update(cx, |c, cx| c.set_mention(None, cx))
    });
    settle(cx, 600).await;
    let back = cx.update(|cx| {
        composer(cx).is_some_and(|c| {
            c.read(cx)
                .attachments
                .iter()
                .any(|a| matches!(a.state, UploadState::Done { .. }))
        })
    });
    pass &= ok("attached again for the Open WebUI model", back);
    // The Direct model picked for the chat: the file is left out at once,
    // before the pick's answer lands (read in the same turn as the pick).
    let picked = direct.id.clone();
    let at_once = in_pane(cx, move |p, _, cx| {
        p.composer_store.update(cx, |c, cx| {
            c.select_model(&picked, cx);
            !c.models_settled()
                && c.attachments
                    .iter()
                    .any(|a| a.refusal() == Some(Refusal::OpenWebUiOnly))
        })
    })
    .unwrap_or(false);
    pass &= ok(
        "left out as soon as the Direct model is picked, before its answer",
        at_once,
    );
    settle(cx, 1000).await;
    pass &= ok(
        "a pick reaches neither the server nor the Direct endpoint",
        server_files(&rpc).await.unwrap_or_default() == with_one
            && log
                .as_deref()
                .zip(requests_before)
                .is_none_or(|(log, n)| lines(log) == n),
    );
    pass
}

fn composer(cx: &mut App) -> Option<Entity<ComposerStore>> {
    Some(pane(cx)?.read(cx).composer_store.clone())
}

fn shown_model(cx: &mut App) -> Option<String> {
    composer(cx)?
        .read(cx)
        .selected_model()
        .map(|m| m.id.clone())
}

fn direct_model(cx: &mut App) -> Option<ModelSummary> {
    composer(cx)?
        .read(cx)
        .models
        .as_ref()?
        .models
        .iter()
        .find(|m| m.connection.as_deref() == Some(PROVIDER) && m.name.contains(MODEL))
        .cloned()
}

/// New Chat, with `model` picked in it as the model picker does.
async fn new_chat_on(model: &str, cx: &mut AsyncApp) -> bool {
    let nav = cx.update(|cx| cx.global::<AppState>().stores.navigation.clone());
    nav.update(cx, |n, cx| n.new_chat(false, cx));
    settle(cx, 400).await;
    let want = model.to_string();
    let chosen = want.clone();
    in_pane(cx, move |p, _, cx| {
        p.composer_store
            .update(cx, |c, cx| c.select_model(&chosen, cx))
    });
    // Shown at once, settled when the pick's answer lands: both.
    wait_until(cx, Duration::from_secs(20), move |cx| {
        shown_model(cx).as_deref() == Some(want.as_str())
            && composer(cx).is_some_and(|c| c.read(cx).models_settled())
    })
    .await
}

/// The ids of the account's files, as the server lists them.
async fn server_files(rpc: &crate::stores::rpc::Rpc) -> Option<Vec<String>> {
    let list = rpc
        .call::<methods::FilesList>(&ComposerSearch::default())
        .await
        .ok()?;
    let mut ids: Vec<_> = list.items.into_iter().map(|f| f.id).collect();
    ids.sort();
    Some(ids)
}

fn toasts(cx: &mut App) -> Vec<String> {
    let toasts = cx.global::<AppState>().stores.toasts.read(cx);
    toasts.toasts.iter().map(|t| t.message.clone()).collect()
}

fn lines(log: &Path) -> usize {
    std::fs::read_to_string(log).map_or(0, |s| s.lines().count())
}

/// A folder of this run's own for the invented files.
fn folder() -> PathBuf {
    let dir = std::env::temp_dir().join(format!("conduit-e2e-attachments-{}", std::process::id()));
    let _ = std::fs::create_dir_all(&dir);
    dir
}
