//! The room between the messages of one answer. A Hermes answer is one message
//! while it is fresh, and one for each step once it is read again: nothing in it
//! may move then, so the room between two messages is the one that their blocks
//! have within one ([`rhythm`]).

use conduit_protocol::{MessageBlockDto, MessageBlockKind};

use super::super::blocks::ACTIVITY_GAP;
use super::super::markdown::edges::room_between_texts;
use super::{draws_as_activity, rhythm};
use crate::stores::chat::shows;

/// The room above a message that draws `below`, under the one before it in its
/// answer, which draws `above`. None for a message that draws nothing, unless the
/// answer `ends` with it: its actions stand under a block's gap, which they take in.
/// `body` is the size of its text.
pub fn room_between(
    above: &[MessageBlockDto],
    below: &[MessageBlockDto],
    ends: bool,
    body: f32,
) -> f32 {
    let Some(first) = below.iter().find(|b| shows(b)) else {
        return if ends { rhythm::BLOCK_GAP } else { 0. };
    };
    let last = above.iter().rev().find(|b| shows(b));
    // Two texts are one while the answer is fresh.
    let text = |block: &'_ MessageBlockDto| {
        (block.kind == MessageBlockKind::Text).then(|| block.markdown.clone().unwrap_or_default())
    };
    if let (Some(above), Some(below)) = (last.and_then(text), text(first)) {
        return room_between_texts(&above, &below, body);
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
