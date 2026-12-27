//! Opening a file an Open WebUI server holds for a chat, a channel or a note.
//!
//! A page (HTML, SVG, XML) is not handed to another app: the file sheet
//! ([`crate::views::terminal::viewer`]) shows it, HTML as the closed page a
//! terminal's file has, with its source beside it, the others as their source.
//! A web archive has no source to read and is only offered for download. Any
//! other file opens in its app.

use std::path::Path;
use std::time::Duration;

use conduit_protocol::{HtmlFileQuery, NoticeLevel, TerminalHtmlFile, methods};
use gpui_kit::{App, Task, Window};

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::files::{FileRef, OpenWith, open_attachment, read_file, safe_name};
use crate::stores::rpc::Rpc;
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

/// The name a file is judged by: the one it would have in its folder.
fn plain_name(name: &str) -> String {
    safe_name(name).trim_end_matches(['.', ' ']).to_string()
}

/// By the name it would be opened under and by its type; either may be wrong,
/// so either is enough.
pub fn shown(name: &str, content_type: &str) -> Shown {
    let name = plain_name(name);
    let ending = Path::new(&name)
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
    let (name, content_type) = (name.to_string(), content_type.to_string());
    let rpc = stores.connection.read(cx).rpc();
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
        let text = bytes.and_then(text_of);
        let html = match &text {
            Some(text) if kind == (Shown::Source { html: true }) => {
                page_of(&rpc, &name, &content_type, text).await
            }
            _ => None,
        };
        let held = Held {
            file,
            name,
            text,
            html,
        };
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

fn text_of(bytes: Vec<u8>) -> Option<String> {
    // UTF-16 is not read as text: such a file is there to download.
    let utf16 = bytes.starts_with(&[0xff, 0xfe]) || bytes.starts_with(&[0xfe, 0xff]);
    let text = (bytes.len() <= LONGEST && !utf16).then(|| String::from_utf8_lossy(&bytes))?;
    Some(text.strip_prefix('\u{feff}').unwrap_or(&text).to_string())
}

/// How long the source waits for what the core says of the page.
const LONGEST_WAIT: Duration = Duration::from_secs(3);

/// What the core says of an HTML file's page: whether it is too long to draw,
/// and whether it misses parts. Without its word there is the source alone.
async fn page_of(
    rpc: &Rpc,
    name: &str,
    content_type: &str,
    text: &str,
) -> Option<TerminalHtmlFile> {
    let file = HtmlFileQuery {
        name: plain_name(name),
        content_type: content_type.into(),
        text: text.into(),
        with_page: false,
    };
    let asked = rpc.call_with_timeout::<methods::EmbedsHtmlFile>(&file, LONGEST_WAIT);
    match asked.await {
        Ok(page) => Some(TerminalHtmlFile {
            too_long: page.too_long,
            misses_parts: page.misses_parts,
        }),
        Err(e) => {
            log::warn!("embeds.htmlFile: {e}");
            None
        }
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

    /// The core is asked about the file, by the name it was judged by, and its
    /// word is taken: a page, with what it misses, or one too long to draw.
    /// Without it, none.
    #[gpui_kit::test]
    async fn a_page_is_the_cores_word(_: &mut gpui_kit::TestAppContext) {
        use crate::stores::rpc::fake::FakeDaemon;
        use serde_json::json;
        for (said, page) in [
            (json!({}), Some((false, false))),
            (json!({"missesParts": true}), Some((false, true))),
            (json!({"tooLong": true}), Some((true, false))),
            (serde_json::Value::Null, None),
        ] {
            let daemon = FakeDaemon::new();
            if !said.is_null() {
                let said = said.clone();
                daemon.on::<methods::EmbedsHtmlFile>(move |_| Ok(said.clone()));
            }
            let got = page_of(
                &daemon.rpc(),
                "tides.html.",
                "text/plain",
                "<p>High water</p>",
            )
            .await;
            assert_eq!(got.map(|p| (p.too_long, p.misses_parts)), page, "{said}");
            assert_eq!(
                daemon.calls::<methods::EmbedsHtmlFile>(),
                [json!({
                    "name": "tides.html", "contentType": "text/plain",
                    "text": "<p>High water</p>", "withPage": false,
                })]
            );
        }
        let text = text_of(b"\xef\xbb\xbf<p>High water</p>".to_vec());
        assert_eq!(text.as_deref(), Some("<p>High water</p>"));
        for utf16 in [b"\xff\xfe<\0p\0>\0", b"\xfe\xff\0<\0p\0>"] {
            assert_eq!(text_of(utf16.to_vec()), None);
        }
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
