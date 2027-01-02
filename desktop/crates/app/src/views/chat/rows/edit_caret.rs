//! The cursor in the field of a message being edited. The field is made anew as a refused send
//! opens it again, and as its chat is: where the cursor was is kept in the chat's store, beside
//! the words.

use gpui_kit::component::input::TextareaState;
use gpui_kit::{App, Context, Entity, Subscription, Window};

use super::UserRow;
use crate::stores::chat::EditCaret;

/// Fills the field with `text`, its cursor or selection as in `caret`; without one the cursor
/// is at the text's start.
pub(super) fn fill(
    field: &mut TextareaState,
    text: String,
    caret: Option<EditCaret>,
    window: &mut Window,
    cx: &mut Context<TextareaState>,
) {
    field.set_value(text, window, cx);
    if let Some(EditCaret { range, reversed }) = caret {
        field.set_selected_range_with_direction(range, reversed, cx);
    }
}

/// Gives the field, made as its row is drawn, the keyboard after this frame: what has it may
/// be drawn already, and only one thing in a frame can.
pub(super) fn take_keyboard<R: 'static>(
    field: &Entity<TextareaState>,
    window: &mut Window,
    cx: &mut Context<R>,
) {
    let field = field.downgrade();
    cx.defer_in(window, move |_, window, cx| {
        let _ = field.update(cx, |s, cx| s.focus(window, cx));
    });
}

/// Tells `keep` where the cursor is as it moves.
pub(super) fn follow<R: 'static>(
    field: &Entity<TextareaState>,
    cx: &mut Context<R>,
    keep: impl Fn(&R, EditCaret, &mut Context<R>) + 'static,
) -> Subscription {
    cx.observe(field, move |row, field, cx| {
        let field = field.read(cx);
        let caret = EditCaret {
            range: field.selected_range(),
            reversed: field.is_selection_reversed(),
        };
        keep(row, caret, cx)
    })
}

impl UserRow {
    /// What Edit's field starts with. An edit the chat kept (this row was made again, the chat
    /// was opened again, or its send was refused) comes back as it was; a new one has the
    /// message's words, the cursor at their end.
    pub(super) fn words_to_edit(&self, key: &str, cx: &App) -> (String, Option<EditCaret>) {
        let kept = self.host.store.upgrade().and_then(|s| {
            let s = s.read(cx);
            let words = s.kept_question_edit(key)?.to_string();
            Some((words, s.question_caret(key).cloned()))
        });
        let (text, caret) = kept.unwrap_or_else(|| (self.item.text.clone(), None));
        let end = || EditCaret {
            range: text.len()..text.len(),
            reversed: false,
        };
        let caret = caret.unwrap_or_else(end);
        (text, Some(caret))
    }
}
