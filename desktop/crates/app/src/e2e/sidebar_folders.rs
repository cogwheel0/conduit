//! The sidebar pass's folders (`--e2e sidebar`), apart from the rest of
//! that pass for the file length cap.

use super::*;

/// Folders end to end: File › New Folder names one in place; its menu
/// offers New Subfolder, Rename… and Delete Folder… (another user's
/// folder none of those); Return on a selected folder renames it; a taken
/// name is refused and the field opens again; Delete Folder… deletes it
/// with its subfolder and keeps the chat filed there.
pub(super) async fn sidebar_folders(
    main: AnyWindowHandle,
    chat_id: &str,
    dir: &Path,
    cx: &mut AsyncApp,
) -> bool {
    use crate::views::sidebar::{FolderCommand, FolderMenu, NameTarget};
    let folder_command = |id: &str, command: FolderCommand| FolderMenu {
        folder_id: id.to_string(),
        command,
    };

    // New Folder: the field opens named "New Folder", where it will be.
    in_main(cx, |_, window, cx| {
        window.dispatch_action(Box::new(crate::actions::NewFolder), cx)
    });
    settle(cx, 400).await;
    let mut pass = ok(
        "New Folder opens a name field at the top level",
        name_target(cx) == Some(NameTarget::NewFolder { parent: None }),
    );
    let suggested = in_main(cx, |mw, _, cx| {
        mw.sidebar
            .read(cx)
            .rename_input()
            .map(|i| i.read(cx).value().to_string())
    })
    .flatten();
    pass &= ok(
        &format!("it is named New Folder ({suggested:?})"),
        suggested.as_deref() == Some("New Folder"),
    );
    // The name field keeps the keyboard: losing it commits the name as it
    // stands (an intermittent failure once lost it after the capture).
    let field_focused = |cx: &mut AsyncApp| {
        in_main(cx, |mw, window, cx| {
            mw.sidebar
                .read(cx)
                .rename_input()
                .map(|i| gpui_kit::Focusable::focus_handle(i.read(cx), cx).is_focused(window))
        })
        .flatten()
    };
    let at_once = field_focused(cx);
    pass &= ok(
        &format!("the name field has the keyboard ({at_once:?})"),
        at_once == Some(true),
    );
    shoot_main(dir, "sidebar-new-folder", cx).await;
    let after_shot = field_focused(cx);
    pass &= ok(
        &format!("the name field still has the keyboard after the capture ({after_shot:?})"),
        after_shot == Some(true),
    );
    let named = ax(main, "sidebar-new-folder", dir, cx).await;
    pass &= ok(
        "the new folder's field is labelled",
        has(&named, "TextInput", "Folder Name"),
    );
    pass &= type_name("Field notes", cx).await;
    let made = wait_until(cx, Duration::from_secs(20), |cx| {
        folder_named("Field notes", cx).is_some()
    })
    .await;
    pass &= ok("Return makes the folder", made);
    let Some(field_notes) = cx.update(|cx| folder_named("Field notes", cx)) else {
        return ok("the new folder", false);
    };

    // Its menu, and another user's.
    let menus = in_main(cx, |mw, _, cx| {
        let store = mw.stores.chat_list.read(cx);
        let list = store.list.as_ref()?;
        let own = list.folders.iter().find(|f| f.name == "Field notes")?;
        let shared = list.folders.iter().find(|f| f.shared)?;
        let labels = |f| {
            mw.sidebar
                .read(cx)
                .folder_menu_items(f, false, cx)
                .into_iter()
                .map(|i| i.map_or("—".to_string(), |(label, _)| label))
                .collect::<Vec<_>>()
        };
        Some((labels(own), labels(shared)))
    })
    .flatten()
    .unwrap_or_default();
    println!("SMOKE folder menus {menus:?}");
    pass &= ok(
        "a folder's menu offers New Chat, New Subfolder, Use for New Chats, Folder Settings…, \
         Share Folder…, \
         Rename…, Expand, Delete Folder…",
        menus.0
            == [
                "New Chat in Folder",
                "New Subfolder",
                "—",
                "Use for New Chats",
                "—",
                "Folder Settings…",
                "Share Folder…",
                "—",
                "Rename…",
                "Expand",
                "—",
                "Delete Folder…",
            ],
    );
    pass &= ok(
        "a read-only shared folder offers no rename, delete or new subfolder",
        menus.1 == ["Expand"],
    );

    // Rename… from its menu.
    in_main(cx, {
        let action = folder_command(&field_notes, FolderCommand::Rename);
        move |_, window, cx| window.dispatch_action(Box::new(action), cx)
    });
    settle(cx, 300).await;
    pass &= ok(
        "Rename… opens the folder's name field",
        name_target(cx) == Some(NameTarget::Folder(field_notes.clone())),
    );
    if let Some(field) = in_main(cx, |mw, _, cx| mw.sidebar.read(cx).rename_input()).flatten() {
        in_main(cx, move |_, window, cx| {
            set_text(&field, "Field notes, renamed", window, cx)
        });
    }
    settle(cx, 200).await;
    shoot_main(dir, "sidebar-folder-rename", cx).await;
    pass &= type_name("Field notes, renamed", cx).await;
    let fid = field_notes.clone();
    let renamed = wait_until(cx, Duration::from_secs(20), move |cx| {
        let store = cx.global::<AppState>().stores.chat_list.read(cx);
        store
            .folder(&fid)
            .is_some_and(|f| f.name == "Field notes, renamed")
    })
    .await;
    pass &= ok("the folder's new name reached the server", renamed);

    // A name another folder beside it has: refused, and the field again.
    in_main(cx, {
        let action = folder_command(&field_notes, FolderCommand::Rename);
        move |_, window, cx| window.dispatch_action(Box::new(action), cx)
    });
    settle(cx, 300).await;
    pass &= type_name("garden", cx).await;
    settle(cx, 600).await;
    pass &= ok(
        "a taken name opens the field again",
        name_target(cx) == Some(NameTarget::Folder(field_notes.clone())),
    );
    in_main(cx, |mw, window, cx| {
        mw.sidebar.update(cx, |s, cx| s.cancel_rename(window, cx))
    });
    let fid = field_notes.clone();
    let kept = cx.update(move |cx| {
        let store = cx.global::<AppState>().stores.chat_list.read(cx);
        store.folder(&fid).map(|f| f.name.clone())
    });
    pass &= ok(
        "Esc leaves the name as it was",
        kept.as_deref() == Some("Field notes, renamed"),
    );

    // Return on the selected folder renames it (the keyboard path).
    in_main(cx, |mw, window, cx| {
        mw.sidebar.update(cx, |s, cx| s.focus_list(window, cx))
    });
    settle(cx, 200).await;
    let target = crate::views::sidebar_keys::KeyRow::Folder(field_notes.clone());
    for _ in 0..80 {
        let at = in_main(cx, |mw, _, cx| mw.sidebar.read(cx).cursor().cloned()).flatten();
        if at.as_ref() == Some(&target) {
            break;
        }
        press(main, "down", cx);
        settle(cx, 30).await;
    }
    press(main, "enter", cx);
    settle(cx, 300).await;
    pass &= ok(
        "Return on a selected folder edits its name",
        name_target(cx) == Some(NameTarget::Folder(field_notes.clone())),
    );
    press(main, "escape", cx);
    settle(cx, 200).await;

    // New Subfolder, and a chat filed in it.
    in_main(cx, {
        let action = folder_command(&field_notes, FolderCommand::NewSubfolder);
        move |_, window, cx| window.dispatch_action(Box::new(action), cx)
    });
    settle(cx, 400).await;
    pass &= ok(
        "New Subfolder opens a field inside the folder",
        name_target(cx)
            == Some(NameTarget::NewFolder {
                parent: Some(field_notes.clone()),
            }),
    );
    pass &= type_name("Tide tables", cx).await;
    let fid = field_notes.clone();
    let nested = wait_until(cx, Duration::from_secs(20), move |cx| {
        let store = cx.global::<AppState>().stores.chat_list.read(cx);
        store.list.as_ref().is_some_and(|l| {
            l.folders
                .iter()
                .any(|f| f.name == "Tide tables" && f.parent_id.as_deref() == Some(fid.as_str()))
        })
    })
    .await;
    pass &= ok("the subfolder is made inside it", nested);
    let Some(tides) = cx.update(|cx| folder_named("Tide tables", cx)) else {
        return ok("the subfolder", false);
    };
    chat_command(chat_id, ChatCommand::MoveTo(tides.clone()), cx).await;
    let t = tides.clone();
    pass &= wait_chat(
        chat_id,
        "a chat filed in the subfolder",
        Duration::from_secs(20),
        move |c| c.is_some_and(|c| c.folder_id.as_deref() == Some(t.as_str())),
        cx,
    )
    .await;
    settle(cx, 500).await;
    shoot_main(dir, "sidebar-folder-nested", cx).await;

    // An icon chosen on the web (any Open WebUI shortcode, here `fire`):
    // drawn in the sidebar, and offered as the folder's current choice.
    let rpc = cx.update(|cx| cx.global::<AppState>().connection.read(cx).rpc());
    let set = rpc
        .call::<conduit_protocol::methods::FoldersUpdate>(&conduit_protocol::FolderUpdate {
            id: field_notes.clone(),
            name: None,
            icon: Some("fire".into()),
            system_prompt: None,
            model_ids: None,
            knowledge: None,
        })
        .await;
    let f = field_notes.clone();
    let drawn = set.is_ok()
        && wait_until(cx, Duration::from_secs(20), move |cx| {
            cx.global::<AppState>()
                .stores
                .chat_list
                .read(cx)
                .folder(&f)
                .is_some_and(|f| f.icon.as_deref() == Some("\u{1F525}\u{FE0F}"))
        })
        .await;
    pass &= ok(
        "a folder icon chosen on the web shows in the sidebar",
        drawn,
    );
    let offered = rpc
        .call::<conduit_protocol::methods::FoldersGet>(&conduit_protocol::FolderRef {
            folder_id: field_notes.clone(),
        })
        .await;
    pass &= ok(
        "and is offered first, selected, among the icon choices",
        offered.as_ref().is_ok_and(|f| {
            f.icon.as_deref() == Some("fire")
                && f.icon_choices.first().is_some_and(|c| c.alias == "fire")
        }),
    );
    settle(cx, 400).await;
    shoot_main(dir, "sidebar-folder-web-icon", cx).await;

    // Delete Folder… (the sheet is answered "Delete" in the E2E): both
    // folders go, the chat stays, out of any folder.
    in_main(cx, {
        let action = folder_command(&field_notes, FolderCommand::Delete);
        move |_, window, cx| window.dispatch_action(Box::new(action), cx)
    });
    let (f1, f2) = (field_notes.clone(), tides.clone());
    let gone = wait_until(cx, Duration::from_secs(20), move |cx| {
        let store = cx.global::<AppState>().stores.chat_list.read(cx);
        store.folder(&f1).is_none() && store.folder(&f2).is_none()
    })
    .await;
    pass &= ok("Delete Folder… deletes it and its subfolder", gone);
    pass &= wait_chat(
        chat_id,
        "the chat in it is kept, out of any folder",
        Duration::from_secs(20),
        |c| c.is_some_and(|c| c.folder_id.is_none()),
        cx,
    )
    .await;
    pass
}
