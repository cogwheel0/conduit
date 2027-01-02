//! The text views of the messages drawn.

use super::*;
use crate::views::chat::typed_lines::typed_lines;

impl ChannelTimeline {
    /// The TextView state for `key`'s markdown, kept while it is drawn.
    pub(super) fn text_state(
        &mut self,
        key: &str,
        markdown: &str,
        cx: &mut Context<Self>,
    ) -> Entity<TextViewState> {
        self.text_of(key, markdown, false, cx)
    }

    /// [`Self::text_state`] of `message`'s own words: a person's keep their lines.
    pub(super) fn words_state(
        &mut self,
        key: &str,
        message: &ChannelMessageDto,
        cx: &mut Context<Self>,
    ) -> Entity<TextViewState> {
        let typed = message.sender_kind == ChannelSenderKind::User;
        self.text_of(key, &message.display, typed, cx)
    }

    fn text_of(
        &mut self,
        key: &str,
        markdown: &str,
        typed: bool,
        cx: &mut Context<Self>,
    ) -> Entity<TextViewState> {
        self.drawn.insert(key.to_string());
        if let Some((last, state)) = self.texts.get(key)
            && last == markdown
        {
            return state.clone();
        }
        let drawn = if typed {
            typed_lines(markdown)
        } else {
            markdown.into()
        };
        match self.texts.get_mut(key) {
            Some((last, state)) => {
                *last = markdown.to_string();
                state.update(cx, |s, cx| s.set_text(&drawn, cx));
                state.clone()
            }
            None => {
                let state = cx.new(|cx| TextViewState::markdown(&drawn, cx).selectable(true));
                self.texts
                    .insert(key.to_string(), (markdown.to_string(), state.clone()));
                state
            }
        }
    }

    /// Forgets the TextView states of rows long out of view.
    pub(super) fn prune(&mut self) {
        if self.texts.len() <= KEEP_TEXTS + self.drawn.len() {
            self.drawn.clear();
            return;
        }
        let drawn = std::mem::take(&mut self.drawn);
        self.texts.retain(|k, _| drawn.contains(k));
    }
}
