//! One open Hermes chat's agent at work: its subagents, background
//! processes and plan, as `hermes.work.watch` answers and
//! `hermes.work.changed` (scoped to the chat) keeps them.
//!
//! The chat store owns one per open chat and starts the watch once
//! `chats.get` says the chat has a Hermes agent (`abilities.hermesWork`);
//! dropping it (another chat opened, the window closed) unwatches, so the
//! daemon stops polling the gateway for a chat nobody sees. Watching again
//! with a subagent named makes that subagent's output come with the work,
//! for the background work sheet.
//!
//! Side questions (`/btw`) and background runs (`/bg`) asked from the chat
//! come with its work too (`HermesWork::side_tasks`), from `hermes.work.ask`
//! until `hermes.work.dismiss` puts their card away.
//!
//! So does the chat's queue (`HermesWork::queue`): the turns waiting behind
//! the running one, as the gateway lists them. Nothing here keeps a copy:
//! an edit or a removal goes to the gateway, and the queue it leaves comes
//! back with the work, to every window showing the chat.

use std::collections::HashMap;

use conduit_daemon::RpcError;
use conduit_protocol::{
    Event, HermesProcessKill, HermesProcessRef, HermesQueueResult, HermesQueuedTurnDto,
    HermesQueuedTurnEdit, HermesQueuedTurnRef, HermesSideTaskDto, HermesSideTaskRef,
    HermesSideTaskStart, HermesSteerSubagent, HermesSubagentRef, HermesWork, HermesWorkChat,
    HermesWorkWatch, OkResult, methods,
};
use gpui_kit::{App, AsyncApp, Context, Global, Task, WeakEntity};

use super::rpc::Rpc;

pub struct HermesWorkStore {
    rpc: Rpc,
    chat_id: String,
    /// The chat's work, once the daemon has answered.
    pub work: Option<HermesWork>,
    watching: bool,
    /// The subagent whose output the sheet shows.
    pub output_for: Option<String>,
    _watch: Option<Task<()>>,
}

impl HermesWorkStore {
    pub fn new(rpc: Rpc, chat_id: String) -> Self {
        Self {
            rpc,
            chat_id,
            work: None,
            watching: false,
            output_for: None,
            _watch: None,
        }
    }

    pub fn chat_id(&self) -> &str {
        &self.chat_id
    }

    pub fn watching(&self) -> bool {
        self.watching
    }

    /// `hermes.work.watch`, with the subagent whose output is shown.
    pub fn watch(&mut self, cx: &mut Context<Self>) {
        self.watching = true;
        let chat_id = self.chat_id.clone();
        let call = self.rpc.call::<methods::HermesWorkWatch>(&HermesWorkWatch {
            chat_id: chat_id.clone(),
            subagent_id: self.output_for.clone(),
        });
        self._watch = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| match result {
                    Ok(work) if work.chat_id == s.chat_id => {
                        s.work = Some(work);
                        cx.notify();
                    }
                    Ok(_) => {}
                    Err(e) => log::warn!("hermes.work.watch: {e}"),
                });
            }),
        );
    }

    /// Shows `subagent`'s output with the work (none: no output).
    pub fn read_output(&mut self, subagent: Option<String>, cx: &mut Context<Self>) {
        if self.output_for == subagent {
            return;
        }
        self.output_for = subagent;
        if self.watching {
            self.watch(cx);
        }
    }

    /// The output shown couldn't be read: the watch asked again reads it anew.
    pub fn read_output_again(&mut self, cx: &mut Context<Self>) {
        if self.watching {
            self.watch(cx);
        }
    }

    /// A daemon event: this chat's work changed.
    pub fn on_event(&mut self, event: &Event, cx: &mut Context<Self>) {
        if let Event::HermesWorkChanged(work) = event
            && work.chat_id == self.chat_id
        {
            self.work = Some(work.clone());
            cx.notify();
        }
    }

    /// A reconnect: the daemon's watches went with its session.
    pub fn on_reconnected(&mut self, cx: &mut Context<Self>) {
        if self.watching {
            self.watch(cx);
        }
    }

    /// The chat has a new id.
    pub fn remap(&mut self, to: &str, cx: &mut Context<Self>) {
        if self.chat_id == to {
            return;
        }
        if self.watching {
            self.unwatch();
        }
        self.chat_id = to.to_string();
        self.work = None;
        if self.watching {
            self.watch(cx);
        }
    }

    fn unwatch(&self) {
        // Sent at once; nothing waits for it.
        drop(
            self.rpc
                .call::<methods::HermesWorkUnwatch>(&HermesWorkChat {
                    chat_id: self.chat_id.clone(),
                }),
        );
    }

    /// Running subagents and processes, for the chip.
    pub fn running(&self) -> (usize, usize) {
        self.work.as_ref().map_or((0, 0), |w| {
            (
                w.subagents.iter().filter(|s| s.running).count(),
                w.processes.iter().filter(|p| p.running).count(),
            )
        })
    }

    /// New instructions for a running subagent: queued or refused.
    pub fn steer(
        &self,
        subagent: &str,
        text: &str,
    ) -> impl Future<Output = Result<OkResult, RpcError>> + 'static + use<> {
        self.rpc
            .call::<methods::HermesWorkSteer>(&HermesSteerSubagent {
                chat_id: self.chat_id.clone(),
                subagent_id: subagent.to_string(),
                text: text.to_string(),
            })
    }

    /// Stops a subagent: whether it was still running.
    pub fn stop(
        &self,
        subagent: &str,
    ) -> impl Future<Output = Result<OkResult, RpcError>> + 'static + use<> {
        self.rpc
            .call::<methods::HermesWorkStop>(&HermesSubagentRef {
                chat_id: self.chat_id.clone(),
                subagent_id: subagent.to_string(),
            })
    }

    /// The side questions and background runs asked from the chat, oldest
    /// first.
    pub fn side_tasks(&self) -> &[HermesSideTaskDto] {
        self.work.as_ref().map_or(&[], |w| w.side_tasks.as_slice())
    }

    /// Asks `text` apart from the chat's turns (`kind`: `btw` or
    /// `background`). Its card shows at once; the answer comes with the
    /// work.
    pub fn ask(
        &mut self,
        kind: &str,
        text: &str,
        typed: Option<&str>,
        cx: &mut Context<Self>,
    ) -> Task<Result<HermesSideTaskDto, RpcError>> {
        let call = self
            .rpc
            .call::<methods::HermesWorkAsk>(&HermesSideTaskStart {
                chat_id: self.chat_id.clone(),
                kind: kind.to_string(),
                text: text.to_string(),
                typed: typed.map(str::to_string),
            });
        let chat_id = self.chat_id.clone();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let task = call.await?;
            let _ = this.update(cx, |s, cx| {
                if s.chat_id != chat_id {
                    return;
                }
                let work = s.work.get_or_insert_with(|| HermesWork {
                    chat_id: chat_id.clone(),
                    loaded: false,
                    subagents: vec![],
                    processes: vec![],
                    plan: None,
                    output: None,
                    working_directory: None,
                    side_tasks: vec![],
                    queue_listed: false,
                    queue: vec![],
                    connection: None,
                });
                // The work may have come with it already.
                if !work.side_tasks.iter().any(|t| t.id == task.id) {
                    work.side_tasks.push(task.clone());
                    cx.notify();
                }
            });
            Ok(task)
        })
    }

    /// Puts a side task's card away, once the daemon has: a refused one
    /// stays (the next work would bring it back).
    pub fn dismiss(&mut self, task_id: &str, cx: &mut Context<Self>) -> Task<Result<(), RpcError>> {
        let call = self
            .rpc
            .call::<methods::HermesWorkDismiss>(&HermesSideTaskRef {
                chat_id: self.chat_id.clone(),
                task_id: task_id.to_string(),
            });
        let chat_id = self.chat_id.clone();
        let task_id = task_id.to_string();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            call.await?;
            let _ = this.update(cx, |s, cx| {
                if s.chat_id != chat_id {
                    return;
                }
                if let Some(work) = &mut s.work {
                    work.side_tasks.retain(|t| t.id != task_id);
                    cx.notify();
                }
            });
            Ok(())
        })
    }

    /// The turns queued behind the running one, when the gateway lists the
    /// chat's queue (none for an older gateway, or before it is read).
    pub fn queue(&self) -> Option<&[HermesQueuedTurnDto]> {
        self.work
            .as_ref()
            .filter(|w| w.queue_listed)
            .map(|w| w.queue.as_slice())
    }

    /// The Hermes connection the queue was read on.
    pub fn queue_connection(&self) -> Option<String> {
        self.work.as_ref().and_then(|w| w.connection.clone())
    }

    /// New words for queued turn `turn_id` of `chat_id`, on `connection`
    /// (as the queue was read when the edit began). `edit_id` is the id an
    /// earlier try whose outcome was not known answered with.
    pub fn edit_queued(
        &self,
        chat_id: &str,
        turn_id: &str,
        text: &str,
        edit_id: Option<String>,
        connection: Option<String>,
    ) -> impl Future<Output = Result<HermesQueueResult, RpcError>> + 'static + use<> {
        self.rpc
            .call::<methods::HermesWorkEditQueued>(&HermesQueuedTurnEdit {
                chat_id: chat_id.to_string(),
                turn_id: turn_id.to_string(),
                text: text.to_string(),
                edit_id,
                connection,
            })
    }

    /// Takes queued turn `turn_id` of `chat_id` out, on `connection`.
    pub fn remove_queued(
        &self,
        chat_id: &str,
        turn_id: &str,
        connection: Option<String>,
    ) -> impl Future<Output = Result<HermesQueueResult, RpcError>> + 'static + use<> {
        self.rpc
            .call::<methods::HermesWorkRemoveQueued>(&HermesQueuedTurnRef {
                chat_id: chat_id.to_string(),
                turn_id: turn_id.to_string(),
                connection,
            })
    }

    /// Kills a background process.
    pub fn kill(
        &self,
        process: &str,
    ) -> impl Future<Output = Result<HermesProcessKill, RpcError>> + 'static + use<> {
        self.rpc.call::<methods::HermesWorkKill>(&HermesProcessRef {
            chat_id: self.chat_id.clone(),
            process_id: process.to_string(),
        })
    }
}

impl Drop for HermesWorkStore {
    fn drop(&mut self) {
        if self.watching {
            self.unwatch();
        }
    }
}

/// Whether each chat's plan is folded, as the user left it, for this run of
/// the app (mobile keeps it the same way). Absent: folded once nothing is
/// left to do.
#[derive(Default)]
pub struct PlanFolds(pub HashMap<String, bool>);

impl Global for PlanFolds {}

/// Whether `chat_id`'s plan shows folded: as the user left it, else once
/// nothing is left to do.
pub fn plan_folded(chat_id: &str, active: bool, cx: &App) -> bool {
    cx.try_global::<PlanFolds>()
        .and_then(|f| f.0.get(chat_id).copied())
        .unwrap_or(!active)
}

/// Folds or unfolds `chat_id`'s plan.
pub fn set_plan_folded(chat_id: &str, folded: bool, cx: &mut App) {
    cx.default_global::<PlanFolds>()
        .0
        .insert(chat_id.to_string(), folded);
}

#[cfg(test)]
mod tests {
    use gpui_kit::{AppContext as _, TestAppContext};
    use serde_json::json;

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    fn work(chat: &str, running: bool) -> HermesWork {
        serde_json::from_value(json!({
            "chatId": chat,
            "loaded": true,
            "subagents": [{"id": "sa-1", "goal": "Tidy notes", "running": running}],
            "processes": [{"id": "proc-1", "command": "sleep 300", "running": true}],
        }))
        .unwrap()
    }

    #[gpui_kit::test]
    fn watches_follows_and_unwatches(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::HermesWorkWatch>(work("local:hermes_a", true));
        daemon.returns::<methods::HermesWorkUnwatch>(OkResult { ok: true });
        let store = cx.new(|_| HermesWorkStore::new(daemon.rpc(), "local:hermes_a".into()));
        store.update(cx, |s, cx| s.watch(cx));
        cx.run_until_parked();
        assert_eq!(store.read_with(cx, |s, _| s.running()), (1, 1));

        // An event for this chat replaces the work; another chat's is not ours.
        store.update(cx, |s, cx| {
            s.on_event(&Event::HermesWorkChanged(work("local:hermes_a", false)), cx);
            s.on_event(&Event::HermesWorkChanged(work("local:hermes_b", true)), cx);
        });
        assert_eq!(store.read_with(cx, |s, _| s.running()), (0, 1));

        // Reading a subagent's output watches again, naming it.
        store.update(cx, |s, cx| s.read_output(Some("sa-1".into()), cx));
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::HermesWorkWatch>().last().unwrap()["subagentId"],
            "sa-1"
        );

        // Gone: the daemon stops following the chat.
        drop(store);
        cx.update(|_| {});
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::HermesWorkUnwatch>(),
            vec![json!({"chatId": "local:hermes_a"})]
        );
    }

    #[gpui_kit::test]
    fn a_plan_folds_once_done_unless_the_user_chose(cx: &mut TestAppContext) {
        cx.update(|cx| {
            assert!(!plan_folded("c", true, cx));
            assert!(plan_folded("c", false, cx));
            set_plan_folded("c", false, cx);
            assert!(!plan_folded("c", false, cx));
        });
    }

    /// A side question's card shows once asked, takes its answer from the
    /// work, and goes when dismissed.
    #[gpui_kit::test]
    fn a_side_question_is_asked_answered_and_dismissed(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::HermesWorkAsk>(|params| {
            Ok(json!({"id": "btw_1a2b3c", "kind": params["kind"], "prompt": params["text"]}))
        });
        daemon.returns::<methods::HermesWorkDismiss>(OkResult { ok: true });
        let store = cx.new(|_| HermesWorkStore::new(daemon.rpc(), "local:hermes_a".into()));
        let task = store.update(cx, |s, cx| {
            s.ask("btw", "Which day had the museum?", None, cx)
        });
        cx.run_until_parked();
        assert!(cx.foreground_executor().block_test(task).is_ok());
        store.read_with(cx, |s, _| {
            let tasks = s.side_tasks();
            assert_eq!(tasks.len(), 1);
            assert!(tasks[0].running);
            assert_eq!(tasks[0].prompt, "Which day had the museum?");
        });
        assert_eq!(
            daemon.calls::<methods::HermesWorkAsk>(),
            vec![json!({
                "chatId": "local:hermes_a",
                "kind": "btw",
                "text": "Which day had the museum?",
            })]
        );
        let mut answered = work("local:hermes_a", false);
        answered.side_tasks = vec![
            serde_json::from_value(json!({
                "id": "btw_1a2b3c",
                "kind": "btw",
                "prompt": "Which day had the museum?",
                "running": false,
                "text": "Day one.",
            }))
            .unwrap(),
        ];
        store.update(cx, |s, cx| {
            s.on_event(&Event::HermesWorkChanged(answered), cx)
        });
        store.read_with(cx, |s, _| {
            assert_eq!(s.side_tasks()[0].text.as_deref(), Some("Day one."));
        });
        // A refused dismissal keeps the card.
        daemon.once::<methods::HermesWorkDismiss>(Err(RpcError::new(
            conduit_protocol::ErrorCode::InvalidParams,
        )));
        let refused = store.update(cx, |s, cx| s.dismiss("btw_1a2b3c", cx));
        cx.run_until_parked();
        assert!(cx.foreground_executor().block_test(refused).is_err());
        store.read_with(cx, |s, _| assert_eq!(s.side_tasks().len(), 1));
        let done = store.update(cx, |s, cx| s.dismiss("btw_1a2b3c", cx));
        cx.run_until_parked();
        assert!(cx.foreground_executor().block_test(done).is_ok());
        store.read_with(cx, |s, _| assert!(s.side_tasks().is_empty()));
        assert_eq!(
            daemon.calls::<methods::HermesWorkDismiss>()[1],
            json!({"chatId": "local:hermes_a", "taskId": "btw_1a2b3c"})
        );
    }
}
