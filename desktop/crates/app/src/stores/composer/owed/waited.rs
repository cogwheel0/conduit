//! What waited in the last daemon's queues, back in the box that is open.

use super::*;

/// The draft shown as it was asked for: what it was last `saved` as, and how
/// often one was by then.
struct AskedDraft {
    key: DraftKey,
    saved: DraftWords,
    saves: u64,
    scope: u64,
}

enum Waited {
    Asked(
        Box<AskedDraft>,
        Task<Result<conduit_protocol::Draft, RpcError>>,
    ),
    /// The draft is being stored.
    Later,
    Nothing,
}

impl ComposerStore {
    /// Another daemon answers now. What waited in the last one's queues is in the
    /// stored drafts once those are read: words of the draft shown are asked for,
    /// and come above what is in the box; a chat opened later reads its own.
    pub(in crate::stores::composer) fn read_what_waited(&mut self, cx: &mut Context<Self>) {
        self.lasting.may_hold_more();
        self._waited_read = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                for wait in std::iter::once(Duration::ZERO).chain(waits()) {
                    cx.background_executor().timer(wait).await;
                    let asked = this.update(cx, |s, cx| s.ask_what_waited(cx));
                    let (asked, call) = match asked {
                        Ok(Waited::Asked(asked, call)) => (asked, call),
                        Ok(Waited::Later) => continue,
                        _ => return,
                    };
                    let Ok(draft) = call.await else {
                        continue;
                    };
                    let _ = this.update(cx, |s, cx| s.waited_is_read(*asked, draft, cx));
                    return;
                }
            },
        ));
    }

    fn ask_what_waited(&mut self, cx: &mut Context<Self>) -> Waited {
        let Some(key) = self.draft.clone().filter(|_| !self.from_outside()) else {
            return Waited::Nothing;
        };
        // Its own read has it all.
        if self.draft_unknown || self.draft_reading.is_some() {
            return Waited::Nothing;
        }
        // Stored after the read, the box would write over what that found.
        let saving = self.owed.drafts.contains_key(&key) || self.owed.sending.contains_key(&key);
        if saving || self.lasting.is_saving() {
            return Waited::Later;
        }
        let call = self.rpc.call::<methods::DraftsGet>(&DraftRef {
            chat_id: key.chat_id.clone(),
            folder_id: key.folder_id.clone(),
        });
        let asked = AskedDraft {
            key,
            saved: self.draft_saved.clone(),
            saves: self.owed.saves,
            scope: self.scope,
        };
        Waited::Asked(Box::new(asked), cx.background_spawn(call))
    }

    fn waited_is_read(
        &mut self,
        asked: AskedDraft,
        draft: conduit_protocol::Draft,
        cx: &mut Context<Self>,
    ) {
        // Where nothing is stored nothing waited: words from there are given back
        // to their box ([`Self::take_returned`]).
        if asked.scope != self.scope || !draft.stored {
            return;
        }
        let key = self.owed.now(&asked.key);
        self.items_read(&key, draft.items, cx);
        self.put_unsent_back(cx);
        // Not behind the words of this box: another window has read them.
        let stored = DraftWords::new(draft.text, draft.mentions.as_deref().unwrap_or_default());
        let Some(words) = stored.under(&asked.saved) else {
            return;
        };
        if self.draft.as_ref() == Some(&key) {
            if self.owed.saves == asked.saves {
                self.draft_saved = stored;
            }
            cx.emit(ComposerEvent::DraftLoaded { key, words });
        } else if self.owed.saves != asked.saves {
            // Left meanwhile, and stored then without them.
            self.save_below(key, words, cx);
        }
    }
}
