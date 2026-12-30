//! Whether the account in charge still has the stored drafts its box was read from
//! (`Draft.kept_in`). While it has no session that can't be told, and nothing is sent to be
//! stored: it stays in the box and is owed, and is stored once the drafts are known to be
//! the same. Are they others, all starts over, as for another account.

use super::*;

#[derive(Default)]
pub(super) struct SameDrafts {
    unsure: bool,
    /// The account in charge, and the daemon's word for it in this sign-in.
    signed_in: Option<(String, String)>,
    _asks: Option<Task<()>>,
}

impl ComposerStore {
    /// Nothing is stored now.
    pub fn is_unsure_of_drafts(&self) -> bool {
        self.same_drafts.unsure
    }

    /// The account in charge has no session, or has one again: asks which drafts it has
    /// until that can be told.
    pub(super) fn look_for_drafts(&mut self, cx: &mut Context<Self>) {
        self.same_drafts.unsure = true;
        let waits = std::iter::once(Duration::ZERO).chain(owed::waits());
        self.same_drafts._asks = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                for wait in waits {
                    cx.background_executor().timer(wait).await;
                    let asked = this.update(cx, |s, _| {
                        s.rpc.call::<methods::DraftsGet>(&DraftRef {
                            chat_id: None,
                            folder_id: None,
                        })
                    });
                    let Ok(call) = asked else {
                        return;
                    };
                    let Ok(draft) = call.await else {
                        continue;
                    };
                    let told = this.update(cx, |s, cx| s.drafts_are(draft.kept_in, cx));
                    if told.unwrap_or(true) {
                        return;
                    }
                }
            },
        ));
    }

    /// Those that `ended` have no session. The one in charge has one again: asked now, not
    /// a while later. With another `word` for the same one, somebody signed in anew: its
    /// session ended before that, also where the list, as with a saved sign-in, never said so.
    pub fn sessions_are(&mut self, ended: &[String], word: &str, cx: &mut Context<Self>) {
        let shown = self.accounts.in_charge.clone();
        if !word.is_empty() {
            let now = shown.clone().map(|id| (id, word.to_string()));
            let before = std::mem::replace(&mut self.same_drafts.signed_in, now.clone());
            if let (Some((was, _)), Some((id, _))) = (&before, &now)
                && was == id
                && before != now
            {
                self.session_ended(id, cx);
            }
        }
        if self.is_unsure_of_drafts() && shown.is_some_and(|id| !ended.contains(&id)) {
            self.look_for_drafts(cx);
        }
    }

    /// A draft was read, one of those `kept_in`. Whether that tells which there are.
    fn drafts_are(&mut self, kept_in: Option<String>, cx: &mut Context<Self>) -> bool {
        let Some(now) = kept_in else {
            return false;
        };
        self.same_drafts.unsure = false;
        self.drafts_were_read(&now, cx);
        if !self.left_behind.are_from(&now) {
            cx.emit(ComposerEvent::DraftsReplaced);
            return true;
        }
        self.save_owed(cx);
        self.ask_copies_again(cx);
        self.store_items(cx);
        self.take_up_into_the_box(now, cx);
        self.take_up_left_behind(cx);
        true
    }
}
