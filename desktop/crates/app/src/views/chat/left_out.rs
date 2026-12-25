//! The status line on earlier attachments that an answer's request left out.

use conduit_protocol::MessageBlockDto;

/// Whether a status block is that line (`kAttachmentsLeftOutAction`), which is
/// shown whole.
pub(super) fn says_left_out(block: &MessageBlockDto) -> bool {
    let last = block.statuses.as_ref().and_then(|s| s.last());
    last.is_some_and(|s| s.action.as_deref() == Some("attachments_left_out"))
}
