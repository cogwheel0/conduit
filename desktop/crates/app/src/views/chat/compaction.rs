//! "Context compacted" in the transcript, on the message Open WebUI stored a
//! compaction's summary on (its `contextSummary`), as the web client's
//! `ContextCompactionLabel` draws it: a quiet line that opens the summary
//! under it, and closes it again. The summary is the model's own words,
//! drawn as plain text in a box that scrolls past ~320 pt.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::views::focus::{ControlExt as _, Ring};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, ElementId, Role, SharedString, Window, div, px, relative};

use crate::l10n::L10n;

/// Opens or closes the summary.
pub type OnToggle = Rc<dyn Fn(&mut Window, &mut App)>;

/// The label for message `key`, and under it the summary while `open`.
pub fn label(
    key: &str,
    summary: &str,
    open: bool,
    on_toggle: OnToggle,
    l10n: &L10n,
    window: &mut Window,
    cx: &mut App,
) -> AnyElement {
    let t = cx.conduit().clone();
    let r = t.roles;
    let m = t.metrics;
    let title: SharedString = l10n.desktop_context_compacted().into();
    let line = div()
        .id(ElementId::Name(format!("compaction-{key}").into()))
        .role(Role::Button)
        .aria_label(title.clone())
        .aria_expanded(open)
        .flex()
        .items_center()
        .gap(px(4.))
        .text_size(px(m.small))
        .text_color(r.text_subtle)
        .cursor_pointer()
        .hover(|s| s.text_color(r.text))
        .child(icon(
            if open {
                IconName::ChevronDown
            } else {
                IconName::ChevronRight
            },
            11.,
            r.text_subtle,
        ))
        .child(title)
        .on_click(move |_, window, cx| on_toggle(window, cx))
        .keyboard_control(Ring::Outset(3.), window, cx);
    div()
        .w_full()
        .flex()
        .flex_col()
        .items_start()
        .gap(px(4.))
        .child(line)
        .when(open, |d| {
            d.child(
                div()
                    .id(ElementId::Name(format!("compaction-summary-{key}").into()))
                    .w_full()
                    .max_h(px(320.))
                    .overflow_y_scroll()
                    .text_size(px(m.small))
                    .line_height(relative(1.5))
                    .text_color(r.text_subtle)
                    .child(SharedString::from(summary.to_string())),
            )
        })
        .into_any_element()
}

/// Where a compaction inside an answer stands (Open WebUI's
/// `open_webui:context_compaction` item).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stage {
    Running,
    Failed,
    Done,
}

impl Stage {
    /// What the line says, and what a screen reader hears, at this stage.
    pub fn words(self, l10n: &L10n) -> String {
        match self {
            Stage::Running => l10n.desktop_compacting_context(),
            Stage::Failed => l10n.desktop_context_compaction_failed(),
            Stage::Done => l10n.desktop_context_compacted(),
        }
    }
}

/// A compaction inside an answer that has no summary to open: the same
/// quiet line as [`label`], with a spinner while it runs, as the web
/// client's `ContextCompactionLabel` draws it.
pub fn stage_line(key: &str, stage: Stage, l10n: &L10n, cx: &App) -> AnyElement {
    let t = cx.conduit().clone();
    let r = t.roles;
    let m = t.metrics;
    let words: SharedString = stage.words(l10n).into();
    div()
        .id(ElementId::Name(format!("compaction-{key}").into()))
        .role(Role::Status)
        .aria_label(words.clone())
        .flex()
        .items_center()
        .gap(px(4.))
        .text_size(px(m.small))
        .text_color(r.text_subtle)
        .when(stage == Stage::Running, |d| {
            d.child(super::blocks::spinner(
                ElementId::Name(format!("compaction-spin-{key}").into()),
                11.,
                r.text_subtle,
            ))
        })
        .child(words)
        .into_any_element()
}
