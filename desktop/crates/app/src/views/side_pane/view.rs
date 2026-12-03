//! The side pane's view on the Mac (see the module notes in `mod.rs`).

use std::hash::{Hash, Hasher};
use std::rc::Rc;
use std::time::Duration;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::IconButton;
use conduit_components::window::{TOOLBAR_HEIGHT, drag_region};
use conduit_protocol::ArtifactKindDto;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, ClipboardItem, Context, CursorStyle, Entity, MouseButton, MouseDownEvent,
    MouseMoveEvent, MouseUpEvent, Role, SharedString, Subscription, Task, WeakEntity, Window,
    canvas, div, px,
};

use super::artifacts::{Block, Selection, Showing};
use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::chat::{ChatStore, ChatStoreEvent, ShownArtifact};
use crate::stores::layout::LayoutStore;
use crate::stores::settings::SettingsStore;
use crate::views::chat::inline_web::{InlineWebView, inline_web_fill};
use crate::views::chat::preview::{self, PreviewKind, PreviewTheme};

/// What the pane shows, ready to draw and act on.
struct Shown {
    /// What its page is called (HTML Preview, Diagram Preview, …).
    title: String,
    kind: PreviewKind,
    /// The language Open in Window previews it as.
    lang: String,
    /// What Copy Code copies and Save… saves.
    code: String,
    /// An HTML artifact: a white page whatever the window's mode, as the
    /// web's Artifacts panel shows it (the page sets a white background).
    light: bool,
}

/// Which chat store, at which revisions, a list of artifacts was read from.
type EntriesKey = (gpui_kit::EntityId, (u64, u64));

/// A toolbar button's effect on the pane.
type PaneAction = Rc<dyn Fn(&mut SidePane, &mut Context<SidePane>)>;

pub struct SidePane {
    stores: Stores,
    settings: Entity<SettingsStore>,
    layout: Entity<LayoutStore>,
    /// The chat the window shows, and its artifact events.
    chat: Option<Entity<ChatStore>>,
    _chat_events: Vec<Subscription>,
    selection: Selection,
    /// The chat's artifacts, read at its store's revisions.
    entries: Option<(EntriesKey, Rc<Vec<ShownArtifact>>)>,
    /// The page's document, by what it was made from.
    document: Option<(u64, Rc<String>)>,
    /// The page, while the pane is drawn.
    web: Option<Rc<InlineWebView>>,
    /// The document it holds (a hash): it loads again only when this
    /// changes.
    loaded: Option<u64>,
    copied: bool,
    save_failed: bool,
    /// The leading edge is being dragged.
    resizing: bool,
    _reset: Option<Task<()>>,
    _subscriptions: Vec<Subscription>,
}

impl SidePane {
    pub fn new(
        stores: Stores,
        settings: Entity<SettingsStore>,
        layout: Entity<LayoutStore>,
        cx: &mut Context<Self>,
    ) -> Self {
        let subscriptions = vec![
            cx.observe(&layout, |this, layout, cx| {
                // Closed: the page stops (dropped, not hidden).
                if !layout.read(cx).state.side_pane_open {
                    this.release();
                }
                cx.notify();
            }),
            cx.observe(&stores.palette, |_, _, cx| cx.notify()),
        ];
        Self {
            stores,
            settings,
            layout,
            chat: None,
            _chat_events: vec![],
            selection: Selection::default(),
            entries: None,
            document: None,
            web: None,
            loaded: None,
            copied: false,
            save_failed: false,
            resizing: false,
            _reset: None,
            _subscriptions: subscriptions,
        }
    }

    /// The chat the window shows now (`None`: none). Another one empties
    /// the pane at once: nothing of the last chat stays, and nothing it
    /// started (an answer still streaming there) reaches this pane.
    pub fn bind(&mut self, chat: Option<Entity<ChatStore>>, cx: &mut Context<Self>) {
        if self.chat.as_ref().map(Entity::entity_id) == chat.as_ref().map(Entity::entity_id) {
            return;
        }
        self.release();
        self.save_failed = false;
        self._chat_events = chat
            .as_ref()
            .map(|store| {
                vec![
                    cx.subscribe(store, |this, store, event, cx| {
                        if let ChatStoreEvent::ArtifactCompleted { .. } = event {
                            this.artifact_completed(&store, cx);
                        }
                    }),
                    // Its artifacts follow the chat as it changes.
                    cx.observe(store, |_, _, cx| cx.notify()),
                ]
            })
            .unwrap_or_default();
        self.chat = chat;
        self.entries = None;
        let len = self.entries(cx).len();
        self.selection.reset(len);
        cx.notify();
    }

    /// Drops the page: the pane is closed or not drawn.
    pub fn release(&mut self) {
        self.web = None;
        self.loaded = None;
        self.resizing = false;
    }

    /// An answer streaming in the chat shown here completed an artifact:
    /// the pane opens by itself on the newest when Detect Artifacts
    /// Automatically is on for this chat. Focus stays where it is.
    fn artifact_completed(&mut self, store: &Entity<ChatStore>, cx: &mut Context<Self>) {
        if self.chat.as_ref().map(Entity::entity_id) != Some(store.entity_id()) {
            return;
        }
        if !detects_artifacts(store, &self.settings, cx) {
            return;
        }
        let len = self.entries(cx).len();
        self.selection.reset(len);
        self.layout
            .update(cx, |l, cx| l.set_side_pane_open(true, cx));
        cx.notify();
    }

    /// Preview on a code block of row `key`: the pane opens on the
    /// artifact holding it, or on the block alone.
    pub fn show_block(&mut self, key: &str, lang: &str, code: &str, cx: &mut Context<Self>) {
        let Some(kind) = preview::preview_kind(lang) else {
            return;
        };
        let entries = self.entries(cx);
        self.selection.show_block(
            &entries,
            Block {
                key: key.to_string(),
                kind,
                lang: lang.to_string(),
                code: code.to_string(),
            },
        );
        self.save_failed = false;
        self.layout
            .update(cx, |l, cx| l.set_side_pane_open(true, cx));
        cx.notify();
    }

    /// The chat's artifacts, as the window shows the chat; read again only
    /// when its store changed.
    fn entries(&mut self, cx: &App) -> Rc<Vec<ShownArtifact>> {
        let Some(store) = &self.chat else {
            return Rc::default();
        };
        let key = (store.entity_id(), store.read(cx).revisions());
        match &self.entries {
            Some((at, list)) if *at == key => list.clone(),
            _ => {
                let list = Rc::new(store.read(cx).artifacts());
                self.entries = Some((key, list.clone()));
                list
            }
        }
    }

    fn shown(&self, entries: &[ShownArtifact], cx: &App) -> Option<Shown> {
        let l10n = cx.l10n();
        let title = |kind| match kind {
            PreviewKind::Html => l10n.desktop_preview_html_title(),
            PreviewKind::Mermaid => l10n.desktop_preview_diagram_title(),
            PreviewKind::Chart => l10n.desktop_preview_chart_title(),
        };
        match self.selection.showing() {
            Showing::Nothing => None,
            Showing::Artifact(i) => {
                let a = &entries.get(i)?.artifact;
                Some(Shown {
                    title: title(PreviewKind::Html),
                    kind: PreviewKind::Html,
                    lang: match a.kind {
                        ArtifactKindDto::Svg => "svg".into(),
                        _ => "html".into(),
                    },
                    code: a.content.clone(),
                    light: a.kind == ArtifactKindDto::Html,
                })
            }
            Showing::Block(b) => Some(Shown {
                title: title(b.kind),
                kind: b.kind,
                lang: b.lang,
                code: b.code,
                light: false,
            }),
        }
    }

    fn chat_title(&self, cx: &App) -> Option<String> {
        let store = self.chat.as_ref()?.read(cx);
        store
            .title()
            .map(|t| t.trim().to_string())
            .filter(|t| !t.is_empty())
    }

    fn step(&mut self, by: isize, cx: &mut Context<Self>) {
        self.selection.step(by);
        self.save_failed = false;
        cx.notify();
    }

    fn copy(&mut self, code: String, cx: &mut Context<Self>) {
        cx.write_to_clipboard(ClipboardItem::new_string(code));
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

    fn save(&mut self, shown: &Shown, cx: &mut Context<Self>) {
        let stem = self.chat_title(cx).unwrap_or_else(|| shown.title.clone());
        let this = cx.entity().downgrade();
        preview::save_code(
            shown.kind,
            &stem,
            shown.code.clone(),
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

    /// Open in Window: the page moves to a Preview window of its own.
    fn open_in_window(&mut self, shown: &Shown, cx: &mut Context<Self>) {
        let subtitle = self.chat_title(cx);
        if preview::open_preview_titled(&shown.lang, &shown.code, subtitle, cx).is_some() {
            self.layout
                .update(cx, |l, cx| l.set_side_pane_open(false, cx));
        }
    }

    fn close(&mut self, cx: &mut Context<Self>) {
        self.layout
            .update(cx, |l, cx| l.set_side_pane_open(false, cx));
    }

    /// The page for `shown`, built or loaded again when its document
    /// changed.
    fn page(
        &mut self,
        shown: &Shown,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<Rc<InlineWebView>> {
        let theme = page_theme(shown, cx);
        let hash = {
            let mut h = std::collections::hash_map::DefaultHasher::new();
            (
                shown.kind as u8,
                &shown.code,
                &theme.background,
                &theme.text,
                theme.dark,
            )
                .hash(&mut h);
            h.finish()
        };
        let document = match &self.document {
            Some((at, doc)) if *at == hash => doc.clone(),
            _ => {
                let doc = Rc::new(preview::preview_document(shown.kind, &shown.code, &theme));
                self.document = Some((hash, doc.clone()));
                doc
            }
        };
        match &self.web {
            Some(web) if self.loaded != Some(hash) => {
                let _ = web.webview().load_html(&document);
                self.loaded = Some(hash);
            }
            Some(_) => {}
            None => {
                let bg = {
                    let hex = theme.background.trim_start_matches('#');
                    let byte = |i: usize| u8::from_str_radix(&hex[i..i + 2], 16).unwrap_or(0);
                    (byte(0), byte(2), byte(4), 255)
                };
                let builder = wry::WebViewBuilder::new()
                    .with_incognito(true)
                    .with_devtools(false)
                    .with_background_color(bg)
                    .with_html(document.as_str())
                    // Only the document itself (and its about:srcdoc frame).
                    .with_navigation_handler(|url: String| {
                        url.starts_with("about:") || url.starts_with("data:")
                    })
                    .with_new_window_req_handler(|_, _| wry::NewWindowResponse::Deny);
                self.web = InlineWebView::new(builder, window);
                self.loaded = self.web.as_ref().map(|_| hash);
            }
        }
        self.web.clone()
    }

    /// The pane, `width` wide.
    pub fn element(
        &mut self,
        width: f32,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let l10n = cx.l10n().clone();
        let entries = self.entries(cx);
        if let Some(store) = &self.chat {
            let store = store.read(cx);
            self.selection
                .sync(&entries, |key| store.row_for_key(key).is_some());
        }
        let shown = self.shown(&entries, cx);
        let this = cx.entity().downgrade();
        let act = |f: PaneAction| {
            let this = this.clone();
            Rc::new(
                move |_: &gpui_kit::ClickEvent, _: &mut Window, cx: &mut App| {
                    let f = f.clone();
                    this.update(cx, move |s, cx| f(s, cx)).ok();
                },
            ) as conduit_components::views::kit::ClickHandler
        };

        // The arrows and where they stand, as the answer rows' versions.
        let len = entries.len();
        let position = self.selection.index();
        let arrows = (len > 0).then(|| {
            let at = position.map_or(0, |i| i + 1);
            div()
                .flex()
                .items_center()
                .gap(px(2.))
                .child(
                    IconButton::new(
                        "side-pane-previous",
                        IconName::ChevronLeft,
                        l10n.desktop_previous_preview(),
                    )
                    .size(28., 14.)
                    .round()
                    .disabled(position == Some(0))
                    .on_click(act(Rc::new(|s, cx| s.step(-1, cx)))),
                )
                .when(at > 0, |d| {
                    let said = l10n.desktop_preview_position(at as i64, len as i64);
                    d.child(
                        div()
                            .id("side-pane-position")
                            .role(Role::Status)
                            .aria_label(SharedString::from(said))
                            .text_size(px(m.small))
                            .text_color(r.text_subtle)
                            .child(SharedString::from(
                                l10n.desktop_preview_position(at as i64, len as i64),
                            )),
                    )
                })
                .child(
                    IconButton::new(
                        "side-pane-next",
                        IconName::ChevronRight,
                        l10n.desktop_next_preview(),
                    )
                    .size(28., 14.)
                    .round()
                    .disabled(position.is_some_and(|i| i + 1 >= len))
                    .on_click(act(Rc::new(|s, cx| s.step(1, cx)))),
                )
        });

        let commands = shown.as_ref().map(|shown| {
            let code = shown.code.clone();
            let for_save = Shown {
                title: shown.title.clone(),
                kind: shown.kind,
                lang: shown.lang.clone(),
                code: shown.code.clone(),
                light: shown.light,
            };
            let for_window = Shown {
                title: shown.title.clone(),
                kind: shown.kind,
                lang: shown.lang.clone(),
                code: shown.code.clone(),
                light: shown.light,
            };
            let theme = page_theme(shown, cx);
            let (browser_kind, browser_code) = (shown.kind, shown.code.clone());
            let browser_title = shown.title.clone();
            let for_save = Rc::new(for_save);
            let for_window = Rc::new(for_window);
            div()
                .flex()
                .items_center()
                .gap(px(2.))
                .child(
                    IconButton::new(
                        "side-pane-copy",
                        if self.copied {
                            IconName::Check
                        } else {
                            IconName::Copy
                        },
                        l10n.desktop_preview_copy_code(),
                    )
                    .size(28., 15.)
                    .round()
                    .tooltip(if self.copied {
                        l10n.desktop_copied()
                    } else {
                        l10n.desktop_preview_copy_code()
                    })
                    .on_click(act(Rc::new(move |s, cx| s.copy(code.clone(), cx)))),
                )
                .child(
                    IconButton::new(
                        "side-pane-save",
                        IconName::Download,
                        l10n.desktop_preview_save(),
                    )
                    .size(28., 15.)
                    .round()
                    .on_click(act(Rc::new(move |s, cx| s.save(&for_save, cx)))),
                )
                .child(
                    IconButton::new(
                        "side-pane-open-in-browser",
                        IconName::Globe,
                        l10n.desktop_preview_open_in_browser(),
                    )
                    .size(28., 15.)
                    .round()
                    .on_click(Rc::new(move |_, _, cx| {
                        let document =
                            preview::preview_document(browser_kind, &browser_code, &theme);
                        preview::open_in_browser(&browser_title, &document, cx)
                    })),
                )
                .child(
                    IconButton::new(
                        "side-pane-open-in-window",
                        IconName::AppWindow,
                        l10n.desktop_open_in_window(),
                    )
                    .size(28., 15.)
                    .round()
                    .on_click(act(Rc::new(move |s, cx| s.open_in_window(&for_window, cx)))),
                )
        });

        let toolbar = drag_region("side-pane-toolbar")
            .role(Role::Toolbar)
            .h(px(TOOLBAR_HEIGHT))
            .flex_none()
            .flex()
            .items_center()
            .gap(px(6.))
            .px(px(10.))
            .when_some(arrows, |d, a| d.child(a))
            .child(div().flex_1())
            .when_some(commands, |d, c| d.child(c))
            .child(
                IconButton::new("side-pane-close", IconName::X, l10n.desktop_close_pane())
                    .size(28., 15.)
                    .round()
                    .on_click(act(Rc::new(|s, cx| s.close(cx)))),
            );

        // The page, unless something GPUI draws would lie under it: the
        // palette over the window, or the edge being dragged (the mouse
        // must reach GPUI, not the page).
        let covered = self.stores.palette.read(cx).open || self.resizing;
        let body: AnyElement = match &shown {
            Some(shown) if !covered => match self.page(shown, window, cx) {
                Some(web) => inline_web_fill(web),
                None => div().size_full().into_any_element(),
            },
            Some(_) => div().size_full().into_any_element(),
            None => {
                self.release();
                div()
                    .id("side-pane-empty")
                    .size_full()
                    .flex()
                    .flex_col()
                    .justify_center()
                    .px(px(24.))
                    .child(
                        div()
                            .w_full()
                            .text_size(px(m.body))
                            .text_color(r.text_subtle)
                            .text_center()
                            .child(SharedString::from(l10n.desktop_no_preview())),
                    )
                    .into_any_element()
            }
        };
        if covered {
            self.release();
        }

        let save_failed = self.save_failed.then(|| {
            div()
                .id("side-pane-save-failed")
                .role(Role::Status)
                .px(px(12.))
                .pb(px(6.))
                .text_size(px(m.small))
                .text_color(r.danger)
                .child(SharedString::from(l10n.desktop_preview_save_failed()))
        });

        // The leading edge: drag to resize. While it is held, the window
        // follows the mouse (the page is down, so moves reach GPUI).
        let edge = div()
            .id("side-pane-edge")
            .role(Role::Splitter)
            .aria_label(SharedString::from(l10n.desktop_resize_side_pane()))
            .absolute()
            .top_0()
            .bottom_0()
            .left(px(-3.))
            .w(px(6.))
            .cursor(CursorStyle::ResizeLeftRight)
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|this, _: &MouseDownEvent, _, cx| {
                    this.resizing = true;
                    cx.notify();
                }),
            );
        let tracker = self.resizing.then(|| {
            let pane = cx.entity().downgrade();
            let layout = self.layout.clone();
            canvas(
                |_, _, _| {},
                move |_, _, window, _| {
                    let (pane, layout) = (pane.clone(), layout.clone());
                    window.on_mouse_event(move |e: &MouseMoveEvent, phase, window, cx| {
                        if !phase.bubble() {
                            return;
                        }
                        let right = f32::from(window.viewport_size().width);
                        let width = right - f32::from(e.position.x);
                        layout.update(cx, |l, cx| l.set_side_pane_width(width, cx));
                    });
                    window.on_mouse_event(move |_: &MouseUpEvent, phase, _, cx| {
                        if phase.bubble() {
                            pane.update(cx, |p, cx| {
                                p.resizing = false;
                                cx.notify();
                            })
                            .ok();
                        }
                    });
                },
            )
            .absolute()
            .size_0()
        });

        div()
            .id("side-pane")
            .role(Role::Group)
            .aria_label(SharedString::from(
                shown
                    .as_ref()
                    .map_or_else(|| l10n.desktop_preview(), |s| s.title.clone()),
            ))
            .relative()
            .w(px(width))
            .h_full()
            .flex_none()
            .flex()
            .flex_col()
            .bg(r.content)
            .border_l_1()
            .border_color(r.border)
            .child(toolbar)
            .children(save_failed)
            .child(div().flex_1().min_h_0().child(body))
            .child(edge)
            .children(tracker)
            .into_any_element()
    }
}

/// The colours `shown`'s page is drawn in.
fn page_theme(shown: &Shown, cx: &App) -> PreviewTheme {
    if shown.light {
        PreviewTheme::plain(false)
    } else {
        PreviewTheme::from_theme(cx.conduit())
    }
}

/// Whether Detect Artifacts Automatically is on for `store`'s chat: an
/// Open WebUI account's chat follows the account's own setting (shared with
/// the web), any other the one kept on this Mac.
fn detects_artifacts(
    store: &Entity<ChatStore>,
    settings: &Entity<SettingsStore>,
    cx: &App,
) -> bool {
    let account = store
        .read(cx)
        .detail
        .as_ref()
        .is_some_and(|d| d.abilities.open_web_ui);
    if account {
        crate::stores::interface::InterfaceStore::applied(cx).detect_artifacts
    } else {
        settings.read(cx).prefs.desktop.detect_artifacts
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{ArtifactDto, ChatResult, Event, TurnBlocks, methods};
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::stores::chat::Subscribe;
    use crate::stores::rpc::fake::FakeDaemon;

    fn chat_store(daemon: &FakeDaemon, id: &str, cx: &mut TestAppContext) -> Entity<ChatStore> {
        chat_store_of(daemon, id, ChatResult { chat: None }, cx)
    }

    fn chat_store_of(
        daemon: &FakeDaemon,
        id: &str,
        result: ChatResult,
        cx: &mut TestAppContext,
    ) -> Entity<ChatStore> {
        daemon.returns::<methods::ChatsGet>(result);
        let subscribe: Subscribe = Rc::new(|_, _| {});
        let rpc = daemon.rpc();
        let id = id.to_string();
        let store = cx.new(|cx| ChatStore::new(rpc, subscribe, id, cx));
        cx.run_until_parked();
        store
    }

    /// An answer streaming in `chat` with `n` artifacts so far.
    fn frame(chat: &str, n: usize) -> Event {
        Event::TurnBlocks(TurnBlocks {
            chat_id: chat.into(),
            message_id: format!("{chat}-answer"),
            blocks: vec![],
            artifacts: (0..n)
                .map(|i| ArtifactDto {
                    kind: ArtifactKindDto::Html,
                    content: format!("<p>{i}</p>"),
                })
                .collect(),
            tasks: None,
        })
    }

    /// The pane belongs to the chat the window shows: an answer still
    /// streaming in the chat left behind never opens it, and with Detect
    /// Artifacts Automatically off nothing opens it by itself.
    #[gpui_kit::test]
    fn only_the_chat_shown_opens_the_pane_and_only_with_the_switch_on(cx: &mut TestAppContext) {
        let scratch = tempfile::tempdir().unwrap();
        let daemon = FakeDaemon::new();
        let (settings, layout, pane, interface) = cx.update(|cx| {
            let stores = Stores::for_test(daemon.rpc(), scratch.path(), cx);
            crate::install_state_for_test(stores.clone(), cx);
            let interface = stores.interface.clone();
            let settings =
                cx.new(|_| SettingsStore::load(scratch.path().join("prefs.json"), false, vec![]));
            let layout = cx.new(|_| LayoutStore::load(scratch.path().join("window-state.json")));
            let pane = {
                let (settings, layout) = (settings.clone(), layout.clone());
                cx.new(|cx| SidePane::new(stores, settings, layout, cx))
            };
            (settings, layout, pane, interface)
        });
        let open = |cx: &mut TestAppContext| layout.read_with(cx, |l, _| l.state.side_pane_open);
        let first = chat_store(&daemon, "c1", cx);
        let second = chat_store(&daemon, "c2", cx);
        let stream = |store: &Entity<ChatStore>, chat: &str, n: usize, cx: &mut TestAppContext| {
            store.update(cx, |s, cx| s.on_event(&frame(chat, n), cx));
            cx.run_until_parked();
        };

        pane.update(cx, |p, cx| p.bind(Some(first.clone()), cx));
        stream(&first, "c1", 1, cx);
        assert!(
            !open(cx),
            "what the answer had when first heard is not news"
        );
        stream(&first, "c1", 2, cx);
        assert!(open(cx));

        layout.update(cx, |l, cx| l.set_side_pane_open(false, cx));
        pane.update(cx, |p, cx| p.bind(Some(second.clone()), cx));
        stream(&first, "c1", 3, cx);
        assert!(!open(cx), "the chat left behind opened the pane");

        settings.update(cx, |s, cx| {
            s.set_desktop(|d| d.detect_artifacts = false, cx)
        });
        stream(&second, "c2", 1, cx);
        stream(&second, "c2", 2, cx);
        assert!(!open(cx), "opened with the switch off");
        settings.update(cx, |s, cx| s.set_desktop(|d| d.detect_artifacts = true, cx));
        stream(&second, "c2", 3, cx);
        assert!(open(cx));

        // An Open WebUI account's chat follows the account's switch, off
        // there while this Mac's copy is on.
        daemon.returns::<methods::SettingsInterface>(conduit_protocol::InterfaceSettingsDto {
            available: true,
            detect_artifacts: false,
            ..Default::default()
        });
        interface.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        let detail: conduit_protocol::ChatDetail = serde_json::from_value(serde_json::json!({
            "summary": {"id": "c3", "title": "A chat", "updatedAtMs": 1},
            "abilities": {"openWebUi": true},
        }))
        .unwrap();
        let account_chat = chat_store_of(&daemon, "c3", ChatResult { chat: Some(detail) }, cx);
        layout.update(cx, |l, cx| l.set_side_pane_open(false, cx));
        pane.update(cx, |p, cx| p.bind(Some(account_chat.clone()), cx));
        stream(&account_chat, "c3", 1, cx);
        stream(&account_chat, "c3", 2, cx);
        assert!(!open(cx), "the account's switch is off");
    }
}
