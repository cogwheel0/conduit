//! Whom New Chat greets.

use conduit_protocol::PrimaryAccount;

use super::AccountsStore;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Greets<'a> {
    Name(&'a str),
    /// No account has the chats, or its server knows no name.
    Nobody,
    /// The daemon named another account, whose list is still to be read.
    NotKnown,
}

impl AccountsStore {
    /// Whom an empty chat greets: the person whose account has the chats.
    pub fn greets(&self) -> Greets<'_> {
        let Some(list) = self.list.as_ref() else {
            return Greets::Nobody;
        };
        let user = if list.primary == PrimaryAccount::LibreChat {
            self.libre_chat_active().and_then(|a| a.user.as_ref())
        } else if self.session_of.0 != list.active_account_id {
            return Greets::NotKnown;
        } else {
            self.active().and_then(|a| a.user.as_ref())
        };
        user.and_then(|u| u.greeting_name.as_deref())
            .filter(|name| !name.is_empty())
            .map_or(Greets::Nobody, Greets::Name)
    }
}
