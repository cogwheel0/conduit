//! An answer's visualizations, in its row.

use std::collections::HashMap;

use conduit_components::theme::ConduitTheme;
use conduit_protocol::{MessageBlockDto, ToolCallDto};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, Context, Entity, div, px};

use super::VisualizationView;
use crate::l10n::L10n;
use crate::stores::chat::RowItem;
use crate::views::chat::blocks::ACTIVITY_GAP;
use crate::views::chat::inline_web::InlineWebView;
use crate::views::chat::rows::AssistantRow;

/// A row's drawings by their calls, kept while the row is.
#[derive(Default)]
pub struct Drawings(HashMap<String, Entity<VisualizationView>>);

impl Drawings {
    /// Lets those go that `item` has no more, once no old answer fades.
    pub fn keep(&mut self, item: &RowItem, fades: bool) {
        self.0.retain(|id, _| {
            fades
                || item
                    .blocks
                    .iter()
                    .flat_map(|block| block.calls.iter().flatten())
                    .any(|call| call.visualization.is_some() && call.id == *id)
        });
    }

    #[cfg(test)]
    pub fn all(&self) -> Vec<Entity<VisualizationView>> {
        self.0.values().cloned().collect()
    }
}

/// Whether `block` draws a visualization, rather than a line for each call.
pub fn drawn_in(block: &MessageBlockDto) -> bool {
    InlineWebView::HELD
        && block
            .calls
            .iter()
            .flatten()
            .any(|call| call.visualization.is_some())
}

impl AssistantRow {
    /// Whether this answer takes a message its page asks to send, once nothing
    /// is being answered.
    pub(in crate::views::chat) fn takes_message(&self) -> bool {
        self.flags.can_follow_up && !self.item.streaming && !self.item.stale
    }

    /// Call `j` of block `i`: what it drew, with its own line above it where
    /// that has something to say, or just the line.
    pub(in crate::views::chat) fn call(
        &mut self,
        i: usize,
        j: usize,
        call: &ToolCallDto,
        l10n: &L10n,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let Some(shown) = call.visualization.as_ref().filter(|_| InlineWebView::HELD) else {
            return self.tool_call(i, j, call, l10n, t, cx);
        };
        let host = self.host.clone();
        let id = format!("{}-{}", self.item.key, call.id);
        let view = self
            .drawings
            .0
            .entry(call.id.clone())
            .or_insert_with(|| cx.new(|_| VisualizationView::new(id, host, shown.clone())))
            .clone();
        let running = self.host.store.upgrade();
        let running = running.is_some_and(|store| store.read(cx).is_streaming());
        let can_send = self.takes_message() && !running;
        let done = call.done || !self.item.streaming;
        view.update(cx, |v, cx| v.set(shown, done, can_send, cx));
        let line = view.read(cx).needs_tool_row();
        let line = line.then(|| self.tool_call(i, j, call, l10n, t, cx));
        div()
            .flex()
            .flex_col()
            .gap(px(ACTIVITY_GAP))
            .children(line)
            .child(view)
            .into_any_element()
    }
}
