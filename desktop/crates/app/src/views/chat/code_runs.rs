//! Run on a Python code block of an answer, and its output under the block
//! (the run itself: [`crate::stores::chat::CodeRun`]).
//!
//! * **Offered** on a block in `python` or `py` (or with no language, when
//!   it reads as Python), as Open WebUI's web client offers it, when both
//!   say yes: the chat (`abilities.runCode`: an Open WebUI chat) and the
//!   account's server (`capabilities.codeExecution`: code execution on, its
//!   engine the server's own). Each is read again as it changes (the chat
//!   when it is read, the capabilities on `capabilities.changed`), and the
//!   daemon refuses a run either says no to.
//! * **Output** is the server's text, drawn as plain text (no Markdown, no
//!   links), kept to a scrolling box of [`OUTPUT_MAX_HEIGHT`]; the pictures
//!   it drew show as pictures. The daemon keeps each text to 100,000
//!   characters and the pictures to ten (16 MB together), and the block
//!   says when some was left out.
//!
//! Markdown plugins must be `Send + Sync`, so a block reaches its chat's
//! store through [`RunHosts`], which each answer row fills as it draws.

use std::collections::HashMap;
use std::hash::{Hash as _, Hasher as _};
use std::sync::Arc;

use base64::Engine as _;
use conduit_components::ActiveConduitTheme as _;
use conduit_components::theme::{ConduitTheme, mono_font};
use conduit_components::views::markdown::{CodeBlock, RunButton};
use conduit_protocol::CodeRunResult;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, ElementId, FontWeight, Global, Image, ImageFormat, ImageSource, ObjectFit,
    Role, SharedString, WeakEntity, div, img, px, relative,
};

use crate::l10n::ActiveL10n as _;
use crate::stores::chat::{ChatStore, CodeRun};

/// The tallest a run's printed text or result grows before it scrolls.
pub const OUTPUT_MAX_HEIGHT: f32 = 320.;

/// The widest a picture a run drew is shown (Open WebUI's 36rem).
const IMAGE_MAX_WIDTH: f32 = 576.;

/// The chat store of each answer row drawn, by the row's key.
#[derive(Default)]
pub struct RunHosts(HashMap<String, WeakEntity<ChatStore>>);

impl Global for RunHosts {}

/// `key`'s answer row is drawn from `store`.
pub fn host(key: &str, store: &WeakEntity<ChatStore>, cx: &mut App) {
    let hosts = cx.default_global::<RunHosts>();
    if hosts.0.get(key).is_some_and(|s| s == store) {
        return;
    }
    // Rows of chats no longer shown go as new ones come.
    hosts.0.retain(|_, s| s.upgrade().is_some());
    hosts.0.insert(key.to_string(), store.clone());
}

/// Whether a block is Python, as Open WebUI's web client decides it: its
/// language `python` or `py`, or no language and the code holding one of
/// Python's tell-tale words (`checkPythonCode`).
pub fn is_python(lang: Option<&str>, code: &str) -> bool {
    const PYTHON_SYNTAX: [&str; 20] = [
        "def ",
        "else:",
        "elif ",
        "try:",
        "except:",
        "finally:",
        "yield ",
        "lambda ",
        "assert ",
        "nonlocal ",
        "del ",
        "True",
        "False",
        "None",
        " and ",
        " or ",
        " not ",
        " in ",
        " is ",
        " with ",
    ];
    match lang.map(str::trim).filter(|l| !l.is_empty()) {
        Some(lang) => lang.eq_ignore_ascii_case("python") || lang.eq_ignore_ascii_case("py"),
        None => PYTHON_SYNTAX.iter().any(|s| code.contains(s)),
    }
}

/// Whether the account's server runs code blocks now
/// (`capabilities.codeExecution`).
fn server_runs_code(cx: &App) -> bool {
    cx.try_global::<crate::AppState>()
        .is_some_and(|s| s.stores.session.read(cx).capabilities().code_execution)
}

/// `block` with Run and its run's output, when `row_key`'s answer offers
/// them for this block (at `at` in its markdown, with `code`).
pub fn decorate(
    block: CodeBlock,
    row_key: &str,
    at: usize,
    lang: Option<&str>,
    code: &str,
    cx: &mut App,
) -> CodeBlock {
    if !is_python(lang, code) {
        return block;
    }
    let Some(store) = cx
        .try_global::<RunHosts>()
        .and_then(|h| h.0.get(row_key))
        .and_then(WeakEntity::upgrade)
    else {
        return block;
    };
    let (offered, run) = {
        let s = store.read(cx);
        let offered = s.runs_code(cx) && s.shown_answer(row_key).is_some() && server_runs_code(cx);
        (offered, s.code_run(row_key, at, code, cx).cloned())
    };
    let l10n = cx.l10n().clone();
    let mut block = block;
    if offered {
        let running = matches!(run, Some(CodeRun::Running));
        block = block.run(RunButton {
            label: if running {
                l10n.scheduled_task_running().into()
            } else {
                l10n.desktop_run_code().into()
            },
            on_click: (!running).then(|| {
                let (store, key, code) = (store.downgrade(), row_key.to_string(), code.to_string());
                std::rc::Rc::new(
                    move |_: &gpui_kit::ClickEvent, _: &mut gpui_kit::Window, cx: &mut App| {
                        let _ = store.update(cx, |s, cx| s.run_code(&key, at, code.clone(), cx));
                    },
                ) as conduit_components::views::kit::ClickHandler
            }),
        });
    }
    match run {
        Some(run) => match output(&run, &format!("{row_key}-{at}"), cx) {
            Some(footer) => block.footer(footer),
            None => block,
        },
        None => block,
    }
}

/// What a run shows under its block; nothing for one that printed and
/// returned nothing.
fn output(run: &CodeRun, id: &str, cx: &mut App) -> Option<AnyElement> {
    let t = cx.conduit().clone();
    let l10n = cx.l10n().clone();
    let r = t.roles;
    let line = |text: String, color| {
        div()
            .text_size(px(t.metrics.small))
            .text_color(color)
            .child(SharedString::from(text))
    };
    let body = match run {
        CodeRun::Running => line(l10n.scheduled_task_running(), r.text_subtle).into_any_element(),
        CodeRun::Failed => line(l10n.desktop_run_code_failed(), r.danger).into_any_element(),
        CodeRun::Unknown => {
            line(l10n.desktop_run_code_outcome_unknown(), r.warning).into_any_element()
        }
        CodeRun::Done(result) => done(result, id, &t, cx)?,
    };
    Some(
        div()
            .px(px(14.))
            .py(px(10.))
            .flex()
            .flex_col()
            .gap(px(10.))
            .child(body)
            .into_any_element(),
    )
}

fn done(result: &CodeRunResult, id: &str, t: &ConduitTheme, cx: &mut App) -> Option<AnyElement> {
    let l10n = cx.l10n().clone();
    let r = t.roles;
    // Printed text then errors, as Open WebUI shows them together.
    let printed = [result.stdout.as_str(), result.stderr.as_str()]
        .into_iter()
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join("\n");
    let images: Vec<Arc<Image>> = result
        .images
        .iter()
        .filter_map(|b| picture(b, cx))
        .collect();
    if printed.is_empty() && result.result.is_empty() && images.is_empty() && !result.truncated {
        return None;
    }
    let label = |text: String| {
        div()
            .text_size(px(t.metrics.caption))
            .font_weight(FontWeight::SEMIBOLD)
            .text_color(r.text_subtle)
            .child(SharedString::from(text))
    };
    let text_box = |key: &str, text: String| {
        div()
            .id(ElementId::Name(format!("code-run-{id}-{key}").into()))
            .max_h(px(OUTPUT_MAX_HEIGHT))
            .overflow_y_scroll()
            .font_family(mono_font())
            .text_size(px(t.metrics.code - 0.5))
            .line_height(relative(1.5))
            .text_color(r.text)
            .child(SharedString::from(text))
    };
    let section = || div().flex().flex_col().gap(px(4.));
    let picture_label = l10n.desktop_image_name();
    Some(
        div()
            .flex()
            .flex_col()
            .gap(px(10.))
            .when(!printed.is_empty(), |d| {
                d.child(
                    section()
                        .child(label(l10n.output()))
                        .child(text_box("printed", printed)),
                )
            })
            .when(!result.result.is_empty() || !images.is_empty(), |d| {
                d.child(
                    section()
                        .child(label(l10n.desktop_tool_result()))
                        .when(!result.result.is_empty(), |d| {
                            d.child(text_box("result", result.result.clone()))
                        })
                        .children(images.into_iter().enumerate().map(|(k, image)| {
                            div()
                                .id(ElementId::Name(format!("code-run-{id}-picture-{k}").into()))
                                .role(Role::Image)
                                .aria_label(picture_label.clone())
                                .child(
                                    img(ImageSource::Image(image))
                                        .max_w(px(IMAGE_MAX_WIDTH))
                                        .object_fit(ObjectFit::Contain),
                                )
                        })),
                )
            })
            .when(result.truncated, |d| {
                d.child(
                    div()
                        .text_size(px(t.metrics.small))
                        .text_color(r.text_subtle)
                        .child(SharedString::from(l10n.desktop_run_code_output_cut())),
                )
            })
            .into_any_element(),
    )
}

/// Pictures decoded from runs, by their base64: each is decoded once.
#[derive(Default)]
struct Pictures(HashMap<u64, Arc<Image>>);

impl Global for Pictures {}

/// How many decoded pictures are kept.
const PICTURES_KEPT: usize = 64;

fn picture(base64: &str, cx: &mut App) -> Option<Arc<Image>> {
    let mut hasher = std::collections::hash_map::DefaultHasher::new();
    base64.hash(&mut hasher);
    let key = hasher.finish();
    let pictures = cx.default_global::<Pictures>();
    if let Some(image) = pictures.0.get(&key) {
        return Some(image.clone());
    }
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(base64.trim())
        .ok()?;
    let image = Arc::new(Image::from_bytes(ImageFormat::Png, bytes));
    if pictures.0.len() >= PICTURES_KEPT {
        pictures.0.clear();
    }
    pictures.0.insert(key, image.clone());
    Some(image)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn python_is_offered_by_language_or_by_what_unlabelled_code_says() {
        assert!(is_python(Some("python"), ""));
        assert!(is_python(Some("PY"), ""));
        assert!(!is_python(Some("javascript"), "x = True"));
        assert!(!is_python(Some("sh"), "def f():"));
        assert!(is_python(None, "def total(xs):\n    return sum(xs)"));
        assert!(is_python(Some(""), "if ready and done:"));
        assert!(!is_python(None, "echo hello"));
    }
}
