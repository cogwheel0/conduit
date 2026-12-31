//! Which answer takes a page at the chat's end along, as on the phones
//! (`shown_turns.dart`): one asked for here, one the page went along with before, and one
//! that was being written as the chat was opened. Another is written below the page, which
//! stays: the news of it comes in pieces, and in any order.

use super::*;

#[derive(Default)]
pub(super) struct Along {
    /// The row of that answer, or of the question it is to.
    row: Option<String>,
    /// The one being written is another.
    passes: bool,
}

impl Along {
    /// The page was taken to the end: it goes along with what is written there.
    pub(super) fn taken_to_end(&mut self, keys: &[String]) {
        self.row = keys.last().cloned();
        self.passes = false;
    }

    /// A question from here is there, and its answer to come.
    pub(super) fn asks(&mut self, question: String) {
        self.row = Some(question);
    }

    /// The rows `shown` become `keys`. Whether an answer is written that the page doesn't go
    /// along with; `queued`: a message of the queue is on its way. A page that rests over
    /// such an answer and `follows` its end was taken there by hand.
    pub(super) fn takes(
        &mut self,
        (shown, keys): (&[String], &[String]),
        was: &NewestAnswer,
        (queued, follows): (bool, bool),
        store: &ChatStore,
    ) -> bool {
        if shown.is_empty() {
            // Opened with an answer to come, it can hear only later that it is written.
            self.row = keys.last().filter(|_| !store.is_answered()).cloned();
            self.passes = false;
            return false;
        }
        let Some(answer) = store.answer_written() else {
            return false;
        };
        if *was != NewestAnswer::Writing {
            let goes = |row: Option<&String>| row.is_some() && row == self.row.as_ref();
            let to_question = *was == NewestAnswer::Other && goes(shown.last());
            self.passes = !(queued || store.asked_here() || goes(Some(&answer)) || to_question);
        } else if follows {
            self.passes = false;
        }
        if !self.passes {
            self.row = Some(answer);
        }
        self.passes
    }
}
