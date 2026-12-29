//! What the queue card asks of the daemon (`queue.*`), and the messages just
//! taken out that Undo can still put back.

use super::*;
use conduit_protocol::{ErrorCode, QueueFileRef, QueuedAttachmentStatus, QueuedDraftDto};

/// How long Undo is offered: the daemon keeps a removed message as long.
pub const UNDO_WINDOW: std::time::Duration = std::time::Duration::from_secs(5);

/// A message taken out of the queue a moment ago.
#[derive(Clone, Debug, PartialEq)]
pub struct RemovedDraft {
    pub draft: QueuedDraftDto,
    /// Where it stood.
    pub index: usize,
    /// This removal's own: a message removed again has another.
    removal: u64,
}

#[cfg(test)]
impl RemovedDraft {
    pub fn for_test(draft: QueuedDraftDto, index: usize) -> Self {
        Self {
            draft,
            index,
            removal: 0,
        }
    }
}

/// The queue card's own state.
#[derive(Default)]
pub struct QueueCard {
    /// Messages whose Undo time is not up, in the order they were removed.
    /// It runs from the asking, as the daemon's does, not from the answer.
    removed: Vec<RemovedDraft>,
    /// Messages with a Remove, a Remove File or an Undo on its way.
    pub busy: std::collections::HashSet<String>,
    removals: u64,
}

impl QueueCard {
    /// The messages the card offers to put back into `queue`: those that are
    /// out of it by now.
    pub fn undo_offered<'a>(
        &'a self,
        queue: &'a QueueState,
    ) -> impl Iterator<Item = &'a RemovedDraft> {
        (self.removed.iter()).filter(|r| !queue.drafts.iter().any(|d| d.id == r.draft.id))
    }
}

impl ChatStore {
    /// Runs a `queue.*` call and shows the queue it answers with; a refusal
    /// is reported (the task says whether it went through).
    pub(super) fn queue_call<M>(&mut self, params: M::Params, cx: &mut Context<Self>) -> Task<bool>
    where
        M: conduit_daemon::protocol::RpcMethod<Result = QueueState>,
    {
        let call = self.rpc.call::<M>(&params);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            this.update(cx, |s, cx| match result {
                Ok(queue) => {
                    s.set_queue(queue, cx);
                    true
                }
                Err(e) => {
                    s.failed(ChatAction::Queue, &e, cx);
                    false
                }
            })
            .unwrap_or(false)
        })
    }

    /// Queues a message behind the running answer.
    pub fn queue_add(&mut self, add: QueueAdd, cx: &mut Context<Self>) -> Task<bool> {
        self.queue_call::<methods::QueueAdd>(add, cx)
    }

    pub fn queue_edit(&mut self, draft_id: &str, text: &str, cx: &mut Context<Self>) -> Task<bool> {
        let edit = QueueEdit {
            chat_id: self.chat_id.clone(),
            draft_id: draft_id.to_string(),
            text: text.to_string(),
        };
        self.queue_call::<methods::QueueEdit>(edit, cx)
    }

    /// Takes a message out. One whose every file had finished uploading can
    /// be put back for [`UNDO_WINDOW`] ([`Self::queue_restore`]). The task
    /// says whether it is out, and nothing where nothing was asked.
    pub fn queue_remove(
        &mut self,
        draft_id: &str,
        cx: &mut Context<Self>,
    ) -> Task<Option<QueueRemoved>> {
        let Some(index) = self.queue.drafts.iter().position(|d| d.id == draft_id) else {
            return Task::ready(None);
        };
        if !self.queue_card.busy.insert(draft_id.to_string()) {
            return Task::ready(None);
        }
        let draft = self.queue.drafts[index].clone();
        let id = draft.id.clone();
        self.queue_card.removals += 1;
        let removal = self.queue_card.removals;
        let undo = (draft.attachments.iter()).all(|f| f.status == QueuedAttachmentStatus::Ready);
        if undo {
            self.queue_card.removed.push(RemovedDraft {
                draft,
                index,
                removal,
            });
            cx.spawn(async move |this, cx| {
                cx.background_executor().timer(UNDO_WINDOW).await;
                let _ = this.update(cx, |s: &mut Self, cx| {
                    s.queue_card.removed.retain(|r| r.removal != removal);
                    cx.notify();
                });
            })
            .detach();
        }
        let call = self.rpc.call::<methods::QueueRemove>(&QueueDraftRef {
            chat_id: self.chat_id.clone(),
            draft_id: id.clone(),
        });
        cx.notify();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            this.update(cx, |s, cx| {
                s.queue_card.busy.remove(&id);
                cx.notify();
                match result {
                    Ok(queue) => {
                        s.set_queue(queue, cx);
                        Some(QueueRemoved { undo })
                    }
                    Err(e) => {
                        s.queue_card.removed.retain(|r| r.removal != removal);
                        s.failed(ChatAction::Queue, &e, cx);
                        None
                    }
                }
            })
            .ok()
            .flatten()
        })
    }

    /// Puts back a message [`Self::queue_remove`] took out. Its Undo goes once
    /// the daemon answered, whatever it said; a call that did not reach it
    /// leaves the Undo, to press again while its time lasts.
    pub fn queue_restore(&mut self, draft_id: &str, cx: &mut Context<Self>) {
        let offered = (self.queue_card.undo_offered(&self.queue)).any(|r| r.draft.id == draft_id);
        if !offered || !self.queue_card.busy.insert(draft_id.to_string()) {
            return;
        }
        let call = self.rpc.call::<methods::QueueRestore>(&QueueDraftRef {
            chat_id: self.chat_id.clone(),
            draft_id: draft_id.to_string(),
        });
        let id = draft_id.to_string();
        cx.notify();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                s.queue_card.busy.remove(&id);
                cx.notify();
                match result {
                    Ok(queue) => {
                        // Its change may have been heard before this answer.
                        s.queue_card.removed.retain(|r| r.draft.id != id);
                        s.set_queue(queue, cx);
                    }
                    Err(e) => {
                        // The daemon has nothing to put back, or not here.
                        if matches!(
                            e.code,
                            ErrorCode::Conflict | ErrorCode::NotFound | ErrorCode::SessionExpired
                        ) {
                            s.queue_card.removed.retain(|r| r.draft.id != id);
                        }
                        s.failed(ChatAction::Queue, &e, cx);
                    }
                }
            });
        })
        .detach();
    }

    /// Takes one file out of a queued message, by its key.
    pub fn queue_remove_file(&mut self, draft_id: &str, key: &str, cx: &mut Context<Self>) {
        if !self.queue_card.busy.insert(draft_id.to_string()) {
            return;
        }
        let file = QueueFileRef {
            chat_id: self.chat_id.clone(),
            draft_id: draft_id.to_string(),
            key: key.to_string(),
        };
        let id = draft_id.to_string();
        let task = self.queue_call::<methods::QueueRemoveFile>(file, cx);
        cx.notify();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            task.await;
            let _ = this.update(cx, |s, cx| {
                s.queue_card.busy.remove(&id);
                cx.notify();
            });
        })
        .detach();
    }

    /// A message that is queued has no Undo: put back, here or in another
    /// window.
    pub(super) fn drop_undo_of_queued(&mut self) {
        let (drafts, card) = (&self.queue.drafts, &mut self.queue_card);
        // One whose Remove is not answered yet is still queued.
        (card.removed).retain(|r| {
            card.busy.contains(&r.draft.id) || !drafts.iter().any(|d| d.id == r.draft.id)
        });
    }

    /// Stops the running answer and sends one queued message now. The task
    /// says the core's outcome (`admitted`, `stopFailed`, ...).
    pub fn queue_send_now(
        &mut self,
        draft_id: &str,
        cx: &mut Context<Self>,
    ) -> Task<Option<String>> {
        let call = self.rpc.call::<methods::QueueSendNow>(&QueueDraftRef {
            chat_id: self.chat_id.clone(),
            draft_id: draft_id.to_string(),
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            this.update(cx, |s, cx| match result {
                Ok(QueueSendNowResult { outcome, queue }) => {
                    s.set_queue(queue, cx);
                    Some(outcome)
                }
                Err(e) => {
                    s.failed(ChatAction::Queue, &e, cx);
                    None
                }
            })
            .ok()
            .flatten()
        })
    }
}

/// A message is out of the queue; `undo` where the card offers it back.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct QueueRemoved {
    pub undo: bool,
}
