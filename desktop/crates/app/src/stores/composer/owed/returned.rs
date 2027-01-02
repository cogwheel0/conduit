//! Replies in another person's chat that did not arrive, back in its box. Nothing of such
//! a chat is stored.

use super::*;

impl ComposerStore {
    /// The account and the draft shown, for [`Self::ask_returned_words`].
    pub(crate) fn sent_from(&self) -> Option<(u64, DraftKey)> {
        Some((self.scope, self.draft.clone()?))
    }

    /// A send in another person's chat is over, the one of `sent_from`: the read
    /// before it may have shown that an earlier reply did not arrive, whose words
    /// go into that chat's box.
    pub(crate) fn ask_returned_words(
        &mut self,
        (scope, key): (u64, DraftKey),
        cx: &mut Context<Self>,
    ) {
        if self.scope != scope {
            return;
        }
        let call = self.rpc.call::<methods::DraftsGet>(&DraftRef {
            chat_id: key.chat_id.clone(),
            folder_id: key.folder_id.clone(),
            ..Default::default()
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let Ok(draft) = call.await else { return };
            if draft.stored {
                return;
            }
            let _ = this.update(cx, |s, cx| {
                if s.scope != scope {
                    return;
                }
                let text = s.take_returned(&key, draft.text, draft.items.unwrap_or_default(), cx);
                if s.draft.as_ref() == Some(&key) && s.draft_reading.is_none() {
                    if !text.is_empty() {
                        let words = text.into();
                        cx.emit(ComposerEvent::DraftLoaded { key, words });
                    }
                    s.put_unsent_back(cx);
                } else if !text.is_empty() {
                    // Left, or just opened again: behind what is kept for it.
                    let kept = s.owed.drafts.get(&key).map(|(_, words)| words.clone());
                    let words = joined(kept.unwrap_or_default(), text);
                    s.save_now(&key, words, cx);
                }
            });
        })
        .detach();
    }

    /// `text` and `items` came back to `key`'s chat, which stores none. The words that
    /// weren't in its box yet; the items go there. The daemon is told that all of it
    /// is here.
    pub(super) fn take_returned(
        &mut self,
        key: &DraftKey,
        text: String,
        items: Vec<DraftItemDto>,
        cx: &mut Context<Self>,
    ) -> String {
        if text.is_empty() && items.is_empty() {
            return text;
        }
        // It can have been here already: the daemon hasn't heard of it then. More
        // comes behind that.
        let had = self.owed.returned.get(key).and_then(|(words, had)| {
            let more = text.strip_prefix(words.as_str())?;
            let more = match more.is_empty() || words.is_empty() {
                true => more,
                false => more.strip_prefix("\n\n")?,
            };
            items
                .starts_with(had)
                .then(|| (more.to_string(), had.len()))
        });
        let (words, from) = had.unwrap_or_else(|| (text.clone(), 0));
        self.items_back(key, &items[from..], cx);
        let all = (text, items);
        let call = self.rpc.call::<methods::DraftsSave>(&DraftSave {
            chat_id: key.chat_id.clone(),
            folder_id: key.folder_id.clone(),
            text: Some(all.0.clone()),
            mentions: None,
            items: Some(all.1.clone()),
            model: None,
            account: self.accounts.in_charge.clone(),
            returned: None,
            ..Default::default()
        });
        self.owed.returned.insert(key.clone(), all.clone());
        let key = key.clone();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if let Err(e) = call.await {
                log::warn!("drafts.save: {e}");
                return;
            }
            let _ = this.update(cx, |s, _| {
                if s.owed.returned.get(&key) == Some(&all) {
                    s.owed.returned.remove(&key);
                }
            });
        })
        .detach();
        words
    }
}
