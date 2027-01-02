//! Notes: the notes list, and the note editor.
//!
//! * [`area`]: what the main window shows for the Notes section: the list
//!   pane for All Notes, a note's pane for a note.
//! * [`columns`]: when All Notes' list sits beside the note open.
//! * [`list`]: All Notes, searchable, pinned first, then in the phone's
//!   time groups.
//! * [`pane`]: a note: its title, the editor, pages, attachments,
//!   recordings, dictation, the AI actions, and autosave.
//! * [`doc`]: the editor's document (blocks with inline marks) and its
//!   mapping to and from the Quill ops `notes.get` and `notes.save` carry.
//! * [`editor`]: the editor itself, its editing rules, IME, undo, Find.
//! * [`element`]: how it draws, on GPUI Kit's editor host.
//!
//! [`run`] carries out a note's commands for every place that offers them
//! (the sidebar's rows, the list's rows, the note's own More menu).

pub mod area;
pub mod audio;
pub mod columns;
pub mod doc;
pub mod editor;
#[cfg(test)]
mod editor_tests;
pub mod element;
pub mod list;
pub mod pane;
pub mod recorder;
pub mod refused_delete;

use conduit_components::theme::{ConduitTheme, with_alpha};
use conduit_protocol::{NoteOpen, NotePin, NoteRef, NoteSave, NoteSummary, NoticeLevel, methods};
use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::{Action, App, AsyncApp, ClipboardItem, Hsla, Window};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::SheetSpec;
use crate::stores::Stores;
use crate::stores::navigation::{AreaItem, Selection};
use pane::whose::{asked_under, opens_under};

/// The fills behind Find's matches and behind the current one (as Find in
/// Chat paints them).
pub fn find_fills(t: &ConduitTheme) -> (Hsla, Hsla) {
    let text = t.roles.text;
    if t.dark {
        (with_alpha(text, 0.2), with_alpha(text, 0.46))
    } else {
        (with_alpha(text, 0.1), with_alpha(text, 0.3))
    }
}

/// A note's commands, as its context menu offers them (the phone's: Open,
/// Copy, Pin, Share, Delete).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NoteCommand {
    Open,
    Copy,
    Pin,
    Unpin,
    Share,
    Delete,
}

/// A note's context menu action: `command` on `note_id`.
#[derive(Clone, Debug, PartialEq, Action)]
#[action(namespace = conduit_notes, no_json)]
pub struct NoteMenu {
    pub note_id: String,
    pub command: NoteCommand,
}

/// File › New Note (and ⌘N while the Notes section is shown).
#[derive(Clone, Debug, PartialEq, Default, Action)]
#[action(namespace = conduit_notes, no_json)]
pub struct NewNote;

/// The commands `note` offers, in order: Open, Copy, Pin or Unpin, Share
/// Access… (a note the account may share), Delete… (one it may edit).
pub fn commands(note: &NoteSummary) -> Vec<NoteCommand> {
    let mut out = vec![NoteCommand::Open, NoteCommand::Copy];
    out.push(if note.pinned {
        NoteCommand::Unpin
    } else {
        NoteCommand::Pin
    });
    if note.can_share {
        out.push(NoteCommand::Share);
    }
    if note.can_edit {
        out.push(NoteCommand::Delete);
    }
    out
}

pub fn command_label(command: NoteCommand, l: &L10n) -> String {
    match command {
        NoteCommand::Open => l.library_note_open(),
        NoteCommand::Copy => l.copy(),
        NoteCommand::Pin => l.pin(),
        NoteCommand::Unpin => l.unpin(),
        NoteCommand::Share => l.desktop_share_access_ellipsis(),
        NoteCommand::Delete => l.desktop_delete_ellipsis(),
    }
}

/// `note`'s context menu: Open, Copy, Pin; Share Access…; Delete…
pub fn note_menu(note: &NoteSummary, l: &L10n) -> NativeMenu {
    let mut menu = NativeMenu::new();
    for command in commands(note) {
        if matches!(command, NoteCommand::Share | NoteCommand::Delete) {
            menu = menu.separator();
        }
        menu = menu.menu(
            command_label(command, l),
            Box::new(NoteMenu {
                note_id: note.id.clone(),
                command,
            }),
        );
    }
    menu
}

/// The summary the account's list holds for `id`.
pub fn summary(stores: &Stores, id: &str, cx: &App) -> Option<NoteSummary> {
    stores.areas.read(cx).note(id).cloned()
}

/// Carries out `command` on note `id`.
pub fn run(stores: &Stores, id: &str, command: NoteCommand, window: &mut Window, cx: &mut App) {
    match command {
        NoteCommand::Open => stores
            .navigation
            .update(cx, |n, cx| n.open_item(AreaItem::Note(id.to_string()), cx)),
        NoteCommand::Copy => copy(stores, id, cx),
        NoteCommand::Pin | NoteCommand::Unpin => {
            set_pinned(stores, id, command == NoteCommand::Pin, cx)
        }
        NoteCommand::Share => {
            let title = summary(stores, id, cx)
                .map(|n| n.title)
                .filter(|t| !t.trim().is_empty())
                .unwrap_or_else(|| cx.l10n().untitled());
            crate::views::access_sheet::open_for_note(stores.clone(), id, title, window, cx);
        }
        NoteCommand::Delete => confirm_delete(stores, id, window, cx),
    }
}

/// Copies the note's markdown, as the phone's Copy does.
fn copy(stores: &Stores, id: &str, cx: &mut App) {
    let rpc = stores.connection.read(cx).rpc();
    let call = rpc.call::<methods::NotesGet>(&NoteOpen {
        id: id.to_string(),
        page_id: None,
        newest: true,
        account_id: opens_under(stores, cx),
    });
    let stores = stores.clone();
    let asked_under = asked_under(&stores, cx);
    let turn = crate::copy_turn::CopyTurn::begin(cx);
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        cx.update(|cx| {
            let l = cx.l10n().clone();
            match result {
                Ok(_) if !turn.may_write(cx) => {}
                Ok(found) => {
                    let markdown = found.note.map(|n| n.markdown).unwrap_or_default();
                    cx.write_to_clipboard(ClipboardItem::new_string(markdown));
                    stores.toasts.update(cx, |t, cx| {
                        t.show(NoticeLevel::Info, l.note_copied_to_clipboard(), cx)
                    });
                }
                Err(e) => {
                    log::warn!("notes.get for Copy: {e}");
                    failed(&stores, &asked_under, l.named_action_failed(&l.copy()), cx);
                }
            }
        });
    })
    .detach();
}

/// Says `text`, why a note's command asked under `asked_under` failed. Not to
/// another account.
fn failed(stores: &Stores, asked_under: &Option<String>, text: String, cx: &mut App) {
    if !stores.accounts.read(cx).is_another(asked_under) {
        (stores.toasts).update(cx, |t, cx| t.show(NoticeLevel::Error, text, cx));
    }
}

/// Pins or unpins the note.
pub fn set_pinned(stores: &Stores, id: &str, pinned: bool, cx: &mut App) {
    let rpc = stores.connection.read(cx).rpc();
    let call = rpc.call::<methods::NotesSetPinned>(&NotePin {
        id: id.to_string(),
        pinned,
    });
    let stores = stores.clone();
    let asked_under = asked_under(&stores, cx);
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        cx.update(|cx| match result {
            Ok(_) => stores.areas.update(cx, |a, cx| {
                a.refresh(crate::stores::navigation::Area::Notes, cx)
            }),
            Err(e) => {
                log::warn!("notes.setPinned: {e}");
                let text = cx.l10n().failed_to_update_pin();
                failed(&stores, &asked_under, text, cx);
            }
        });
    })
    .detach();
}

/// Delete…: asks, then deletes; a note shown goes, and All Notes shows.
fn confirm_delete(stores: &Stores, id: &str, window: &mut Window, cx: &mut App) {
    let l = cx.l10n().clone();
    let title = summary(stores, id, cx)
        .map(|n| n.title)
        .filter(|t| !t.trim().is_empty())
        .unwrap_or_else(|| l.untitled());
    let spec = SheetSpec::new(
        l.desktop_delete_note_title(&title),
        l.desktop_delete_note_message(),
        l.delete(),
        l.cancel(),
    )
    .destructive();
    let ask = crate::views::sheet::ask_for_account(stores, window, spec, cx);
    let stores = stores.clone();
    let asked_under = asked_under(&stores, cx);
    let note = NoteRef {
        id: id.to_string(),
        account_id: opens_under(&stores, cx),
    };
    let id = id.to_string();
    cx.spawn(async move |cx: &mut AsyncApp| {
        if !ask.await {
            return;
        }
        let call = cx.update(|cx| {
            stores
                .connection
                .read(cx)
                .rpc()
                .call::<methods::NotesDelete>(&note)
        });
        let result = call.await;
        cx.update(|cx| match result {
            Ok(_) => {
                // Edits not saved yet go with the note.
                let pane = cx
                    .try_global::<crate::AppState>()
                    .and_then(|s| s.main_view.clone())
                    .and_then(|v| {
                        v.read(cx)
                            .area_pane
                            .read(cx)
                            .notes
                            .read(cx)
                            .note_pane()
                            .cloned()
                    });
                if let Some(pane) = pane.filter(|p| p.read(cx).shows(&id)) {
                    pane.update(cx, |p, cx| p.forget_edits(cx));
                }
                let shown = stores.navigation.read(cx).selection().clone()
                    == Selection::Area(AreaItem::Note(id.clone()));
                if shown {
                    stores
                        .navigation
                        .update(cx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
                }
                stores.areas.update(cx, |a, cx| {
                    a.refresh(crate::stores::navigation::Area::Notes, cx)
                });
            }
            Err(e) => {
                log::warn!("notes.delete: {e}");
                let text = cx.l10n().desktop_note_delete_failed();
                failed(&stores, &asked_under, text, cx);
            }
        });
    })
    .detach();
}

/// New Note: a note named for today (as the phone names it), opened in
/// its pane with the caret in its text.
pub fn new_note(stores: &Stores, cx: &mut App) {
    let rpc = stores.connection.read(cx).rpc();
    let asked_under = asked_under(stores, cx);
    let call = rpc.call::<methods::NotesSave>(&NoteSave {
        id: None,
        title: chrono::Local::now().format("%Y-%m-%d").to_string(),
        ops: Some(vec![serde_json::json!({ "insert": "\n" })]),
        markdown: None,
        page_id: None,
        base_ops: None,
        base_title: None,
        draft_of: None,
        // Made under the account shown, or refused (a switch in flight).
        account_id: opens_under(stores, cx),
    });
    let stores = stores.clone();
    cx.spawn(async move |cx: &mut AsyncApp| {
        let result = call.await;
        cx.update(|cx| match result {
            // Answered after another account took charge: the note made
            // under the last one opens in nobody's window.
            Ok(_) if stores.accounts.read(cx).is_another(&asked_under) => {}
            Ok(detail) => {
                let id = detail.summary.id.clone();
                area::new_note_made(detail, cx);
                stores
                    .navigation
                    .update(cx, |n, cx| n.open_item(AreaItem::Note(id), cx));
                stores.areas.update(cx, |a, cx| {
                    a.refresh(crate::stores::navigation::Area::Notes, cx)
                });
            }
            Err(e) => {
                log::warn!("notes.save (new): {e}");
                let text = cx.l10n().desktop_note_create_failed();
                failed(&stores, &asked_under, text, cx);
            }
        });
        // No window took it: opened later, it is read.
        area::forget_made();
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use conduit_daemon::RpcMethod;
    use gpui_kit::{TestAppContext, VisualTestContext};

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::views::sheet::bench::{bench, switch_account};

    /// A note's command that the server refuses is told to the account it was asked
    /// under, not to the next one, and a Delete is not sent under that one.
    #[gpui_kit::test]
    fn a_refusal_is_told_to_its_own_account(cx: &mut TestAppContext) {
        fn check<M: RpcMethod + 'static>(
            ask: impl Fn(&Stores, &mut Window, &mut App),
            cx: &mut TestAppContext,
        ) {
            for late in [false, true] {
                let (daemon, stores, vcx): (FakeDaemon, Stores, &mut VisualTestContext) = bench(cx);
                vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
                daemon.on::<M>(|_| Err(conduit_daemon::protocol::error("server", "no")));
                let held = daemon.hold::<M>();
                vcx.update(|window, cx| ask(&stores, window, cx));
                vcx.run_until_parked();
                assert_eq!(daemon.calls::<M>().len(), 1, "{}", M::NAME);
                if late {
                    switch_account(&stores, vcx);
                }
                drop(held);
                vcx.run_until_parked();
                let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
                assert_eq!(told, usize::from(!late), "{}, late {late}", M::NAME);
            }
        }
        check::<methods::NotesGet>(|s, w, cx| run(s, "n1", NoteCommand::Copy, w, cx), cx);
        check::<methods::NotesSetPinned>(|s, w, cx| run(s, "n1", NoteCommand::Pin, w, cx), cx);
        check::<methods::NotesDelete>(|s, w, cx| run(s, "n1", NoteCommand::Delete, w, cx), cx);
        check::<methods::NotesSave>(|s, _, cx| new_note(s, cx), cx);

        let (daemon, stores, vcx) = bench(cx);
        vcx.update(|window, cx| run(&stores, "n1", NoteCommand::Copy, window, cx));
        assert_eq!(daemon.calls::<methods::NotesGet>()[0]["newest"], true);
        vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
        vcx.update(|window, cx| run(&stores, "n1", NoteCommand::Delete, window, cx));
        switch_account(&stores, vcx);
        assert!(daemon.calls::<methods::NotesDelete>().is_empty());
    }

    /// While the accounts are read again, as after conduitd started anew, a note's
    /// command is the one's that was in charge: it names it, and a note made then opens
    /// once that one is known to be in charge still, and not for another.
    #[gpui_kit::test]
    fn a_command_given_while_the_accounts_are_read_has_its_account(cx: &mut TestAppContext) {
        use crate::stores::accounts::tests::two;
        for stays in [true, false] {
            let (daemon, stores, vcx) = bench(cx);
            vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
            daemon.on::<methods::NotesSave>(|_| {
                Ok(serde_json::json!({"summary": {"id": "new", "title": "", "updatedAtMs": 1}}))
            });
            stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
            stores.accounts.update(vcx, |a, cx| a.reset(cx));
            let made = daemon.hold::<methods::NotesSave>();
            vcx.update(|window, cx| {
                run(&stores, "n1", NoteCommand::Delete, window, cx);
                run(&stores, "n1", NoteCommand::Copy, window, cx);
                new_note(&stores, cx);
            });
            vcx.run_until_parked();
            for (what, calls) in [
                ("Delete", daemon.calls::<methods::NotesDelete>()),
                ("Copy", daemon.calls::<methods::NotesGet>()),
                ("New Note", daemon.calls::<methods::NotesSave>()),
            ] {
                assert_eq!(calls.len(), 1, "{what}");
                assert_eq!(calls[0]["accountId"], "a", "{what}");
            }
            if stays {
                stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
            } else {
                switch_account(&stores, vcx);
            }
            drop(made);
            vcx.run_until_parked();
            let shown = (stores.navigation).read_with(vcx, |n, _| n.selection().clone());
            let opened = shown == Selection::Area(AreaItem::Note("new".into()));
            assert_eq!(opened, stays);
        }
    }

    /// A note copied as conduitd ends is on the clipboard once it is read, from the
    /// next conduitd, while the same account is in charge.
    #[gpui_kit::test]
    fn a_copy_goes_on_with_the_next_conduitd(cx: &mut TestAppContext) {
        use crate::stores::accounts::tests::two;
        for stays in [true, false] {
            let daemon = crate::views::main_window::chat_menu_tests::chats();
            let (stores, _, vcx) =
                crate::views::main_window::chat_menu_tests::bench_on_a_chat(&daemon, cx);
            vcx.write_to_clipboard(ClipboardItem::new_string("before".into()));
            daemon.on::<methods::NotesGet>(|_| {
                Ok(serde_json::json!({"note": {
                    "summary": {"id": "n1", "title": "Tides", "updatedAtMs": 1},
                    "markdown": "High at six",
                }}))
            });
            stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
            let read = daemon.hold::<methods::NotesGet>();
            vcx.update(|window, cx| run(&stores, "n1", NoteCommand::Copy, window, cx));
            vcx.run_until_parked();
            crate::views::sheet::bench::comes_back(&stores, vcx);
            if stays {
                stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
            } else {
                switch_account(&stores, vcx);
            }
            drop(read);
            vcx.run_until_parked();
            let copied = vcx.read_from_clipboard().and_then(|c| c.text());
            let expected = if stays { "High at six" } else { "before" };
            assert_eq!(copied.as_deref(), Some(expected), "stays {stays}");
        }
    }
}
