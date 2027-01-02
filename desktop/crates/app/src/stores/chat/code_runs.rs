//! Run on a code block of an answer (`chats.runCode`): the code, as shown,
//! runs once on the Open WebUI server, and its output shows under the
//! block, as the web client's Run does with the server's engine.
//!
//! * **Which block:** a run belongs to one block of one answer as it is
//!   shown: the answer's version (by its id), the stretch of its text the
//!   block is drawn in, where the block starts there, and its code
//!   ([`CodeBlockAt`]). It is captured when Run is
//!   pressed and is what the output is kept and found under, so an answer
//!   edited, regenerated, switched to another version or deleted while it
//!   runs never shows that output on another block.
//!   A long answer's text is drawn in stretches (`stable_chunks`) that
//!   move while it streams; Run is offered only on a finished answer,
//!   whose text, and so its stretches, no longer change.
//! * **Kept on screen only**, as the web client keeps it: never in the
//!   message or the chat, and gone with the store (leaving the chat).
//! * **One at a time per block:** Run on a block still running does
//!   nothing (its button says it is running); other blocks run meanwhile.
//! * **Another account in charge** (this store was made under the last
//!   one): no Run, nothing shown, and an answer that comes back is dropped.

use std::sync::Arc;
use std::time::Duration;

use base64::Engine as _;
use conduit_protocol::{CodeRunResult, RunCode, methods};
use gpui_kit::{App, AsyncApp, Context, Image, ImageFormat, WeakEntity};

use super::{ChatStore, HeldEdits, Row};

/// How long the window waits for a run: the server answers only once the
/// code has finished (its own limit is the time between two outputs), so
/// longer than any other call. No answer by then is an unknown outcome.
pub const RUN_TIMEOUT: Duration = Duration::from_secs(30 * 60);

/// One code block of an answer as shown (see the module notes).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct CodeBlockAt {
    /// The id of the answer's version shown.
    pub answer: String,
    /// The stretch of the answer's text the block is drawn in.
    pub part: String,
    /// Where the block starts in that stretch.
    pub at: usize,
    pub code: String,
}

/// A block's run.
#[derive(Clone, Debug, PartialEq)]
pub enum CodeRun {
    Running,
    Done(RunOutput),
    /// The server refused it or failed.
    Failed,
    /// The connection was lost after the code went out: it may have run.
    Unknown,
}

/// A finished run: the daemon's answer, with its pictures decoded once.
#[derive(Clone)]
pub struct RunOutput {
    pub result: CodeRunResult,
    pub pictures: Vec<Arc<Image>>,
}

impl RunOutput {
    /// `result`, its pictures decoded; one that is not a PNG, or would
    /// decode past the size every picture from a server is kept to
    /// ([`crate::stores::media::too_many_pixels`]), is left out.
    fn new(result: CodeRunResult) -> Self {
        let pictures = result
            .images
            .iter()
            .filter_map(|b64| {
                base64::engine::general_purpose::STANDARD
                    .decode(b64.trim())
                    .ok()
            })
            .filter(|bytes| !crate::stores::media::too_many_pixels(bytes))
            .map(|bytes| Arc::new(Image::from_bytes(ImageFormat::Png, bytes)))
            .collect();
        Self { result, pictures }
    }
}

impl PartialEq for RunOutput {
    fn eq(&self, other: &Self) -> bool {
        self.result == other.result && self.pictures.len() == other.pictures.len()
    }
}

impl std::fmt::Debug for RunOutput {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("RunOutput")
            .field("result", &self.result)
            .field("pictures", &self.pictures.len())
            .finish()
    }
}

/// The account in charge at a moment: another one once it changed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AccountMark(u64);

impl AccountMark {
    pub fn now(cx: &App) -> Self {
        Self(cx.try_global::<HeldEdits>().map_or(0, |h| h.epoch))
    }
}

impl ChatStore {
    /// Whether this chat's code blocks offer Run, as far as the chat goes:
    /// its `runCode` ability, under the account it was opened for. The
    /// server's side is `capabilities.codeExecution`.
    pub fn runs_code(&self, cx: &App) -> bool {
        self.same_account(cx) && self.detail.as_ref().is_some_and(|d| d.abilities.run_code)
    }

    /// Whether the chat is an Open WebUI account's, saved or temporary; `None`
    /// until it was read.
    pub fn is_open_web_ui(&self) -> Option<bool> {
        let offers = &self.detail.as_ref()?.abilities;
        Some(offers.open_web_ui || offers.run_code)
    }

    /// Whether the account it was opened for is still in charge.
    pub fn same_account(&self, cx: &App) -> bool {
        (cx.try_global::<HeldEdits>()).map_or(self.held_epoch == 0, |h| h.takes(self.held_epoch))
    }

    /// The account it was opened for.
    pub fn account(&self) -> AccountMark {
        AccountMark(self.held_epoch)
    }

    /// The id of the version an answer shows now, the answer named by
    /// either key a row goes by (its message's id, which its row item and
    /// code blocks carry, or the row's own key, which a regenerated answer
    /// keeps from the one it replaced): a finished answer of the stored
    /// copy (none while it is written).
    pub fn shown_answer(&self, key: &str) -> Option<String> {
        self.rows().iter().find_map(|row| {
            let Row::Stored(i) = *row else {
                return None;
            };
            let m = self.messages().get(i)?;
            if m.id != key && self.row_key(*row) != key {
                return None;
            }
            if m.role != "assistant" || m.streaming {
                return None;
            }
            let shown = self
                .versions
                .get(&m.id)
                .copied()
                .filter(|ix| *ix < m.versions.len());
            Some(shown.map_or_else(|| m.id.clone(), |ix| m.versions[ix].id.clone()))
        })
    }

    /// The run of the block at `at` with `code` in `row_key`'s answer as
    /// shown now, if it has one.
    pub fn code_run(
        &self,
        row_key: &str,
        part: &str,
        at: usize,
        code: &str,
        cx: &App,
    ) -> Option<&CodeRun> {
        if !self.same_account(cx) {
            return None;
        }
        let block = CodeBlockAt {
            answer: self.shown_answer(row_key)?,
            part: part.to_string(),
            at,
            code: code.to_string(),
        };
        self.code_runs.get(&block).map(|(_, run)| run)
    }

    /// Run on the block at `at` with `code` in `row_key`'s answer: runs it
    /// on the server, its output replacing the last. Nothing while that
    /// block runs, or where the chat offers no Run.
    pub fn run_code(
        &mut self,
        row_key: &str,
        part: &str,
        at: usize,
        code: String,
        cx: &mut Context<Self>,
    ) {
        if !self.runs_code(cx) {
            return;
        }
        let Some(answer) = self.shown_answer(row_key) else {
            return;
        };
        let block = CodeBlockAt {
            answer,
            part: part.to_string(),
            at,
            code,
        };
        if matches!(self.code_runs.get(&block), Some((_, CodeRun::Running))) {
            return;
        }
        self.code_round += 1;
        let round = self.code_round;
        let call = self.rpc.call_with_timeout::<methods::ChatsRunCode>(
            &RunCode {
                chat_id: self.chat_id.clone(),
                code: block.code.clone(),
            },
            RUN_TIMEOUT,
        );
        self.set_code_run(block.clone(), round, CodeRun::Running, cx);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| s.code_ran(block, round, result, cx));
        })
        .detach();
    }

    fn code_ran(
        &mut self,
        block: CodeBlockAt,
        round: u64,
        result: Result<CodeRunResult, conduit_daemon::RpcError>,
        cx: &mut Context<Self>,
    ) {
        if self.code_runs.get(&block).is_none_or(|(r, _)| *r != round) {
            return;
        }
        let another_account = match &result {
            Err(e) => {
                e.code.as_str() == "auth.sessionExpired"
                    && e.args.get("reason").map(String::as_str) == Some("account")
            }
            Ok(_) => false,
        };
        if another_account || !self.same_account(cx) {
            self.code_runs.remove(&block);
            self.bump_code_runs(&block.answer, cx);
            return;
        }
        let run = match result {
            Ok(output) => CodeRun::Done(RunOutput::new(output)),
            Err(e) if outcome_unknown(&e) => CodeRun::Unknown,
            Err(e) => {
                log::info!("chats.runCode: {e}");
                CodeRun::Failed
            }
        };
        self.set_code_run(block, round, run, cx);
    }

    fn set_code_run(
        &mut self,
        block: CodeBlockAt,
        round: u64,
        run: CodeRun,
        cx: &mut Context<Self>,
    ) {
        let answer = block.answer.clone();
        self.code_runs.insert(block, (round, run));
        self.bump_code_runs(&answer, cx);
    }

    fn bump_code_runs(&mut self, answer: &str, cx: &mut Context<Self>) {
        *self.code_run_revs.entry(answer.to_string()).or_default() += 1;
        self.stored_rev += 1;
        cx.notify();
    }
}

/// The run's code went out and no answer came back: the daemon lost the
/// server, or the window lost the daemon, or nothing came in time.
fn outcome_unknown(e: &conduit_daemon::RpcError) -> bool {
    match e.code.as_str() {
        "net.connectionFailed" => e.args.get("outcome").map(String::as_str) == Some("unknown"),
        "rpc.timeout" | "rpc.shuttingDown" | "transport.disconnected" | "transport.closed" => true,
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{ChatAbilities, ChatResult};
    use gpui_kit::{Entity, TestAppContext};
    use serde_json::json;

    use super::super::tests::{chat, message, open};
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    /// A chat whose answer `a1` holds two Python blocks.
    fn runnable(run_code: bool) -> ChatResult {
        let mut result = chat(
            "c1",
            vec![
                message("q1", "user", "Two blocks, please"),
                message(
                    "a1",
                    "assistant",
                    "```python\nprint(1)\n```\n\n```python\nprint(2)\n```",
                ),
            ],
        );
        if let Some(detail) = result.chat.as_mut() {
            detail.abilities = ChatAbilities {
                run_code,
                ..Default::default()
            };
        }
        result
    }

    /// Each run answers what it was asked to run, when its hold lets go.
    fn echo(daemon: &FakeDaemon) {
        daemon.on::<methods::ChatsRunCode>(|p| Ok(json!({ "stdout": p["code"] })));
    }

    fn shown(
        store: &Entity<ChatStore>,
        at: usize,
        code: &str,
        cx: &mut TestAppContext,
    ) -> Option<CodeRun> {
        store.read_with(cx, |s, cx| s.code_run("a1", "text1", at, code, cx).cloned())
    }

    fn printed(run: Option<CodeRun>) -> Option<String> {
        match run {
            Some(CodeRun::Done(r)) => Some(r.result.stdout),
            _ => None,
        }
    }

    #[gpui_kit::test]
    fn two_blocks_run_at_once_and_each_output_lands_on_its_own(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(runnable(true));
        echo(&daemon);
        let hold = daemon.hold::<methods::ChatsRunCode>();
        let (store, _) = open(&daemon, "c1", cx);

        store.update(cx, |s, cx| {
            s.run_code("a1", "text1", 0, "print(1)\n".into(), cx);
            s.run_code("a1", "text1", 30, "print(2)\n".into(), cx);
        });
        cx.run_until_parked();
        assert_eq!(shown(&store, 0, "print(1)\n", cx), Some(CodeRun::Running));
        assert_eq!(shown(&store, 30, "print(2)\n", cx), Some(CodeRun::Running));

        hold.release();
        cx.run_until_parked();
        assert_eq!(
            printed(shown(&store, 0, "print(1)\n", cx)).as_deref(),
            Some("print(1)\n")
        );
        assert_eq!(
            printed(shown(&store, 30, "print(2)\n", cx)).as_deref(),
            Some("print(2)\n")
        );
    }

    fn run_of(
        store: &Entity<ChatStore>,
        key: &str,
        part: &str,
        cx: &mut TestAppContext,
    ) -> Option<CodeRun> {
        store.read_with(cx, |s, cx| {
            s.code_run(key, part, 0, "print(1)\n", cx).cloned()
        })
    }

    /// A long answer is drawn in stretches, each its own markdown whose
    /// offsets start at zero: the same block in two of them is two blocks.
    #[gpui_kit::test]
    fn the_same_block_in_two_stretches_of_an_answer_runs_on_its_own(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(runnable(true));
        echo(&daemon);
        let hold = daemon.hold::<methods::ChatsRunCode>();
        let (store, _) = open(&daemon, "c1", cx);

        store.update(cx, |s, cx| {
            s.run_code("a1", "text1.0", 0, "print(1)\n".into(), cx)
        });
        cx.run_until_parked();
        assert_eq!(run_of(&store, "a1", "text1.0", cx), Some(CodeRun::Running));
        assert_eq!(run_of(&store, "a1", "text1.1", cx), None);

        store.update(cx, |s, cx| {
            s.run_code("a1", "text1.1", 0, "print(1)\n".into(), cx)
        });
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsRunCode>().len(), 2);
        hold.release();
        cx.run_until_parked();
        for part in ["text1.0", "text1.1"] {
            assert!(matches!(
                run_of(&store, "a1", part, cx),
                Some(CodeRun::Done(_))
            ));
        }
    }

    /// A regenerated answer keeps the row of the one it replaced (its key),
    /// and is drawn under its own id.
    #[gpui_kit::test]
    fn a_regenerated_answer_offers_run_under_the_id_it_is_drawn_with(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let mut result = runnable(true);
        if let Some(detail) = result.chat.as_mut() {
            detail.messages[1].id = "a2".into();
        }
        daemon.returns::<methods::ChatsGet>(result);
        echo(&daemon);
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, _| s.keep_row_key("a2", "a1"));
        let drawn = store.read_with(cx, |s, _| {
            let row = s.rows()[1];
            (s.row_key(row), s.item(row).map(|i| i.key))
        });
        assert_eq!(drawn, ("a1".to_string(), Some("a2".to_string())));

        assert_eq!(
            store.read_with(cx, |s, _| s.shown_answer("a2")),
            Some("a2".to_string())
        );
        store.update(cx, |s, cx| {
            s.run_code("a2", "text1", 0, "print(1)\n".into(), cx)
        });
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsRunCode>().len(), 1);
        assert!(matches!(
            run_of(&store, "a2", "text1", cx),
            Some(CodeRun::Done(_))
        ));
    }

    /// A picture is decoded once, when the run's answer lands, and one
    /// that would unpack past the size kept for any picture from a server
    /// is left out, as the app's other pictures are.
    #[gpui_kit::test]
    fn a_picture_too_large_to_decode_is_left_out(cx: &mut TestAppContext) {
        use base64::Engine as _;
        let b64 = |bytes: Vec<u8>| base64::engine::general_purpose::STANDARD.encode(bytes);
        let small = b64(crate::stores::media::tests::png_header(24, 24));
        let huge = b64(crate::stores::media::tests::png_header(20_000, 20_000));
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(runnable(true));
        daemon.on::<methods::ChatsRunCode>(move |_| Ok(json!({ "images": [small, huge] })));
        let (store, _) = open(&daemon, "c1", cx);

        store.update(cx, |s, cx| {
            s.run_code("a1", "text1", 0, "print(1)\n".into(), cx)
        });
        cx.run_until_parked();

        match run_of(&store, "a1", "text1", cx) {
            Some(CodeRun::Done(output)) => assert_eq!(output.pictures.len(), 1),
            other => panic!("not done: {other:?}"),
        }
    }

    #[gpui_kit::test]
    fn run_again_while_running_is_not_sent_twice(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(runnable(true));
        echo(&daemon);
        let hold = daemon.hold::<methods::ChatsRunCode>();
        let (store, _) = open(&daemon, "c1", cx);

        for _ in 0..2 {
            store.update(cx, |s, cx| {
                s.run_code("a1", "text1", 0, "print(1)\n".into(), cx)
            });
            cx.run_until_parked();
        }
        assert_eq!(daemon.calls::<methods::ChatsRunCode>().len(), 1);
        hold.release();
        cx.run_until_parked();

        store.update(cx, |s, cx| {
            s.run_code("a1", "text1", 0, "print(1)\n".into(), cx)
        });
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsRunCode>().len(), 2);
    }

    #[gpui_kit::test]
    fn output_of_a_version_switched_away_from_is_not_shown_on_the_new_one(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let mut result = runnable(true);
        if let Some(detail) = result.chat.as_mut() {
            let shown = &detail.messages[1];
            detail.messages[1].versions = vec![conduit_protocol::ChatMessageVersionDto {
                display_name: None,
                open_web_ui_links: false,
                artifacts: vec![],
                id: "a1v".into(),
                content: shown.content.clone(),
                shown_text: None,
                timestamp_ms: 1,
                model: None,
                model_name: None,
                sources: vec![],
                usage: None,
                blocks: shown.blocks.clone(),
                slot: None,
                merged: None,
                streaming: false,
                error_code: None,
            }];
        }
        daemon.returns::<methods::ChatsGet>(result);
        echo(&daemon);
        let hold = daemon.hold::<methods::ChatsRunCode>();
        let (store, _) = open(&daemon, "c1", cx);

        store.update(cx, |s, cx| {
            s.run_code("a1", "text1", 0, "print(1)\n".into(), cx)
        });
        // The other version, with the same block, is shown while it runs.
        store.update(cx, |s, _| {
            s.versions.insert("a1".into(), 0);
        });
        hold.release();
        cx.run_until_parked();

        assert_eq!(shown(&store, 0, "print(1)\n", cx), None);
        store.update(cx, |s, _| {
            s.versions.remove("a1");
        });
        assert_eq!(
            printed(shown(&store, 0, "print(1)\n", cx)).as_deref(),
            Some("print(1)\n")
        );
    }

    #[gpui_kit::test]
    fn an_answer_for_a_store_another_account_took_over_shows_nothing(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(runnable(true));
        echo(&daemon);
        let hold = daemon.hold::<methods::ChatsRunCode>();
        let (store, _) = open(&daemon, "c1", cx);

        store.update(cx, |s, cx| {
            s.run_code("a1", "text1", 0, "print(1)\n".into(), cx)
        });
        cx.update(super::super::forget_held_edits);
        hold.release();
        cx.run_until_parked();

        assert!(store.read_with(cx, |s, cx| !s.runs_code(cx)));
        assert_eq!(store.read_with(cx, |s, _| s.code_runs.len()), 0);
        // And no Run goes out from it.
        store.update(cx, |s, cx| {
            s.run_code("a1", "text1", 0, "print(1)\n".into(), cx)
        });
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsRunCode>().len(), 1);
    }

    #[gpui_kit::test]
    fn a_chat_without_the_ability_sends_nothing(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(runnable(false));
        echo(&daemon);
        let (store, _) = open(&daemon, "c1", cx);

        store.update(cx, |s, cx| {
            s.run_code("a1", "text1", 0, "print(1)\n".into(), cx)
        });
        cx.run_until_parked();

        assert!(daemon.calls::<methods::ChatsRunCode>().is_empty());
        assert_eq!(shown(&store, 0, "print(1)\n", cx), None);
    }

    #[gpui_kit::test]
    fn a_lost_connection_is_an_unknown_outcome_and_a_refusal_a_failure(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(runnable(true));
        daemon.once::<methods::ChatsRunCode>(Err(conduit_daemon::RpcError {
            args: [("outcome".to_string(), "unknown".to_string())].into(),
            ..conduit_daemon::protocol::error("net.connectionFailed", "lost")
        }));
        daemon.once::<methods::ChatsRunCode>(Err(conduit_daemon::protocol::error(
            "net.serverError",
            "400",
        )));
        let (store, _) = open(&daemon, "c1", cx);

        store.update(cx, |s, cx| {
            s.run_code("a1", "text1", 0, "print(1)\n".into(), cx)
        });
        cx.run_until_parked();
        assert_eq!(shown(&store, 0, "print(1)\n", cx), Some(CodeRun::Unknown));

        store.update(cx, |s, cx| {
            s.run_code("a1", "text1", 0, "print(1)\n".into(), cx)
        });
        cx.run_until_parked();
        assert_eq!(shown(&store, 0, "print(1)\n", cx), Some(CodeRun::Failed));
    }
}
