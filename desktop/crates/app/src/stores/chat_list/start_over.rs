//! The same account, and another person.

use super::*;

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
