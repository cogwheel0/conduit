//! Tags…, for an Open WebUI chat (its menus' Tags…): the chat's tags, each
//! taken off with its ×, or clicked to show every chat with it in the
//! sidebar (`tag:` in its search, as Open WebUI's own search box reads
//! it); a field that tags the chat; and the account's other tags to add
//! with a click.
//!
//! Every change goes through the daemon (`chats.tags.add/remove`), whose
//! answer is the chat's tags; the list follows its `chats.changed`.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::{Button, IconButton};
use conduit_protocol::TagDto;
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    App, Context, Entity, FocusHandle, Focusable, Role, SharedString, Subscription, Window, div,
    px, relative,
};

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::views::forms;

pub const WIDTH: f32 = 440.;
pub const HEIGHT: f32 = 330.;

/// Opens Tags… for `chat_id` on `window`.
pub fn open(chat_id: String, window: &mut Window, cx: &mut App) -> Option<Entity<TagsSheet>> {
    let stores = cx
        .try_global::<crate::AppState>()
        .map(|s| s.stores.clone())?;
    let title = cx.l10n().desktop_workspace_model_tags();
    super::sheets::open(window, WIDTH, HEIGHT, &title, cx, move |window, cx| {
        TagsSheet::new(stores, chat_id, window, cx)
    })
}

/// The sidebar search that lists the chats tagged `name`.
pub fn tag_query(name: &str) -> String {
    format!("tag:{name}")
}

pub struct TagsSheet {
    stores: Stores,
    chat_id: String,
    /// Every tag the account has, once read.
    pub all: Option<Vec<TagDto>>,
    /// The chat's tags, as the daemon last answered (by id until it has).
    pub tags: Option<Vec<TagDto>>,
    pub name: Entity<InputState>,
    /// A change is on its way.
    pub busy: bool,
    focus: FocusHandle,
    _subscriptions: Vec<Subscription>,
}

impl TagsSheet {
    pub fn new(
        stores: Stores,
        chat_id: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let l = cx.l10n().clone();
        let name = forms::input(l.desktop_tag_name(), false, window, cx);
        let subscriptions = vec![cx.subscribe_in(
            &name,
            window,
            |this: &mut Self, _, e: &InputEvent, window, cx| match e {
                InputEvent::PressEnter { .. } => this.add_typed(window, cx),
                InputEvent::Change => cx.notify(),
                _ => {}
            },
        )];
        name.update(cx, |i, cx| i.focus(window, cx));
        let focus = cx.focus_handle();
        let all = stores.chat_list.read(cx).all_tags(cx);
        cx.spawn(async move |this, cx| {
            let result = all.await;
            let _ = this.update(cx, |s: &mut Self, cx| {
                match result {
                    Ok(list) => s.all = Some(list.tags),
                    // Its tags still show, by id; only the suggestions go.
                    Err(e) => log::warn!("chats.tags.all: {e}"),
                }
                cx.notify();
            });
        })
        .detach();
        Self {
            stores,
            chat_id,
            all: None,
            tags: None,
            name,
            busy: false,
            focus,
            _subscriptions: subscriptions,
        }
    }

    /// The chat's tags with their names: the daemon's last answer, else the
    /// list's ids named from the account's tags.
    pub fn shown(&self, cx: &App) -> Vec<TagDto> {
        if let Some(tags) = &self.tags {
            return tags.clone();
        }
        let ids = self
            .stores
            .chat_list
            .read(cx)
            .find(&self.chat_id)
            .map(|c| c.tags.clone())
            .unwrap_or_default();
        ids.into_iter()
            .map(|id| {
                let name = self
                    .all
                    .iter()
                    .flatten()
                    .find(|t| t.id == id)
                    .map(|t| t.name.clone())
                    .unwrap_or_else(|| id.clone());
                TagDto { id, name }
            })
            .collect()
    }

    /// The account's tags the chat does not have, by name.
    pub fn suggestions(&self, cx: &App) -> Vec<TagDto> {
        let on: Vec<String> = self.shown(cx).into_iter().map(|t| t.id).collect();
        let mut rest: Vec<TagDto> = self
            .all
            .iter()
            .flatten()
            .filter(|t| !on.contains(&t.id))
            .cloned()
            .collect();
        rest.sort_by_key(|t| t.name.to_lowercase());
        rest
    }

    fn typed(&self, cx: &App) -> String {
        self.name.read(cx).value().trim().to_string()
    }

    /// Add tag: the name typed, then the field empties for the next.
    pub fn add_typed(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let name = self.typed(cx);
        if name.is_empty() || self.busy {
            return;
        }
        self.name.update(cx, |i, cx| i.set_value("", window, cx));
        self.change(&name, true, cx);
    }

    /// Tags the chat with `name` (`add`), or takes the tag off.
    pub fn change(&mut self, name: &str, add: bool, cx: &mut Context<Self>) {
        let id = self.chat_id.clone();
        let task = self
            .stores
            .chat_list
            .update(cx, |c, cx| c.tag(&id, name, add, cx));
        self.busy = true;
        cx.notify();
        cx.spawn(async move |this, cx| {
            let result = task.await;
            let _ = this.update(cx, |s: &mut Self, cx| {
                s.busy = false;
                // A failure is the list store's to say.
                if let Ok(list) = result {
                    for tag in &list.tags {
                        let all = s.all.get_or_insert_with(Vec::new);
                        if !all.iter().any(|t| t.id == tag.id) {
                            all.push(tag.clone());
                        }
                    }
                    s.tags = Some(list.tags);
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// The sidebar lists the chats tagged `name`, and the sheet goes.
    pub fn show_tagged(name: &str, cx: &mut App) {
        let query = tag_query(name);
        super::sheets::close(cx);
        crate::views::sheet::once_sheet_window_gone(cx, move |cx| {
            crate::with_main_view(cx, move |main, window, cx| {
                main.search_chats(&query, window, cx)
            });
        });
    }
}

impl Focusable for TagsSheet {
    fn focus_handle(&self, _: &App) -> FocusHandle {
        self.focus.clone()
    }
}

impl Render for TagsSheet {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let l10n = cx.l10n().clone();
        let (r, m) = (t.roles, t.metrics);
        let weak = cx.entity().downgrade();
        let shown = self.shown(cx);
        let chip = |ix: usize, tag: &TagDto, removable: bool| {
            let name = tag.name.clone();
            let show = name.clone();
            let label = div()
                .id(("tag-show", ix))
                .role(Role::Button)
                .aria_label(SharedString::from(l10n.desktop_show_tagged(&name)))
                .tooltip({
                    let tip = l10n.desktop_show_tagged(&name);
                    move |window, cx| {
                        gpui_kit::component::tooltip::Tooltip::new(tip.clone()).build(window, cx)
                    }
                })
                .cursor_pointer()
                .text_size(px(m.small))
                .text_color(r.text)
                .child(SharedString::from(name.clone()))
                .on_click(move |_, _, cx| TagsSheet::show_tagged(&show, cx));
            div()
                .flex()
                .items_center()
                .gap(px(2.))
                .pl(px(9.))
                .pr(px(if removable { 2. } else { 9. }))
                .h(px(24.))
                .rounded_full()
                .border_1()
                .border_color(r.border)
                .bg(r.content)
                .child(label)
                .when(removable, |d| {
                    let sheet = weak.clone();
                    let off = name.clone();
                    d.child(
                        IconButton::new(
                            ("tag-remove", ix),
                            IconName::X,
                            l10n.desktop_remove_tag(&name),
                        )
                        .size(20., 11.)
                        .disabled(self.busy)
                        .on_click(Rc::new(move |_, _, cx| {
                            let _ = sheet.update(cx, |s, cx| s.change(&off, false, cx));
                        })),
                    )
                })
        };
        let current = if shown.is_empty() {
            div()
                .text_size(px(m.small))
                .text_color(r.text_subtle)
                .child(SharedString::from(l10n.desktop_tags_none()))
                .into_any_element()
        } else {
            div()
                .id("tags-current")
                .role(Role::List)
                .flex()
                .flex_wrap()
                .gap(px(6.))
                .children(
                    shown
                        .iter()
                        .enumerate()
                        .map(|(ix, tag)| chip(ix, tag, true)),
                )
                .into_any_element()
        };
        let can_add = !self.busy && !self.typed(cx).is_empty();
        let add = div().debug_selector(|| "tags-add".into()).child(
            Button::new("tags-add", l10n.desktop_add_tag())
                .disabled(!can_add)
                .on_click(Rc::new({
                    let s = weak.clone();
                    move |_, window, cx| {
                        let _ = s.update(cx, |s, cx| s.add_typed(window, cx));
                    }
                })),
        );
        let field = div()
            .flex()
            .items_center()
            .gap(px(8.))
            .child(div().flex_1().min_w_0().child(forms::field(
                l10n.desktop_tag_name(),
                &self.name,
                None,
                None,
                window,
                cx,
            )))
            .child(add);
        let suggestions = self.suggestions(cx);
        let offset = shown.len();
        let body = div()
            .flex()
            .flex_col()
            .gap(px(12.))
            .child(current)
            .child(field)
            .when(!suggestions.is_empty(), |d| {
                d.child(
                    div()
                        .flex()
                        .flex_col()
                        .gap(px(6.))
                        .child(
                            div()
                                .text_size(px(m.caption))
                                .line_height(relative(1.35))
                                .text_color(r.text_subtle)
                                .child(SharedString::from(l10n.desktop_tags_other())),
                        )
                        .child(
                            div()
                                .id("tags-other")
                                .flex()
                                .flex_wrap()
                                .gap(px(6.))
                                .children(suggestions.iter().enumerate().map(|(ix, tag)| {
                                    let sheet = weak.clone();
                                    let name = tag.name.clone();
                                    Button::new(("tags-suggest", offset + ix), tag.name.clone())
                                        .disabled(self.busy)
                                        .on_click(Rc::new(move |_, _, cx| {
                                            let _ =
                                                sheet.update(cx, |s, cx| s.change(&name, true, cx));
                                        }))
                                })),
                        ),
                )
            });
        let done = div()
            .debug_selector(|| "tags-done".into())
            .child(
                Button::new("tags-done", l10n.done())
                    .primary()
                    .on_click(Rc::new(|_, _, cx| super::sheets::close(cx))),
            )
            .into_any_element();
        super::sheets::frame(
            "tags-sheet",
            l10n.desktop_workspace_model_tags(),
            None,
            body.into_any_element(),
            vec![done],
            super::sheets::close,
            &t,
        )
        .track_focus(&self.focus)
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{ChatList, TagList, methods};
    use gpui_kit::{TestAppContext, VisualTestContext};

    use super::*;

    fn tag(id: &str, name: &str) -> TagDto {
        TagDto {
            id: id.into(),
            name: name.into(),
        }
    }

    /// A chat tagged `garden`, on an account whose tags are Garden and
    /// Work notes.
    fn bench(
        cx: &mut TestAppContext,
    ) -> (
        crate::stores::rpc::fake::FakeDaemon,
        Entity<TagsSheet>,
        &mut VisualTestContext,
    ) {
        let (daemon, stores, _) = crate::views::sheet::bench::bench(cx);
        let list: ChatList = serde_json::from_value(serde_json::json!({
            "chats": [{"id": "c1", "title": "Tide tables", "updatedAtMs": 1,
                       "tags": ["garden"], "menu": {"tags": true}}],
        }))
        .unwrap();
        daemon.returns::<methods::ChatsList>(list);
        daemon.returns::<methods::ChatsTagsAll>(TagList {
            tags: vec![tag("garden", "Garden"), tag("work_notes", "Work notes")],
        });
        stores.chat_list.update(cx, |c, cx| c.refresh(cx));
        let (sheet, vcx) =
            cx.add_window_view(move |window, cx| TagsSheet::new(stores, "c1".into(), window, cx));
        vcx.run_until_parked();
        (daemon, sheet, vcx)
    }

    fn names(tags: Vec<TagDto>) -> Vec<String> {
        tags.into_iter().map(|t| t.name).collect()
    }

    #[gpui_kit::test]
    fn the_chats_tags_show_by_name_and_the_others_are_offered(cx: &mut TestAppContext) {
        let (_, sheet, vcx) = bench(cx);
        sheet.read_with(vcx, |s, cx| {
            assert_eq!(names(s.shown(cx)), ["Garden"]);
            assert_eq!(names(s.suggestions(cx)), ["Work notes"]);
        });
    }

    /// Return in the field tags the chat with the name typed, the field
    /// empties, and the chat's tags are the daemon's answer.
    #[gpui_kit::test]
    fn return_tags_the_chat_with_the_name_typed(cx: &mut TestAppContext) {
        let (daemon, sheet, vcx) = bench(cx);
        daemon.returns::<methods::ChatsTagsAdd>(TagList {
            tags: vec![tag("garden", "Garden"), tag("seed_swap", "Seed swap")],
        });
        vcx.simulate_input("  Seed swap ");
        vcx.simulate_keystrokes("enter");
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ChatsTagsAdd>(),
            [serde_json::json!({"chatId": "c1", "name": "Seed swap"})]
        );
        sheet.read_with(vcx, |s, cx| {
            assert_eq!(names(s.shown(cx)), ["Garden", "Seed swap"]);
            assert!(s.name.read(cx).value().is_empty());
            // A tag new to the account is one of its tags now.
            assert_eq!(names(s.suggestions(cx)), ["Work notes"]);
        });
        // Nothing typed: nothing sent.
        vcx.simulate_keystrokes("enter");
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsTagsAdd>().len(), 1);
    }

    #[gpui_kit::test]
    fn a_tag_is_taken_off_by_name(cx: &mut TestAppContext) {
        let (daemon, sheet, vcx) = bench(cx);
        daemon.returns::<methods::ChatsTagsRemove>(TagList::default());
        sheet.update(vcx, |s, cx| s.change("Garden", false, cx));
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ChatsTagsRemove>(),
            [serde_json::json!({"chatId": "c1", "name": "Garden"})]
        );
        sheet.read_with(vcx, |s, cx| {
            assert!(s.shown(cx).is_empty());
            assert_eq!(names(s.suggestions(cx)), ["Garden", "Work notes"]);
        });
    }

    #[test]
    fn a_tag_is_searched_for_as_the_web_app_searches() {
        assert_eq!(tag_query("Work notes"), "tag:Work notes");
    }
}
