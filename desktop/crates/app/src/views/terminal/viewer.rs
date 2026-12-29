//! Showing a terminal's file, as mobile's preview dialog does: text in a
//! sheet (with Copy and Download…; HTML as a page too, [`super::html_page`]),
//! a picture in the app's image viewer, a
//! PDF in PDFKit's viewer at the page asked for ([`super::pdf`]), video and
//! audio in Quick Look, and when nothing can show it, mobile's "Preview
//! unavailable. Use Download instead."
//!
//! A model's `display_file` (`terminal.displayFile`) opens the same, a PDF
//! at the page the model names.

use std::collections::HashMap;
use std::ops::Range;
use std::rc::{Rc, Weak};
use std::sync::Arc;

use base64::Engine as _;
use conduit_components::ActiveConduitTheme as _;
use conduit_components::announce::Says as _;
use conduit_components::theme::mono_font;
use conduit_components::views::kit::{Button, Segment, Segmented};
use conduit_protocol::{TerminalFileContent, TerminalHtmlFile, TerminalPath, methods};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, AnyWindowHandle, App, ClipboardItem, Context, Div, Entity, FocusHandle, Global,
    ListAlignment, ListState, Pixels, Role, SharedString, Stateful, Task, Window, WindowId, div,
    list, px,
};

use super::files;
use super::html_page::{HtmlPage, Left, Side};
use super::names::undisguised_name;
use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::accounts::InSession;
use crate::stores::files::FileRef;
use crate::views::linked_file;
use crate::views::sheet::{self, SheetBody};

/// What a read file is shown as.
#[derive(Clone, Debug, PartialEq)]
pub enum Shown {
    Text(String),
    Image,
    /// A PDF: bytes for PDFKit's viewer.
    Pdf,
    /// Video and audio: bytes for Quick Look.
    Document,
    Unavailable,
}

/// How `content` shows.
pub fn shown(content: &TerminalFileContent) -> Shown {
    let kind = content
        .content_type
        .split(';')
        .next()
        .unwrap_or_default()
        .trim()
        .to_ascii_lowercase();
    if let Some(text) = &content.text {
        return Shown::Text(text.clone());
    }
    if content.base64.is_none() {
        return Shown::Unavailable;
    }
    if kind.starts_with("image/") {
        Shown::Image
    } else if kind == "application/pdf" {
        Shown::Pdf
    } else if kind.starts_with("video/") || kind.starts_with("audio/") {
        Shown::Document
    } else {
        Shown::Unavailable
    }
}

/// How long a file may still open: while the account session it began in
/// lasts, and what it was asked for from (its chat) is on screen.
#[derive(Clone)]
pub struct Until {
    pub began: InSession,
    on_screen: Rc<dyn Fn(&App) -> bool>,
}

impl Until {
    pub fn new(stores: &Stores, on_screen: impl Fn(&App) -> bool + 'static, cx: &App) -> Self {
        Self {
            began: InSession::now(&stores.accounts, cx),
            on_screen: Rc::new(on_screen),
        }
    }

    pub fn holds(&self, cx: &App) -> bool {
        self.began.lasts(cx) && (self.on_screen)(cx)
    }
}

/// A file's turn to be opened in a window, asked for as it is clicked or
/// shown. Until it is dropped, none asked for before it opens there.
pub struct Turn {
    window: WindowId,
    asked: Rc<u64>,
    clicked: bool,
    until: Until,
}

impl Turn {
    pub fn new(window: AnyWindowHandle, clicked: bool, until: Until, cx: &mut App) -> Self {
        let window = window.window_id();
        let openings = cx.default_global::<Openings>();
        openings.count += 1;
        let asked = Rc::new(openings.count);
        let latest = Rc::downgrade(&asked);
        let turns = openings.turns.entry(window).or_default();
        turns.retain(|turn| turn.strong_count() > 0);
        turns.push(latest);
        Self {
            window,
            asked,
            clicked,
            until,
        }
    }
}

/// The file being opened, by window: the next one takes its place, and with
/// its task goes all it would have shown or said.
#[derive(Default)]
struct Openings {
    count: u64,
    /// The turns there are, by window: some still look for their terminal.
    turns: HashMap<WindowId, Vec<Weak<u64>>>,
    by_window: HashMap<WindowId, (Turn, Task<()>)>,
}

impl Global for Openings {}

/// `opening` is the file its window opens now, unless one was asked for after
/// it, which has been or may still, or, for one nobody clicked, a clicked one
/// still may.
pub fn opens(turn: Turn, opening: Task<()>, cx: &mut App) {
    let id = turn.window;
    let later = |of: &Weak<u64>| of.upgrade().is_some_and(|asked| asked > turn.asked);
    let clicked = |(of, task): &(Turn, Task<()>)| {
        of.clicked && !turn.clicked && !task.is_ready() && of.until.holds(cx)
    };
    let gives_way = cx.try_global::<Openings>().is_some_and(|o| {
        o.turns.get(&id).is_some_and(|t| t.iter().any(later))
            || o.by_window.get(&id).is_some_and(clicked)
    });
    if !gives_way {
        let openings = cx.default_global::<Openings>();
        openings.by_window.insert(id, (turn, opening));
    }
}

/// The daemon's word for an account that changed: nothing is shown or said.
pub const SESSION_ENDED: &str = "auth.sessionExpired";

/// Whether the daemon has no terminal by the handle asked with any more. A
/// "not found" of the terminal's own server, as for a folder, has its status.
pub fn handle_is_missing(e: &conduit_daemon::RpcError) -> bool {
    e.code.as_str() == "resource.notFound" && !e.args.contains_key("status")
}

/// A file to show.
pub struct Asked {
    pub path: String,
    /// Where a PDF opens (1-based; the first when none).
    pub page: Option<i64>,
    /// What is said when it cannot be read.
    pub failed: String,
}

/// Reads a file through `handle` and shows it. Read too late for `until`, it
/// shows and says nothing; the task dropped, neither.
pub fn show(
    stores: Stores,
    handle: String,
    Asked { path, page, failed }: Asked,
    until: Until,
    window: &mut Window,
    cx: &mut App,
) -> Task<()> {
    let rpc = stores.connection.read(cx).rpc();
    let call = rpc.call::<methods::TerminalRead>(&TerminalPath {
        handle: handle.clone(),
        path: path.clone(),
    });
    let window_handle = window.window_handle();
    cx.spawn(async move |cx| {
        let read = call.await;
        if !cx.update(|cx| until.holds(cx)) {
            return;
        }
        let content = match read {
            Ok(content) => content,
            Err(e) if e.code.as_str() == SESSION_ENDED => {
                return cx.update(|cx| super::chat::forget_handle(&handle, cx));
            }
            Err(e) => {
                log::warn!("terminal.read: {e}");
                cx.update(|cx| {
                    stores.toasts.update(cx, |t, cx| {
                        t.show(conduit_protocol::NoticeLevel::Error, failed, cx)
                    });
                });
                return;
            }
        };
        let name = if content.name.is_empty() {
            path.rsplit('/').next().unwrap_or_default().to_string()
        } else {
            content.name.clone()
        };
        let name = undisguised_name(&name);
        // Download… takes this very file, wherever the shell has gone since;
        // one that isn't known, none.
        let of = Source {
            at: At::Terminal {
                handle: handle.clone(),
                path: content.path.clone(),
            },
            began: until.began,
        };
        let bytes = content
            .base64
            .as_deref()
            .and_then(|b| base64::engine::general_purpose::STANDARD.decode(b).ok());
        match shown(&content) {
            Shown::Image => {
                let Some(bytes) = bytes else { return };
                cx.update(|cx| {
                    let format = crate::stores::files::image_format(&content.content_type, &bytes)
                        .unwrap_or(gpui_kit::ImageFormat::Png);
                    let image = Arc::new(gpui_kit::Image::from_bytes(format, bytes));
                    crate::views::image_viewer::open(
                        vec![crate::views::image_viewer::ViewerImage::Data { image, name }],
                        0,
                        cx,
                    );
                });
            }
            Shown::Pdf => {
                let Some(bytes) = bytes else { return };
                let opened = cx.update(|cx| super::pdf::open(bytes, name.clone(), page, cx));
                if !opened {
                    // PDFKit could not read it: as for any file with no
                    // preview.
                    let _ = window_handle.update(cx, |_, window, cx| {
                        sheet::open(window, 640., cx, move |window, cx| {
                            FileSheet::new(stores, of, name, None, None, window, cx)
                        });
                    });
                }
            }
            Shown::Document => {
                let Some(bytes) = bytes else { return };
                let staged =
                    cx.update(|cx| crate::stores::files::stage_bytes(bytes, &handle, &name, cx));
                match staged {
                    Ok(staged) => {
                        let _ = std::process::Command::new("/usr/bin/qlmanage")
                            .arg("-p")
                            .arg(&staged)
                            .stdout(std::process::Stdio::null())
                            .stderr(std::process::Stdio::null())
                            .spawn();
                    }
                    Err(e) => log::warn!("terminal file staging: {e}"),
                }
            }
            shown => {
                let text = match shown {
                    Shown::Text(text) => Some(text),
                    _ => None,
                };
                let _ = window_handle.update(cx, |_, window, cx| {
                    sheet::open(window, 640., cx, move |window, cx| {
                        FileSheet::new(stores, of, name, text, content.html, window, cx)
                    });
                });
            }
        }
    })
}

/// Where a sheet's file is, for its Download….
struct Source {
    at: At,
    began: InSession,
}

#[derive(Clone)]
enum At {
    Terminal {
        handle: String,
        /// The file that was read, where the terminal said which.
        path: Option<String>,
    },
    /// A file the account's server holds, under the name it has there.
    Held(FileRef, String),
}

impl Source {
    fn path(&self) -> Option<&str> {
        match &self.at {
            At::Terminal { path, .. } => path.as_deref(),
            At::Held(..) => None,
        }
    }

    fn known(&self) -> bool {
        self.path().is_some() || matches!(self.at, At::Held(..))
    }
}

/// A file the account's server holds, read to be shown.
pub struct Held {
    pub file: FileRef,
    pub name: String,
    /// None: it can only be downloaded.
    pub text: Option<String>,
    /// An HTML file's, which is shown as a page.
    pub html: Option<TerminalHtmlFile>,
}

/// Shows `held` in a sheet, as a terminal's file.
pub fn show_held(stores: Stores, held: Held, until: Until, window: &mut Window, cx: &mut App) {
    let name = undisguised_name(&held.name);
    let of = Source {
        at: At::Held(held.file, held.name),
        began: until.began,
    };
    sheet::open(window, 640., cx, move |window, cx| {
        FileSheet::new(stores, of, name, held.text, held.html, window, cx)
    });
}

/// The last line, for a test to find.
const LAST_LINE: &str = "terminal-file-last-line";

/// The height a text has in its sheet at most.
const FRAME: f32 = 420.;

/// The longest file whose lines are all made at once. One any longer fills the
/// sheet however it is laid out, so its rows need no height worked out first.
const SHORT: usize = 10_000;

/// The longest part of a line that is one row of a long file.
const PIECE: usize = 2_000;

/// A text file's lines. Of one over [`SHORT`] bytes only those shown are made.
struct Lines {
    text: SharedString,
    long: Option<LongLines>,
}

struct LongLines {
    at: Rc<[Range<usize>]>,
    list: ListState,
    /// How many were made so far.
    #[cfg(test)]
    made: Rc<std::cell::Cell<usize>>,
}

/// The lines of `text`, those over [`PIECE`] bytes cut into rows of their
/// own: laid out whole, a line of megabytes takes as long as the file did.
fn pieces(text: &str) -> Vec<Range<usize>> {
    let start = text.as_ptr() as usize;
    let mut pieces = vec![];
    for line in text.lines() {
        let mut from = line.as_ptr() as usize - start;
        let end = from + line.len();
        while end - from > PIECE {
            let cut = text.floor_char_boundary(from + PIECE);
            pieces.push(from..cut);
            from = cut;
        }
        pieces.push(from..end);
    }
    pieces
}

/// A line's row, wrapped to the sheet; the last one can be found by a test.
fn row(line: &str, last: bool, height: Pixels) -> AnyElement {
    div()
        .w_full()
        .min_h(height)
        .when(last, |d| d.debug_selector(|| LAST_LINE.into()))
        .child(SharedString::from(line.to_string()))
        .into_any_element()
}

impl Lines {
    fn new(text: SharedString) -> Self {
        let long = (text.len() > SHORT).then(|| {
            let at: Rc<[Range<usize>]> = pieces(&text).into();
            LongLines {
                list: ListState::new(at.len(), ListAlignment::Top, px(400.)),
                at,
                #[cfg(test)]
                made: Rc::default(),
            }
        });
        Self { text, long }
    }

    /// Puts the lines, each at least `height` high, into the `frame` that
    /// scrolls them.
    fn within(&self, frame: Stateful<Div>, height: Pixels) -> AnyElement {
        let Some(long) = &self.long else {
            let mut lines = self.text.lines().peekable();
            let rows = std::iter::from_fn(|| {
                let line = lines.next()?;
                Some(row(line, lines.peek().is_none(), height))
            });
            return frame
                .max_h(px(FRAME))
                .overflow_y_scroll()
                .children(rows)
                .into_any_element();
        };
        let (text, at) = (self.text.clone(), long.at.clone());
        #[cfg(test)]
        let made = long.made.clone();
        let rows = list(long.list.clone(), move |i, _, _| {
            #[cfg(test)]
            made.set(made.get() + 1);
            row(&text[at[i].clone()], i + 1 == at.len(), height)
        });
        frame
            .h(px(FRAME))
            .child(rows.size_full())
            .into_any_element()
    }
}

/// A text file (or one with no preview) in a sheet.
pub struct FileSheet {
    stores: Stores,
    of: Source,
    name: String,
    lines: Option<Lines>,
    page: Option<Entity<HtmlPage>>,
    copied: bool,
    focus: FocusHandle,
}

impl FileSheet {
    fn new(
        stores: Stores,
        of: Source,
        name: String,
        text: Option<String>,
        html: Option<TerminalHtmlFile>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let focus = cx.focus_handle();
        cx.observe(&stores.accounts, |sheet, _, cx| {
            // The page, and a link it asks about, end with the session.
            if !sheet.of.began.lasts(cx) {
                sheet.page = None;
            }
            cx.notify();
        })
        .detach();
        if matches!(of.at, At::Held(..)) {
            sheet::close_with_account(&stores, cx).detach();
        }
        window.focus(&focus, cx);
        let text = text.map(SharedString::from);
        let page = text.clone().zip(html).map(|(text, html)| {
            let began = of.began.clone();
            let page = cx.new(|cx| HtmlPage::new(text, html, began, window, cx));
            cx.observe(&page, |_, _, cx| cx.notify()).detach();
            cx.subscribe(&page, |sheet, _, _: &Left, cx| sheet.done(cx))
                .detach();
            page
        });
        Self {
            stores,
            of,
            name,
            lines: text.map(Lines::new),
            page,
            copied: false,
            focus,
        }
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub fn text(&self) -> Option<&str> {
        self.lines.as_ref().map(|lines| lines.text.as_ref())
    }

    /// The page of an HTML file.
    pub fn page(&self) -> Option<&Entity<HtmlPage>> {
        self.page.as_ref()
    }

    /// Over an HTML file: Page and Source, and what the one shown lacks.
    fn page_head(&self, cx: &App) -> Vec<AnyElement> {
        let Some(entity) = &self.page else {
            return vec![];
        };
        let page = entity.read(cx);
        let l = cx.l10n();
        let t = cx.conduit();
        let mut head = vec![];
        if page.offers_page() {
            let entity = entity.downgrade();
            let sides = [
                (Side::Page, l.html_file_page()),
                (Side::Source, l.html_file_source()),
            ];
            let shown = sides.iter().position(|(side, _)| *side == page.side());
            head.push(
                div()
                    .flex()
                    .child(
                        Segmented::new(
                            "terminal-html-side",
                            self.name.clone(),
                            sides.iter().map(|(_, l)| Segment::new(l.clone())).collect(),
                            shown.unwrap_or_default(),
                        )
                        .on_select(Rc::new(move |i, window, cx| {
                            entity
                                .update(cx, |page, cx| page.show(sides[i].0, window, cx))
                                .ok();
                        })),
                    )
                    .into_any_element(),
            );
        }
        let note = if page.too_long() {
            Some(l.html_file_too_long())
        } else if page.waits() {
            Some(l.we_couldnt_reach_server())
        } else {
            page.misses_parts().then(|| l.html_file_missing_parts())
        };
        head.extend(note.map(|note| {
            div()
                .id("terminal-html-note")
                .role(Role::Status)
                .aria_label(SharedString::from(note.clone()))
                .text_size(px(t.metrics.small))
                .text_color(t.roles.text_subtle)
                .child(SharedString::from(note))
                .into_any_element()
        }));
        head
    }

    fn done(&mut self, cx: &mut Context<Self>) {
        cx.defer(|cx| {
            if sheet::current::<FileSheet>(cx).is_some() {
                sheet::dismiss(cx);
            }
        });
    }
}

impl SheetBody for FileSheet {
    fn cancel(&mut self, _: &mut Window, cx: &mut Context<Self>) {
        self.done(cx);
    }

    fn label(&self, _: &App) -> SharedString {
        SharedString::from(self.name.clone())
    }

    fn footer(&mut self, _: &mut Window, cx: &mut Context<Self>) -> Option<AnyElement> {
        let l = cx.l10n().clone();
        let view = cx.entity().downgrade();
        let done = Button::new("terminal-file-done", l.done())
            .primary()
            .on_click(Rc::new({
                let view = view.clone();
                move |_, _, cx| {
                    view.update(cx, |v, cx| v.done(cx)).ok();
                }
            }));
        let download = Button::new(
            "terminal-file-download",
            format!("{}\u{2026}", l.download()),
        )
        .disabled(!self.of.known() || !self.of.began.lasts(cx))
        .on_click(Rc::new({
            let view = view.clone();
            move |_, _, cx| {
                let Ok((stores, at, began)) = view.update(cx, |v, cx| {
                    v.done(cx);
                    (v.stores.clone(), v.of.at.clone(), v.of.began.clone())
                }) else {
                    return;
                };
                match at {
                    At::Terminal { handle, path } => {
                        if let Some(path) = path {
                            files::download(stores, handle, path, began, cx);
                        }
                    }
                    At::Held(file, name) => {
                        let asked = linked_file::Asked::new(&stores, cx);
                        linked_file::save(asked, file, name, cx)
                    }
                }
            }
        }));
        let copy = self.lines.as_ref().map(|_| {
            Button::new(
                "terminal-file-copy",
                if self.copied {
                    l.desktop_copied()
                } else {
                    l.copy()
                },
            )
            .on_click(Rc::new(move |_, _, cx| {
                view.update(cx, |v, cx| {
                    if let Some(text) = v.text() {
                        cx.write_to_clipboard(ClipboardItem::new_string(text.to_string()));
                        v.copied = true;
                        cx.notify();
                    }
                })
                .ok();
            }))
        });
        Some(
            div()
                .w_full()
                .flex()
                .items_center()
                .gap(px(8.))
                .child(div().flex_1())
                .children(copy)
                .child(download)
                .child(done)
                .into_any_element(),
        )
    }
}

impl Render for FileSheet {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let l = cx.l10n().clone();
        let page = self.page.as_ref().and_then(|p| p.read(cx).element());
        let body = match (page, &self.lines) {
            (Some(page), _) => page,
            (None, Some(lines)) => {
                let frame = div()
                    .id("terminal-file-text")
                    .debug_selector(|| "terminal-file-text".into())
                    .role(Role::Document)
                    .aria_label(SharedString::from(self.name.clone()))
                    .p(px(12.))
                    .rounded(px(8.))
                    .border_1()
                    .border_color(r.border)
                    .bg(conduit_components::views::kit::field_fill(&t))
                    .font_family(mono_font())
                    .text_size(px(m.small))
                    .text_color(r.text);
                lines.within(frame, px(m.small * 1.4))
            }
            (None, None) => div()
                .id("terminal-file-unavailable")
                .role(Role::Status)
                .text_size(px(m.control))
                .text_color(r.text_subtle)
                .says(SharedString::from(l.terminal_preview_unavailable()))
                .into_any_element(),
        };
        div()
            .id("terminal-file-sheet")
            .track_focus(&self.focus)
            .flex()
            .flex_col()
            .gap(px(12.))
            .child(
                div()
                    .id("terminal-file-title")
                    .role(Role::Heading)
                    .text_size(px(m.body + 2.))
                    .font_weight(gpui_kit::FontWeight::SEMIBOLD)
                    .text_color(r.text)
                    .truncate()
                    .child(SharedString::from(self.name.clone())),
            )
            .children(self.of.path().map(|path| {
                div()
                    .text_size(px(m.small))
                    .font_family(mono_font())
                    .text_color(r.text_subtle)
                    .truncate()
                    .child(SharedString::from(undisguised_name(path)))
            }))
            .children(self.page_head(cx))
            .child(body)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A file asked for by its name alone: the sheet, and with it Download…,
    /// goes by the path that was read, or none where the terminal names none,
    /// and shows neither name nor path in disguise.
    #[gpui_kit::test]
    fn the_sheet_is_of_the_file_that_was_read(cx: &mut gpui_kit::TestAppContext) {
        let daemon = crate::stores::rpc::fake::FakeDaemon::new();
        let (stores, _, vcx) = crate::views::main_window::chat_menu_tests::bench(&daemon, cx);
        for read in [Some("/srv/report\u{202e}gnp.exe"), None] {
            daemon.returns::<methods::TerminalRead>(TerminalFileContent {
                name: "report\u{202e}gnp.exe".into(),
                path: read.map(Into::into),
                ..content("text/plain", Some("High water"), None)
            });
            let stores = stores.clone();
            vcx.update(|window, cx| {
                let asked = Asked {
                    path: "report".into(),
                    page: None,
                    failed: String::new(),
                };
                let until = Until::new(&stores, |_| true, cx);
                show(stores, "h1".into(), asked, until, window, cx).detach();
            });
            vcx.run_until_parked();
            vcx.update(|_, cx| {
                let sheet = sheet::current::<FileSheet>(cx).expect("no sheet");
                assert_eq!(sheet.read(cx).of.path(), read);
                assert_eq!(sheet.read(cx).name(), "report_gnp.exe");
                sheet::dismiss(cx);
            });
            vcx.run_until_parked();
        }
    }

    /// A file gives way to one asked for after it in its window while that one
    /// still looks for its terminal, and only for so long.
    #[gpui_kit::test]
    fn a_file_gives_way_from_the_moment_a_later_one_is_asked_for(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        let daemon = crate::stores::rpc::fake::FakeDaemon::new();
        let (stores, _, vcx) = crate::views::main_window::chat_menu_tests::bench(&daemon, cx);
        for later_looks in [true, false] {
            let opened = Rc::new(std::cell::Cell::new(false));
            let later = vcx.update(|window, cx| {
                let turn = |cx: &mut App| {
                    let until = Until::new(&stores, |_| true, cx);
                    Turn::new(window.window_handle(), false, until, cx)
                };
                let (first, later) = (turn(cx), turn(cx));
                let later = later_looks.then_some(later);
                let done = opened.clone();
                let opening = cx.spawn(async move |_| done.set(true));
                opens(first, opening, cx);
                later
            });
            vcx.run_until_parked();
            assert_eq!(opened.get(), !later_looks);
            drop(later);
        }
    }

    fn long(sheet: &FileSheet) -> &LongLines {
        let lines = sheet.lines.as_ref().expect("no text");
        lines.long.as_ref().expect("no long text")
    }

    /// Of a long file only the lines shown are made, also after scrolling to
    /// its end; Copy still takes all of it.
    #[gpui_kit::test]
    fn a_long_file_makes_only_the_lines_shown(cx: &mut gpui_kit::TestAppContext) {
        let daemon = crate::stores::rpc::fake::FakeDaemon::new();
        let (stores, _, vcx) = crate::views::main_window::chat_menu_tests::bench(&daemon, cx);
        let text: String = (0..100_000)
            .map(|i| format!("High water {i}\r\n"))
            .collect();
        daemon.returns::<methods::TerminalRead>(content("text/plain", Some(&text), None));
        vcx.update(|window, cx| {
            let asked = Asked {
                path: "/srv/tides.txt".into(),
                page: None,
                failed: String::new(),
            };
            let until = Until::new(&stores, |_| true, cx);
            show(stores.clone(), "h1".into(), asked, until, window, cx).detach();
        });
        vcx.run_until_parked();
        let sheet = vcx.update(|_, cx| sheet::current::<FileSheet>(cx).expect("no sheet"));
        for to_end in [false, true] {
            sheet.update(vcx, |s, cx| {
                let lines = long(s);
                lines.made.set(0);
                if to_end {
                    lines.list.scroll_to_end();
                }
                cx.notify();
            });
            vcx.run_until_parked();
            let made = sheet.read_with(vcx, |s, _| long(s).made.get());
            assert!(
                (1..1_000).contains(&made),
                "to its end {to_end}: {made} lines"
            );
        }
        sheet.read_with(vcx, |s, _| {
            let (all, at) = (s.text().unwrap(), &long(s).at);
            assert_eq!(at.len(), 100_000);
            assert_eq!(&all[at[99_999].clone()], "High water 99999");
            assert_eq!(all, text);
        });
    }

    /// A line of megabytes is made in short rows, only those shown; Copy still
    /// takes it as it is.
    #[gpui_kit::test]
    fn one_very_long_line_is_made_in_parts(cx: &mut gpui_kit::TestAppContext) {
        let (_, stores, _) = crate::views::sheet::bench::bench(cx);
        // Three bytes to a letter: no part ends within one.
        let text = format!("{}\n\nRidge", "潮位表".repeat(500_000));
        let shown = text.clone();
        let (sheet, vcx) = cx.add_window_view(move |window, cx| {
            let of = Source {
                at: At::Terminal {
                    handle: "h1".into(),
                    path: None,
                },
                began: InSession::now(&stores.accounts, cx),
            };
            FileSheet::new(
                stores,
                of,
                "tides.txt".into(),
                Some(shown),
                None,
                window,
                cx,
            )
        });
        for to_end in [false, true] {
            sheet.update(vcx, |s, cx| {
                let lines = long(s);
                lines.made.set(0);
                if to_end {
                    lines.list.scroll_to_end();
                }
                cx.notify();
            });
            vcx.run_until_parked();
            let made = sheet.read_with(vcx, |s, _| long(s).made.get());
            assert!((1..100).contains(&made), "to its end {to_end}: {made} rows");
        }
        sheet.read_with(vcx, |s, _| {
            let rows: Vec<&str> = long(s).at.iter().map(|at| &text[at.clone()]).collect();
            assert!(rows.iter().all(|row| row.len() <= 2_000));
            assert_eq!(rows.concat(), text.replace('\n', ""));
            assert_eq!(rows[rows.len() - 2..], ["", "Ridge"]);
            assert_eq!(s.text().unwrap(), text);
        });
    }

    /// A line too long for the sheet wraps, and counts for its height with all
    /// of it. Scrolled to the end, the end stays in view: in a short file, and
    /// in a long one.
    #[gpui_kit::test]
    fn a_line_that_wraps_is_shown_to_its_end(cx: &mut gpui_kit::TestAppContext) {
        use gpui_kit::{ScrollDelta, ScrollEvent, point, size};
        let (_, stores, _) = crate::views::sheet::bench::bench(cx);
        let paragraph = "The tide board says high water. ".repeat(95);
        let short = "Lighthouse\nHarbour\nRidge";
        for (text, full) in [
            (short.to_string(), false),
            (paragraph.clone(), true),
            (format!("{short}\n{paragraph}\n{short}"), true),
            (format!("{}{paragraph}", "High water\n".repeat(1_000)), true),
        ] {
            let what = format!("{} characters", text.len());
            let stores = stores.clone();
            let (_, vcx) = cx.add_window_view(move |window, cx| {
                let of = Source {
                    at: At::Terminal {
                        handle: "h1".into(),
                        path: None,
                    },
                    began: InSession::now(&stores.accounts, cx),
                };
                FileSheet::new(stores, of, "tides.txt".into(), Some(text), None, window, cx)
            });
            vcx.simulate_resize(size(px(640.), px(900.)));
            let mut look = |id: &'static str| {
                vcx.update(|window, _| window.refresh());
                vcx.run_until_parked();
                vcx.debug_bounds(id)
            };
            look("terminal-file-text");
            let frame = look("terminal-file-text").expect("no text");
            let (low, high) = if full { (419., 421.) } else { (60., 110.) };
            let height = f32::from(frame.size.height);
            assert!((low..=high).contains(&height), "{what}: {height} high");
            // A list goes on by what it has laid out, turn by turn.
            for _ in 0..80 {
                vcx.simulate_event(ScrollEvent {
                    position: frame.center(),
                    delta: ScrollDelta::Pixels(point(px(0.), px(-1_000.))),
                    ..Default::default()
                });
                vcx.run_until_parked();
            }
            for again in 0..3 {
                vcx.update(|window, _| window.refresh());
                vcx.run_until_parked();
                let last = vcx
                    .debug_bounds(LAST_LINE)
                    .unwrap_or_else(|| panic!("{what}, look {again}: no last line"));
                let under = f32::from(frame.bottom() - last.bottom());
                assert!(
                    (0. ..=20.).contains(&under),
                    "{what}, look {again}: {under}"
                );
            }
        }
    }

    /// Esc in an HTML file's page closes the sheet: the web view has the keys.
    #[gpui_kit::test]
    fn esc_in_the_page_closes_the_sheet(cx: &mut gpui_kit::TestAppContext) {
        let daemon = crate::stores::rpc::fake::FakeDaemon::new();
        let (stores, _, vcx) = crate::views::main_window::chat_menu_tests::bench(&daemon, cx);
        daemon.returns::<methods::TerminalRead>(TerminalFileContent {
            html: Some(TerminalHtmlFile {
                too_long: false,
                misses_parts: false,
            }),
            ..content("text/html", Some("<p>High water</p>"), None)
        });
        vcx.update(|window, cx| {
            let asked = Asked {
                path: "/srv/tides.html".into(),
                page: None,
                failed: String::new(),
            };
            let until = Until::new(&stores, |_| true, cx);
            show(stores.clone(), "h1".into(), asked, until, window, cx).detach();
        });
        vcx.run_until_parked();
        let sheet = vcx.update(|_, cx| sheet::current::<FileSheet>(cx).expect("no sheet"));
        let page = sheet.read_with(vcx, |s, _| s.page().cloned().expect("no page"));
        page.update(vcx, |_, cx| cx.emit(Left));
        vcx.run_until_parked();
        assert!(vcx.update(|_, cx| sheet::current::<FileSheet>(cx).is_none()));
    }

    /// Switched to another account, the file's page is gone, and a link it
    /// asked about opens nothing. Its source stays.
    #[gpui_kit::test]
    fn a_page_ends_with_the_session_it_began_in(cx: &mut gpui_kit::TestAppContext) {
        use crate::shell::sheet::HeldAnswers;
        use crate::stores::accounts::tests::{other, two};
        let daemon = crate::stores::rpc::fake::FakeDaemon::new();
        let (stores, _, vcx) = crate::views::main_window::chat_menu_tests::bench(&daemon, cx);
        vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
        for (url, switches) in [
            ("https://tides.example/", false),
            ("https://late.example/", true),
        ] {
            stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
            let sheet = vcx.update(|window, cx| {
                let of = Source {
                    at: At::Terminal {
                        handle: "h1".into(),
                        path: None,
                    },
                    began: InSession::now(&stores.accounts, cx),
                };
                let (name, text) = ("tides.html".into(), "<p>High water</p>".into());
                let html = Some(TerminalHtmlFile::default());
                let stores = stores.clone();
                cx.new(|cx| FileSheet::new(stores, of, name, Some(text), html, window, cx))
            });
            // A test's window takes no web view, which ends a page's question:
            // asked after that.
            vcx.run_until_parked();
            let page = sheet.read_with(vcx, |s, _| s.page().cloned().expect("no page"));
            page.update_in(vcx, |page, window, cx| page.ask(url, window, cx));
            drop(page);
            let mut answers =
                vcx.update(|_, cx| std::mem::take(&mut cx.global_mut::<HeldAnswers>().0));
            if switches {
                stores.accounts.update(vcx, |a, cx| a.adopt(other(), cx));
            }
            let _ = answers.remove(0).send(true);
            vcx.run_until_parked();
            assert_eq!(vcx.opened_url().as_deref(), Some("https://tides.example/"));
            sheet.read_with(vcx, |s, _| {
                assert_eq!(s.page().is_some(), !switches);
                assert!(s.text().is_some());
            });
        }
    }

    /// A file an account's server holds is that account's: the sheet, with its
    /// source and Copy, closes for another one.
    #[gpui_kit::test]
    fn a_held_files_sheet_closes_with_its_account(cx: &mut gpui_kit::TestAppContext) {
        use crate::stores::accounts::tests::{other, two};
        let daemon = crate::stores::rpc::fake::FakeDaemon::new();
        let (stores, _, vcx) = crate::views::main_window::chat_menu_tests::bench(&daemon, cx);
        stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
        vcx.update(|window, cx| {
            let held = Held {
                file: FileRef {
                    server_id: "a".into(),
                    file_id: "f1".into(),
                },
                name: "tides.xml".into(),
                text: Some("<tide/>".into()),
                html: None,
            };
            let until = Until::new(&stores, |_| true, cx);
            show_held(stores.clone(), held, until, window, cx);
        });
        let shown = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.run_until_parked();
            vcx.update(|_, cx| sheet::current::<FileSheet>(cx).is_some())
        };
        assert!(shown(vcx));
        stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
        assert!(shown(vcx), "the list was only read again");
        stores.accounts.update(vcx, |a, cx| a.adopt(other(), cx));
        assert!(!shown(vcx));
    }

    fn content(kind: &str, text: Option<&str>, b64: Option<&str>) -> TerminalFileContent {
        TerminalFileContent {
            name: "f".into(),
            content_type: kind.into(),
            path: None,
            text: text.map(Into::into),
            base64: b64.map(Into::into),
            html: None,
        }
    }

    #[test]
    fn files_show_by_kind() {
        assert_eq!(
            shown(&content("text/plain", Some("hi"), None)),
            Shown::Text("hi".into())
        );
        assert_eq!(
            shown(&content("image/png", None, Some("iVBO"))),
            Shown::Image
        );
        assert_eq!(
            shown(&content("application/pdf; x=y", None, Some("JVBE"))),
            Shown::Pdf
        );
        assert_eq!(
            shown(&content("video/mp4", None, Some("AAAA"))),
            Shown::Document
        );
        assert_eq!(
            shown(&content("application/zip", None, Some("UEsD"))),
            Shown::Unavailable
        );
        assert_eq!(
            shown(&content("application/zip", None, None)),
            Shown::Unavailable
        );
    }
}
