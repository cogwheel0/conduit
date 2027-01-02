//! Switching on a tool that wants a sign-in of the user's own: its page
//! opens, and the tool is on once the user is signed in.

use std::collections::BTreeSet;

use conduit_daemon::RpcError;
use conduit_protocol::{ErrorCode, ToolSignInStart, WebSignInCallback, methods};
use conduit_protocol::{ToolSignInCancel, ToolSignInStarted, ToolSummary};
use futures::channel::oneshot;
use gpui_kit::{App, AsyncApp, Context, Entity, Global, Subscription, Task, WeakEntity};

use super::{ComposerEvent, ComposerStore};
use crate::l10n::L10n;
use crate::shell::sso::tool_sign_in::PageEnd;

pub(super) type Page =
    fn(ToolSignInStarted, String, oneshot::Receiver<()>, &mut App) -> Task<PageEnd>;

/// The one sign-in to a tool there can be, for every window: the daemon keeps
/// one too. Whoever takes it from here ends it, and does what follows. What
/// comes back later finds it gone, and changes nothing.
#[derive(Default)]
struct ToolSignIns {
    last: u64,
    open: Option<Attempt>,
}

impl Global for ToolSignIns {}

struct Attempt {
    id: u64,
    /// The daemon it was begun with.
    daemon: Option<u32>,
    tool_id: String,
    composer: WeakEntity<ComposerStore>,
    /// The window closes when this goes.
    _page: oneshot::Sender<()>,
    /// Ends it when its composer goes.
    _released: Subscription,
}

/// A sign-out of a tool in Settings: set as the user asks for it, and once it is
/// `done`. Every open message box drops the tool as it is asked for. Later a
/// list couldn't tell this sign-in from one that ran out, which keeps its pick.
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct ToolSignOut {
    pub(crate) id: String,
    pub(crate) done: bool,
}

impl Global for ToolSignOut {}

/// Has `composer` drop each tool the user signs out of, and, once that is done,
/// ask for a sign-in when it is picked again, also before the tools are read
/// anew.
pub(crate) fn follow_sign_outs(composer: &Entity<ComposerStore>, cx: &mut App) -> Subscription {
    let composer = composer.downgrade();
    cx.observe_global::<ToolSignOut>(move |cx| {
        let ToolSignOut { id, done } = cx.global::<ToolSignOut>().clone();
        let _ = composer.update(cx, |s, cx| {
            s.tool_ids.remove(&id);
            cx.notify();
            if !done {
                return;
            }
            if let Some(tool) = s.options.tools.iter_mut().find(|t| t.id == id) {
                (tool.signed_in, tool.needs_sign_in) = (false, true);
            }
            // An answer still out may be from before.
            if s.route_pending {
                s.refresh_options(cx);
            }
        });
    })
}

/// What came of a tool's sign-in.
enum Outcome {
    SignedIn(ToolSummary),
    Closed,
    Failed(Option<RpcError>),
    /// No page: a list of saved servers could not be read.
    ServersUnread,
    /// It led to a page its window does not load, at this host.
    Blocked(String),
    /// Handed to the server, with no word on whether it counts.
    Unknown(RpcError),
}

/// The process of the daemon that runs, when it is known.
fn daemon_process(cx: &App) -> Option<u32> {
    let connection = &cx.try_global::<crate::AppState>()?.connection;
    connection.read(cx).process()
}

/// Whether another account, or another session of it, took over: nothing is
/// said. The account's own session ran out without that reason.
pub(crate) fn replaced(error: &RpcError) -> bool {
    error.code == ErrorCode::SessionExpired
        && error.args.get("reason").is_some_and(|r| r == "superseded")
}

/// Why a tool's sign-in did not finish, as the notice says it.
pub(crate) fn failure_text(l10n: &L10n, error: Option<&RpcError>) -> String {
    let Some(error) = error else {
        return l10n.web_sign_in_not_finished();
    };
    match error.code {
        ErrorCode::SignInFailed => match error.args.get("reason").map(String::as_str) {
            Some("declined") => l10n.browser_sign_in_error_access_denied(),
            Some("notSetUp") => l10n.tool_sign_in_not_set_up(),
            _ => l10n.web_sign_in_not_finished(),
        },
        _ => crate::views::words::sign_in_rpc_error(error, l10n),
    }
}

/// `tool`'s row in the + menu.
pub(crate) fn row_label(l10n: &L10n, tool: &ToolSummary) -> String {
    if tool.needs_sign_in {
        format!("{} — {}", tool.name, l10n.sign_in())
    } else {
        tool.name.clone()
    }
}

impl ComposerStore {
    /// Opens `id`'s sign-in when it needs one before it can be on, and says
    /// whether it did. The tool is picked meanwhile, and reads as off
    /// ([`Self::tools_on`]).
    pub(super) fn sign_in_to_tool(&mut self, id: &str, cx: &mut Context<Self>) -> bool {
        let mut tools = self.options.tools.iter();
        let Some(tool) = tools.find(|t| t.id == id && t.needs_sign_in).cloned() else {
            return false;
        };
        self.end_tool_sign_in(false, cx);
        cx.emit(ComposerEvent::ToolSignInBegun);
        self.tool_ids.insert(tool.id.clone());
        let (page_open, mut stop) = oneshot::channel();
        let composer = cx.weak_entity();
        let daemon = daemon_process(cx);
        let sign_ins = cx.default_global::<ToolSignIns>();
        sign_ins.last += 1;
        let id = sign_ins.last;
        let released = cx.on_release(move |_, cx| {
            let open = &mut cx.default_global::<ToolSignIns>().open;
            drop(open.take_if(|attempt| attempt.id == id));
        });
        cx.default_global::<ToolSignIns>().open = Some(Attempt {
            id,
            daemon,
            tool_id: tool.id.clone(),
            composer,
            _page: page_open,
            _released: released,
        });
        let page = self.tool_sign_in_page;
        let rpc = self.rpc.clone();
        let begin = rpc.call::<methods::ComposerBeginToolSignIn>(&ToolSignInStart {
            tool_id: tool.id.clone(),
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let outcome = 'ended: {
                let started = match begin.await {
                    Ok(started) => started,
                    Err(e) => break 'ended Outcome::Failed(Some(e)),
                };
                let attempt_id = started.attempt_id.clone();
                let end = if stop.try_recv().is_err() {
                    PageEnd::Replaced
                } else {
                    let window = cx.update(|cx| page(started, tool.name.clone(), stop, cx));
                    window.await
                };
                let outcome = match end {
                    PageEnd::Caught(callback_url) => {
                        let callback = WebSignInCallback {
                            callback_url,
                            proxy_cookies: None,
                        };
                        let done = rpc.call::<methods::ComposerCompleteToolSignIn>(&callback);
                        match done.await {
                            Ok(tool) => break 'ended Outcome::SignedIn(tool),
                            Err(e) if e.code == ErrorCode::SignInFailed || replaced(&e) => {
                                Outcome::Failed(Some(e))
                            }
                            Err(e) => break 'ended Outcome::Unknown(e),
                        }
                    }
                    PageEnd::Closed | PageEnd::Replaced => Outcome::Closed,
                    PageEnd::TimedOut => Outcome::Failed(None),
                    PageEnd::ServersUnread => Outcome::ServersUnread,
                    PageEnd::Blocked(host) => Outcome::Blocked(host),
                    PageEnd::Failed(why) => {
                        log::warn!("tool sign-in: no window ({why})");
                        Outcome::Failed(None)
                    }
                };
                let cancel = ToolSignInCancel { attempt_id };
                // Sent as it is made: nothing here waits for its answer.
                drop(rpc.call::<methods::ComposerCancelToolSignIn>(&cancel));
                outcome
            };
            let _ = this.update(cx, |s, cx| s.tool_sign_in_ended(id, &tool.id, outcome, cx));
        })
        .detach();
        true
    }

    /// Attempt `id` came back with `outcome`.
    fn tool_sign_in_ended(
        &mut self,
        id: u64,
        tool_id: &str,
        outcome: Outcome,
        cx: &mut Context<Self>,
    ) {
        let open = &mut cx.default_global::<ToolSignIns>().open;
        if open.take_if(|attempt| attempt.id == id).is_none() {
            return;
        }
        match outcome {
            Outcome::SignedIn(tool) => {
                if let Some(known) = self.options.tools.iter_mut().find(|t| t.id == tool.id) {
                    *known = tool;
                }
                self.refresh_options(cx);
            }
            Outcome::Closed => {
                self.tool_ids.remove(tool_id);
            }
            Outcome::Failed(error) => {
                self.tool_ids.remove(tool_id);
                if !error.as_ref().is_some_and(replaced) {
                    cx.emit(ComposerEvent::ToolSignInFailed(error));
                }
            }
            Outcome::ServersUnread => {
                self.tool_ids.remove(tool_id);
                cx.emit(ComposerEvent::ToolSignInServersUnread);
            }
            Outcome::Blocked(host) => {
                self.tool_ids.remove(tool_id);
                cx.emit(ComposerEvent::ToolSignInBlocked(host));
            }
            // The tools' next list says whether it is on.
            Outcome::Unknown(error) => {
                self.refresh_options(cx);
                cx.emit(ComposerEvent::ToolSignInFailed(Some(error)));
            }
        }
        cx.notify();
    }

    /// The tool whose sign-in this composer waits for.
    pub(super) fn signing_in_to(&self, cx: &Context<Self>) -> Option<String> {
        let open = cx.try_global::<ToolSignIns>()?.open.as_ref()?;
        (open.composer.entity_id() == cx.entity_id()).then(|| open.tool_id.clone())
    }

    /// Connected again: a new daemon knows nothing of the sign-in there is,
    /// while the one it was begun with still waits for it.
    pub(super) fn end_tool_sign_in_of_last_daemon(&mut self, cx: &mut Context<Self>) {
        let now = daemon_process(cx);
        let open = &cx.default_global::<ToolSignIns>().open;
        if now.is_none() || open.as_ref().is_some_and(|attempt| attempt.daemon != now) {
            self.end_tool_sign_in(true, cx);
        }
    }

    /// Ends the sign-in there is, this composer's or another's: its window
    /// closes and its tool is off. `say` tells the user it did not finish.
    pub(super) fn end_tool_sign_in(&mut self, say: bool, cx: &mut Context<Self>) {
        let Some(attempt) = cx.default_global::<ToolSignIns>().open.take() else {
            return;
        };
        let end = |s: &mut Self, cx: &mut Context<Self>| {
            s.tool_ids.remove(&attempt.tool_id);
            if say {
                cx.emit(ComposerEvent::ToolSignInFailed(None));
            }
            cx.notify();
        };
        if attempt.composer.entity_id() == cx.entity_id() {
            end(self, cx);
        } else {
            let _ = attempt.composer.update(cx, end);
        }
    }

    /// The tools that read as on: picked, not resting ([`Self::mcp_rest`]), and not waiting
    /// for a sign-in. A turn names those that wait, too: the server answers without one it
    /// can't reach, and says so in the answer.
    pub fn tools_on(&self) -> BTreeSet<String> {
        let waits = |id: &String| {
            let tools = &self.options.tools;
            tools.iter().any(|t| t.needs_sign_in && t.id == *id)
        };
        let picked = self.tool_ids.iter();
        picked
            .filter(|id| !waits(id) && !self.mcp_server_rests(id))
            .cloned()
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use std::cell::{Cell, RefCell};
    use std::rc::Rc;

    use conduit_protocol::ComposerOptions;
    use futures::FutureExt as _;
    use gpui_kit::TestAppContext;

    use super::super::DraftKey;
    use super::super::tests::store;
    use super::*;
    use crate::stores::connection::DaemonPhase;
    use crate::stores::rpc::fake::FakeDaemon;

    const FERRY: &str = "server:mcp:ferry";

    thread_local! {
        /// The pages shown, what ends the last, and how many are open.
        static SHOWN: RefCell<Vec<(String, String)>> = const { RefCell::new(vec![]) };
        static LAST: RefCell<Option<oneshot::Sender<PageEnd>>> = const { RefCell::new(None) };
        static OPEN: Cell<usize> = const { Cell::new(0) };
    }

    fn page(
        started: ToolSignInStarted,
        title: String,
        stop: oneshot::Receiver<()>,
        cx: &mut App,
    ) -> Task<PageEnd> {
        SHOWN.with(|s| s.borrow_mut().push((title, started.approval_url)));
        OPEN.set(OPEN.get() + 1);
        let (last, ended) = oneshot::channel();
        LAST.with(|l| *l.borrow_mut() = Some(last));
        cx.spawn(async move |_| {
            let (mut stop, mut ended) = (stop.fuse(), ended.fuse());
            let end = futures::select_biased! {
                _ = stop => PageEnd::Replaced,
                end = ended => end.unwrap_or(PageEnd::Replaced),
            };
            OPEN.set(OPEN.get() - 1);
            end
        })
    }

    fn end_page(end: PageEnd, cx: &mut TestAppContext) {
        LAST.with(|l| l.borrow_mut().take().expect("a page").send(end))
            .expect("still open");
        cx.run_until_parked();
    }

    fn caught() -> PageEnd {
        PageEnd::Caught("https://chat.example/callback?code=c".into())
    }

    fn ferry(needs_sign_in: bool) -> ToolSummary {
        ToolSummary {
            id: FERRY.into(),
            name: "Ferry desk".into(),
            description: None,
            device: false,
            needs_sign_in,
            signed_in: !needs_sign_in,
        }
    }

    fn composer(daemon: &FakeDaemon, cx: &mut TestAppContext) -> Entity<ComposerStore> {
        let store = store(daemon, Default::default(), cx);
        store.update(cx, |s, _| {
            s.tool_sign_in_page = page;
            s.options.tools = vec![ferry(true)];
        });
        store
    }

    fn setup(cx: &mut TestAppContext) -> (FakeDaemon, Entity<ComposerStore>) {
        let daemon = FakeDaemon::new();
        let begun = std::sync::atomic::AtomicUsize::new(1);
        daemon.on::<methods::ComposerBeginToolSignIn>(move |_| {
            let nth = begun.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Ok(serde_json::to_value(ToolSignInStarted {
                attempt_id: format!("attempt-{nth}"),
                approval_url: "https://login.example/authorize".into(),
                callback_prefix: "https://chat.example/callback".into(),
            })
            .unwrap())
        });
        daemon.returns::<methods::ComposerCompleteToolSignIn>(ferry(false));
        daemon.returns::<methods::ComposerCancelToolSignIn>(conduit_protocol::CancelledResult {
            cancelled: true,
        });
        SHOWN.with(|s| s.borrow_mut().clear());
        LAST.with(|l| *l.borrow_mut() = None);
        OPEN.set(0);
        let store = composer(&daemon, cx);
        (daemon, store)
    }

    type Said = Rc<RefCell<Vec<Option<ErrorCode>>>>;

    /// Why each sign-in of `store` was said not to have finished.
    fn said(store: &Entity<ComposerStore>, cx: &mut TestAppContext) -> Said {
        let seen = Said::default();
        let into = seen.clone();
        cx.update(|cx| {
            cx.subscribe(store, move |_, event: &ComposerEvent, _| {
                if let ComposerEvent::ToolSignInFailed(e) = event {
                    into.borrow_mut().push(e.as_ref().map(|e| e.code.clone()));
                }
            })
            .detach()
        });
        seen
    }

    fn choose(store: &Entity<ComposerStore>, cx: &mut TestAppContext) {
        store.update(cx, |s, cx| s.toggle_tool(FERRY, cx));
        cx.run_until_parked();
    }

    fn picked(store: &Entity<ComposerStore>, cx: &mut TestAppContext) -> bool {
        store.read_with(cx, |s, _| s.tool_ids.contains(FERRY))
    }

    fn is_on(store: &Entity<ComposerStore>, cx: &mut TestAppContext) -> bool {
        store.read_with(cx, |s, _| s.tools_on().contains(FERRY))
    }

    fn cancelled(daemon: &FakeDaemon) -> Vec<String> {
        let calls = daemon.calls::<methods::ComposerCancelToolSignIn>();
        let id = |c: &serde_json::Value| c["attemptId"].as_str().unwrap().to_string();
        calls.iter().map(id).collect()
    }

    fn superseded() -> RpcError {
        let mut error = RpcError::new(ErrorCode::SessionExpired);
        error.args.insert("reason".into(), "superseded".into());
        error
    }

    #[gpui_kit::test]
    fn a_tool_that_wants_a_sign_in_is_on_once_it_is_done(cx: &mut TestAppContext) {
        let (daemon, store) = setup(cx);
        choose(&store, cx);
        assert!(!is_on(&store, cx));
        end_page(caught(), cx);
        assert!(is_on(&store, cx));
        SHOWN.with(|s| {
            let page = ("Ferry desk", "https://login.example/authorize");
            assert_eq!(*s.borrow(), [(page.0.to_string(), page.1.to_string())])
        });
        assert!(cancelled(&daemon).is_empty());
        // On, it is switched off as any other tool.
        choose(&store, cx);
        assert!(!picked(&store, cx));
    }

    /// A tool whose sign-in ran out was picked before: closing the page
    /// leaves it off all the same.
    #[gpui_kit::test]
    fn a_closed_page_leaves_the_tool_off_and_says_nothing(cx: &mut TestAppContext) {
        for ran_out in [false, true] {
            let (daemon, store) = setup(cx);
            let said = said(&store, cx);
            if ran_out {
                store.update(cx, |s, _| s.tool_ids.insert(FERRY.into()));
                assert!(!is_on(&store, cx));
            }
            choose(&store, cx);
            end_page(PageEnd::Closed, cx);
            assert!(!picked(&store, cx) && said.borrow().is_empty());
            assert_eq!(cancelled(&daemon), ["attempt-1"]);
            store.read_with(cx, |s, _| {
                let row = row_label(&L10n::new("en"), &s.options.tools[0]);
                assert_eq!(row, "Ferry desk — Sign In");
            });
        }
    }

    #[gpui_kit::test]
    fn a_sign_in_out_of_time_or_without_a_window_says_so(cx: &mut TestAppContext) {
        for end in [PageEnd::TimedOut, PageEnd::Failed("none".into())] {
            let (daemon, store) = setup(cx);
            let said = said(&store, cx);
            // Whether or not the daemon answers the cancel.
            let _unanswered = daemon.hold::<methods::ComposerCancelToolSignIn>();
            choose(&store, cx);
            end_page(end, cx);
            assert!(!picked(&store, cx));
            assert_eq!(*said.borrow(), [None]);
            assert_eq!(cancelled(&daemon), ["attempt-1"]);
        }
    }

    #[gpui_kit::test]
    fn a_sign_in_that_led_to_a_blocked_page_names_its_host(cx: &mut TestAppContext) {
        let (daemon, store) = setup(cx);
        let told = Rc::new(std::cell::RefCell::new(vec![]));
        let seen = told.clone();
        cx.update(|cx| {
            cx.subscribe(&store, move |_, event, _| {
                if matches!(event, ComposerEvent::ToolSignInBlocked(_)) {
                    let l10n = L10n::new("en");
                    let notice = crate::views::chat::composer::composer_notice(&l10n, event);
                    seen.borrow_mut().extend(notice);
                }
            })
            .detach()
        });
        choose(&store, cx);
        end_page(
            crate::shell::sso::NoPage::Blocked("login.example".into()).into(),
            cx,
        );
        assert!(!picked(&store, cx));
        let said = L10n::new("en").desktop_sign_in_page_blocked("login.example");
        assert_eq!(*told.borrow(), [said]);
        assert_eq!(cancelled(&daemon), ["attempt-1"]);
    }

    #[gpui_kit::test]
    fn a_sign_in_kept_off_by_unread_servers_says_why(cx: &mut TestAppContext) {
        let (daemon, store) = setup(cx);
        let unread = Rc::new(Cell::new(0));
        let seen = unread.clone();
        cx.update(|cx| {
            cx.subscribe(&store, move |_, event, _| {
                if matches!(event, ComposerEvent::ToolSignInServersUnread) {
                    seen.set(seen.get() + 1);
                }
            })
            .detach();
        });
        let said = said(&store, cx);
        choose(&store, cx);
        end_page(PageEnd::ServersUnread, cx);
        assert!(!picked(&store, cx) && said.borrow().is_empty());
        assert_eq!(unread.get(), 1);
        assert_eq!(cancelled(&daemon), ["attempt-1"]);
    }

    /// The daemon keeps one attempt for every window.
    #[gpui_kit::test]
    fn a_second_sign_in_ends_the_first_wherever_it_was_begun(cx: &mut TestAppContext) {
        for another_window in [true, false] {
            let (daemon, first) = setup(cx);
            let second = match another_window {
                true => composer(&daemon, cx),
                false => first.clone(),
            };
            let said = said(&first, cx);
            choose(&first, cx);
            choose(&second, cx);
            assert_eq!((SHOWN.with(|s| s.borrow().len()), OPEN.get()), (2, 1));
            assert_eq!(picked(&first, cx), !another_window);
            assert_eq!(cancelled(&daemon), ["attempt-1"]);
            end_page(caught(), cx);
            assert!(is_on(&second, cx) && said.borrow().is_empty());
        }
    }

    #[gpui_kit::test]
    fn what_comes_back_of_a_replaced_sign_in_changes_nothing(cx: &mut TestAppContext) {
        for at_the_end in [true, false] {
            let (daemon, store) = setup(cx);
            let said = said(&store, cx);
            let refused = RpcError::new(ErrorCode::SignInFailed);
            let late = if at_the_end {
                choose(&store, cx);
                daemon.once::<methods::ComposerCompleteToolSignIn>(Err(refused));
                let late = daemon.hold_one::<methods::ComposerCompleteToolSignIn>(0);
                end_page(caught(), cx);
                late
            } else {
                daemon.once::<methods::ComposerBeginToolSignIn>(Err(refused));
                let late = daemon.hold_one::<methods::ComposerBeginToolSignIn>(0);
                choose(&store, cx);
                late
            };
            choose(&store, cx);
            late.release();
            cx.run_until_parked();
            assert!(picked(&store, cx) && said.borrow().is_empty());
            assert_eq!(OPEN.get(), 1);
            end_page(caught(), cx);
            assert!(is_on(&store, cx));
        }
    }

    /// Whichever window hears of the new daemon first.
    #[gpui_kit::test]
    fn a_new_daemon_ends_the_sign_in_and_says_so_once(cx: &mut TestAppContext) {
        let (daemon, store) = setup(cx);
        let other = composer(&daemon, cx);
        let (said, elsewhere) = (said(&store, cx), said(&other, cx));
        choose(&store, cx);
        for composer in [&other, &store] {
            composer.update(cx, |s, cx| s.reconnected(cx));
            cx.run_until_parked();
        }
        assert_eq!(OPEN.get(), 0);
        assert!(!picked(&store, cx) && elsewhere.borrow().is_empty());
        assert_eq!(*said.borrow(), [None]);
    }

    /// It still waits for the sign-in.
    #[gpui_kit::test]
    fn the_same_daemon_connected_again_keeps_the_sign_in(cx: &mut TestAppContext) {
        let (daemon, store) = setup(cx);
        let temp = crate::temp_dir_for_test();
        let stores = cx.update(|cx| crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx));
        let connection = stores.connection.clone();
        cx.update(|cx| crate::install_state_for_test(stores, cx));
        let connected = |pid, cx: &mut TestAppContext| {
            connection.update(cx, |c, _| c.daemon = DaemonPhase::Running { pid, port: 1 });
            store.update(cx, |s, cx| s.reconnected(cx));
            cx.run_until_parked();
        };
        for pid in [8, 7] {
            connected(7, cx);
            store.update(cx, |s, _| s.options.tools = vec![ferry(true)]);
            choose(&store, cx);
            connected(pid, cx);
            let kept = pid == 7;
            assert_eq!((OPEN.get(), picked(&store, cx)), (kept as usize, kept));
        }
        // Its answer counts too, when it comes after the connection is back.
        let late = daemon.hold_one::<methods::ComposerCompleteToolSignIn>(0);
        end_page(caught(), cx);
        connected(7, cx);
        store.update(cx, |s, _| s.options.tools = vec![ferry(true)]);
        assert!(!is_on(&store, cx));
        late.release();
        cx.run_until_parked();
        assert!(is_on(&store, cx));
    }

    #[gpui_kit::test]
    fn a_composer_that_goes_takes_its_sign_in_with_it(cx: &mut TestAppContext) {
        let (daemon, store) = setup(cx);
        choose(&store, cx);
        assert_eq!(OPEN.get(), 1);
        cx.update(|_| drop(store));
        cx.run_until_parked();
        assert_eq!(OPEN.get(), 0);
        assert_eq!(cancelled(&daemon), ["attempt-1"]);
    }

    fn list(tools: Vec<ToolSummary>, store: &Entity<ComposerStore>, cx: &mut TestAppContext) {
        let options = ComposerOptions {
            tools,
            ..Default::default()
        };
        store.update(cx, |s, cx| s.set_options(options, cx));
    }

    /// `composer.options` offers no tools when they can't be read.
    #[gpui_kit::test]
    fn a_list_without_tools_meanwhile_does_not_cost_the_pick(cx: &mut TestAppContext) {
        for lost in [false, true] {
            let (daemon, store) = setup(cx);
            choose(&store, cx);
            list(vec![], &store, cx);
            if lost {
                let error = RpcError::new(ErrorCode::ConnectionFailed);
                daemon.once::<methods::ComposerCompleteToolSignIn>(Err(error));
            }
            end_page(caught(), cx);
            list(vec![ferry(false)], &store, cx);
            assert!(is_on(&store, cx), "{lost}");
        }
    }

    /// Not one whose sign-in ran out: the server says so in the answer.
    #[gpui_kit::test]
    fn every_message_box_drops_a_tool_as_it_is_signed_out_of(cx: &mut TestAppContext) {
        let (daemon, store) = setup(cx);
        let stores = [store, composer(&daemon, cx)];
        let _follow = cx.update(|cx| stores.each_ref().map(|s| follow_sign_outs(s, cx)));
        let pick = |cx: &mut TestAppContext| {
            for store in &stores {
                store.update(cx, |s, _| s.tool_ids.insert(FERRY.into()));
                list(vec![ferry(true)], store, cx);
                assert!(picked(store, cx));
            }
        };
        pick(cx);
        for store in &stores {
            list(vec![ferry(false)], store, cx);
        }
        // As the user asks for it: a refusal changes nothing, nor does a list
        // that says later that it worked.
        let sign_out = |done: bool, cx: &mut TestAppContext| {
            cx.update(|cx| {
                cx.set_global(ToolSignOut {
                    id: FERRY.into(),
                    done,
                })
            })
        };
        sign_out(false, cx);
        for signed_out in [false, true, false] {
            for store in &stores {
                list(vec![ferry(signed_out)], store, cx);
                assert!(!picked(store, cx));
            }
        }
        pick(cx);
        for store in &stores {
            list(vec![ferry(false)], store, cx);
        }
        sign_out(true, cx);
        assert!(stores.iter().all(|s| !picked(s, cx)));
        // Picked again before the tools are read anew, it asks.
        for store in &stores {
            assert_eq!(
                cx.update(|cx| store.read(cx).options.tools.clone()),
                [ferry(true)]
            );
        }
        // Signed in again in the web app, and run out since.
        pick(cx);
    }

    /// The tools were asked for before the sign-out, and are answered after.
    #[gpui_kit::test]
    fn a_list_from_before_the_sign_out_does_not_undo_it(cx: &mut TestAppContext) {
        let (daemon, store) = setup(cx);
        let _follow = cx.update(|cx| follow_sign_outs(&store, cx));
        let offers = |tool: ToolSummary| {
            daemon.returns::<methods::ComposerOptions>(conduit_protocol::ComposerOptions {
                tools: vec![tool],
                ..Default::default()
            });
        };
        offers(ferry(false));
        let held = daemon.hold_one::<methods::ComposerOptions>(0);
        store.update(cx, |s, cx| s.refresh_options(cx));
        cx.run_until_parked();
        offers(ferry(true));
        cx.update(|cx| {
            cx.set_global(ToolSignOut {
                id: FERRY.into(),
                done: true,
            })
        });
        held.release();
        cx.run_until_parked();
        assert_eq!(
            cx.update(|cx| store.read(cx).options.tools.clone()),
            [ferry(true)]
        );
    }

    #[gpui_kit::test]
    fn a_tool_switched_off_before_the_answer_stays_off(cx: &mut TestAppContext) {
        let (daemon, store) = setup(cx);
        choose(&store, cx);
        let late = daemon.hold_one::<methods::ComposerCompleteToolSignIn>(0);
        end_page(caught(), cx);
        list(vec![ferry(false)], &store, cx);
        choose(&store, cx);
        late.release();
        cx.run_until_parked();
        assert!(!picked(&store, cx));
    }

    #[gpui_kit::test]
    fn the_accounts_own_session_is_said_to_have_ended(cx: &mut TestAppContext) {
        let ended = RpcError::new(ErrorCode::SessionExpired);
        for (error, says) in [
            (ended, vec![Some(ErrorCode::SessionExpired)]),
            (superseded(), vec![]),
        ] {
            let (daemon, store) = setup(cx);
            let said = said(&store, cx);
            daemon.once::<methods::ComposerBeginToolSignIn>(Err(error));
            choose(&store, cx);
            assert!(!picked(&store, cx));
            assert_eq!(*said.borrow(), says);
        }
    }

    /// Lost, the server may have taken it: the tools' next list says.
    #[gpui_kit::test]
    fn a_refused_completion_is_cancelled_and_a_lost_one_stays_picked(cx: &mut TestAppContext) {
        let (daemon, store) = setup(cx);
        let said = said(&store, cx);
        for code in [ErrorCode::SignInFailed, ErrorCode::ConnectionFailed] {
            choose(&store, cx);
            let error = RpcError::new(code.clone());
            daemon.once::<methods::ComposerCompleteToolSignIn>(Err(error));
            end_page(caught(), cx);
            assert_eq!(said.borrow_mut().pop(), Some(Some(code.clone())));
            assert_eq!(picked(&store, cx), code == ErrorCode::ConnectionFailed);
            assert!(!is_on(&store, cx));
            assert_eq!(cancelled(&daemon), ["attempt-1"]);
        }
        store.update(cx, |s, cx| {
            let tools = vec![ferry(false)];
            s.set_options(
                ComposerOptions {
                    tools,
                    ..Default::default()
                },
                cx,
            );
        });
        assert!(is_on(&store, cx));
    }

    /// The server answers without the tool and says so. The new chat is the
    /// draft's: the tool is on there, and the answer under way stays.
    #[gpui_kit::test]
    fn a_message_sent_meanwhile_names_the_tool(cx: &mut TestAppContext) {
        let (daemon, store) = setup(cx);
        choose(&store, cx);
        let key = |chat: Option<&str>| DraftKey {
            chat_id: chat.map(Into::into),
            folder_id: None,
        };
        let sent = store.update(cx, |s, cx| {
            s.draft = Some(key(None));
            let sent = s.turn_options(vec![]);
            s.adopt_draft(key(Some("harbour")), "", cx);
            sent
        });
        assert_eq!(sent.tool_ids, [FERRY]);
        end_page(caught(), cx);
        assert!(is_on(&store, cx));
        let turns = daemon.log().into_iter().filter(|m| m.starts_with("turns."));
        assert_eq!(turns.count(), 0);
    }
}
