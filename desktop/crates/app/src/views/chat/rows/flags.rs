//! What may be done to a chat's messages, by its flags.

use super::RowFlags;

impl RowFlags {
    /// An answer may be run again (Regenerate, Retry, Regenerate With).
    pub fn can_regenerate(&self) -> bool {
        self.takes_changes() && self.abilities.regenerate
    }

    /// A sent message may be edited and sent again.
    pub fn can_edit(&self) -> bool {
        self.takes_changes() && self.abilities.edit_messages
    }

    /// Its messages may be changed, but for what the account may not do.
    pub(super) fn takes_changes(&self) -> bool {
        self.can_branch && !self.agent_chat
    }
}
