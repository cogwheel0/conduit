//! Opening a file an Open WebUI server holds for a chat, a channel or a note.
//!
//! A page (HTML, SVG, XML) is not handed to another app: the file sheet
//! ([`crate::views::terminal::viewer`]) shows it, HTML as the closed page a
//! terminal's file has, with its source beside it, the others as their source.
//! A web archive has no source to read and is only offered for download. Any
//! other file opens in its app.

use std::path::Path;

use conduit_protocol::{NoticeLevel, TerminalHtmlFile};
use gpui_kit::{App, Task, Window};

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::files::{FileRef, OpenWith, open_attachment, read_file, safe_name};
use crate::views::terminal::viewer::{self, Held, Turn, Until};

/// How a file is shown: the rule of `preview_source.json`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Shown {
    Itself,
    /// Its text; for HTML, the closed page too.
    Source {
        html: bool,
    },
    /// Neither: a web archive.
    Nothing,
}

const MARKUP: &[&str] = &[
    "html", "htm", "shtml", "xhtml", "xht", "xml", "svg", "rss", "atom", "xsl", "xslt",
];
const ARCHIVES: &[&str] = &["webarchive", "mht", "mhtml"];

/// By the name it would be opened under and by its type; either may be wrong,
/// so either is enough.
pub fn shown(name: &str, content_type: &str) -> Shown {
    let name = safe_name(name);
    let ending = Path::new(name.trim_end_matches(['.', ' ']))
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase();
    let kind = content_type.split(';').next().unwrap_or_default();
    let kind = kind.trim().to_ascii_lowercase();
    let ending = ending.as_str();
    if ARCHIVES.contains(&ending)
        || matches!(
            kind.as_str(),
            "application/x-webarchive" | "multipart/related" | "application/x-mimearchive"
        )
    {
        return Shown::Nothing;
    }
    let html = matches!(ending, "html" | "htm") || kind == "text/html";
    let markup = html
        || MARKUP.contains(&ending)
        || kind.ends_with("+xml")
        || matches!(kind.as_str(), "text/xml" | "application/xml");
    if markup {
        Shown::Source { html }
    } else {
        Shown::Itself
    }
}

/// The longest file read to be shown, as a terminal's.
const LONGEST: usize = 50 * 1024 * 1024;

/// The longest text drawn as a page: the core's `kHtmlFilePageMaxLength`.
const LONGEST_PAGE: usize = 5 * 1024 * 1024;

/// [`open`] in its app, for a click in a chat.
pub fn clicked(file: FileRef, name: &str, kind: &str, window: &mut Window, cx: &mut App) {
    if let Some(stores) = cx.try_global::<crate::AppState>().map(|s| s.stores.clone()) {
        open(&stores, file, name, kind, OpenWith::DefaultApp, window, cx);
    }
}

/// Opens `file`, which its server calls `name` and says is `content_type`.
/// One shown here comes up only where it was asked for: not once another
/// account, chat or note is open, nor over a file asked for after it.
pub fn open(
    stores: &Stores,
    file: FileRef,
    name: &str,
    content_type: &str,
    how: OpenWith,
    window: &mut Window,
    cx: &mut App,
) {
    let kind = shown(name, content_type);
    let stores = stores.clone();
    let handle = window.window_handle();
    let until = Until::new(&stores, still_open(&stores, handle, cx), cx);
    if kind == Shown::Itself {
        // A page still being read gives way to it.
        let turn = Turn::new(handle, true, until.clone(), cx);
        viewer::opens(turn, Task::ready(()), cx);
        let opened = open_attachment(file, name, how, cx);
        return cx
            .spawn(async move |cx| {
                if let Err(e) = opened.await {
                    cx.update(|cx| {
                        if until.holds(cx) {
                            failed(&stores, &e, cx);
                        }
                    });
                }
            })
            .detach();
    }
    let name = name.to_string();
    let turn = Turn::new(handle, true, until.clone(), cx);
    let read = (kind != Shown::Nothing).then(|| read_file(file.clone(), cx));
    let opening = cx.spawn(async move |cx| {
        let bytes = match read {
            None => None,
            Some(read) => match read.await {
                Ok(bytes) => Some(bytes),
                Err(e) => {
                    return cx.update(|cx| {
                        if until.holds(cx) {
                            failed(&stores, &e, cx);
                        }
                    });
                }
            },
        };
        let held = held(file, name, kind, bytes);
        handle
            .update(cx, |_, window, cx| {
                if until.holds(cx) {
                    viewer::show_held(stores, held, until, window, cx);
                }
            })
            .ok();
    });
    viewer::opens(turn, opening, cx);
}

fn held(file: FileRef, name: String, kind: Shown, bytes: Option<Vec<u8>>) -> Held {
    // UTF-16 is not read as text: such a file is there to download.
    let utf16 = |b: &[u8]| b.starts_with(&[0xff, 0xfe]) || b.starts_with(&[0xfe, 0xff]);
    let bytes = bytes.filter(|b| b.len() <= LONGEST && !utf16(b));
    let text = bytes.map(|bytes| {
        let text = String::from_utf8_lossy(&bytes);
        text.strip_prefix('\u{feff}').unwrap_or(&text).to_string()
    });
    let html = text
        .as_ref()
        .filter(|_| kind == Shown::Source { html: true })
        .map(|text| TerminalHtmlFile {
            too_long: text.encode_utf16().count() > LONGEST_PAGE,
            misses_parts: false,
        });
    Held {
        file,
        name,
        text,
        html,
    }
}

/// Whether what the main window has open is still open; in any other window,
/// always.
fn still_open(
    stores: &Stores,
    window: gpui_kit::AnyWindowHandle,
    cx: &App,
) -> impl Fn(&App) -> bool + 'static {
    let main = cx
        .try_global::<crate::AppState>()
        .and_then(|s| s.main_window);
    let navigation = stores.navigation.clone();
    let open = (main == Some(window)).then(|| navigation.read(cx).selection().clone());
    move |cx| {
        open.as_ref()
            .is_none_or(|open| navigation.read(cx).selection() == open)
    }
}

fn failed(stores: &Stores, why: &str, cx: &mut App) {
    log::warn!("opening a file: {why}");
    let text = cx.l10n().desktop_file_open_failed();
    stores
        .toasts
        .update(cx, |t, cx| t.show(NoticeLevel::Error, text, cx));
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::shared_cases::{cases, verdict};
    use crate::views::main_window::chat_menu_tests::{bench_on_a_chat, chats};
    use crate::views::{sheet, terminal::viewer::FileSheet};

    fn file() -> FileRef {
        FileRef {
            server_id: "a".into(),
            file_id: "f1".into(),
        }
    }

    #[test]
    fn a_page_is_shown_as_its_source_by_the_shared_cases() {
        const FILE: &str = "preview_source.json";
        let results = cases(FILE)
            .iter()
            .map(|case| {
                let known = case.take(&["contentType", "shown"]);
                let kind = known.get("contentType").and_then(|v| v.as_str());
                let got = match shown(&case.name, kind.unwrap_or_default()) {
                    Shown::Itself => "itself",
                    Shown::Source { .. } => "source",
                    Shown::Nothing => "none",
                };
                let name = format!("{} as {}", case.name, kind.unwrap_or("nothing"));
                let said = (known["shown"] == got).then_some(()).ok_or(got.to_string());
                (name, said)
            })
            .collect();
        verdict(FILE, results, &[]);
        // The name it would have in its folder is the one that counts.
        for name in ["tides.html ", "tides.html.", "a/tides.HTML"] {
            assert_eq!(shown(name, ""), Shown::Source { html: true }, "{name:?}");
        }
        assert_eq!(shown("chart.svg", ""), Shown::Source { html: false });
        assert_eq!(shown("tides.mhtml", ""), Shown::Nothing);
    }

    /// HTML is a page as well as its source, but for one too long to draw;
    /// markup of another kind its source alone.
    #[test]
    fn html_is_a_page_and_its_source() {
        let of = |kind, bytes: Vec<u8>| held(file(), "tides.html".into(), kind, Some(bytes));
        let html = Shown::Source { html: true };
        let page = of(html, b"\xef\xbb\xbf<p>High water</p>".to_vec());
        assert_eq!(page.text.as_deref(), Some("<p>High water</p>"));
        assert!(!page.html.unwrap().too_long);
        assert!(
            of(html, vec![b'a'; LONGEST_PAGE + 1])
                .html
                .unwrap()
                .too_long
        );
        for utf16 in [b"\xff\xfe<\0p\0>\0", b"\xfe\xff\0<\0p\0>"] {
            let page = of(html, utf16.to_vec());
            assert_eq!((page.text, page.html), (None, None));
        }
        let svg = of(Shown::Source { html: false }, b"<svg/>".to_vec());
        assert_eq!((svg.text.as_deref(), svg.html), (Some("<svg/>"), None));
    }

    /// A web archive opens no app: the sheet offers its download, in the chat
    /// it was clicked in and no other. A page that can't be read says so.
    #[gpui_kit::test]
    fn a_page_never_goes_to_another_app(cx: &mut gpui_kit::TestAppContext) {
        let daemon = chats();
        let (stores, _, vcx) = bench_on_a_chat(&daemon, cx);
        let click = |name: &'static str| {
            let stores = stores.clone();
            move |window: &mut Window, cx: &mut App| {
                open(&stores, file(), name, "", OpenWith::DefaultApp, window, cx)
            }
        };
        let sheet_text = |cx: &mut App| {
            sheet::current::<FileSheet>(cx).map(|s| s.read(cx).text().map(str::to_string))
        };
        vcx.update(click("ferry.webarchive"));
        vcx.run_until_parked();
        assert_eq!(vcx.update(|_, cx| sheet_text(cx)), Some(None));
        vcx.update(|_, cx| sheet::dismiss(cx));
        vcx.run_until_parked();

        vcx.update(click("ferry.webarchive"));
        stores.navigation.update(vcx, |n, cx| n.open("chat-b", cx));
        vcx.run_until_parked();
        assert_eq!(
            vcx.update(|_, cx| sheet_text(cx)),
            None,
            "over another chat"
        );

        vcx.update(click("ferry.webarchive"));
        vcx.update(click("tides.pdf"));
        vcx.run_until_parked();
        assert_eq!(vcx.update(|_, cx| sheet_text(cx)), None, "over a later one");

        // None can be read here. That is said, a page or not, but not over
        // another chat than the one it was clicked in.
        for (name, away) in [
            ("tides.html", None),
            ("tides.pdf", None),
            ("tides.html", Some("chat-a")),
            ("tides.pdf", Some("chat-b")),
        ] {
            // The same notice twice in a row shows as one.
            stores.toasts.update(vcx, |t, _| t.toasts.clear());
            vcx.update(click(name));
            if let Some(chat) = away {
                stores.navigation.update(vcx, |n, cx| n.open(chat, cx));
            }
            vcx.run_until_parked();
            assert_eq!(vcx.update(|_, cx| sheet_text(cx)), None);
            // Opening a chat may say something of its own.
            let failed = vcx.update(|_, cx| cx.l10n().desktop_file_open_failed());
            let said = stores.toasts.read_with(vcx, |t, _| {
                t.toasts.iter().filter(|t| t.message == failed).count()
            });
            assert_eq!(said, usize::from(away.is_none()), "{name} {away:?}");
        }
    }
}
