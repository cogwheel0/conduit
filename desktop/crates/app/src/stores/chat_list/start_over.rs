//! The same account, and another person.

use std::collections::HashSet;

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
    let mut ended = HashSet::new();
    let mut asks = None;
    cx.observe(&stores.accounts, move |accounts, cx| {
        let accounts = accounts.read(cx);
        let without = accounts.accounts().iter().filter(|a| !a.has_session);
        ended.extend(without.map(|a| a.id.clone()));
        let shown = accounts.in_charge_id();
        // Another account's by the time it is answered.
        if asks
            .as_ref()
            .is_some_and(|(of, _)| Some(of) != shown.as_ref())
        {
            asks = None;
        }
        let mut has = accounts.accounts().iter().filter(|a| a.has_session);
        if let Some(id) = has.find(|a| Some(&a.id) == shown.as_ref())
            && ended.remove(&id.id)
        {
            let id = id.id.clone();
            asks = DraftsRead::ask(id.clone(), rpc.clone(), cx).map(|asks| (id, asks));
        }
    })
    .detach();
}
