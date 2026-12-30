//! The messages Open WebUI's server writes into a chat (a sub-agent's
//! report, a timer that fired, a message from another chat, a command's
//! result), as its web client's `SubagentResultRow`, `TimerRow`,
//! `ChatMessageRow` and `ProcessResultRow` draw them: a quiet line each, at
//! the top of the reply or in place of the message's bubble, that opens what
//! it holds under it.

use std::collections::{HashMap, HashSet};
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::theme::mono_font;
use conduit_components::views::focus::{ControlExt as _, Ring};
use conduit_protocol::{ServerWrittenKind, ServerWrittenRowDto, SubAgentOutcome};
use gpui_kit::component::text::TextViewState;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Context, Div, ElementId, Entity, Role, SharedString, Stateful, Window, div,
    px, relative,
};

use super::rows::RowSink;
use crate::l10n::{ActiveL10n as _, L10n};

/// Opens or closes row `index`.
pub type OnToggle = Rc<dyn Fn(usize, &mut Window, &mut App)>;

/// Opens a chat by its id: an opened sub-agent report's Thread.
pub type OnOpenChat = Rc<dyn Fn(String, &mut Window, &mut App)>;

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
                Some(SubAgentOutcome::Finished) => l10n.sub_agent_finished(),
                Some(SubAgentOutcome::Stopped) => l10n.sub_agent_stopped(),
                _ => l10n.sub_agent_failed(),
            };
            format!("{how} · {}", row.title)
        }
        ServerWrittenKind::Timer => format!("{} · {}", l10n.chat_timer(), one_line(&row.body)),
        // A failed command's exit code is drawn after it ([`trailing`]).
        ServerWrittenKind::Process => {
            let how = match row.outcome {
                Some(SubAgentOutcome::Finished) => l10n.command_finished(),
                Some(SubAgentOutcome::Lost) | None => l10n.command_lost(),
                _ => l10n.command_failed(),
            };
            format!("{how} · {}", one_line(&row.title))
        }
        // A kind newer than this app: as a message, its title and text.
        ServerWrittenKind::Message | ServerWrittenKind::Unknown => {
            format!("{} · {}", row.title, one_line(&row.body))
        }
    }
}

/// What row `row`'s line ends with, in smaller type: a sub-agent's duration,
/// a failed command's exit code.
pub fn trailing(row: &ServerWrittenRowDto) -> String {
    match row.exit_code {
        Some(code) => code.to_string(),
        None => row.duration.clone(),
    }
}

/// The chat an opened sub-agent report's Thread opens: its own.
pub fn thread_chat(row: &ServerWrittenRowDto) -> Option<&str> {
    match row.kind {
        ServerWrittenKind::Subagent => row.chat_id.as_deref().filter(|id| !id.is_empty()),
        _ => None,
    }
}

/// `markdown` with its raw HTML shown as text, as the web draws these rows
/// (`allowHtml={false}`). Where HTML is, and where code is, is what the text
/// view's own parser says (the options [`super::diagrams::fenced_codes`]
/// reads with). Made once when a row's body opens or changes
/// ([`ServerRowsState::body`]), never per frame.
fn without_html(markdown: &str) -> String {
    escape_html(markdown).0
}

/// Most reads of the text [`escape_html`] makes: the first escapes every
/// raw HTML node, whole; one whose block was escaped can leave lines it held
/// as a paragraph, where HTML is inline only, so a second escapes that, which
/// moves no block; the third finds none. A body that has not settled by then
/// (an escaped block can let a code fence under it open, which closes the
/// next fence and bares the HTML after it, block after block) is not read a
/// fourth time: every `<` left in it is escaped ([`escape_every_open`]).
const HTML_PASSES: usize = 3;

/// [`without_html`], and how many times it read the text (at most
/// [`HTML_PASSES`]). Every `<` inside a raw HTML node is escaped: the whole
/// span is HTML by the parser's own word, so it holds no code to keep.
fn escape_html(markdown: &str) -> (String, usize) {
    let mut text = markdown.to_string();
    let mut options = markdown::ParseOptions::gfm();
    options.constructs.math_text = true;
    options.constructs.math_flow = true;
    let mut parses = 0;
    while parses < HTML_PASSES {
        parses += 1;
        let Ok(root) = markdown::to_mdast(&text, &options) else {
            break;
        };
        let mut opens = vec![];
        html_opens(&root, &text, &mut opens);
        if opens.is_empty() {
            return (text, parses);
        }
        opens.sort_unstable();
        opens.dedup();
        for at in opens.into_iter().rev() {
            text.insert(at, '\\');
        }
    }
    // The last read still found HTML (or the text could not be read): what
    // escaping it bared is not known, so no `<` is left able to open a tag.
    (escape_every_open(&text), parses)
}

/// `text` with a backslash before every `<` that has none of its own: HTML
/// or code alike, so code that holds one shows the backslash. No tag and no
/// HTML block starts without a bare `<`.
fn escape_every_open(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + text.matches('<').count());
    let mut escaped = false;
    for c in text.chars() {
        if c == '<' && !escaped {
            out.push('\\');
        }
        escaped = c == '\\' && !escaped;
        out.push(c);
    }
    out
}

/// The byte offset of every `<` inside each raw HTML node under `node`.
fn html_opens(node: &markdown::mdast::Node, text: &str, out: &mut Vec<usize>) {
    if let markdown::mdast::Node::Html(_) = node
        && let Some(position) = node.position()
        && let Some(source) = text.get(position.start.offset..position.end.offset)
    {
        out.extend(
            source
                .match_indices('<')
                .map(|(at, _)| position.start.offset + at),
        );
        return;
    }
    for child in node.children().into_iter().flatten() {
        html_opens(child, text, out);
    }
}

/// What an opened command's row shows: its output as the program printed
/// it, or that it printed nothing.
pub fn command_output(row: &ServerWrittenRowDto, l10n: &L10n) -> String {
    if row.body.is_empty() {
        l10n.command_no_output()
    } else {
        row.body.clone()
    }
}

fn one_line(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// The rows of transcript row `key`, each open while `state` has it open.
/// `on_toggle` opens or closes one.
/// [`draw`] for a transcript row view `T` that keeps the rows' state in
/// `state` (`state_of` reaches it again for a toggle): nothing when there
/// are no rows. Thread opens through `sink`, where a chat opens.
pub fn draw_in<T: 'static>(
    key: &str,
    rows: &[ServerWrittenRowDto],
    state: &mut ServerRowsState,
    state_of: fn(&mut T) -> &mut ServerRowsState,
    sink: &RowSink,
    window: &mut Window,
    cx: &mut Context<T>,
) -> Option<AnyElement> {
    if rows.is_empty() {
        return None;
    }
    let this = cx.entity().downgrade();
    let on_toggle = Rc::new(move |index: usize, _: &mut Window, cx: &mut App| {
        let _ = this.update(cx, |row, cx| {
            state_of(row).toggle(index);
            cx.notify();
        });
    });
    let on_open_chat = match sink {
        RowSink::Pane(pane) => {
            let pane = pane.clone();
            Some(
                Rc::new(move |chat_id: String, _: &mut Window, cx: &mut App| {
                    let _ = pane.update(cx, |p, cx| p.open_thread(chat_id, cx));
                }) as OnOpenChat,
            )
        }
        _ => None,
    };
    Some(draw(key, rows, state, on_toggle, on_open_chat, window, cx))
}

/// A message the server wrote that no row reads: its words, plain and
/// quiet, with no actions, and Find's matches painted on them.
pub fn plain(
    key: &str,
    text: &str,
    find: &[(std::ops::Range<usize>, gpui_kit::Hsla)],
    cx: &App,
) -> Stateful<Div> {
    let t = cx.conduit();
    let highlights = find.iter().map(|(range, fill)| {
        let style = gpui_kit::HighlightStyle {
            background_color: Some(*fill),
            ..Default::default()
        };
        (range.clone(), style)
    });
    div()
        .id(ElementId::Name(format!("message-{key}").into()))
        .role(Role::Article)
        .aria_label(SharedString::from(text.to_string()))
        .w_full()
        .text_size(px(t.metrics.small))
        .text_color(t.roles.text_subtle)
        .child(
            gpui_kit::StyledText::new(SharedString::from(text.to_string()))
                .with_highlights(highlights),
        )
}

pub fn draw(
    key: &str,
    rows: &[ServerWrittenRowDto],
    state: &mut ServerRowsState,
    on_toggle: OnToggle,
    on_open_chat: Option<OnOpenChat>,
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
            .when(!trailing(row).is_empty(), |d| {
                d.child(
                    div()
                        .flex_none()
                        .text_size(px(m.caption))
                        .child(SharedString::from(trailing(row))),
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
            // A program's output, as a code run's is drawn.
            ServerWrittenKind::Process => div()
                .id(ElementId::Name(
                    format!("server-row-output-{key}-{index}").into(),
                ))
                .max_h(px(super::code_runs::OUTPUT_MAX_HEIGHT))
                .overflow_y_scroll()
                .font_family(mono_font())
                .text_size(px(t.metrics.code - 0.5))
                .line_height(relative(1.5))
                .child(SharedString::from(command_output(row, l10n)))
                .into_any_element(),
            // A prompt as the model wrote it, as the web shows it.
            ServerWrittenKind::Timer => div()
                .text_size(px(m.small))
                .line_height(relative(1.5))
                .child(SharedString::from(row.body.clone()))
                .into_any_element(),
            _ => div()
                .text_size(px(m.small))
                .child(super::markdown::server_text(
                    &state.body(index, &row.body, cx),
                    SharedString::from(format!("server-row-text-{key}-{index}")),
                    l10n,
                ))
                .into_any_element(),
        };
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
                .child(body),
        );
        // The sub-agent's own chat, as the web's "Open thread": in the main
        // window only, where a chat opens.
        if let (Some(chat), Some(open_chat)) = (thread_chat(row), &on_open_chat) {
            let chat = chat.to_string();
            let open_chat = open_chat.clone();
            let label: SharedString = l10n.thread().into();
            let selector = format!("server-row-thread-{key}-{index}");
            column = column.child(
                div()
                    .id(ElementId::Name(selector.clone().into()))
                    .debug_selector(move || selector)
                    .role(Role::Button)
                    .aria_label(label.clone())
                    .ml(px(10.))
                    .mb(px(2.))
                    .py(px(2.))
                    .flex()
                    .items_center()
                    .gap(px(3.))
                    // As the reasoning line reads: its size and tone, for
                    // the word and the arrow alike, and no hover of its own.
                    .text_size(px(super::blocks::DISCLOSURE_TEXT))
                    .text_color(r.text_subtle)
                    .cursor_pointer()
                    .child(label)
                    // It opens another chat, as Quick Ask's Open in Conduit.
                    .child(
                        icon(
                            IconName::ArrowUpRight,
                            super::blocks::DISCLOSURE_TEXT,
                            r.text_subtle,
                        )
                        .flex_none(),
                    )
                    .on_click(move |_, window, cx| open_chat(chat.clone(), window, cx))
                    .keyboard_control(Ring::Outset(3.), window, cx),
            );
        }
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
            exit_code: None,
            chat_id: None,
        }
    }

    #[test]
    fn a_body_shows_its_html_as_text_and_keeps_code_and_links() {
        for (markdown, shown) in [
            ("The feed <b>stopped</b>.", r"The feed \<b>stopped\</b>."),
            ("Use `<br>` here.", "Use `<br>` here."),
            ("``a ` <b>`` and <i>", r"``a ` <b>`` and \<i>"),
            (
                "```html\n<div>x</div>\n```\n<p>",
                "```html\n<div>x</div>\n```\n\\<p>",
            ),
            (
                "See <https://example.com/a>.",
                "See <https://example.com/a>.",
            ),
            ("2 < 3 and <x y>", r"2 < 3 and \<x y>"),
            // Indented code, and fenced code in a quote: code, as written.
            ("Para\n\n    <b>x</b>", "Para\n\n    <b>x</b>"),
            (
                "> ```html\n> <div>x</div>\n> ```",
                "> ```html\n> <div>x</div>\n> ```",
            ),
            // A code span across a line break.
            ("A span `a\n<b>` across", "A span `a\n<b>` across"),
            // Escaped already: text, left alone.
            (r"Already \<b> escaped", r"Already \<b> escaped"),
            // An escaped backtick opens no code span.
            (
                r"Escaped \` tick <i>x</i> `code`",
                r"Escaped \` tick \<i>x\</i> `code`",
            ),
            // A block of HTML: every tag in it.
            ("<div>\n<b>x</b>\n</div>", "\\<div>\n\\<b>x\\</b>\n\\</div>"),
        ] {
            assert_eq!(without_html(markdown), shown, "{markdown}");
        }
    }

    /// Bodies of 200 HTML lines, of each shape that once took a read per
    /// tag: the text is read at most [`HTML_PASSES`] times, and no HTML is
    /// left in it.
    #[test]
    fn a_long_html_body_is_read_a_few_times_not_once_per_tag() {
        let n = 200;
        let lines = |line: &str, gap: &str| vec![line; n].join(gap);
        for (name, body) in [
            ("block tags on lines", lines("<div>x</div>", "\n")),
            ("open tags on lines", lines("<div>", "\n")),
            ("blocks with blank lines", lines("<div>x</div>", "\n\n")),
            (
                "pre around tags",
                format!("<pre>\n{}\n</pre>", lines("<b>x</b>", "\n")),
            ),
            ("comments then tags", lines("<!-- c -->\n<p>", "\n")),
            ("inline tags in prose", lines("a <b>x</b> b", "\n")),
            // Each block, once escaped, lets the fence under it open, which
            // closes the next one and bares the block after that: a read
            // per block, were every one waited for.
            (
                "fences that each hide the next block",
                format!(
                    "<pre>\n```\n</pre>\n```\n{}<b>",
                    "<div>\n```\n\n```\n".repeat(n)
                ),
            ),
        ] {
            let (shown, parses) = escape_html(&body);
            assert!(parses <= HTML_PASSES, "{name}: {parses} reads");
            let mut options = markdown::ParseOptions::gfm();
            options.constructs.math_text = true;
            options.constructs.math_flow = true;
            let root = markdown::to_mdast(&shown, &options).unwrap();
            let mut left = vec![];
            html_opens(&root, &shown, &mut left);
            assert!(left.is_empty(), "{name}: HTML left at {left:?}");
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

    #[test]
    fn a_command_says_how_it_ended_and_opens_to_its_output_as_written() {
        let l10n = L10n::new("en");
        let command = |outcome, body: &str| ServerWrittenRowDto {
            kind: ServerWrittenKind::Process,
            outcome,
            title: "cd survey\nmake report".into(),
            duration: String::new(),
            body: body.into(),
            exit_code: (outcome == Some(SubAgentOutcome::Failed)).then_some(2),
            chat_id: None,
        };
        for (outcome, says, after) in [
            (
                Some(SubAgentOutcome::Finished),
                "Command finished · cd survey make report",
                "",
            ),
            (
                Some(SubAgentOutcome::Failed),
                "Command failed · cd survey make report",
                "2",
            ),
            (
                Some(SubAgentOutcome::Lost),
                "Command lost · cd survey make report",
                "",
            ),
        ] {
            assert_eq!(line_text(&command(outcome, ""), &l10n), says);
            assert_eq!(trailing(&command(outcome, "")), after, "{says}");
        }
        assert_eq!(
            command_output(
                &command(Some(SubAgentOutcome::Lost), "**not bold** <b>x</b>"),
                &l10n
            ),
            "**not bold** <b>x</b>"
        );
        assert_eq!(
            command_output(&command(Some(SubAgentOutcome::Finished), ""), &l10n),
            "No output"
        );
    }

    #[test]
    fn only_a_report_that_names_its_chat_offers_thread() {
        let mut report = row(ServerWrittenKind::Subagent, Some(SubAgentOutcome::Finished));
        assert_eq!(thread_chat(&report), None);
        report.chat_id = Some("chat-sub-1".into());
        assert_eq!(thread_chat(&report), Some("chat-sub-1"));
        assert_eq!(trailing(&report), "12.3s");
        let mut timer = row(ServerWrittenKind::Timer, None);
        timer.chat_id = Some("chat-sub-1".into());
        assert_eq!(thread_chat(&timer), None);
    }
}
