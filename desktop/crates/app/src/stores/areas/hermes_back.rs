//! Hermes's conversations, and the archived ones with them, as the gateway comes back.

use gpui_kit::Context;

use super::AreasStore;
use crate::stores::navigation::Area;

impl AreasStore {
    /// One of Hermes's lists was read after it had failed: what failed here meanwhile
    /// is read at once ([`crate::stores::list_retry::Returning`]).
    pub fn hermes_is_back(&mut self, cx: &mut Context<Self>) {
        self.hermes_returning.begin(self.hermes_unread());
        self.read_failed_hermes_again(false, cx);
        self.changed(cx);
    }

    pub(super) fn hermes_read_ended(&mut self, cx: &mut Context<Self>) {
        if self.hermes_returning.read(self.hermes_unread()) {
            self.read_list(Area::Hermes, cx);
        }
    }

    /// Whether either could not be read, and not as the sign-in has ended.
    fn hermes_unread(&self) -> bool {
        match self.failed.contains(&Area::Hermes) {
            true => !self.hermes_signed_out,
            false => self.archived_failed(),
        }
    }
}
