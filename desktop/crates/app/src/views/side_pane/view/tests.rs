use std::cell::Cell;

use conduit_protocol::{ArtifactDto, ChatResult, Event, TurnBlocks, methods};
use gpui_kit::{
    IntoElement, Modifiers, MouseButton, Render, TestAppContext, VisualTestContext, point,
};

use super::*;
use crate::stores::chat::Subscribe;
use crate::stores::rpc::fake::FakeDaemon;

/// A chat as the daemon sends it, `abilities` and `messages` as JSON.
fn detail(id: &str, abilities: serde_json::Value, messages: serde_json::Value) -> ChatResult {
    ChatResult {
        chat: Some(
            serde_json::from_value(serde_json::json!({
                "summary": {"id": id, "title": "A chat", "updatedAtMs": 1},
                "abilities": abilities,
                "messages": messages,
            }))
            .unwrap(),
        ),
    }
}

fn chat_store(daemon: &FakeDaemon, id: &str, cx: &mut TestAppContext) -> Entity<ChatStore> {
    chat_store_of(
        daemon,
        id,
        detail(id, serde_json::json!({}), serde_json::json!([])),
        cx,
    )
}

fn chat_store_of(
    daemon: &FakeDaemon,
    id: &str,
    result: ChatResult,
    cx: &mut TestAppContext,
) -> Entity<ChatStore> {
    daemon.returns::<methods::ChatsGet>(result);
    let subscribe: Subscribe = Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let id = id.to_string();
    let store = cx.new(|cx| ChatStore::new(rpc, subscribe, id, cx));
    cx.run_until_parked();
    store
}

/// An answer streaming in `chat` with `n` artifacts so far.
fn frame(chat: &str, n: usize) -> Event {
    Event::TurnBlocks(TurnBlocks {
        open_web_ui_links: None,
        chat_id: chat.into(),
        message_id: format!("{chat}-answer"),
        blocks: vec![],
        artifacts: (0..n)
            .map(|i| ArtifactDto {
                kind: ArtifactKindDto::Html,
                content: format!("<p>{i}</p>"),
            })
            .collect(),
        tasks: None,
        change: None,
    })
}

struct Bench {
    settings: Entity<SettingsStore>,
    layout: Entity<LayoutStore>,
    pane: Entity<SidePane>,
    interface: Entity<crate::stores::interface::InterfaceStore>,
    /// Whether the bound chat is on screen.
    on_screen: Rc<Cell<bool>>,
    _scratch: tempfile::TempDir,
}

fn bench(daemon: &FakeDaemon, cx: &mut TestAppContext) -> Bench {
    let scratch = tempfile::tempdir().unwrap();
    let on_screen = Rc::new(Cell::new(true));
    let shown = on_screen.clone();
    let (settings, layout, pane, interface) = cx.update(|cx| {
        crate::views::test_globals(cx);
        let stores = Stores::for_test(daemon.rpc(), scratch.path(), cx);
        crate::install_state_for_test(stores.clone(), cx);
        let interface = stores.interface.clone();
        let settings =
            cx.new(|_| SettingsStore::load(scratch.path().join("prefs.json"), false, vec![]));
        let layout = cx.new(|_| LayoutStore::load(scratch.path().join("window-state.json")));
        let pane = {
            let (settings, layout) = (settings.clone(), layout.clone());
            let on_screen: OnScreen = Rc::new(move |_| shown.get());
            cx.new(|cx| SidePane::new(stores, settings, layout, on_screen, cx))
        };
        (settings, layout, pane, interface)
    });
    Bench {
        settings,
        layout,
        pane,
        interface,
        on_screen,
        _scratch: scratch,
    }
}

/// A window drawing the pane `WIDTH` wide at its right edge.
struct Root(Entity<SidePane>);

const WIDTH: f32 = 440.;

impl Render for Root {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let pane = self.0.update(cx, |p, cx| p.element(WIDTH, window, cx));
        div().size_full().flex().child(div().flex_1()).child(pane)
    }
}

fn window<'a>(pane: &Entity<SidePane>, cx: &'a mut TestAppContext) -> &'a mut VisualTestContext {
    let pane = pane.clone();
    let (_, vcx) = cx.add_window_view(move |_, cx| {
        cx.observe(&pane, |_, _, cx| cx.notify()).detach();
        Root(pane)
    });
    vcx.run_until_parked();
    vcx
}

/// The pane belongs to the chat the window shows: an answer still
/// streaming in the chat left behind never opens it, and with Detect
/// Artifacts Automatically off nothing opens it by itself.
#[gpui_kit::test]
fn only_the_chat_shown_opens_the_pane_and_only_with_the_switch_on(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let b = bench(&daemon, cx);
    let (settings, layout, pane, interface) = (
        b.settings.clone(),
        b.layout.clone(),
        b.pane.clone(),
        b.interface.clone(),
    );
    let open = |cx: &mut TestAppContext| layout.read_with(cx, |l, _| l.state.side_pane_open);
    let first = chat_store(&daemon, "c1", cx);
    let second = chat_store(&daemon, "c2", cx);
    let stream = |store: &Entity<ChatStore>, chat: &str, n: usize, cx: &mut TestAppContext| {
        store.update(cx, |s, cx| s.on_event(&frame(chat, n), cx));
        cx.run_until_parked();
    };

    pane.update(cx, |p, cx| p.bind(Some(first.clone()), cx));
    stream(&first, "c1", 1, cx);
    assert!(
        !open(cx),
        "what the answer had when first heard is not news"
    );
    stream(&first, "c1", 2, cx);
    assert!(open(cx));

    layout.update(cx, |l, cx| l.set_side_pane_open(false, cx));
    pane.update(cx, |p, cx| p.bind(Some(second.clone()), cx));
    stream(&first, "c1", 3, cx);
    assert!(!open(cx), "the chat left behind opened the pane");

    settings.update(cx, |s, cx| {
        s.set_desktop(|d| d.detect_artifacts = false, cx)
    });
    stream(&second, "c2", 1, cx);
    stream(&second, "c2", 2, cx);
    assert!(!open(cx), "opened with the switch off");
    settings.update(cx, |s, cx| s.set_desktop(|d| d.detect_artifacts = true, cx));

    // Kept loaded behind another area's item: not on screen.
    b.on_screen.set(false);
    stream(&second, "c2", 3, cx);
    assert!(!open(cx), "a chat not on screen opened the pane");
    b.on_screen.set(true);
    stream(&second, "c2", 4, cx);
    assert!(open(cx));

    // An Open WebUI account's chat follows the account's switch, off
    // there while this Mac's copy is on.
    daemon.returns::<methods::SettingsInterface>(conduit_protocol::InterfaceSettingsDto {
        available: true,
        detect_artifacts: false,
        ..Default::default()
    });
    interface.update(cx, |s, cx| s.refresh(cx));
    cx.run_until_parked();
    let account_chat = chat_store_of(
        &daemon,
        "c3",
        detail(
            "c3",
            serde_json::json!({"openWebUi": true}),
            serde_json::json!([]),
        ),
        cx,
    );
    layout.update(cx, |l, cx| l.set_side_pane_open(false, cx));
    pane.update(cx, |p, cx| p.bind(Some(account_chat.clone()), cx));
    stream(&account_chat, "c3", 1, cx);
    stream(&account_chat, "c3", 2, cx);
    assert!(!open(cx), "the account's switch is off");

    // A chat not loaded yet: which switch applies is not known, so it
    // does not open by either.
    let unknown = chat_store_of(&daemon, "c4", ChatResult { chat: None }, cx);
    pane.update(cx, |p, cx| p.bind(Some(unknown.clone()), cx));
    stream(&unknown, "c4", 1, cx);
    stream(&unknown, "c4", 2, cx);
    assert!(!open(cx), "opened before the chat was known");
}

/// An Open WebUI chat's pane never opens by itself while the account's
/// own switch is not known: before its settings have been read, and
/// again from a reconnect until they are read anew.
#[gpui_kit::test]
fn an_account_chat_waits_for_the_accounts_switch(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let b = bench(&daemon, cx);
    let (layout, pane, interface) = (b.layout.clone(), b.pane.clone(), b.interface.clone());
    let open = |cx: &mut TestAppContext| layout.read_with(cx, |l, _| l.state.side_pane_open);
    let account_chat = chat_store_of(
        &daemon,
        "c1",
        detail(
            "c1",
            serde_json::json!({"openWebUi": true}),
            serde_json::json!([]),
        ),
        cx,
    );
    let stream = |n: usize, cx: &mut TestAppContext| {
        account_chat.update(cx, |s, cx| s.on_event(&frame("c1", n), cx));
        cx.run_until_parked();
    };
    pane.update(cx, |p, cx| p.bind(Some(account_chat.clone()), cx));
    stream(1, cx);
    stream(2, cx);
    assert!(!open(cx), "opened before the account's switch was read");

    daemon.returns::<methods::SettingsInterface>(conduit_protocol::InterfaceSettingsDto {
        available: true,
        detect_artifacts: true,
        ..Default::default()
    });
    interface.update(cx, |s, cx| s.refresh(cx));
    cx.run_until_parked();
    stream(3, cx);
    assert!(open(cx));

    layout.update(cx, |l, cx| l.set_side_pane_open(false, cx));
    daemon.on::<methods::SettingsInterface>(|_| {
        Err(conduit_daemon::protocol::error(
            conduit_daemon::protocol::codes::INVALID_PARAMS,
            "no",
        ))
    });
    interface.update(cx, |s, cx| {
        s.on_connection(&crate::stores::connection::ConnectionEvent::Gap, cx)
    });
    cx.run_until_parked();
    stream(4, cx);
    assert!(!open(cx), "opened after a reconnect, the switch unread");
}

/// The edge drags the pane's width while it is held, whatever the pane
/// shows (here nothing), and lets go on mouse-up.
#[gpui_kit::test]
fn the_edge_resizes_the_pane_while_it_is_held(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let b = bench(&daemon, cx);
    let layout = b.layout.clone();
    let vcx = window(&b.pane, cx);
    let right = vcx.update(|window, _| f32::from(window.viewport_size().width));
    let at = |x: f32| point(px(x), px(200.));
    let none = Modifiers::default();
    vcx.simulate_mouse_down(at(right - WIDTH), MouseButton::Left, none);
    vcx.run_until_parked();
    vcx.simulate_mouse_move(at(right - 520.), MouseButton::Left, none);
    vcx.run_until_parked();
    let width = |vcx: &mut VisualTestContext| layout.read_with(vcx, |l, _| l.state.side_pane_width);
    assert_eq!(width(vcx), 520.);
    vcx.simulate_mouse_up(at(right - 520.), MouseButton::Left, none);
    vcx.run_until_parked();
    vcx.simulate_mouse_move(at(right - 600.), None, none);
    vcx.run_until_parked();
    assert_eq!(width(vcx), 520., "still resizing after mouse-up");
}

const LIST: &str = "- Steps:\n\n  ```mermaid\n  graph TD;\n    Low-->High\n  ```\n";
const QUOTE: &str = "> ```mermaid\n> graph TD;\n>   Ebb-->Flood\n> ```\n";
const MERGED: &str = "Both agree:\n\n```mermaid\ngraph TD;\n  Neap-->Spring\n```\n";
const MINE: &str = "Please draw:\n\n```mermaid\ngraph TD;\n  Slack-->Surge\n```\n";

/// A chat whose answer `a1` shows `answer` (its text block), keeps an
/// older version `a0` showing `older`, and has a merged response; and
/// whose question `u1` holds a block of its own.
fn tides(answer: &str, older: &str) -> ChatResult {
    let text = |md: &str| serde_json::json!([{"kind": "text", "markdown": md}]);
    detail(
        "c1",
        serde_json::json!({}),
        serde_json::json!([
            {"id": "u1", "role": "user", "content": MINE, "timestampMs": 1},
            {"id": "a1", "role": "assistant", "timestampMs": 2, "content": answer,
             "blocks": text(answer), "merged": MERGED,
             "versions": [{"id": "a0", "timestampMs": 1, "content": older,
                           "blocks": text(older)}]},
        ]),
    )
}

/// A block shown on its own stays while its row shows it, wherever the
/// row draws it (an answer's text inside a list or a quote, a merged
/// response, your own message), and goes when the row stops showing it:
/// another version, an edit, the message deleted.
#[gpui_kit::test]
fn a_block_shown_alone_stays_while_its_row_shows_it(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let b = bench(&daemon, cx);
    let answer = format!("{LIST}\n{QUOTE}");
    let extended = LIST.replace("Low-->High", "Low-->High\n    High-->Low");
    let store = chat_store_of(&daemon, "c1", tides(&answer, &extended), cx);
    b.pane.update(cx, |p, cx| p.bind(Some(store.clone()), cx));
    let vcx = window(&b.pane, cx);
    let showing = |vcx: &mut VisualTestContext| b.pane.read_with(vcx, |p, _| p.selection.showing());
    let stays = |key: &str, code: &str, vcx: &mut VisualTestContext| {
        b.pane
            .update(vcx, |p, cx| p.show_block(key, "mermaid", code, cx));
        vcx.run_until_parked();
        assert!(
            matches!(showing(vcx), Showing::Block(ref b) if b.code == code),
            "{key}: {:?}",
            showing(vcx)
        );
    };
    stays("a1", "graph TD;\n  Low-->High", vcx);
    stays("a1", "graph TD;\n  Ebb-->Flood", vcx);
    stays("a1", "graph TD;\n  Neap-->Spring", vcx);
    stays("user-u1", "graph TD;\n  Slack-->Surge", vcx);

    // Another version of the answer, its diagram only extended (an edge
    // added): the block it showed is not on screen any more, so it goes.
    stays("a1", "graph TD;\n  Low-->High", vcx);
    store.update(vcx, |s, cx| s.show_version("a1", 0, cx));
    vcx.run_until_parked();
    assert_eq!(showing(vcx), Showing::Nothing);
    store.update(vcx, |s, cx| s.show_version("a1", 1, cx));

    // An edit that changes the block: it goes.
    stays("a1", "graph TD;\n  Ebb-->Flood", vcx);
    let edited = answer.replace("Ebb-->Flood", "Ebb-->Slack");
    daemon.returns::<methods::ChatsGet>(tides(&edited, "No diagram."));
    store.update(vcx, |s, cx| s.fetch(cx));
    vcx.run_until_parked();
    assert_eq!(showing(vcx), Showing::Nothing);

    // The message deleted: its block goes.
    stays("user-u1", "graph TD;\n  Slack-->Surge", vcx);
    daemon.returns::<methods::ChatsGet>(detail("c1", serde_json::json!({}), serde_json::json!([])));
    store.update(vcx, |s, cx| s.fetch(cx));
    vcx.run_until_parked();
    assert_eq!(showing(vcx), Showing::Nothing);
}

/// Open in Browser waits for the core's answer: the page it saves is never
/// changed after. A diagram that can't be drawn goes there as its code.
#[gpui_kit::test]
fn a_diagram_goes_to_the_browser_only_once_it_is_drawn(cx: &mut TestAppContext) {
    const CODE: &str = "graph TD;\n  Wp13Low-->Wp13High";
    let daemon = FakeDaemon::new();
    daemon.on::<methods::DiagramsRender>(|_| {
        Err(conduit_daemon::protocol::error(
            conduit_daemon::protocol::codes::INVALID_PARAMS,
            "no",
        ))
    });
    let held = daemon.hold::<methods::DiagramsRender>();
    let b = bench(&daemon, cx);
    let answer = format!("```mermaid\n{CODE}\n```\n");
    let store = chat_store_of(&daemon, "c1", tides(&answer, "No diagram."), cx);
    b.pane.update(cx, |p, cx| p.bind(Some(store.clone()), cx));
    let vcx = window(&b.pane, cx);
    b.pane
        .update(vcx, |p, cx| p.show_block("a1", "mermaid", CODE, cx));
    vcx.run_until_parked();
    let offered = |vcx: &mut VisualTestContext| {
        b.pane.update(vcx, |p, cx| {
            let entries = p.entries(cx);
            let shown = p.shown(&entries, cx).expect("the diagram");
            assert_eq!(shown.code, CODE);
            p.browser_rule(&shown, false, cx).is_some()
        })
    };
    assert_eq!(daemon.calls::<methods::DiagramsRender>().len(), 1);
    assert!(!offered(vcx), "an empty page");
    held.release();
    vcx.run_until_parked();
    assert!(offered(vcx));
}

/// An answer run again under a new id (as Open WebUI does): its row keeps
/// the old answer's key while it draws the new answer, and Preview on
/// a block of it, given the new id, stays shown.
#[gpui_kit::test]
fn a_regenerated_answers_block_stays_shown(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let b = bench(&daemon, cx);
    let store = chat_store_of(&daemon, "c1", tides("Plain.", "No diagram."), cx);
    daemon.returns::<methods::TurnsRegenerate>(conduit_protocol::SendTurnAccepted {
        chat_id: "c1".into(),
        user_message_id: "u1".into(),
        assistant_message_id: "a2".into(),
    });
    store.update(cx, |s, cx| s.regenerate("a1", None, cx));
    cx.run_until_parked();
    let text = conduit_protocol::MessageBlockDto {
        markdown: Some(LIST.into()),
        ..crate::stores::chat::empty_block(conduit_protocol::MessageBlockKind::Text)
    };
    store.update(cx, |s, cx| {
        s.on_event(
            &Event::TurnBlocks(TurnBlocks {
                open_web_ui_links: None,
                chat_id: "c1".into(),
                message_id: "a2".into(),
                blocks: vec![text],
                artifacts: vec![],
                tasks: None,
                change: None,
            }),
            cx,
        )
    });
    b.pane.update(cx, |p, cx| p.bind(Some(store.clone()), cx));
    let vcx = window(&b.pane, cx);
    b.pane.update(vcx, |p, cx| {
        p.show_block("a2", "mermaid", "graph TD;\n  Low-->High", cx)
    });
    vcx.run_until_parked();
    let showing = b.pane.read_with(vcx, |p, _| p.selection.showing());
    assert!(matches!(showing, Showing::Block(_)), "{showing:?}");
}

/// The pane's list follows the rows through a regenerate: the replaced
/// answer's page while its row still draws it, then (the new answer's
/// words in, no page yet) nothing of it, read through the pane's own
/// cached list.
#[gpui_kit::test]
fn a_regenerate_drops_the_old_page_once_the_new_words_show(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let b = bench(&daemon, cx);
    let store = chat_store_of(
        &daemon,
        "c1",
        detail(
            "c1",
            serde_json::json!({}),
            serde_json::json!([
                {"id": "u1", "role": "user", "content": "q", "timestampMs": 1},
                {"id": "a1", "role": "assistant", "timestampMs": 2, "content": "old",
                 "blocks": [{"kind": "text", "markdown": "old"}],
                 "artifacts": [{"kind": "html", "content": "<p>old</p>"}]},
            ]),
        ),
        cx,
    );
    daemon.returns::<methods::TurnsRegenerate>(conduit_protocol::SendTurnAccepted {
        chat_id: "c1".into(),
        user_message_id: "u1".into(),
        assistant_message_id: "a2".into(),
    });
    b.pane.update(cx, |p, cx| p.bind(Some(store.clone()), cx));
    let listed = |cx: &mut TestAppContext| {
        b.pane.update(cx, |p, cx| {
            p.entries(cx)
                .iter()
                .map(|a| a.artifact.content.clone())
                .collect::<Vec<_>>()
        })
    };
    store.update(cx, |s, cx| s.regenerate("a1", None, cx));
    cx.run_until_parked();
    assert_eq!(listed(cx), ["<p>old</p>"]);
    let text = conduit_protocol::MessageBlockDto {
        markdown: Some("new".into()),
        ..crate::stores::chat::empty_block(conduit_protocol::MessageBlockKind::Text)
    };
    store.update(cx, |s, cx| {
        s.on_event(
            &Event::TurnBlocks(TurnBlocks {
                open_web_ui_links: None,
                chat_id: "c1".into(),
                message_id: "a2".into(),
                blocks: vec![text],
                artifacts: vec![],
                tasks: None,
                change: None,
            }),
            cx,
        )
    });
    assert!(listed(cx).is_empty(), "{:?}", listed(cx));
}

/// A comparison whose first column is run again under a new id while
/// the next column's page comes after its own: the pane opens on that
/// column's new page as it completes (not the chat's newest), and
/// Preview on the new answer's block opens that page, not the block
/// alone.
#[gpui_kit::test]
fn a_regenerated_columns_page_is_the_one_shown(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let b = bench(&daemon, cx);
    let page = |c: &str| serde_json::json!([{"kind": "html", "content": c}]);
    let store = chat_store_of(
        &daemon,
        "c1",
        detail(
            "c1",
            serde_json::json!({"branch": true}),
            serde_json::json!([
                {"id": "u1", "role": "user", "content": "Compare", "timestampMs": 1},
                {"id": "a1", "role": "assistant", "timestampMs": 2, "content": "A",
                 "model": "m", "artifacts": page("<p>column a</p>"),
                 "siblingIds": ["a1", "b1"],
                 "comparison": [
                     {"index": 0, "answerIds": ["a1"], "model": "m"},
                     {"index": 1, "answerIds": ["b1"], "model": "m2"}],
                 "versions": [{"id": "b1", "timestampMs": 3, "content": "B", "model": "m2",
                               "slot": 1, "artifacts": page("<p>column b</p>")}]},
            ]),
        ),
        cx,
    );
    daemon.returns::<methods::TurnsRegenerate>(conduit_protocol::SendTurnAccepted {
        chat_id: "c1".into(),
        user_message_id: "u1".into(),
        assistant_message_id: "a2".into(),
    });
    store.update(cx, |s, cx| s.regenerate("a1", None, cx));
    cx.run_until_parked();
    b.pane.update(cx, |p, cx| p.bind(Some(store.clone()), cx));
    let vcx = window(&b.pane, cx);
    let shown = |vcx: &mut VisualTestContext| {
        b.pane.update(vcx, |p, cx| {
            let entries = p.entries(cx);
            match p.selection.showing() {
                Showing::Artifact(i) => entries.get(i).map(|e| e.artifact.content.clone()),
                _ => None,
            }
        })
    };
    let again = "<p>column a again</p>";
    store.update(vcx, |s, cx| {
        s.on_event(&frame_of("a2", vec![]), cx);
        s.on_event(&frame_of("a2", vec![again]), cx);
    });
    vcx.run_until_parked();
    let newest = b.pane.update(vcx, |p, cx| {
        p.entries(cx).last().map(|e| e.artifact.content.clone())
    });
    assert_eq!(newest.as_deref(), Some("<p>column b</p>"));
    assert_eq!(
        shown(vcx).as_deref(),
        Some(again),
        "the completion chose another page"
    );

    b.pane.update(vcx, |p, cx| p.step(-1, cx));
    b.pane
        .update(vcx, |p, cx| p.show_block("a2", "html", again, cx));
    vcx.run_until_parked();
    assert_eq!(
        shown(vcx).as_deref(),
        Some(again),
        "Preview showed the block alone"
    );
}

/// An answer `id` streaming with these pages.
fn frame_of(id: &str, pages: Vec<&str>) -> Event {
    Event::TurnBlocks(TurnBlocks {
        open_web_ui_links: None,
        chat_id: "c1".into(),
        message_id: id.into(),
        blocks: vec![],
        artifacts: pages
            .into_iter()
            .map(|c| ArtifactDto {
                kind: ArtifactKindDto::Html,
                content: c.into(),
            })
            .collect(),
        tasks: None,
        change: None,
    })
}

/// A chat whose answer `a1` shows page `shown`, keeps an older version
/// with page `older`.
fn paged(shown: &str, older: &str) -> ChatResult {
    let page = |c: &str| serde_json::json!([{"kind": "html", "content": c}]);
    detail(
        "c1",
        serde_json::json!({}),
        serde_json::json!([
            {"id": "u1", "role": "user", "content": "Make it", "timestampMs": 1},
            {"id": "a1", "role": "assistant", "timestampMs": 2, "content": "Page",
             "artifacts": page(shown),
             "versions": [{"id": "a0", "timestampMs": 1, "content": "Older",
                           "artifacts": page(older)}]},
        ]),
    )
}

fn save_failed(pane: &Entity<SidePane>, vcx: &mut VisualTestContext) -> bool {
    pane.read_with(vcx, |p, _| p.save_failed.is_some())
}

/// A save's result is told only while the pane shows the very thing
/// saved, as the save answers: not once another page arrived and was
/// chosen while drawing (Detect Artifacts off, so nothing else moved the
/// pane on), nor once another version of the answer is shown.
#[gpui_kit::test]
fn a_save_result_tells_only_what_is_still_shown(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let b = bench(&daemon, cx);
    b.settings.update(cx, |s, cx| {
        s.set_desktop(|d| d.detect_artifacts = false, cx)
    });
    let store = chat_store_of(&daemon, "c1", paged("<p>one</p>", "<p>zero</p>"), cx);
    let versioned = chat_store_of(&daemon, "c1", paged("<p>one</p>", "<p>zero</p>"), cx);
    b.pane.update(cx, |p, cx| p.bind(Some(store.clone()), cx));
    let vcx = window(&b.pane, cx);
    let saved = |code: &str| (PreviewKind::Html, code.to_string());

    // Another answer brings a page; drawing chooses it.
    store.update(vcx, |s, cx| {
        s.on_event(
            &Event::TurnBlocks(TurnBlocks {
                open_web_ui_links: None,
                chat_id: "c1".into(),
                message_id: "a2".into(),
                blocks: vec![],
                artifacts: vec![ArtifactDto {
                    kind: ArtifactKindDto::Html,
                    content: "<p>two</p>".into(),
                }],
                tasks: None,
                change: None,
            }),
            cx,
        )
    });
    vcx.run_until_parked();
    b.pane
        .update(vcx, |p, cx| p.save_finished(saved("<p>one</p>"), true, cx));
    assert!(!save_failed(&b.pane, vcx), "told over another page");
    b.pane
        .update(vcx, |p, cx| p.save_finished(saved("<p>two</p>"), true, cx));
    assert!(save_failed(&b.pane, vcx));

    // Another version shown: the save of the page it replaced says
    // nothing.
    b.pane
        .update(vcx, |p, cx| p.bind(Some(versioned.clone()), cx));
    vcx.run_until_parked();
    versioned.update(vcx, |s, cx| s.show_version("a1", 0, cx));
    vcx.run_until_parked();
    b.pane
        .update(vcx, |p, cx| p.save_finished(saved("<p>one</p>"), true, cx));
    assert!(!save_failed(&b.pane, vcx), "told over another version");
}

/// Open in Window and Open in Browser draw a page in the colours the
/// pane drew it in: an HTML artifact stays a white page with dark text
/// in a dark app; a diagram follows the app.
#[test]
fn a_page_keeps_the_panes_colours_wherever_it_moves() {
    let dark = conduit_components::theme::ConduitTheme::new(
        "conduit",
        true,
        Default::default(),
        gpui_kit::black(),
    );
    let shown = |light| Shown {
        title: "HTML Preview".into(),
        kind: PreviewKind::Html,
        lang: "html".into(),
        code: "<p>Synthetic tide</p>".into(),
        light,
    };
    assert_eq!(page_theme(&shown(true), &dark), PreviewTheme::plain(false));
    assert!(page_theme(&shown(false), &dark).dark);
}
