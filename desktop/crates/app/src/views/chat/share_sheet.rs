//! Share Chat, as the phone's share sheet (`chat_share_sheet.dart`): the
//! chat's public link, made or updated to the chat as it is now and copied
//! (Copy Link / Update and Copy Link); the system Share menu for it; who
//! may open it (Who Has Access); and Delete This Link.
//!
//! Who has access is the chat's own access grants (the core's
//! `ResourceAccessController`, kind chat), offered once the chat has a
//! link. Edit… there swaps this sheet for the access sheet
//! ([`crate::views::access_sheet`]), where people and groups are added and
//! the general access is chosen (only the people added, everyone on the
//! server, anyone with the link); Share Chat comes back when it is done,
//! as on the phone.

use conduit_components::ActiveConduitTheme as _;

use conduit_components::views::kit::Button;
use conduit_protocol::{ChatShare, ChatShareUnavailable, NoticeLevel, RpcError, ShareAudience};
use gpui_kit::prelude::*;
use gpui_kit::{
    App, Context, FocusHandle, Focusable, FontWeight, Role, SharedString, Window, div, px, relative,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::Stores;

pub const WIDTH: f32 = 480.;
pub const HEIGHT: f32 = 356.;
/// A LibreChat link has no Who Has Access row (it is public), so its sheet
/// is that row shorter.
pub const LIBRECHAT_HEIGHT: f32 = HEIGHT - 56.;

/// Opens Share Chat for `chat_id` on `window`.
pub fn open(
    chat_id: String,
    window: &mut Window,
    cx: &mut App,
) -> Option<gpui_kit::Entity<ShareSheet>> {
    let stores = cx
        .try_global::<crate::AppState>()
        .map(|s| s.stores.clone())?;
    let height = if stores.accounts.read(cx).libre_chat_in_charge() {
        LIBRECHAT_HEIGHT
    } else {
        HEIGHT
    };
    let title = cx.l10n().share_chat();
    super::sheets::open(window, WIDTH, height, &title, cx, move |window, cx| {
        ShareSheet::new(stores, chat_id, window, cx)
    })
}

/// A row of Share Chat, in its order (the core's `ChatShareSheetRow`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ShareRow {
    CopyLink,
    UpdateAndCopyLink,
    CopyLinkAsIs,
    ShareLink,
    ShareLinkAsIs,
    Audience,
    DeleteLink,
}

/// Share Chat's rows for what `chats.share` answered, as the core's
/// `chatShareSheetRows` lists them (`chat_page/share_sheet_rows.json`).
pub fn share_rows(share: &ChatShare) -> Vec<ShareRow> {
    let linked = share.share_id.is_some();
    let mut rows = vec![];
    if share.unavailable.is_some() {
        return rows;
    }
    if share.can_publish {
        rows.push(if linked {
            ShareRow::UpdateAndCopyLink
        } else {
            ShareRow::CopyLink
        });
        rows.push(ShareRow::ShareLink);
    } else if linked {
        rows.push(ShareRow::CopyLinkAsIs);
        rows.push(ShareRow::ShareLinkAsIs);
    }
    if linked && share.audience_offered {
        rows.push(ShareRow::Audience);
    }
    if linked {
        rows.push(ShareRow::DeleteLink);
    }
    rows
}

/// The audience's label, as the access sheet's General Access names it.
pub fn audience_label(a: ShareAudience, l10n: &L10n) -> String {
    match a {
        ShareAudience::Private => l10n.library_access_only_people_added(),
        // Never "private" when it could not be read: a link may be open.
        ShareAudience::Unknown => l10n.resource_sharing_load_failed(),
        ShareAudience::Public => l10n.library_access_everyone_on_server(),
        ShareAudience::Open => l10n.library_access_anyone_with_link(),
    }
}

pub struct ShareSheet {
    stores: Stores,
    chat_id: String,
    /// What the chat has now, once read.
    pub share: Option<ChatShare>,
    /// A call is on its way.
    pub busy: bool,
    /// The last press of Copy Link has written the link.
    pub copied: bool,
    /// Why the last call failed, as a sentence.
    pub failure: Option<String>,
    focus: FocusHandle,
    _account: gpui_kit::Subscription,
}

impl ShareSheet {
    pub fn new(
        stores: Stores,
        chat_id: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let focus = cx.focus_handle();
        window.focus(&focus, cx);
        let account = crate::views::sheet::close_with_account(&stores, cx);
        let mut sheet = Self {
            stores,
            chat_id,
            share: None,
            busy: false,
            copied: false,
            failure: None,
            focus,
            _account: account,
        };
        sheet.call(false, None, false, cx);
        sheet
    }

    pub fn linked(&self) -> bool {
        self.share.as_ref().is_some_and(|s| s.share_id.is_some())
    }

    pub fn can_publish(&self) -> bool {
        self.share.as_ref().is_some_and(|s| s.can_publish)
    }

    /// The sentence at the top: why the chat has no link here, or what the
    /// link there is and what this account may do with it.
    pub fn status_text(&self, l10n: &L10n) -> String {
        let linked = self.linked();
        let can_publish = self.can_publish();
        match self.share.as_ref().and_then(|s| s.unavailable) {
            Some(why) => unavailable_text(why, l10n),
            None if self.copied => l10n.desktop_share_link_copied(),
            // Before the first read, what the sheet is for.
            None if self.share.is_none() => l10n.share_chat_description(),
            None if linked && can_publish => l10n.share_chat_existing(),
            None if linked => l10n.desktop_share_chat_copy_only(),
            None if can_publish => l10n.share_chat_description(),
            None => l10n.library_access_account_cant_share(),
        }
    }

    fn url(&self) -> Option<String> {
        self.share.as_ref().and_then(|s| s.url.clone())
    }

    /// What a publish sends after a read the server did not confirm: the
    /// share id that read gave (empty for none); none after a confirmed one.
    fn unconfirmed_share_id(&self) -> Option<String> {
        self.share
            .as_ref()
            .filter(|s| !s.confirmed)
            .map(|s| s.share_id.clone().unwrap_or_default())
    }

    /// What was `asked` under an account has been answered: whether that is still the one
    /// in charge. Nothing is shown or handed out of it under another.
    fn answered(&mut self, asked: &Option<String>, cx: &mut Context<Self>) -> bool {
        self.busy = false;
        cx.notify();
        !self.stores.accounts.read(cx).is_another(asked)
    }

    /// `chats.share`: reads, publishes (`publish`) or sets who may open it;
    /// `copy` puts the link on the clipboard once it is there.
    fn call(
        &mut self,
        publish: bool,
        audience: Option<ShareAudience>,
        copy: bool,
        cx: &mut Context<Self>,
    ) {
        let id = self.chat_id.clone();
        let unconfirmed = if publish {
            self.unconfirmed_share_id()
        } else {
            None
        };
        let task = self
            .stores
            .chat_list
            .update(cx, |c, cx| c.share(&id, publish, audience, unconfirmed, cx));
        self.busy = true;
        self.failure = None;
        cx.notify();
        let turn = copy.then(|| crate::copy_turn::CopyTurn::begin(cx));
        let asked = self.stores.accounts.read(cx).scope_key();
        cx.spawn(async move |this, cx| {
            let result = task.await;
            let _ = this.update(cx, |s: &mut Self, cx| {
                if !s.answered(&asked, cx) {
                    return;
                }
                match result {
                    Ok(share) => {
                        if turn.is_some_and(|t| t.may_write(cx))
                            && let Some(url) = &share.url
                        {
                            cx.write_to_clipboard(gpui_kit::ClipboardItem::new_string(url.clone()));
                            s.copied = true;
                        }
                        s.share = Some(share);
                    }
                    Err(e) => {
                        log::warn!("chats.share: {e}");
                        s.failure = Some(failure_text(&e, cx.l10n()));
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// Copy Link, or Update and Copy Link once there is one: the link shows
    /// the chat as it is now. An account that may not publish copies the
    /// link it was given as it is.
    pub fn copy_link(&mut self, cx: &mut Context<Self>) {
        if self.busy {
            return;
        }
        self.copied = false;
        if self.can_publish() {
            return self.call(true, None, true, cx);
        }
        match self.url() {
            Some(url) => {
                cx.write_to_clipboard(gpui_kit::ClipboardItem::new_string(url));
                self.copied = true;
                self.failure = None;
            }
            // A link the daemon could not spell out: said, not ignored.
            None => self.failure = Some(cx.l10n().desktop_share_failed()),
        }
        cx.notify();
    }

    /// Who Has Access › Edit…: this sheet goes and the access sheet for the
    /// chat comes down in its place (one sheet hangs from a window at a
    /// time); Share Chat comes back once that one is saved or cancelled.
    pub fn edit_access(&mut self, cx: &mut Context<Self>) {
        let stores = self.stores.clone();
        let id = self.chat_id.clone();
        let title = stores
            .chat_list
            .read(cx)
            .find(&id)
            .map(|c| c.title.clone())
            .filter(|t| !t.trim().is_empty())
            .unwrap_or_else(|| cx.l10n().new_chat());
        super::sheets::close(cx);
        crate::views::sheet::once_sheet_window_gone(cx, move |cx| {
            let main = cx
                .try_global::<crate::AppState>()
                .and_then(|s| s.main_window);
            if let Some(main) = main {
                let _ = main.update(cx, |_, window, cx| {
                    crate::views::access_sheet::open_for_chat(stores, &id, title, window, cx)
                });
            }
        });
    }

    /// Share…: the system Share menu with the link (made first if needed).
    pub fn share_link(
        &mut self,
        at: gpui_kit::Point<gpui_kit::Pixels>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.busy {
            return;
        }
        match self.url() {
            Some(url) => {
                crate::shell::share::share(crate::shell::share::Shared::Url(url), at, window, cx)
            }
            None if self.can_publish() => {
                let id = self.chat_id.clone();
                let unconfirmed = self.unconfirmed_share_id();
                let task = self
                    .stores
                    .chat_list
                    .update(cx, |c, cx| c.share(&id, true, None, unconfirmed, cx));
                self.busy = true;
                self.failure = None;
                cx.notify();
                let asked = self.stores.accounts.read(cx).scope_key();
                cx.spawn_in(window, async move |this, cx| {
                    let result = task.await;
                    let _ = this.update_in(cx, |s: &mut Self, window, cx| {
                        if !s.answered(&asked, cx) {
                            return;
                        }
                        match result {
                            Ok(share) => {
                                if let Some(url) = share.url.clone() {
                                    crate::shell::share::share(
                                        crate::shell::share::Shared::Url(url),
                                        at,
                                        window,
                                        cx,
                                    );
                                }
                                s.share = Some(share);
                            }
                            Err(e) => {
                                log::warn!("chats.share: {e}");
                                s.failure = Some(failure_text(&e, cx.l10n()));
                            }
                        }
                        cx.notify();
                    });
                })
                .detach();
            }
            None => {
                self.failure = Some(cx.l10n().desktop_share_failed());
                cx.notify();
            }
        }
    }

    /// Delete This Link: whoever has it can no longer open the chat.
    pub fn delete_link(&mut self, cx: &mut Context<Self>) {
        if self.busy {
            return;
        }
        let id = self.chat_id.clone();
        let task = self
            .stores
            .chat_list
            .update(cx, |c, cx| c.unshare(&id, false, cx));
        self.busy = true;
        self.failure = None;
        cx.notify();
        let asked = self.stores.accounts.read(cx).scope_key();
        cx.spawn(async move |this, cx| {
            let result = task.await;
            let _ = this.update(cx, |s: &mut Self, cx| {
                if !s.answered(&asked, cx) {
                    return;
                }
                match result {
                    Ok(share) => {
                        s.share = Some(share);
                        s.copied = false;
                        let text = cx.l10n().shared_link_deleted();
                        (s.stores.toasts)
                            .update(cx, |t, cx| t.show(NoticeLevel::Success, text, cx));
                    }
                    Err(e) => {
                        log::warn!("chats.unshare: {e}");
                        s.failure = Some(failure_text(&e, cx.l10n()));
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }
}

/// Why a chat has no link to share here, as Share Chat says it in place of
/// its controls.
pub fn unavailable_text(why: ChatShareUnavailable, l10n: &L10n) -> String {
    match why {
        ChatShareUnavailable::OnDevice => crate::l10n::mac_or_pc(
            l10n.desktop_share_chat_on_device(),
            l10n.desktop_share_chat_on_device_pc(),
        ),
        ChatShareUnavailable::Temporary => l10n.desktop_share_chat_temporary(),
        ChatShareUnavailable::Hermes => l10n.desktop_share_chat_hermes(),
        ChatShareUnavailable::ReadOnly => l10n.desktop_share_chat_read_only(),
        ChatShareUnavailable::Unsent => l10n.chat_share_unavailable_unsent(),
        ChatShareUnavailable::Unknown => l10n.desktop_share_chat_unsupported(),
    }
}

pub fn failure_text(e: &RpcError, l10n: &L10n) -> String {
    match (e.code.as_str(), e.args.get("reason").map(String::as_str)) {
        ("rpc.unauthorized", _) => l10n.library_access_account_cant_share(),
        ("auth.sessionExpired", Some("account")) => l10n.desktop_share_chat_account_changed(),
        ("capability.unsupported", why) => {
            match why.and_then(|w| serde_json::from_value(serde_json::Value::from(w)).ok()) {
                Some(why) => unavailable_text(why, l10n),
                None => l10n.desktop_share_chat_unsupported(),
            }
        }
        _ => crate::views::words::failed_or_not_reached(e, l10n.desktop_share_failed(), l10n),
    }
}

impl Focusable for ShareSheet {
    fn focus_handle(&self, _: &App) -> FocusHandle {
        self.focus.clone()
    }
}

impl Render for ShareSheet {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let l10n = cx.l10n().clone();
        let (r, m) = (t.roles, t.metrics);
        let weak = cx.entity().downgrade();
        let linked = self.linked();
        let unavailable = self.share.as_ref().and_then(|s| s.unavailable);
        let status = self.status_text(&l10n);
        let url = self.url();
        let audience = self.share.as_ref().and_then(|s| s.audience);
        // Copy and Share… where there is a link to hand out as it is, or
        // this account may make one; held while the first read is out, and
        // not offered once it failed.
        let rows = self.share.as_ref().map(share_rows).unwrap_or_default();
        let has = |row: ShareRow| rows.contains(&row);
        let offers_copy = match &self.share {
            None => self.busy,
            Some(_) => {
                has(ShareRow::CopyLink)
                    || has(ShareRow::UpdateAndCopyLink)
                    || has(ShareRow::CopyLinkAsIs)
            }
        };
        let offers_share =
            self.share.is_none() || has(ShareRow::ShareLink) || has(ShareRow::ShareLinkAsIs);
        let row = |id: &'static str, title: String, detail: Option<String>| {
            div()
                .id(id)
                .flex()
                .items_center()
                .justify_between()
                .gap(px(12.))
                .py(px(8.))
                .child(
                    div()
                        .flex()
                        .flex_col()
                        .gap(px(2.))
                        .child(
                            div()
                                .text_size(px(m.control))
                                .text_color(r.text)
                                .child(SharedString::from(title)),
                        )
                        .when_some(detail, |d, detail| {
                            d.child(
                                div()
                                    .text_size(px(m.caption))
                                    .line_height(relative(1.35))
                                    .text_color(r.text_subtle)
                                    .child(SharedString::from(detail)),
                            )
                        }),
                )
        };
        let audience_button = {
            let sheet = weak.clone();
            Button::new("share-audience", l10n.desktop_edit_ellipsis())
                .disabled(self.busy)
                .on_click(std::rc::Rc::new(move |_, _, cx| {
                    let _ = sheet.update(cx, |s, cx| s.edit_access(cx));
                }))
        };
        let body = div()
            .flex()
            .flex_col()
            .gap(px(8.))
            .child(
                div()
                    .id("share-status")
                    .debug_selector(|| "share-status".into())
                    .role(Role::Label)
                    .aria_label(SharedString::from(status.clone()))
                    .text_size(px(m.small))
                    .line_height(relative(1.35))
                    .text_color(r.text_subtle)
                    .child(SharedString::from(status)),
            )
            .when_some(self.failure.clone(), |d, failure| {
                d.child(
                    div()
                        .id("share-failure")
                        .role(Role::Alert)
                        .aria_label(SharedString::from(failure.clone()))
                        .text_size(px(m.small))
                        .line_height(relative(1.35))
                        .text_color(r.danger)
                        .child(SharedString::from(failure)),
                )
            })
            .when_some(url.filter(|_| unavailable.is_none()), |d, url| {
                d.child(
                    div()
                        .id("share-url")
                        .role(Role::Label)
                        .aria_label(SharedString::from(url.clone()))
                        .px(px(8.))
                        .py(px(5.))
                        .rounded(px(6.))
                        .border_1()
                        .border_color(r.border)
                        .bg(r.content)
                        .text_size(px(m.small))
                        .font_weight(FontWeight::MEDIUM)
                        .truncate()
                        .child(SharedString::from(url)),
                )
            })
            .when(offers_copy, |d| {
                d.child(
                    div()
                        .debug_selector(|| "share-copy".into())
                        .flex()
                        .gap(px(8.))
                        .child(
                            Button::new(
                                "share-copy",
                                if has(ShareRow::UpdateAndCopyLink) {
                                    l10n.update_and_copy_link()
                                } else {
                                    l10n.copy_link()
                                },
                            )
                            .disabled(self.busy)
                            .on_click(std::rc::Rc::new({
                                let s = weak.clone();
                                move |_, _, cx| {
                                    let _ = s.update(cx, |s, cx| s.copy_link(cx));
                                }
                            })),
                        )
                        .when(crate::shell::share::OFFERED && offers_share, |d| {
                            d.child(
                                Button::new("share-system", l10n.share_system_sheet())
                                    .disabled(self.busy)
                                    .on_click(std::rc::Rc::new({
                                        let s = weak.clone();
                                        move |e, window, cx| {
                                            let at = e.position();
                                            let _ =
                                                s.update(cx, |s, cx| s.share_link(at, window, cx));
                                        }
                                    })),
                            )
                        }),
                )
            })
            .when(linked, |d| d.child(div().h(px(1.)).bg(r.border)))
            // Who may open it, where it can be chosen (an Open WebUI
            // chat's access grants; a LibreChat link opens for anyone).
            .when(has(ShareRow::Audience), |d| {
                d.child(
                    row(
                        "share-audience-row",
                        l10n.chat_share_audience(),
                        Some(
                            // A link whose audience could not be read may
                            // be open: never shown as private.
                            audience
                                .map(|a| audience_label(a, &l10n))
                                .unwrap_or_else(|| l10n.resource_sharing_load_failed()),
                        ),
                    )
                    .role(Role::Group)
                    .debug_selector(|| "share-audience-row".into())
                    .aria_label(SharedString::from(l10n.chat_share_audience()))
                    .child(audience_button),
                )
            })
            .when(has(ShareRow::DeleteLink), |d| {
                d.child(
                    row(
                        "share-delete-row",
                        l10n.share_chat_delete_link(),
                        Some(l10n.share_chat_delete_and_create()),
                    )
                    .child(
                        div().debug_selector(|| "share-delete".into()).child(
                            Button::new("share-delete", l10n.delete())
                                .disabled(self.busy)
                                .on_click(std::rc::Rc::new({
                                    let s = weak.clone();
                                    move |_, _, cx| {
                                        let _ = s.update(cx, |s, cx| s.delete_link(cx));
                                    }
                                })),
                        ),
                    ),
                )
            });
        let done = div()
            .debug_selector(|| "share-done".into())
            .child(
                Button::new("share-done", l10n.done())
                    .primary()
                    .on_click(std::rc::Rc::new(|_, _, cx| super::sheets::close(cx))),
            )
            .into_any_element();
        super::sheets::frame(
            "share-sheet",
            l10n.share_chat(),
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
    use super::*;

    /// With a link, the sheet at the size it opens at holds Who Has Access
    /// and Delete This Link above Done (F-W2: Done covered Delete).
    #[gpui_kit::test]
    fn with_a_link_done_sits_below_delete_this_link(cx: &mut gpui_kit::TestAppContext) {
        use conduit_protocol::methods;
        let (daemon, stores, _) = crate::views::sheet::bench::bench(cx);
        daemon.returns::<methods::ChatsShare>(ChatShare {
            chat_id: "c1".into(),
            share_id: Some("s1".into()),
            url: Some("https://chat.example.org/s/s1".into()),
            audience: Some(ShareAudience::Private),
            unavailable: None,
            confirmed: true,
            can_publish: true,
            audience_offered: true,
        });
        let (_, vcx) =
            cx.add_window_view(move |window, cx| ShareSheet::new(stores, "c1".into(), window, cx));
        vcx.simulate_resize(gpui_kit::size(px(WIDTH), px(HEIGHT)));
        vcx.run_until_parked();
        let delete = vcx.debug_bounds("share-delete").expect("Delete This Link");
        let done = vcx.debug_bounds("share-done").expect("Done");
        assert!(
            done.top() >= delete.bottom(),
            "Done {done:?} covers Delete {delete:?}"
        );
    }

    use conduit_protocol::methods;
    use gpui_kit::{Entity, VisualTestContext};

    use crate::stores::rpc::fake::FakeDaemon;

    const URL: &str = "https://chat.example.org/s/s1";

    /// A read's answer: a link (`linked`) or none, and the host's verdicts.
    fn read(linked: bool, can_publish: bool, audience_offered: bool, confirmed: bool) -> ChatShare {
        ChatShare {
            chat_id: "c1".into(),
            share_id: linked.then(|| "s1".into()),
            url: linked.then(|| URL.into()),
            audience: (linked && audience_offered).then_some(ShareAudience::Private),
            unavailable: None,
            confirmed,
            can_publish,
            audience_offered,
        }
    }

    fn unavailable(why: ChatShareUnavailable) -> ChatShare {
        ChatShare {
            unavailable: Some(why),
            ..read(false, false, false, false)
        }
    }

    /// Share Chat over a daemon that answers its read with `first`.
    fn opened(
        cx: &mut gpui_kit::TestAppContext,
        first: Result<ChatShare, RpcError>,
    ) -> (FakeDaemon, Entity<ShareSheet>, &mut VisualTestContext) {
        let (daemon, stores, _) = crate::views::sheet::bench::bench(cx);
        match first {
            Ok(share) => daemon.returns::<methods::ChatsShare>(share),
            Err(e) => daemon.once::<methods::ChatsShare>(Err(e)),
        };
        let (sheet, vcx) =
            cx.add_window_view(move |window, cx| ShareSheet::new(stores, "c1".into(), window, cx));
        vcx.simulate_resize(gpui_kit::size(px(WIDTH), px(HEIGHT)));
        vcx.run_until_parked();
        (daemon, sheet, vcx)
    }

    fn published(daemon: &FakeDaemon) -> Vec<serde_json::Value> {
        daemon
            .calls::<methods::ChatsShare>()
            .into_iter()
            .filter(|p| p["publish"] != serde_json::Value::Bool(false))
            .collect()
    }

    fn refusal(code: &str, reason: Option<&str>) -> RpcError {
        let mut e = conduit_daemon::protocol::error(code, "refused");
        if let Some(reason) = reason {
            e.args.insert("reason".into(), reason.into());
        }
        e
    }

    /// What each answer offers: Copy and Share… where a link can be handed
    /// out or made, Who Has Access where it can be chosen, Delete where
    /// there is a link, and only Done where the chat can have none here or
    /// the read failed. A status line says why in every state.
    #[gpui_kit::test]
    fn each_answer_offers_only_what_it_allows(cx: &mut gpui_kit::TestAppContext) {
        let cases: [(&str, Result<ChatShare, RpcError>, [bool; 3]); 10] = [
            (
                "may publish, no link",
                Ok(read(false, true, true, true)),
                [true, false, false],
            ),
            (
                "may publish, a link",
                Ok(read(true, true, true, true)),
                [true, true, true],
            ),
            (
                "a link, no audience to choose",
                Ok(read(true, true, false, true)),
                [true, false, true],
            ),
            (
                "may not publish, a link",
                Ok(read(true, false, true, true)),
                [true, true, true],
            ),
            (
                "may not publish, no link",
                Ok(read(false, false, true, true)),
                [false, false, false],
            ),
            (
                "on this Mac",
                Ok(unavailable(ChatShareUnavailable::OnDevice)),
                [false; 3],
            ),
            (
                "temporary",
                Ok(unavailable(ChatShareUnavailable::Temporary)),
                [false; 3],
            ),
            (
                "Hermes",
                Ok(unavailable(ChatShareUnavailable::Hermes)),
                [false; 3],
            ),
            (
                "another user's",
                Ok(unavailable(ChatShareUnavailable::ReadOnly)),
                [false; 3],
            ),
            (
                "the read failed",
                Err(refusal("auth.sessionExpired", Some("account"))),
                [false; 3],
            ),
        ];
        for (name, first, [copy, audience, delete]) in cases {
            let (_, sheet, vcx) = opened(cx, first);
            let mut offered = |s: &'static str| vcx.debug_bounds(s).is_some();
            assert_eq!(
                [
                    offered("share-copy"),
                    offered("share-audience-row"),
                    offered("share-delete")
                ],
                [copy, audience, delete],
                "{name}: Copy, Who Has Access, Delete"
            );
            assert!(offered("share-done"), "{name}: Done");
            assert!(offered("share-status"), "{name}: the status line");
            let l10n = L10n::new("en");
            let said = sheet.read_with(vcx, |s, _| {
                [s.status_text(&l10n), s.failure.clone().unwrap_or_default()].concat()
            });
            assert!(!said.trim().is_empty(), "{name}: says why");
        }
    }

    /// Where the account may not publish, Copy copies the link the read
    /// gave as it is: the host refuses a publish.
    #[gpui_kit::test]
    fn an_account_that_may_not_publish_copies_the_link_as_it_is(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, sheet, vcx) = opened(cx, Ok(read(true, false, true, true)));
        sheet.update(vcx, |s, cx| s.copy_link(cx));
        vcx.run_until_parked();
        assert!(
            published(&daemon).is_empty(),
            "{:?}",
            daemon.calls::<methods::ChatsShare>()
        );
        assert_eq!(
            vcx.read_from_clipboard().and_then(|c| c.text()).as_deref(),
            Some(URL)
        );
    }

    /// Copied once, the sheet says so of that press alone: pressed again, with
    /// something else copied before the link came, it doesn't say it again.
    #[gpui_kit::test]
    fn copied_is_said_of_the_last_press_alone(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, sheet, vcx) = opened(cx, Ok(read(true, true, true, true)));
        daemon.returns::<methods::ChatsShare>(read(true, true, true, true));
        sheet.update(vcx, |s, cx| s.copy_link(cx));
        vcx.run_until_parked();
        assert!(sheet.read_with(vcx, |s, _| s.copied));
        let held = daemon.hold_one::<methods::ChatsShare>(0);
        sheet.update(vcx, |s, cx| s.copy_link(cx));
        vcx.update(|_, cx| {
            cx.write_to_clipboard(gpui_kit::ClipboardItem::new_string("Low water.".into()))
        });
        drop(held);
        vcx.run_until_parked();
        assert!(!sheet.read_with(vcx, |s, _| s.busy || s.copied));
        assert_eq!(
            vcx.read_from_clipboard().and_then(|c| c.text()).as_deref(),
            Some("Low water.")
        );
    }

    /// A link the server keeps but the daemon could not spell out (no URL),
    /// on an account that may not publish: Copy and Share say so rather
    /// than doing nothing.
    #[gpui_kit::test]
    fn a_link_with_no_address_says_it_could_not_be_shared(cx: &mut gpui_kit::TestAppContext) {
        let no_url = ChatShare {
            url: None,
            ..read(true, false, false, true)
        };
        let failed = || Some(L10n::new("en").desktop_share_failed());
        let (_, sheet, vcx) = opened(cx, Ok(no_url.clone()));
        sheet.update(vcx, |s, cx| s.copy_link(cx));
        assert_eq!(sheet.read_with(vcx, |s, _| s.failure.clone()), failed());
        assert_eq!(vcx.read_from_clipboard().and_then(|c| c.text()), None);
        let (_, sheet, vcx) = opened(cx, Ok(no_url));
        sheet.update_in(vcx, |s, window, cx| {
            s.share_link(gpui_kit::point(px(0.), px(0.)), window, cx)
        });
        assert_eq!(sheet.read_with(vcx, |s, _| s.failure.clone()), failed());
    }

    /// A publish after a read the server did not confirm sends that read's
    /// share id; one after a confirmed read sends none.
    #[gpui_kit::test]
    fn a_publish_sends_an_unconfirmed_reads_share_id(cx: &mut gpui_kit::TestAppContext) {
        for (confirmed, sent) in [(false, Some("s1")), (true, None)] {
            let (daemon, sheet, vcx) = opened(cx, Ok(read(true, true, true, confirmed)));
            sheet.update(vcx, |s, cx| s.copy_link(cx));
            vcx.run_until_parked();
            let published = published(&daemon);
            assert_eq!(published.len(), 1, "{published:?}");
            assert_eq!(
                published[0]["unconfirmedShareId"].as_str(),
                sent,
                "confirmed {confirmed}"
            );
        }
    }

    /// A publish starting clears the last refusal and holds the controls:
    /// a second click while it is out starts no second publish.
    #[gpui_kit::test]
    fn a_second_click_starts_no_second_publish(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, sheet, vcx) = opened(cx, Ok(read(false, true, true, true)));
        let _held = daemon.hold::<methods::ChatsShare>();
        sheet.update(vcx, |s, _| s.failure = Some("an earlier refusal".into()));
        for _ in 0..2 {
            sheet.update_in(vcx, |s, window, cx| {
                s.share_link(gpui_kit::point(px(0.), px(0.)), window, cx)
            });
            sheet.update(vcx, |s, cx| s.copy_link(cx));
            vcx.run_until_parked();
        }
        assert_eq!(
            published(&daemon).len(),
            1,
            "{:?}",
            daemon.calls::<methods::ChatsShare>()
        );
        assert_eq!(sheet.read_with(vcx, |s, _| s.failure.clone()), None);
    }

    /// The host's refusals are each said in the sheet, of a publish and of
    /// a delete alike.
    #[gpui_kit::test]
    fn a_refusal_is_said_in_the_sheet(cx: &mut gpui_kit::TestAppContext) {
        let l10n = L10n::new("en");
        for (error, sentence) in [
            (
                refusal("rpc.unauthorized", None),
                l10n.library_access_account_cant_share(),
            ),
            (
                refusal("auth.sessionExpired", Some("account")),
                l10n.desktop_share_chat_account_changed(),
            ),
            (
                refusal("capability.unsupported", Some("temporary")),
                unavailable_text(ChatShareUnavailable::Temporary, &l10n),
            ),
            (
                refusal("capability.unsupported", None),
                l10n.desktop_share_chat_unsupported(),
            ),
            (
                refusal("net.serverError", None),
                l10n.desktop_share_failed(),
            ),
            (
                refusal("net.connectionFailed", None),
                l10n.desktop_couldnt_reach_server(),
            ),
        ] {
            assert_eq!(failure_text(&error, &l10n), sentence, "{error:?}");
        }
        let (daemon, sheet, vcx) = opened(cx, Ok(read(true, true, true, true)));
        daemon.once::<methods::ChatsShare>(Err(refusal("rpc.unauthorized", None)));
        sheet.update(vcx, |s, cx| s.copy_link(cx));
        vcx.run_until_parked();
        assert_eq!(
            sheet.read_with(vcx, |s, _| s.failure.clone()),
            Some(l10n.library_access_account_cant_share())
        );
        daemon.once::<methods::ChatsUnshare>(Err(refusal("auth.sessionExpired", Some("account"))));
        sheet.update(vcx, |s, cx| s.delete_link(cx));
        vcx.run_until_parked();
        assert_eq!(
            sheet.read_with(vcx, |s, _| s.failure.clone()),
            Some(l10n.desktop_share_chat_account_changed())
        );
    }

    #[test]
    fn an_audience_that_could_not_be_read_is_never_private() {
        let l10n = L10n::new("en");
        let unknown = audience_label(ShareAudience::Unknown, &l10n);
        assert_ne!(unknown, audience_label(ShareAudience::Private, &l10n));
        assert_eq!(unknown, l10n.resource_sharing_load_failed());
    }

    /// What the last account's server answers once another is in charge is not shown,
    /// copied or told, also where the sheet is still up; as a rule it has closed by then.
    #[gpui_kit::test]
    fn a_link_is_its_own_accounts_alone(cx: &mut gpui_kit::TestAppContext) {
        use crate::stores::accounts::tests::{other, two};
        use crate::views::sheet;
        let mut wrong = vec![];
        for pressed in ["copy", "delete", "refused"] {
            for switched in [false, true] {
                let (daemon, stores, _) = sheet::bench::bench(cx);
                stores.accounts.update(cx, |a, cx| a.adopt(two(), cx));
                daemon.returns::<methods::ChatsShare>(read(true, true, true, true));
                daemon.returns::<methods::ChatsUnshare>(read(false, true, true, true));
                let s = stores.clone();
                let (share, vcx) = cx
                    .add_window_view(move |window, cx| ShareSheet::new(s, "c1".into(), window, cx));
                vcx.run_until_parked();
                let mut next = read(true, true, true, true);
                next.share_id = Some("s2".into());
                daemon.returns::<methods::ChatsShare>(next);
                if pressed == "refused" {
                    daemon.once::<methods::ChatsShare>(Err(refusal("net.serverError", None)));
                }
                let held = (
                    daemon.hold::<methods::ChatsShare>(),
                    daemon.hold::<methods::ChatsUnshare>(),
                );
                share.update(vcx, |s, cx| match pressed {
                    "delete" => s.delete_link(cx),
                    _ => s.copy_link(cx),
                });
                vcx.run_until_parked();
                if switched {
                    stores.accounts.update(vcx, |a, cx| a.adopt(other(), cx));
                }
                drop(held);
                vcx.run_until_parked();
                let kept = share.read_with(vcx, |s, _| {
                    assert!(!s.busy, "{pressed}: busy for ever");
                    let id = s.share.as_ref().and_then(|s| s.share_id.clone());
                    id.as_deref() == Some("s1") && !s.copied && s.failure.is_none()
                });
                let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
                if kept != switched || (switched && told != 0) {
                    wrong.push(format!("{pressed}, switched {switched}: {told} told"));
                }
            }
        }
        assert!(wrong.is_empty(), "{wrong:#?}");

        let (daemon, stores, vcx) = sheet::bench::bench(cx);
        daemon.returns::<methods::ChatsShare>(read(true, true, true, true));
        let s = stores.clone();
        vcx.update(|window, cx| {
            super::super::sheets::open(window, WIDTH, HEIGHT, "Share", cx, move |window, cx| {
                ShareSheet::new(s, "c1".into(), window, cx)
            })
        });
        vcx.run_until_parked();
        let up = |vcx: &mut VisualTestContext| {
            vcx.update(|_, cx| sheet::current::<ShareSheet>(cx))
                .is_some()
        };
        assert!(up(vcx));
        sheet::bench::switch_account(&stores, vcx);
        assert!(
            !up(vcx),
            "the next account has the last one's link before it"
        );
    }
}

#[cfg(test)]
mod shared_case_tests {
    use super::*;
    use crate::shared_cases::{bool_at, cases_at, same, strings_at, verdict};

    const FILE: &str = "chat_page/share_sheet_rows.json";

    fn name(row: ShareRow) -> &'static str {
        match row {
            ShareRow::CopyLink => "copyLink",
            ShareRow::UpdateAndCopyLink => "updateAndCopyLink",
            ShareRow::CopyLinkAsIs => "copyLinkAsIs",
            ShareRow::ShareLink => "shareLink",
            ShareRow::ShareLinkAsIs => "shareLinkAsIs",
            ShareRow::Audience => "audience",
            ShareRow::DeleteLink => "deleteLink",
        }
    }

    #[test]
    fn the_core_shared_share_sheet_row_cases() {
        let results = cases_at(FILE, "cases")
            .iter()
            .map(|case| {
                let f = case.take(&["inputs", "expected"]);
                let inputs = f["inputs"].as_object().expect("inputs");
                for input in inputs.keys() {
                    assert!(
                        ["unavailable", "linked", "canPublish", "audienceOffered"]
                            .contains(&input.as_str()),
                        "{}: an input this test does not read: {input}",
                        case.name
                    );
                }
                let linked = bool_at(inputs, "linked", false);
                let share = ChatShare {
                    chat_id: "c1".into(),
                    share_id: linked.then(|| "s1".into()),
                    url: linked.then(|| "https://chat.example.org/s/s1".into()),
                    audience: None,
                    unavailable: bool_at(inputs, "unavailable", false)
                        .then_some(ChatShareUnavailable::OnDevice),
                    confirmed: true,
                    can_publish: bool_at(inputs, "canPublish", false),
                    audience_offered: bool_at(inputs, "audienceOffered", false),
                };
                let got: Vec<&str> = share_rows(&share).into_iter().map(name).collect();
                (
                    case.name.clone(),
                    same(
                        got,
                        strings_at(f, "expected")
                            .iter()
                            .map(String::as_str)
                            .collect(),
                    ),
                )
            })
            .collect();
        verdict(FILE, results, &[]);
    }
}
