//! What the lead column of a chat's row shows.

use gpui_kit::AnyElement;
use gpui_kit::prelude::*;

use super::RowState;
use crate::assets::{IconName, icon};
use crate::theme::ConduitTheme;
use crate::views::model::ChatRow;

/// What a chat row's lead column holds.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RowMark {
    /// Selection mode's checkbox (ticked or not).
    Check(bool),
    /// It waits for the user's answer: a hand.
    Waiting,
    /// An answer being written, or a Hermes session at work.
    Working,
    /// Unread: a 7 pt dot, the title semibold.
    Unread,
    Pinned,
    None,
}

/// The mark chat `chat` shows in `state`.
pub fn row_mark(chat: &ChatRow, state: RowState) -> RowMark {
    if let Some(on) = state.checked {
        RowMark::Check(on)
    } else if chat.waiting {
        RowMark::Waiting
    } else if chat.streaming || chat.working {
        RowMark::Working
    } else if chat.shows_unread(state.selected) {
        RowMark::Unread
    } else if chat.pinned {
        RowMark::Pinned
    } else {
        RowMark::None
    }
}

/// The hand of a row that waits for the user's answer.
pub(super) fn waiting_hand(t: &ConduitTheme) -> AnyElement {
    icon(IconName::Hand, 11., t.roles.warning).into_any_element()
}
