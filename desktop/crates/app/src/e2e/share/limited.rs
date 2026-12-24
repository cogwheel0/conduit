//! `--e2e share-limited`: Share Chat for an account the server lets make no
//! links (Open WebUI's `chat.share` off for users), signed in as the seeded
//! second user. With the permission on, Copy Link makes the chat's link;
//! with it off, that link is copied as it is (no publish, which the host
//! refuses), and once it is deleted the sheet offers no Copy and says why.
//! The states no local server can give (a chat kept on this Mac, a Hermes
//! chat, a temporary one, a refused publish) are shown from the daemon's
//! answers put in the sheet, for their captures and labels.
//!
//! The permission is put back on at the end, whatever happened.

use std::path::Path;
use std::time::Duration;

use conduit_protocol::{ChatShare, ChatShareUnavailable};
use gpui_kit::{AsyncApp, Entity};

use crate::e2e::channels::peer;
use crate::e2e::chat::sign_in;
use crate::e2e::{E2eInputs, NO_SERVER, ax, has, in_main, ok, settle, wait_until};
use crate::l10n::{ActiveL10n as _, L10n};
use crate::smoke::shoot_both_modes;
use crate::views::chat::share_sheet::{self, ShareSheet};

fn open(chat: &str, cx: &mut AsyncApp) -> Option<Entity<ShareSheet>> {
    let id = chat.to_string();
    in_main(cx, move |_, window, cx| share_sheet::open(id, window, cx)).flatten()
}

/// Whether the sheet's read answered (a share, or a refusal).
async fn read(sheet: &Entity<ShareSheet>, cx: &mut AsyncApp) -> bool {
    wait_until(cx, Duration::from_secs(20), |cx| {
        let s = sheet.read(cx);
        !s.busy && (s.share.is_some() || s.failure.is_some())
    })
    .await
}

fn close(cx: &mut AsyncApp) {
    cx.update(crate::views::chat::sheets::close);
}

fn status(sheet: &Entity<ShareSheet>, cx: &mut AsyncApp) -> String {
    cx.update(|cx| sheet.read(cx).status_text(&L10n::new("en")))
}

/// Captures the sheet in both modes and reads its controls, with its
/// sentences (labels and alerts) as `role:label` too.
async fn look(name: &str, dir: &Path, cx: &mut AsyncApp) -> Vec<String> {
    settle(cx, 400).await;
    let Some(handle) = cx.update(|cx| crate::views::chat::sheets::handle(cx)) else {
        ok(&format!("{name}: the sheet shows"), false);
        return vec![];
    };
    shoot_both_modes(handle, dir, name, cx).await;
    let mut controls = ax(handle, name, dir, cx).await;
    let tree = cx
        .update(|cx| {
            handle
                .update(cx, |_, window, _| window.debug_a11y_tree_json())
                .ok()
                .flatten()
        })
        .and_then(|t| serde_json::from_str::<serde_json::Value>(&t).ok());
    for node in tree
        .as_ref()
        .and_then(|t| t.get("nodes"))
        .and_then(serde_json::Value::as_object)
        .into_iter()
        .flat_map(|n| n.values())
    {
        let aria = &node["aria"];
        if let (Some(role @ ("Label" | "Alert")), Some(label)) =
            (aria["role"].as_str(), aria["label"].as_str())
        {
            controls.push(format!("{role}:{label}"));
        }
    }
    controls
}

fn clipboard(cx: &mut AsyncApp) -> Option<String> {
    cx.update(|cx| cx.read_from_clipboard().and_then(|c| c.text()))
}

pub async fn run(inputs: &E2eInputs, dir: &Path, cx: &mut AsyncApp) -> bool {
    let (Some((url, _, _)), Some(email), Some(password)) = (
        inputs.owui(),
        inputs.get("OWUI_SECOND_EMAIL"),
        inputs.get("OWUI_SECOND_PASSWORD"),
    ) else {
        return ok(NO_SERVER, false);
    };
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or_default();
    let env = inputs.env_path.as_deref();
    let made = peer(env, &["chat", &format!("Ridge loop notes {stamp}")])
        .and_then(|v| v["id"].as_str().map(str::to_string));
    let mut pass = ok("Riley's chat is made (owui.sh peer chat)", made.is_some());
    pass &= ok(
        "chat.share is on",
        peer(env, &["chat-share", "on"]).is_some(),
    );
    let Some(chat) = made else {
        return pass;
    };
    pass &= sign_in(&url, &email, &password, cx).await;
    pass &= limited(&chat, env, (&url, &email, &password), dir, cx).await;
    pass &= given(dir, cx).await;
    close(cx);
    pass &= ok(
        "chat.share is on again",
        peer(env, &["chat-share", "on"]).is_some(),
    );
    pass
}

async fn limited(
    chat: &str,
    env: Option<&Path>,
    (url, email, password): (&str, &str, &str),
    dir: &Path,
    cx: &mut AsyncApp,
) -> bool {
    let l10n = L10n::new("en");
    let Some(sheet) = open(chat, cx) else {
        return ok("Share Chat opens", false);
    };
    let mut pass = ok("Share Chat reads the chat's link", read(&sheet, cx).await);
    pass &= ok(
        "with chat.share on, the account may make a link",
        cx.update(|cx| sheet.read(cx).can_publish()),
    );
    sheet.update(cx, |s, cx| s.copy_link(cx));
    let linked = wait_until(cx, Duration::from_secs(20), |cx| {
        let s = sheet.read(cx);
        !s.busy && s.linked() && s.copied
    })
    .await;
    pass &= ok("Copy Link made the link", linked);
    let first = cx.update(|cx| sheet.read(cx).share.as_ref().and_then(|s| s.url.clone()));
    close(cx);
    settle(cx, 800).await;

    // The core reads an account's permissions when it signs in.
    pass &= ok(
        "chat.share is off",
        peer(env, &["chat-share", "off"]).is_some(),
    );
    pass &= sign_in(url, email, password, cx).await;
    let Some(sheet) = open(chat, cx) else {
        return ok("Share Chat opens again", false);
    };
    pass &= ok("Share Chat reads it again", read(&sheet, cx).await);
    let (may, linked, failure) = cx.update(|cx| {
        let s = sheet.read(cx);
        (s.can_publish(), s.linked(), s.failure.clone())
    });
    pass &= ok(
        &format!("with chat.share off, the link shows and may not be updated ({failure:?})"),
        !may && linked && failure.is_none(),
    );
    pass &= ok(
        "it says the link is copied as it is",
        status(&sheet, cx) == l10n.desktop_share_chat_copy_only(),
    );
    let controls = look("share-copy-only", dir, cx).await;
    pass &= ok(
        &format!("Copy Link is offered, not Update and Copy Link ({controls:?})"),
        has(&controls, "Button", "Copy Link") && !has(&controls, "Button", "Update and Copy Link"),
    );
    pass &= ok(
        "the sentence is read out",
        has(&controls, "Label", &l10n.desktop_share_chat_copy_only()),
    );
    cx.update(|cx| cx.write_to_clipboard(gpui_kit::ClipboardItem::new_string("-".into())));
    sheet.update(cx, |s, cx| s.copy_link(cx));
    settle(cx, 800).await;
    let (copied, failure) = cx.update(|cx| {
        let s = sheet.read(cx);
        (s.copied, s.failure.clone())
    });
    pass &= ok(
        &format!("Copy Link copies the link without publishing ({failure:?})"),
        copied && failure.is_none() && clipboard(cx) == first && first.is_some(),
    );

    pass &= fullest_with_a_refusal(&sheet, dir, cx).await;
    sheet.update(cx, |s, cx| s.delete_link(cx));
    let gone = wait_until(cx, Duration::from_secs(20), |cx| {
        let s = sheet.read(cx);
        !s.busy && !s.linked()
    })
    .await;
    pass &= ok("Delete This Link still deletes it", gone);
    pass &= ok(
        "with no link, it says the account can't share",
        status(&sheet, cx) == l10n.library_access_account_cant_share(),
    );
    let controls = look("share-cant-publish", dir, cx).await;
    pass &= ok(
        &format!("no Copy Link is offered ({controls:?})"),
        !has(&controls, "Button", "Copy Link") && has(&controls, "Button", "Done"),
    );
    pass &= ok(
        "the sentence is read out",
        has(
            &controls,
            "Label",
            &l10n.library_access_account_cant_share(),
        ),
    );
    close(cx);
    settle(cx, 800).await;
    pass
}

/// The daemon's other answers, put in the sheet as it would get them.
async fn given(dir: &Path, cx: &mut AsyncApp) -> bool {
    let l10n = L10n::new("en");
    let mut pass = true;
    for (why, name) in [
        (ChatShareUnavailable::OnDevice, "share-on-device"),
        (ChatShareUnavailable::Temporary, "share-temporary"),
        (ChatShareUnavailable::Hermes, "share-hermes"),
        (ChatShareUnavailable::Unsent, "share-unsent"),
    ] {
        let Some(sheet) = open("given", cx) else {
            return ok("Share Chat opens", false);
        };
        read(&sheet, cx).await;
        sheet.update(cx, |s, cx| {
            s.failure = None;
            s.share = Some(ChatShare {
                chat_id: "given".into(),
                share_id: None,
                url: None,
                audience: None,
                unavailable: Some(why),
                confirmed: false,
                can_publish: false,
                audience_offered: false,
            });
            cx.notify();
        });
        let sentence = share_sheet::unavailable_text(why, &l10n);
        let controls = look(name, dir, cx).await;
        pass &= ok(
            &format!("{why:?}: its sentence, and no Copy ({controls:?})"),
            has(&controls, "Label", &sentence) && !has(&controls, "Button", "Copy Link"),
        );
        close(cx);
        settle(cx, 800).await;
    }
    let Some(sheet) = open("given", cx) else {
        return ok("Share Chat opens", false);
    };
    read(&sheet, cx).await;
    let refused = conduit_daemon::protocol::error("rpc.unauthorized", "refused");
    sheet.update(cx, |s, cx| {
        s.failure = Some(share_sheet::failure_text(&refused, cx.l10n()));
        cx.notify();
    });
    let controls = look("share-refused", dir, cx).await;
    pass &= ok(
        &format!("a refusal is said, as an alert ({controls:?})"),
        has(
            &controls,
            "Alert",
            &l10n.library_access_account_cant_share(),
        ),
    );
    close(cx);
    settle(cx, 800).await;
    pass
}

/// The sheet at its fullest (a link, its address, Copy and Share…, Who Has
/// Access, Delete This Link) with the longest refusal any locale has: the
/// rows stay above Done, and Delete can still be reached.
async fn fullest_with_a_refusal(sheet: &Entity<ShareSheet>, dir: &Path, cx: &mut AsyncApp) -> bool {
    let longest = crate::l10n::LOCALES
        .iter()
        .map(|locale| L10n::new(locale))
        .flat_map(|l| {
            [
                l.desktop_share_chat_account_changed(),
                l.desktop_share_chat_unsupported(),
                l.desktop_share_failed(),
                l.library_access_account_cant_share(),
            ]
        })
        .max_by_key(|t| t.chars().count())
        .unwrap_or_default();
    sheet.update(cx, |s, cx| {
        s.failure = Some(longest.clone());
        cx.notify();
    });
    let controls = look("share-fullest-refused", dir, cx).await;
    sheet.update(cx, |s, cx| {
        s.failure = None;
        cx.notify();
    });
    ok(
        &format!("at its fullest with a refusal, every control is there ({controls:?})"),
        has(&controls, "Alert", &longest)
            && has(&controls, "Button", "Delete")
            && has(&controls, "Button", "Done"),
    )
}
