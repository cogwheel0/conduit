//! Every place a link can be clicked, and what each does with a channel's
//! link, a file's, a shared chat's and any other: they all go through one function
//! ([`crate::views::channels::link::clicked`]), and this is each one's wiring
//! to it.

use std::rc::Rc;

use conduit_protocol::{
    ChannelAppContentDto, ChannelAppReplyEvent, ChannelLinkTarget, FileLinkTarget, MessageBlockDto,
    ServerWrittenRowDto, SharedLinkOpened, methods,
};
use gpui_kit::component::text::TextViewState;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Context, Entity, Modifiers, TestAppContext, VisualTestContext, WeakEntity,
    Window, div, point, px,
};
use serde_json::json;

use super::channels::apps;
use super::channels::timeline::{ChannelTimeline, Source};
use super::chat::rows::{AssistantRow, RowFlags, RowHost, RowSink};
use super::chat::server_rows::{self, ServerRowsState};
use super::sheet::bench::bench;
use crate::stores::channel::ChannelStore;
use crate::stores::channel::tests::{details, message, page};
use crate::stores::chat::{ChatStore, CompareColumn, Role, RowItem};
use crate::stores::rpc::fake::FakeDaemon;

const LABEL: &str = "Plot B4 is ready to be sown";
const CHANNEL: &str = "/channels/c1?thread=m7";
/// Shared on a server under a path that looks like a channel's, and naming
/// one in its query.
const SHARED: &str = "https://garden.example/channels/team/s/abc?next=/channels/c1";
const FILE: &str = "/api/v1/files/f-42/content";
const WEB: &str = "https://example.com/tides";

type Draw = Rc<dyn Fn(&mut Window, &mut Context<Page>) -> AnyElement>;

/// One entry drawn alone, from the window's corner.
struct Page(Draw);

impl Render for Page {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let draw = self.0.clone();
        div().size_full().child(draw(window, cx))
    }
}

/// What a click opened.
#[derive(Debug, PartialEq)]
enum Opened {
    /// The daemon was asked about a channel's link.
    Channel,
    /// The daemon was asked about a file's.
    File,
    /// The daemon was asked about a shared chat's.
    Shared,
    Browser,
}

type Make = Box<dyn Fn(&str, &Entity<ChatStore>, &mut App) -> Draw>;

fn text(md: &str, cx: &mut App) -> Entity<TextViewState> {
    let md = md.to_string();
    cx.new(|cx| TextViewState::markdown(&md, cx))
}

fn answer(item: RowItem, flags: RowFlags, store: &Entity<ChatStore>, cx: &mut App) -> Draw {
    let host = RowHost {
        store: store.downgrade(),
        pane: RowSink::None,
        server_id: None,
        composer: None,
    };
    let row = cx.new(|_| AssistantRow::new(host, item, flags));
    Rc::new(move |_, _| row.clone().into_any_element())
}

fn words(url: &str) -> Vec<MessageBlockDto> {
    let md = format!("[{LABEL}]({url})");
    vec![serde_json::from_value(json!({"kind": "text", "markdown": md})).unwrap()]
}

fn item(url: &str, open_web_ui_links: bool) -> RowItem {
    RowItem {
        key: "a1".into(),
        role: Role::Assistant,
        stored: true,
        blocks: words(url),
        open_web_ui_links,
        ..Default::default()
    }
}

/// The channel's own timeline, or a thread's: the link is in the newest
/// message there and nowhere else.
fn channel(thread: bool) -> Make {
    Box::new(move |url, _, cx| {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChannelsOpen>(details("c1"));
        let linked = format!("[{LABEL}]({url})");
        daemon.on::<methods::ChannelsMessages>(move |asked| {
            let channel = asked["parentId"].is_null();
            let id = if channel { "m1" } else { "r1" };
            let words = if channel == thread {
                "Seedlings are up"
            } else {
                &linked
            };
            Ok(json!(page(
                vec![message(id, 1_790_000_000_000, words)],
                false
            )))
        });
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChannelStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
        let source = if thread {
            store.update(cx, |s, cx| s.open_thread(Some("m0".into()), cx));
            Source::Thread("m0".into())
        } else {
            Source::Channel
        };
        let timeline =
            cx.new(|cx| ChannelTimeline::new(store, WeakEntity::new_invalid(), source, cx));
        Rc::new(move |_, _| {
            let list = div().w(px(800.)).h(px(380.)).flex().flex_col();
            list.child(timeline.clone()).into_any_element()
        })
    })
}

/// The entries, and whether each one's words are Open WebUI's.
fn entries() -> Vec<(&'static str, bool, Make)> {
    let app = |content: fn(&str) -> serde_json::Value| -> Make {
        Box::new(move |url, _, _| {
            let content: ChannelAppContentDto = serde_json::from_value(content(url)).unwrap();
            Rc::new(move |_, cx| {
                use crate::l10n::ActiveL10n as _;
                use conduit_components::ActiveConduitTheme as _;
                let (l, t) = (cx.l10n().clone(), cx.conduit().clone());
                let mut state = |_: &str, md: &str, cx: &mut Context<Page>| text(md, cx);
                let press: apps::Press = Rc::new(|_, _| {});
                apps::app_content("k", "m1", &content, false, press, &mut state, &l, &t, cx)
            })
        })
    };
    // One block of an answer, its details open.
    let block = |content: fn(String) -> serde_json::Value| -> Make {
        Box::new(move |url, store, cx| {
            let block = serde_json::from_value(content(format!("[{LABEL}]({url})"))).unwrap();
            let item = RowItem {
                blocks: vec![block],
                ..item(url, true)
            };
            let mut flags = RowFlags::default();
            flags.interface.expand_details = true;
            answer(item, flags, store, cx)
        })
    };
    vec![
        (
            "an answer's reasoning",
            true,
            block(|md| json!({"kind": "reasoning", "done": true, "body": md})),
        ),
        (
            "an answer's callout",
            true,
            block(|md| json!({"kind": "alert", "type": "note", "markdown": md})),
        ),
        (
            "what an answer's code printed",
            true,
            block(|md| json!({"kind": "codeInterpreter", "done": true, "code": "1", "output": md})),
        ),
        (
            "an answer's details",
            true,
            block(|md| json!({"kind": "details", "summary": "More", "body": md})),
        ),
        (
            "an Open WebUI answer",
            true,
            Box::new(|url, store, cx| answer(item(url, true), RowFlags::default(), store, cx)),
        ),
        (
            "a Direct or Hermes answer",
            false,
            Box::new(|url, store, cx| answer(item(url, false), RowFlags::default(), store, cx)),
        ),
        (
            "a comparison's column, by its own word and not its row's",
            true,
            Box::new(|url, store, cx| {
                let column = |id: &str, current: bool| CompareColumn {
                    answer_id: id.into(),
                    model: Some("m".into()),
                    blocks: words(url),
                    open_web_ui_links: true,
                    current,
                    ..Default::default()
                };
                let item = RowItem {
                    columns: vec![column("a1", true), column("b1", false)],
                    ..item(url, false)
                };
                let mut flags = RowFlags::default();
                flags.interface.multi_model_tabs = true;
                answer(item, flags, store, cx)
            }),
        ),
        (
            "a merged response",
            true,
            Box::new(|url, store, cx| {
                let item = RowItem {
                    blocks: vec![],
                    merged: Some(format!("[{LABEL}]({url})")),
                    ..item(url, true)
                };
                answer(item, RowFlags::default(), store, cx)
            }),
        ),
        ("a channel's message", true, channel(false)),
        ("a reply in a channel's thread", true, channel(true)),
        (
            "a report the server wrote",
            true,
            Box::new(|url, _, _| {
                let row: ServerWrittenRowDto = serde_json::from_value(json!({
                    "kind": "subAgent", "title": "Tides", "body": format!("[{LABEL}]({url})"),
                }))
                .unwrap();
                Rc::new(move |window, cx| {
                    let mut state = ServerRowsState::default();
                    state.toggle(0);
                    let rows = std::slice::from_ref(&row);
                    server_rows::draw(
                        "k",
                        rows,
                        &mut state,
                        Rc::new(|_, _, _| {}),
                        None,
                        window,
                        cx,
                    )
                })
            }),
        ),
        (
            "an app card's title",
            true,
            app(|url| json!({"appId": "p", "embeds": [{"title": LABEL, "url": url}]})),
        ),
        (
            "an app card's text",
            true,
            app(
                |url| json!({"appId": "p", "embeds": [{"description": format!("[{LABEL}]({url})")}]}),
            ),
        ),
        (
            "an app card's field",
            true,
            app(|url| {
                json!({"appId": "p", "embeds": [
                    {"fields": [{"name": "Plot", "value": format!("[{LABEL}]({url})")}]},
                ]})
            }),
        ),
        (
            "an app's answer to the user alone",
            true,
            Box::new(|url, _, _| {
                let event: ChannelAppReplyEvent = serde_json::from_value(json!({
                    "channelId": "c1", "messageId": "m1", "appId": "p",
                    "reply": {"content": format!("[{LABEL}]({url})")},
                }))
                .unwrap();
                Rc::new(move |_, cx| {
                    use crate::l10n::ActiveL10n as _;
                    use conduit_components::ActiveConduitTheme as _;
                    let (l, t) = (cx.l10n().clone(), cx.conduit().clone());
                    let mut state = |_: &str, md: &str, cx: &mut Context<Page>| text(md, cx);
                    let dismiss = Rc::new(|_: &mut App| {});
                    let save: apps::SaveReport = Rc::new(|_, _, _| {});
                    apps::private_reply("k", &event, dismiss, save, &mut state, &l, &t, cx)
                })
            }),
        ),
        (
            "an app's button",
            true,
            app(|url| json!({"appId": "p", "actions": [{"label": LABEL, "url": url}]})),
        ),
    ]
}

/// Clicks up the entry drawn by `draw` until its link opens something: each
/// draws other lines above it, some of which close it.
fn opened(daemon: &FakeDaemon, draw: Draw, vcx: &mut VisualTestContext) -> Option<Opened> {
    let (_, page) = vcx.add_window_view(move |_, _| Page(draw));
    page.run_until_parked();
    let asked = || {
        [
            daemon.calls::<methods::ChannelsResolveLink>().len(),
            daemon.calls::<methods::FilesResolveLink>().len(),
            daemon.calls::<methods::ChatsOpenShared>().len(),
        ]
    };
    let before = asked();
    page.update(|_, cx| cx.open_url("about:none"));
    for y in (4..400).step_by(8).rev() {
        // Past an avatar beside the words.
        page.simulate_click(point(px(90.), px(y as f32)), Modifiers::none());
        page.run_until_parked();
        let now = asked();
        return Some(if now[0] > before[0] {
            Opened::Channel
        } else if now[1] > before[1] {
            Opened::File
        } else if now[2] > before[2] {
            Opened::Shared
        } else if page.opened_url().as_deref() == Some(WEB) {
            Opened::Browser
        } else {
            continue;
        });
    }
    None
}

fn answers(daemon: &FakeDaemon) {
    daemon.returns::<methods::ChannelsResolveLink>(ChannelLinkTarget {
        channel_id: None,
        thread_id: None,
    });
    daemon.returns::<methods::FilesResolveLink>(FileLinkTarget { file: None });
    daemon.returns::<methods::ChatsOpenShared>(
        serde_json::from_value::<SharedLinkOpened>(json!({"outcome": "unknown"})).unwrap(),
    );
}

#[gpui_kit::test]
fn every_entry_opens_each_kind_of_link_alike(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
    answers(&daemon);
    let rpc = daemon.rpc();
    let store = vcx.new(|cx| ChatStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
    for (name, open_web_ui, make) in entries() {
        for (url, expected) in [
            (CHANNEL, open_web_ui.then_some(Opened::Channel)),
            (FILE, open_web_ui.then_some(Opened::File)),
            (SHARED, Some(Opened::Shared)),
            (WEB, Some(Opened::Browser)),
        ] {
            let draw = vcx.update(|_, cx| make(url, &store, cx));
            let got = opened(&daemon, draw, vcx);
            assert_eq!(got, expected, "{name}: {url}");
        }
    }
}

/// A PDF's card and its chip in a sentence open as any link does, and only in
/// words Open WebUI holds is one a file of the account's server.
#[gpui_kit::test]
fn a_pdf_link_opens_as_any_link_to_a_file(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
    answers(&daemon);
    let rpc = daemon.rpc();
    let store = vcx.new(|cx| ChatStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
    for (words, server) in [
        (format!("[tides.pdf]({FILE})"), true),
        (format!("[tides.pdf]({FILE})"), false),
        // Another saved address of the server: the daemon knows it.
        (format!("[tides.pdf](https://garden.example{FILE})"), true),
    ] {
        let block = serde_json::from_value(json!({"kind": "text", "markdown": words})).unwrap();
        let item = RowItem {
            blocks: vec![block],
            ..item(WEB, server)
        };
        let draw = vcx.update(|_, cx| answer(item, RowFlags::default(), &store, cx));
        let got = opened(&daemon, draw, vcx);
        assert_eq!(got, server.then_some(Opened::File), "{words}, {server}");
    }
}
