//! `--e2e attachments-direct`: where an attached file's bytes go, checked
//! from the receiving end. Signed in to the local Open WebUI, with the fake
//! model also saved as a Direct connection:
//!
//! * On a chat with the Direct model, a text file and a PNG added by path
//!   (as the plus panel and a drop add them) and a pasted PNG are held on
//!   this Mac ("On this Mac"), and the server's file list (`files.list`)
//!   does not grow. Sent, the Direct endpoint's request (its log) carries
//!   the note's marker and the PNG, matched by its SHA-256; the server
//!   still has no new file. A file the model does not read is refused with
//!   its sentence.
//! * A file held for the Direct model is left out once the chat's model is
//!   an Open WebUI one.
//! * On a chat with an Open WebUI model, a file goes up (the list grows by
//!   that one). With the Direct model named for the message (`@`) it is
//!   left out, Send waits, and a Send then reaches neither the server nor
//!   the Direct endpoint. With the `@` model gone it is attached again.
//!
//! The files are invented here, each with its own marker. Waits end on what
//! they wait for (a state, a logged request), not on a fixed time.

use std::path::{Path, PathBuf};
use std::time::Duration;

use conduit_protocol::{
    ComposerSearch, DirectApiMode, DirectConnectionEdit, DirectKind, ModelSummary, methods,
};
use gpui_kit::{App, AsyncApp, Entity, Image, ImageFormat};

use super::chat::{in_pane, pane, send, sign_in, wait_models};
use super::*;
use crate::l10n::ActiveL10n as _;
use crate::stores::composer::{Attachment, ComposerStore, Refusal, UploadState};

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

/// [`PNG`]'s SHA-256, as the fake model logs a picture it was sent.
const PNG_SHA256: &str = "abc58d5127d7cdf313beb9ec8ee839860a9c6bfbc48c8b8eb6a3f7d8bb63de6f";

pub async fn run(inputs: &E2eInputs, dir: &Path, cx: &mut AsyncApp) -> bool {
    let (Some((url, email, password)), Some(openai), Some(log)) = (
        inputs.owui(),
        inputs.get("FAKE_OPENAI_URL"),
        inputs.get("FAKE_MODEL_LOG").map(PathBuf::from),
    ) else {
        return ok(NO_SERVER, false);
    };
    let mut pass = sign_in(&url, &email, &password, cx).await;
    pass &= ok("models.list answered", wait_models(cx).await);
    let Some(owui_model) = cx.update(shown_model) else {
        return ok("an Open WebUI model is selected", false);
    };
    let rpc = cx.update(|cx| cx.global::<AppState>().stores.connection.read(cx).rpc());
    let saved = save_direct(&rpc, openai).await;
    pass &= ok("the fake model is saved as a Direct connection", saved);
    in_pane(cx, |p, _, cx| {
        p.composer_store.update(cx, |c, cx| c.refresh_models(cx))
    });
    wait_until(cx, Duration::from_secs(30), |cx| direct_model(cx).is_some()).await;
    let Some(direct) = cx.update(direct_model) else {
        return ok("the picker offers the Direct model", false);
    };

    let files = folder();
    // One marker for the Direct chat's note, another for the Open WebUI
    // chat's: the server's uploads may hold only the second.
    let marker = format!("ZQX-S3-DIRECT-{}", std::process::id());
    let owui_marker = format!("ZQX-S3-OWUI-{}", std::process::id());
    let notes = files.join("heron-notes.txt");
    let owui_notes = files.join("egret-notes.txt");
    let wait_marker = format!("ZQX-S3-WAIT-{}", std::process::id());
    let wait_notes = files.join("wren-notes.txt");
    let limit_marker = format!("ZQX-S3-LIMIT-{}", std::process::id());
    let limit_notes = files.join("tern-notes.txt");
    let fours: Vec<PathBuf> = (1..=4)
        .map(|i| files.join(format!("count-{i}.txt")))
        .collect();
    let tile = files.join("teal-tile.png");
    let seeds = files.join("seed-list.zip");
    let written = std::fs::write(&notes, format!("Heron count at dawn. {marker}\n")).is_ok()
        && std::fs::write(&owui_notes, format!("Egret count at dusk. {owui_marker}\n")).is_ok()
        && std::fs::write(&wait_notes, format!("Wren count at noon. {wait_marker}\n")).is_ok()
        && std::fs::write(&limit_notes, format!("Tern count at sea. {limit_marker}\n")).is_ok()
        && fours
            .iter()
            .all(|f| std::fs::write(f, "A count.\n").is_ok())
        && std::fs::write(&tile, PNG).is_ok()
        && std::fs::write(&seeds, b"PK not a document").is_ok();
    pass &= ok("the synthetic files are written", written);
    let before = server_files(&rpc).await;
    pass &= ok("the server's file list is read", before.is_some());
    let before = before.unwrap_or_default();

    // A chat with the Direct model: the files stay on this Mac.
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
    let held = wait_until(cx, Duration::from_secs(30), |cx| {
        attachments(cx).is_some_and(|a| a.len() == 3 && a.iter().all(Attachment::on_device))
    })
    .await;
    pass &= ok("the three files are held on this Mac", held);
    shoot_main(dir, "s3-direct-on-this-mac", cx).await;
    pass &= ok(
        "no file reached Open WebUI from the Direct chat",
        server_files(&rpc).await.as_ref() == Some(&before),
    );
    // A file the model does not read: refused, with what to do.
    let one = vec![seeds.clone()];
    in_pane(cx, move |p, _, cx| {
        p.composer_store.update(cx, |c, cx| c.add_paths(&one, cx))
    });
    let unsupported = cx.update(|cx| cx.l10n().desktop_direct_file_unsupported("seed-list.zip"));
    let said = wait_until(cx, Duration::from_secs(30), |cx| {
        toasts(cx).contains(&unsupported)
    })
    .await;
    pass &= ok("a file the model does not read is refused, saying so", said);
    shoot_main(dir, "s3-direct-refused", cx).await;
    in_pane(cx, |p, _, cx| {
        p.composer_store.update(cx, |c, cx| {
            let failed: Vec<u64> = c
                .attachments
                .iter()
                .filter(|a| a.failed())
                .map(|a| a.local_id)
                .collect();
            for id in failed {
                c.remove_attachment(id, cx);
            }
        })
    });
    // Sent: the Direct endpoint gets the note's words and the picture.
    let asked_before = lines(&log);
    const ASK: &str = "What do the heron notes say?";
    send(ASK, cx).await;
    let reached = wait_until(cx, Duration::from_secs(60), |_| {
        requests(&log)
            .iter()
            .skip(asked_before)
            .any(|r| r["user"].as_str().is_some_and(|u| u.contains(&marker)))
    })
    .await;
    pass &= ok("the Direct endpoint got the message with the note", reached);
    let request = requests(&log)
        .into_iter()
        .skip(asked_before)
        .find(|r| r["user"].as_str().is_some_and(|u| u.contains(&marker)));
    let pictures: Vec<String> = request
        .as_ref()
        .and_then(|r| r["images"].as_array().cloned())
        .unwrap_or_default()
        .iter()
        .filter_map(|v| v.as_str().map(str::to_string))
        .collect();
    pass &= ok(
        &format!("the PNG reached it, matched by its SHA-256 ({PNG_SHA256})"),
        pictures.iter().any(|p| p == PNG_SHA256),
    );
    pass &= ok(
        "the request went to the Direct model",
        request
            .as_ref()
            .and_then(|r| r["model"].as_str())
            .is_some_and(|m| m.ends_with(MODEL)),
    );
    pass &= ok(
        "still no file on Open WebUI",
        server_files(&rpc).await.as_ref() == Some(&before),
    );

    // A file held for the Direct model, then an Open WebUI model picked: it
    // is left out (and let go on the daemon), never uploaded.
    pass &= ok(
        "New Chat is on the Direct model again",
        new_chat_on(&direct.id, cx).await,
    );
    let one = vec![notes.clone()];
    in_pane(cx, move |p, _, cx| {
        p.composer_store.update(cx, |c, cx| c.add_paths(&one, cx))
    });
    let held = wait_until(cx, Duration::from_secs(30), |cx| {
        attachments(cx).is_some_and(|a| a.len() == 1 && a[0].on_device())
    })
    .await;
    pass &= ok("held on this Mac", held);
    let picked = owui_model.clone();
    in_pane(cx, move |p, _, cx| {
        p.composer_store
            .update(cx, |c, cx| c.select_model(&picked, cx))
    });
    let left_out = wait_until(cx, Duration::from_secs(30), |cx| {
        attachments(cx)
            .is_some_and(|a| a.len() == 1 && a[0].refusal() == Some(Refusal::NotYetForModel))
    })
    .await;
    pass &= ok("left out once an Open WebUI model is picked", left_out);
    pass &= ok(
        "and never uploaded there",
        server_files(&rpc).await.as_ref() == Some(&before),
    );
    clear_attachments(cx);

    // Review (4875467540): a fifth document refused for the Direct model's
    // limit, an Open WebUI model picked, another file removed: the refused
    // one is not sent to Open WebUI on its own (the driver checks its marker
    // is in no upload).
    pass &= ok(
        "New Chat is on the Direct model (for the limit)",
        new_chat_on(&direct.id, cx).await,
    );
    let five: Vec<PathBuf> = fours.iter().cloned().chain([limit_notes.clone()]).collect();
    in_pane(cx, move |p, _, cx| {
        p.composer_store.update(cx, |c, cx| c.add_paths(&five, cx))
    });
    let over = wait_until(cx, Duration::from_secs(30), |cx| {
        attachments(cx).is_some_and(|a| {
            a.len() == 5
                && a.iter().filter(|a| a.on_device()).count() == 4
                && a.iter().any(|a| a.name == "tern-notes.txt" && a.failed())
        })
    })
    .await;
    pass &= ok("the fifth document is refused for the limit", over);
    let picked = owui_model.clone();
    in_pane(cx, move |p, _, cx| {
        p.composer_store
            .update(cx, |c, cx| c.select_model(&picked, cx))
    });
    wait_until(cx, Duration::from_secs(30), |cx| {
        composer(cx).is_some_and(|c| c.read(cx).models_settled())
    })
    .await;
    in_pane(cx, |p, _, cx| {
        p.composer_store.update(cx, |c, cx| {
            if let Some(first) = c.attachments.first().map(|a| a.local_id) {
                c.remove_attachment(first, cx);
            }
        })
    });
    let stays = wait_until(cx, Duration::from_secs(30), |cx| {
        attachments(cx).is_some_and(|a| {
            a.len() == 4 && a.iter().any(|a| a.name == "tern-notes.txt" && a.failed())
        })
    })
    .await;
    pass &= ok(
        "the refused document stays left out once another goes",
        stays,
    );
    pass &= ok(
        "and nothing reached Open WebUI",
        server_files(&rpc).await.as_ref() == Some(&before),
    );
    clear_attachments(cx);

    // Review (4873525383): on an Open WebUI chat, a file added for an `@`
    // Direct model whose verdict has not come, then the `@` taken away: it
    // is left out, never uploaded (the driver checks the server's uploads
    // hold its marker nowhere).
    pass &= ok(
        "New Chat is on the Open WebUI model (for the `@` file)",
        new_chat_on(&owui_model, cx).await,
    );
    let named = direct.clone();
    let one = vec![wait_notes.clone()];
    in_pane(cx, move |p, _, cx| {
        p.composer_store.update(cx, |c, cx| {
            c.set_mention(Some(named), cx);
            c.add_paths(&one, cx);
            c.set_mention(None, cx);
        })
    });
    let left_out = wait_until(cx, Duration::from_secs(30), |cx| {
        attachments(cx)
            .is_some_and(|a| a.len() == 1 && a[0].refusal() == Some(Refusal::NotYetForModel))
    })
    .await;
    pass &= ok(
        "a file added for an `@` model taken away before its verdict is left out",
        left_out,
    );
    pass &= ok(
        "and never uploaded to Open WebUI",
        server_files(&rpc).await.as_ref() == Some(&before),
    );
    shoot_main(dir, "s3-at-model-gone-left-out", cx).await;
    // Review (4877531598): Try Again clicked for the `@` Direct model while
    // its verdict is out, then the `@` taken away: left out again, never
    // sent where the message goes now (the same marker, in no upload).
    let named = direct.clone();
    in_pane(cx, move |p, _, cx| {
        p.composer_store.update(cx, |c, cx| {
            let id = c.attachments[0].local_id;
            c.set_mention(Some(named), cx);
            c.retry_attachment(id, cx);
            c.set_mention(None, cx);
        })
    });
    let again = wait_until(cx, Duration::from_secs(30), |cx| {
        attachments(cx)
            .is_some_and(|a| a.len() == 1 && a[0].refusal() == Some(Refusal::NotYetForModel))
    })
    .await;
    pass &= ok(
        "Try Again for an `@` model taken away before its verdict leaves it out again",
        again,
    );
    pass &= ok(
        "and still never uploaded to Open WebUI",
        server_files(&rpc).await.as_ref() == Some(&before),
    );
    clear_attachments(cx);

    // A chat with an Open WebUI model: the file goes up there, and never
    // rides along to the Direct model named for the message.
    pass &= ok(
        "New Chat is on the Open WebUI model",
        new_chat_on(&owui_model, cx).await,
    );
    let one = vec![owui_notes.clone()];
    in_pane(cx, move |p, _, cx| {
        p.composer_store.update(cx, |c, cx| c.add_paths(&one, cx))
    });
    let uploaded = wait_until(cx, Duration::from_secs(30), |cx| {
        attachments(cx).is_some_and(|a| {
            a.iter()
                .any(|a| matches!(a.state, UploadState::Done { .. }))
        })
    })
    .await;
    pass &= ok("the file goes up for the Open WebUI model", uploaded);
    // A list that cannot be read says nothing about what reached it: the
    // checks below fail then, not compare against an empty one.
    let with_one = server_files(&rpc).await;
    pass &= ok("the server's file list is read again", with_one.is_some());
    let with_one = with_one.unwrap_or_default();
    pass &= ok(
        "the server's list grew by that file",
        with_one.len() == before.len() + 1,
    );
    shoot_main(dir, "s3-openwebui-uploaded", cx).await;
    let named = direct.clone();
    in_pane(cx, move |p, _, cx| {
        p.composer_store
            .update(cx, |c, cx| c.set_mention(Some(named), cx))
    });
    let left_out = wait_until(cx, Duration::from_secs(30), |cx| {
        attachments(cx).is_some_and(|a| {
            a.iter()
                .any(|a| a.refusal() == Some(Refusal::OpenWebUiOnly))
        })
    })
    .await;
    pass &= ok(
        "the Open WebUI file is left out for the Direct model",
        left_out,
    );
    const ASK_TOO: &str = "What does the heron note say?";
    in_pane(cx, |p, window, cx| {
        p.composer
            .update(cx, |c, cx| c.set_text(ASK_TOO, window, cx))
    });
    let blocked =
        cx.update(|cx| pane(cx).is_some_and(|p| !p.read(cx).composer.read(cx).can_send(cx)));
    pass &= ok("Send waits while the file is left out", blocked);
    shoot_main(dir, "s3-left-out-send-waits", cx).await;
    // Send anyway (Enter): refused while the file is shown left out.
    let asked_before = lines(&log);
    send(ASK_TOO, cx).await;
    let unsent = in_pane(cx, |p, _, cx| p.composer.read(cx).text(cx) == ASK_TOO).unwrap_or(false);
    pass &= ok("the words stay in the composer, unsent", unsent);
    pass &= ok(
        "nothing more reached Open WebUI",
        server_files(&rpc).await.as_ref() == Some(&with_one),
    );
    pass &= ok(
        "the Direct endpoint got no request",
        lines(&log) == asked_before,
    );
    in_pane(cx, |p, _, cx| {
        p.composer_store.update(cx, |c, cx| c.set_mention(None, cx))
    });
    let back = wait_until(cx, Duration::from_secs(30), |cx| {
        attachments(cx).is_some_and(|a| {
            a.iter()
                .any(|a| matches!(a.state, UploadState::Done { .. }))
        })
    })
    .await;
    pass &= ok("attached again for the Open WebUI model", back);
    pass
}

pub(super) fn attachments(cx: &mut App) -> Option<Vec<Attachment>> {
    Some(composer(cx)?.read(cx).attachments.clone())
}

/// Removes every file shown, as Remove does.
pub(super) fn clear_attachments(cx: &mut AsyncApp) {
    in_pane(cx, |p, _, cx| {
        p.composer_store.update(cx, |c, cx| {
            let ids: Vec<u64> = c.attachments.iter().map(|a| a.local_id).collect();
            for id in ids {
                c.remove_attachment(id, cx);
            }
        })
    });
}

/// The fake model's logged requests, each a JSON object.
pub(super) fn requests(log: &Path) -> Vec<serde_json::Value> {
    std::fs::read_to_string(log)
        .unwrap_or_default()
        .lines()
        .filter_map(|l| serde_json::from_str(l).ok())
        .collect()
}

fn composer(cx: &mut App) -> Option<Entity<ComposerStore>> {
    Some(pane(cx)?.read(cx).composer_store.clone())
}

pub(super) fn shown_model(cx: &mut App) -> Option<String> {
    composer(cx)?
        .read(cx)
        .selected_model()
        .map(|m| m.id.clone())
}

pub(super) fn direct_model(cx: &mut App) -> Option<ModelSummary> {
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
pub(super) async fn new_chat_on(model: &str, cx: &mut AsyncApp) -> bool {
    let nav = cx.update(|cx| cx.global::<AppState>().stores.navigation.clone());
    nav.update(cx, |n, cx| n.new_chat(false, cx));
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
pub(super) async fn server_files(rpc: &crate::stores::rpc::Rpc) -> Option<Vec<String>> {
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

pub(super) fn lines(log: &Path) -> usize {
    std::fs::read_to_string(log).map_or(0, |s| s.lines().count())
}

/// A folder of this run's own for the invented files.
pub(super) fn folder() -> PathBuf {
    let dir = std::env::temp_dir().join(format!("conduit-e2e-attachments-{}", std::process::id()));
    let _ = std::fs::create_dir_all(&dir);
    dir
}

/// The fake model saved as a Direct connection ([`PROVIDER`]).
pub(super) async fn save_direct(rpc: &crate::stores::rpc::Rpc, openai: String) -> bool {
    rpc.call::<methods::DirectSave>(&DirectConnectionEdit {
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
        allow_plain_http: false,
        filled_with: None,
    })
    .await
    .is_ok_and(|l| l.connections.iter().any(|c| c.name == PROVIDER))
}
