//! What a sidebar row is called (moved whole from `sidebar.rs`).

use super::RowState;
use crate::views::model::ChatRow;

/// What VoiceOver hears for chat row `chat` drawn in `state`: what the
/// row shows (its title, its time or date, "Pinned"), then its note, its
/// Unread mark or what its answer is doing. All in the name, which
/// VoiceOver reads with hints off too.
pub fn chat_row_label(chat: &ChatRow, state: RowState) -> String {
    let mut label = chat.title.to_string();
    if !chat.time_spoken.is_empty() {
        label.push_str(", ");
        label.push_str(&chat.time_spoken);
    }
    if chat.pinned {
        label.push_str(", ");
        label.push_str(chat.pinned_spoken.as_ref().map_or("Pinned", |s| s.as_ref()));
    }
    if let Some(note) = &chat.note {
        label.push_str(", ");
        label.push_str(note);
    }
    if chat.waiting {
        label.push_str(", ");
        label.push_str(
            chat.waiting_spoken
                .as_ref()
                .map_or("needs your answer", |s| s.as_ref()),
        );
        return label;
    }
    if chat.unread && !chat.streaming && !state.selected {
        label.push_str(", ");
        label.push_str(chat.unread_spoken.as_ref().map_or("unread", |s| s.as_ref()));
    }
    if chat.streaming {
        label.push_str(", ");
        label.push_str(
            chat.status
                .as_ref()
                .map_or("writing an answer", |s| s.as_ref()),
        );
    }
    label
}
