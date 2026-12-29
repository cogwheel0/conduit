//! What may be done to a chat's messages, by its flags.

use super::RowFlags;

impl RowFlags {
    /// Those of a stored chat of the account's own.
    #[cfg(test)]
    pub(super) fn own_chat() -> Self {
        Self {
            can_branch: true,
            can_run_again: true,
            ..Default::default()
        }
    }

    /// An answer may be run again (Regenerate, Retry, Regenerate With).
    pub fn can_regenerate(&self) -> bool {
        self.can_run_again && !self.agent_chat && self.abilities.regenerate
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
