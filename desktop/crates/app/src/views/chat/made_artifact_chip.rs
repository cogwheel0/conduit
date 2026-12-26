//! The pages a model made with Open WebUI's `manage_artifact`: a chip each,
//! with nothing asked of the server before a click. A click asks for the page
//! anew and shows it in the side pane; where there is none (Quick Ask, a main
//! window too narrow for it, Windows and Linux), it opens in the browser, at
//! its address in Open WebUI's web client.

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::theme::ConduitTheme;
use conduit_daemon::RpcError;
use conduit_protocol::{
    ArtifactDocumentQuery, ArtifactPageMessage, MadeArtifactDto, NoticeLevel, methods,
};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, ElementId, Global, Window, div, px};

use super::markdown::open_web_link;
use super::rows::RowHost;
use super::terminal_file_chip::answer_chip;
use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::accounts::InSession;
use crate::stores::rpc::Rpc;
use crate::stores::toasts::Retry;

/// A chip for each of `artifacts`; `id` names the block they are in.
pub(super) fn made_artifact_chips(
    id: &str,
    artifacts: &[MadeArtifactDto],
    host: &RowHost,
    l10n: &L10n,
    t: &ConduitTheme,
) -> AnyElement {
    let chips = artifacts.iter().enumerate().map(|(n, artifact)| {
        let id = ElementId::Name(format!("made-artifact-{id}-{n}").into());
        let (host, artifact) = (host.clone(), artifact.clone());
        answer_chip(id, IconName::AppWindow, &name_of(&artifact, l10n), l10n, t)
            .on_click(move |_, window, cx| open(&host, &artifact, window, cx))
    });
    div()
        .flex()
        .flex_wrap()
        .gap(px(8.))
        .children(chips)
        .into_any_element()
}

pub fn name_of(artifact: &MadeArtifactDto, l10n: &L10n) -> String {
    if artifact.title.is_empty() {
        l10n.artifact_untitled()
    } else {
        artifact.title.clone()
    }
}

/// What to ask for `artifact`'s page with: it stays as the window looks now.
/// It can save where the window passes its messages on (`saves`).
pub fn query(artifact: &MadeArtifactDto, saves: bool, cx: &App) -> ArtifactDocumentQuery {
    ArtifactDocumentQuery {
        artifact: artifact.clone(),
        theme: if cx.conduit().dark { "dark" } else { "light" }.into(),
        locale: cx.l10n().locale().replace('_', "-"),
        saves,
    }
}

/// What the daemon is told about the open page `page_id`, still blank.
pub fn blank(page_id: &str) -> ArtifactPageMessage {
    ArtifactPageMessage {
        page_id: page_id.into(),
        payload: None,
        allow: None,
        link: None,
        closed: false,
    }
}

/// Tells the daemon that the page `page_id` is not needed any more: it keeps
/// only so many, and ends the oldest.
pub fn give_back(rpc: &Rpc, page_id: &str) {
    if page_id.is_empty() {
        return;
    }
    let closed = ArtifactPageMessage {
        closed: true,
        ..blank(page_id)
    };
    // Sent as it is made; nothing waits for the answer.
    drop(rpc.call::<methods::EmbedsArtifactMessage>(&closed));
}

/// The clicks so far: only the last one opens its page.
#[derive(Default)]
struct Clicks(u64);

impl Global for Clicks {}

/// Why a page was not opened, in words, and where a browser can show it.
#[derive(Clone, Debug, PartialEq)]
pub struct Refusal {
    pub words: String,
    pub web_address: Option<String>,
}

impl Refusal {
    pub fn of(error: &RpcError, l10n: &L10n) -> Self {
        let reason = error.args.get("reason").map(String::as_str);
        // A browser gets no further with the others.
        let elsewhere = reason == Some("tooLarge");
        let words = match reason {
            Some("offline") => l10n.artifact_offline(),
            Some("signedOut") => l10n.artifact_signed_out(),
            Some("notAllowed") => l10n.artifact_not_allowed(),
            Some("gone") => l10n.artifact_gone(),
            Some("tooLarge") => l10n.artifact_too_large(),
            _ => l10n.artifact_not_opened(),
        };
        Self {
            words,
            web_address: error.args.get("webAddress").cloned().filter(|_| elsewhere),
        }
    }
}

fn open(host: &RowHost, artifact: &MadeArtifactDto, window: &mut Window, cx: &mut App) {
    #[cfg(target_os = "macos")]
    if let Some(pane) = super::preview::side_pane_here(window, cx) {
        cx.default_global::<Clicks>().0 += 1;
        pane.update(cx, |p, cx| p.show_made(artifact.clone(), cx));
        return;
    }
    #[cfg(not(target_os = "macos"))]
    let _ = &window;
    open_in_browser(host, artifact, cx);
}

fn open_in_browser(host: &RowHost, artifact: &MadeArtifactDto, cx: &mut App) {
    let stores = cx.try_global::<crate::AppState>().map(|s| s.stores.clone());
    let (Some(stores), Some(chat)) = (stores, host.store.upgrade()) else {
        return;
    };
    let session = InSession::now(&stores.accounts, cx);
    let clicks = cx.default_global::<Clicks>();
    clicks.0 += 1;
    let click = clicks.0;
    let rpc = chat.read(cx).rpc();
    let asked = rpc.call::<methods::EmbedsArtifact>(&query(artifact, false, cx));
    let about = format!("artifact-{}", artifact.id);
    cx.spawn(async move |cx| {
        let answer = asked.await;
        cx.update(|cx| {
            if let Ok(page) = &answer {
                give_back(&rpc, &page.page_id);
            }
            if !session.lasts(cx) || cx.global::<Clicks>().0 != click {
                return;
            }
            let refusal = match answer {
                Ok(page) => return open_web_link(&page.web_address, cx),
                Err(e) => Refusal::of(&e, cx.l10n()),
            };
            let label = cx.l10n().terminal_open_in_browser_action();
            stores.toasts.update(cx, |t, cx| match refusal.web_address {
                Some(address) => t.show_with_action(
                    NoticeLevel::Error,
                    refusal.words,
                    label,
                    Retry::new(move |cx| open_web_link(&address, cx)),
                    about,
                    cx,
                ),
                None => t.show_about(NoticeLevel::Error, about, refusal.words, cx),
            });
        });
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use conduit_daemon::protocol::{codes, error};
    use gpui_kit::TestAppContext;
    use serde_json::json;

    use super::*;
    use crate::views::chat::rows::RowSink;
    use crate::views::main_window::chat_menu_tests::{bench_on_a_chat, chats};

    fn refused(reason: &str) -> RpcError {
        let mut e = error(codes::DECODE, "the artifact was not opened");
        e.args.insert("reason".into(), reason.into());
        e.args.insert(
            "webAddress".into(),
            "https://chat.example.com/artifacts/a1".into(),
        );
        e
    }

    /// In the main window a click asks for the page once, in the window's look
    /// and language, and stays in the app.
    #[cfg(target_os = "macos")]
    #[gpui_kit::test]
    fn a_click_opens_the_side_pane(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
        let pane = view.read_with(vcx, |v, _| v.chat_pane.clone());
        let host = pane.read_with(vcx, |p, _| RowHost {
            store: p.chat.as_ref().expect("no chat").store.downgrade(),
            pane: RowSink::Pane(pane.downgrade()),
            server_id: None,
            composer: None,
        });
        let artifact: MadeArtifactDto =
            serde_json::from_value(json!({"id": "a1", "title": "Tides"})).unwrap();
        daemon.once::<methods::EmbedsArtifact>(Err(refused("tooLarge")));
        vcx.update(|window, cx| open(&host, &artifact, window, cx));
        vcx.run_until_parked();
        let (dark, locale) = vcx.update(|_, cx| (cx.conduit().dark, cx.l10n().locale()));
        assert_eq!(
            daemon.calls::<methods::EmbedsArtifact>(),
            [json!({
                "artifact": {"id": "a1", "title": "Tides"},
                "theme": if dark { "dark" } else { "light" },
                "locale": locale,
                "saves": true,
            })]
        );
        let words = vcx.update(|_, cx| cx.l10n().artifact_too_large());
        let beside = stores
            .toasts
            .read_with(vcx, |t, _| t.toasts.iter().any(|t| t.message == words));
        assert!(!beside, "said outside the pane");
        assert_eq!(vcx.opened_url(), None);
    }

    /// Where there is no side pane, a click opens the page in Open WebUI's
    /// web client, or says why not, with the browser as the way out of a
    /// page that is too large.
    #[gpui_kit::test]
    fn without_a_side_pane_a_click_opens_the_browser_or_says_why(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
        let pane = view.read_with(vcx, |v, _| v.chat_pane.clone());
        let host = pane.read_with(vcx, |p, _| RowHost {
            store: p.chat.as_ref().expect("no chat").store.downgrade(),
            pane: RowSink::None,
            server_id: None,
            composer: None,
        });
        let l10n = vcx.update(|_, cx| cx.l10n().clone());
        let artifact: MadeArtifactDto =
            serde_json::from_value(json!({"id": "a1", "title": ""})).unwrap();
        assert_eq!(name_of(&artifact, &l10n), l10n.artifact_untitled());
        for (reason, words, browser) in [
            ("offline", l10n.artifact_offline(), false),
            ("signedOut", l10n.artifact_signed_out(), false),
            ("notAllowed", l10n.artifact_not_allowed(), false),
            ("gone", l10n.artifact_gone(), false),
            ("tooLarge", l10n.artifact_too_large(), true),
            ("failed", l10n.artifact_not_opened(), false),
        ] {
            daemon.once::<methods::EmbedsArtifact>(Err(refused(reason)));
            vcx.update(|_, cx| open_in_browser(&host, &artifact, cx));
            vcx.run_until_parked();
            let said = stores.toasts.read_with(vcx, |t, _| {
                let last = t.toasts.last().expect("nothing said");
                (last.message.clone(), last.retry.is_some())
            });
            assert_eq!(said, (words, browser), "{reason}");
            assert_eq!(vcx.opened_url(), None, "{reason}");
        }
        daemon.on::<methods::EmbedsArtifact>(|_| {
            Ok(json!({
                "html": "<p>Tides</p>",
                "baseUrl": "https://embed.conduit.local/",
                "webAddress": "https://chat.example.com/artifacts/a1",
                "pageId": "p1",
            }))
        });
        vcx.update(|_, cx| open_in_browser(&host, &artifact, cx));
        vcx.run_until_parked();
        let web = "https://chat.example.com/artifacts/a1";
        assert_eq!(vcx.opened_url().as_deref(), Some(web));

        // The last click counts, whichever answer comes first, and the daemon
        // keeps none of the pages.
        let other: MadeArtifactDto =
            serde_json::from_value(json!({"id": "a2", "title": ""})).unwrap();
        daemon.on::<methods::EmbedsArtifact>(|asked| {
            let id = asked["artifact"]["id"].as_str().unwrap().to_string();
            Ok(json!({
                "html": "<p>Tides</p>",
                "baseUrl": "https://embed.conduit.local/",
                "webAddress": format!("https://chat.example.com/artifacts/{id}"),
                "pageId": id,
            }))
        });
        let first = daemon.hold_one::<methods::EmbedsArtifact>(0);
        vcx.update(|_, cx| open_in_browser(&host, &artifact, cx));
        vcx.update(|_, cx| open_in_browser(&host, &other, cx));
        vcx.run_until_parked();
        first.release();
        vcx.run_until_parked();
        assert_eq!(
            vcx.opened_url().as_deref(),
            Some("https://chat.example.com/artifacts/a2")
        );
        let given_back: Vec<_> = daemon
            .calls::<methods::EmbedsArtifactMessage>()
            .into_iter()
            .map(|m| (m["pageId"].clone(), m["closed"].clone()))
            .collect();
        assert_eq!(
            given_back,
            ["p1", "a2", "a1"].map(|id| (json!(id), json!(true)))
        );
    }
}
