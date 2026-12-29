//! What an MCP item may take with it: the core's byte limits
//! (`direct_mcp_content/insertion.json`), and the form for a prompt's
//! arguments, as the phone's sheet asks for them.

use std::collections::{BTreeMap, HashMap};
use std::ops::Range;

use conduit_protocol::McpPromptArgument;
use gpui_kit::Focusable as _;
use gpui_kit::component::input::InputState;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Context, Entity, FocusHandle, Role, SharedString, Window, div, px,
};

use super::{ChatComposer, McpItem};
use crate::l10n::L10n;
use crate::views::forms;

/// `kDirectMcpMaxInsertionBytes`, in UTF-8.
pub(crate) const MAX_INSERTION: usize = 256 * 1024;
/// `kDirectMcpMaxPromptArgumentValueBytes`, in UTF-8.
pub(crate) const MAX_ARGUMENT: usize = 16 * 1024;

/// Whether `text` may hold `content` in place of `selected`, a range of its
/// bytes (`directMcpInsertionFitsComposer`).
pub(crate) fn fits(text: &str, selected: Range<usize>, content: &str) -> bool {
    text.len() - selected.len() + content.len() <= MAX_INSERTION
}

/// `directMcpInsertionTooLarge`.
pub(crate) fn too_large(text: &str) -> bool {
    text.len() > MAX_INSERTION
}

/// `directMcpArgumentValueTooLarge`.
pub(crate) fn argument_too_large(value: &str) -> bool {
    value.len() > MAX_ARGUMENT
}

/// The arguments of the prompt chosen, as they are typed.
pub struct ArgumentsForm {
    pub item: McpItem,
    title: String,
    pub fields: Vec<(McpPromptArgument, Entity<InputState>)>,
    /// What is wrong with a value, by argument, since Continue.
    pub problems: HashMap<String, String>,
}

impl ArgumentsForm {
    pub fn new(
        item: McpItem,
        title: String,
        arguments: Vec<McpPromptArgument>,
        window: &mut Window,
        cx: &mut Context<ChatComposer>,
    ) -> Self {
        let fields: Vec<_> = arguments
            .into_iter()
            .map(|a| {
                let state = forms::input(a.description.clone(), false, window, cx);
                (a, state)
            })
            .collect();
        if let Some((_, first)) = fields.first() {
            first.update(cx, |s, cx| s.focus(window, cx));
        }
        Self {
            item,
            title,
            fields,
            problems: HashMap::new(),
        }
    }

    /// The field that has the keys.
    pub fn focused(&self, window: &Window, cx: &App) -> Option<(&Entity<InputState>, FocusHandle)> {
        self.fields.iter().find_map(|(_, state)| {
            let focus = state.read(cx).focus_handle(cx);
            focus.is_focused(window).then_some((state, focus))
        })
    }

    /// The values to send, those left empty left out; none while one doesn't
    /// pass, which is said under it and gets the focus.
    pub fn take(
        &mut self,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut App,
    ) -> Option<BTreeMap<String, String>> {
        self.problems.clear();
        let mut values = BTreeMap::new();
        let mut wrong = None;
        for (argument, state) in &self.fields {
            let value = forms::raw(state, cx);
            let problem = if argument.required && value.trim().is_empty() {
                Some(l10n.required_field_helper())
            } else if argument_too_large(&value) {
                Some(l10n.direct_mcp_content_too_large())
            } else {
                None
            };
            if let Some(problem) = problem {
                self.problems.insert(argument.name.clone(), problem);
                wrong = wrong.or(Some(state.clone()));
            } else if !value.is_empty() {
                values.insert(argument.name.clone(), value);
            }
        }
        match wrong {
            Some(state) => {
                forms::focus_invalid(&state, window, cx);
                None
            }
            None => Some(values),
        }
    }

    pub fn view(&self, locked: bool, window: &Window, cx: &App) -> AnyElement {
        let rows = self
            .fields
            .iter()
            .map(|(argument, state)| {
                let label = match argument.required {
                    true => format!("{} *", argument.label),
                    false => argument.label.clone(),
                };
                let problem = self.problems.get(&argument.name).cloned();
                forms::field_locked(
                    label,
                    state,
                    None,
                    problem.map(SharedString::from),
                    locked,
                    window,
                    cx,
                )
                .into_any_element()
            })
            .collect();
        div()
            .id("mcp-arguments")
            .role(Role::Group)
            .aria_label(SharedString::from(self.title.clone()))
            .max_h(px(280.))
            .overflow_y_scroll()
            .child(forms::form_group(rows, cx))
            .into_any_element()
    }
}
