//! Whose a note's pane is: the account it was opened under, and who had that then.

use gpui_kit::App;

use super::NotePane;
use crate::stores::Stores;
use crate::stores::accounts::InSession;
use crate::stores::composer::DraftsRead;

/// The account a note opened now is for. While the accounts are read again, the one
/// whose session it was: with another in charge by then, conduitd refuses what names it.
pub(in crate::views::notes) fn opens_under(stores: &Stores, cx: &App) -> Option<String> {
    let accounts = stores.accounts.read(cx);
    match accounts.known_scope() {
        Some(_) => accounts.active().map(|a| a.id.clone()),
        None => InSession::now(&stores.accounts, cx).account(cx),
    }
}

/// Whose the answer to what is asked now is, as a scope: [`opens_under`]'s, while who is
/// in charge isn't known.
pub(in crate::views::notes) fn asked_under(stores: &Stores, cx: &App) -> Option<String> {
    let known = stores.accounts.read(cx).known_scope();
    known.unwrap_or_else(|| opens_under(stores, cx))
}

impl NotePane {
    /// The account the note was opened under is the active one (true when
    /// it opened with none known).
    pub fn account_active(&self, cx: &App) -> bool {
        let accounts = self.stores.accounts.read(cx);
        // An account change in flight: not this account yet (conduitd may
        // be on the next one before this window hears).
        if accounts.busy.is_some() {
            return false;
        }
        let Some(opened) = &self.opened_under else {
            return true;
        };
        accounts.active().map(|a| &a.id) == Some(opened)
    }

    /// The account the note was opened under is the active one (true when
    /// it opened with none known), even while an account change is in
    /// flight: the pane's own account may take it back.
    pub fn opened_under_active(&self, cx: &App) -> bool {
        let Some(opened) = &self.opened_under else {
            return true;
        };
        self.stores.accounts.read(cx).active().map(|a| &a.id) == Some(opened)
    }

    /// Who had the account as the note was opened has it still.
    pub fn is_the_same_persons(&self, cx: &App) -> bool {
        DraftsRead::person_of(self.opened_under.as_deref(), cx) == self.person
    }
}
