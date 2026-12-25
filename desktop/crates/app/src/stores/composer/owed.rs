//! Drafts on their way to the daemon. What a chat's draft is to hold is owed
//! until the daemon has confirmed it: asked again after a reconnect and before
//! that draft is read, and shown instead of an older stored copy.

use std::collections::HashMap;

use super::*;

/// What a stored draft is to hold, and which save asked for it last.
#[derive(Default)]
pub(super) struct Owed {
    drafts: HashMap<DraftKey, (u64, String)>,
    saves: u64,
    leaving: Option<Leaving>,
}

/// A stored draft whose words are on their way in a message: which it is, what
/// is stored, and the composition they were sent from.
struct Leaving {
    key: DraftKey,
    text: String,
    from: CompositionTicket,
}

impl Owed {
    /// Another account: nothing of the last one's is saved there.
    pub(super) fn forget(&mut self) {
        self.drafts.clear();
        self.leaving = None;
    }

    /// A chat's id moved: what is owed for it goes to its new one.
    pub(super) fn rekey(&mut self, from: &DraftKey, to: DraftKey) {
        if let Some(owed) = self.drafts.remove(from) {
            self.drafts.insert(to, owed);
        }
    }
}

impl ComposerStore {
    /// `key`'s draft is `text` from now on (empty: none).
    pub(super) fn save_now(&mut self, key: &DraftKey, text: &str, cx: &mut Context<Self>) {
        // Something newer is stored: the message on its way no longer ends it.
        self.owed.leaving.take_if(|l| l.key == *key);
        self.owed.saves += 1;
        let save = self.owed.saves;
        self.owed
            .drafts
            .insert(key.clone(), (save, text.to_string()));
        let call = self.rpc.call::<methods::DraftsSave>(&DraftSave {
            chat_id: key.chat_id.clone(),
            folder_id: key.folder_id.clone(),
            text: text.to_string(),
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, _| match result {
                Ok(_) => s.owed.drafts.retain(|_, (last, _)| *last != save),
                Err(e) => log::warn!("drafts.save: {e}"),
            });
        })
        .detach();
    }

    /// The words of `key`'s stored draft are sent now. It stays stored until
    /// [`Self::draft_sent`], and is not shown meanwhile.
    pub(super) fn leave_draft(&mut self, key: DraftKey) {
        self.owed.leaving = Some(Leaving {
            key,
            text: self.draft_saved.clone(),
            from: self.ticket(),
        });
    }

    /// The message `used` went with was taken: the draft its words were stored
    /// as goes.
    pub(crate) fn draft_sent(&mut self, used: &OneShot, cx: &mut Context<Self>) {
        if let Some(left) = self.owed.leaving.take_if(|l| l.from == used.ticket()) {
            self.save_now(&left.key, "", cx);
        }
    }

    /// It was not sent: that draft stays, as it was.
    pub(crate) fn draft_kept(&mut self, used: &OneShot) {
        if let Some(left) = self.owed.leaving.take_if(|l| l.from == used.ticket())
            && self.holds(left.from)
        {
            self.draft_saved = left.text;
        }
    }

    fn save_again(&mut self, key: &DraftKey, cx: &mut Context<Self>) {
        if let Some((_, text)) = self.owed.drafts.get(key).cloned() {
            self.save_now(key, &text, cx);
        }
    }

    pub(super) fn save_owed(&mut self, cx: &mut Context<Self>) {
        let keys: Vec<DraftKey> = self.owed.drafts.keys().cloned().collect();
        for key in keys {
            self.save_again(&key, cx);
        }
    }

    /// `key`'s draft: what is owed for it, else the stored one.
    pub(super) fn get_draft(
        &mut self,
        key: &DraftKey,
        cx: &mut Context<Self>,
    ) -> Task<Result<String, RpcError>> {
        self.save_again(key, cx);
        let call = self.rpc.call::<methods::DraftsGet>(&DraftRef {
            chat_id: key.chat_id.clone(),
            folder_id: key.folder_id.clone(),
        });
        let key = key.clone();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let stored = call.await.map(|draft| draft.text);
            this.read_with(cx, |s, _| match s.owed.drafts.get(&key) {
                Some((_, text)) => Ok(text.clone()),
                None if s.owed.leaving.as_ref().is_some_and(|l| l.key == key) => {
                    stored.clone().map(|_| String::new())
                }
                None => stored.clone(),
            })
            .unwrap_or(stored)
        })
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::rc::Rc;

    use gpui_kit::{Entity, TestAppContext};

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    /// Whether saves are refused, and what is stored for chat `a`.
    type Kept = Arc<std::sync::Mutex<(bool, String)>>;

    fn chat(id: &str) -> Option<DraftKey> {
        Some(DraftKey {
            chat_id: Some(id.into()),
            folder_id: None,
        })
    }

    /// A composer on chat `a`, whose stored draft is "Old words". Saves are
    /// refused as long as the flag says so.
    fn on_a_stored_draft(
        cx: &mut TestAppContext,
    ) -> (Entity<ComposerStore>, Kept, Rc<RefCell<String>>) {
        let daemon = FakeDaemon::new();
        let kept = Arc::new(std::sync::Mutex::new((false, "Old words".to_string())));
        daemon.on::<methods::DraftsSave>({
            let kept = kept.clone();
            move |p| {
                let mut kept = kept.lock().unwrap();
                if kept.0 {
                    return Err(RpcError::new(conduit_protocol::ErrorCode::Timeout));
                }
                if p["chatId"] == "a" {
                    kept.1 = p["text"].as_str().unwrap().to_string();
                }
                Ok(serde_json::json!({"text": p["text"]}))
            }
        });
        daemon.on::<methods::DraftsGet>({
            let kept = kept.clone();
            move |p| {
                let a = p["chatId"] == "a";
                let text = if a {
                    kept.lock().unwrap().1.clone()
                } else {
                    String::new()
                };
                Ok(serde_json::json!({"text": text}))
            }
        });
        let store = crate::stores::composer::tests::store(&daemon, Arc::default(), cx);
        let read = Rc::new(RefCell::new(String::new()));
        cx.update(|cx| {
            let read = read.clone();
            cx.subscribe(&store, move |_, e: &ComposerEvent, _| {
                if let ComposerEvent::DraftLoaded { text, .. } = e {
                    *read.borrow_mut() = text.clone();
                }
            })
            .detach();
        });
        store.update(cx, |s, cx| s.switch_draft(chat("a"), "", cx));
        cx.run_until_parked();
        assert_eq!(*read.borrow(), "Old words");
        (store, kept, read)
    }

    /// The stored copy of a sent draft could not be cleared: its words are not
    /// shown again, and it is cleared when its draft is read or the daemon is
    /// back.
    #[gpui_kit::test]
    fn a_draft_is_cleared_though_clearing_it_failed(cx: &mut TestAppContext) {
        for by_reconnect in [true, false] {
            let (store, kept, read) = on_a_stored_draft(cx);
            kept.lock().unwrap().0 = true;
            store.update(cx, |s, cx| {
                s.clear_draft(cx);
                s.switch_draft(chat("b"), "", cx);
            });
            cx.run_until_parked();
            store.update(cx, |s, cx| s.switch_draft(chat("a"), "", cx));
            cx.run_until_parked();
            assert_eq!(*read.borrow(), "", "the old words came back");
            assert_eq!(kept.lock().unwrap().1, "Old words");

            kept.lock().unwrap().0 = false;
            store.update(cx, |s, cx| match by_reconnect {
                true => s.reconnected(cx),
                false => {
                    s.switch_draft(chat("b"), "", cx);
                    s.switch_draft(chat("a"), "", cx);
                }
            });
            cx.run_until_parked();
            assert_eq!(kept.lock().unwrap().1, "");
        }
    }

    /// Only the newest words are owed, and nothing once they are stored.
    #[gpui_kit::test]
    fn newer_words_take_the_place_of_those_owed(cx: &mut TestAppContext) {
        let (store, kept, read) = on_a_stored_draft(cx);
        kept.lock().unwrap().0 = true;
        for words in ["First", "Second"] {
            store.update(cx, |s, cx| s.save_now(&chat("a").unwrap(), words, cx));
        }
        cx.run_until_parked();
        kept.lock().unwrap().0 = false;
        store.update(cx, |s, cx| s.reconnected(cx));
        cx.run_until_parked();
        assert_eq!(kept.lock().unwrap().1, "Second");

        kept.lock().unwrap().1 = "Written since".into();
        store.update(cx, |s, cx| {
            s.reconnected(cx);
            s.switch_draft(chat("b"), "Old words", cx);
            s.switch_draft(chat("a"), "", cx);
        });
        cx.run_until_parked();
        assert_eq!(*read.borrow(), "Written since");
    }
}
