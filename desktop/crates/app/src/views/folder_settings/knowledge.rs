//! Add Knowledge's list: a search field over the knowledge bases (a page at a
//! time) and the server's files, as the phone's folder settings search them.
//! ↑ ↓ move, Enter or a click adds one and the list stays, Esc closes it.

use std::collections::HashSet;
use std::time::Duration;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::Button;
use conduit_protocol::{ComposerSearch, FolderKnowledgeItem, KnowledgeQuery, methods};
use gpui_kit::Focusable as _;
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, AsyncApp, Context, ElementId, Entity, EventEmitter, FontWeight, MouseButton, Role,
    ScrollHandle, SharedString, Subscription, Task, WeakEntity, Window, div, px,
};

use crate::l10n::ActiveL10n as _;
use crate::stores::rpc::Rpc;
use crate::views::chat::composer_panels::{note, row, search_field};

/// How long typing pauses before the server is asked (the phone's).
const SEARCH_DELAY: Duration = Duration::from_millis(300);

#[derive(Clone, Debug)]
pub enum KnowledgePickerEvent {
    Picked(FolderKnowledgeItem),
    Dismissed,
}

/// The knowledge bases that match, as far as they were read.
#[derive(Default)]
struct Bases {
    items: Vec<FolderKnowledgeItem>,
    /// The last page read (0: none yet), and the rows in all of them.
    page: i64,
    read: i64,
    more: bool,
    loading: bool,
    failed: bool,
}

pub struct KnowledgePicker {
    rpc: Rpc,
    search: Entity<InputState>,
    query: String,
    bases: Bases,
    /// None while they are asked for.
    files: Option<Result<Vec<FolderKnowledgeItem>, ()>>,
    /// What the folder has already, by type and id.
    taken: HashSet<(String, String)>,
    highlighted: usize,
    scroll: ScrollHandle,
    /// The list changed: the sheet shows it where it is ([`Self::take_unseen`]).
    unseen: bool,
    _subscriptions: [Subscription; 2],
    _pause: Option<Task<()>>,
    _bases: Option<Task<()>>,
    _files: Option<Task<()>>,
}

impl EventEmitter<KnowledgePickerEvent> for KnowledgePicker {}

impl KnowledgePicker {
    /// The picker, its field focused and the first page asked for.
    pub fn new(
        rpc: Rpc,
        taken: &[FolderKnowledgeItem],
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let placeholder = cx.l10n().workspace_search_hint();
        let search = cx.new(|cx| InputState::new(window, cx).placeholder(placeholder));
        search.update(cx, |s, cx| s.focus(window, cx));
        let typed = cx.subscribe(&search, |this, input, e: &InputEvent, cx| match e {
            InputEvent::Change => {
                let query = input.read(cx).value().trim().to_string();
                this.search_for(query, cx);
            }
            InputEvent::PressEnter { .. } => this.pick(this.highlighted, cx),
            _ => {}
        });
        // Ahead of the sheet, whose Esc would cancel it. Esc closes the list
        // wherever the focus is: a button pressed may have gone with it.
        let weak = cx.entity().downgrade();
        let shown_in = window.window_handle();
        let keys = crate::shell::app_prompt::intercept_behind(cx, move |event, window, cx| {
            let k = &event.keystroke;
            let Some(this) = weak.upgrade().filter(|_| !k.modifiers.modified()) else {
                return;
            };
            let field = this.read(cx).search.read(cx).focus_handle(cx);
            let ours = field.is_focused(window)
                || (k.key == "escape" && window.window_handle() == shown_in);
            if ours && this.update(cx, |p, cx| p.key(&k.key, cx)) {
                cx.stop_propagation();
            }
        });
        let mut this = Self {
            rpc,
            search,
            query: String::new(),
            bases: Bases::default(),
            files: None,
            taken: HashSet::new(),
            highlighted: 0,
            scroll: ScrollHandle::new(),
            unseen: true,
            _subscriptions: [typed, keys],
            _pause: None,
            _bases: None,
            _files: None,
        };
        this.set_taken(taken, cx);
        this.ask(cx);
        this
    }

    /// Whether the sheet has yet to bring the list into view; asked once.
    pub fn take_unseen(&mut self) -> bool {
        std::mem::take(&mut self.unseen)
    }

    /// The folder's knowledge now: none of it is offered.
    pub fn set_taken(&mut self, taken: &[FolderKnowledgeItem], cx: &mut Context<Self>) {
        let taken: HashSet<_> = taken
            .iter()
            .map(|k| (k.r#type.clone(), k.id.clone()))
            .collect();
        // Each one added is a row above the list, which pushes it down.
        self.unseen |= !taken.is_subset(&self.taken);
        self.taken = taken;
        self.highlighted = self
            .highlighted
            .min(self.offered().count().saturating_sub(1));
        cx.notify();
    }

    /// Another query: the last one's rows go at once, so Enter never adds
    /// what does not match it, and the server is asked once typing pauses.
    fn search_for(&mut self, query: String, cx: &mut Context<Self>) {
        if query == self.query {
            return;
        }
        self.query = query;
        self.highlighted = 0;
        self.bases = Bases {
            loading: true,
            ..Bases::default()
        };
        self.files = None;
        (self._bases, self._files) = (None, None);
        self._pause = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                cx.background_executor().timer(SEARCH_DELAY).await;
                let _ = this.update(cx, |this, cx| this.ask(cx));
            }),
        );
        cx.notify();
    }

    fn ask(&mut self, cx: &mut Context<Self>) {
        self.load_bases(cx);
        self.load_files(cx);
    }

    fn more_offered(&self) -> bool {
        self.bases.more && !self.bases.loading && !self.bases.failed
    }

    /// The next page of knowledge bases, or the one that failed again.
    pub fn load_bases(&mut self, cx: &mut Context<Self>) {
        let page = self.bases.page + 1;
        (self.bases.loading, self.bases.failed) = (true, false);
        let call = self
            .rpc
            .call::<methods::ComposerKnowledge>(&KnowledgeQuery {
                query: self.query.clone(),
                page: Some(page),
            });
        // Dropped with the query it was asked for.
        self._bases = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |this, cx| {
                    this.unseen = true;
                    let bases = &mut this.bases;
                    bases.loading = false;
                    match result {
                        Ok(list) => {
                            bases.page = page;
                            bases.read += list.items.len() as i64;
                            bases.more = !list.items.is_empty()
                                && list.total.is_some_and(|total| bases.read < total);
                            for k in list.items {
                                // One that moved to the next page meanwhile is
                                // there already.
                                if !bases.items.iter().any(|b| b.id == k.id) {
                                    bases.items.push(item("collection", k.id, k.name));
                                }
                            }
                        }
                        Err(e) => {
                            log::warn!("composer.knowledge: {e}");
                            bases.failed = true;
                        }
                    }
                    cx.notify();
                });
            }),
        );
        cx.notify();
    }

    fn load_files(&mut self, cx: &mut Context<Self>) {
        self.files = None;
        let call = self.rpc.call::<methods::FilesList>(&ComposerSearch {
            query: self.query.clone(),
            ..Default::default()
        });
        self._files = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |this, cx| {
                    this.unseen = true;
                    this.files = Some(
                        result
                            .map(|l| {
                                let files = l.items.into_iter();
                                files.map(|f| item("file", f.id, f.name)).collect()
                            })
                            .map_err(|e| log::warn!("files.list: {e}")),
                    );
                    cx.notify();
                });
            }),
        );
    }

    /// Try Again: what could not be read is asked for once more.
    fn retry(&mut self, cx: &mut Context<Self>) {
        if self.bases.failed {
            self.load_bases(cx);
        }
        if matches!(self.files, Some(Err(()))) {
            self.load_files(cx);
        }
        cx.notify();
    }

    fn files(&self) -> &[FolderKnowledgeItem] {
        match &self.files {
            Some(Ok(files)) => files,
            _ => &[],
        }
    }

    /// The rows shown: the knowledge bases, then the files.
    fn offered(&self) -> impl Iterator<Item = &FolderKnowledgeItem> {
        self.bases
            .items
            .iter()
            .chain(self.files())
            .filter(|k| !self.taken.contains(&(k.r#type.clone(), k.id.clone())))
    }

    fn pick(&mut self, index: usize, cx: &mut Context<Self>) {
        if let Some(item) = self.offered().nth(index).cloned() {
            cx.emit(KnowledgePickerEvent::Picked(item));
        }
    }

    /// A key while the field has the keyboard; true when it was the list's.
    fn key(&mut self, key: &str, cx: &mut Context<Self>) -> bool {
        match key {
            "up" | "down" => self.step(key, cx),
            "escape" => cx.emit(KnowledgePickerEvent::Dismissed),
            _ => return false,
        }
        true
    }

    fn step(&mut self, key: &str, cx: &mut Context<Self>) {
        let names: Vec<String> = self.offered().map(|k| k.name.clone()).collect();
        self.highlighted =
            crate::views::chat::composer::menu_step(key, self.highlighted, names.len());
        if let Some(name) = names.get(self.highlighted) {
            crate::views::a11y::announce_row(name, self.highlighted, names.len(), cx);
        }
        // Past the headings, and the Load More between the two kinds.
        let bases = self.offered().filter(|k| k.r#type == "collection").count();
        let file = self.highlighted >= bases;
        let above = 1 + usize::from(file && bases > 0) + usize::from(file && self.more_offered());
        self.scroll.scroll_to_item(self.highlighted + above);
        self.unseen = true;
        cx.notify();
    }
}

fn item(kind: &str, id: String, name: String) -> FolderKnowledgeItem {
    FolderKnowledgeItem {
        r#type: kind.into(),
        id,
        name,
        missing: false,
    }
}

impl Render for KnowledgePicker {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let l10n = cx.l10n().clone();
        let hint = l10n.workspace_search_hint();
        crate::views::forms::follow_placeholder(&self.search, hint.clone(), window, cx);
        let offered: Vec<FolderKnowledgeItem> = self.offered().cloned().collect();
        let total = offered.len();
        let loading = self.bases.loading || self.files.is_none();
        let failed = self.bases.failed || matches!(self.files, Some(Err(())));
        let mut rows: Vec<AnyElement> = vec![];
        // More knowledge bases come after those read, above the files.
        let more = self.more_offered().then(|| {
            div()
                .px(px(8.))
                .py(px(4.))
                .flex()
                .child(
                    Button::new("folder-knowledge-more", l10n.workspace_load_more()).on_click(
                        std::rc::Rc::new({
                            let view = cx.entity().downgrade();
                            move |_, _, cx| {
                                let _ = view.update(cx, |v, cx| v.load_bases(cx));
                            }
                        }),
                    ),
                )
                .into_any_element()
        });
        let mut more = more;
        let mut last = "";
        for (i, k) in offered.iter().enumerate() {
            let base = k.r#type == "collection";
            let (heading, kind, glyph) = if base {
                (
                    l10n.desktop_knowledge_bases_heading(),
                    l10n.folder_project_kind_collection(),
                    IconName::LibraryBig,
                )
            } else {
                rows.extend(more.take());
                (
                    l10n.desktop_context_files(),
                    l10n.folder_project_kind_file(),
                    IconName::FileText,
                )
            };
            if last != k.r#type {
                rows.push(
                    div()
                        .px(px(8.))
                        .pt(px(6.))
                        .pb(px(2.))
                        .text_size(px(t.metrics.caption))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(t.roles.text_subtle)
                        .child(SharedString::from(heading))
                        .into_any_element(),
                );
                last = &k.r#type;
            }
            let name = if k.name.is_empty() { &k.id } else { &k.name };
            rows.push(
                row(
                    ElementId::NamedInteger("folder-knowledge-offer".into(), i as u64),
                    glyph,
                    name.clone(),
                    kind,
                    (i == self.highlighted, i, total),
                    &t,
                )
                .on_click(cx.listener(move |this, _, _, cx| this.pick(i, cx)))
                .into_any_element(),
            );
        }
        rows.extend(more);
        if loading {
            rows.push(note(l10n.desktop_loading(), &t, false));
        } else if failed {
            rows.push(note(l10n.workspace_load_failed(), &t, true));
            rows.push(
                div()
                    .px(px(8.))
                    .py(px(4.))
                    .flex()
                    .child(
                        Button::new("folder-knowledge-retry", l10n.workspace_retry()).on_click(
                            std::rc::Rc::new({
                                let view = cx.entity().downgrade();
                                move |_, _, cx| {
                                    let _ = view.update(cx, |v, cx| v.retry(cx));
                                }
                            }),
                        ),
                    )
                    .into_any_element(),
            );
        } else if rows.is_empty() {
            rows.push(note(l10n.folder_project_nothing_to_add(), &t, false));
        }
        div()
            // A click anywhere here leaves the keyboard with the field: the
            // sheet would take it.
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|this, _, window, cx| {
                    window.prevent_default();
                    let field = this.search.read(cx).focus_handle(cx);
                    window.focus(&field, cx);
                }),
            )
            .w_full()
            .flex()
            .flex_col()
            .gap(px(8.))
            .child(search_field(&self.search, hint, &t))
            .child(
                div()
                    .id("folder-knowledge-list")
                    .role(Role::ListBox)
                    .aria_label(SharedString::from(l10n.folder_project_add_knowledge()))
                    .max_h(px(260.))
                    .overflow_y_scroll()
                    .track_scroll(&self.scroll)
                    .flex()
                    .flex_col()
                    .children(rows),
            )
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{KnowledgeList, KnowledgeSummary, ServerFile, ServerFileList};
    use gpui_kit::VisualTestContext;

    use super::super::{FolderSettingsSheet, WIDTH};
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::views::sheet::{self, bench::bench};

    /// 65 knowledge bases, 30 to a page, and three files, searched by the
    /// server.
    fn library(daemon: &FakeDaemon) {
        daemon.on::<methods::ComposerKnowledge>(|p| {
            let query = p["query"].as_str().unwrap_or("").to_string();
            let page = p["page"].as_u64().expect("a page is asked for") as usize;
            let all: Vec<KnowledgeSummary> = (1..=65)
                .map(|n| KnowledgeSummary {
                    id: format!("k{n}"),
                    name: format!("Garden {n}"),
                    description: None,
                })
                .filter(|k| k.name.contains(&query))
                .collect();
            Ok(serde_json::to_value(KnowledgeList {
                total: Some(all.len() as i64),
                items: all.into_iter().skip((page - 1) * 30).take(30).collect(),
            })
            .unwrap())
        });
        daemon.on::<methods::FilesList>(|p| {
            let query = p["query"].as_str().unwrap_or("").to_string();
            let items = ["beds.md", "Garden 64 plan.pdf", "tides.csv"]
                .into_iter()
                .filter(|name| name.contains(&query))
                .map(|name| ServerFile {
                    id: format!("f-{name}"),
                    name: name.into(),
                    size: None,
                    content_type: None,
                    updated_at_ms: None,
                })
                .collect();
            Ok(serde_json::to_value(ServerFileList { items }).unwrap())
        });
    }

    /// A folder that may take knowledge, so that its sheet shows the list.
    fn allotment(daemon: &FakeDaemon) {
        daemon.returns::<methods::FoldersGet>(
            serde_json::from_value(serde_json::json!({
                "id": "f1", "name": "Allotment", "canRename": true, "canWrite": true,
            }))
            .unwrap(),
        );
    }

    fn open(
        vcx: &mut VisualTestContext,
        stores: crate::stores::Stores,
    ) -> Entity<FolderSettingsSheet> {
        let sheet = vcx
            .update(|window, cx| {
                sheet::open(window, WIDTH, cx, move |w, cx| {
                    FolderSettingsSheet::new(stores, "f1".into(), w, cx)
                })
            })
            .unwrap();
        vcx.run_until_parked();
        // As a click does, in the sheet's own window.
        let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
        let opened = sheet.clone();
        vcx.update_window(window, move |_, window, cx| {
            opened.update(cx, |s, cx| s.toggle_picker(window, cx))
        })
        .unwrap();
        vcx.run_until_parked();
        sheet
    }

    /// A key in the sheet's window.
    fn press(key: &str, vcx: &mut VisualTestContext) {
        let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
        gpui_kit::TestAppContext::simulate_keystrokes(vcx, window, key);
        vcx.run_until_parked();
    }

    fn picker(
        sheet: &Entity<FolderSettingsSheet>,
        vcx: &mut VisualTestContext,
    ) -> Entity<KnowledgePicker> {
        sheet.read_with(vcx, |s, _| s.picker.as_ref().unwrap().0.clone())
    }

    /// A folder takes a knowledge base however far down the list it is: found
    /// by its name, or on a later page. What it has is offered no more.
    #[gpui_kit::test]
    fn any_knowledge_base_can_be_found_and_added(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        daemon.returns::<methods::FoldersGet>(
            serde_json::from_value(serde_json::json!({
                "id": "f1", "name": "Allotment", "canRename": true, "canWrite": true,
                "knowledge": [{"type": "collection", "id": "k2", "name": "Garden 2"}],
            }))
            .unwrap(),
        );
        library(&daemon);
        let sheet = open(vcx, stores);
        let list = picker(&sheet, vcx);
        let names = |vcx: &mut VisualTestContext| {
            list.read_with(vcx, |p, _| {
                p.offered().map(|k| k.name.clone()).collect::<Vec<_>>()
            })
        };
        // The first page without the folder's own, then the files.
        assert_eq!(names(vcx).len(), 29 + 3);
        assert_eq!(names(vcx)[..2], ["Garden 1", "Garden 3"]);

        for (page, left) in [(2, true), (3, false)] {
            assert!(list.read_with(vcx, |p, _| p.bases.more));
            list.update(vcx, |p, cx| p.load_bases(cx));
            vcx.run_until_parked();
            assert_eq!(
                list.read_with(vcx, |p, _| p.bases.more),
                left,
                "page {page}"
            );
        }
        assert_eq!(names(vcx).len(), 64 + 3);

        // Typed a letter at a time, the server is asked once.
        let before = daemon.calls::<methods::ComposerKnowledge>().len();
        for letter in "Garden 64".chars() {
            let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
            gpui_kit::TestAppContext::simulate_input(vcx, window, &letter.to_string());
            vcx.run_until_parked();
            assert!(names(vcx).is_empty(), "the last query's rows stayed");
        }
        vcx.executor().advance_clock(SEARCH_DELAY);
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ComposerKnowledge>()[before..],
            [serde_json::json!({"query": "Garden 64", "page": 1})]
        );
        assert_eq!(names(vcx), ["Garden 64", "Garden 64 plan.pdf"]);

        // Enter adds the first and the list stays for the next.
        press("down", vcx);
        assert_eq!(list.read_with(vcx, |p, _| p.highlighted), 1);
        press("up", vcx);
        press("enter", vcx);
        assert_eq!(names(vcx), ["Garden 64 plan.pdf"]);
        press("enter", vcx);
        let knowledge = sheet.read_with(vcx, |s, _| s.update_request().knowledge.unwrap());
        let ids: Vec<_> = knowledge
            .iter()
            .map(|k| (k.r#type.as_str(), k.id.as_str()))
            .collect();
        assert_eq!(
            ids,
            [
                ("collection", "k2"),
                ("collection", "k64"),
                ("file", "f-Garden 64 plan.pdf"),
            ]
        );

        // Esc closes the list, not the sheet.
        press("escape", vcx);
        assert!(sheet.read_with(vcx, |s, _| s.picker.is_none()));
        assert!(
            vcx.update(|_, cx| sheet::current::<FolderSettingsSheet>(cx))
                .is_some()
        );
    }

    /// Clicks the list's child `ix`, scrolled to first.
    fn click(list: &Entity<KnowledgePicker>, ix: usize, vcx: &mut VisualTestContext) {
        let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
        let mut sheet = VisualTestContext::from_window(window, vcx);
        let draw = |sheet: &mut VisualTestContext| {
            sheet.update(|window, cx| window.draw(cx).clear(cx));
        };
        // Laid out, the sheet brought to it, and it to `ix`.
        draw(&mut sheet);
        list.read_with(&sheet, |p, _| p.scroll.scroll_to_item(ix));
        for _ in 0..3 {
            draw(&mut sheet);
        }
        let at = list.read_with(&sheet, |p, _| {
            let row = p.scroll.bounds_for_item(ix).expect("a child to click");
            row.center() + p.scroll.offset()
        });
        sheet.simulate_click(gpui_kit::point(at.x.min(px(60.)), at.y), Default::default());
        sheet.run_until_parked();
    }

    /// A click on a row, Load More or Try Again leaves the keyboard with the
    /// field: the arrows and Return go on, and Esc closes the list alone.
    #[gpui_kit::test]
    fn a_click_leaves_the_keyboard_with_the_field(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        allotment(&daemon);
        library(&daemon);
        let sheet = open(vcx, stores);
        let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
        VisualTestContext::from_window(window, vcx)
            .simulate_resize(gpui_kit::size(px(WIDTH), px(900.)));
        let list = picker(&sheet, vcx);
        let shown = |vcx: &mut VisualTestContext| {
            vcx.update(|_, cx| sheet::current::<FolderSettingsSheet>(cx))
                .is_some()
        };
        let state = |vcx: &mut VisualTestContext| {
            let field = list.read_with(vcx, |p, cx| p.search.read(cx).focus_handle(cx));
            let focused = vcx
                .update_window(window, |_, window, _| field.is_focused(window))
                .unwrap();
            (focused, list.read_with(vcx, |p, _| p.offered().count()))
        };
        assert_eq!(state(vcx), (true, 33));
        // The heading, then the rows.
        click(&list, 1, vcx);
        assert_eq!(state(vcx), (true, 32), "a row");
        // After the 29 knowledge bases left.
        click(&list, 30, vcx);
        assert_eq!(state(vcx), (true, 62), "Load More");
        daemon.once::<methods::ComposerKnowledge>(Err(conduit_daemon::RpcError::new(
            conduit_protocol::ErrorCode::Timeout,
        )));
        list.update(vcx, |p, cx| p.load_bases(cx));
        vcx.run_until_parked();
        // Two headings, 62 rows and what went wrong stand before Try Again.
        click(&list, 65, vcx);
        assert_eq!(state(vcx), (true, 67), "Try Again");

        press("down", vcx);
        assert_eq!(list.read_with(vcx, |p, _| p.highlighted), 1);
        press("enter", vcx);
        assert_eq!(state(vcx), (true, 66));
        press("escape", vcx);
        assert!(sheet.read_with(vcx, |s, _| s.picker.is_none()));
        assert!(shown(vcx));
    }

    /// Esc closes the list and not the sheet, wherever the focus is: in the
    /// field, or nowhere, as after a button that went as it was pressed. The
    /// next one is the sheet's.
    #[gpui_kit::test]
    fn esc_closes_the_list_then_the_sheet(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        allotment(&daemon);
        library(&daemon);
        for nowhere in [false, true] {
            let sheet = open(vcx, stores.clone());
            let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
            if nowhere {
                vcx.update_window(window, |_, window, cx| window.blur(cx))
                    .unwrap();
            }
            let shown = |vcx: &mut VisualTestContext| {
                vcx.update(|_, cx| sheet::current::<FolderSettingsSheet>(cx))
                    .is_some()
            };
            press("escape", vcx);
            assert!(sheet.read_with(vcx, |s, _| s.picker.is_none()));
            assert!(shown(vcx), "nowhere: {nowhere}");
            press("escape", vcx);
            assert!(!shown(vcx), "nowhere: {nowhere}");
        }
    }

    /// Another search is read from its first row, however far down the last
    /// one was.
    #[gpui_kit::test]
    fn another_search_starts_at_the_top(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        allotment(&daemon);
        library(&daemon);
        let sheet = open(vcx, stores);
        let list = picker(&sheet, vcx);
        for _ in 0..20 {
            press("down", vcx);
        }
        let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
        let top = |vcx: &mut VisualTestContext| {
            vcx.update_window(window, |_, window, cx| {
                window.draw(cx).clear(cx);
                window.draw(cx).clear(cx);
            })
            .unwrap();
            f32::from(list.read_with(vcx, |p, _| p.scroll.offset().y))
        };
        assert!(top(vcx) < 0., "the premise");
        gpui_kit::TestAppContext::simulate_input(vcx, window, "Garden");
        vcx.executor().advance_clock(SEARCH_DELAY);
        vcx.run_until_parked();
        assert_eq!(top(vcx), 0.);
    }

    /// The list opens at the sheet's end, under its fold: the sheet shows it to
    /// its end as an arrow moves in it, and as rows arrive.
    #[gpui_kit::test]
    fn the_sheet_brings_the_list_into_view(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        daemon.returns::<methods::FoldersGet>(
            serde_json::from_value(serde_json::json!({
                "id": "f1", "name": "Allotment", "canRename": true, "canWrite": true,
            }))
            .unwrap(),
        );
        library(&daemon);
        let sheet = open(vcx, stores);
        let list = picker(&sheet, vcx);
        let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
        gpui_kit::VisualTestContext::from_window(window, vcx)
            .simulate_resize(gpui_kit::size(px(WIDTH), px(640.)));
        // Where the list ends, and the sheet's own scrolling part above its
        // footer.
        let ends = |vcx: &mut VisualTestContext| {
            let viewport = vcx
                .update_window(window, |_, window, cx| {
                    // Laid out, scrolled as asked for, and laid out there.
                    for _ in 0..3 {
                        window.draw(cx).clear(cx);
                    }
                    window.viewport_size().height
                })
                .unwrap();
            let list = list.read_with(vcx, |p, _| p.scroll.bounds());
            assert!(list.size.height > px(200.), "{list:?}");
            assert!(list.top() > px(0.), "{list:?}");
            (f32::from(list.bottom()), f32::from(viewport) - 60.)
        };
        vcx.update(|_, cx| sheet::scroll_to(0., cx));
        vcx.run_until_parked();
        let (bottom, end) = ends(vcx);
        assert!(bottom > end, "the premise: {bottom} of {end}");
        press("down", vcx);
        let (bottom, end) = ends(vcx);
        assert!(bottom < end, "{bottom} of {end}");
        // Its rows anew, as an answer brings them.
        vcx.update(|_, cx| sheet::scroll_to(0., cx));
        vcx.run_until_parked();
        assert!(ends(vcx).0 > end);
        list.update(vcx, |p, cx| p.load_bases(cx));
        vcx.run_until_parked();
        let (bottom, end) = ends(vcx);
        assert!(bottom < end, "{bottom} of {end}");
    }

    /// Each one added puts a row above the list. In a low sheet it stays in
    /// view all the same, its field and Done with it, added by Return or by a
    /// click. One taken out above leaves the sheet where the user has it.
    #[gpui_kit::test]
    fn the_list_stays_in_view_as_rows_are_added_above_it(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        allotment(&daemon);
        library(&daemon);
        let sheet = open(vcx, stores);
        let list = picker(&sheet, vcx);
        let window = vcx.update(|_, cx| sheet::current_window(cx)).unwrap();
        VisualTestContext::from_window(window, vcx)
            .simulate_resize(gpui_kit::size(px(WIDTH), px(480.)));
        // The list's top and bottom, and the footer's top.
        let place = |vcx: &mut VisualTestContext| {
            let height = vcx
                .update_window(window, |_, window, cx| {
                    for _ in 0..3 {
                        window.draw(cx).clear(cx);
                    }
                    window.viewport_size().height
                })
                .unwrap();
            let list = list.read_with(vcx, |p, _| p.scroll.bounds());
            (
                f32::from(list.top()),
                f32::from(list.bottom()),
                f32::from(height) - 60.,
            )
        };
        let shown = |vcx: &mut VisualTestContext, after: &str| {
            let (top, bottom, end) = place(vcx);
            // Room for the field above it and for Done under it.
            assert!(
                top > 40. && bottom + 30. < end,
                "{after}: {top}, {bottom} of {end}"
            );
        };
        shown(vcx, "opened");
        for n in 1..=4 {
            press("enter", vcx);
            shown(vcx, &format!("Return {n}"));
        }
        for n in 1..=4 {
            click(&list, 1, vcx);
            shown(vcx, &format!("click {n}"));
        }
        let taken =
            |vcx: &mut VisualTestContext| sheet.read_with(vcx, |s, _| s.edit.knowledge.len());
        assert_eq!(taken(vcx), 8);

        vcx.update(|_, cx| sheet::scroll_to(0., cx));
        vcx.run_until_parked();
        let (top, ..) = place(vcx);
        sheet.update(vcx, |s, cx| s.remove_knowledge(0, cx));
        vcx.run_until_parked();
        assert_eq!(taken(vcx), 7);
        assert!(
            place(vcx).0 < top && place(vcx).0 > top - 80.,
            "the sheet moved"
        );
    }

    /// A page that fails keeps the ones before it, and is asked for again.
    #[gpui_kit::test]
    fn a_failed_page_is_asked_for_again(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        library(&daemon);
        let sheet = open(vcx, stores);
        let list = picker(&sheet, vcx);
        daemon.once::<methods::ComposerKnowledge>(Err(conduit_daemon::RpcError::new(
            conduit_protocol::ErrorCode::Timeout,
        )));
        let read = |vcx: &mut VisualTestContext| {
            list.read_with(vcx, |p, _| (p.bases.items.len(), p.bases.failed))
        };
        list.update(vcx, |p, cx| p.load_bases(cx));
        vcx.run_until_parked();
        assert_eq!(read(vcx), (30, true));
        list.update(vcx, |p, cx| p.retry(cx));
        vcx.run_until_parked();
        assert_eq!(read(vcx), (60, false));
        let pages: Vec<_> = daemon
            .calls::<methods::ComposerKnowledge>()
            .iter()
            .map(|c| c["page"].as_i64().unwrap())
            .collect();
        assert_eq!(pages, [1, 2, 2]);
    }
}
