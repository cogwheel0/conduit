//! A channel's members, as the phone's members sheet
//! (`channel_members_sheet.dart`): who is in it, by name, with search and
//! a page at a time; and, for a group the user manages, Add People… (users
//! and groups, as the account's sharing rules allow) and Remove.
//!
//! The list is the core's (`channels.memberPage`, the core's member
//! controller for the owner who opened it): this sheet only draws it.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::announce::{Priority, Says as _, live_text};
use conduit_components::assets::{IconName, icon};
use conduit_components::theme::with_alpha;
use conduit_components::views::kit::{Button, IconButton, avatar};
use conduit_protocol::{
    AccessPrincipal, AccessPrincipalQuery, ChannelMemberChangeResult, ChannelMemberDto,
    ChannelMemberListPhase, ChannelMemberPage, ChannelMemberQuery, ChannelMemberRemove,
    ChannelMembersAdd, NoticeLevel, methods,
};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, AsyncApp, Context, ElementId, Entity, FontWeight, Role, SharedString,
    Subscription, Task, WeakEntity, Window, div, px,
};

use super::model::initials;
use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::SheetSpec;
use crate::stores::Stores;
use crate::stores::leaving::Leaving;
use crate::stores::rpc::Rpc;
use crate::views::sheet::{self, SheetBody};
use crate::views::words;

pub const WIDTH: f32 = 480.;

/// Members… for channel `channel_id` on `window`.
pub fn open(stores: Stores, channel_id: String, window: &mut Window, cx: &mut App) {
    sheet::open(window, WIDTH, cx, move |w, cx| {
        MembersSheet::new(stores, channel_id, w, cx)
    });
}

/// What the sheet shows: the members, or the people to add.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Mode {
    Members,
    Adding,
}

pub struct MembersSheet {
    stores: Stores,
    rpc: Rpc,
    pub channel_id: String,
    pub page: Option<ChannelMemberPage>,
    /// Those removed here that the daemon has not answered for.
    leaving: Leaving<ChannelMemberDto>,
    pub mode: Mode,
    pub search: Entity<InputState>,
    /// Add People: what the search found, and who is chosen.
    pub found: Vec<AccessPrincipal>,
    /// The last search didn't reach the server.
    find_failure: Option<String>,
    /// Counts the searches that failed: each is heard, also in the same words.
    failed_searches: u64,
    pub chosen: Vec<AccessPrincipal>,
    pub busy: bool,
    pub error: Option<String>,
    /// Counts the changes that failed: each failure is heard, even in the
    /// words of the one before (see [`Self::failed`]).
    failures: u64,
    /// Empty the search field on the next frame.
    clear_search: bool,
    _subscriptions: Vec<Subscription>,
    _load: Option<Task<()>>,
    _find: Option<Task<()>>,
}

impl MembersSheet {
    pub fn new(
        stores: Stores,
        channel_id: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let rpc = stores.connection.read(cx).rpc();
        let l = cx.l10n().clone();
        let search =
            cx.new(|cx| InputState::new(window, cx).placeholder(l.channel_members_search_hint()));
        search.update(cx, |s, cx| s.focus(window, cx));
        let subscriptions = vec![
            cx.subscribe_in(&search, window, |this, state, e: &InputEvent, _, cx| {
                if let InputEvent::Change = e {
                    let query = state.read(cx).value().trim().to_string();
                    match this.mode {
                        Mode::Members => this.load(query, false, cx),
                        Mode::Adding => this.find(query, cx),
                    }
                }
            }),
            // Its people and changes belong to the account it opened for.
            sheet::close_with_account(&stores, cx),
        ];
        let mut this = Self {
            stores,
            rpc,
            channel_id,
            page: None,
            leaving: Leaving::default(),
            mode: Mode::Members,
            search,
            found: vec![],
            find_failure: None,
            failed_searches: 0,
            chosen: vec![],
            busy: false,
            error: None,
            failures: 0,
            clear_search: false,
            _subscriptions: subscriptions,
            _load: None,
            _find: None,
        };
        this.load(String::new(), false, cx);
        this
    }

    /// `channels.memberPage`: the first page of `query`, or the next one.
    pub fn load(&mut self, query: String, more: bool, cx: &mut Context<Self>) {
        let call = self
            .rpc
            .call::<methods::ChannelsMemberPage>(&ChannelMemberQuery {
                channel_id: self.channel_id.clone(),
                query,
                more,
            });
        self._load = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    match result {
                        Ok(page) => s.adopt(page),
                        Err(e) => {
                            log::warn!("channels.memberPage: {e}");
                            if let Some(p) = s.page.as_mut() {
                                p.phase = ChannelMemberListPhase::Failed;
                            }
                        }
                    }
                    cx.notify();
                });
            }),
        );
    }

    /// The first page again, of what is in the field now.
    fn search_again(&mut self, cx: &mut Context<Self>) {
        let query = match self.mode {
            Mode::Members => self.search.read(cx).value().trim().to_string(),
            Mode::Adding => String::new(),
        };
        self.load(query, false, cx);
    }

    /// Shows `page` without who is being removed.
    fn adopt(&mut self, page: ChannelMemberPage) {
        self.page = Some(page);
        self.hide_leaving();
    }

    fn hide_leaving(&mut self) {
        if let Some(page) = &mut self.page {
            let hidden = self.leaving.hide(&mut page.members, |m| &m.id) as i64;
            page.total = page.total.map(|total| total - hidden);
        }
    }

    pub fn load_more(&mut self, cx: &mut Context<Self>) {
        let query = self
            .page
            .as_ref()
            .map(|p| p.query.clone())
            .unwrap_or_default();
        self.load(query, true, cx);
    }

    /// Add People…: the search finds people and groups instead.
    pub fn start_adding(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.mode = Mode::Adding;
        self.chosen.clear();
        self.search.update(cx, |s, cx| s.set_value("", window, cx));
        self.search.update(cx, |s, cx| s.focus(window, cx));
        self.find(String::new(), cx);
        cx.notify();
    }

    pub fn stop_adding(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.mode = Mode::Members;
        self.chosen.clear();
        self.end_search();
        self.search.update(cx, |s, cx| s.set_value("", window, cx));
        self.load(String::new(), false, cx);
        cx.notify();
    }

    /// Add People: people and groups matching `query` (people only for a
    /// typed name, as the phone's picker).
    pub fn find(&mut self, query: String, cx: &mut Context<Self>) {
        let call = self
            .rpc
            .call::<methods::AccessPrincipals>(&AccessPrincipalQuery { query });
        self._find = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    s.find_failure =
                        words::search_not_reached(&result, |kind| s.may_add(kind), cx.l10n());
                    s.failed_searches += u64::from(s.find_failure.is_some());
                    // Not the matches of the search before a failed one.
                    s.found = match result {
                        Ok(list) => list.items,
                        Err(e) => {
                            log::warn!("access.principals: {e}");
                            vec![]
                        }
                    };
                    cx.notify();
                });
            }),
        );
    }

    /// Nothing a search found, or still finds, is offered any more.
    fn end_search(&mut self) {
        self._find = None;
        self.find_failure = None;
        self.found.clear();
    }

    fn is_member(&self, id: &str) -> bool {
        self.page
            .as_ref()
            .is_some_and(|p| p.members.iter().any(|m| m.id == id))
    }

    /// Whom the account may add: a `user`, a `group`, as its rules say.
    fn may_add(&self, kind: &str) -> bool {
        let Some(page) = &self.page else {
            return false;
        };
        match kind {
            "group" => page.allow_groups,
            _ => page.allow_users,
        }
    }

    pub fn toggle_chosen(&mut self, principal: AccessPrincipal, cx: &mut Context<Self>) {
        if let Some(i) = self
            .chosen
            .iter()
            .position(|p| p.id == principal.id && p.r#type == principal.r#type)
        {
            self.chosen.remove(i);
        } else {
            self.chosen.push(principal);
        }
        cx.notify();
    }

    /// `channels.addMembers` for who is chosen.
    pub fn add(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.chosen.is_empty() || self.busy {
            return;
        }
        let (groups, users): (Vec<_>, Vec<_>) =
            self.chosen.iter().partition(|p| p.r#type == "group");
        let call = self
            .rpc
            .call::<methods::ChannelsAddMembers>(&ChannelMembersAdd {
                channel_id: self.channel_id.clone(),
                user_ids: users.into_iter().map(|p| p.id.clone()).collect(),
                group_ids: groups.into_iter().map(|p| p.id.clone()).collect(),
            });
        self.busy = true;
        cx.notify();
        let _ = window;
        // No list read, nor a removal, ends it.
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                s.busy = false;
                match result {
                    Ok(change) => {
                        s.adopt(change.page);
                        if change.result == ChannelMemberChangeResult::Done {
                            let text = cx.l10n().desktop_channel_members_added();
                            s.toast(NoticeLevel::Success, text, cx);
                            // The field empties on the next frame (it needs
                            // the window).
                            s.clear_search = true;
                            s.mode = Mode::Members;
                            s.chosen.clear();
                            s.end_search();
                            s.load(String::new(), false, cx);
                        } else {
                            s.failed(change_failure(change.result, cx.l10n()));
                        }
                    }
                    Err(e) => {
                        log::warn!("channels.addMembers: {e}");
                        s.failed(cx.l10n().channel_members_change_failed());
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// Asks, then `channels.removeMember`: they leave the list at once, and are
    /// back in it where that fails.
    pub fn remove(
        &mut self,
        member: ChannelMemberDto,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let l = cx.l10n().clone();
        let name = if member.name.is_empty() {
            l.channel_unknown_member()
        } else {
            member.name.clone()
        };
        let spec = SheetSpec::new(
            l.desktop_channel_remove_member_title(&name),
            l.desktop_channel_remove_member_message(),
            l.desktop_channel_remove_member(),
            l.cancel(),
        )
        .destructive();
        let answer = sheet::ask_for_account(&self.stores, window, spec, cx);
        let rpc = self.rpc.clone();
        let channel_id = self.channel_id.clone();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if !answer.await {
                return;
            }
            let asked = this.update(cx, |s, cx| {
                let first = s.leaving.leave(&member.id);
                s.hide_leaving();
                cx.notify();
                first.then(|| s.page.as_ref().map(|p| p.query.clone()))
            });
            let Ok(Some(query)) = asked else {
                return;
            };
            let call = rpc.call::<methods::ChannelsRemoveMember>(&ChannelMemberRemove {
                channel_id,
                user_id: member.id.clone(),
            });
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                match result {
                    Ok(change) => {
                        s.leaving.gone(&member.id);
                        // A page asked for before may have them still.
                        s._load = None;
                        s.adopt(change.page);
                        if change.result == ChannelMemberChangeResult::Done {
                            let text = cx.l10n().desktop_channel_member_removed(&name);
                            s.toast(NoticeLevel::Success, text, cx);
                        } else {
                            s.failed(change_failure(change.result, cx.l10n()));
                        }
                    }
                    Err(e) => {
                        log::warn!("channels.removeMember: {e}");
                        let same = s.page.as_ref().map(|p| &p.query) == query.as_ref();
                        if same
                            && let Some(page) = &mut s.page
                            && s.leaving.back(&member.id, &mut page.members, |m| &m.id)
                        {
                            page.total = page.total.map(|total| total + 1);
                        }
                        s.leaving.gone(&member.id);
                        // Another search may not find them, or was shown without them.
                        if !same {
                            s.search_again(cx);
                        }
                        s.failed(cx.l10n().channel_members_change_failed());
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// A change answered with a failure: shown under the search, and said
    /// again when a retry fails in the same words.
    fn failed(&mut self, text: String) {
        self.error = Some(text);
        self.failures += 1;
    }

    fn toast(&self, level: NoticeLevel, text: String, cx: &mut App) {
        self.stores
            .toasts
            .update(cx, |t, cx| t.show(level, text, cx));
    }

    fn member_row(
        &self,
        member: &ChannelMemberDto,
        manage: bool,
        l: &L10n,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let name = if member.name.is_empty() {
            l.channel_unknown_member()
        } else {
            member.name.clone()
        };
        let label = if member.me {
            format!("{name} {}", l.desktop_channel_you())
        } else {
            name.clone()
        };
        let remove = (manage && !member.me).then(|| {
            let view = cx.entity().downgrade();
            let member = member.clone();
            IconButton::new(
                ElementId::Name(format!("member-remove-{}", member.id).into()),
                IconName::UserMinus,
                l.channel_members_remove_member(&name),
            )
            .size(26., 15.)
            .on_click(Rc::new(move |_, window, cx| {
                let member = member.clone();
                let _ = view.update(cx, |v, cx| v.remove(member, window, cx));
            }))
        });
        div()
            .id(ElementId::Name(format!("member-{}", member.id).into()))
            .role(Role::ListItem)
            .aria_label(SharedString::from(label.clone()))
            .h(px(44.))
            .px(px(8.))
            .flex()
            .items_center()
            .gap(px(10.))
            .rounded(t.row_radius())
            .hover(|s| s.bg(r.hover))
            .child(
                div()
                    .relative()
                    .child(avatar(
                        &initials(&name),
                        28.,
                        with_alpha(r.text, 0.08),
                        r.text_subtle,
                    ))
                    .when(member.active, |d| {
                        d.child(
                            div()
                                .absolute()
                                .bottom(px(-1.))
                                .right(px(-1.))
                                .size(px(10.))
                                .rounded_full()
                                .border_2()
                                .border_color(r.content)
                                .bg(r.success),
                        )
                    }),
            )
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .child(
                        div()
                            .truncate()
                            .text_size(px(m.body))
                            .text_color(r.text)
                            .child(SharedString::from(label)),
                    )
                    .when_some(member.email.clone(), |d, e| {
                        d.child(
                            div()
                                .truncate()
                                .text_size(px(m.caption))
                                .text_color(r.text_subtle)
                                .child(SharedString::from(e)),
                        )
                    }),
            )
            .children(remove)
            .into_any_element()
    }

    fn principal_row(
        &self,
        principal: &AccessPrincipal,
        l: &L10n,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let member = principal.r#type != "group" && self.is_member(&principal.id);
        let allowed = self.may_add(&principal.r#type) && !member;
        let chosen = self
            .chosen
            .iter()
            .any(|p| p.id == principal.id && p.r#type == principal.r#type);
        let view = cx.entity().downgrade();
        let p = principal.clone();
        let group = principal.r#type == "group";
        div()
            .id(ElementId::Name(
                format!("principal-{}-{}", principal.r#type, principal.id).into(),
            ))
            .role(Role::CheckBox)
            .aria_label(SharedString::from(principal.name.clone()))
            .aria_toggled(if chosen {
                gpui_kit::Toggled::True
            } else {
                gpui_kit::Toggled::False
            })
            .h(px(44.))
            .px(px(8.))
            .flex()
            .items_center()
            .gap(px(10.))
            .rounded(t.row_radius())
            .when(!allowed, |d| d.opacity(0.5))
            .when(allowed, |d| d.cursor_pointer().hover(|s| s.bg(r.hover)))
            .child(if group {
                conduit_components::views::kit::icon_tile(
                    IconName::Users,
                    28.,
                    with_alpha(r.text, 0.08),
                    r.text_subtle,
                    14.,
                )
                .into_any_element()
            } else {
                avatar(
                    &initials(&principal.name),
                    28.,
                    with_alpha(r.text, 0.08),
                    r.text_subtle,
                )
                .into_any_element()
            })
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .child(
                        div()
                            .truncate()
                            .text_size(px(m.body))
                            .text_color(r.text)
                            .child(SharedString::from(principal.name.clone())),
                    )
                    .child(
                        div()
                            .truncate()
                            .text_size(px(m.caption))
                            .text_color(r.text_subtle)
                            .child(SharedString::from(if member {
                                l.library_picker_already_member()
                            } else {
                                principal.email.clone().unwrap_or_default()
                            })),
                    ),
            )
            .when(chosen, |d| d.child(icon(IconName::Check, 15., r.text)))
            .when(allowed, |d| {
                d.on_click(move |_, _, cx| {
                    let p = p.clone();
                    let _ = view.update(cx, |v, cx| v.toggle_chosen(p, cx));
                })
            })
            .into_any_element()
    }
}

fn change_failure(result: ChannelMemberChangeResult, l: &L10n) -> String {
    match result {
        ChannelMemberChangeResult::Denied => l.channel_members_change_denied(),
        ChannelMemberChangeResult::NotPermitted => l.channel_members_change_not_permitted(),
        _ => l.channel_members_change_failed(),
    }
}

impl SheetBody for MembersSheet {
    fn cancel(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.mode == Mode::Adding {
            self.stop_adding(window, cx);
            return;
        }
        sheet::dismiss(cx);
    }

    fn label(&self, cx: &App) -> SharedString {
        cx.l10n().desktop_channel_members().into()
    }

    fn footer(&mut self, _: &mut Window, cx: &mut Context<Self>) -> Option<AnyElement> {
        let l = cx.l10n().clone();
        let view = cx.entity().downgrade();
        let manage = self.page.as_ref().is_some_and(|p| p.can_manage);
        let footer = div().w_full().flex().items_center().gap(px(8.));
        Some(match self.mode {
            Mode::Members => {
                let add = view.clone();
                footer
                    .when(manage, |d| {
                        d.child(
                            Button::new("members-add", l.desktop_channel_add_people())
                                .icon(IconName::UserPlus)
                                .on_click(Rc::new(move |_, window, cx| {
                                    let _ = add.update(cx, |v, cx| v.start_adding(window, cx));
                                })),
                        )
                    })
                    .child(div().flex_1())
                    .child(
                        Button::new("members-done", l.desktop_done())
                            .primary()
                            .on_click(Rc::new(move |_, window, cx| {
                                let _ = view.update(cx, |v, cx| v.cancel(window, cx));
                            })),
                    )
                    .into_any_element()
            }
            Mode::Adding => {
                let back = view.clone();
                footer
                    .child(div().flex_1())
                    .child(
                        Button::new("members-add-cancel", l.cancel()).on_click(Rc::new(
                            move |_, window, cx| {
                                let _ = back.update(cx, |v, cx| v.stop_adding(window, cx));
                            },
                        )),
                    )
                    .child(
                        Button::new("members-add-confirm", l.channel_members_add_confirm())
                            .primary()
                            .disabled(self.chosen.is_empty() || self.busy)
                            .on_click(Rc::new(move |_, window, cx| {
                                let _ = view.update(cx, |v, cx| v.add(window, cx));
                            })),
                    )
                    .into_any_element()
            }
        })
    }
}

impl Render for MembersSheet {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let l = cx.l10n().clone();
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        if std::mem::take(&mut self.clear_search) {
            self.search.update(cx, |s, cx| s.set_value("", window, cx));
        }
        let hint = match self.mode {
            Mode::Members => l.channel_members_search_hint(),
            Mode::Adding => l.desktop_channel_add_search_hint(),
        };
        crate::views::forms::follow_placeholder(&self.search, hint, window, cx);
        let title = match self.mode {
            Mode::Members => match self.page.as_ref().and_then(|p| p.total) {
                Some(n) => l.channel_members_title(n),
                None => l.desktop_channel_members(),
            },
            Mode::Adding => l.desktop_channel_add_people_title(),
        };
        let mut list: Vec<AnyElement> = vec![];
        match self.mode {
            Mode::Members => match &self.page {
                None => list.push(
                    div()
                        .p(px(12.))
                        .text_color(r.text_subtle)
                        .child(SharedString::from(l.desktop_loading()))
                        .into_any_element(),
                ),
                Some(page) if page.phase == ChannelMemberListPhase::Failed => {
                    let view = cx.entity().downgrade();
                    let query = page.query.clone();
                    list.push(
                        div()
                            .p(px(12.))
                            .flex()
                            .items_center()
                            .gap(px(10.))
                            .child(
                                div()
                                    .text_color(r.text_subtle)
                                    .child(SharedString::from(l.channel_members_load_failed())),
                            )
                            .child(
                                Button::new("members-retry", l.desktop_try_again()).on_click(
                                    Rc::new(move |_, _, cx| {
                                        let q = query.clone();
                                        let _ = view.update(cx, |v, cx| v.load(q, false, cx));
                                    }),
                                ),
                            )
                            .into_any_element(),
                    );
                }
                Some(page) => {
                    let page = page.clone();
                    if page.members.is_empty() && page.phase == ChannelMemberListPhase::Ready {
                        list.push(
                            div()
                                .p(px(12.))
                                .text_color(r.text_subtle)
                                .child(SharedString::from(l.channel_members_empty()))
                                .into_any_element(),
                        );
                    }
                    for member in &page.members {
                        list.push(self.member_row(member, page.can_manage, &l, cx));
                    }
                    if page.has_more {
                        let view = cx.entity().downgrade();
                        list.push(
                            div()
                                .pt(px(6.))
                                .flex()
                                .justify_center()
                                .child(
                                    Button::new(
                                        "members-more",
                                        if page.load_more_failed {
                                            l.desktop_try_again()
                                        } else {
                                            l.channel_members_load_more()
                                        },
                                    )
                                    .on_click(Rc::new(
                                        move |_, _, cx| {
                                            let _ = view.update(cx, |v, cx| v.load_more(cx));
                                        },
                                    )),
                                )
                                .into_any_element(),
                        );
                    }
                }
            },
            Mode::Adding => {
                if let Some(failure) = &self.find_failure {
                    list.push(
                        crate::views::forms::form_error_answered(
                            "members-search-failure",
                            failure.clone(),
                            self.failed_searches,
                            cx,
                        )
                        .into_any_element(),
                    );
                }
                for principal in self.found.clone() {
                    list.push(self.principal_row(&principal, &l, cx));
                }
            }
        }
        div()
            .id("members-sheet")
            .flex()
            .flex_col()
            .gap(px(12.))
            .child(
                div()
                    .id("sheet-title")
                    .role(Role::Heading)
                    .text_size(px(m.body + 2.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(SharedString::from(title.clone())),
            )
            .child({
                let focused =
                    gpui_kit::Focusable::focus_handle(self.search.read(cx), cx).is_focused(window);
                let hint = match self.mode {
                    Mode::Members => l.channel_members_search_hint(),
                    Mode::Adding => l.desktop_channel_add_search_hint(),
                };
                conduit_components::views::kit::field_frame(focused, 30., cx)
                    .child(icon(IconName::Search, 14., r.text_subtle))
                    .child(conduit_components::views::kit::bare_input(
                        &self.search,
                        hint,
                        m.control + 1.,
                    ))
            })
            .when_some(self.error.clone(), |d, e| {
                d.child(
                    div()
                        .id("members-error")
                        .role(Role::Alert)
                        .text_size(px(m.small))
                        .text_color(r.danger)
                        .says(SharedString::from(e.clone()))
                        .child(
                            live_text("live", Some(e.into()), Priority::High)
                                .attempt(self.failures),
                        ),
                )
            })
            .child(
                div()
                    .id("members-list")
                    .role(Role::List)
                    .aria_label(SharedString::from(title.clone()))
                    .flex()
                    .flex_col()
                    .gap(px(1.))
                    .children(list),
            )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::views::sheet::bench::bench;

    /// Add People: a search that fails offers nobody of the search before it
    /// and says that the server wasn't reached; who is chosen stays chosen.
    #[gpui_kit::test]
    fn a_failed_search_offers_nobody_found_before(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        daemon.on::<methods::ChannelsMemberPage>(|_| {
            Ok(serde_json::json!({
                "channelId": "c1", "canManage": true, "allowUsers": true, "allowGroups": true
            }))
        });
        let principal = |kind: &str, id: &str| AccessPrincipal {
            r#type: kind.into(),
            id: id.into(),
            name: id.into(),
            email: None,
        };
        vcx.update(|window, cx| open(stores, "c1".into(), window, cx));
        vcx.run_until_parked();
        let sheet = vcx
            .update(|_, cx| sheet::current::<MembersSheet>(cx))
            .expect("the sheet opens");
        vcx.update(|window, cx| sheet.update(cx, |s, cx| s.start_adding(window, cx)));
        vcx.run_until_parked();
        sheet.update(vcx, |s, cx| s.toggle_chosen(principal("user", "noor"), cx));
        let away = L10n::new("en").desktop_couldnt_reach_server();
        let error = |code: &str| Err(conduit_daemon::protocol::error(code, "x"));
        let found = |id: &str, not_reached: &[&str]| {
            Ok(conduit_protocol::AccessPrincipals {
                items: vec![principal("group", id)],
                not_reached: not_reached.iter().map(|k| k.to_string()).collect(),
            })
        };
        for (answer, offered, said) in [
            (found("gardeners", &[]), vec!["gardeners"], None),
            (error("net.connectionFailed"), vec![], Some(away.clone())),
            (found("rowers", &["user"]), vec!["rowers"], Some(away)),
            (error("net.serverError"), vec![], None),
        ] {
            daemon.once::<methods::AccessPrincipals>(answer);
            sheet.update(vcx, |s, cx| s.find("ga".into(), cx));
            vcx.run_until_parked();
            sheet.read_with(vcx, |s, _| {
                let ids: Vec<_> = s.found.iter().map(|p| p.id.as_str()).collect();
                assert_eq!(ids, offered);
                assert_eq!(s.find_failure, said);
                assert_eq!(s.chosen[0].id, "noor");
            });
        }

        // Back to the members with a search still out: it finds nothing more.
        daemon.once::<methods::AccessPrincipals>(found("late", &[]));
        let held = daemon.hold::<methods::AccessPrincipals>();
        sheet.update(vcx, |s, cx| s.find("la".into(), cx));
        vcx.run_until_parked();
        vcx.update(|window, cx| sheet.update(cx, |s, cx| s.stop_adding(window, cx)));
        drop(held);
        vcx.run_until_parked();
        sheet.read_with(vcx, |s, _| assert!(s.found.is_empty()));
    }

    /// Two members removed one after the other are gone with the yes, over a page read
    /// meanwhile; the one refused is back in their place.
    #[gpui_kit::test]
    fn a_removed_member_is_gone_at_once(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        let page = |ids: &[&str]| {
            let members: Vec<_> = ids.iter().map(|id| serde_json::json!({"id": id})).collect();
            serde_json::json!({
                "channelId": "c1", "canManage": true, "members": members, "total": ids.len(),
            })
        };
        let all = page(&["ada", "ben", "cy"]);
        daemon.on::<methods::ChannelsMemberPage>(move |_| Ok(all.clone()));
        let answers = std::sync::Mutex::new(vec![
            serde_json::json!({"result": "done", "page": page(&["ada", "cy"])}),
            serde_json::json!({"result": "denied", "page": page(&["ada", "ben", "cy"])}),
        ]);
        daemon.on::<methods::ChannelsRemoveMember>(move |_| {
            Ok(answers.lock().unwrap().pop().unwrap())
        });
        vcx.update(|window, cx| {
            cx.set_global(crate::shell::sheet::AutoAnswer(Some(true)));
            open(stores, "c1".into(), window, cx)
        });
        vcx.run_until_parked();
        let sheet = vcx
            .update(|_, cx| sheet::current::<MembersSheet>(cx))
            .expect("the sheet opens");
        let shown = |vcx: &mut gpui_kit::VisualTestContext| {
            sheet.read_with(vcx, |s, _| {
                let page = s.page.as_ref().unwrap();
                let ids: Vec<_> = page.members.iter().map(|m| m.id.as_str()).collect();
                (ids.join(" "), page.total)
            })
        };
        let held = daemon.hold::<methods::ChannelsRemoveMember>();
        for id in ["ada", "ben"] {
            vcx.update(|window, cx| {
                sheet.update(cx, |s, cx| {
                    let mut members = s.page.as_ref().unwrap().members.iter();
                    let member = members.find(|m| m.id == id).unwrap().clone();
                    s.remove(member, window, cx)
                })
            });
            vcx.run_until_parked();
        }
        assert_eq!(shown(vcx), ("cy".to_string(), Some(1)));
        sheet.update(vcx, |s, cx| s.load(String::new(), false, cx));
        vcx.run_until_parked();
        assert_eq!(shown(vcx), ("cy".to_string(), Some(1)));
        held.release_one();
        vcx.run_until_parked();
        assert_eq!(shown(vcx), ("ada cy".to_string(), Some(2)));
        sheet.read_with(vcx, |s, _| assert!(s.error.is_some()));

        // Somebody is added while the second removal is out.
        let added = serde_json::json!({"result": "done", "page": page(&["ada", "cy", "dee"])});
        daemon.on::<methods::ChannelsAddMembers>(move |_| Ok(added.clone()));
        let adding = daemon.hold::<methods::ChannelsAddMembers>();
        let dee = AccessPrincipal {
            r#type: "user".into(),
            id: "dee".into(),
            name: "Dee".into(),
            email: None,
        };
        vcx.update(|window, cx| {
            sheet.update(cx, |s, cx| {
                s.toggle_chosen(dee, cx);
                s.add(window, cx)
            })
        });
        vcx.run_until_parked();
        held.release();
        vcx.run_until_parked();
        assert_eq!(shown(vcx), ("ada cy".to_string(), Some(2)));
        adding.release();
        vcx.run_until_parked();
        sheet.read_with(vcx, |s, _| {
            assert!(!s.busy && s.chosen.is_empty(), "the adding was forgotten")
        });
    }
    #[gpui_kit::test]
    fn a_refused_removal_is_not_in_a_search_that_does_not_match(cx: &mut gpui_kit::TestAppContext) {
        refused_after_a_search("cy", "cy", cx);
    }

    /// Though it was read without them.
    #[gpui_kit::test]
    fn a_refused_removal_is_in_a_search_that_matches(cx: &mut gpui_kit::TestAppContext) {
        refused_after_a_search("be", "ben", cx);
    }

    /// The removal of `ben` is refused once the search for `query` is shown, which then
    /// has `found`.
    fn refused_after_a_search(query: &'static str, found: &str, cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        daemon.on::<methods::ChannelsMemberPage>(|asked| {
            let query = asked["query"].as_str().unwrap_or_default().to_string();
            let found = ["ada", "ben", "cy"]
                .into_iter()
                .filter(|id| id.contains(&query));
            let members: Vec<_> = found.map(|id| serde_json::json!({"id": id})).collect();
            Ok(serde_json::json!({
                "channelId": "c1", "canManage": true, "query": query,
                "total": members.len(), "members": members,
            }))
        });
        daemon.on::<methods::ChannelsRemoveMember>(|_| {
            Err(conduit_daemon::protocol::error("net.serverError", "x"))
        });
        let held = daemon.hold::<methods::ChannelsRemoveMember>();
        vcx.update(|window, cx| {
            cx.set_global(crate::shell::sheet::AutoAnswer(Some(true)));
            open(stores, "c1".into(), window, cx)
        });
        vcx.run_until_parked();
        let sheet = vcx
            .update(|_, cx| sheet::current::<MembersSheet>(cx))
            .expect("the sheet opens");
        vcx.update(|window, cx| {
            sheet.update(cx, |s, cx| {
                let ben = s.page.as_ref().unwrap().members[1].clone();
                s.remove(ben, window, cx)
            })
        });
        vcx.run_until_parked();
        vcx.update(|window, cx| {
            sheet.update(cx, |s, cx| {
                s.search.update(cx, |f, cx| f.set_value(query, window, cx));
                s.load(query.into(), false, cx)
            })
        });
        vcx.run_until_parked();
        held.release();
        vcx.run_until_parked();
        sheet.read_with(vcx, |s, _| {
            let page = s.page.as_ref().unwrap();
            let ids: Vec<_> = page.members.iter().map(|m| m.id.as_str()).collect();
            assert_eq!((ids.join(" ").as_str(), page.total), (found, Some(1)));
        });
    }

    /// Remove is asked of one account, also where the next is LibreChat's.
    #[gpui_kit::test]
    fn a_member_is_removed_for_the_account_that_was_asked(cx: &mut gpui_kit::TestAppContext) {
        use crate::views::sheet::bench::{libre_chat, wrongly_asked};
        let mut wrong = vec![];
        for next in [None, Some(libre_chat("l"))] {
            let (daemon, stores, vcx) = bench(cx);
            daemon.on::<methods::ChannelsMemberPage>(|_| {
                Ok(serde_json::json!({
                    "channelId": "c1", "canManage": true, "allowUsers": true, "allowGroups": true
                }))
            });
            let s = stores.clone();
            vcx.update(|window, cx| open(s, "c1".into(), window, cx));
            vcx.run_until_parked();
            let sheet = vcx
                .update(|_, cx| sheet::current::<MembersSheet>(cx))
                .expect("the sheet opens");
            let member: ChannelMemberDto =
                serde_json::from_value(serde_json::json!({"id": "noor", "name": "Noor"})).unwrap();
            let sent = || daemon.calls::<methods::ChannelsRemoveMember>().len();
            wrong.extend(wrongly_asked(&stores, next, sent, vcx, |vcx| {
                sheet.update_in(vcx, |s, window, cx| s.remove(member, window, cx))
            }));
            vcx.update(|_, cx| sheet::dismiss(cx));
            vcx.run_until_parked();
        }
        assert!(wrong.is_empty(), "{wrong:#?}");
    }
}
