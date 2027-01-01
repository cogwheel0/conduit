//! Hermes sessions' commands, wherever they are asked: the sidebar's
//! Hermes rows (their context menu and "…"), the Chat menu and the
//! toolbar's More menu while a session is open, Hidden Chats, the
//! read-only notice and a reply's history actions.
//!
//! As the phone's session tile (`hermes_session_tile.dart`): Pin or Unpin
//! (not on an archived session), Archive or Unarchive, Hide (Unhide in
//! Hidden Chats), Fork, Rename and Delete. They stand in the app's one
//! chat-menu order ([`crate::menus::CHAT_COMMAND_ORDER`]): Pin, Rename…,
//! Fork, Archive, Hide, then Delete… on its own.
//!
//! The daemon does the work (`hermes.*`, over the core's own session list
//! controller); here a command is sent, the list it answers with is shown,
//! and a failure is said in the phone's words.

use conduit_protocol::{
    ChatRef, HermesBranch, HermesContinue, HermesRename, HermesSessionDto, HermesSessionRef,
    HermesSessionUpdate, NoticeLevel, methods,
};
use gpui_kit::{Action, App, AsyncApp, Window};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::menus::ChatCommandSlot;
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::stores::chat_list::ChatsDeleted;
use crate::stores::hermes_admin::{Opened, follow::tell};
use crate::stores::navigation::{AreaItem, hermes_chat_id};
use crate::stores::toasts::Whose;
use gpui_kit::component::native_menu::NativeMenu;

/// One command on a Hermes session.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum HermesCommand {
    Pin,
    Unpin,
    /// Mark as Read and Mark as Unread, kept on the gateway (offered where
    /// it keeps read state).
    MarkRead,
    MarkUnread,
    Rename,
    /// Export Chat…: the session as Hermes Desktop exports it, one JSON
    /// file (a Desktop Gateway's).
    Export,
    Fork,
    Archive,
    Unarchive,
    Hide,
    Unhide,
    Delete,
}

impl HermesCommand {
    /// Its place in the chat menus' shared order.
    pub fn slot(self) -> ChatCommandSlot {
        match self {
            Self::Pin | Self::Unpin => ChatCommandSlot::Pin,
            Self::MarkRead | Self::MarkUnread => ChatCommandSlot::MarkUnread,
            Self::Rename => ChatCommandSlot::Rename,
            Self::Export => ChatCommandSlot::Export,
            Self::Fork => ChatCommandSlot::Fork,
            Self::Archive | Self::Unarchive => ChatCommandSlot::Archive,
            Self::Hide | Self::Unhide => ChatCommandSlot::Hide,
            Self::Delete => ChatCommandSlot::Delete,
        }
    }

    /// Its menu item.
    pub fn label(self, l: &L10n) -> String {
        match self {
            Self::Pin => l.desktop_pin_chat(),
            Self::Unpin => l.desktop_unpin_chat(),
            Self::MarkRead => l.desktop_mark_as_read(),
            Self::MarkUnread => l.mark_as_unread(),
            Self::Rename => l.desktop_rename_ellipsis(),
            Self::Export => format!("{}…", l.chat_export_action()),
            Self::Fork => l.hermes_session_fork(),
            Self::Archive => l.desktop_archive_chat(),
            Self::Unarchive => l.unarchive(),
            Self::Hide => l.hermes_session_hide(),
            Self::Unhide => l.hermes_session_unhide(),
            Self::Delete => l.desktop_delete_ellipsis(),
        }
    }
}

/// A Hermes session's menu command: `command` on `session`, of the
/// connection its row was read from when the menu was made.
#[derive(Clone, Debug, PartialEq, Action)]
#[action(namespace = conduit_sidebar, no_json)]
pub struct HermesMenu {
    pub session: HermesSessionRef,
    pub command: HermesCommand,
}

/// `session` and the connection it was read from: another gateway can have
/// a session of the same id, and a change is never made to that one.
pub fn of(session: &HermesSessionDto) -> HermesSessionRef {
    HermesSessionRef {
        id: session.id.clone(),
        connection: session.connection.clone(),
    }
}

/// Session `id` as it is listed, or as the search hit showing it was read.
pub fn listed(stores: &Stores, id: &str, cx: &App) -> HermesSessionRef {
    if let Some(session) = stores.areas.read(cx).hermes_session(id) {
        return of(session);
    }
    HermesSessionRef {
        id: id.to_string(),
        connection: stores
            .chat_list
            .read(cx)
            .hit_connection(&hermes_chat_id(id)),
    }
}

/// What `session` offers, in the shared order: a hidden one only comes
/// back (or goes); an archived one is not pinned. Mark as Read or Unread
/// where the gateway keeps read state; Export Chat… on a Desktop Gateway
/// (`gateway`), which keeps every message.
pub fn commands(session: &HermesSessionDto, gateway: bool) -> Vec<HermesCommand> {
    use crate::views::chat_pane::more_items::{MoreInputs, MoreItem, more_items};
    use HermesCommand as C;
    let mut out = if session.hidden {
        // Hidden Chats' own: the shared cases have no hidden session.
        vec![C::Unhide, C::Delete]
    } else {
        // The core's rule for a Hermes chat (its copy, held to
        // `chat_page/more_items.json`), then Fork and Hide, the Mac's own.
        let inputs = MoreInputs {
            chat: true,
            hermes: true,
            pinned: session.pinned,
            archived: session.archived,
            unread: session.unread,
            export: gateway,
            ..MoreInputs::default()
        };
        more_items(&inputs)
            .into_iter()
            .filter_map(|item| match item {
                MoreItem::Pin => Some(C::Pin),
                MoreItem::Unpin => Some(C::Unpin),
                MoreItem::Archive => Some(C::Archive),
                MoreItem::Unarchive => Some(C::Unarchive),
                MoreItem::MarkRead => Some(C::MarkRead),
                MoreItem::MarkUnread => Some(C::MarkUnread),
                MoreItem::Rename => Some(C::Rename),
                MoreItem::Export => Some(C::Export),
                MoreItem::Delete => Some(C::Delete),
                // Context & Usage is the open chat's, beside these.
                _ => None,
            })
            .chain([C::Fork, C::Hide])
            .collect()
    };
    out.sort_by_key(|c| c.slot().rank());
    out
}

/// `session`'s menu: its commands, then `open_items` (the open chat's own,
/// from the toolbar's More) in a group just before Delete…, as the Chat
/// menu has them.
pub fn native_menu(
    session: &HermesSessionDto,
    gateway: bool,
    open_items: Vec<(String, Box<dyn Action>)>,
    l: &L10n,
) -> NativeMenu {
    let mut menu = NativeMenu::new();
    let mut open_items = Some(open_items);
    for command in commands(session, gateway) {
        if command == HermesCommand::Delete {
            menu = menu.separator();
            let open = open_items.take().unwrap_or_default();
            if !open.is_empty() {
                for (label, item) in open {
                    menu = menu.menu(label, item);
                }
                menu = menu.separator();
            }
        }
        menu = menu.menu(
            command.label(l),
            Box::new(HermesMenu {
                session: of(session),
                command,
            }),
        );
    }
    menu
}

/// `stores`, and the connection in use as something is asked ([`tell`]).
fn asked(stores: &Stores, cx: &App) -> (Stores, Opened) {
    (stores.clone(), stores.hermes_admin.read(cx).opened())
}

/// Carries out `command` on `session`, except Rename, which the sidebar
/// does in place ([`rename`] saves it).
pub fn run(
    stores: &Stores,
    session: &HermesSessionRef,
    command: HermesCommand,
    window: &mut Window,
    cx: &mut App,
) {
    let id = session.id.as_str();
    let update = |pinned, archived, hidden| HermesSessionUpdate {
        id: id.to_string(),
        pinned,
        archived,
        hidden,
        unread: None,
        connection: session.connection.clone(),
    };
    let read = |unread| HermesSessionUpdate {
        unread: Some(unread),
        ..update(None, None, None)
    };
    match command {
        HermesCommand::Pin => set_flags(stores, update(Some(true), None, None), cx),
        HermesCommand::Unpin => set_flags(stores, update(Some(false), None, None), cx),
        HermesCommand::MarkRead => set_flags(stores, read(false), cx),
        HermesCommand::MarkUnread => set_flags(stores, read(true), cx),
        HermesCommand::Export => crate::views::chat::export::export(
            hermes_chat_id(id),
            crate::views::chat::export::ExportKind::Backup,
            window,
            cx,
        ),
        HermesCommand::Archive => set_flags(stores, update(None, Some(true), None), cx),
        HermesCommand::Unarchive => set_flags(stores, update(None, Some(false), None), cx),
        HermesCommand::Hide => set_flags(stores, update(None, None, Some(true)), cx),
        HermesCommand::Unhide => set_flags(stores, update(None, None, Some(false)), cx),
        HermesCommand::Fork => fork(stores, session, cx),
        HermesCommand::Delete => confirm_delete(stores, session, window, cx),
        // The sidebar's own: the name field in the row.
        HermesCommand::Rename => {}
    }
}

/// Marks session `id` read on the gateway (an open session opened again).
pub fn mark_read(stores: &Stores, id: &str, cx: &mut App) {
    let HermesSessionRef { id, connection } = listed(stores, id, cx);
    set_flags(
        stores,
        HermesSessionUpdate {
            id,
            pinned: None,
            archived: None,
            hidden: None,
            unread: Some(false),
            connection,
        },
        cx,
    );
}

/// Pins, archives, hides or marks a session, or undoes one of them. A mark
/// counts here at once; the gateway refusing it leaves the session as it was.
fn set_flags(stores: &Stores, update: HermesSessionUpdate, cx: &mut App) {
    let hid = update.hidden == Some(true);
    let unhid = update.hidden == Some(false);
    let marked = update.unread.map(|unread| (update.id.clone(), unread));
    let mark = marked.as_ref().map(|(id, unread)| {
        stores.areas.update(cx, |a, cx| {
            cx.notify();
            a.ask_hermes_mark(id, *unread)
        })
    });
    let call = stores
        .connection
        .read(cx)
        .rpc()
        .call::<methods::HermesSessionsUpdate>(&update);
    let (stores, opened) = asked(stores, cx);
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        cx.update(|cx| match result {
            Ok(sessions) => {
                stores.areas.update(cx, |a, cx| {
                    if let Some(mark) = mark {
                        a.hermes_mark_ended(mark, true);
                    }
                    a.adopt_hermes(sessions, cx);
                    if hid || unhid {
                        a.refresh_hermes_hidden(cx);
                    }
                });
                if hid {
                    let text = cx.l10n().desktop_hermes_chat_hidden();
                    tell(&stores, &opened, NoticeLevel::Info, text, cx);
                }
            }
            Err(e) => {
                log::warn!("hermes.sessions.update: {e}");
                let text = match &marked {
                    Some((_, false)) => cx.l10n().desktop_hermes_mark_all_read_partly(1),
                    _ => cx.l10n().hermes_session_update_failed(),
                };
                if let Some(mark) = mark {
                    stores.areas.update(cx, |a, cx| {
                        a.hermes_mark_ended(mark, false);
                        cx.notify();
                    });
                }
                tell(&stores, &opened, NoticeLevel::Warning, text, cx);
            }
        });
    })
    .detach();
}

/// Saves `session`'s new title.
pub fn rename(stores: &Stores, session: &HermesSessionRef, title: &str, cx: &mut App) {
    let call = stores
        .connection
        .read(cx)
        .rpc()
        .call::<methods::HermesRenameSession>(&HermesRename {
            id: session.id.clone(),
            title: title.to_string(),
            connection: session.connection.clone(),
        });
    let (stores, opened) = asked(stores, cx);
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        cx.update(|cx| match result {
            Ok(sessions) => stores
                .areas
                .update(cx, |a, cx| a.adopt_hermes(sessions, cx)),
            Err(e) => {
                log::warn!("hermes.renameSession: {e}");
                let text = cx.l10n().hermes_session_rename_failed();
                tell(&stores, &opened, NoticeLevel::Warning, text, cx);
            }
        });
    })
    .detach();
}

/// Fork: a copy of the session joins the list (the phone's Fork opens
/// nothing either).
fn fork(stores: &Stores, session: &HermesSessionRef, cx: &mut App) {
    let chat_id = crate::stores::navigation::hermes_chat_id(&session.id);
    let Some(copying) = (stores.toasts).update(cx, |t, cx| t.start_copy(&chat_id, cx)) else {
        return;
    };
    let call = stores
        .connection
        .read(cx)
        .rpc()
        .call::<methods::HermesForkSession>(session);
    let (stores, opened) = asked(stores, cx);
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        cx.update(|cx| match result {
            Ok(_) => {
                stores.areas.update(cx, |a, cx| {
                    a.refresh(crate::stores::navigation::Area::Hermes, cx)
                });
                // It is there once the list has it.
                let toasts = stores.toasts.clone();
                crate::stores::areas::once_hermes_read(
                    &stores.areas,
                    move |cx| toasts.update(cx, |t, cx| t.done(copying, cx)),
                    cx,
                );
            }
            Err(e) => {
                (stores.toasts).update(cx, |t, cx| t.done(copying, cx));
                log::warn!("hermes.forkSession: {e}");
                let text = cx.l10n().hermes_session_fork_failed();
                tell(&stores, &opened, NoticeLevel::Warning, text, cx);
            }
        });
    })
    .detach();
}

/// Delete…: asked first (it cannot be undone); the open session's chat
/// gives way to a new chat.
fn confirm_delete(stores: &Stores, session: &HermesSessionRef, window: &mut Window, cx: &mut App) {
    let l = cx.l10n().clone();
    let spec = SheetSpec::new(
        l.hermes_session_delete_title(),
        l.hermes_session_delete_message(),
        l.delete(),
        l.cancel(),
    )
    .destructive();
    let ask = present_sheet(window, spec, cx);
    let (stores, opened) = asked(stores, cx);
    let session = session.clone();
    cx.spawn(async move |cx: &mut AsyncApp| {
        if !ask.await {
            return;
        }
        let call = cx.update(|cx| {
            // At once, as its row goes. Refused, only that comes back.
            leave(&stores, &session, cx);
            stores
                .connection
                .read(cx)
                .rpc()
                .call::<methods::HermesDeleteSession>(&session)
        });
        let result = call.await;
        cx.update(|cx| match result {
            Ok(sessions) => {
                let gone = ChatsDeleted(vec![hermes_chat_id(&session.id)]);
                stores.chat_list.update(cx, |_, cx| cx.emit(gone));
                stores.areas.update(cx, |a, cx| {
                    a.forget_hermes_hidden(&session.id);
                    a.adopt_hermes(sessions, cx);
                    // Hidden Chats, when read, lists what is left.
                    if a.hermes_hidden.is_some() {
                        a.refresh_hermes_hidden(cx);
                    }
                });
                leave(&stores, &session, cx);
            }
            Err(e) => {
                log::warn!("hermes.deleteSession: {e}");
                let text = cx.l10n().hermes_session_delete_failed();
                tell(&stores, &opened, NoticeLevel::Warning, text, cx);
            }
        });
    })
    .detach();
}

/// A new chat, where `session`'s is the open one.
fn leave(stores: &Stores, session: &HermesSessionRef, cx: &mut App) {
    let item = AreaItem::HermesSession(session.id.clone());
    if stores.navigation.read(cx).selected_item() == Some(&item) {
        (stores.navigation).update(cx, |n, cx| n.leave_hermes_chat(cx));
    }
}

/// Opens session `session`'s chat (a branch, a fork or a copy just made), while the
/// connection it was made on is in use.
fn open(stores: &Stores, opened: &Opened, session: &HermesSessionDto, cx: &mut App) {
    if stores.hermes_admin.read(cx).is_another(opened) {
        return;
    }
    stores.areas.update(cx, |a, cx| {
        a.refresh(crate::stores::navigation::Area::Hermes, cx)
    });
    let item = AreaItem::HermesSession(session.id.clone());
    stores.navigation.update(cx, |n, cx| n.open_item(item, cx));
}

/// Continue Here (`copy` false) or Continue in a Copy, from a read-only
/// session's chat `chat_id`; the session it goes on in opens. `done` runs
/// once it is over, either way (the notice's buttons wait for it).
pub fn continue_chat(
    stores: &Stores,
    chat_id: &str,
    copy: bool,
    done: impl FnOnce(&mut App) + 'static,
    cx: &mut App,
) {
    let call = stores
        .connection
        .read(cx)
        .rpc()
        .call::<methods::HermesSessionsContinue>(&HermesContinue {
            chat_id: chat_id.to_string(),
            copy,
        });
    let (stores, opened) = asked(stores, cx);
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        cx.update(|cx| {
            done(cx);
            match result {
                Ok(session) => open(&stores, &opened, &session, cx),
                Err(e) => {
                    log::warn!("hermes.sessions.continue: {e}");
                    let l = cx.l10n();
                    let text = if copy {
                        l.hermes_continue_in_copy_failed()
                    } else {
                        l.hermes_continue_here_failed()
                    };
                    tell(&stores, &opened, NoticeLevel::Warning, text, cx);
                }
            }
        });
    })
    .detach();
}

/// Branch from Here on reply `message_id` of Hermes chat `chat_id`: the
/// new session's chat opens.
pub fn branch(stores: &Stores, chat_id: &str, message_id: &str, cx: &mut App) {
    let Some(copying) = (stores.toasts).update(cx, |t, cx| t.start_copy(chat_id, cx)) else {
        return;
    };
    let call = stores
        .connection
        .read(cx)
        .rpc()
        .call::<methods::HermesHistoryBranch>(&HermesBranch {
            chat_id: chat_id.to_string(),
            message_id: message_id.to_string(),
        });
    let (stores, opened) = asked(stores, cx);
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        (stores.toasts).update(cx, |t, cx| t.done(copying, cx));
        cx.update(|cx| match result {
            Ok(session) => open(&stores, &opened, &session, cx),
            Err(e) => {
                log::warn!("hermes.history.branch: {e}");
                let text = cx.l10n().hermes_branch_failed();
                tell(&stores, &opened, NoticeLevel::Warning, text, cx);
            }
        });
    })
    .detach();
}

/// Undo Last Turn of Hermes chat `chat_id` (a Desktop Gateway's): said
/// once it is done; the chat reads itself again.
pub fn undo(stores: &Stores, chat_id: &str, cx: &mut App) {
    let (about, text) = (
        format!("undo:{chat_id}"),
        cx.l10n().hermes_undoing_last_turn(),
    );
    let undoing = (stores.toasts).update(cx, |t, cx| {
        t.start(&about, Whose::HermesConnection, text, cx)
    });
    let Some(undoing) = undoing else {
        return;
    };
    let call = stores
        .connection
        .read(cx)
        .rpc()
        .call::<methods::HermesHistoryUndo>(&ChatRef {
            id: chat_id.to_string(),
        });
    let (stores, opened) = asked(stores, cx);
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        (stores.toasts).update(cx, |t, cx| t.done(undoing, cx));
        cx.update(|cx| match result {
            Ok(done) if done.ok => {
                let text = cx.l10n().hermes_undo_last_turn_done();
                tell(&stores, &opened, NoticeLevel::Info, text, cx);
            }
            // Nothing was undone: nothing to say.
            Ok(_) => {}
            Err(e) => {
                log::warn!("hermes.history.undo: {e}");
                // Hermes did not answer: the turn may be gone, and trying
                // again could undo the one before it. The daemon read the
                // chat again (`refreshed`), or it shows nothing until opened.
                let text = match (
                    e.args.get("reason").map(String::as_str),
                    e.args.get("refreshed").map(String::as_str),
                ) {
                    (Some("outcomeUnknown"), Some("true")) => {
                        cx.l10n().desktop_hermes_undo_unknown()
                    }
                    (Some("outcomeUnknown"), _) => {
                        cx.l10n().desktop_hermes_undo_unknown_not_refreshed()
                    }
                    _ => cx.l10n().hermes_undo_last_turn_failed(),
                };
                tell(&stores, &opened, NoticeLevel::Warning, text, cx);
            }
        });
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use super::*;

    fn session(pinned: bool, archived: bool, hidden: bool) -> HermesSessionDto {
        HermesSessionDto {
            id: "s1".into(),
            chat_id: "local:hermes_s1".into(),
            title: "Pond plants".into(),
            preview: None,
            list_title: None,
            updated_at_ms: None,
            pinned,
            archived,
            hidden,
            source: None,
            running: false,
            unread: None,
            connection: Some("run1:2".into()),
        }
    }

    fn named(id: &str) -> HermesSessionRef {
        HermesSessionRef {
            id: id.into(),
            connection: Some("run1:2".into()),
        }
    }

    /// Delete… of a hidden session takes it out of Hidden Chats too, once
    /// Fork and Branch from Here of one session are one copy, said until the list has it.
    /// Once another connection is in use nothing is left of it, and that one's session
    /// of the same id can be copied.
    #[gpui_kit::test]
    fn a_sessions_copy_is_one_until_the_list_has_it(cx: &mut gpui_kit::TestAppContext) {
        use crate::stores::navigation::Area;
        use crate::views::sheet::bench::{bench, hermes};
        let (daemon, stores, vcx) = bench(cx);
        daemon.returns::<methods::HermesForkSession>(session(false, false, false));
        let uses = |id: &str, vcx: &mut gpui_kit::VisualTestContext| {
            (stores.hermes_admin).update(vcx, |s, cx| s.adopt_connections(hermes(id), cx));
            vcx.run_until_parked();
        };
        uses("a", vcx);
        (stores.areas).update(vcx, |a, cx| a.set_wanted(&[Area::Hermes], cx));
        vcx.run_until_parked();
        let said = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.executor()
                .advance_clock(std::time::Duration::from_secs(1));
            vcx.run_until_parked();
            let copying = L10n::new("en").chat_copying();
            stores.toasts.read_with(vcx, |t, _| {
                t.toasts.iter().filter(|t| t.message == copying).count()
            })
        };
        let asked = |daemon: &crate::stores::rpc::fake::FakeDaemon| {
            let forks = daemon.calls::<methods::HermesForkSession>().len();
            (forks, daemon.calls::<methods::HermesHistoryBranch>().len())
        };
        let forks = daemon.hold::<methods::HermesForkSession>();
        let list = daemon.hold::<methods::HermesSessions>();
        vcx.update(|_, cx| {
            fork(&stores, &named("s1"), cx);
            branch(&stores, "local:hermes_s1", "m1", cx);
        });
        assert_eq!(said(vcx), 1);
        forks.release();
        assert_eq!(said(vcx), 1, "the list has no copy yet");
        vcx.update(|_, cx| branch(&stores, "local:hermes_s1", "m1", cx));
        vcx.run_until_parked();
        assert_eq!(asked(&daemon), (1, 0));
        list.release();
        assert_eq!(said(vcx), 0);

        let forks = daemon.hold::<methods::HermesForkSession>();
        vcx.update(|_, cx| fork(&stores, &named("s1"), cx));
        assert_eq!(said(vcx), 1);
        uses("b", vcx);
        assert_eq!(said(vcx), 0);
        vcx.update(|_, cx| fork(&stores, &named("s1"), cx));
        vcx.run_until_parked();
        assert_eq!(asked(&daemon), (3, 0));
        forks.release();
        assert_eq!(said(vcx), 0);
    }

    /// Undo Last Turn is said while Hermes takes its time, and is one. Once another
    /// connection is in use nothing is left of it.
    #[gpui_kit::test]
    fn an_undo_is_said_while_hermes_makes_it(cx: &mut gpui_kit::TestAppContext) {
        use crate::views::sheet::bench::{bench, hermes};
        let (daemon, stores, vcx) = bench(cx);
        daemon.on::<methods::HermesHistoryUndo>(|_| Ok(serde_json::json!({"ok": true})));
        let uses = |id: &str, vcx: &mut gpui_kit::VisualTestContext| {
            (stores.hermes_admin).update(vcx, |s, cx| s.adopt_connections(hermes(id), cx));
            vcx.run_until_parked();
        };
        uses("a", vcx);
        let said = |ms: u64, vcx: &mut gpui_kit::VisualTestContext| -> Vec<String> {
            vcx.executor()
                .advance_clock(std::time::Duration::from_millis(ms));
            vcx.run_until_parked();
            let toasts = stores.toasts.read_with(vcx, |t, _| t.toasts.clone());
            toasts.into_iter().map(|t| t.message).collect()
        };
        let l = L10n::new("en");
        let held = daemon.hold::<methods::HermesHistoryUndo>();
        for _ in 0..2 {
            vcx.update(|_, cx| undo(&stores, "local:hermes_s1", cx));
        }
        assert!(said(200, vcx).is_empty());
        assert_eq!(said(1000, vcx), [l.hermes_undoing_last_turn()]);
        assert_eq!(daemon.calls::<methods::HermesHistoryUndo>().len(), 1);
        held.release();
        assert_eq!(said(0, vcx), [l.hermes_undo_last_turn_done()]);

        stores.toasts.update(vcx, |t, _| t.toasts.clear());
        let held = daemon.hold::<methods::HermesHistoryUndo>();
        vcx.update(|_, cx| undo(&stores, "local:hermes_s1", cx));
        assert_eq!(said(1000, vcx).len(), 1);
        uses("b", vcx);
        assert!(said(0, vcx).is_empty());
        held.release();
        assert!(said(1000, vcx).is_empty());
    }

    /// Undo Last Turn that Hermes did not answer may have been made: it
    /// says so, and whether the chat was read again, never "Try again"
    /// (that could undo a second turn). One Hermes refused keeps the
    /// failure toast.
    #[gpui_kit::test]
    fn an_undo_hermes_did_not_answer_says_it_may_have_been_made(cx: &mut gpui_kit::TestAppContext) {
        use crate::stores::rpc::fake::FakeDaemon;
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let last = |cx: &mut gpui_kit::TestAppContext| {
            cx.read(|cx| {
                stores
                    .toasts
                    .read(cx)
                    .toasts
                    .last()
                    .map(|t| t.message.clone())
                    .unwrap_or_default()
            })
        };
        let l = cx.read(|cx| cx.l10n().clone());
        for (refreshed, said) in [
            (Some("true"), l.desktop_hermes_undo_unknown()),
            (Some("false"), l.desktop_hermes_undo_unknown_not_refreshed()),
            (None, l.hermes_undo_last_turn_failed()),
        ] {
            daemon.on::<methods::HermesHistoryUndo>(move |_| {
                let mut e = conduit_daemon::RpcError::new(if refreshed.is_some() {
                    conduit_protocol::ErrorCode::ConnectionFailed
                } else {
                    conduit_protocol::ErrorCode::Conflict
                });
                if let Some(refreshed) = refreshed {
                    e.args.insert("reason".into(), "outcomeUnknown".into());
                    e.args.insert("refreshed".into(), refreshed.into());
                }
                Err(e)
            });
            cx.update(|cx| undo(&stores, "local:hermes_s1", cx));
            cx.run_until_parked();
            assert_eq!(last(cx), said, "{refreshed:?}");
        }
    }

    #[gpui_kit::test]
    fn the_open_chat_closes_as_its_session_is_deleted_and_stays_closed_if_refused(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        use crate::stores::rpc::fake::FakeDaemon;
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            cx.set_global(crate::shell::sheet::AutoAnswer(Some(true)));
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon.once::<methods::HermesDeleteSession>(Err(conduit_daemon::protocol::error(
            "rpc.daemonUnavailable",
            "away",
        )));
        let held = daemon.hold::<methods::HermesDeleteSession>();
        let gone = crate::stores::chat_list::gone_for_test(&stores.chat_list, cx);
        let item = AreaItem::HermesSession("s1".into());
        stores
            .navigation
            .update(cx, |n, cx| n.open_item(item.clone(), cx));
        let open = |cx: &mut gpui_kit::TestAppContext| {
            (stores.navigation).read_with(cx, |n, _| n.selected_item() == Some(&item))
        };
        let vcx = cx.add_empty_window();
        assert!(open(vcx));
        vcx.update(|window, cx| run(&stores, &named("s1"), HermesCommand::Delete, window, cx));
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesDeleteSession>().len(), 1);
        assert!(!open(vcx));

        held.release();
        vcx.run_until_parked();
        assert!(!open(vcx));
        assert!(gone.borrow().is_empty());
    }

    /// confirmed: the page lists what is left.
    #[gpui_kit::test]
    fn a_deleted_hidden_session_leaves_hidden_chats(cx: &mut gpui_kit::TestAppContext) {
        use crate::stores::rpc::fake::FakeDaemon;
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            cx.set_global(crate::shell::sheet::AutoAnswer(Some(true)));
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon.returns::<methods::HermesDeleteSession>(conduit_protocol::HermesSessions::default());
        daemon.returns::<methods::HermesHiddenList>(conduit_protocol::HermesSessions::default());
        stores.areas.update(cx, |a, cx| {
            a.hermes_hidden = Some(Ok(vec![session(false, false, true)]));
            cx.notify();
        });
        let gone = crate::stores::chat_list::gone_for_test(&stores.chat_list, cx);
        let vcx = cx.add_empty_window();
        vcx.update(|window, cx| run(&stores, &named("s1"), HermesCommand::Delete, window, cx));
        vcx.run_until_parked();
        assert!(daemon.calls::<methods::HermesDeleteSession>().len() == 1);
        assert_eq!(*gone.borrow(), ["local:hermes_s1"]);
        stores.areas.read_with(vcx, |a, _| {
            assert!(
                matches!(&a.hermes_hidden, Some(Ok(list)) if list.is_empty()),
                "Hidden Chats still lists the deleted session"
            );
        });
    }

    /// A deleted hidden session is not found again through the Hidden Chats
    /// last listed when the refresh after the delete fails.
    #[gpui_kit::test]
    fn a_deleted_hidden_session_is_not_found_after_a_failed_refresh(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        use crate::stores::rpc::fake::FakeDaemon;
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            cx.set_global(crate::shell::sheet::AutoAnswer(Some(true)));
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon.once::<methods::HermesHiddenList>(Ok(conduit_protocol::HermesSessions {
            sessions: vec![session(false, false, true)],
            ..Default::default()
        }));
        daemon.once::<methods::HermesHiddenList>(Err(conduit_daemon::protocol::error(
            "rpc.daemonUnavailable",
            "away",
        )));
        daemon.returns::<methods::HermesDeleteSession>(conduit_protocol::HermesSessions::default());
        stores.areas.update(cx, |a, cx| a.refresh_hermes_hidden(cx));
        cx.run_until_parked();
        assert!(
            stores
                .areas
                .read_with(cx, |a, _| a.hermes_session("s1").is_some())
        );
        let vcx = cx.add_empty_window();
        vcx.update(|window, cx| run(&stores, &named("s1"), HermesCommand::Delete, window, cx));
        vcx.run_until_parked();
        assert!(
            stores
                .areas
                .read_with(vcx, |a, _| a.hermes_session("s1").is_none()),
            "the deleted session is still found"
        );
    }

    #[test]
    fn a_session_offers_the_phones_commands_in_the_shared_order() {
        use HermesCommand as C;
        assert_eq!(
            commands(&session(false, false, false), false),
            [C::Pin, C::Rename, C::Fork, C::Archive, C::Hide, C::Delete]
        );
        assert_eq!(commands(&session(true, false, false), false)[0], C::Unpin);
        // An archived session is not pinned.
        assert_eq!(
            commands(&session(false, true, false), false),
            [C::Rename, C::Fork, C::Unarchive, C::Hide, C::Delete]
        );
        // A hidden one only comes back, or goes.
        assert_eq!(
            commands(&session(false, false, true), false),
            [C::Unhide, C::Delete]
        );
        // Each in its slot of the order every chat menu shares.
        let ranks: Vec<usize> = commands(&session(false, false, false), false)
            .iter()
            .map(|c| c.slot().rank())
            .collect();
        assert!(ranks.windows(2).all(|w| w[0] < w[1]));
    }

    #[test]
    fn a_gateways_session_offers_read_state_and_export_in_their_slots() {
        use HermesCommand as C;
        let unread = HermesSessionDto {
            unread: Some(true),
            ..session(false, false, false)
        };
        let offered = commands(&unread, true);
        assert_eq!(
            offered,
            [
                C::Pin,
                C::MarkRead,
                C::Rename,
                C::Export,
                C::Fork,
                C::Archive,
                C::Hide,
                C::Delete
            ]
        );
        let ranks: Vec<usize> = offered.iter().map(|c| c.slot().rank()).collect();
        assert!(ranks.windows(2).all(|w| w[0] < w[1]));
        let read = HermesSessionDto {
            unread: Some(false),
            ..session(false, false, false)
        };
        assert!(commands(&read, false).contains(&C::MarkUnread));
        // A hidden session still only comes back, or goes.
        let hidden = HermesSessionDto {
            unread: Some(true),
            ..session(false, false, true)
        };
        assert_eq!(commands(&hidden, true), [C::Unhide, C::Delete]);
    }

    /// Mark as Unread is kept on the gateway, and the session has its dot with the
    /// press, while open too, until it is opened again.
    #[gpui_kit::test]
    fn mark_as_unread_goes_to_the_gateway(cx: &mut gpui_kit::TestAppContext) {
        use crate::stores::rpc::fake::FakeDaemon;
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon
            .returns::<methods::HermesSessionsUpdate>(conduit_protocol::HermesSessions::default());
        let vcx = cx.add_empty_window();
        let held = daemon.hold::<methods::HermesSessionsUpdate>();
        vcx.update(|window, cx| run(&stores, &named("s1"), HermesCommand::MarkUnread, window, cx));
        vcx.run_until_parked();
        stores
            .areas
            .read_with(vcx, |a, _| assert!(a.hermes_unread_while_open("s1")));
        held.release();
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::HermesSessionsUpdate>(),
            vec![serde_json::json!({"id": "s1", "unread": true, "connection": "run1:2"})]
        );
        stores
            .areas
            .read_with(vcx, |a, _| assert!(a.hermes_unread_while_open("s1")));
        // A Mark as Read the gateway refuses brings the dot back, and says so.
        daemon.once::<methods::HermesSessionsUpdate>(Err(conduit_daemon::protocol::error(
            "rpc.serverError",
            "refused",
        )));
        let held = daemon.hold::<methods::HermesSessionsUpdate>();
        vcx.update(|window, cx| run(&stores, &named("s1"), HermesCommand::MarkRead, window, cx));
        vcx.run_until_parked();
        stores
            .areas
            .read_with(vcx, |a, _| assert!(!a.hermes_unread_while_open("s1")));
        held.release();
        vcx.run_until_parked();
        stores
            .areas
            .read_with(vcx, |a, _| assert!(a.hermes_unread_while_open("s1")));
        let said =
            (stores.toasts).read_with(vcx, |t, _| t.toasts.last().map(|t| t.message.clone()));
        let words = vcx.update(|_, cx| cx.l10n().desktop_hermes_mark_all_read_partly(1));
        assert_eq!(said, Some(words));
        vcx.update(|window, cx| run(&stores, &named("s1"), HermesCommand::MarkRead, window, cx));
        vcx.run_until_parked();
        stores
            .areas
            .read_with(vcx, |a, _| assert!(!a.hermes_unread_while_open("s1")));
    }

    /// The session's commands as they were drawn before they came from the
    /// core's rule (kept here only to compare against).
    fn commands_before(session: &HermesSessionDto, gateway: bool) -> Vec<HermesCommand> {
        use HermesCommand as C;
        let mut out = if session.hidden {
            vec![C::Unhide, C::Delete]
        } else {
            let mut out = vec![];
            if !session.archived {
                out.push(if session.pinned { C::Unpin } else { C::Pin });
            }
            match session.unread {
                Some(true) => out.push(C::MarkRead),
                Some(false) => out.push(C::MarkUnread),
                None => {}
            }
            if gateway {
                out.push(C::Export);
            }
            out.extend([
                C::Rename,
                C::Fork,
                if session.archived {
                    C::Unarchive
                } else {
                    C::Archive
                },
                C::Hide,
                C::Delete,
            ]);
            out
        };
        out.sort_by_key(|c| c.slot().rank());
        out
    }

    /// A Hermes session's menu, now built from the core's rule, is what it
    /// was in every state the shared cases name (pinned, archived, read,
    /// unread, no read tracking), with and without a gateway's export, and
    /// hidden; a session another Hermes app owns is one of these too (its
    /// owner does not change its commands).
    #[test]
    fn the_sessions_menu_is_unchanged_in_every_state() {
        for hidden in [false, true] {
            for pinned in [false, true] {
                for archived in [false, true] {
                    for unread in [None, Some(true), Some(false)] {
                        for gateway in [false, true] {
                            let s = HermesSessionDto {
                                unread,
                                ..session(pinned, archived, hidden)
                            };
                            assert_eq!(
                                commands(&s, gateway),
                                commands_before(&s, gateway),
                                "pinned {pinned}, archived {archived}, hidden {hidden}, \
                                 unread {unread:?}, gateway {gateway}"
                            );
                        }
                    }
                }
            }
        }
    }

    /// A session change whose list read after it failed is answered with the
    /// last list read, the change applied (both halves kept, and whether the
    /// archived half was read): the sidebar takes it whole, every other row
    /// in both halves left as it was and the change shown. A refused change
    /// leaves the list as it was and says so.
    #[gpui_kit::test]
    fn a_change_answered_with_the_last_list_keeps_every_other_row(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        use crate::stores::rpc::fake::FakeDaemon;
        use conduit_protocol::HermesSessions;
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            cx.set_global(crate::shell::sheet::AutoAnswer(Some(true)));
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        daemon.returns::<methods::HermesHiddenList>(HermesSessions::default());
        let row = |id: &str, pinned: bool, archived: bool| HermesSessionDto {
            id: id.into(),
            chat_id: hermes_chat_id(id),
            title: format!("Pond {id}"),
            unread: Some(true),
            ..session(pinned, archived, false)
        };
        let before = HermesSessions {
            sessions: vec![
                row("p1", true, false),
                row("s2", false, false),
                row("s3", false, false),
            ],
            archived: vec![row("a1", false, true)],
            archived_failed: true,
            ..Default::default()
        };
        let changed = |f: &dyn Fn(&mut HermesSessions)| {
            let mut list = before.clone();
            f(&mut list);
            list
        };
        let at = |list: &mut HermesSessions, id: &str| -> usize {
            list.sessions.iter().position(|s| s.id == id).unwrap()
        };
        let shown = |vcx: &mut gpui_kit::VisualTestContext| {
            stores.areas.read_with(vcx, |a, _| a.hermes.clone())
        };
        let last_toast = |vcx: &mut gpui_kit::VisualTestContext| {
            stores.toasts.read_with(vcx, |t, _| {
                t.toasts
                    .last()
                    .map(|t| t.message.clone())
                    .unwrap_or_default()
            })
        };
        let l = cx.read(|cx| cx.l10n().clone());
        let vcx = cx.add_empty_window();

        // Each change, answered with the last list read and the change in it.
        let pinned = changed(&|l| {
            let i = at(l, "s3");
            l.sessions[i].pinned = true;
        });
        let archived = changed(&|l| {
            let i = at(l, "s3");
            let mut s = l.sessions.remove(i);
            s.archived = true;
            l.archived.insert(0, s);
        });
        let renamed = changed(&|l| {
            let i = at(l, "s3");
            l.sessions[i].title = "Lily pads".into();
        });
        let deleted = changed(&|l| {
            let i = at(l, "s3");
            l.sessions.remove(i);
        });
        let hidden = changed(&|l| {
            let i = at(l, "s3");
            l.sessions.remove(i);
        });
        let read = changed(&|l| {
            let i = at(l, "s3");
            l.sessions[i].unread = Some(false);
        });
        type Act = Box<dyn Fn(&Stores, &mut Window, &mut App)>;
        let cases: Vec<(&str, HermesSessions, Act)> = vec![
            (
                "pin",
                pinned,
                Box::new(|st, w, cx| run(st, &named("s3"), HermesCommand::Pin, w, cx)),
            ),
            (
                "archive",
                archived,
                Box::new(|st, w, cx| run(st, &named("s3"), HermesCommand::Archive, w, cx)),
            ),
            (
                "rename",
                renamed,
                Box::new(|st, _, cx| rename(st, &named("s3"), "Lily pads", cx)),
            ),
            (
                "delete",
                deleted,
                Box::new(|st, w, cx| run(st, &named("s3"), HermesCommand::Delete, w, cx)),
            ),
            (
                "hide",
                hidden,
                Box::new(|st, w, cx| run(st, &named("s3"), HermesCommand::Hide, w, cx)),
            ),
            (
                "mark read",
                read,
                Box::new(|st, w, cx| run(st, &named("s3"), HermesCommand::MarkRead, w, cx)),
            ),
        ];
        for (name, answer, act) in &cases {
            stores
                .areas
                .update(vcx, |a, cx| a.adopt_hermes(before.clone(), cx));
            daemon.returns::<methods::HermesSessionsUpdate>(answer.clone());
            daemon.returns::<methods::HermesRenameSession>(answer.clone());
            daemon.returns::<methods::HermesDeleteSession>(answer.clone());
            vcx.update(|window, cx| act(&stores, window, cx));
            vcx.run_until_parked();
            assert_eq!(shown(vcx).as_ref(), Some(answer), "{name}");
        }

        // Shown again, and unarchived: the answer places the row (a row
        // hidden after the last read keeps its place from it; one hidden
        // before it, or one unarchived, comes after the rows listed, in its
        // half; a pinned one leads), and the sidebar keeps that place.
        let without_s2 = changed(&|l| {
            let i = at(l, "s2");
            l.sessions.remove(i);
        });
        let h1 = HermesSessionDto {
            hidden: false,
            ..row("h1", false, false)
        };
        let shown_after = changed(&|l| l.sessions.push(h1.clone()));
        let unarchived = changed(&|l| {
            let mut s = l.archived.remove(0);
            s.archived = false;
            l.sessions.push(s);
        });
        let pinned_archived = HermesSessions {
            archived: vec![row("a1", true, true)],
            ..before.clone()
        };
        let unarchived_pinned = changed(&|l| {
            l.archived.clear();
            l.sessions.insert(0, row("a1", true, false));
        });
        let placed: Vec<(&str, HermesSessions, HermesSessions, Act)> = vec![
            (
                "unhide, hidden after the last read",
                without_s2,
                before.clone(),
                Box::new(|st, w, cx| run(st, &named("s2"), HermesCommand::Unhide, w, cx)),
            ),
            (
                "unhide, hidden before the last read",
                before.clone(),
                shown_after,
                Box::new(|st, w, cx| run(st, &named("h1"), HermesCommand::Unhide, w, cx)),
            ),
            (
                "unarchive",
                before.clone(),
                unarchived,
                Box::new(|st, w, cx| run(st, &named("a1"), HermesCommand::Unarchive, w, cx)),
            ),
            (
                "unarchive, pinned",
                pinned_archived,
                unarchived_pinned,
                Box::new(|st, w, cx| run(st, &named("a1"), HermesCommand::Unarchive, w, cx)),
            ),
        ];
        for (name, start, answer, act) in &placed {
            stores
                .areas
                .update(vcx, |a, cx| a.adopt_hermes(start.clone(), cx));
            daemon.returns::<methods::HermesSessionsUpdate>(answer.clone());
            vcx.update(|window, cx| act(&stores, window, cx));
            vcx.run_until_parked();
            let held = shown(vcx);
            assert_eq!(held.as_ref(), Some(answer), "{name}");
            // The sidebar's rows keep the answer's order: pinned ones lead,
            // in it, and the rest (one date here) follow in it.
            let held = held.unwrap();
            let pinned: Vec<&str> = held
                .sessions
                .iter()
                .filter(|s| s.pinned)
                .map(|s| s.id.as_str())
                .collect();
            let rest: Vec<&HermesSessionDto> = held.sessions.iter().filter(|s| !s.pinned).collect();
            let dated: Vec<&str> =
                crate::views::sidebar_model::hermes_dated(&rest, &chrono::Local::now())
                    .into_iter()
                    .flat_map(|(_, list)| list.into_iter().map(|s| s.id.as_str()))
                    .collect();
            let drawn: Vec<&str> = pinned.into_iter().chain(dated).collect();
            let wanted: Vec<&str> = answer
                .sessions
                .iter()
                .filter(|s| s.pinned)
                .chain(answer.sessions.iter().filter(|s| !s.pinned))
                .map(|s| s.id.as_str())
                .collect();
            assert_eq!(drawn, wanted, "{name}: the sidebar's order");
        }

        // Refused: the list stays as it was, and the failure is said.
        let refused = || {
            Err(conduit_daemon::protocol::error(
                "rpc.daemonUnavailable",
                "away",
            ))
        };
        let failures: Vec<(&str, String, Act)> = vec![
            (
                "update",
                l.hermes_session_update_failed(),
                Box::new(|st, w, cx| run(st, &named("s3"), HermesCommand::Pin, w, cx)),
            ),
            (
                "rename",
                l.hermes_session_rename_failed(),
                Box::new(|st, _, cx| rename(st, &named("s3"), "Lily pads", cx)),
            ),
            (
                "delete",
                l.hermes_session_delete_failed(),
                Box::new(|st, w, cx| run(st, &named("s3"), HermesCommand::Delete, w, cx)),
            ),
        ];
        for (name, said, act) in &failures {
            stores
                .areas
                .update(vcx, |a, cx| a.adopt_hermes(before.clone(), cx));
            daemon.once::<methods::HermesSessionsUpdate>(refused());
            daemon.once::<methods::HermesRenameSession>(refused());
            daemon.once::<methods::HermesDeleteSession>(refused());
            vcx.update(|window, cx| act(&stores, window, cx));
            vcx.run_until_parked();
            assert_eq!(shown(vcx).as_ref(), Some(&before), "refused {name}");
            assert_eq!(&last_toast(vcx), said, "refused {name}");
        }

        // Answered once another connection is in use, it says nothing.
        let connect = |id: &str, vcx: &mut gpui_kit::VisualTestContext| {
            let list = serde_json::from_value(serde_json::json!({
                "enabled": true, "activeId": id, "connection": format!("run1:{id}"),
                "connections": [
                    {"id": "a", "name": "Potting shed", "active": id == "a"},
                    {"id": "b", "name": "Greenhouse", "active": id == "b"},
                ],
            }));
            (stores.hermes_admin).update(vcx, |h, cx| h.adopt_connections(list.unwrap(), cx));
            vcx.run_until_parked();
        };
        for late in [false, true] {
            for (name, _, act) in &failures {
                connect("a", vcx);
                stores.toasts.update(vcx, |t, _| t.toasts.clear());
                daemon.once::<methods::HermesSessionsUpdate>(refused());
                daemon.once::<methods::HermesRenameSession>(refused());
                daemon.once::<methods::HermesDeleteSession>(refused());
                let held = (
                    daemon.hold::<methods::HermesSessionsUpdate>(),
                    daemon.hold::<methods::HermesRenameSession>(),
                    daemon.hold::<methods::HermesDeleteSession>(),
                );
                vcx.update(|window, cx| act(&stores, window, cx));
                vcx.run_until_parked();
                if late {
                    connect("b", vcx);
                }
                drop(held);
                vcx.run_until_parked();
                let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
                assert_eq!(told, usize::from(!late), "{name}, late {late}");
            }
        }
    }
}
