//! The Hermes pass's read state, on the fake Hermes server (which keeps it
//! as the API server does): unread sessions show their dots and Mark All as
//! Read is offered; it clears them, one the server refuses keeps its dot
//! and a toast says so, and they stay as they were once the window has
//! reconnected to a restarted daemon. Group Chat rooms are a Desktop
//! Gateway's, which the fake is not: they are not in this pass.

use std::process::Command;
use std::time::Duration;

use gpui_kit::{App, AsyncApp};

use super::{main_window, ok, settle, shoot_main, wait_until};
use crate::AppState;
use crate::stores::navigation::Area;
use crate::views::sidebar::{HermesMenuItem, MarkAllHermesRead};

const READ: &str = "Harbour log";
const NEWS: &str = "Tide pool notes";
const REFUSED: &str = "Kelp survey";

/// A session on the fake server, as a seed says it; its id.
fn seed(base: &str, key: &str, title: &str, unread: bool, refused: bool) -> Option<String> {
    let body = serde_json::json!({
        "title": title,
        "unread": unread,
        "refuse_changes": refused,
    });
    let out = Command::new("curl")
        .args(["-sf", "-X", "POST", &format!("{base}/api/sessions")])
        .args(["-H", &format!("Authorization: Bearer {key}")])
        .args(["-H", "Content-Type: application/json"])
        .args(["-d", &body.to_string()])
        .output()
        .ok()?;
    let answer: serde_json::Value = serde_json::from_slice(&out.stdout).ok()?;
    answer["id"].as_str().map(str::to_string)
}

/// Each title's dot, as the list the sidebar draws holds it.
fn dots(cx: &mut App) -> [Option<bool>; 3] {
    let areas = cx.global::<AppState>().stores.areas.read(cx);
    let dot = |title: &str| {
        areas
            .hermes
            .iter()
            .flat_map(|h| h.sessions.iter())
            .find(|s| s.title == title)
            .and_then(|s| s.unread)
    };
    [dot(READ), dot(NEWS), dot(REFUSED)]
}

fn offered(cx: &mut App) -> Option<bool> {
    let (_, view) = main_window(cx)?;
    let sidebar = view.read(cx).sidebar.clone();
    sidebar
        .read(cx)
        .hermes_menu_items(cx)
        .into_iter()
        .find_map(|i| match i {
            HermesMenuItem::MarkAllRead { enabled } => Some(enabled),
            _ => None,
        })
}

fn read_again(cx: &mut AsyncApp) {
    cx.update(|cx| {
        let areas = cx.global::<AppState>().stores.areas.clone();
        areas.update(cx, |a, cx| a.refresh(Area::Hermes, cx));
    });
}

pub(super) async fn mark_all(
    base: &str,
    key: &str,
    dir: &std::path::Path,
    cx: &mut AsyncApp,
) -> bool {
    let seeded = [
        seed(base, key, READ, false, false),
        seed(base, key, NEWS, true, false),
        seed(base, key, REFUSED, true, true),
    ];
    let mut pass = ok(
        "three sessions on the fake Hermes server",
        seeded.iter().all(Option::is_some),
    );
    read_again(cx);
    let listed = wait_until(cx, Duration::from_secs(30), |cx| {
        dots(cx) == [Some(false), Some(true), Some(true)]
    })
    .await;
    let seen = cx.update(dots);
    pass &= ok(
        &format!("the unread sessions show their dots ({seen:?})"),
        listed,
    );
    pass &= ok(
        "Mark All as Read is offered",
        cx.update(offered) == Some(true),
    );
    shoot_main(dir, "hermes-unread", cx).await;

    let Some((main, _)) = cx.update(main_window) else {
        return ok("main window", false);
    };
    let _ = main.update(cx, |_, window, cx| {
        window.dispatch_action(Box::new(MarkAllHermesRead), cx)
    });
    let marked = wait_until(cx, Duration::from_secs(30), |cx| {
        dots(cx) == [Some(false), Some(false), Some(true)]
    })
    .await;
    let seen = cx.update(dots);
    pass &= ok(
        &format!("Mark All as Read clears them, but the refused one's ({seen:?})"),
        marked,
    );
    let said = cx.update(|cx| {
        let toasts = cx.global::<AppState>().stores.toasts.read(cx);
        toasts
            .toasts
            .iter()
            .any(|t| t.message.contains("couldn't be marked"))
    });
    pass &= ok("a toast says one could not be marked", said);
    settle(cx, 600).await;
    shoot_main(dir, "hermes-marked", cx).await;

    pass &= super::servers::restart_daemon(cx).await;
    read_again(cx);
    let kept = wait_until(cx, Duration::from_secs(60), |cx| {
        dots(cx) == [Some(false), Some(false), Some(true)]
    })
    .await;
    let seen = cx.update(dots);
    pass &= ok(
        &format!("after the reconnect they stay as they were ({seen:?})"),
        kept,
    );
    pass
}
