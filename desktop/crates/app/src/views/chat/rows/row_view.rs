//! What a row answers for its answer or its question.

use super::*;

impl RowView {
    /// What an answer row's `[n]` cite, as it draws them.
    pub fn sources(&self, cx: &App) -> Option<Vec<ChatSourceDto>> {
        match self {
            Self::Assistant(row) => Some(row.read(cx).item().sources.clone()),
            Self::User(_) => None,
        }
    }

    /// The rich content views an answer row holds (for the E2E pass).
    pub fn embeds(&self, cx: &App) -> Vec<Entity<super::super::embed::EmbedView>> {
        match self {
            Self::Assistant(row) => row.read(cx).embeds.values().cloned().collect(),
            Self::User(_) => vec![],
        }
    }

    pub fn new(host: RowHost, item: RowItem, flags: RowFlags, cx: &mut App) -> Self {
        match item.role {
            MessageRole::Assistant => {
                Self::Assistant(cx.new(|_| AssistantRow::new(host, item, flags)))
            }
            MessageRole::User => Self::User(cx.new(|_| UserRow::new(host, item, flags))),
        }
    }

    /// All of an answer's text is out, as last drawn.
    pub fn text_out(&self, cx: &App) -> bool {
        match self {
            Self::Assistant(row) => row.read(cx).text_out(cx),
            Self::User(_) => true,
        }
    }

    /// The room an answer's suggestions take under it as last laid out.
    pub fn suggestions_height(&self, cx: &App) -> gpui_kit::Pixels {
        match self {
            Self::Assistant(row) => row.read(cx).suggestions_height(),
            Self::User(_) => px(0.),
        }
    }

    /// An answer that asks something a button can answer.
    pub fn asks(&self, cx: &App) -> bool {
        matches!(self, Self::Assistant(row) if row.read(cx).asks())
    }

    /// Something is ticked in an answer that was not sent.
    pub fn has_ticks(&self, cx: &App) -> bool {
        matches!(self, Self::Assistant(row) if row.read(cx).has_ticks())
    }

    /// Updates the row; false when it is the wrong kind for `item`.
    pub fn set(&self, item: RowItem, flags: RowFlags, cx: &mut App) -> bool {
        match (self, item.role) {
            (Self::Assistant(e), MessageRole::Assistant) => {
                e.update(cx, |r, cx| r.set(item, flags, cx));
                true
            }
            (Self::User(e), MessageRole::User) => {
                e.update(cx, |r, cx| r.set(item, flags, cx));
                true
            }
            _ => false,
        }
    }

    /// Whether keyboard focus is on one of the row's buttons.
    pub fn has_focus(&self, window: &Window, cx: &App) -> bool {
        let handle = match self {
            Self::Assistant(e) => e.read(cx).actions_focus.clone(),
            Self::User(e) => e.read(cx).actions_focus.clone(),
        };
        handle.is_some_and(|h| h.contains_focused(window, cx))
    }

    /// The row's own focus scope (not a stop), once drawn.
    pub fn row_focus(&self, cx: &App) -> Option<gpui_kit::FocusHandle> {
        match self {
            Self::Assistant(e) => e.read(cx).row_focus.clone(),
            Self::User(e) => e.read(cx).row_focus.clone(),
        }
    }

    /// Whether focus is anywhere in the row (its actions, suggestions, a
    /// disclosure, Retry…).
    pub fn contains_focus(&self, window: &Window, cx: &App) -> bool {
        let handle = match self {
            Self::Assistant(e) => e.read(cx).row_focus.clone(),
            Self::User(e) => e.read(cx).row_focus.clone(),
        };
        handle.is_some_and(|h| h.contains_focused(window, cx))
    }

    /// The action row's focus scope, once drawn.
    #[cfg(test)]
    pub fn actions_focus(&self, cx: &App) -> Option<gpui_kit::FocusHandle> {
        match self {
            Self::Assistant(e) => e.read(cx).actions_focus.clone(),
            Self::User(e) => e.read(cx).actions_focus.clone(),
        }
    }

    pub fn element(&self) -> AnyElement {
        match self {
            Self::Assistant(e) => e.clone().into_any_element(),
            Self::User(e) => e.clone().into_any_element(),
        }
    }

    /// The room the row keeps above and below its message (see
    /// [`rhythm`]).
    pub fn padding(&self) -> (f32, f32) {
        match self {
            Self::Assistant(_) => (rhythm::ANSWER_TOP, 0.),
            Self::User(_) => (rhythm::QUESTION_TOP, rhythm::QUESTION_BOTTOM),
        }
    }
}
