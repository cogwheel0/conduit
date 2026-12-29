use std::rc::Rc;
use std::time::Duration;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::announce::Says as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::IconButton;
use conduit_components::window::{
    TOOLBAR_HEIGHT, TRAFFIC_LIGHTS_WIDTH, drag_region, open_window_clear_root,
};
use gpui_kit::prelude::*;
use gpui_kit::{
    App, Bounds, ClipboardItem, Context, Entity, FontWeight, Role, SharedString, Task, WeakEntity,
    Window, WindowBounds, div, px, size,
};
use gpui_webview::WebView;

use super::super::diagrams::mermaid;
use super::super::held_page::{self, HeldPage};
use super::super::web_guard;
use super::PreviewKind;
use crate::l10n::ActiveL10n as _;

/// What a Preview window shows and offers.
pub struct Opened {
    /// What it previews ("HTML Preview").
    pub title: String,
    /// The chat it came from.
    pub subtitle: Option<String>,
    /// The rule its page is under, by where it stood.
    pub page: super::PageRule,
    pub kind: PreviewKind,
    /// The block's code (Copy Code, Save…).
    pub code: String,
    /// The sandboxed page (Open in Browser).
    pub html: String,
}

struct PreviewWindow {
    opened: Opened,
    webview: Entity<WebView>,
    /// The page says nothing to the app, and gets no file picker.
    _guard: Option<web_guard::Guard>,
    page: HeldPage<held_page::Web>,
    /// Its content rules can't be set: no page is shown.
    refused: bool,
    _held: Option<Task<()>>,
    /// Copy Code just ran: its button shows a check for a moment.
    copied: bool,
    /// Saving failed: said in the toolbar.
    save_failed: bool,
    /// Open in Browser couldn't write its page: said where a failed
    /// Save… is.
    browser_failed: bool,
    /// Its page follows the app's colours: one in colours of its own doesn't.
    follows: bool,
    /// The colours its page was last loaded in.
    drawn_in: super::PreviewTheme,
    /// How far its diagram was then ([`mermaid::stage`]).
    stage: u8,
    /// Wait for the rule its page is under.
    _rule: Vec<gpui_kit::Subscription>,
    _asks: Option<Task<()>>,
    _reset: Option<Task<()>>,
}

impl PreviewWindow {
    fn stage(&self, theme: &super::PreviewTheme, cx: &mut App) -> u8 {
        mermaid::stage(self.opened.kind, &self.opened.code, theme.dark, cx)
    }

    fn document(&self, theme: &super::PreviewTheme, cx: &mut App) -> String {
        let rule = self.opened.page.rule();
        super::shown_document(self.opened.kind, &self.opened.code, rule, theme, cx)
    }

    /// The account's server may have said its rule, or another one, or the chat
    /// its kind.
    fn look_for_rule(&mut self, cx: &mut Context<Self>) {
        let opened = &mut self.opened;
        let changed = opened.page.look(opened.kind, &opened.code, cx);
        if !self.opened.page.waits(cx) {
            self._asks = None;
        }
        if changed {
            let html = self.document(&self.drawn_in, cx);
            self.page.load(&html);
            self.opened.html = html;
            cx.notify();
        }
    }

    fn copy(&mut self, cx: &mut Context<Self>) {
        cx.write_to_clipboard(ClipboardItem::new_string(self.opened.code.clone()));
        let said = cx.l10n().desktop_code_copied();
        conduit_components::announce::announce(
            said,
            conduit_components::announce::Priority::Medium,
            cx,
        );
        self.copied = true;
        self._reset = Some(cx.spawn(async move |this: WeakEntity<Self>, cx| {
            cx.background_executor()
                .timer(Duration::from_millis(1500))
                .await;
            this.update(cx, |s, cx| {
                s.copied = false;
                cx.notify();
            })
            .ok();
        }));
        cx.notify();
    }

    /// Save…: the block as a file, where the save panel says (in
    /// Downloads at first, named after the chat).
    fn save(&mut self, cx: &mut Context<Self>) {
        let stem = self
            .opened
            .subtitle
            .clone()
            .unwrap_or_else(|| self.opened.title.clone());
        let this = cx.entity().downgrade();
        super::save_code(
            self.opened.kind,
            &stem,
            self.opened.code.clone(),
            move |failed, cx| {
                this.update(cx, |s, cx| {
                    s.save_failed = failed;
                    cx.notify();
                })
                .ok();
            },
            cx,
        );
    }

    /// Whether there is a page yet: the browser's would stay without one.
    fn has_page(&self, cx: &mut App) -> bool {
        let Opened {
            page, kind, code, ..
        } = &self.opened;
        page.rule().is_some() && mermaid::settled(*kind, code, self.drawn_in.dark, cx)
    }

    /// Open in Browser: the same sandboxed, network-less page.
    fn open_in_browser(&mut self, cx: &mut Context<Self>) {
        if !self.has_page(cx) {
            return;
        }
        self.browser_failed = !super::open_in_browser(&self.opened.title, &self.opened.html, cx);
        cx.notify();
    }
}

impl Render for PreviewWindow {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let now = match self.follows {
            true => super::PreviewTheme::from_theme(cx.conduit()),
            false => self.drawn_in.clone(),
        };
        if now != self.drawn_in || self.stage(&now, cx) != self.stage {
            let html = self.document(&now, cx);
            self.stage = self.stage(&now, cx);
            self.page.load(&html);
            self.opened.html = html;
            self.drawn_in = now;
        }
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let l10n = cx.l10n().clone();
        let this = cx.entity().downgrade();
        let act = |f: fn(&mut PreviewWindow, &mut Context<PreviewWindow>)| {
            let this = this.clone();
            Rc::new(
                move |_: &gpui_kit::ClickEvent, _: &mut Window, cx: &mut App| {
                    this.update(cx, f).ok();
                },
            ) as conduit_components::views::kit::ClickHandler
        };
        // A unified toolbar, as Preview's and Safari's: the title with
        // the chat under it beside the traffic lights, the commands at
        // the trailing edge.
        let heading = div()
            .flex()
            .flex_col()
            .min_w_0()
            .child(
                div()
                    .truncate()
                    .text_size(px(m.control))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(r.text)
                    .child(SharedString::from(self.opened.title.clone())),
            )
            .when_some(self.opened.subtitle.clone(), |d, sub| {
                d.child(
                    div()
                        .id("preview-subtitle")
                        .truncate()
                        .text_size(px(m.small))
                        .text_color(r.text_subtle)
                        .child(SharedString::from(sub)),
                )
            });
        let toolbar = div()
            .id("preview-toolbar")
            .role(Role::Toolbar)
            .flex()
            .flex_none()
            .items_center()
            .gap(px(4.))
            .when(self.save_failed || self.browser_failed, |d| {
                let said = if self.browser_failed {
                    l10n.desktop_embed_load_failed()
                } else {
                    l10n.desktop_preview_save_failed()
                };
                d.child(
                    div()
                        .id("preview-save-failed")
                        .role(Role::Status)
                        .pr(px(6.))
                        .text_size(px(m.small))
                        .text_color(r.danger)
                        .says(SharedString::from(said)),
                )
            })
            .child(
                IconButton::new(
                    "preview-copy",
                    if self.copied {
                        IconName::Check
                    } else {
                        IconName::Copy
                    },
                    l10n.desktop_preview_copy_code(),
                )
                .size(30., 16.)
                .round()
                .tooltip(if self.copied {
                    l10n.desktop_copied()
                } else {
                    l10n.desktop_preview_copy_code()
                })
                .on_click(act(Self::copy)),
            )
            .child(
                IconButton::new(
                    "preview-save",
                    IconName::Download,
                    l10n.desktop_preview_save(),
                )
                .size(30., 16.)
                .round()
                .on_click(act(Self::save)),
            )
            .child(
                IconButton::new(
                    "preview-open-in-browser",
                    IconName::Globe,
                    l10n.desktop_preview_open_in_browser(),
                )
                .size(30., 16.)
                .round()
                .disabled(!self.has_page(cx))
                .on_click(act(Self::open_in_browser)),
            );
        div()
            .size_full()
            .flex()
            .flex_col()
            .bg(r.window)
            .child(
                drag_region("preview-titlebar")
                    .h(px(TOOLBAR_HEIGHT))
                    .flex_none()
                    .flex()
                    .items_center()
                    .gap(px(12.))
                    .pl(px(TRAFFIC_LIGHTS_WIDTH + 6.))
                    .pr(px(12.))
                    .child(div().flex_1().min_w_0().child(heading))
                    .child(toolbar),
            )
            .child(if self.refused {
                div()
                    .id("preview-refused")
                    .role(Role::Status)
                    .flex_1()
                    .p(px(20.))
                    .text_size(px(m.body))
                    .text_color(r.text_subtle)
                    .says(SharedString::from(l10n.desktop_embed_load_failed()))
                    .into_any_element()
            } else {
                div()
                    .flex_1()
                    .min_h_0()
                    .child(self.webview.clone())
                    .into_any_element()
            })
    }
}

pub fn open(
    opened: Opened,
    theme: &super::PreviewTheme,
    follows: bool,
    cx: &mut App,
) -> Option<gpui_kit::AnyWindowHandle> {
    let title = opened.title.clone();
    let html = opened.html.clone();
    // The page's background, so nothing flashes white while it loads.
    let bg = {
        let hex = theme.background.trim_start_matches('#');
        let byte = |i: usize| u8::from_str_radix(&hex[i..i + 2], 16).unwrap_or(0);
        (byte(0), byte(2), byte(4), 255)
    };
    let bounds = Bounds::centered(None, size(px(860.), px(640.)), cx);
    let mut options = conduit_components::window::window_options(&title, bounds, false, true);
    options.window_bounds = Some(WindowBounds::Windowed(bounds));
    options.window_min_size = Some(size(px(360.), px(280.)));
    let drawn_in = theme.clone();
    let stage = mermaid::stage(opened.kind, &opened.code, theme.dark, cx);
    let opened = open_window_clear_root(options, cx, |window, cx| {
        let builder = wry::WebViewBuilder::new()
            .with_incognito(true)
            .with_devtools(false)
            .with_background_color(bg)
            .with_initialization_script_for_main_only(held_page::frame_scripts(), false)
            // Only the document itself (and its about:srcdoc frame).
            .with_navigation_handler(|url: String| super::own_document(&url))
            .with_new_window_req_handler(|_, _| wry::NewWindowResponse::Deny);
        let builder = crate::views::chat::dropped_files::keep_from_page(builder);
        let webview = cx.new(|cx| {
            let webview =
                WebView::build(builder, window, cx).expect("a WKWebView always builds on macOS");
            crate::shell::web_media::guard(webview.raw());
            webview
        });
        let guard = web_guard::guard(webview.read(cx).raw(), |_| {});
        let page = held_page::hold(webview.read(cx).raw(), &held_page::host_rules(&[], &[]));
        page.load(&html);
        let refused = page.refused();
        let session = cx
            .try_global::<crate::AppState>()
            .map(|state| state.stores.session.clone());
        let chat = opened.page.chat();
        let asks = opened
            .page
            .waits(cx)
            .then(|| super::server_rule::wait(cx))
            .flatten();
        cx.new(|cx| PreviewWindow {
            _asks: asks,
            _rule: session
                .map(|session| {
                    cx.observe(&session, |this: &mut PreviewWindow, _, cx| {
                        this.look_for_rule(cx)
                    })
                })
                .into_iter()
                .chain(chat.map(|chat| {
                    cx.observe(&chat, |this: &mut PreviewWindow, _, cx| {
                        this.look_for_rule(cx)
                    })
                }))
                .collect(),
            drawn_in,
            stage,
            opened,
            webview,
            _guard: guard,
            page,
            refused: false,
            _held: refused.map(|refused| {
                cx.spawn(async move |this: WeakEntity<PreviewWindow>, cx| {
                    if refused.await.is_ok() {
                        this.update(cx, |s, cx| {
                            s.refused = true;
                            // Out of the tree alone, it would stay where
                            // it was last drawn, over the words.
                            s.webview.update(cx, |view, _| view.hide());
                            cx.notify();
                        })
                        .ok();
                    }
                })
            }),
            copied: false,
            save_failed: false,
            browser_failed: false,
            follows,
            _reset: None,
        })
    });
    match opened {
        Ok((handle, _)) => Some(handle),
        Err(e) => {
            log::error!("could not open a preview: {e}");
            None
        }
    }
}
