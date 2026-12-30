//! The same account, and another person.

use super::*;
use crate::stores::composer::DraftsRead;

impl ChatListStore {
    /// Changes as another person has the same account ([`start_over`]).
    pub fn person(&self) -> u64 {
        self.person
    }

    pub(super) fn refresh_all(&mut self, cx: &mut Context<Self>) {
        self.refresh(cx);
        self.refresh_sync(cx);
        self.refresh_pinned_models(cx);
    }
}

/// Another person has the account in charge now, whose id stays: what is shown starts
/// over, as for another account ([`wire`]).
pub fn start_over(stores: &Stores, cx: &mut App) {
    // First: who hears of it lets go of what the selection would leave.
    stores.chat_list.update(cx, |c, cx| {
        c.person += 1;
        c.reset(cx);
    });
    stores.app_settings.update(cx, |a, cx| a.forget_account(cx));
    stores.navigation.update(cx, |n, cx| n.reset(cx));
    stores.toasts.update(cx, |t, cx| t.leave_account(cx));
    stores.chat_list.update(cx, |c, cx| c.refresh_all(cx));
}

/// Starts over once the account in charge has other stored drafts than before
/// ([`DraftsRead`]), whichever window is there by then.
pub fn follow_person(stores: &Stores, cx: &mut App) {
    let s = stores.clone();
    let mut seen = DraftsRead::others(cx);
    cx.observe_global::<DraftsRead>(move |cx| {
        let others = DraftsRead::others(cx);
        if std::mem::replace(&mut seen, others) != others {
            start_over(&s, cx);
        }
    })
    .detach();
    let rpc = stores.chat_list.read(cx).rpc.clone();
    let mut signed_in = None;
    let mut asks = None;
    cx.observe(&stores.accounts, move |accounts, cx| {
        let accounts = accounts.read(cx);
        // The daemon's word is another with each sign-in, also to the same account.
        // That it has a session doesn't tell: a saved sign-in counts as one.
        let now = (accounts.list.as_ref()).map(|l| (accounts.in_charge_id(), l.in_charge.clone()));
        if now == signed_in {
            return;
        }
        let shown = now.as_ref().and_then(|(id, _)| id.clone());
        signed_in = now;
        let next = shown
            .filter(|id| (accounts.accounts().iter()).any(|a| &a.id == id && a.has_session))
            .and_then(|id| DraftsRead::ask(id, rpc.clone(), cx));
        // It would be answered for who is there now.
        drop(std::mem::replace(&mut asks, next));
    })
    .detach();
}
