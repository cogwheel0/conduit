//! A message on its way: its question stands in the transcript once. The
//! daemon can have stored it, and told so, before the send's own answer names
//! it. Until then what came into the chat after the send waits: it may be this
//! very question, and only its id can tell (the same words twice are two).

use std::collections::HashSet;
use std::rc::Rc;

use conduit_protocol::{SendTurn, SendTurnAccepted, methods};
use gpui_kit::{AsyncApp, Context, Task, WeakEntity};

use super::{ChatAction, ChatStore, EarlierMessages, PendingMessage};
use crate::stores::rpc::Rpc;
use conduit_daemon::RpcError;

/// The sends of a chat.
#[derive(Default)]
pub(super) struct Sent {
    /// The newest one's number.
    newest: u64,
    /// The messages known by their ids as that went out (an edit's: the ones
    /// before its question), and those that an answer named since. None: the
    /// chat had not been read.
    known: Option<HashSet<String>>,
}

impl ChatStore {
    /// What stands for a new chat while its first message, `pending`, is on
    /// its way: only the answer names the chat, so nothing is asked about it.
    pub fn unnamed(rpc: Rpc, pending: PendingMessage, cx: &mut Context<Self>) -> Self {
        let mut store = Self::bare(rpc, Rc::new(|_, _| {}), String::new(), cx);
        store.loading = false;
        store.send_begins(pending, cx);
        store
    }

    /// Stop was pressed while the send was on its way, and has yet to go out.
    pub fn stop_asked(&self) -> bool {
        self.stop_requested
    }

    /// `pending` goes out, and shows at once: the send's number.
    pub(super) fn send_begins(&mut self, pending: PendingMessage, cx: &mut Context<Self>) -> u64 {
        let stored = self.messages().iter().map(|m| m.id.clone());
        let known = match &pending.replaces {
            // Of an edit's chat, only what stands before the question stays.
            Some(edited) => stored.take_while(|id| id != edited).collect(),
            None => {
                let named = self.pending.iter().filter_map(|p| p.message_id.clone());
                let live = self.live.iter().map(|l| l.message_id.clone());
                stored.chain(named).chain(live).collect()
            }
        };
        self.sent.known = self.detail.is_some().then_some(known);
        self.sent.newest += 1;
        self.pending = Some(pending);
        self.awaiting = true;
        self.rebuild(cx);
        self.sent.newest
    }

    /// Send `sent` was taken: its question and its answer have their ids.
    pub(super) fn send_named(
        &mut self,
        sent: u64,
        pending: PendingMessage,
        accepted: &SendTurnAccepted,
        cx: &mut Context<Self>,
    ) {
        if let Some(known) = &mut self.sent.known {
            known.insert(accepted.user_message_id.clone());
            known.insert(accepted.assistant_message_id.clone());
        }
        self.expect_answer(&accepted.assistant_message_id, None);
        // The question of one sent since is the one that is pending.
        if sent == self.sent.newest {
            self.pending = Some(PendingMessage {
                message_id: Some(accepted.user_message_id.clone()),
                ..pending
            });
            self.answered(true, cx);
        }
    }

    /// Send `sent` was refused.
    pub(super) fn send_refused(&mut self, sent: u64, cx: &mut Context<Self>) {
        if sent == self.sent.newest {
            self.pending = None;
            self.answered(false, cx);
        }
    }

    /// Where the stored messages begin that came after the send still on its
    /// way, none of them named yet; their end when there are none.
    pub(super) fn unnamed_from(&self) -> usize {
        let messages = self.messages();
        let Some(known) = self.sent.known.as_ref().filter(|_| self.awaiting) else {
            return messages.len();
        };
        if known.is_empty() {
            return 0;
        }
        messages
            .iter()
            .rposition(|m| known.contains(&m.id))
            .map_or(messages.len(), |last| last + 1)
    }

    /// `turns.send` or `turns.edit` came back: the waiting row gives way to
    /// the turn's overlay (or to nothing, if it was refused). A Stop
    /// pressed while it was on its way goes out now.
    fn answered(&mut self, accepted: bool, cx: &mut Context<Self>) {
        self.awaiting = false;
        if std::mem::take(&mut self.stop_requested) && accepted {
            self.stop(cx);
        }
    }

    /// Sends a message in this chat. The message shows at once; the task
    /// resolves with the daemon's answer (the composer restores its text
    /// on an error).
    pub fn send(
        &mut self,
        mut turn: SendTurn,
        pending: PendingMessage,
        cx: &mut Context<Self>,
    ) -> Task<Result<SendTurnAccepted, RpcError>> {
        turn.chat_id = Some(self.chat_id.clone());
        let sent = self.send_begins(pending.clone(), cx);
        let call = self.rpc.call::<methods::TurnsSend>(&turn);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                match &result {
                    Ok(accepted) => s.send_named(sent, pending, accepted, cx),
                    Err(e) => {
                        s.send_refused(sent, cx);
                        // A refusal that names a file is the composer's to say,
                        // on that file's chip, and one to be asked about is the
                        // window's to ask; the sender says it otherwise.
                        if !e.args.contains_key("fileId") && EarlierMessages::of(&e.args).is_none()
                        {
                            s.failed(ChatAction::Send, e, cx);
                        }
                    }
                }
                s.rebuild(cx);
            });
            result
        })
    }
}
