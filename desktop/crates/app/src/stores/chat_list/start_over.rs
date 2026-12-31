//! The same account, and another person.

use super::*;
use crate::stores::composer::DraftsRead;

impl ChatListStore {
    pub(super) fn refresh_all(&mut self, cx: &mut Context<Self>) {
        self.refresh(cx);
        self.refresh_sync(cx);
        self.refresh_pinned_models(cx);
    }
}

/// Another person has the account in charge now, whose id stays: what is shown starts
/// over, as for another account ([`wire`]).
pub fn start_over(stores: &Stores, cx: &mut App) {
    stores.chat_list.update(cx, |c, cx| c.reset(cx));
    stores.app_settings.update(cx, |a, cx| a.forget_account(cx));
    stores.navigation.update(cx, |n, cx| n.reset(cx));
    stores.toasts.update(cx, |t, cx| t.leave_account(cx));
    stores.chat_list.update(cx, |c, cx| c.refresh_all(cx));
}

/// Starts over once the account in charge has other stored drafts than before
/// ([`DraftsRead`]), whichever window is there by then.
pub fn follow_person(stores: &Stores, cx: &mut App) {
    let s = stores.clone();
    let mut seen = DraftsRead::persons(cx);
    cx.observe_global::<DraftsRead>(move |cx| {
        let now = DraftsRead::persons(cx);
        let before = std::mem::replace(&mut seen, now.clone());
        // What is shown is of the account in charge. Another starts over as it comes back.
        if let Some(shown) = s.accounts.read(cx).in_charge_id()
            && before.get(&shown) != now.get(&shown)
        {
            start_over(&s, cx);
        }
    })
    .detach();
    let rpc = stores.chat_list.read(cx).rpc.clone();
    let mut asked = None;
    let mut asks = None;
    cx.observe(&stores.accounts, move |accounts, cx| {
        let accounts = accounts.read(cx);
        // The daemon's word is another with each sign-in, also to the same account.
        // That it has a session doesn't tell: a saved sign-in counts as one.
        let word = (accounts.list.as_ref()).map_or_else(String::new, |l| l.in_charge.clone());
        let shown = accounts.in_charge_id();
        // A LibreChat account isn't among these: it is one person's.
        let shown = (accounts.accounts().iter())
            .find(|a| Some(&a.id) == shown.as_ref())
            .map(|a| (a.id.clone(), word, a.has_session));
        if shown == asked {
            return;
        }
        asked.clone_from(&shown);
        let next = shown.and_then(|(id, word, has_session)| {
            let unsure = DraftsRead::signed_in(&id, &word, cx);
            (unsure && has_session).then(|| DraftsRead::ask(id, rpc.clone(), cx))?
        });
        // It would be answered for who is there now.
        drop(std::mem::replace(&mut asks, next));
    })
    .detach();
}

/// Another person has the account in charge.
#[cfg(test)]
pub fn another_person(stores: &Stores, cx: &mut App) {
    let account = stores.accounts.read(cx).in_charge_id().unwrap_or_default();
    DraftsRead::another_person(&account, cx);
    start_over(stores, cx);
}
