//! The Artifacts page: the pages models made that the account's Open WebUI
//! server keeps, the account's own and those shared with it. Search, All /
//! Mine / Shared with Me, and the next pages as one scrolls.
//!
//! A click or Return opens one as an answer's chip does: in the side pane,
//! here beside the list, or in the browser where there is no room for it (and
//! on Windows and Linux). ↑/↓ choose; ⌘⌫ and the menu delete one's own, asked
//! first, as it goes for everybody it is shared with.

use std::rc::Rc;
use std::time::Duration;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::announce::Says as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::views::focus::{ControlExt as _, Ring};
use conduit_components::views::kit::{Button, Segment, Segmented};
use conduit_protocol::{MadeArtifactDto, NoticeLevel, SavedArtifactDto};
use gpui_kit::component::input::{Input, InputEvent, InputState};
use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::component::{VirtualListScrollHandle, v_virtual_list};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, AsyncApp, Context, ElementId, Entity, FocusHandle, Focusable, FontWeight,
    KeyDownEvent, MouseButton, MouseDownEvent, Pixels, Point, Role, SharedString, Subscription,
    Task, Window, div, px, relative, size,
};

use crate::actions::ArtifactMenu;
use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::SheetSpec;
use crate::stores::Stores;
use crate::stores::artifacts::SHOWN;
use crate::views::chat::made_artifact_chip::{self, name_of};
use crate::views::dates::{Form, format};
use crate::views::status::EndRoom;

const ROW_HEIGHT: f32 = 52.;
const MORE_HEIGHT: f32 = 44.;
/// The column the list keeps to in a wide window.
const COLUMN: f32 = 760.;

pub struct ArtifactsPane {
    stores: Stores,
    focus: FocusHandle,
    scroll: VirtualListScrollHandle,
    /// The rows [`Self::scroll`] is for, and what they were asked for with.
    rows: (Vec<String>, String, String),
    search: Entity<InputState>,
    search_task: Option<Task<()>>,
    /// The row the keys go to.
    pub chosen: Option<String>,
    /// The list was asked for: the page was shown while the account may use
    /// it.
    asked: bool,
    _subscriptions: Vec<Subscription>,
}

/// The artifact as the side pane and the browser open it.
fn made(artifact: &SavedArtifactDto) -> MadeArtifactDto {
    MadeArtifactDto {
        id: artifact.id.clone(),
        title: artifact.title.clone(),
    }
}

/// Why the list could not be read, in words.
fn failure_words(failure: &str, l: &L10n) -> String {
    match failure {
        "offline" => l.desktop_artifacts_offline(),
        "signedOut" => l.desktop_artifacts_signed_out(),
        "notAllowed" => l.desktop_artifacts_not_allowed(),
        _ => l.desktop_artifacts_load_failed(),
    }
}

impl ArtifactsPane {
    pub fn new(stores: Stores, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let search = cx.new(|cx| InputState::new(window, cx));
        let mut account = stores.accounts.read(cx).scope_key();
        let subscriptions = vec![
            cx.observe(&stores.artifacts, |this, _, cx| {
                this.hold_place(cx);
                cx.notify();
            }),
            cx.observe(&stores.session, |_, _, cx| cx.notify()),
            // Another account: what was typed goes, and the search waiting to
            // go with it.
            cx.observe_in(
                &stores.accounts,
                window,
                move |this, accounts, window, cx| {
                    let accounts = accounts.read(cx);
                    if accounts.list.is_none() || accounts.scope_key() == account {
                        return;
                    }
                    account = accounts.scope_key();
                    this.search_task = None;
                    this.chosen = None;
                    this.search.update(cx, |s, cx| s.set_value("", window, cx));
                    cx.notify();
                },
            ),
            cx.subscribe_in(&search, window, |this, state, e: &InputEvent, _, cx| {
                let value = state.read(cx).value().to_string();
                match e {
                    InputEvent::Change => this.search_soon(value, cx),
                    InputEvent::PressEnter { .. } => {
                        this.search_task = None;
                        this.stores
                            .artifacts
                            .update(cx, |a, cx| a.search(&value, cx));
                    }
                    _ => {}
                }
            }),
        ];
        let mut this = Self {
            stores,
            focus: cx.focus_handle(),
            scroll: VirtualListScrollHandle::new(),
            rows: Default::default(),
            search,
            search_task: None,
            chosen: None,
            asked: false,
            _subscriptions: subscriptions,
        };
        this.hold_place(cx);
        this.show(cx);
        this
    }

    /// The list may have changed: at the very top it stays there, and shows what comes
    /// in above; further down the first row in sight that is still there stays where it
    /// is, as in the sidebar.
    fn hold_place(&mut self, cx: &App) {
        let rows = match &self.stores.artifacts.read(cx).list {
            Some(list) => (
                list.items.iter().map(|a| a.id.clone()).collect(),
                list.query.clone(),
                list.shown.clone(),
            ),
            None => Default::default(),
        };
        let was = std::mem::replace(&mut self.rows, rows);
        let now = &self.rows;
        let scrolled = -f32::from(self.scroll.offset().y);
        if scrolled <= 0. || (&was.1, &was.2) != (&now.1, &now.2) {
            return;
        }
        let first = (scrolled / ROW_HEIGHT) as usize;
        let held = was.0.iter().enumerate().skip(first).find_map(|(ix, id)| {
            let now = now.0.iter().position(|now| now == id)?;
            // How much of it is above the edge is the first one's alone.
            let above = match ix == first {
                true => scrolled - first as f32 * ROW_HEIGHT,
                false => 0.,
            };
            Some(now as f32 * ROW_HEIGHT + above)
        });
        if let Some(held) = held {
            self.scroll
                .base_handle()
                .set_offset(gpui_kit::point(px(0.), px(-held)));
        }
    }

    fn usable(&self, cx: &App) -> bool {
        self.stores.session.read(cx).capabilities().artifacts
    }

    /// The page is shown again: the list is read again.
    pub fn show(&mut self, cx: &mut Context<Self>) {
        self.asked = self.usable(cx);
        if self.asked {
            self.stores.artifacts.update(cx, |a, cx| a.show(cx));
        }
    }

    fn search_soon(&mut self, value: String, cx: &mut Context<Self>) {
        let artifacts = self.stores.artifacts.clone();
        self.search_task = Some(cx.spawn(async move |_, cx: &mut AsyncApp| {
            cx.background_executor()
                .timer(Duration::from_millis(300))
                .await;
            cx.update(|cx| artifacts.update(cx, |a, cx| a.search(&value, cx)));
        }));
    }

    fn show_all(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.search.update(cx, |s, cx| s.set_value("", window, cx));
        self.search_task = None;
        self.stores.artifacts.update(cx, |a, cx| a.show_all(cx));
    }

    fn items(&self, cx: &App) -> Vec<SavedArtifactDto> {
        let list = self.stores.artifacts.read(cx).list.as_ref();
        list.map(|l| l.items.clone()).unwrap_or_default()
    }

    fn item(&self, id: &str, cx: &App) -> Option<SavedArtifactDto> {
        self.items(cx).into_iter().find(|a| a.id == id)
    }

    pub fn open(&mut self, id: &str, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(artifact) = self.item(id, cx) {
            self.chosen = Some(artifact.id.clone());
            made_artifact_chip::open_listed(&self.stores, &made(&artifact), window, cx);
            cx.notify();
        }
    }

    /// Asks, then deletes `id`, when it is the account's own.
    pub fn delete(&mut self, id: &str, window: &mut Window, cx: &mut Context<Self>) {
        let Some(artifact) = self.item(id, cx).filter(|a| a.mine) else {
            return;
        };
        let l = cx.l10n().clone();
        let spec = SheetSpec::new(
            l.desktop_artifact_delete_title(&name_of(&made(&artifact), &l)),
            l.desktop_artifact_delete_message(),
            l.delete(),
            l.cancel(),
        )
        .destructive();
        // Asked, and sent, only for the account it is shown for.
        let ask = crate::views::sheet::ask_for_account(&self.stores, window, spec, cx);
        let stores = self.stores.clone();
        let asked = stores.accounts.read(cx).scope_key();
        cx.spawn(async move |_, cx: &mut AsyncApp| {
            if !ask.await {
                return;
            }
            let deleted = cx.update(|cx| {
                stores
                    .artifacts
                    .update(cx, |a, cx| a.delete(&artifact.id, cx))
            });
            let answer = deleted.await;
            cx.update(|cx| match answer {
                Ok(()) => made_artifact_chip::close_listed(&artifact.id, cx),
                Err(_) if stores.accounts.read(cx).is_another(&asked) => {}
                Err(e) => {
                    log::warn!("artifacts.delete: {}", e.code.as_str());
                    let l = cx.l10n();
                    let words = match e.args.get("reason").map(String::as_str) {
                        Some("offline") => l.desktop_artifact_delete_offline(),
                        _ => l.desktop_artifact_not_deleted(),
                    };
                    stores.toasts.update(cx, |t, cx| {
                        let about = format!("artifact-{}", artifact.id);
                        t.show_about(NoticeLevel::Error, about, words, cx)
                    });
                    // It may be gone all the same.
                    stores.artifacts.update(cx, |a, cx| a.refresh(cx));
                }
            });
        })
        .detach();
    }

    fn on_menu(&mut self, a: &ArtifactMenu, window: &mut Window, cx: &mut Context<Self>) {
        match a.command.as_str() {
            "open" => self.open(&a.id, window, cx),
            "browser" => {
                if let Some(artifact) = self.item(&a.id, cx) {
                    made_artifact_chip::open_listed_in_browser(&self.stores, &made(&artifact), cx);
                }
            }
            "delete" => self.delete(&a.id, window, cx),
            _ => {}
        }
    }

    fn row_menu(
        &mut self,
        artifact: &SavedArtifactDto,
        position: Point<Pixels>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let l = cx.l10n().clone();
        if !self.focus.contains_focused(window, cx) {
            window.focus(&self.focus, cx);
        }
        let entry = |command: &str| {
            Box::new(ArtifactMenu {
                command: command.into(),
                id: artifact.id.clone(),
            })
        };
        let mut menu = NativeMenu::new()
            .menu(l.desktop_artifact_open(), entry("open"))
            .menu(l.terminal_open_in_browser_action(), entry("browser"));
        if artifact.mine {
            menu = menu
                .separator()
                .menu(l.desktop_delete_ellipsis(), entry("delete"));
        }
        menu.show(position, window, cx);
    }

    /// The list takes the keys: the page or a row has focus, not search.
    fn list_has_keys(&self, window: &Window, cx: &App) -> bool {
        crate::views::list_has_keys(&self.focus, &[self.search.focus_handle(cx)], window, cx)
    }

    fn on_key(&mut self, e: &KeyDownEvent, window: &mut Window, cx: &mut Context<Self>) -> bool {
        if !self.list_has_keys(window, cx) {
            return false;
        }
        let k = &e.keystroke;
        let m = &k.modifiers;
        let plain = !m.modified();
        let items = self.items(cx);
        let current = (self.chosen.as_ref()).and_then(|id| items.iter().position(|a| &a.id == id));
        match k.key.as_str() {
            "up" | "down" if plain => {
                let Some(last) = items.len().checked_sub(1) else {
                    return true;
                };
                let next = match (k.key.as_str(), current) {
                    ("down", Some(i)) => (i + 1).min(last),
                    ("down", None) => 0,
                    (_, Some(i)) => i.saturating_sub(1),
                    (_, None) => last,
                };
                let bottom = px((next + 1) as f32 * ROW_HEIGHT);
                if !EndRoom::clear(&self.scroll, bottom, cx) {
                    self.scroll
                        .scroll_to_item(next, gpui_kit::ScrollStrategy::Nearest);
                }
                self.chosen = Some(items[next].id.clone());
                let name = name_of(&made(&items[next]), cx.l10n());
                // The page has the keyboard, not the row: say which.
                crate::views::a11y::announce_row(&name, next, items.len(), cx);
                cx.notify();
                true
            }
            "enter" if plain => {
                if let Some(i) = current {
                    self.open(&items[i].id, window, cx);
                }
                current.is_some()
            }
            key if crate::keymap::deletes_item(key, m) => {
                if let Some(i) = current {
                    self.delete(&items[i].id, window, cx);
                }
                true
            }
            _ => false,
        }
    }

    fn header(&mut self, cx: &mut Context<Self>) -> AnyElement {
        let l = cx.l10n().clone();
        let shown = self.stores.artifacts.read(cx).shown.clone();
        let artifacts = self.stores.artifacts.clone();
        div()
            .flex_none()
            .w_full()
            .max_w(px(COLUMN))
            .mx_auto()
            .px(px(12.))
            .pt(px(10.))
            .pb(px(8.))
            .flex()
            .flex_col()
            .gap(px(8.))
            .child(
                div()
                    .id("artifacts-search")
                    .child(Input::new(&self.search).cleanable(true)),
            )
            .child(
                Segmented::new(
                    "artifacts-shown",
                    l.desktop_tasks_filter(),
                    vec![
                        Segment::new(l.desktop_artifacts_all()),
                        Segment::new(l.desktop_artifacts_mine()),
                        Segment::new(l.desktop_artifacts_shared()),
                    ],
                    SHOWN.iter().position(|s| *s == shown).unwrap_or(0),
                )
                .on_select(Rc::new(move |i, _, cx| {
                    artifacts.update(cx, |a, cx| a.choose(SHOWN[i], cx));
                })),
            )
            .into_any_element()
    }

    fn row(
        &mut self,
        artifact: &SavedArtifactDto,
        index: usize,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let l = cx.l10n().clone();
        let chosen = self.chosen.as_deref() == Some(artifact.id.as_str());
        let sub = if chosen {
            r.selected_text_subtle
        } else {
            r.text_subtle
        };
        let name = name_of(&made(artifact), &l);
        let detail = [
            (artifact.owner_name.as_deref())
                .map(|owner| crate::views::privacy::name(owner, cx).to_string())
                .map(|owner| l.shared_folder_owner(&owner)),
            (artifact.updated_at_ms).map(|ms| format(ms, Form::DateTime, l.locale())),
        ]
        .into_iter()
        .flatten()
        .collect::<Vec<_>>()
        .join(" · ");
        let id = artifact.id.clone();
        let of_menu = artifact.clone();
        div()
            .id(ElementId::NamedInteger(
                "artifacts-row".into(),
                index as u64,
            ))
            .debug_selector(|| format!("page-row-{index}"))
            .role(Role::Row)
            .aria_label(SharedString::from(format!("{name}, {detail}")))
            .aria_selected(chosen)
            .h(px(ROW_HEIGHT))
            .w_full()
            .max_w(px(COLUMN))
            .px(px(6.))
            .py(px(2.))
            .child(
                div()
                    .size_full()
                    .px(px(10.))
                    .flex()
                    .items_center()
                    .gap(px(10.))
                    .rounded(px(7.))
                    .cursor_pointer()
                    .when(chosen, |d| d.bg(r.selected))
                    .when(!chosen, |d| d.hover(|s| s.bg(r.overlay_hover)))
                    .child(icon(IconName::AppWindow, 16., r.text))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .flex()
                            .flex_col()
                            .gap(px(1.))
                            .child(
                                div()
                                    .truncate()
                                    .text_size(px(t.metrics.body))
                                    .font_weight(FontWeight::MEDIUM)
                                    .text_color(r.text)
                                    .child(SharedString::from(name)),
                            )
                            .child(
                                div()
                                    .truncate()
                                    .text_size(px(t.metrics.small))
                                    .text_color(sub)
                                    .child(SharedString::from(detail)),
                            ),
                    ),
            )
            .on_click(cx.listener(move |this, _, window, cx| {
                // From the search field too: the list takes the keys.
                if !this.list_has_keys(window, cx) {
                    window.focus(&this.focus, cx);
                }
                this.open(&id, window, cx);
            }))
            .on_mouse_down(
                MouseButton::Right,
                cx.listener(move |this, ev: &MouseDownEvent, window, cx| {
                    cx.stop_propagation();
                    this.chosen = Some(of_menu.id.clone());
                    this.row_menu(&of_menu, ev.position, window, cx)
                }),
            )
            .keyboard_list_item(Ring::Inset(7.), window, cx)
            .into_any_element()
    }

    /// The row after the last: the next page is read as it comes on screen,
    /// and after one that failed, when asked.
    fn more_row(&mut self, cx: &mut Context<Self>) -> AnyElement {
        let l = cx.l10n().clone();
        let r = cx.conduit().roles;
        let small = cx.conduit().metrics.small;
        let store = self.stores.artifacts.read(cx);
        let stopped = (store.list.as_ref()).is_some_and(|list| list.failure.is_some());
        let row = div()
            .h(px(MORE_HEIGHT))
            .flex()
            .items_center()
            .justify_center();
        if (stopped || store.failed) && !store.loading_more {
            let artifacts = self.stores.artifacts.clone();
            return row
                .child(
                    Button::new("artifacts-more-retry", l.desktop_try_again())
                        .ghost()
                        .on_click(Rc::new(move |_, _, cx| {
                            artifacts.update(cx, |a, cx| a.load_more(cx))
                        })),
                )
                .into_any_element();
        }
        let artifacts = self.stores.artifacts.clone();
        cx.defer(move |cx| artifacts.update(cx, |a, cx| a.load_more(cx)));
        row.child(
            div()
                .id("artifacts-more")
                .role(Role::Status)
                .text_size(px(small))
                .text_color(r.text_subtle)
                .child(SharedString::from(l.desktop_loading())),
        )
        .into_any_element()
    }

    fn message(
        &self,
        text: String,
        hint: Option<String>,
        action: Option<AnyElement>,
        cx: &App,
    ) -> AnyElement {
        let t = cx.conduit();
        let r = t.roles;
        div()
            .id("artifacts-message")
            .role(Role::Status)
            .aria_label(SharedString::from(text.clone()))
            .when_some(hint.clone(), |d, h| d.aria_description(h))
            .flex_1()
            .flex()
            .flex_col()
            .items_center()
            .justify_center()
            .gap(px(8.))
            .px(px(24.))
            .text_center()
            .child(
                div()
                    .max_w(px(420.))
                    .text_size(px(t.metrics.control))
                    .text_color(r.text_subtle)
                    .child(SharedString::from(text)),
            )
            .when_some(hint, |d, h| {
                d.child(
                    div()
                        .max_w(px(420.))
                        .text_size(px(t.metrics.small))
                        .line_height(relative(1.35))
                        .text_color(r.text_subtle)
                        .child(SharedString::from(h)),
                )
            })
            .children(action)
            .into_any_element()
    }

    fn body(&mut self, cx: &mut Context<Self>) -> AnyElement {
        let l = cx.l10n().clone();
        let store = self.stores.artifacts.read(cx);
        let (list, loading, failed) = (store.list.clone(), store.loading, store.failed);
        let asked_for = (store.query.clone(), store.shown.clone());
        let artifacts = self.stores.artifacts.clone();
        let retry = |id: &'static str| {
            let artifacts = artifacts.clone();
            Button::new(id, l.desktop_try_again()).on_click(Rc::new(move |_, _, cx| {
                artifacts.update(cx, |a, cx| a.refresh(cx))
            }))
        };
        // Another search's rows are not this one's, nor is its emptiness.
        let list =
            list.filter(|list| !loading || (list.query.clone(), list.shown.clone()) == asked_for);
        let Some(list) = list else {
            return if loading || !failed {
                self.message(l.desktop_loading(), None, None, cx)
            } else {
                let words = l.desktop_artifacts_load_failed();
                self.message(
                    words,
                    None,
                    Some(retry("artifacts-retry").into_any_element()),
                    cx,
                )
            };
        };
        let failure = (list.failure.as_deref())
            .or(failed.then_some("failed"))
            .map(|failure| failure_words(failure, &l));
        if list.items.is_empty() {
            if let Some(words) = failure {
                return self.message(
                    words,
                    None,
                    Some(retry("artifacts-retry").into_any_element()),
                    cx,
                );
            }
            if loading {
                return self.message(l.desktop_loading(), None, None, cx);
            }
            if list.query.is_empty() && list.shown == SHOWN[0] {
                let hint = Some(l.desktop_artifacts_empty_hint());
                return self.message(l.desktop_artifacts_empty(), hint, None, cx);
            }
            let this = cx.entity().downgrade();
            let all = Button::new("artifacts-show-all", l.desktop_artifacts_show_all()).on_click(
                Rc::new(move |_, window, cx| {
                    let _ = this.update(cx, |p, cx| p.show_all(window, cx));
                }),
            );
            let words = l.desktop_artifacts_no_match();
            return self.message(words, None, Some(all.into_any_element()), cx);
        }
        let mut sizes = vec![size(px(COLUMN), px(ROW_HEIGHT)); list.items.len()];
        if list.has_more {
            sizes.push(size(px(COLUMN), px(MORE_HEIGHT)));
        }
        sizes.extend(EndRoom::row(COLUMN, cx));
        let t = cx.conduit().clone();
        div()
            .flex_1()
            .min_h_0()
            .flex()
            .flex_col()
            // What was read before stands under why it could not be read again.
            .children(failure.map(|words| {
                div()
                    .flex_none()
                    .w_full()
                    .max_w(px(COLUMN))
                    .mx_auto()
                    .px(px(16.))
                    .py(px(6.))
                    .flex()
                    .items_center()
                    .gap(px(8.))
                    .child(
                        div()
                            .id("artifacts-stale")
                            .role(Role::Status)
                            .flex_1()
                            .text_size(px(t.metrics.small))
                            .text_color(t.roles.text_subtle)
                            .says(SharedString::from(words)),
                    )
                    .child(retry("artifacts-stale-retry").ghost())
            }))
            .child(
                v_virtual_list(
                    cx.entity(),
                    "artifacts-rows",
                    Rc::new(sizes),
                    |this, range, window, cx| {
                        let items = this.items(cx);
                        let more = this.stores.artifacts.read(cx);
                        let more = more.list.as_ref().is_some_and(|l| l.has_more);
                        range
                            .map(|i| match items.get(i) {
                                // Centred inside: the list ignores a row's own margins.
                                Some(artifact) => div()
                                    .w_full()
                                    .flex()
                                    .justify_center()
                                    .child(this.row(artifact, i, window, cx))
                                    .into_any_element(),
                                None if more && i == items.len() => this.more_row(cx),
                                None => div().into_any_element(),
                            })
                            .collect()
                    },
                )
                .track_scroll(&self.scroll)
                .flex_1(),
            )
            .into_any_element()
    }
}

impl Focusable for ArtifactsPane {
    fn focus_handle(&self, _: &App) -> FocusHandle {
        self.focus.clone()
    }
}

impl Render for ArtifactsPane {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let r = cx.conduit().roles;
        let l = cx.l10n().clone();
        let page = div()
            .id("artifacts-pane")
            .flex_1()
            .min_h_0()
            .w_full()
            .flex()
            .flex_col()
            .bg(r.content);
        if !self.usable(cx) {
            self.asked = false;
            let words = l.desktop_artifacts_not_allowed();
            return page
                .child(self.message(words, None, None, cx))
                .into_any_element();
        }
        if !self.asked {
            self.show(cx);
        }
        let hint = l.desktop_artifacts_search();
        crate::views::forms::follow_placeholder(&self.search, hint, window, cx);
        let focus = self.focus.clone();
        page.key_context("ArtifactsPane")
            .track_focus(&self.focus)
            .on_mouse_down(MouseButton::Left, move |_, window, cx| {
                if !focus.contains_focused(window, cx) {
                    window.focus(&focus, cx);
                }
            })
            .on_action(
                cx.listener(|this, a: &ArtifactMenu, window, cx| this.on_menu(a, window, cx)),
            )
            .on_key_down(cx.listener(|this, e: &KeyDownEvent, window, cx| {
                if this.on_key(e, window, cx) {
                    cx.stop_propagation();
                }
            }))
            .child(self.header(cx))
            .child(self.body(cx))
            .into_any_element()
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{ArtifactList, methods};
    use gpui_kit::{TestAppContext, VisualTestContext};
    use serde_json::json;

    use super::*;
    use crate::shell::sheet::HeldAnswers;
    use crate::stores::navigation::{AreaItem, Selection};
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::views::main_window::MainWindow;
    use crate::views::main_window::chat_menu_tests::{bench_on_a_chat, chats};

    /// `from..to`, every third of them shared by Robin.
    fn rows(from: usize, to: usize, more: bool) -> serde_json::Value {
        let items: Vec<_> = (from..to)
            .map(|n| match n % 3 {
                2 => json!({"id": format!("a{n}"), "title": format!("Boat {n}"), "ownerName": "Robin"}),
                _ => json!({"id": format!("a{n}"), "title": format!("Tides {n}"), "mine": true}),
            })
            .collect();
        json!({"items": items, "total": 80, "hasMore": more})
    }

    /// The main window on the Artifacts page, for an account that has them.
    fn bench<'a>(
        daemon: &FakeDaemon,
        cx: &'a mut TestAppContext,
    ) -> (
        Stores,
        Entity<MainWindow>,
        Entity<ArtifactsPane>,
        &'a mut VisualTestContext,
    ) {
        let (stores, view, vcx) = bench_on_a_chat(daemon, cx);
        vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
        stores.session.update(vcx, |s, cx| {
            let mut now = s.system_capabilities.clone().unwrap_or_default();
            now.artifacts = true;
            s.system_capabilities = Some(now);
            cx.notify();
        });
        stores
            .navigation
            .update(vcx, |n, cx| n.open_item(AreaItem::Artifacts, cx));
        vcx.run_until_parked();
        let areas = view.read_with(vcx, |v, _| v.area_pane.clone());
        let pane = areas.read_with(vcx, |a, _| a.artifacts.clone().expect("no page"));
        (stores, view, pane, vcx)
    }

    fn said(vcx: &mut VisualTestContext) -> Vec<String> {
        let nodes = crate::views::test_nodes(vcx);
        nodes.into_iter().map(|(_, label)| label).collect()
    }

    /// The row after the last asks for the next page as it comes on screen,
    /// and not before.
    #[gpui_kit::test]
    fn the_next_page_is_read_as_one_scrolls_to_it(cx: &mut TestAppContext) {
        let daemon = chats();
        daemon.on::<methods::ArtifactsList>(|asked| {
            Ok(match asked["more"] == json!(true) {
                true => rows(0, 80, false),
                false => rows(0, 60, true),
            })
        });
        let (stores, _, pane, vcx) = bench(&daemon, cx);
        assert_eq!(daemon.calls::<methods::ArtifactsList>().len(), 1);
        pane.update(vcx, |p, cx| {
            p.scroll
                .scroll_to_item(60, gpui_kit::ScrollStrategy::Bottom);
            cx.notify();
        });
        vcx.run_until_parked();
        let calls = daemon.calls::<methods::ArtifactsList>();
        assert_eq!(calls.len(), 2, "{calls:?}");
        assert_eq!(calls[1]["more"], true);
        let len = |s: &crate::stores::artifacts::SavedArtifactsStore| {
            s.list.as_ref().map(|l| l.items.len())
        };
        assert_eq!(stores.artifacts.read_with(vcx, |s, _| len(s)), Some(80));
    }

    /// One made elsewhere comes in above: seen where the list stands at its very top, and
    /// further down without moving the row that is read.
    #[gpui_kit::test]
    fn a_new_one_shows_at_the_top_and_moves_nothing_further_down(cx: &mut TestAppContext) {
        let daemon = chats();
        let has = |from: usize| {
            daemon.on::<methods::ArtifactsList>(move |_| Ok(rows(from, 60, false)));
        };
        has(10);
        let (stores, _, pane, vcx) = bench(&daemon, cx);
        let read_again = |from: usize, vcx: &mut VisualTestContext| {
            has(from);
            stores.artifacts.update(vcx, |a, cx| a.refresh(cx));
            vcx.run_until_parked();
            pane.read_with(vcx, |p, _| (p.rows.0[0].clone(), p.scroll.offset().y))
        };
        assert_eq!(read_again(9, vcx), ("a9".into(), px(0.)));
        pane.update(vcx, |p, cx| {
            let to = gpui_kit::point(px(0.), px(-(10. * ROW_HEIGHT + 7.)));
            p.scroll.base_handle().set_offset(to);
            cx.notify();
        });
        vcx.run_until_parked();
        let held = px(-(12. * ROW_HEIGHT + 7.));
        assert_eq!(read_again(7, vcx), ("a7".into(), held));

        // The first in sight is taken away: the next one stands in its place, whole.
        for (gone, top) in [(vec!["a19"], 12.), (vec!["a18", "a19", "a20", "a21"], 11.)] {
            pane.update(vcx, |p, _| {
                let to = gpui_kit::point(px(0.), held);
                p.scroll.base_handle().set_offset(to);
            });
            let mut list = rows(7, 60, false);
            let items = list["items"].as_array_mut().unwrap();
            items.retain(|a| !gone.iter().any(|gone| a["id"] == *gone));
            daemon.on::<methods::ArtifactsList>(move |_| Ok(list.clone()));
            stores.artifacts.update(vcx, |a, cx| a.refresh(cx));
            vcx.run_until_parked();
            let at = pane.read_with(vcx, |p, _| p.scroll.offset().y);
            assert_eq!(at, px(-(top * ROW_HEIGHT)), "{gone:?}");
            read_again(7, vcx);
        }
    }

    /// Opened from the list, a page stands beside it, and not beside a chat:
    /// the chats' pane stays closed. It goes when it is deleted.
    #[cfg(target_os = "macos")]
    #[gpui_kit::test]
    fn a_page_opens_beside_the_list_and_goes_with_it(cx: &mut TestAppContext) {
        let daemon = chats();
        daemon.on::<methods::ArtifactsList>(|_| Ok(rows(0, 3, false)));
        daemon.on::<methods::ArtifactsDelete>(|_| Ok(rows(1, 3, false)));
        // The page never comes: a test window can make no web view.
        let _held = daemon.hold::<methods::EmbedsArtifact>();
        let (stores, view, pane, vcx) = bench(&daemon, cx);
        let side = view.read_with(vcx, |v, _| v.side_pane.clone());
        let beside = |vcx: &mut VisualTestContext| {
            vcx.run_until_parked();
            (
                side.read_with(vcx, |s, _| s.has_listed()),
                said(vcx).contains(&"Tides 0".to_string()),
            )
        };
        let open = |vcx: &mut VisualTestContext| {
            pane.update_in(vcx, |p, window, cx| p.open("a0", window, cx));
        };
        open(vcx);
        assert_eq!(beside(vcx), (true, true));
        assert_eq!(
            daemon.calls::<methods::EmbedsArtifact>()[0]["artifact"],
            json!({"id": "a0", "title": "Tides 0"})
        );
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        assert_eq!(beside(vcx), (false, false), "beside a chat");
        let layout = side.read_with(vcx, |s, _| s.layout_for_test());
        assert!(!layout.read_with(vcx, |l, _| l.state.side_pane_open));

        // Nor in the chats' pane, where that is open.
        layout.update(vcx, |l, cx| l.set_side_pane_open(true, cx));
        let back = |vcx: &mut VisualTestContext| {
            stores
                .navigation
                .update(vcx, |n, cx| n.open_item(AreaItem::Artifacts, cx));
            vcx.run_until_parked();
            open(vcx);
        };
        back(vcx);
        assert!(beside(vcx).0);
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        assert_eq!(beside(vcx), (false, false), "in the chats' pane");
        assert!(layout.read_with(vcx, |l, _| l.state.side_pane_open));

        back(vcx);
        assert!(beside(vcx).0);
        // View › Hide Side Pane is about this page, and not the chats' pane.
        let menu = |vcx: &mut VisualTestContext| {
            // The keyboard comes back to the window in the next frame.
            crate::views::main_window::chat_menu_tests::redraw(vcx);
            vcx.update(|_, cx| crate::menus::menu_state(cx).side_pane)
        };
        let press = |vcx: &mut VisualTestContext| {
            vcx.dispatch_action(ToggleSidePane);
            vcx.run_until_parked();
        };
        let chats =
            |vcx: &mut VisualTestContext| layout.read_with(vcx, |l, _| l.state.side_pane_open);
        use crate::actions::ToggleSidePane;
        use crate::menus::{SidePaneToggle as T, appkit_enables};
        vcx.cx.update(crate::register_actions);
        assert_eq!(menu(vcx), Some(T::Page));
        assert!(
            appkit_enables(vcx, &ToggleSidePane),
            "Hide Side Pane is off"
        );
        press(vcx);
        assert_eq!(beside(vcx), (false, false), "Hide left the page open");
        assert_eq!(menu(vcx), Some(T::Nothing));
        assert!(
            !appkit_enables(vcx, &ToggleSidePane),
            "Show Side Pane is on with nothing to show"
        );
        press(vcx);
        assert!(chats(vcx), "the chats' pane went with it");
        stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
        vcx.run_until_parked();
        assert_eq!(menu(vcx), Some(T::Chats { open: true }));
        press(vcx);
        assert_eq!(menu(vcx), Some(T::Chats { open: false }));

        back(vcx);
        assert!(beside(vcx).0);
        pane.update_in(vcx, |p, window, cx| p.delete("a0", window, cx));
        vcx.run_until_parked();
        let yes = vcx.update(|_, cx| cx.global_mut::<HeldAnswers>().0.pop().expect("not asked"));
        yes.send(true).unwrap();
        assert!(!beside(vcx).0, "a deleted page stays open");
    }

    /// A page the server was away for is asked for once more when it gives the
    /// list again, and not while it is still away.
    #[cfg(target_os = "macos")]
    #[gpui_kit::test]
    fn a_page_the_server_was_away_for_opens_with_the_list(cx: &mut TestAppContext) {
        let daemon = chats();
        daemon.on::<methods::ArtifactsList>(|_| Ok(rows(0, 3, false)));
        daemon.on::<methods::EmbedsArtifact>(|_| {
            let mut away = conduit_daemon::RpcError::new(conduit_protocol::ErrorCode::Offline);
            away.args.insert("reason".into(), "offline".into());
            Err(away)
        });
        let (stores, _, pane, vcx) = bench(&daemon, cx);
        pane.update_in(vcx, |p, window, cx| p.open("a0", window, cx));
        vcx.run_until_parked();
        let mut asked = vec![daemon.calls::<methods::EmbedsArtifact>().len()];
        for failure in [Some("offline"), None, None] {
            daemon.on::<methods::ArtifactsList>(move |_| {
                let mut list = rows(0, 3, false);
                list["failure"] = json!(failure);
                Ok(list)
            });
            stores.artifacts.update(vcx, |a, cx| a.refresh(cx));
            vcx.run_until_parked();
            asked.push(daemon.calls::<methods::EmbedsArtifact>().len());
        }
        assert_eq!(asked, [1, 1, 2, 3]);
    }

    /// Only the account's own is deleted, and only on a yes; where it isn't
    /// known whether it was, that is said, and the list read again.
    #[gpui_kit::test]
    fn deleting_asks_first_and_is_for_ones_own(cx: &mut TestAppContext) {
        let daemon = chats();
        daemon.on::<methods::ArtifactsList>(|_| Ok(rows(0, 3, false)));
        let (stores, _, pane, vcx) = bench(&daemon, cx);
        let ask = |id: &str, vcx: &mut VisualTestContext| {
            pane.update_in(vcx, |p, window, cx| p.delete(id, window, cx));
            vcx.run_until_parked();
            vcx.update(|_, cx| cx.global_mut::<HeldAnswers>().0.pop())
        };
        assert!(ask("a2", vcx).is_none(), "Robin's");
        ask("a0", vcx).expect("not asked").send(false).unwrap();
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::ArtifactsDelete>().is_empty());

        let mut lost = conduit_daemon::RpcError::new(conduit_protocol::ErrorCode::Offline);
        lost.args.insert("reason".into(), "offline".into());
        daemon.once::<methods::ArtifactsDelete>(Err(lost));
        ask("a0", vcx).expect("not asked").send(true).unwrap();
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ArtifactsDelete>(),
            [json!({"id": "a0"})]
        );
        let words = vcx.update(|_, cx| cx.l10n().desktop_artifact_delete_offline());
        let told = stores
            .toasts
            .read_with(vcx, |t, _| t.toasts.iter().any(|t| t.message == words));
        assert!(told, "not said");
        assert_eq!(daemon.calls::<methods::ArtifactsList>().len(), 2);
    }

    /// Nothing there, nothing found, and a list that could not be read are
    /// told apart; what was read before stays under why it can't be read
    /// again.
    #[gpui_kit::test]
    fn an_empty_list_and_one_not_read_are_told_apart(cx: &mut TestAppContext) {
        let daemon = chats();
        daemon.returns::<methods::ArtifactsList>(ArtifactList::default());
        let (stores, _, _, vcx) = bench(&daemon, cx);
        let l = vcx.update(|_, cx| cx.l10n().clone());
        assert!(said(vcx).contains(&l.desktop_artifacts_empty()));
        for (answer, words, row) in [
            (
                json!({"query": "tide"}),
                l.desktop_artifacts_no_match(),
                false,
            ),
            (
                json!({"query": "tide", "failure": "offline"}),
                l.desktop_artifacts_offline(),
                false,
            ),
            (
                json!({"query": "tide", "failure": "notAllowed"}),
                l.desktop_artifacts_not_allowed(),
                false,
            ),
            (
                json!({"query": "tide", "failure": "offline", "items": [{"id": "a1", "title": "Tides"}]}),
                l.desktop_artifacts_offline(),
                true,
            ),
        ] {
            daemon.on::<methods::ArtifactsList>(move |_| Ok(answer.clone()));
            stores.artifacts.update(vcx, |a, cx| {
                a.search("tide", cx);
                a.refresh(cx);
            });
            vcx.run_until_parked();
            let labels = said(vcx);
            assert!(labels.contains(&words), "{words}: {labels:?}");
            assert_eq!(
                labels.iter().any(|l| l.starts_with("Tides")),
                row,
                "{words}"
            );
        }
        assert!(matches!(
            stores
                .navigation
                .read_with(vcx, |n, _| n.selection().clone()),
            Selection::Area(AreaItem::Artifacts)
        ));
    }
}
