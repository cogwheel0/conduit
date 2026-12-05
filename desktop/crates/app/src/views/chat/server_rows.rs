//! The messages Open WebUI's server writes into a chat (a sub-agent's
//! report, a timer that fired, a message from another chat), as its web
//! client's `SubagentResultRow`, `TimerRow` and `ChatMessageRow` draw them:
//! a quiet line each, at the top of the reply or in place of the message's
//! bubble, that opens what it holds under it, with Open Thread.

use std::collections::{HashMap, HashSet};
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::views::focus::{ControlExt as _, Ring};
use conduit_protocol::{ServerWrittenKind, ServerWrittenRowDto, SubAgentOutcome};
use gpui_kit::component::text::TextViewState;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, ElementId, Entity, Role, SharedString, Window, div, px, relative};

use crate::l10n::{ActiveL10n as _, L10n};

/// Opens chat `id` (Open Thread).
pub type OpenThread = Rc<dyn Fn(String, &mut Window, &mut App)>;

/// Opens or closes row `index`.
pub type OnToggle = Rc<dyn Fn(usize, &mut Window, &mut App)>;

/// Which rows are open, and their bodies' Markdown, for one transcript row.
#[derive(Default)]
pub struct ServerRowsState {
    open: HashSet<usize>,
    bodies: HashMap<usize, (String, Entity<TextViewState>)>,
}

impl ServerRowsState {
    pub fn toggle(&mut self, index: usize) {
        if !self.open.remove(&index) {
            self.open.insert(index);
        }
    }

    /// Row `index`'s body as Markdown, made again when its text changed.
    fn body(&mut self, index: usize, text: &str, cx: &mut App) -> Entity<TextViewState> {
        match self.bodies.get(&index) {
            Some((made_from, state)) if made_from == text => state.clone(),
            _ => {
                let source = text.to_string();
                let shown = without_html(&source);
                let state = cx.new(|cx| TextViewState::markdown(&shown, cx).selectable(true));
                self.bodies.insert(index, (source, state.clone()));
                state
            }
        }
    }
}

/// What row `row`'s line says.
pub fn line_text(row: &ServerWrittenRowDto, l10n: &L10n) -> String {
    match row.kind {
        ServerWrittenKind::Subagent => {
            let how = match row.outcome {
                Some(SubAgentOutcome::Finished) => l10n.desktop_sub_agent_finished(),
                Some(SubAgentOutcome::Stopped) => l10n.desktop_sub_agent_stopped(),
                _ => l10n.desktop_sub_agent_failed(),
            };
            format!("{how} · {}", row.title)
        }
        ServerWrittenKind::Timer => format!("{} · {}", l10n.desktop_timer(), one_line(&row.body)),
        // A kind newer than this app: as a message, its title and text.
        ServerWrittenKind::Message | ServerWrittenKind::Unknown => {
            format!("{} · {}", row.title, one_line(&row.body))
        }
    }
}

/// `markdown` with its HTML shown as text, as the web draws these rows
/// (`allowHtml={false}`): each `<` outside code is escaped, except an
/// autolink's (`<https://…>`).
fn without_html(markdown: &str) -> String {
    let mut out = String::with_capacity(markdown.len() + 8);
    let mut fence: Option<String> = None;
    for line in markdown.split_inclusive('\n') {
        let trimmed = line.trim_start_matches(' ');
        let marker: String = trimmed
            .chars()
            .take_while(|c| *c == '`' || *c == '~')
            .collect();
        let is_fence = line.len() - trimmed.len() <= 3
            && marker.len() >= 3
            && marker
                .chars()
                .all(|c| c == marker.chars().next().unwrap_or('`'));
        match &fence {
            Some(open) => {
                if is_fence && marker.starts_with(open.as_str()) {
                    fence = None;
                }
                out.push_str(line);
                continue;
            }
            None if is_fence => {
                fence = Some(marker);
                out.push_str(line);
                continue;
            }
            None => {}
        }
        let mut rest = line;
        while let Some(at) = rest.find(['`', '<']) {
            out.push_str(&rest[..at]);
            rest = &rest[at..];
            if rest.starts_with('`') {
                // A code span: through its closing run of as many backticks.
                let run = rest.len() - rest.trim_start_matches('`').len();
                let ticks = &rest[..run];
                match rest[run..].find(ticks) {
                    Some(end) => {
                        let span = run + end + run;
                        out.push_str(&rest[..span]);
                        rest = &rest[span..];
                    }
                    None => {
                        out.push_str(ticks);
                        rest = &rest[run..];
                    }
                }
            } else {
                if !is_autolink(rest) {
                    out.push('\\');
                }
                out.push('<');
                rest = &rest[1..];
            }
        }
        out.push_str(rest);
    }
    out
}

/// Whether `text` (from its `<`) opens an autolink, `<scheme:…>`.
fn is_autolink(text: &str) -> bool {
    let Some(end) = text.find('>') else {
        return false;
    };
    let inner = &text[1..end];
    let Some((scheme, rest)) = inner.split_once(':') else {
        return false;
    };
    (2..=32).contains(&scheme.len())
        && scheme.starts_with(|c: char| c.is_ascii_alphabetic())
        && scheme
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '.' | '-'))
        && !rest.is_empty()
        && !inner.contains(char::is_whitespace)
}

fn one_line(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// The rows of transcript row `key`, each open while `state` has it open.
/// `on_toggle` opens or closes one; `open_thread`, when the chat offers it,
/// opens a row's chat.
pub fn draw(
    key: &str,
    rows: &[ServerWrittenRowDto],
    state: &mut ServerRowsState,
    on_toggle: OnToggle,
    open_thread: Option<OpenThread>,
    window: &mut Window,
    cx: &mut App,
) -> AnyElement {
    let l10n = &cx.l10n().clone();
    let t = cx.conduit().clone();
    let r = t.roles;
    let m = t.metrics;
    let mut column = div().w_full().min_w_0().flex().flex_col().items_start();
    for (index, row) in rows.iter().enumerate() {
        let open = state.open.contains(&index);
        let words: SharedString = line_text(row, l10n).into();
        let toggle = on_toggle.clone();
        let selector = format!("server-row-{key}-{index}");
        let line = div()
            .id(ElementId::Name(selector.clone().into()))
            .debug_selector(move || selector)
            .role(Role::Button)
            .aria_label(words.clone())
            .aria_expanded(open)
            .max_w_full()
            .min_w_0()
            .flex()
            .items_center()
            .gap(px(6.))
            .py(px(2.))
            .text_size(px(m.small))
            .text_color(r.text_subtle)
            .cursor_pointer()
            .hover(|s| s.text_color(r.text))
            .child(div().min_w_0().truncate().child(words))
            .when(!row.duration.is_empty(), |d| {
                d.child(
                    div()
                        .flex_none()
                        .text_size(px(m.caption))
                        .child(SharedString::from(row.duration.clone())),
                )
            })
            .child(
                icon(
                    if open {
                        IconName::ChevronDown
                    } else {
                        IconName::ChevronRight
                    },
                    11.,
                    r.text_subtle,
                )
                .flex_none(),
            )
            .on_click(move |_, window, cx| toggle(index, window, cx))
            .keyboard_control(Ring::Outset(3.), window, cx);
        column = column.child(line);
        if !open {
            continue;
        }
        let body = match row.kind {
            // A prompt as the model wrote it, as the web shows it.
            ServerWrittenKind::Timer => div()
                .text_size(px(m.small))
                .line_height(relative(1.5))
                .child(SharedString::from(row.body.clone()))
                .into_any_element(),
            _ => div()
                .text_size(px(m.small))
                .child(super::markdown::chat_text(
                    &state.body(index, &row.body, cx),
                    SharedString::from(format!("server-row-text-{key}-{index}")),
                ))
                .into_any_element(),
        };
        let thread = open_thread
            .clone()
            .filter(|_| row.kind != ServerWrittenKind::Timer && !row.chat_id.is_empty())
            .map(|open_thread| {
                let chat_id = row.chat_id.clone();
                let words: SharedString = l10n.desktop_open_thread().into();
                div()
                    .id(ElementId::Name(
                        format!("server-row-thread-{key}-{index}").into(),
                    ))
                    .role(Role::Link)
                    .aria_label(words.clone())
                    .mt(px(4.))
                    .text_size(px(m.caption))
                    .text_color(r.text_subtle)
                    .cursor_pointer()
                    .hover(|s| s.text_color(r.text))
                    .child(words)
                    .on_click(move |_, window, cx| open_thread(chat_id.clone(), window, cx))
                    .keyboard_control(Ring::Outset(3.), window, cx)
            });
        column = column.child(
            div()
                .id(ElementId::Name(
                    format!("server-row-body-{key}-{index}").into(),
                ))
                .w_full()
                .my(px(4.))
                .pl(px(10.))
                .border_l_1()
                .border_color(r.border)
                .text_color(r.text_subtle)
                .child(body)
                // As wide as its words: a click beside it opens nothing.
                .children(thread.map(|link| div().flex().child(link))),
        );
    }
    column.into_any_element()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(kind: ServerWrittenKind, outcome: Option<SubAgentOutcome>) -> ServerWrittenRowDto {
        ServerWrittenRowDto {
            kind,
            outcome,
            title: "Count markers".into(),
            duration: "12.3s".into(),
            body: "There are\n12 markers.".into(),
            chat_id: "chat-sub".into(),
        }
    }

    #[test]
    fn a_body_shows_its_html_as_text_and_keeps_code_and_links() {
        for (markdown, shown) in [
            ("The feed <b>stopped</b>.", "The feed \\<b>stopped\\</b>."),
            ("Use `<br>` here.", "Use `<br>` here."),
            ("``a ` <b>`` and <i>", "``a ` <b>`` and \\<i>"),
            (
                "```html\n<div>x</div>\n```\n<p>",
                "```html\n<div>x</div>\n```\n\\<p>",
            ),
            (
                "See <https://example.com/a>.",
                "See <https://example.com/a>.",
            ),
            ("2 < 3 and <x y>", "2 \\< 3 and \\<x y>"),
        ] {
            assert_eq!(without_html(markdown), shown, "{markdown}");
        }
    }

    #[test]
    fn each_line_says_what_the_web_says() {
        let l10n = L10n::new("en");
        use ServerWrittenKind::*;
        use SubAgentOutcome::*;
        for (kind, outcome, says) in [
            (
                Subagent,
                Some(Finished),
                "Sub-agent finished · Count markers",
            ),
            (Subagent, Some(Stopped), "Sub-agent stopped · Count markers"),
            (Subagent, Some(Failed), "Sub-agent failed · Count markers"),
            (Timer, None, "Timer · There are 12 markers."),
            (Message, None, "Count markers · There are 12 markers."),
        ] {
            assert_eq!(line_text(&row(kind, outcome), &l10n), says);
        }
    }
}
