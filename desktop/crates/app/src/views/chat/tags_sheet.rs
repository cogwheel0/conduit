//! Tags…, for an Open WebUI chat (its menus' Tags…): the chat's tags as its
//! server keeps them, each taken off with its ×, or clicked to show every
//! chat with it in the sidebar (`tag:` in its search, as Open WebUI's own
//! search box reads it); a field that tags the chat; and the account's
//! other tags to add with a click.
//!
//! Every change shows at once and goes through the daemon
//! (`chats.tags.add/remove`), which asks its server in the order they were
//! made and answers the chat's tags; the list follows its `chats.changed`. The
//! sheet belongs to the account it opened under: another account taking
//! over closes it, and nothing of the first is sent or shown after.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::views::focus::{ControlExt as _, Ring};
use conduit_components::views::kit::{Button, IconButton};
use conduit_protocol::{TagDto, TagList};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    App, Context, Entity, FocusHandle, Focusable, Role, SharedString, Subscription, Task, Window,
    div, px, relative,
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

/// Adds the tags in `more` that `all` lacks, by id.
fn learn(all: &mut Vec<TagDto>, more: &[TagDto]) {
    for tag in more {
        if !all.iter().any(|t| t.id == tag.id) {
            all.push(tag.clone());
        }
    }
}

/// A tag's id, as Open WebUI makes it of the name.
fn id_of(name: &str) -> String {
    name.replace(' ', "_").to_lowercase()
}

/// A tag put on the chat, or taken off, that is not answered yet.
struct Change {
    number: u64,
    name: String,
    add: bool,
}

pub struct TagsSheet {
    stores: Stores,
    chat_id: String,
    /// The account the sheet opened under.
    account: Option<String>,
    /// Nobody is known to be in charge: the service started again.
    account_unread: bool,
    /// Every tag the account has, once read, with those learned since.
    pub all: Option<Vec<TagDto>>,
    /// The chat's tags, as the daemon last answered; None until it has.
    pub tags: Option<Vec<TagDto>>,
    /// The chat's tags could not be read.
    pub failed: bool,
    pub name: Entity<InputState>,
    changes: Vec<Change>,
    /// The number of the last change, and of the newest whose answer is in `tags`.
    last: u64,
    taken: u64,
    /// How many typed names were handed in.
    handed_in: u64,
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
        let account = stores.accounts.read(cx).scope_key();
        let subscriptions = vec![
            cx.subscribe_in(
                &name,
                window,
                |this: &mut Self, _, e: &InputEvent, window, cx| match e {
                    InputEvent::PressEnter { .. } => this.add_typed(window, cx),
                    InputEvent::Change => cx.notify(),
                    _ => {}
                },
            ),
            // Another account: the chat and its tags are not its own.
            cx.observe(&stores.accounts, |this: &mut Self, accounts, cx| {
                let accounts = accounts.read(cx);
                if accounts.is_another(&this.account) {
                    super::sheets::close(cx);
                } else if accounts.known_scope().is_none() {
                    this.account_unread = true;
                } else if std::mem::take(&mut this.account_unread)
                    && (this.tags.is_none() || this.all.is_none())
                {
                    // Asked of the service that ended.
                    this.failed = false;
                    this.read(cx);
                    cx.notify();
                }
            }),
        ];
        name.update(cx, |i, cx| i.focus(window, cx));
        let focus = cx.focus_handle();
        let mut sheet = Self {
            stores,
            chat_id,
            account,
            account_unread: false,
            all: None,
            tags: None,
            failed: false,
            name,
            changes: vec![],
            last: 0,
            taken: 0,
            handed_in: 0,
            focus,
            _subscriptions: subscriptions,
        };
        sheet.read(cx);
        sheet
    }

    /// Asks for the account's tags and the chat's.
    fn read(&mut self, cx: &mut Context<Self>) {
        let list = self.stores.chat_list.read(cx);
        let (all, tags) = (list.all_tags(cx), list.chat_tags(&self.chat_id, cx));
        cx.spawn(async move |this, cx| {
            let result = all.await;
            let _ = this.update(cx, |s: &mut Self, cx| {
                if !s.same_account(cx) {
                    return;
                }
                match result {
                    // Tags learned from a change that answered first stay.
                    Ok(list) => {
                        let mut all = list.tags;
                        learn(&mut all, s.all.as_deref().unwrap_or_default());
                        s.all = Some(all);
                    }
                    Err(e) => log::warn!("chats.tags.all: {e}"),
                }
                cx.notify();
            });
        })
        .detach();
        cx.spawn(async move |this, cx| {
            let result = tags.await;
            let _ = this.update(cx, |s: &mut Self, cx| {
                // A change that answered first is newer.
                if !s.same_account(cx) || s.tags.is_some() {
                    return;
                }
                match result {
                    Ok(list) => s.adopt(list),
                    Err(e) => {
                        log::warn!("chats.tags.get: {e}");
                        s.failed = true;
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    fn same_account(&self, cx: &App) -> bool {
        !self.stores.accounts.read(cx).is_another(&self.account)
    }

    /// The chat's tags are `list`, and they are the account's.
    fn adopt(&mut self, list: TagList) {
        learn(self.all.get_or_insert_with(Vec::new), &list.tags);
        self.failed = false;
        self.tags = Some(list.tags);
    }

    /// The chat's tags with the changes on their way; empty until they are read.
    pub fn shown(&self) -> Vec<TagDto> {
        let Some(mut shown) = self.tags.clone() else {
            return vec![];
        };
        // One older than the answer in `tags` is in that already.
        for change in self.changes.iter().filter(|c| c.number > self.taken) {
            let id = id_of(&change.name);
            if !change.add {
                shown.retain(|t| t.id != id);
            } else if !shown.iter().any(|t| t.id == id) {
                let known = self.all.iter().flatten().find(|t| t.id == id);
                shown.push(known.cloned().unwrap_or(TagDto {
                    id,
                    name: change.name.clone(),
                }));
            }
        }
        shown
    }

    /// The account's tags the chat does not have, by name; none until the
    /// chat's own are read.
    pub fn suggestions(&self) -> Vec<TagDto> {
        if self.tags.is_none() {
            return vec![];
        }
        let on = self.shown();
        let mut rest: Vec<TagDto> = self
            .all
            .iter()
            .flatten()
            .filter(|t| !on.iter().any(|o| o.id == t.id))
            .cloned()
            .collect();
        rest.sort_by_key(|t| t.name.to_lowercase());
        rest
    }

    fn typed(&self, cx: &App) -> String {
        self.name.read(cx).value().trim().to_string()
    }

    /// Add tag: the name typed. The field empties for the next one, and
    /// has the name back if the tag could not be added (unless something
    /// else was typed meanwhile).
    pub fn add_typed(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let name = self.typed(cx);
        if name.is_empty() {
            return;
        }
        self.name.update(cx, |i, cx| i.set_value("", window, cx));
        self.handed_in += 1;
        let mine = self.handed_in;
        let added = self.change(&name, true, cx);
        cx.spawn_in(window, async move |this, cx| {
            if added.await {
                return;
            }
            let _ = this.update_in(cx, |s: &mut Self, window, cx| {
                // Emptied by the next name's own way in, it is that one's.
                if s.handed_in == mine && s.name.read(cx).value().is_empty() {
                    s.name.update(cx, |i, cx| i.set_value(name, window, cx));
                }
            });
        })
        .detach();
    }

    /// Tags the chat with `name` (`add`), or takes the tag off; true once
    /// it is done. Nothing is sent once another account is in use.
    pub fn change(&mut self, name: &str, add: bool, cx: &mut Context<Self>) -> Task<bool> {
        if !self.same_account(cx) {
            return Task::ready(false);
        }
        let id = self.chat_id.clone();
        let task = self
            .stores
            .chat_list
            .update(cx, |c, cx| c.tag(&id, name, add, cx));
        self.last += 1;
        let number = self.last;
        self.changes.push(Change {
            number,
            name: name.into(),
            add,
        });
        cx.notify();
        cx.spawn(async move |this, cx| {
            let result = task.await;
            this.update(cx, |s: &mut Self, cx| {
                s.changes.retain(|c| c.number != number);
                cx.notify();
                // A failure is the list store's to say.
                match result {
                    Ok(list) if s.same_account(cx) => {
                        if number > s.taken {
                            s.taken = number;
                            s.adopt(list);
                        }
                        true
                    }
                    _ => false,
                }
            })
            .unwrap_or(false)
        })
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
        let shown = self.shown();
        let chip = |ix: usize, tag: &TagDto, window: &mut Window, cx: &mut Context<Self>| {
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
                .rounded(px(4.))
                .text_size(px(m.small))
                .text_color(r.text)
                .child(SharedString::from(name.clone()))
                .on_click(move |_, _, cx| TagsSheet::show_tagged(&show, cx))
                .keyboard_control(Ring::Outset(4.), window, cx);
            let sheet = weak.clone();
            let off = name.clone();
            div()
                .flex()
                .items_center()
                .gap(px(2.))
                .pl(px(9.))
                .pr(px(2.))
                .h(px(24.))
                .rounded_full()
                .border_1()
                .border_color(r.border)
                .bg(r.content)
                .child(label)
                .child(
                    IconButton::new(
                        ("tag-remove", ix),
                        IconName::X,
                        l10n.desktop_remove_tag(&name),
                    )
                    .size(20., 11.)
                    .on_click(Rc::new(move |_, _, cx| {
                        let _ = sheet.update(cx, |s, cx| s.change(&off, false, cx).detach());
                    })),
                )
        };
        let note = |text: String| {
            div()
                .text_size(px(m.small))
                .text_color(r.text_subtle)
                .child(SharedString::from(text))
                .into_any_element()
        };
        let current = if self.tags.is_none() {
            note(if self.failed {
                l10n.desktop_action_failed()
            } else {
                l10n.desktop_loading()
            })
        } else if shown.is_empty() {
            note(l10n.desktop_tags_none())
        } else {
            let chips: Vec<_> = shown
                .iter()
                .enumerate()
                .map(|(ix, tag)| chip(ix, tag, window, cx))
                .collect();
            div()
                .id("tags-current")
                .role(Role::List)
                .flex()
                .flex_wrap()
                .gap(px(6.))
                .children(chips)
                .into_any_element()
        };
        let can_add = !self.typed(cx).is_empty();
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
        let suggestions = self.suggestions();
        let offset = shown.len();
        let body = div()
            .id("tags-body")
            .size_full()
            .overflow_y_scroll()
            .flex()
            .flex_col()
            .gap(px(12.))
            .pb(px(4.))
            .child(current)
            .child(field)
            .when(!suggestions.is_empty(), |d| {
                d.child(
                    div()
                        .flex()
                        .flex_col()
                        .gap(px(6.))
                        .child(
                            conduit_components::views::kit::heading(
                                "tags-other-title",
                                l10n.desktop_tags_other(),
                                2,
                                m.caption,
                                gpui_kit::FontWeight::NORMAL,
                                r.text_subtle,
                            )
                            .line_height(relative(1.35)),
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
                                        .on_click(Rc::new(move |_, _, cx| {
                                            let _ = sheet.update(cx, |s, cx| {
                                                s.change(&name, true, cx).detach()
                                            });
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
    use crate::stores::rpc::fake::FakeDaemon;

    fn tag(id: &str, name: &str) -> TagDto {
        TagDto {
            id: id.into(),
            name: name.into(),
        }
    }

    /// A chat tagged Garden on its server (the list's row carries no tags,
    /// as the daemon lists them), on an account whose tags are Garden and
    /// Work notes. `prepare` sets up the daemon before the sheet opens.
    fn bench(
        cx: &mut TestAppContext,
        prepare: impl FnOnce(&FakeDaemon),
    ) -> (
        FakeDaemon,
        Stores,
        Entity<TagsSheet>,
        &mut VisualTestContext,
    ) {
        let (daemon, stores, _) = crate::views::sheet::bench::bench(cx);
        let list: ChatList = serde_json::from_value(serde_json::json!({
            "chats": [{"id": "c1", "title": "Tide tables", "updatedAtMs": 1,
                       "menu": {"tags": true}}],
        }))
        .unwrap();
        daemon.returns::<methods::ChatsList>(list);
        daemon.returns::<methods::ChatsTagsAll>(TagList {
            tags: vec![tag("garden", "Garden"), tag("work_notes", "Work notes")],
        });
        daemon.returns::<methods::ChatsTagsGet>(TagList {
            tags: vec![tag("garden", "Garden")],
        });
        prepare(&daemon);
        stores.chat_list.update(cx, |c, cx| c.refresh(cx));
        let s = stores.clone();
        let (sheet, vcx) =
            cx.add_window_view(move |window, cx| TagsSheet::new(s, "c1".into(), window, cx));
        vcx.run_until_parked();
        (daemon, stores, sheet, vcx)
    }

    fn names(tags: Vec<TagDto>) -> Vec<String> {
        tags.into_iter().map(|t| t.name).collect()
    }

    /// The service starts again while the tags are read, and is asked for them once
    /// the account is known.
    #[gpui_kit::test]
    fn a_restarted_service_is_asked_for_the_tags_again(cx: &mut TestAppContext) {
        use crate::stores::accounts::tests::{account, list};
        let mut held = None;
        let (daemon, stores, sheet, vcx) = bench(cx, |d| {
            d.once::<methods::ChatsTagsGet>(Err(conduit_daemon::RpcError::new(
                conduit_protocol::ErrorCode::ConnectionFailed,
            )));
            held = Some(d.hold::<methods::ChatsTagsGet>());
        });
        stores.accounts.update(vcx, |a, cx| a.reset(cx));
        held.take().unwrap().release();
        vcx.run_until_parked();
        sheet.read_with(vcx, |s, _| assert!(s.tags.is_none() && s.failed));
        stores.accounts.update(vcx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        vcx.run_until_parked();
        sheet.read_with(vcx, |s, _| {
            assert_eq!((names(s.shown()), s.failed), (vec!["Garden".into()], false));
        });
        assert_eq!(daemon.calls::<methods::ChatsTagsGet>().len(), 2);
    }

    /// The chat's tags come from its server: the list's row has none.
    #[gpui_kit::test]
    fn the_chats_tags_show_by_name_and_the_others_are_offered(cx: &mut TestAppContext) {
        let (daemon, _, sheet, vcx) = bench(cx, |_| {});
        assert_eq!(
            daemon.calls::<methods::ChatsTagsGet>(),
            [serde_json::json!({"id": "c1"})]
        );
        sheet.read_with(vcx, |s, _| {
            assert_eq!(names(s.shown()), ["Garden"]);
            assert_eq!(names(s.suggestions()), ["Work notes"]);
        });
    }

    /// Return in the field tags the chat with the name typed, the field
    /// empties, and the chat's tags are the daemon's answer.
    #[gpui_kit::test]
    fn return_tags_the_chat_with_the_name_typed(cx: &mut TestAppContext) {
        let (daemon, _, sheet, vcx) = bench(cx, |d| {
            d.returns::<methods::ChatsTagsAdd>(TagList {
                tags: vec![tag("garden", "Garden"), tag("seed_swap", "Seed swap")],
            });
        });
        vcx.simulate_input("  Seed swap ");
        vcx.simulate_keystrokes("enter");
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ChatsTagsAdd>(),
            [serde_json::json!({"chatId": "c1", "name": "Seed swap"})]
        );
        sheet.read_with(vcx, |s, cx| {
            assert_eq!(names(s.shown()), ["Garden", "Seed swap"]);
            assert!(s.name.read(cx).value().is_empty());
            assert_eq!(names(s.suggestions()), ["Work notes"]);
        });
        // Nothing typed: nothing sent.
        vcx.simulate_keystrokes("enter");
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsTagsAdd>().len(), 1);
    }

    /// A tag that could not be added leaves its name in the field.
    #[gpui_kit::test]
    fn a_tag_that_could_not_be_added_keeps_its_name(cx: &mut TestAppContext) {
        let (_, _, sheet, vcx) = bench(cx, |d| {
            d.on::<methods::ChatsTagsAdd>(|_| {
                Err(conduit_daemon::protocol::error("server.error", "refused"))
            });
        });
        vcx.simulate_input("Seed swap");
        vcx.simulate_keystrokes("enter");
        vcx.run_until_parked();
        sheet.read_with(vcx, |s, cx| {
            assert_eq!(s.name.read(cx).value(), "Seed swap");
            assert_eq!(names(s.shown()), ["Garden"]);
        });
    }

    #[gpui_kit::test]
    fn a_tag_is_taken_off_by_name(cx: &mut TestAppContext) {
        let (daemon, _, sheet, vcx) = bench(cx, |d| {
            d.returns::<methods::ChatsTagsRemove>(TagList::default());
        });
        sheet.update(vcx, |s, cx| s.change("Garden", false, cx).detach());
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ChatsTagsRemove>(),
            [serde_json::json!({"chatId": "c1", "name": "Garden"})]
        );
        sheet.read_with(vcx, |s, _| {
            assert!(s.shown().is_empty());
            assert_eq!(names(s.suggestions()), ["Garden", "Work notes"]);
        });
    }

    /// Tags show as they are pressed, while others are on their way, and as the chat
    /// has them where one is refused.
    #[gpui_kit::test]
    fn tags_show_as_they_are_pressed(cx: &mut TestAppContext) {
        let (daemon, _, sheet, vcx) = bench(cx, |_| {});
        let shown = |vcx: &mut VisualTestContext| {
            sheet.read_with(vcx, |s, _| (names(s.shown()), names(s.suggestions())))
        };
        let press = |name: &str, add: bool, vcx: &mut VisualTestContext| {
            sheet.update(vcx, |s, cx| s.change(name, add, cx).detach());
        };
        let both = [tag("garden", "Garden"), tag("work_notes", "Work notes")];
        daemon.returns::<methods::ChatsTagsAdd>(TagList {
            tags: both.to_vec(),
        });
        daemon.returns::<methods::ChatsTagsRemove>(TagList {
            tags: both[1..].to_vec(),
        });
        let adding = daemon.hold::<methods::ChatsTagsAdd>();
        let removing = daemon.hold::<methods::ChatsTagsRemove>();
        press("Work notes", true, vcx);
        press("Garden", false, vcx);
        let after = (vec!["Work notes".to_string()], vec!["Garden".to_string()]);
        assert_eq!(shown(vcx), after);
        assert_eq!(daemon.calls::<methods::ChatsTagsRemove>().len(), 1);
        // The answer of the first has the tag the second takes off.
        adding.release();
        vcx.run_until_parked();
        assert_eq!(shown(vcx), after);
        removing.release();
        vcx.run_until_parked();
        assert_eq!(shown(vcx), after);

        daemon.once::<methods::ChatsTagsRemove>(Err(conduit_daemon::protocol::error(
            "server.error",
            "refused",
        )));
        press("Work notes", false, vcx);
        assert!(shown(vcx).0.is_empty());
        vcx.run_until_parked();
        assert_eq!(shown(vcx), after);
    }

    /// A tag added and taken off stays off where the second answer comes first.
    #[gpui_kit::test]
    fn an_older_change_is_not_laid_over_a_newer_answer(cx: &mut TestAppContext) {
        let garden = || TagList {
            tags: vec![tag("garden", "Garden")],
        };
        let (daemon, _, sheet, vcx) = bench(cx, |d| {
            d.returns::<methods::ChatsTagsAdd>(TagList {
                tags: vec![tag("garden", "Garden"), tag("work_notes", "Work notes")],
            });
            d.returns::<methods::ChatsTagsRemove>(garden());
        });
        let adding = daemon.hold::<methods::ChatsTagsAdd>();
        for add in [true, false] {
            sheet.update(vcx, |s, cx| s.change("Work notes", add, cx).detach());
        }
        vcx.run_until_parked();
        sheet.read_with(vcx, |s, _| assert_eq!(names(s.shown()), ["Garden"]));
        adding.release();
        vcx.run_until_parked();
        sheet.read_with(vcx, |s, _| assert_eq!(names(s.shown()), ["Garden"]));
    }

    /// Two names handed in one after the other, both refused: the field has the last.
    #[gpui_kit::test]
    fn a_refused_name_leaves_the_field_to_the_next(cx: &mut TestAppContext) {
        let (daemon, _, sheet, vcx) = bench(cx, |d| {
            d.on::<methods::ChatsTagsAdd>(|_| {
                Err(conduit_daemon::protocol::error("server.error", "refused"))
            });
        });
        let held = daemon.hold::<methods::ChatsTagsAdd>();
        for name in ["Seed swap", "Tide tables"] {
            vcx.simulate_input(name);
            vcx.simulate_keystrokes("enter");
        }
        assert_eq!(daemon.calls::<methods::ChatsTagsAdd>().len(), 2);
        held.release_one();
        vcx.run_until_parked();
        let typed = |vcx: &mut VisualTestContext| {
            sheet.read_with(vcx, |s, cx| s.name.read(cx).value().to_string())
        };
        assert_eq!(typed(vcx), "");
        held.release();
        vcx.run_until_parked();
        assert_eq!(typed(vcx), "Tide tables");
    }

    /// A tag added before the account's tags are read is still offered
    /// once it is taken off again.
    #[gpui_kit::test]
    fn a_tag_added_before_the_accounts_tags_arrive_stays_offered(cx: &mut TestAppContext) {
        let held = std::cell::RefCell::new(None);
        let (daemon, _, sheet, vcx) = bench(cx, |d| {
            *held.borrow_mut() = Some(d.hold::<methods::ChatsTagsAll>());
            d.once::<methods::ChatsTagsAdd>(Ok(TagList {
                tags: vec![tag("garden", "Garden"), tag("seed_swap", "Seed swap")],
            }));
            d.once::<methods::ChatsTagsRemove>(Ok(TagList {
                tags: vec![tag("garden", "Garden")],
            }));
        });
        sheet.update(vcx, |s, cx| s.change("Seed swap", true, cx).detach());
        vcx.run_until_parked();
        held.take().unwrap().release();
        vcx.run_until_parked();
        sheet.update(vcx, |s, cx| s.change("Seed swap", false, cx).detach());
        vcx.run_until_parked();
        sheet.read_with(vcx, |s, _| {
            assert_eq!(names(s.suggestions()), ["Seed swap", "Work notes"]);
        });
        assert_eq!(daemon.calls::<methods::ChatsTagsRemove>().len(), 1);
    }

    /// Another account taking over: the first's tags, read late, are never
    /// shown, and nothing more is sent for its chat.
    #[gpui_kit::test]
    fn another_account_gets_nothing_of_the_sheet(cx: &mut TestAppContext) {
        let held = std::cell::RefCell::new(None);
        let (daemon, stores, sheet, vcx) = bench(cx, |d| {
            *held.borrow_mut() = Some(d.hold::<methods::ChatsTagsGet>());
        });
        crate::views::sheet::bench::switch_account(&stores, vcx);
        held.take().unwrap().release();
        vcx.run_until_parked();
        let sent = sheet.update(vcx, |s, cx| s.change("Work notes", true, cx));
        vcx.run_until_parked();
        assert!(!vcx.foreground_executor().block_test(sent));
        sheet.read_with(vcx, |s, _| assert!(s.tags.is_none()));
        assert!(daemon.calls::<methods::ChatsTagsAdd>().is_empty());
    }

    #[test]
    fn a_tag_is_searched_for_as_the_web_app_searches() {
        assert_eq!(tag_query("Work notes"), "tag:Work notes");
    }
}
