//! Whether the account in charge still has the stored drafts its box was read from
//! (`Draft.kept_in`). While it has no session that can't be told, and nothing is sent to be
//! stored: it stays in the box and is owed, and is stored once the drafts are known to be
//! the same. Are they others, all starts over, as for another account.

use super::*;

#[derive(Default)]
pub(super) struct SameDrafts {
    unsure: bool,
    /// The account the box is of, and the daemon's word for the sign-in it is of.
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

    /// The box starts over for the account in charge, in the sign-in the daemon calls
    /// `word`: it has nothing of one before.
    pub fn starts_in(&mut self, word: &str) {
        let shown = self.accounts.in_charge.clone();
        self.same_drafts.signed_in = shown
            .filter(|_| !word.is_empty())
            .map(|id| (id, word.into()));
    }

    /// Those that `ended` have no session. The one in charge has one again: asked now, not
    /// a while later. With another `word` for the same one, somebody signed in anew: its
    /// session ended before that, also where the list, as with a saved sign-in, never said so.
    /// Coming back to an account is none: its word is another one too, but the box started
    /// over, and reads its drafts anew.
    pub fn sessions_are(&mut self, ended: &[String], word: &str, cx: &mut Context<Self>) {
        let shown = self.accounts.in_charge.clone();
        if !word.is_empty() {
            let before = self.same_drafts.signed_in.take();
            self.starts_in(word);
            if let (Some((was, _)), Some((id, _))) = (&before, &self.same_drafts.signed_in)
                && was == id
                && before != self.same_drafts.signed_in
            {
                self.session_ended(&was.clone(), cx);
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
