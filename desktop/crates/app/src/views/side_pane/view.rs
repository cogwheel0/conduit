//! The side pane's view on the Mac (see the module notes in `mod.rs`).

use std::hash::{Hash, Hasher};
use std::rc::Rc;
use std::time::Duration;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::announce::Says as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::IconButton;
use conduit_components::window::{TOOLBAR_HEIGHT, drag_region};
use conduit_protocol::ArtifactKindDto;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, ClipboardItem, Context, Entity, Role, SharedString, Subscription, Task,
    WeakEntity, Window, div, px,
};

use super::artifacts::{Block, Selection, Showing};
use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::chat::{ChatStore, ChatStoreEvent, ShownArtifact};
use crate::stores::layout::LayoutStore;
use crate::stores::settings::SettingsStore;
use crate::views::chat::diagrams::fenced_codes;
use crate::views::chat::inline_web::{InlineWebView, inline_web_fill};
use crate::views::chat::made_artifact_chip::name_of;
use crate::views::chat::preview::{self, PreviewKind, PreviewTheme};
use crate::views::chat::rows::drawn_texts;

mod made;
use made::MadePage;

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

/// What a block-on-screen answer was asked for: the chat's revisions, the
/// block's key and its code.
type BlockCheck = ((u64, u64), String, String);

/// A toolbar button's effect on the pane.
type PaneAction = Rc<dyn Fn(&mut SidePane, &mut Context<SidePane>)>;

/// Whether the chat the pane is bound to is on screen now.
pub type OnScreen = Rc<dyn Fn(&App) -> bool>;

pub struct SidePane {
    stores: Stores,
    on_screen: OnScreen,
    settings: Entity<SettingsStore>,
    layout: Entity<LayoutStore>,
    /// The chat the window shows, and its artifact events.
    chat: Option<Entity<ChatStore>>,
    _chat_events: Vec<Subscription>,
    selection: Selection,
    /// A page the model made, in place of the selection.
    made: Option<(Entity<MadePage>, Subscription)>,
    /// The chat's artifacts, read at its store's revisions.
    entries: Option<(EntriesKey, Rc<Vec<ShownArtifact>>)>,
    /// The page's document, by what it was made from.
    document: Option<(u64, Rc<String>)>,
    /// Whether the block shown alone is still on screen, as last asked.
    block_checked: Option<(BlockCheck, bool)>,
    /// The page, while the pane is drawn.
    web: Option<Rc<InlineWebView>>,
    /// The document it holds (a hash): it loads again only when this
    /// changes.
    loaded: Option<u64>,
    /// The document that is not shown, as its web view could not be held to
    /// what it may reach.
    refused: Option<u64>,
    _held: Option<Task<()>>,
    copied: bool,
    /// What a Save… that failed saved (kind and text): said while the
    /// pane shows that very thing.
    save_failed: Option<(PreviewKind, String)>,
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
        on_screen: OnScreen,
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
            cx.observe(&stores.accounts, |this, _, cx| this.drop_ended(cx)),
        ];
        Self {
            stores,
            on_screen,
            settings,
            layout,
            chat: None,
            _chat_events: vec![],
            selection: Selection::default(),
            made: None,
            entries: None,
            document: None,
            block_checked: None,
            web: None,
            loaded: None,
            refused: None,
            _held: None,
            copied: false,
            save_failed: None,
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
        self.drop_ended(cx);
        self.release();
        self.save_failed = None;
        self._chat_events = chat
            .as_ref()
            .map(|store| {
                vec![
                    cx.subscribe(store, |this, store, event, cx| {
                        if let ChatStoreEvent::ArtifactCompleted { key, .. } = event {
                            this.artifact_completed(&store, key, cx);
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

    /// The pane is closed or not drawn: its page stops, and a drag of its
    /// edge ends.
    pub fn release(&mut self) {
        self.drop_page();
        self.made = None;
        self.resizing = false;
    }

    /// Drops the page (it stops) while the pane stays: a drag of the edge
    /// under way goes on.
    fn drop_page(&mut self) {
        self.web = None;
        self.loaded = None;
        self.refused = None;
        self._held = None;
    }

    /// An answer streaming in the chat shown here completed an artifact:
    /// the pane opens by itself on that answer's newest when Detect
    /// Artifacts Automatically is on for this chat, and only while the chat
    /// is on screen. Focus stays where it is.
    fn artifact_completed(&mut self, store: &Entity<ChatStore>, key: &str, cx: &mut Context<Self>) {
        if self.chat.as_ref().map(Entity::entity_id) != Some(store.entity_id()) {
            return;
        }
        // Not over a page the user opened.
        let taken = self.made.is_some();
        if taken || !(self.on_screen)(cx) || !detects_artifacts(store, &self.settings, cx) {
            return;
        }
        let entries = self.entries(cx);
        self.selection.show_newest_of(&entries, key);
        self.save_failed = None;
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
        // The answer's key in its one form, as the list, the completions and
        // the on-screen check have it.
        let key = self
            .chat
            .as_ref()
            .map_or_else(|| key.to_string(), |c| c.read(cx).artifact_key(key));
        self.selection.show_block(
            &entries,
            Block {
                key,
                kind,
                lang: lang.to_string(),
                code: code.to_string(),
            },
        );
        self.made = None;
        self.save_failed = None;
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
        let key = (store.entity_id(), store.read(cx).artifacts_revision());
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
        if self.made.take().is_some() {
            let len = self.entries(cx).len();
            self.selection.reset(len);
        } else {
            self.selection.step(by);
        }
        self.save_failed = None;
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
        let saved = (shown.kind, shown.code.clone());
        preview::save_code(
            shown.kind,
            &stem,
            shown.code.clone(),
            move |failed, cx| {
                this.update(cx, |s, cx| s.save_finished(saved, failed, cx))
                    .ok();
            },
            cx,
        );
    }

    /// A save of `saved` ended: told only if the pane still shows that very
    /// thing as it answers, whatever changed meanwhile (another page chosen
    /// or arriving, another version shown).
    fn save_finished(
        &mut self,
        saved: (PreviewKind, String),
        failed: bool,
        cx: &mut Context<Self>,
    ) {
        if !self.shows(&saved, cx) {
            return;
        }
        self.save_failed = failed.then_some(saved);
        cx.notify();
    }

    /// Whether the pane shows `what` (kind and text) now.
    fn shows(&mut self, what: &(PreviewKind, String), cx: &App) -> bool {
        let entries = self.entries(cx);
        self.shown(&entries, cx)
            .is_some_and(|s| s.kind == what.0 && s.code == what.1)
    }

    /// Open in Window: the page moves to a Preview window of its own.
    /// In the colours the pane drew it in ([`page_theme`]): an HTML artifact
    /// stays a white page in a dark window there too.
    fn open_in_window(&mut self, shown: &Shown, cx: &mut Context<Self>) {
        let subtitle = self.chat_title(cx);
        let theme = page_theme(shown, cx.conduit());
        if preview::open_preview_themed(&shown.lang, &shown.code, subtitle, theme, cx).is_some() {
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
        let theme = page_theme(shown, cx.conduit());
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
        if self.refused == Some(hash) {
            return None;
        }
        match &self.web {
            Some(web) if self.loaded != Some(hash) => {
                web.load(&document);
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
                    // Only the document itself (and its about:srcdoc frame).
                    .with_navigation_handler(|url: String| preview::own_document(&url))
                    .with_new_window_req_handler(|_, _| wry::NewWindowResponse::Deny);
                self.web = InlineWebView::held(builder, window, &[], &[]);
                self.loaded = self.web.as_ref().map(|_| hash);
                if let Some(web) = &self.web {
                    web.load(&document);
                    self._held = web.refused().map(|refused| {
                        cx.spawn(async move |this: gpui_kit::WeakEntity<Self>, cx| {
                            if refused.await.is_ok() {
                                this.update(cx, |s, cx| {
                                    s.refused = s.loaded.take();
                                    s.web = None;
                                    cx.notify();
                                })
                                .ok();
                            }
                        })
                    });
                }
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
        if let Some(store) = self.chat.clone() {
            let store = store.read(cx);
            let checked = &mut self.block_checked;
            self.selection.sync(&entries, |b| {
                // Asked again only when the chat changed.
                let at = (store.revisions(), b.key.clone(), b.code.clone());
                match checked {
                    Some((when, on)) if *when == at => *on,
                    _ => {
                        let on = block_on_screen(store, b);
                        *checked = Some((at, on));
                        on
                    }
                }
            });
        }
        let made = self.made.as_ref().map(|(page, _)| page.clone());
        let shown = self.shown(&entries, cx).filter(|_| made.is_none());
        let shown = shown.map(Rc::new);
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
        let position = self.selection.index().filter(|_| made.is_none());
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

        let commands = shown.clone().map(|shown| {
            // One copy of what is shown for every command; each takes its
            // own only when clicked.
            let theme = page_theme(&shown, cx.conduit());
            let (for_copy, for_save, for_browser, for_window) =
                (shown.clone(), shown.clone(), shown.clone(), shown);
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
                    .on_click(act(Rc::new(move |s, cx| s.copy(for_copy.code.clone(), cx)))),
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
                            preview::preview_document(for_browser.kind, &for_browser.code, &theme);
                        preview::open_in_browser(&for_browser.title, &document, cx);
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
            .child(match &made {
                Some(page) => page.update(cx, |p, cx| p.toolbar(cx)),
                None => div().flex_1().into_any_element(),
            })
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
                None => div()
                    .id("side-pane-refused")
                    .size_full()
                    .p(px(20.))
                    .text_size(px(m.body))
                    .text_color(r.text_subtle)
                    .when(self.refused.is_some(), |d| {
                        d.role(Role::Status)
                            .says(SharedString::from(l10n.desktop_embed_load_failed()))
                    })
                    .into_any_element(),
            },
            Some(_) => div().size_full().into_any_element(),
            None if let Some(page) = &made => page.update(cx, |p, cx| p.body(covered, window, cx)),
            None => {
                self.drop_page();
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
            self.drop_page();
        }

        let failed_here = matches!(
            (&self.save_failed, &shown),
            (Some((kind, code)), Some(s)) if *kind == s.kind && *code == s.code
        );
        let save_failed = failed_here.then(|| {
            div()
                .id("side-pane-save-failed")
                .role(Role::Status)
                .px(px(12.))
                .pb(px(6.))
                .text_size(px(m.small))
                .text_color(r.danger)
                .says(SharedString::from(l10n.desktop_preview_save_failed()))
        });

        // The leading edge: drag to resize, double-click for the default
        // width, keys with Full Keyboard Access. While it is held the page
        // is down, so the moves reach GPUI.
        let edge = {
            use conduit_components::views::split_edge::{Sizes, SplitEdge};
            let content = crate::views::main_window::ContentWidth::of(window, cx);
            let sidebar = crate::views::main_window::SidebarWidth::of(cx)
                * crate::views::main_window::SidebarReveal::of(
                    self.layout.read(cx).state.sidebar_visible,
                    cx,
                );
            let max = content - sidebar - super::CHAT_MIN_WIDTH;
            let (resize, reset) = (self.layout.clone(), self.layout.clone());
            let pane = cx.entity().downgrade();
            div().absolute().top_0().bottom_0().left(px(-3.)).child(
                SplitEdge::new(
                    "side-pane-edge",
                    l10n.desktop_resize_side_pane(),
                    Sizes::After,
                    width,
                    (crate::prefs::SIDE_PANE_MIN_WIDTH, max),
                    crate::prefs::SIDEBAR_WIDTH_STEP,
                    Rc::new(move |w, _, cx| {
                        resize.update(cx, |l, cx| l.set_side_pane_width(w, cx))
                    }),
                    Rc::new(move |_, cx| {
                        reset.update(cx, |l, cx| {
                            l.set_side_pane_width(crate::prefs::SIDE_PANE_WIDTH, cx)
                        })
                    }),
                )
                .on_hold(Rc::new(move |held, _, cx| {
                    pane.update(cx, |p, cx| {
                        p.resizing = held;
                        cx.notify();
                    })
                    .ok();
                })),
            )
        };

        div()
            .id("side-pane")
            .role(Role::Group)
            .aria_label(SharedString::from(
                shown
                    .as_ref()
                    .map(|s| s.title.clone())
                    .or(made.map(|p| name_of(&p.read(cx).artifact, &l10n)))
                    .unwrap_or_else(|| l10n.desktop_preview()),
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
            .into_any_element()
    }
}

/// Whether a row still shows block `b`: one of the texts it hands its text
/// views under `b`'s key ([`drawn_texts`]) holds a fenced block with this
/// very code, as the text view parses it ([`fenced_codes`]). Another
/// version, an edit or a deletion takes it away; a user message's block,
/// a merged response's, a comparison column's and one inside a list or a
/// quote stay.
/// `b.key` is in its one form ([`ChatStore::artifact_key`]), and so is
/// each key a row draws under before it is compared.
fn block_on_screen(store: &ChatStore, b: &Block) -> bool {
    let base = b.key.strip_prefix("user-").unwrap_or(&b.key);
    let row = store.row_for_key(base).or_else(|| {
        // A comparison column's answer: the row whose columns show it.
        store.rows().iter().copied().find(|row| {
            store.item(*row).is_some_and(|item| {
                item.columns
                    .iter()
                    .any(|c| store.artifact_key(&c.answer_id) == base)
            })
        })
    });
    let Some(item) = row.and_then(|row| store.item(row)) else {
        return false;
    };
    drawn_texts(&item)
        .into_iter()
        .filter(|(key, _)| store.artifact_key(key) == b.key)
        .any(|(_, markdown)| fenced_codes(&markdown).contains(&b.code))
}

/// The colours `shown`'s page is drawn in.
fn page_theme(shown: &Shown, t: &conduit_components::theme::ConduitTheme) -> PreviewTheme {
    if shown.light {
        PreviewTheme::plain(false)
    } else {
        PreviewTheme::from_theme(t)
    }
}

/// Whether Detect Artifacts Automatically is on for `store`'s chat: an
/// Open WebUI account's chat follows the account's own setting (shared with
/// the web), any other the one kept on this Mac. Not before the chat has
/// loaded: which of the two applies is not known yet. Nor, for an account's
/// chat, while the account's settings are not read (at launch, after an
/// account change, and from a reconnect until they are read again, as the
/// store drops them then): the default is not the account's choice.
fn detects_artifacts(
    store: &Entity<ChatStore>,
    settings: &Entity<SettingsStore>,
    cx: &App,
) -> bool {
    let Some(detail) = store.read(cx).detail.as_ref() else {
        return false;
    };
    if detail.abilities.open_web_ui {
        let account = crate::stores::interface::InterfaceStore::applied(cx);
        account.available && account.detect_artifacts
    } else {
        settings.read(cx).prefs.desktop.detect_artifacts
    }
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;

    use conduit_protocol::{ArtifactDto, ChatResult, Event, TurnBlocks, methods};
    use gpui_kit::{
        IntoElement, Modifiers, MouseButton, Render, TestAppContext, VisualTestContext, point,
    };

    use super::*;
    use crate::stores::chat::Subscribe;
    use crate::stores::rpc::fake::FakeDaemon;

    /// A chat as the daemon sends it, `abilities` and `messages` as JSON.
    fn detail(id: &str, abilities: serde_json::Value, messages: serde_json::Value) -> ChatResult {
        ChatResult {
            chat: Some(
                serde_json::from_value(serde_json::json!({
                    "summary": {"id": id, "title": "A chat", "updatedAtMs": 1},
                    "abilities": abilities,
                    "messages": messages,
                }))
                .unwrap(),
            ),
        }
    }

    fn chat_store(daemon: &FakeDaemon, id: &str, cx: &mut TestAppContext) -> Entity<ChatStore> {
        chat_store_of(
            daemon,
            id,
            detail(id, serde_json::json!({}), serde_json::json!([])),
            cx,
        )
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
            open_web_ui_links: None,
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
            change: None,
        })
    }

    struct Bench {
        settings: Entity<SettingsStore>,
        layout: Entity<LayoutStore>,
        pane: Entity<SidePane>,
        interface: Entity<crate::stores::interface::InterfaceStore>,
        /// Whether the bound chat is on screen.
        on_screen: Rc<Cell<bool>>,
        _scratch: tempfile::TempDir,
    }

    fn bench(daemon: &FakeDaemon, cx: &mut TestAppContext) -> Bench {
        let scratch = tempfile::tempdir().unwrap();
        let on_screen = Rc::new(Cell::new(true));
        let shown = on_screen.clone();
        let (settings, layout, pane, interface) = cx.update(|cx| {
            crate::views::test_globals(cx);
            let stores = Stores::for_test(daemon.rpc(), scratch.path(), cx);
            crate::install_state_for_test(stores.clone(), cx);
            let interface = stores.interface.clone();
            let settings =
                cx.new(|_| SettingsStore::load(scratch.path().join("prefs.json"), false, vec![]));
            let layout = cx.new(|_| LayoutStore::load(scratch.path().join("window-state.json")));
            let pane = {
                let (settings, layout) = (settings.clone(), layout.clone());
                let on_screen: OnScreen = Rc::new(move |_| shown.get());
                cx.new(|cx| SidePane::new(stores, settings, layout, on_screen, cx))
            };
            (settings, layout, pane, interface)
        });
        Bench {
            settings,
            layout,
            pane,
            interface,
            on_screen,
            _scratch: scratch,
        }
    }

    /// A window drawing the pane `WIDTH` wide at its right edge.
    struct Root(Entity<SidePane>);

    const WIDTH: f32 = 440.;

    impl Render for Root {
        fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
            let pane = self.0.update(cx, |p, cx| p.element(WIDTH, window, cx));
            div().size_full().flex().child(div().flex_1()).child(pane)
        }
    }

    fn window<'a>(
        pane: &Entity<SidePane>,
        cx: &'a mut TestAppContext,
    ) -> &'a mut VisualTestContext {
        let pane = pane.clone();
        let (_, vcx) = cx.add_window_view(move |_, cx| {
            cx.observe(&pane, |_, _, cx| cx.notify()).detach();
            Root(pane)
        });
        vcx.run_until_parked();
        vcx
    }

    /// The pane belongs to the chat the window shows: an answer still
    /// streaming in the chat left behind never opens it, and with Detect
    /// Artifacts Automatically off nothing opens it by itself.
    #[gpui_kit::test]
    fn only_the_chat_shown_opens_the_pane_and_only_with_the_switch_on(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let b = bench(&daemon, cx);
        let (settings, layout, pane, interface) = (
            b.settings.clone(),
            b.layout.clone(),
            b.pane.clone(),
            b.interface.clone(),
        );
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

        // Kept loaded behind another area's item: not on screen.
        b.on_screen.set(false);
        stream(&second, "c2", 3, cx);
        assert!(!open(cx), "a chat not on screen opened the pane");
        b.on_screen.set(true);
        stream(&second, "c2", 4, cx);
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
        let account_chat = chat_store_of(
            &daemon,
            "c3",
            detail(
                "c3",
                serde_json::json!({"openWebUi": true}),
                serde_json::json!([]),
            ),
            cx,
        );
        layout.update(cx, |l, cx| l.set_side_pane_open(false, cx));
        pane.update(cx, |p, cx| p.bind(Some(account_chat.clone()), cx));
        stream(&account_chat, "c3", 1, cx);
        stream(&account_chat, "c3", 2, cx);
        assert!(!open(cx), "the account's switch is off");

        // A chat not loaded yet: which switch applies is not known, so it
        // does not open by either.
        let unknown = chat_store_of(&daemon, "c4", ChatResult { chat: None }, cx);
        pane.update(cx, |p, cx| p.bind(Some(unknown.clone()), cx));
        stream(&unknown, "c4", 1, cx);
        stream(&unknown, "c4", 2, cx);
        assert!(!open(cx), "opened before the chat was known");
    }

    /// An Open WebUI chat's pane never opens by itself while the account's
    /// own switch is not known: before its settings have been read, and
    /// again from a reconnect until they are read anew.
    #[gpui_kit::test]
    fn an_account_chat_waits_for_the_accounts_switch(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let b = bench(&daemon, cx);
        let (layout, pane, interface) = (b.layout.clone(), b.pane.clone(), b.interface.clone());
        let open = |cx: &mut TestAppContext| layout.read_with(cx, |l, _| l.state.side_pane_open);
        let account_chat = chat_store_of(
            &daemon,
            "c1",
            detail(
                "c1",
                serde_json::json!({"openWebUi": true}),
                serde_json::json!([]),
            ),
            cx,
        );
        let stream = |n: usize, cx: &mut TestAppContext| {
            account_chat.update(cx, |s, cx| s.on_event(&frame("c1", n), cx));
            cx.run_until_parked();
        };
        pane.update(cx, |p, cx| p.bind(Some(account_chat.clone()), cx));
        stream(1, cx);
        stream(2, cx);
        assert!(!open(cx), "opened before the account's switch was read");

        daemon.returns::<methods::SettingsInterface>(conduit_protocol::InterfaceSettingsDto {
            available: true,
            detect_artifacts: true,
            ..Default::default()
        });
        interface.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        stream(3, cx);
        assert!(open(cx));

        layout.update(cx, |l, cx| l.set_side_pane_open(false, cx));
        daemon.on::<methods::SettingsInterface>(|_| {
            Err(conduit_daemon::protocol::error(
                conduit_daemon::protocol::codes::INVALID_PARAMS,
                "no",
            ))
        });
        interface.update(cx, |s, cx| {
            s.on_connection(&crate::stores::connection::ConnectionEvent::Gap, cx)
        });
        cx.run_until_parked();
        stream(4, cx);
        assert!(!open(cx), "opened after a reconnect, the switch unread");
    }

    /// The edge drags the pane's width while it is held, whatever the pane
    /// shows (here nothing), and lets go on mouse-up.
    #[gpui_kit::test]
    fn the_edge_resizes_the_pane_while_it_is_held(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let b = bench(&daemon, cx);
        let layout = b.layout.clone();
        let vcx = window(&b.pane, cx);
        let right = vcx.update(|window, _| f32::from(window.viewport_size().width));
        let at = |x: f32| point(px(x), px(200.));
        let none = Modifiers::default();
        vcx.simulate_mouse_down(at(right - WIDTH), MouseButton::Left, none);
        vcx.run_until_parked();
        vcx.simulate_mouse_move(at(right - 520.), MouseButton::Left, none);
        vcx.run_until_parked();
        let width =
            |vcx: &mut VisualTestContext| layout.read_with(vcx, |l, _| l.state.side_pane_width);
        assert_eq!(width(vcx), 520.);
        vcx.simulate_mouse_up(at(right - 520.), MouseButton::Left, none);
        vcx.run_until_parked();
        vcx.simulate_mouse_move(at(right - 600.), None, none);
        vcx.run_until_parked();
        assert_eq!(width(vcx), 520., "still resizing after mouse-up");
    }

    const LIST: &str = "- Steps:\n\n  ```mermaid\n  graph TD;\n    Low-->High\n  ```\n";
    const QUOTE: &str = "> ```mermaid\n> graph TD;\n>   Ebb-->Flood\n> ```\n";
    const MERGED: &str = "Both agree:\n\n```mermaid\ngraph TD;\n  Neap-->Spring\n```\n";
    const MINE: &str = "Please draw:\n\n```mermaid\ngraph TD;\n  Slack-->Surge\n```\n";

    /// A chat whose answer `a1` shows `answer` (its text block), keeps an
    /// older version `a0` showing `older`, and has a merged response; and
    /// whose question `u1` holds a block of its own.
    fn tides(answer: &str, older: &str) -> ChatResult {
        let text = |md: &str| serde_json::json!([{"kind": "text", "markdown": md}]);
        detail(
            "c1",
            serde_json::json!({}),
            serde_json::json!([
                {"id": "u1", "role": "user", "content": MINE, "timestampMs": 1},
                {"id": "a1", "role": "assistant", "timestampMs": 2, "content": answer,
                 "blocks": text(answer), "merged": MERGED,
                 "versions": [{"id": "a0", "timestampMs": 1, "content": older,
                               "blocks": text(older)}]},
            ]),
        )
    }

    /// A block shown on its own stays while its row shows it, wherever the
    /// row draws it (an answer's text inside a list or a quote, a merged
    /// response, your own message), and goes when the row stops showing it:
    /// another version, an edit, the message deleted.
    #[gpui_kit::test]
    fn a_block_shown_alone_stays_while_its_row_shows_it(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let b = bench(&daemon, cx);
        let answer = format!("{LIST}\n{QUOTE}");
        let extended = LIST.replace("Low-->High", "Low-->High\n    High-->Low");
        let store = chat_store_of(&daemon, "c1", tides(&answer, &extended), cx);
        b.pane.update(cx, |p, cx| p.bind(Some(store.clone()), cx));
        let vcx = window(&b.pane, cx);
        let showing =
            |vcx: &mut VisualTestContext| b.pane.read_with(vcx, |p, _| p.selection.showing());
        let stays = |key: &str, code: &str, vcx: &mut VisualTestContext| {
            b.pane
                .update(vcx, |p, cx| p.show_block(key, "mermaid", code, cx));
            vcx.run_until_parked();
            assert!(
                matches!(showing(vcx), Showing::Block(ref b) if b.code == code),
                "{key}: {:?}",
                showing(vcx)
            );
        };
        stays("a1", "graph TD;\n  Low-->High", vcx);
        stays("a1", "graph TD;\n  Ebb-->Flood", vcx);
        stays("a1", "graph TD;\n  Neap-->Spring", vcx);
        stays("user-u1", "graph TD;\n  Slack-->Surge", vcx);

        // Another version of the answer, its diagram only extended (an edge
        // added): the block it showed is not on screen any more, so it goes.
        stays("a1", "graph TD;\n  Low-->High", vcx);
        store.update(vcx, |s, cx| s.show_version("a1", 0, cx));
        vcx.run_until_parked();
        assert_eq!(showing(vcx), Showing::Nothing);
        store.update(vcx, |s, cx| s.show_version("a1", 1, cx));

        // An edit that changes the block: it goes.
        stays("a1", "graph TD;\n  Ebb-->Flood", vcx);
        let edited = answer.replace("Ebb-->Flood", "Ebb-->Slack");
        daemon.returns::<methods::ChatsGet>(tides(&edited, "No diagram."));
        store.update(vcx, |s, cx| s.fetch(cx));
        vcx.run_until_parked();
        assert_eq!(showing(vcx), Showing::Nothing);

        // The message deleted: its block goes.
        stays("user-u1", "graph TD;\n  Slack-->Surge", vcx);
        daemon.returns::<methods::ChatsGet>(detail(
            "c1",
            serde_json::json!({}),
            serde_json::json!([]),
        ));
        store.update(vcx, |s, cx| s.fetch(cx));
        vcx.run_until_parked();
        assert_eq!(showing(vcx), Showing::Nothing);
    }

    /// An answer run again under a new id (as Open WebUI does): its row keeps
    /// the old answer's key while it draws the new answer, and Preview on
    /// a block of it, given the new id, stays shown.
    #[gpui_kit::test]
    fn a_regenerated_answers_block_stays_shown(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let b = bench(&daemon, cx);
        let store = chat_store_of(&daemon, "c1", tides("Plain.", "No diagram."), cx);
        daemon.returns::<methods::TurnsRegenerate>(conduit_protocol::SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a2".into(),
        });
        store.update(cx, |s, cx| s.regenerate("a1", None, cx));
        cx.run_until_parked();
        let text = conduit_protocol::MessageBlockDto {
            markdown: Some(LIST.into()),
            ..crate::stores::chat::empty_block(conduit_protocol::MessageBlockKind::Text)
        };
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnBlocks(TurnBlocks {
                    open_web_ui_links: None,
                    chat_id: "c1".into(),
                    message_id: "a2".into(),
                    blocks: vec![text],
                    artifacts: vec![],
                    tasks: None,
                    change: None,
                }),
                cx,
            )
        });
        b.pane.update(cx, |p, cx| p.bind(Some(store.clone()), cx));
        let vcx = window(&b.pane, cx);
        b.pane.update(vcx, |p, cx| {
            p.show_block("a2", "mermaid", "graph TD;\n  Low-->High", cx)
        });
        vcx.run_until_parked();
        let showing = b.pane.read_with(vcx, |p, _| p.selection.showing());
        assert!(matches!(showing, Showing::Block(_)), "{showing:?}");
    }

    /// The pane's list follows the rows through a regenerate: the replaced
    /// answer's page while its row still draws it, then (the new answer's
    /// words in, no page yet) nothing of it, read through the pane's own
    /// cached list.
    #[gpui_kit::test]
    fn a_regenerate_drops_the_old_page_once_the_new_words_show(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let b = bench(&daemon, cx);
        let store = chat_store_of(
            &daemon,
            "c1",
            detail(
                "c1",
                serde_json::json!({}),
                serde_json::json!([
                    {"id": "u1", "role": "user", "content": "q", "timestampMs": 1},
                    {"id": "a1", "role": "assistant", "timestampMs": 2, "content": "old",
                     "blocks": [{"kind": "text", "markdown": "old"}],
                     "artifacts": [{"kind": "html", "content": "<p>old</p>"}]},
                ]),
            ),
            cx,
        );
        daemon.returns::<methods::TurnsRegenerate>(conduit_protocol::SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a2".into(),
        });
        b.pane.update(cx, |p, cx| p.bind(Some(store.clone()), cx));
        let listed = |cx: &mut TestAppContext| {
            b.pane.update(cx, |p, cx| {
                p.entries(cx)
                    .iter()
                    .map(|a| a.artifact.content.clone())
                    .collect::<Vec<_>>()
            })
        };
        store.update(cx, |s, cx| s.regenerate("a1", None, cx));
        cx.run_until_parked();
        assert_eq!(listed(cx), ["<p>old</p>"]);
        let text = conduit_protocol::MessageBlockDto {
            markdown: Some("new".into()),
            ..crate::stores::chat::empty_block(conduit_protocol::MessageBlockKind::Text)
        };
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnBlocks(TurnBlocks {
                    open_web_ui_links: None,
                    chat_id: "c1".into(),
                    message_id: "a2".into(),
                    blocks: vec![text],
                    artifacts: vec![],
                    tasks: None,
                    change: None,
                }),
                cx,
            )
        });
        assert!(listed(cx).is_empty(), "{:?}", listed(cx));
    }

    /// A comparison whose first column is run again under a new id while
    /// the next column's page comes after its own: the pane opens on that
    /// column's new page as it completes (not the chat's newest), and
    /// Preview on the new answer's block opens that page, not the block
    /// alone.
    #[gpui_kit::test]
    fn a_regenerated_columns_page_is_the_one_shown(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let b = bench(&daemon, cx);
        let page = |c: &str| serde_json::json!([{"kind": "html", "content": c}]);
        let store = chat_store_of(
            &daemon,
            "c1",
            detail(
                "c1",
                serde_json::json!({"branch": true}),
                serde_json::json!([
                    {"id": "u1", "role": "user", "content": "Compare", "timestampMs": 1},
                    {"id": "a1", "role": "assistant", "timestampMs": 2, "content": "A",
                     "model": "m", "artifacts": page("<p>column a</p>"),
                     "siblingIds": ["a1", "b1"],
                     "comparison": [
                         {"index": 0, "answerIds": ["a1"], "model": "m"},
                         {"index": 1, "answerIds": ["b1"], "model": "m2"}],
                     "versions": [{"id": "b1", "timestampMs": 3, "content": "B", "model": "m2",
                                   "slot": 1, "artifacts": page("<p>column b</p>")}]},
                ]),
            ),
            cx,
        );
        daemon.returns::<methods::TurnsRegenerate>(conduit_protocol::SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a2".into(),
        });
        store.update(cx, |s, cx| s.regenerate("a1", None, cx));
        cx.run_until_parked();
        b.pane.update(cx, |p, cx| p.bind(Some(store.clone()), cx));
        let vcx = window(&b.pane, cx);
        let shown = |vcx: &mut VisualTestContext| {
            b.pane.update(vcx, |p, cx| {
                let entries = p.entries(cx);
                match p.selection.showing() {
                    Showing::Artifact(i) => entries.get(i).map(|e| e.artifact.content.clone()),
                    _ => None,
                }
            })
        };
        let again = "<p>column a again</p>";
        store.update(vcx, |s, cx| {
            s.on_event(&frame_of("a2", vec![]), cx);
            s.on_event(&frame_of("a2", vec![again]), cx);
        });
        vcx.run_until_parked();
        let newest = b.pane.update(vcx, |p, cx| {
            p.entries(cx).last().map(|e| e.artifact.content.clone())
        });
        assert_eq!(newest.as_deref(), Some("<p>column b</p>"));
        assert_eq!(
            shown(vcx).as_deref(),
            Some(again),
            "the completion chose another page"
        );

        b.pane.update(vcx, |p, cx| p.step(-1, cx));
        b.pane
            .update(vcx, |p, cx| p.show_block("a2", "html", again, cx));
        vcx.run_until_parked();
        assert_eq!(
            shown(vcx).as_deref(),
            Some(again),
            "Preview showed the block alone"
        );
    }

    /// An answer `id` streaming with these pages.
    fn frame_of(id: &str, pages: Vec<&str>) -> Event {
        Event::TurnBlocks(TurnBlocks {
            open_web_ui_links: None,
            chat_id: "c1".into(),
            message_id: id.into(),
            blocks: vec![],
            artifacts: pages
                .into_iter()
                .map(|c| ArtifactDto {
                    kind: ArtifactKindDto::Html,
                    content: c.into(),
                })
                .collect(),
            tasks: None,
            change: None,
        })
    }

    /// A chat whose answer `a1` shows page `shown`, keeps an older version
    /// with page `older`.
    fn paged(shown: &str, older: &str) -> ChatResult {
        let page = |c: &str| serde_json::json!([{"kind": "html", "content": c}]);
        detail(
            "c1",
            serde_json::json!({}),
            serde_json::json!([
                {"id": "u1", "role": "user", "content": "Make it", "timestampMs": 1},
                {"id": "a1", "role": "assistant", "timestampMs": 2, "content": "Page",
                 "artifacts": page(shown),
                 "versions": [{"id": "a0", "timestampMs": 1, "content": "Older",
                               "artifacts": page(older)}]},
            ]),
        )
    }

    fn save_failed(pane: &Entity<SidePane>, vcx: &mut VisualTestContext) -> bool {
        pane.read_with(vcx, |p, _| p.save_failed.is_some())
    }

    /// A save's result is told only while the pane shows the very thing
    /// saved, as the save answers: not once another page arrived and was
    /// chosen while drawing (Detect Artifacts off, so nothing else moved the
    /// pane on), nor once another version of the answer is shown.
    #[gpui_kit::test]
    fn a_save_result_tells_only_what_is_still_shown(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let b = bench(&daemon, cx);
        b.settings.update(cx, |s, cx| {
            s.set_desktop(|d| d.detect_artifacts = false, cx)
        });
        let store = chat_store_of(&daemon, "c1", paged("<p>one</p>", "<p>zero</p>"), cx);
        let versioned = chat_store_of(&daemon, "c1", paged("<p>one</p>", "<p>zero</p>"), cx);
        b.pane.update(cx, |p, cx| p.bind(Some(store.clone()), cx));
        let vcx = window(&b.pane, cx);
        let saved = |code: &str| (PreviewKind::Html, code.to_string());

        // Another answer brings a page; drawing chooses it.
        store.update(vcx, |s, cx| {
            s.on_event(
                &Event::TurnBlocks(TurnBlocks {
                    open_web_ui_links: None,
                    chat_id: "c1".into(),
                    message_id: "a2".into(),
                    blocks: vec![],
                    artifacts: vec![ArtifactDto {
                        kind: ArtifactKindDto::Html,
                        content: "<p>two</p>".into(),
                    }],
                    tasks: None,
                    change: None,
                }),
                cx,
            )
        });
        vcx.run_until_parked();
        b.pane
            .update(vcx, |p, cx| p.save_finished(saved("<p>one</p>"), true, cx));
        assert!(!save_failed(&b.pane, vcx), "told over another page");
        b.pane
            .update(vcx, |p, cx| p.save_finished(saved("<p>two</p>"), true, cx));
        assert!(save_failed(&b.pane, vcx));

        // Another version shown: the save of the page it replaced says
        // nothing.
        b.pane
            .update(vcx, |p, cx| p.bind(Some(versioned.clone()), cx));
        vcx.run_until_parked();
        versioned.update(vcx, |s, cx| s.show_version("a1", 0, cx));
        vcx.run_until_parked();
        b.pane
            .update(vcx, |p, cx| p.save_finished(saved("<p>one</p>"), true, cx));
        assert!(!save_failed(&b.pane, vcx), "told over another version");
    }

    /// Open in Window and Open in Browser draw a page in the colours the
    /// pane drew it in: an HTML artifact stays a white page with dark text
    /// in a dark app; a diagram follows the app.
    #[test]
    fn a_page_keeps_the_panes_colours_wherever_it_moves() {
        let dark = conduit_components::theme::ConduitTheme::new(
            "conduit",
            true,
            Default::default(),
            gpui_kit::black(),
        );
        let shown = |light| Shown {
            title: "HTML Preview".into(),
            kind: PreviewKind::Html,
            lang: "html".into(),
            code: "<p>Synthetic tide</p>".into(),
            light,
        };
        assert_eq!(page_theme(&shown(true), &dark), PreviewTheme::plain(false));
        assert!(page_theme(&shown(false), &dark).dark);
    }
}
