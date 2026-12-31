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
use super::rows::{RowHost, RowSink};
use super::terminal_file_chip::answer_chip;
use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::Stores;
use crate::stores::accounts::InSession;
use crate::stores::navigation::{AreaItem, Selection};
use crate::stores::rpc::Rpc;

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

/// Whether the window has the chat of `host` open since then: one that was left
/// and opened again has another store.
fn still_open(host: &RowHost, cx: &App) -> bool {
    let store = match &host.pane {
        RowSink::Pane(pane) => pane
            .upgrade()
            .and_then(|p| Some(p.read(cx).chat.as_ref()?.store.entity_id())),
        RowSink::QuickAsk(ask) => ask
            .upgrade()
            .and_then(|a| Some(a.read(cx).chat.as_ref()?.store.entity_id())),
        RowSink::None => None,
    };
    store == Some(host.store.entity_id())
}

fn open_in_browser(host: &RowHost, artifact: &MadeArtifactDto, cx: &mut App) {
    let stores = cx.try_global::<crate::AppState>().map(|s| s.stores.clone());
    let (Some(stores), Some(chat)) = (stores, host.store.upgrade()) else {
        return;
    };
    let (rpc, chat) = {
        let chat = chat.read(cx);
        (chat.rpc(), chat.chat_id().to_string())
    };
    let (shown, host) = (host.clone(), host.clone());
    ask_for_browser(
        &stores,
        rpc,
        artifact,
        move |cx| shown.shows(&chat, cx) && still_open(&shown, cx),
        move |words, about, stores, cx| match &host.pane {
            // It draws none of the main window's notices.
            RowSink::QuickAsk(ask) => {
                let _ = ask.update(cx, |a, cx| a.say(words, cx));
            }
            _ => say(words, about, stores, cx),
        },
        cx,
    );
}

/// Opens `artifact` of the Artifacts page's list, as a click on a chip does.
pub fn open_listed(stores: &Stores, artifact: &MadeArtifactDto, window: &mut Window, cx: &mut App) {
    #[cfg(target_os = "macos")]
    if let Some(pane) = super::preview::side_pane_here(window, cx) {
        cx.default_global::<Clicks>().0 += 1;
        pane.update(cx, |p, cx| p.show_listed(artifact.clone(), cx));
        return;
    }
    #[cfg(not(target_os = "macos"))]
    let _ = &window;
    open_listed_in_browser(stores, artifact, cx);
}

/// Opens it in Open WebUI's web client, if the Artifacts page still shows by
/// then.
pub fn open_listed_in_browser(stores: &Stores, artifact: &MadeArtifactDto, cx: &mut App) {
    let rpc = stores.connection.read(cx).rpc();
    let navigation = stores.navigation.clone();
    ask_for_browser(
        stores,
        rpc,
        artifact,
        move |cx| *navigation.read(cx).selection() == Selection::Area(AreaItem::Artifacts),
        say,
        cx,
    );
}

/// The artifact `id` was deleted: its page goes from beside the list.
pub fn close_listed(id: &str, cx: &mut App) {
    #[cfg(target_os = "macos")]
    if let Some(view) = cx
        .try_global::<crate::AppState>()
        .and_then(|s| s.main_view.clone())
    {
        let pane = view.read(cx).side_pane.clone();
        pane.update(cx, |p, cx| p.close_listed(Some(id), cx));
    }
    #[cfg(not(target_os = "macos"))]
    let _ = (id, cx);
}

/// A notice of the main window's.
fn say(words: String, about: String, stores: &Stores, cx: &mut App) {
    stores.toasts.update(cx, |t, cx| {
        t.show_about(NoticeLevel::Error, about, words, cx)
    });
}

/// Asks where `artifact` is on the web and opens that, unless another click
/// came, the account went or `still` says no by then. `say` gets why not, and
/// what that is about.
fn ask_for_browser(
    stores: &Stores,
    rpc: Rpc,
    artifact: &MadeArtifactDto,
    still: impl Fn(&App) -> bool + 'static,
    say: impl FnOnce(String, String, &Stores, &mut App) + 'static,
    cx: &mut App,
) {
    let session = InSession::now(&stores.accounts, cx);
    let clicks = cx.default_global::<Clicks>();
    clicks.0 += 1;
    let click = clicks.0;
    #[cfg(target_os = "macos")]
    if let Some(view) = cx
        .try_global::<crate::AppState>()
        .and_then(|s| s.main_view.clone())
    {
        let pane = view.read(cx).side_pane.clone();
        pane.update(cx, |p, cx| p.drop_opening(cx));
    }
    let stores = stores.clone();
    let asked = rpc.call::<methods::EmbedsArtifact>(&query(artifact, false, cx));
    let about = format!("artifact-{}", artifact.id);
    cx.spawn(async move |cx| {
        let answer = asked.await;
        cx.update(|cx| {
            if let Ok(page) = &answer {
                give_back(&rpc, &page.page_id);
            }
            let last = cx.global::<Clicks>().0 == click;
            if !last || !session.lasts(cx) || !still(cx) {
                return;
            }
            let refusal = match answer {
                Ok(page) => return open_web_link(&page.web_address, cx),
                Err(e) => {
                    if e.args.get("reason").is_some_and(|r| r == "gone") {
                        stores.artifacts.update(cx, |a, cx| a.read_again(cx));
                    }
                    Refusal::of(&e, cx.l10n())
                }
            };
            // Too large for the app is not too large for the browser.
            if let Some(address) = refusal.web_address {
                return open_web_link(&address, cx);
            }
            say(refusal.words, about, &stores, cx);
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

    /// How many notices of the main window's are about an artifact.
    fn said(stores: &crate::stores::Stores, vcx: &gpui_kit::VisualTestContext) -> usize {
        stores.toasts.read_with(vcx, |t, _| {
            let about = |t: &&crate::stores::toasts::Toast| {
                t.about
                    .as_deref()
                    .is_some_and(|a| a.starts_with("artifact-"))
            };
            t.toasts.iter().filter(about).count()
        })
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
    /// web client, also one too large for the app, or says why not.
    #[gpui_kit::test]
    fn without_a_side_pane_a_click_opens_the_browser_or_says_why(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
        let pane = view.read_with(vcx, |v, _| v.chat_pane.clone());
        let host = pane.read_with(vcx, |p, _| RowHost {
            store: p.chat.as_ref().expect("no chat").store.downgrade(),
            pane: RowSink::Pane(pane.downgrade()),
            server_id: None,
            composer: None,
        });
        let l10n = vcx.update(|_, cx| cx.l10n().clone());
        let artifact: MadeArtifactDto =
            serde_json::from_value(json!({"id": "a1", "title": ""})).unwrap();
        assert_eq!(name_of(&artifact, &l10n), l10n.artifact_untitled());
        for (reason, words) in [
            ("offline", l10n.artifact_offline()),
            ("signedOut", l10n.artifact_signed_out()),
            ("notAllowed", l10n.artifact_not_allowed()),
            ("gone", l10n.artifact_gone()),
            ("failed", l10n.artifact_not_opened()),
        ] {
            daemon.once::<methods::EmbedsArtifact>(Err(refused(reason)));
            vcx.update(|_, cx| open_in_browser(&host, &artifact, cx));
            vcx.run_until_parked();
            let said = stores.toasts.read_with(vcx, |t, _| {
                t.toasts.last().expect("nothing said").message.clone()
            });
            assert_eq!(said, words, "{reason}");
            assert_eq!(vcx.opened_url(), None, "{reason}");
        }
        let web = "https://chat.example.com/artifacts/a1";
        let said = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
        daemon.once::<methods::EmbedsArtifact>(Err(refused("tooLarge")));
        vcx.update(|_, cx| open_in_browser(&host, &artifact, cx));
        vcx.run_until_parked();
        assert_eq!(vcx.opened_url().as_deref(), Some(web));
        assert_eq!(stores.toasts.read_with(vcx, |t, _| t.toasts.len()), said);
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

    /// A page asked for before its chat was left opens nothing and says nothing,
    /// also once the chat is open again, and a click for the browser takes the
    /// place of a page still on its way into the pane.
    #[cfg(target_os = "macos")]
    #[gpui_kit::test]
    fn a_click_for_the_browser_goes_with_its_chat_and_counts_last(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
        let pane = view.read_with(vcx, |v, _| v.chat_pane.clone());
        // The pane makes its store anew on the way back from another chat.
        let host = |vcx: &gpui_kit::VisualTestContext| {
            pane.read_with(vcx, |p, _| RowHost {
                store: p.chat.as_ref().expect("no chat").store.downgrade(),
                pane: RowSink::Pane(pane.downgrade()),
                server_id: None,
                composer: None,
            })
        };
        daemon.on::<methods::EmbedsArtifact>(|asked| {
            let id = asked["artifact"]["id"].as_str().unwrap().to_string();
            Ok(json!({
                "html": "<p>Tides</p>",
                "baseUrl": "https://embed.conduit.local/",
                "webAddress": format!("https://chat.example.com/artifacts/{id}"),
                "pageId": id,
            }))
        });
        let of = |id: &str| -> MadeArtifactDto {
            serde_json::from_value(json!({"id": id, "title": ""})).unwrap()
        };
        let first = host(vcx);
        let slow = daemon.hold_one::<methods::EmbedsArtifact>(0);
        vcx.update(|window, cx| open(&first, &of("a1"), window, cx));
        let side_pane = view.read_with(vcx, |v, _| v.side_pane.clone());
        assert!(side_pane.read_with(vcx, |p, _| p.has_made()));
        vcx.update(|_, cx| open_in_browser(&first, &of("a2"), cx));
        vcx.run_until_parked();
        assert!(!side_pane.read_with(vcx, |p, _| p.has_made()));
        slow.release();
        vcx.run_until_parked();
        let url = "https://chat.example.com/artifacts/a2";
        assert_eq!(vcx.opened_url().as_deref(), Some(url));
        let mut given_back: Vec<_> = daemon
            .calls::<methods::EmbedsArtifactMessage>()
            .into_iter()
            .map(|m| m["pageId"].as_str().unwrap().to_string())
            .collect();
        given_back.sort();
        assert_eq!(given_back, ["a1", "a2"], "the pane kept its page");

        let mut asked = 2;
        for (refusal, back) in [None, Some("offline"), Some("tooLarge")]
            .into_iter()
            .flat_map(|refusal| [(refusal, false), (refusal, true)])
        {
            if let Some(reason) = refusal {
                daemon.once::<methods::EmbedsArtifact>(Err(refused(reason)));
            }
            let here = host(vcx);
            let slow = daemon.hold_one::<methods::EmbedsArtifact>(0);
            vcx.update(|_, cx| open_in_browser(&here, &of("a3"), cx));
            vcx.run_until_parked();
            stores.navigation.update(vcx, |n, cx| n.open("chat-b", cx));
            vcx.run_until_parked();
            if back {
                stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
                vcx.run_until_parked();
            }
            slow.release();
            vcx.run_until_parked();
            asked += 1;
            assert_eq!(daemon.calls::<methods::EmbedsArtifact>().len(), asked);
            assert_eq!(vcx.opened_url().as_deref(), Some(url), "{refusal:?} {back}");
            assert_eq!(said(&stores, vcx), 0, "{refusal:?} {back}");
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
        }
    }

    /// Quick Ask draws no notice of the main window's: its footer says why.
    #[gpui_kit::test]
    fn quick_ask_says_why_in_its_footer(cx: &mut TestAppContext) {
        use crate::stores::settings::SettingsStore;
        use crate::views::quick_ask::QuickAskView;
        let daemon = chats();
        let (stores, _view, vcx) = bench_on_a_chat(&daemon, cx);
        let temp = crate::temp_dir_for_test();
        let prefs = temp.path().join("prefs.json");
        let ask = vcx.update(|window, cx| {
            let settings = cx.new(|_| SettingsStore::load(prefs, false, vec!["en".into()]));
            cx.new(|cx| QuickAskView::new(stores.clone(), settings, window, cx))
        });
        ask.update_in(vcx, |a, window, cx| {
            a.set_shown(true, cx);
            a.open_chat("chat-a".into(), window, cx);
        });
        vcx.run_until_parked();
        let host = RowHost {
            store: ask.read_with(vcx, |a, _| {
                a.chat.as_ref().expect("no chat").store.downgrade()
            }),
            pane: RowSink::QuickAsk(ask.downgrade()),
            server_id: None,
            composer: None,
        };
        let artifact: MadeArtifactDto =
            serde_json::from_value(json!({"id": "a1", "title": ""})).unwrap();
        daemon.once::<methods::EmbedsArtifact>(Err(refused("gone")));
        vcx.update(|_, cx| open_in_browser(&host, &artifact, cx));
        vcx.run_until_parked();
        let words = vcx.update(|_, cx| cx.l10n().artifact_gone());
        assert_eq!(ask.read_with(vcx, |a, _| a.notice.clone()), Some(words));
        assert_eq!(said(&stores, vcx), 0);
        assert_eq!(vcx.opened_url(), None);
        daemon.once::<methods::EmbedsArtifact>(Err(refused("tooLarge")));
        vcx.update(|_, cx| open_in_browser(&host, &artifact, cx));
        vcx.run_until_parked();
        let web = "https://chat.example.com/artifacts/a1";
        assert_eq!(vcx.opened_url().as_deref(), Some(web));
    }
}
