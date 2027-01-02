//! The room between the messages of one answer. A Hermes answer is one message
//! while it is fresh, and one for each step once it is read again: nothing in it
//! may move then, so the room between two messages is the one that their blocks
//! have within one ([`rhythm`]).

use conduit_components::theme::PARAGRAPH_GAP;
use conduit_protocol::{MessageBlockDto, MessageBlockKind};

use super::super::blocks::ACTIVITY_GAP;
use super::{draws_as_activity, rhythm};
use crate::stores::chat::shows;

/// The room above a message that draws `below`, under the one before it in its
/// answer, which draws `above`. None for a message that draws nothing.
pub fn room_between(above: &[MessageBlockDto], below: &[MessageBlockDto]) -> f32 {
    let Some(first) = below.iter().find(|b| shows(b)) else {
        return 0.;
    };
    let last = above.iter().rev().find(|b| shows(b));
    let is_text = |block: &MessageBlockDto| block.kind == MessageBlockKind::Text;
    if last.is_some_and(is_text) && is_text(first) {
        return PARAGRAPH_GAP;
    }
    match (
        last.is_some_and(draws_as_activity),
        draws_as_activity(first),
    ) {
        (true, true) => ACTIVITY_GAP,
        (false, false) => rhythm::BLOCK_GAP,
        _ => rhythm::ACTIVITY_RUN,
    }
}
