//! What a message's menu asks of its chat: Delete, Fork, Merge and Save Chat.

use super::*;

/// Why a copy of a chat (a branch, a shared chat's clone) was not made. A
/// change still on its way to the server is told by its own reason.
pub fn copy_refusal(e: &RpcError) -> Option<&str> {
    match e.args.get("reason").map(String::as_str) {
        Some("offline") => Some("offline"),
        _ if e.code == conduit_protocol::ErrorCode::ConnectionFailed => Some("notReached"),
        reason => reason,
    }
}

impl ChatStore {
    /// How many messages deleting `ids` removes (the answers to a question
    /// go with it), for the confirmation; nothing is deleted.
    pub fn delete_count(&self, ids: Vec<String>, cx: &App) -> Task<Result<i64, RpcError>> {
        let call = self.rpc.call::<methods::MessagesDelete>(&DeleteMessages {
            chat_id: self.chat_id.clone(),
            message_ids: ids,
            dry_run: true,
        });
        cx.background_spawn(async move { call.await.map(|r| r.count) })
    }

    /// Deletes `ids` (with the answers to them); the stored copy the
    /// daemon answers with replaces the transcript.
    pub fn delete_messages(&mut self, ids: Vec<String>, cx: &mut Context<Self>) {
        let (asked, told) = (self.chat_id.clone(), self.names_told);
        let call = self.rpc.call::<methods::MessagesDelete>(&DeleteMessages {
            chat_id: self.chat_id.clone(),
            message_ids: ids,
            dry_run: false,
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                match result {
                    // Saved under a new id meanwhile: its own fetch shows it.
                    Ok(_) if s.chat_id != asked => {}
                    Ok(done) => {
                        s.generation += 1;
                        s.read_answered();
                        if let Some(chat) = done.chat {
                            s.take_detail(chat, told, cx);
                        }
                        // A finished answer's overlay whose message went
                        // with the deletion goes too (no fetch would find
                        // it to clear it).
                        if let Some(live) = &s.live
                            && live.phase != LivePhase::Streaming
                            && !s.messages().iter().any(|m| {
                                m.id == live.message_id
                                    || m.versions.iter().any(|v| v.id == live.message_id)
                            })
                        {
                            s.live = None;
                        }
                    }
                    Err(e) => s.failed(ChatAction::Delete, &e, cx),
                }
                s.rebuild(cx);
            });
        })
        .detach();
    }

    /// Fork Chat: a new chat from the start of this one to `message_id`.
    pub fn fork(&mut self, message_id: &str, cx: &mut Context<Self>) -> Task<Option<ChatForked>> {
        let call = self.rpc.call::<methods::ChatsFork>(&ForkChat {
            chat_id: self.chat_id.clone(),
            message_id: message_id.to_string(),
        });
        cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| match call.await {
                Ok(forked) => Some(forked),
                Err(mut e) => {
                    if copy_refusal(&e) == Some("notReached") {
                        e.args.insert("reason".into(), "notReached".into());
                    }
                    let _ = this.update(cx, |s, cx| s.failed(ChatAction::Fork, &e, cx));
                    None
                }
            },
        )
    }

    /// Merge Responses: `sources` (two or more answers of the comparison in
    /// `message_id`) merged into one, saved on `target`. The text arrives as
    /// `messages.merge`.
    pub fn merge(
        &mut self,
        message_id: &str,
        target: &str,
        sources: Vec<String>,
        cx: &mut Context<Self>,
    ) {
        let call = self.rpc.call::<methods::TurnsMerge>(&MergeTurn {
            chat_id: self.chat_id.clone(),
            message_id: message_id.to_string(),
            target_id: target.to_string(),
            source_ids: sources,
            stop: false,
        });
        // Shown as running at once; the first `messages.merge` follows.
        self.merge = Some(MergeProgress {
            chat_id: self.chat_id.clone(),
            message_id: message_id.to_string(),
            target_id: target.to_string(),
            text: String::new(),
            running: true,
            error: None,
        });
        self.stored_rev += 1;
        cx.notify();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if let Err(e) = call.await {
                let _ = this.update(cx, |s, cx| {
                    s.merge = None;
                    s.stored_rev += 1;
                    s.failed(ChatAction::Merge, &e, cx);
                    cx.notify();
                });
            }
        })
        .detach();
    }

    /// A merge is running in this chat.
    pub fn merging(&self) -> bool {
        self.merge.as_ref().is_some_and(|m| m.running)
    }

    /// Stops the merge running in this chat (what arrived is kept).
    pub fn stop_merge(&mut self, cx: &mut Context<Self>) {
        let Some(merge) = self.merge.clone() else {
            return;
        };
        let call = self.rpc.call::<methods::TurnsMerge>(&MergeTurn {
            chat_id: self.chat_id.clone(),
            message_id: merge.message_id,
            target_id: merge.target_id,
            source_ids: vec![],
            stop: true,
        });
        cx.background_spawn(async move {
            if let Err(e) = call.await {
                log::warn!("turns.merge (stop): {e}");
            }
        })
        .detach();
    }

    /// Save Chat: this temporary chat becomes a stored one. The daemon
    /// answers with its new id (and `route.remap` moves the windows to it).
    pub fn save_temporary(&mut self, cx: &mut Context<Self>) -> Task<Option<ChatForked>> {
        let call = self.rpc.call::<methods::ChatsSaveTemporary>(&ChatRef {
            id: self.chat_id.clone(),
        });
        cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| match call.await {
                Ok(saved) => {
                    let _ = this.update(cx, |s, cx| {
                        s.temporary = false;
                        let from = s.chat_id.clone();
                        s.remap(&from, &saved.chat_id, cx);
                    });
                    Some(saved)
                }
                Err(e) => {
                    let _ = this.update(cx, |s, cx| s.failed(ChatAction::Save, &e, cx));
                    None
                }
            },
        )
    }
}
