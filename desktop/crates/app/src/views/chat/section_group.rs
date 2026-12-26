//! Reasoning, tool calls and code runs with nothing between them, as one group
//! (`MessageBlockDto.group`): one line that opens to them, as the phones draw it.

use conduit_components::assets::IconName;
use conduit_components::theme::ConduitTheme;
use conduit_protocol::{MessageBlockDto, MessageBlockKind, SectionGroupDto, ToolCallDto};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, Context, Window, div, px};

use super::blocks::{
    ACTIVITY_GAP, Run, code_title, is_tool_id, reasoning_title, tool_display_name, tool_embed_id,
    tool_title,
};
use super::rows::AssistantRow;
use crate::l10n::{ActiveL10n as _, L10n};

/// A block with its number in the answer and among its kind
/// ([`super::blocks::block_numbers`]).
pub(super) type Numbered<'a> = (&'a MessageBlockDto, (usize, usize));

/// `blocks` in order, those next to each other that carry the same group
/// together.
pub(super) fn runs<'a>(blocks: &'a [MessageBlockDto]) -> Vec<Vec<Numbered<'a>>> {
    let id = |b: &MessageBlockDto| b.group.as_ref().map(|g| g.id.clone());
    let mut runs: Vec<Vec<Numbered>> = vec![];
    for numbered in blocks.iter().zip(super::blocks::block_numbers(blocks)) {
        let group = id(numbered.0);
        match runs.last_mut() {
            Some(run) if group.is_some() && id(run[0].0) == group => run.push(numbered),
            _ => runs.push(vec![numbered]),
        }
    }
    runs
}

/// What `run` shows as its header ([`super::blocks::block_header`]): a group's
/// is its line.
pub(super) fn header(run: &[Numbered], l10n: &L10n, t: &ConduitTheme) -> Option<String> {
    let (first, _) = run[0];
    match &first.group {
        Some(group) => {
            let blocks: Vec<&MessageBlockDto> = run.iter().map(|(block, _)| *block).collect();
            Some(title(group, &blocks, l10n))
        }
        None => super::blocks::block_header(first, l10n, t),
    }
}

/// What the group's line says: the section still running by its own title, else
/// what was done in all.
fn title(group: &SectionGroupDto, blocks: &[&MessageBlockDto], l10n: &L10n) -> String {
    let running = group.step.and_then(|step| {
        let sections = blocks.iter().flat_map(|b| match b.kind {
            MessageBlockKind::ToolCalls => b
                .calls
                .iter()
                .flatten()
                .map(|call| tool_title(call, l10n))
                .collect(),
            MessageBlockKind::Reasoning => vec![reasoning_title(b, l10n)],
            _ => vec![code_title(b, l10n)],
        });
        sections.into_iter().nth(usize::try_from(step).ok()?)
    });
    running.unwrap_or_else(|| summary(group, l10n))
}

fn summary(group: &SectionGroupDto, l10n: &L10n) -> String {
    // The tools as this app's own lines name them.
    let tools = group.tools.iter().map(|tool| {
        let name = match tool.name.trim() {
            "" => l10n.markdown_details_group_unnamed_tool(),
            raw if is_tool_id(raw) => tool_display_name(raw),
            raw => raw.to_string(),
        };
        match tool.count {
            0 | 1 => name,
            count => format!("{name} ({count})"),
        }
    });
    let mut parts: Vec<String> = tools.collect();
    for (count, words) in [
        (
            group.analyses,
            L10n::markdown_details_group_analyses as fn(&L10n, i64) -> String,
        ),
        (group.failed, L10n::markdown_details_group_failed),
        (group.denied, L10n::markdown_details_group_denied),
    ] {
        if count > 0 {
            parts.push(words(l10n, count));
        }
    }
    match parts.is_empty() {
        true => l10n.thoughts(),
        false => l10n.markdown_details_group_complete_title(&parts.join(", ")),
    }
}

impl AssistantRow {
    /// The group `run` carries. Closed, it still shows the calls that wait on
    /// the person, and always what its calls show (a page, an MCP App).
    pub(super) fn section_group(
        &mut self,
        group: &SectionGroupDto,
        run: &[Numbered],
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        use conduit_components::ActiveConduitTheme as _;
        let l10n = cx.l10n().clone();
        let t = cx.conduit().clone();
        let x = format!("g{}", group.id);
        let expanded = self.shows(&x, cx);
        let lines: Vec<AnyElement> = run
            .iter()
            .filter(|_| expanded)
            .filter_map(|(block, (i, n))| self.render_block(*i, *n, block, window, cx))
            .collect();
        let waiting: Vec<AnyElement> = calls(run)
            .filter(|(_, _, call)| call.waiting && !expanded)
            .map(|(i, j, call)| self.tool_call(i, j, call, &l10n, &t, cx))
            .collect();
        let embeds: Vec<AnyElement> = run
            .iter()
            .filter_map(|(block, (i, _))| self.tool_embeds(*i, block, cx))
            .collect();
        let blocks: Vec<&MessageBlockDto> = run.iter().map(|(block, _)| *block).collect();
        let glyph = match group.tools.is_empty() && group.analyses == 0 {
            true => IconName::Sparkles,
            false => IconName::Wrench,
        };
        let state = match group.step {
            Some(_) => Run::Running,
            None => Run::Done,
        };
        let body = div()
            .flex()
            .flex_col()
            .gap(px(ACTIVITY_GAP))
            .children(lines)
            .into_any_element();
        div()
            .flex()
            .flex_col()
            .gap(px(ACTIVITY_GAP))
            .child(self.card(
                format!("group-{}-{}", self.item.key, group.id),
                x,
                glyph,
                title(group, &blocks, &l10n),
                None,
                state,
                expanded,
                Some(body),
                &t,
                cx,
            ))
            .children(waiting)
            .children(embeds)
            .into_any_element()
    }

    /// What block `i`'s finished calls showed (HTML, a page, an MCP App), as
    /// the phone shows it even with the group closed.
    pub(super) fn tool_embeds(
        &mut self,
        i: usize,
        block: &MessageBlockDto,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let calls = block.calls.iter().flatten().enumerate();
        let embeds: Vec<AnyElement> = calls
            .filter(|(_, call)| call.done && !call.pending)
            .flat_map(|(j, call)| {
                let shown = call.shown_embeds.iter().enumerate();
                shown.map(move |(k, embed)| (tool_embed_id(i, j, k), embed))
            })
            .map(|(id, embed)| self.embed_view(&id, embed, true, cx).into_any_element())
            .collect();
        (!embeds.is_empty()).then(|| {
            div()
                .pt(px(4.))
                .flex()
                .flex_col()
                .gap(px(8.))
                .children(embeds)
                .into_any_element()
        })
    }
}

/// The calls of `run`, each with its block's number and its place in it.
fn calls<'a>(run: &'a [Numbered<'a>]) -> impl Iterator<Item = (usize, usize, &'a ToolCallDto)> {
    run.iter().flat_map(|(block, (i, _))| {
        let calls = block.calls.iter().flatten().enumerate();
        calls.map(move |(j, call)| (*i, j, call))
    })
}

#[cfg(test)]
mod tests;
