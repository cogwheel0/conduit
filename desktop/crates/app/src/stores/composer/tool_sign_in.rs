//! Switching on a tool that wants a sign-in of the user's own: its page
//! opens, and the tool is on once the user is signed in, in the chat it was
//! switched on in.

use std::collections::{BTreeSet, HashSet};

use conduit_daemon::RpcError;
use conduit_protocol::{ComposerOptions, ErrorCode, ToolSignInStart, WebSignInCallback, methods};
use conduit_protocol::{ToolSignInCancel, ToolSignInStarted, ToolSummary};
use futures::channel::oneshot;
use gpui_kit::{App, AsyncApp, Context, Global, Task, WeakEntity};

use super::{ComposerEvent, ComposerStore};
use crate::l10n::L10n;
use crate::shell::sso::tool_sign_in::{PageEnd, show};

type Page = fn(ToolSignInStarted, String, oneshot::Receiver<()>, &mut App) -> Task<PageEnd>;

/// The tool sign-in of one composer: at most one, whose window closes when
/// this lets go of it.
pub(super) struct ToolSignIn {
    page: Page,
    open: Option<oneshot::Sender<()>>,
}

/// The tools the user signed out of in Settings: every window's composer
/// switches them off.
#[derive(Default)]
pub(crate) struct SignedOutHere(HashSet<String>);

impl Global for SignedOutHere {}

impl SignedOutHere {
    pub(crate) fn add(id: &str, cx: &mut App) {
        cx.default_global::<Self>().0.insert(id.into());
    }

    pub(crate) fn remove(id: &str, cx: &mut App) {
        cx.default_global::<Self>().0.remove(id);
    }

    pub(crate) fn has(id: &str, cx: &App) -> bool {
        cx.try_global::<Self>().is_some_and(|s| s.0.contains(id))
    }
}

impl Default for ToolSignIn {
    fn default() -> Self {
        Self {
            page: show,
            open: None,
        }
    }
}

impl ToolSignIn {
    /// Another account is in charge: the window is not theirs.
    pub(super) fn account_changed(&mut self, cx: &mut App) {
        self.open = None;
        cx.default_global::<SignedOutHere>().0.clear();
    }
}

/// What came of a tool's sign-in that did not fail.
enum Answer {
    SignedIn(ToolSummary),
    Closed,
    Replaced,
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
    /// whether it did.
    pub(super) fn sign_in_to_tool(&mut self, id: &str, cx: &mut Context<Self>) -> bool {
        let Some(tool) = self
            .options
            .tools
            .iter()
            .find(|t| t.id == id && t.needs_sign_in)
            .cloned()
        else {
            return false;
        };
        // The last window closes: one at a time.
        let (open, stop) = oneshot::channel();
        self.tool_sign_in.open = Some(open);
        let page = self.tool_sign_in.page;
        let rpc = self.rpc.clone();
        let (scope, chat) = (self.scope, self.options_key().0);
        let begin = rpc.call::<methods::ComposerBeginToolSignIn>(&ToolSignInStart {
            tool_id: tool.id.clone(),
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let mut stop = stop;
            let answer = async {
                let started = begin.await.map_err(Some)?;
                if stop.try_recv().is_err() {
                    return Ok(Answer::Replaced);
                }
                let attempt_id = started.attempt_id.clone();
                let window = cx.update(|cx| page(started, tool.name.clone(), stop, cx));
                let end = window.await;
                let failed = match end {
                    PageEnd::Caught(callback_url) => {
                        return rpc
                            .call::<methods::ComposerCompleteToolSignIn>(&WebSignInCallback {
                                callback_url,
                            })
                            .await
                            .map(Answer::SignedIn)
                            .map_err(Some);
                    }
                    PageEnd::Replaced => return Ok(Answer::Replaced),
                    PageEnd::Closed => false,
                    PageEnd::Failed(why) => {
                        log::warn!("tool sign-in: no window ({why})");
                        true
                    }
                };
                let cancel = ToolSignInCancel { attempt_id };
                let _ = rpc.call::<methods::ComposerCancelToolSignIn>(&cancel).await;
                if failed {
                    Err(None)
                } else {
                    Ok(Answer::Closed)
                }
            }
            .await;
            let _ = this.update(cx, |s, cx| {
                // Another account's by now: nothing of it is said or kept.
                if s.scope != scope {
                    return;
                }
                // Left without a sign-in it is off for good, not only shown so.
                if matches!(answer, Ok(Answer::Closed) | Err(_)) && s.options_key().0 == chat {
                    s.tool_ids.remove(&tool.id);
                    cx.notify();
                }
                match answer {
                    Ok(Answer::SignedIn(tool)) => {
                        SignedOutHere::remove(&tool.id, cx);
                        if s.options_key().0 == chat {
                            s.tool_ids.insert(tool.id.clone());
                        }
                        if let Some(known) = s.options.tools.iter_mut().find(|t| t.id == tool.id) {
                            *known = tool;
                        }
                        s.refresh_options(cx);
                        cx.notify();
                    }
                    Ok(Answer::Closed | Answer::Replaced) => {}
                    Err(Some(e)) if e.code == ErrorCode::SessionExpired => {}
                    Err(e) => cx.emit(ComposerEvent::ToolSignInFailed(e)),
                }
            });
        })
        .detach();
        true
    }

    /// Switches off the tools `options` says were signed out of in Settings.
    /// One whose sign-in ended by itself stays picked ([`Self::tools_on`]).
    pub(super) fn drop_signed_out(&mut self, options: &ComposerOptions, cx: &App) {
        for tool in options.tools.iter().filter(|t| t.needs_sign_in) {
            if SignedOutHere::has(&tool.id, cx) {
                self.tool_ids.remove(&tool.id);
            }
        }
    }

    /// The tools that read as on: picked, and not waiting for a sign-in. A
    /// turn names every tool picked: the server answers without one it can't
    /// reach, and says so in the answer.
    pub fn tools_on(&self) -> BTreeSet<String> {
        let waits = |id: &String| {
            let tools = &self.options.tools;
            tools.iter().any(|t| t.needs_sign_in && t.id == *id)
        };
        let picked = self.tool_ids.iter();
        picked.filter(|id| !waits(id)).cloned().collect()
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;

    use gpui_kit::{Entity, TestAppContext};

    use super::super::tests::store;
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    thread_local! {
        /// What the next page ends with, and the pages shown.
        static END: RefCell<Option<PageEnd>> = const { RefCell::new(None) };
        static SHOWN: RefCell<Vec<(String, String)>> = const { RefCell::new(vec![]) };
    }

    fn page(
        started: ToolSignInStarted,
        title: String,
        stop: oneshot::Receiver<()>,
        cx: &mut App,
    ) -> Task<PageEnd> {
        SHOWN.with(|s| s.borrow_mut().push((title, started.approval_url)));
        match END.with(|e| e.borrow_mut().take()) {
            Some(end) => Task::ready(end),
            // Open until it is replaced.
            None => cx.spawn(async move |_| {
                let _ = stop.await;
                PageEnd::Replaced
            }),
        }
    }

    fn ferry(needs_sign_in: bool) -> ToolSummary {
        ToolSummary {
            id: "server:mcp:ferry".into(),
            name: "Ferry desk".into(),
            description: None,
            device: false,
            needs_sign_in,
            signed_in: !needs_sign_in,
        }
    }

    fn setup(cx: &mut TestAppContext) -> (FakeDaemon, Entity<ComposerStore>) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ComposerBeginToolSignIn>(ToolSignInStarted {
            attempt_id: "attempt-1".into(),
            approval_url: "https://login.example/authorize".into(),
            callback_prefix: "https://chat.example/callback".into(),
        });
        daemon.returns::<methods::ComposerCompleteToolSignIn>(ferry(false));
        daemon.returns::<methods::ComposerCancelToolSignIn>(conduit_protocol::CancelledResult {
            cancelled: true,
        });
        let store = store(&daemon, Default::default(), cx);
        store.update(cx, |s, _| {
            s.tool_sign_in.page = page;
            s.options.tools = vec![ferry(true)];
        });
        SHOWN.with(|s| s.borrow_mut().clear());
        END.with(|e| *e.borrow_mut() = None);
        (daemon, store)
    }

    fn events(
        store: &Entity<ComposerStore>,
        cx: &mut TestAppContext,
    ) -> std::rc::Rc<RefCell<Vec<ComposerEvent>>> {
        let seen = std::rc::Rc::new(RefCell::new(vec![]));
        let into = seen.clone();
        cx.update(|cx| {
            cx.subscribe(store, move |_, event: &ComposerEvent, _| {
                into.borrow_mut().push(event.clone())
            })
            .detach()
        });
        seen
    }

    fn is_on(store: &Entity<ComposerStore>, cx: &mut TestAppContext) -> bool {
        store.read_with(cx, |s, _| s.tool_ids.contains("server:mcp:ferry"))
    }

    #[gpui_kit::test]
    fn a_tool_that_wants_a_sign_in_is_on_once_it_is_done(cx: &mut TestAppContext) {
        let (daemon, store) = setup(cx);
        END.with(|e| {
            *e.borrow_mut() = Some(PageEnd::Caught(
                "https://chat.example/callback?code=c".into(),
            ))
        });
        store.update(cx, |s, cx| s.toggle_tool("server:mcp:ferry", cx));
        assert!(!is_on(&store, cx));
        cx.run_until_parked();
        assert!(is_on(&store, cx));
        SHOWN.with(|s| {
            assert_eq!(
                *s.borrow(),
                [(
                    "Ferry desk".to_string(),
                    "https://login.example/authorize".to_string()
                )]
            )
        });
        assert_eq!(
            daemon.calls::<methods::ComposerCompleteToolSignIn>().len(),
            1
        );
        // On, it is switched off as any other tool.
        store.update(cx, |s, cx| s.toggle_tool("server:mcp:ferry", cx));
        assert!(!is_on(&store, cx));
    }

    #[gpui_kit::test]
    fn a_closed_page_ends_the_sign_in_and_says_nothing(cx: &mut TestAppContext) {
        let (daemon, store) = setup(cx);
        let seen = events(&store, cx);
        END.with(|e| *e.borrow_mut() = Some(PageEnd::Closed));
        store.update(cx, |s, cx| s.toggle_tool("server:mcp:ferry", cx));
        cx.run_until_parked();
        assert!(!is_on(&store, cx) && seen.borrow().is_empty());
        assert_eq!(daemon.calls::<methods::ComposerCancelToolSignIn>().len(), 1);
        assert!(
            daemon
                .calls::<methods::ComposerCompleteToolSignIn>()
                .is_empty()
        );
    }

    #[gpui_kit::test]
    fn a_second_sign_in_takes_the_firsts_place_without_ending_its_own(cx: &mut TestAppContext) {
        let (daemon, store) = setup(cx);
        store.update(cx, |s, cx| s.toggle_tool("server:mcp:ferry", cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.toggle_tool("server:mcp:ferry", cx));
        cx.run_until_parked();
        SHOWN.with(|s| assert_eq!(s.borrow().len(), 2));
        // Both wait for one callback address: ending the first would end
        // the second.
        assert!(
            daemon
                .calls::<methods::ComposerCancelToolSignIn>()
                .is_empty()
        );
    }

    #[gpui_kit::test]
    fn a_tool_signed_out_of_in_settings_is_off_until_it_is_signed_in_to(cx: &mut TestAppContext) {
        let (_daemon, store) = setup(cx);
        let listed = |cx: &mut TestAppContext| {
            store.update(cx, |s, cx| {
                s.tool_ids.insert("server:mcp:ferry".into());
                let options = ComposerOptions {
                    tools: vec![ferry(true)],
                    ..Default::default()
                };
                s.set_options(options, cx);
            });
            cx.run_until_parked();
        };
        // Its sign-in ran out: the server says so in the answer.
        listed(cx);
        assert!(is_on(&store, cx));

        cx.update(|cx| SignedOutHere::add("server:mcp:ferry", cx));
        listed(cx);
        assert!(!is_on(&store, cx));

        END.with(|e| {
            *e.borrow_mut() = Some(PageEnd::Caught(
                "https://chat.example/callback?code=c".into(),
            ))
        });
        store.update(cx, |s, cx| s.toggle_tool("server:mcp:ferry", cx));
        cx.run_until_parked();
        listed(cx);
        assert!(is_on(&store, cx));
    }

    #[gpui_kit::test]
    fn a_tool_whose_sign_in_ended_reads_as_off_and_is_still_asked_for(cx: &mut TestAppContext) {
        let (_daemon, store) = setup(cx);
        store.update(cx, |s, cx| {
            s.tool_ids.insert("server:mcp:ferry".into());
            assert!(s.tools_on().is_empty());
            // Left without a sign-in, it is off.
            END.with(|e| *e.borrow_mut() = Some(PageEnd::Closed));
            s.toggle_tool("server:mcp:ferry", cx);
            assert!(s.tool_ids.contains("server:mcp:ferry"));
        });
        cx.run_until_parked();
        assert!(!is_on(&store, cx));
    }
}
