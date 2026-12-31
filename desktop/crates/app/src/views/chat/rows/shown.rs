//! Whether an answer's row still waits, and whether its suggestions show.

use conduit_protocol::MessageBlockKind;

use super::{RowFlags, RowItem};
use crate::stores::chat::shows;

/// Whether an answer of these `blocks` draws nothing yet, so its row says
/// that it waits (the core's `assistantShowsThinkingLabel`): a text counts
/// once words of it are released, `released` bytes of the `n`th
/// ([`crate::views::chat::pace::Pace`]; all of it without one).
pub(super) fn nothing_to_show(
    blocks: &[conduit_protocol::MessageBlockDto],
    released: impl Fn(usize) -> Option<usize>,
) -> bool {
    let mut texts = 0;
    !blocks.iter().any(|b| {
        if b.kind != MessageBlockKind::Text {
            return shows(b);
        }
        texts += 1;
        let md = b.markdown.as_deref().unwrap_or_default();
        let shown = released(texts - 1).unwrap_or(md.len());
        md.get(..shown.min(md.len()))
            .is_some_and(|s| !s.trim().is_empty())
    })
}

/// Whether the suggestions of `item` show (the core's
/// `assistantFollowUpsView`): under the last answer, once it is finished and
/// its footer is up. No room is made where none are offered.
pub(super) fn offers_follow_ups(item: &RowItem, footer_up: bool) -> bool {
    item.last_answer && !item.streaming && footer_up
}

/// The suggestions `item` stored, where the chat takes a message.
pub(super) fn follow_ups_of(item: &RowItem, flags: &RowFlags) -> Option<Vec<String>> {
    let block = |b: &&conduit_protocol::MessageBlockDto| b.kind == MessageBlockKind::FollowUps;
    let stored = item.blocks.iter().find(block)?.follow_ups.clone()?;
    (flags.can_follow_up && !stored.is_empty()).then_some(stored)
}
