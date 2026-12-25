//! Retry in the error of an answer that failed.

use std::rc::Rc;

use super::{AssistantRow, ColumnOffer};
use crate::views::chat::hermes_blocks::Run;

impl AssistantRow {
    /// What Retry in this row's error does, if the answer may be run again now.
    /// An answer in another column than the current one is not in the branch
    /// the chat shows: as Regenerate under that column, it moves the chat there
    /// first.
    pub(in crate::views::chat) fn run_again(&self) -> Option<Run> {
        let other = self.column_of.as_ref().filter(|of| !of.current);
        let offered = match other {
            Some(of) => ColumnOffer::of(&self.flags, &self.item, of).retries,
            None => crate::views::chat::actions::runs_again(&self.flags, &self.item),
        };
        if !offered || self.item.streaming {
            return None;
        }
        let (store, answer) = (self.host.store.clone(), self.item.key.clone());
        let message = other.map_or_else(|| answer.clone(), |of| of.message.clone());
        Some(Rc::new(move |_, cx| {
            // Of the message itself, this runs it again where it is.
            let _ = store.update(cx, |s, cx| s.regenerate_column(&answer, &message, cx));
        }))
    }
}
