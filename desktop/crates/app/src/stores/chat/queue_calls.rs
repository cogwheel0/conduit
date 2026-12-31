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
    /// The rows shown as it was removed, its own included: it stands beside
    /// its neighbours there, whichever leave or come back since.
    pub seen: Vec<String>,
    /// This removal's own: a message removed again has another.
    removal: u64,
}

#[cfg(test)]
impl RemovedDraft {
    pub fn for_test(draft: QueuedDraftDto, seen: &[&str]) -> Self {
        Self {
            draft,
            seen: seen.iter().map(ToString::to_string).collect(),
            removal: 0,
        }
    }
}

/// A row of the queue card.
#[derive(Clone, Copy)]
pub enum QueueRow<'a> {
    Queued(&'a QueuedDraftDto),
    Removed(&'a QueuedDraftDto),
}

impl<'a> QueueRow<'a> {
    pub fn draft(self) -> &'a QueuedDraftDto {
        match self {
            Self::Queued(draft) | Self::Removed(draft) => draft,
        }
    }
}

/// The messages of `queue` and, in the order they were removed, those just
/// `removed`: each behind the nearest one that stood before it, else before the
/// nearest behind it, as the daemon puts it back (`chatDraftRestoreIndex`).
pub fn queue_rows<'a>(
    queue: &'a QueueState,
    removed: impl IntoIterator<Item = &'a RemovedDraft>,
) -> Vec<QueueRow<'a>> {
    let mut rows: Vec<_> = queue.drafts.iter().map(QueueRow::Queued).collect();
    for r in removed {
        let at = |id: &String| rows.iter().position(|row| row.draft().id == *id);
        let own = r.seen.iter().position(|id| *id == r.draft.id);
        let (before, behind) = r.seen.split_at(own.unwrap_or(r.seen.len()));
        let index = (before.iter().rev().find_map(at).map(|i| i + 1))
            .or_else(|| behind.iter().find_map(at))
            .unwrap_or(rows.len());
        rows.insert(index, QueueRow::Removed(&r.draft));
    }
    rows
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

    /// Queues a message behind the running answer, and says whether the chat has it
    /// again if Conduit closes first ([`QueueState::kept`]). The caller reports a refusal
    /// ([`Self::queue_refused`]): one of a file is said on the file's own chip.
    pub fn queue_add(
        &mut self,
        add: QueueAdd,
        cx: &mut Context<Self>,
    ) -> Task<Result<bool, RpcError>> {
        let call = self.rpc.call::<methods::QueueAdd>(&add);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let queue = call.await?;
            let kept = queue.kept;
            let _ = this.update(cx, |s, cx| s.set_queue(queue, cx));
            Ok(kept)
        })
    }

    /// Reports that the queue refused a message with `e`.
    pub fn queue_refused(&mut self, e: &RpcError, cx: &mut Context<Self>) {
        self.failed(ChatAction::Queue, e, cx);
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
        let seen = queue_rows(&self.queue, self.queue_card.undo_offered(&self.queue))
            .into_iter()
            .map(|row| row.draft().id.clone())
            .collect();
        self.queue_card.removals += 1;
        let removal = self.queue_card.removals;
        let undo = (draft.attachments.iter()).all(|f| f.status == QueuedAttachmentStatus::Ready);
        if undo {
            self.queue_card.removed.push(RemovedDraft {
                draft,
                seen,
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

    /// Takes one file out of a queued message, by its key. The message goes
    /// with the last one when it has no words, as the core has it: that is
    /// [`Self::queue_remove`], and the task says so.
    pub fn queue_remove_file(
        &mut self,
        draft_id: &str,
        key: &str,
        cx: &mut Context<Self>,
    ) -> Task<Option<QueueRemoved>> {
        let draft = self.queue.drafts.iter().find(|d| d.id == draft_id);
        if draft.is_some_and(|d| {
            d.text.trim().is_empty() && d.attachments.iter().all(|file| file.key == key)
        }) {
            return self.queue_remove(draft_id, cx);
        }
        if !self.queue_card.busy.insert(draft_id.to_string()) {
            return Task::ready(None);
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
        Task::ready(None)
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
