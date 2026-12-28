use std::cell::{Cell, RefCell};

use gpui_kit::{Entity, TestAppContext, VisualTestContext};
use serde_json::json;

use super::*;
use crate::stores::chat::{ChatStore, Role, RowItem, Subscribe, empty_block};
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::chat::held_page::{HeldPage, PageView};
use crate::views::chat::rows::{AssistantRow, RowFlags, RowHost, RowSink};

type Said = Rc<RefCell<Vec<Value>>>;

struct Recorder(Said);

impl Frame for Recorder {
    fn deliver(&self, message: &Value) {
        self.0.borrow_mut().push(message.clone());
    }

    fn view(&self) -> Option<Rc<InlineWebView>> {
        None
    }
}

/// A page with no web view: what the app told it, and how it speaks.
pub struct FakePage {
    pub told: Said,
    pub says: mpsc::UnboundedSender<String>,
}

impl FakePage {
    pub fn open(view: &Entity<VisualizationView>, vcx: &mut VisualTestContext) -> Self {
        let told = Said::default();
        let (says, said) = mpsc::unbounded();
        let frame = Box::new(Recorder(told.clone()));
        view.update_in(vcx, |v, window, cx| {
            v.begin(frame, "purify()".into(), None, said, window, cx);
        });
        Self { told, says }
    }

    pub fn say(&self, message: Value, vcx: &mut VisualTestContext) {
        self.says.unbounded_send(message.to_string()).unwrap();
        vcx.run_until_parked();
    }

    /// The types of what it was told since the last time.
    pub fn heard(&self) -> Vec<String> {
        let told = std::mem::take(&mut *self.told.borrow_mut());
        let kind = |m: &Value| m["type"].as_str().unwrap().to_string();
        told.iter().map(kind).collect()
    }

    pub fn start(&self, vcx: &mut VisualTestContext) {
        self.say(json!({"type": "connected"}), vcx);
        self.say(json!({"type": "ready"}), vcx);
    }
}

pub fn drawing(state: &str, html: &str) -> VisualizationDto {
    serde_json::from_value(json!({"title": "Tides", "html": html, "state": state})).unwrap()
}

fn chat(cx: &mut TestAppContext) -> (FakeDaemon, Entity<ChatStore>, RowHost) {
    cx.update(crate::views::test_globals);
    let daemon = FakeDaemon::new();
    let subscribe: Subscribe = Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
    let host = RowHost {
        store: store.downgrade(),
        pane: RowSink::None,
        server_id: None,
        composer: None,
    };
    (daemon, store, host)
}

fn wait(ms: u64, vcx: &mut VisualTestContext) {
    vcx.executor().advance_clock(Duration::from_millis(ms));
    vcx.run_until_parked();
}

/// What streams in is shown a little at a time and never run; the accepted
/// whole is run once, and one that changed after that in a page of its own.
#[gpui_kit::test]
fn a_drawing_is_shown_as_it_comes_and_run_once(cx: &mut TestAppContext) {
    let (_daemon, _store, host) = chat(cx);
    let shown = drawing("streaming", "<p>High");
    let (view, vcx) =
        cx.add_window_view(|_, _| VisualizationView::new("a1-v1".into(), host, shown));
    let page = FakePage::open(&view, vcx);
    page.start(vcx);
    assert_eq!(page.heard(), ["init"]);
    for html in ["<p>High water", "<p>High water at six"] {
        view.update(vcx, |v, cx| {
            v.set(&drawing("streaming", html), false, false, cx)
        });
    }
    wait(150, vcx);
    let told = page.told.borrow().clone();
    assert_eq!(told, [messages::preview("<p>High water at six")]);
    page.heard();

    let whole = drawing("accepted", "<p>High water at six</p>");
    // Accepted, and then its call ends.
    for done in [false, true] {
        view.update(vcx, |v, cx| v.set(&whole, done, false, cx));
        wait(150, vcx);
    }
    let told = page.told.borrow().clone();
    assert_eq!(told, [messages::finalize("<p>High water at six</p>", None)]);
    page.say(json!({"type": "initialized"}), vcx);
    page.say(json!({"type": "height", "value": 9000}), vcx);
    view.read_with(vcx, |v, cx| {
        assert_eq!((v.height, v.line(cx)), (MAX_HEIGHT, None));
        assert!(v.page.is_some());
    });

    view.update(vcx, |v, cx| {
        v.set(&drawing("accepted", "<p>Low</p>"), true, false, cx)
    });
    view.read_with(vcx, |v, _| {
        assert!(v.page.is_none() && v.wants_page());
        assert_eq!(v.height, MAX_HEIGHT);
    });
}

/// A web view whose rules can't be compiled, as [`HeldPage`] sees it.
struct NoRules(Rc<Cell<usize>>);

impl PageView for NoRules {
    fn set_rules(&self, _: &str, done: Box<dyn FnOnce(bool)>) {
        done(false);
    }

    fn load(&self, _: &str) {
        self.0.set(self.0.get() + 1);
    }
}

/// With nothing to hold it to its limits there is no page: the call's own line
/// and a sentence instead, for good.
#[gpui_kit::test]
fn a_drawing_without_its_rules_is_never_loaded(cx: &mut TestAppContext) {
    let (_daemon, _store, host) = chat(cx);
    let shown = drawing("accepted", "<p>High water</p>");
    let (view, vcx) =
        cx.add_window_view(|_, _| VisualizationView::new("a1-v1".into(), host, shown));
    let loaded = Rc::new(Cell::new(0));
    let held = HeldPage::new(NoRules(loaded.clone()), &json!([]));
    held.load("<p>High water</p>");
    let (told, (_says, said)) = (Said::default(), mpsc::unbounded());
    view.update_in(vcx, |v, window, cx| {
        let frame = Box::new(Recorder(told.clone()));
        v.begin(frame, "purify()".into(), held.refused(), said, window, cx);
    });
    vcx.run_until_parked();
    assert_eq!(loaded.get(), 0);
    assert!(told.borrow().is_empty());
    view.update(vcx, |v, cx| {
        assert!(v.page.is_none() && v.needs_tool_row() && !v.draws());
        let words = cx.l10n().visualization_could_not_start();
        assert_eq!(v.line(cx), Some((words, true)));
        v.sleep(cx);
        assert!(!v.wants_page());
    });
}

/// Chart.js is asked for only by a drawing that runs with it. Where the server
/// gives no script the call's own line shows, until it comes back into view.
#[gpui_kit::test]
fn a_drawing_without_its_scripts_says_so_and_tries_again(cx: &mut TestAppContext) {
    let (daemon, _store, host) = chat(cx);
    daemon.once::<methods::EmbedsVisualizationLibrary>(Ok(serde_json::from_value(
        json!({"source": "Chart()"}),
    )
    .unwrap()));
    let mut shown = drawing("accepted", "<canvas></canvas>");
    shown.chartjs = true;
    let (view, vcx) =
        cx.add_window_view(|_, _| VisualizationView::new("a1-v1".into(), host, shown));
    let page = FakePage::open(&view, vcx);
    assert!(
        daemon
            .calls::<methods::EmbedsVisualizationLibrary>()
            .is_empty()
    );
    page.start(vcx);
    assert_eq!(
        page.told.borrow().last(),
        Some(&messages::finalize("<canvas></canvas>", Some("Chart()")))
    );

    // The next page's isn't answered.
    let page = FakePage::open(&view, vcx);
    page.start(vcx);
    view.update(vcx, |v, cx| {
        assert!(v.page.is_none() && v.needs_tool_row() && !v.wants_page());
        let words = cx.l10n().visualization_libraries_unavailable();
        assert_eq!(v.line(cx), Some((words, true)));
        v.sleep(cx);
        assert!(v.wants_page());
    });
}

/// Rows as a window has them, `each` with a drawing.
struct Rows(Vec<Entity<AssistantRow>>);

impl Render for Rows {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        div()
            .size_full()
            .child(super::super::inline_web::frame_start())
            .children(self.0.iter().cloned())
            .child(super::super::inline_web::frame_end())
    }
}

/// However many there are, only so many ask for a page; and one that can't be
/// drawn is a tool row again.
#[gpui_kit::test]
fn a_window_has_only_so_many_pages(cx: &mut TestAppContext) {
    let (daemon, _store, host) = chat(cx);
    let asking = daemon.hold::<methods::EmbedsVisualization>();
    let item = |n: usize, state: &str| {
        let call = json!({"id": format!("v{n}"), "name": "render_visualization",
            "arguments": "{}", "done": true, "visualization": drawing(state, "<p>x</p>")});
        let mut block = empty_block(conduit_protocol::MessageBlockKind::ToolCalls);
        block.calls = Some(vec![serde_json::from_value(call).unwrap()]);
        RowItem {
            key: format!("a{n}"),
            role: Role::Assistant,
            blocks: vec![block],
            ..Default::default()
        }
    };
    let (rows, vcx) = cx.add_window_view(|_, cx| {
        Rows(
            (0..9)
                .map(|n| {
                    let (host, item) = (host.clone(), item(n, "accepted"));
                    cx.new(|_| AssistantRow::new(host, item, RowFlags::default()))
                })
                .collect(),
        )
    });
    vcx.run_until_parked();
    assert_eq!(
        daemon.calls::<methods::EmbedsVisualization>().len(),
        live::MOST
    );
    let number = conduit_protocol::MessageBlockKind::ToolCalls as usize * 10_000;
    let line = |vcx: &mut VisualTestContext| {
        let name: &'static str = Box::leak(format!("tool-a0-{number}-0").into_boxed_str());
        vcx.debug_bounds(name).is_some()
    };
    assert!(!line(vcx));
    rows.update(vcx, |rows, cx| {
        rows.0[0].update(cx, |row, cx| {
            row.set(item(0, "invalid"), RowFlags::default(), cx);
        });
    });
    vcx.run_until_parked();
    assert!(line(vcx));
    drop(asking);
}

/// No page is asked for while the admin's rule isn't known, and one that is
/// there goes when the rule is another.
#[gpui_kit::test]
fn a_drawing_goes_by_the_rule_of_the_servers_admin(cx: &mut TestAppContext) {
    let (daemon, _store, host) = chat(cx);
    let asked = daemon.hold::<methods::EmbedsVisualization>();
    let temp = crate::temp_dir_for_test();
    let stores = cx.update(|cx| crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx));
    let session = stores.session.clone();
    cx.update(|cx| crate::install_state_for_test(stores, cx));
    let say = |rule: Option<&str>, cx: &mut gpui_kit::App| {
        session.update(cx, |s, cx| {
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                embed_rule: rule.map(Into::into),
                ..Default::default()
            });
            cx.notify();
        });
    };
    cx.update(|cx| say(None, cx));
    let shown = drawing("accepted", "<p>High water</p>");
    let (view, vcx) =
        cx.add_window_view(|_, _| VisualizationView::new("a1-v1".into(), host, shown));
    let asks = || daemon.calls::<methods::EmbedsVisualization>().len();
    let wake = |vcx: &mut VisualTestContext| {
        view.update_in(vcx, |v, window, cx| v.wake(window, cx));
        vcx.run_until_parked();
    };
    wake(vcx);
    assert_eq!(asks(), 0);
    view.update(vcx, |v, cx| {
        assert!(!v.wants_page());
        assert_eq!(
            v.line(cx),
            Some((cx.l10n().we_couldnt_reach_server(), true))
        );
    });

    vcx.update(|_, cx| say(Some(""), cx));
    view.read_with(vcx, |v, _| assert!(v.missing.is_none() && v.wants_page()));
    wake(vcx);
    assert_eq!(asks(), 1);
    FakePage::open(&view, vcx);
    // Read again, and the same: it stays.
    for rule in [None, Some("")] {
        vcx.update(|_, cx| say(rule, cx));
        view.read_with(vcx, |v, _| assert!(v.page.is_some(), "{rule:?}"));
    }
    vcx.update(|_, cx| say(Some("script-src 'none'"), cx));
    view.read_with(vcx, |v, _| assert!(v.page.is_none() && v.wants_page()));
    drop(asked);
}
