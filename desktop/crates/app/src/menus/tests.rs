use super::*;

/// Whether the menu bar as last installed offers Export Chat for another
/// user's chat.
pub(crate) fn installed_read_only_export(cx: &App) -> Option<bool> {
    let installed = cx.try_global::<MenuSnapshot>()?.state.as_ref()?;
    Some(installed.read_only_export)
}

fn titles(menu: &Menu) -> Vec<String> {
    menu.items
        .iter()
        .map(|i| match i {
            MenuItem::Separator => "—".to_string(),
            MenuItem::Action { name, .. } => name.to_string(),
            MenuItem::Submenu(m) => format!("{} ▸", m.name),
            MenuItem::SystemMenu(m) => format!("{} ▸", m.name),
        })
        .collect()
}

fn menu<'a>(menus: &'a [Menu], name: &str) -> &'a Menu {
    menus.iter().find(|m| m.name.as_ref() == name).unwrap()
}

fn submenu<'a>(menu: &'a Menu, name: &str) -> &'a Menu {
    menu.items
        .iter()
        .find_map(|i| match i {
            MenuItem::Submenu(m) if m.name.as_ref() == name => Some(m),
            _ => None,
        })
        .unwrap()
}

fn disabled(menu: &Menu, name: &str) -> bool {
    menu.items
        .iter()
        .find_map(|i| match i {
            MenuItem::Action {
                name: n, disabled, ..
            } if n.as_ref() == name => Some(*disabled),
            _ => None,
        })
        .unwrap_or_else(|| panic!("no {name}"))
}

/// What does the same from every window, as the app itself takes it. One that only the
/// main window can do doesn't belong here: that window takes it, and it is greyed in
/// the others.
const FROM_ANYWHERE: [&str; 20] = [
    "About",
    "CheckForUpdates",
    "OpenSettings",
    "OpenAdminPanel",
    "Hide",
    "HideOthers",
    "ShowAll",
    "Quit",
    // These bring the main window forward.
    "NewChat",
    "NewTemporaryChat",
    "NewNote",
    "OpenPalette",
    "CloseWindow",
    "ToggleFullScreen",
    "Minimize",
    "Zoom",
    "ToggleQuickAsk",
    "BringAllToFront",
    "OpenHelp",
    "ShowShortcuts",
];

/// What the menu bar offers beside those with `window` in front, all it can hold shown.
/// Not Edit's own items, which are the field's.
pub(crate) fn offered_in(
    window: gpui_kit::AnyWindowHandle,
    cx: &mut gpui_kit::TestAppContext,
) -> Vec<String> {
    cx.update(|cx| {
        crate::register_actions(cx);
        let _ = window.update(cx, |_, window, _| window.activate_window());
    });
    cx.run_until_parked();
    let state = MenuState {
        areas: vec![Area::Hermes, Area::Notes],
        admin_panel: true,
        dictation: true,
        side_pane: Some(SidePaneToggle::Nothing),
        hermes_context: true,
        hermes_checkpoints: true,
        compact: true,
        ..open_chat(Some("work"))
    };
    fn items(menu: Menu, all: &mut Vec<(String, Box<dyn gpui_kit::Action>)>) {
        for item in menu.items {
            match item {
                MenuItem::Action { name, action, .. } => all.push((name.to_string(), action)),
                MenuItem::Submenu(menu) => items(menu, all),
                MenuItem::Separator | MenuItem::SystemMenu(_) => {}
            }
        }
    }
    let mut all = vec![];
    for menu in build_menus(&L10n::new("en"), &state) {
        items(menu, &mut all);
    }
    cx.update(|cx| {
        all.retain(|(_, action)| {
            let name = action.name().rsplit("::").next().unwrap_or_default();
            let edits = ["Undo", "Redo", "Cut", "Copy", "Paste", "SelectAll"].contains(&name);
            !edits && !FROM_ANYWHERE.contains(&name) && cx.is_action_available(action.as_ref())
        })
    });
    all.into_iter().map(|(title, _)| title).collect()
}

/// View holds Hermes's list filters, ticked as they are, while Hermes
/// is set up; nothing of them otherwise.
#[test]
fn view_offers_hermes_list_filters_while_hermes_is_set_up() {
    use crate::views::sidebar::HermesFilter;
    let l = L10n::new("en");
    let plain = build_menus(&l, &MenuState::default());
    assert!(
        !titles(menu(&plain, "View"))
            .iter()
            .any(|t| t.contains("Scheduled Runs"))
    );
    let hermes = build_menus(
        &l,
        &MenuState {
            hermes_filters: vec![
                (HermesFilter::Archived, true),
                (HermesFilter::ScheduledRuns, false),
            ],
            ..MenuState::default()
        },
    );
    let view = menu(&hermes, "View");
    let at = |name: &str| {
        view.items
            .iter()
            .find(|i| matches!(i, MenuItem::Action { name: n, .. } if n.as_ref() == name))
            .unwrap_or_else(|| panic!("no {name}: {:?}", titles(view)))
    };
    assert!(at("Show Archived Hermes Chats").is_checked());
    assert!(!at("Show Scheduled Runs").is_checked());
}

fn open_chat(folder: Option<&str>) -> MenuState {
    MenuState {
        chat: Some(ChatMenuState {
            pinned: true,
            archived: false,
            folder_id: folder.map(str::to_string),
            unread: false,
            // An Open WebUI chat's, as the core offers them.
            offered: conduit_protocol::ChatMenuAbilities {
                share: true,
                duplicate: false,
                r#move: true,
                mark_unread: true,
                generate_title: true,
                export: true,
                export_markdown_only: false,
                tags: true,
                delete: true,
            },
            branches: true,
        }),
        folders: vec![("f1".into(), "Garden".into()), ("f2".into(), "Work".into())],
        ..MenuState::default()
    }
}

/// A drawn menu's rows, as `titles` writes the Mac's (submenus with
/// their rows, greyed rows marked).
fn drawn(items: &[ChromeMenuItem]) -> Vec<String> {
    items
        .iter()
        .map(|i| match i {
            ChromeMenuItem::Action {
                label, disabled, ..
            } => format!("{label}{}", if *disabled { " (off)" } else { "" }),
            ChromeMenuItem::Submenu { label, items, .. } => {
                format!("{label} ▸ [{}]", drawn(items).join(", "))
            }
            ChromeMenuItem::Separator => "—".into(),
            ChromeMenuItem::Zoom(row) => format!(
                "[{} | {} | {}]",
                row.out.label, row.level, row.zoom_in.label
            ),
        })
        .collect()
}

/// The Mac's `name` menu for `state`, its rows as ☰ draws them.
fn mac_drawn(l: &L10n, state: &MenuState, name: &str) -> Vec<String> {
    let menu = build_menus(l, state)
        .into_iter()
        .find(|m| m.name.as_ref() == name)
        .unwrap();
    drawn(&conduit_components::chrome::menu::from_gpui(menu.items))
}

#[test]
fn windows_main_menu_holds_file_then_the_menus_as_submenus() {
    let l = L10n::new("en");
    let state = open_chat(None);
    let rows = drawn(&primary_menu(&l, &state, ChromeStyle::Windows, 100));
    let sub = |name: &str| format!("{name} ▸ [{}]", mac_drawn(&l, &state, name).join(", "));
    let mut expected = mac_drawn(&l, &state, "File");
    expected.extend([
        "—".to_string(),
        sub("Edit"),
        sub("View"),
        sub("Go"),
        sub("Chat"),
        "—".into(),
        "Quick Ask".into(),
        "Settings…".into(),
        "Help ▸ [Conduit Help, Keyboard Shortcuts, —, Check for Updates…, About Conduit]".into(),
        "—".into(),
        "Exit".into(),
    ]);
    assert_eq!(rows, expected);
    // File's own items lead it, as the design pass mocked.
    assert_eq!(
        rows[..4],
        [
            "New Chat",
            "New Temporary Chat",
            "New Folder",
            "New Channel…"
        ]
    );
}

#[test]
fn windows_main_menu_takes_notes_format_menu_after_edit() {
    let l = L10n::new("en");
    let state = MenuState {
        areas: vec![Area::Chats, Area::Notes],
        ..MenuState::default()
    };
    let rows = drawn(&primary_menu(&l, &state, ChromeStyle::Windows, 100));
    assert_eq!(rows[2], "New Note");
    let edit = rows.iter().position(|r| r.starts_with("Edit ▸")).unwrap();
    assert!(rows[edit + 1].starts_with("Format ▸"), "{rows:?}");
}

#[test]
fn gnome_primary_menu_has_the_new_items_a_zoom_row_and_the_app_items() {
    let l = L10n::new("en");
    let state = MenuState {
        areas: vec![Area::Chats, Area::Hermes],
        ..MenuState::default()
    };
    let rows = drawn(&primary_menu(&l, &state, ChromeStyle::Gnome, 115));
    assert_eq!(
        rows,
        [
            // No New Chat: the sidebar's first row is it.
            "New Temporary Chat",
            "New Folder",
            "New Channel…",
            "New Room…",
            "—",
            "[Zoom Out | 115% | Zoom In]",
            "—",
            "Preferences",
            "Keyboard Shortcuts",
            "Help",
            "About Conduit",
        ]
    );
}

/// Admin Panel… follows Settings… for an admin of the account in use,
/// in the Mac's app menu and in ☰ on Windows and GNOME; nobody else
/// sees it at all.
#[test]
fn admin_panel_is_offered_only_to_an_admin_after_settings() {
    let l = L10n::new("en");
    let admin = MenuState {
        admin_panel: true,
        ..MenuState::default()
    };
    let member = MenuState::default();
    let app = |state: &MenuState| titles(menu(&build_menus(&l, state), "Conduit"));
    let settings = app(&admin).iter().position(|t| t == "Settings…").unwrap();
    assert_eq!(app(&admin)[settings + 1], "Admin Panel…");
    assert!(!app(&member).iter().any(|t| t == "Admin Panel…"));
    for style in [ChromeStyle::Windows, ChromeStyle::Gnome] {
        let rows = drawn(&primary_menu(&l, &admin, style, 100));
        let at = rows
            .iter()
            .position(|r| r == "Settings…" || r == "Preferences")
            .unwrap();
        assert_eq!(rows[at + 1], "Admin Panel…", "{style:?}");
        let rows = drawn(&primary_menu(&l, &member, style, 100));
        assert!(!rows.iter().any(|r| r == "Admin Panel…"), "{style:?}");
    }
}

/// ☰'s own words come from the catalogs, in each platform's terms.
#[test]
fn the_main_menus_own_words_are_the_platforms_in_each_language() {
    let l = L10n::new("de");
    let state = MenuState::default();
    let windows = drawn(&primary_menu(&l, &state, ChromeStyle::Windows, 100));
    assert_eq!(windows.last().map(String::as_str), Some("Beenden"));
    let gnome = drawn(&primary_menu(&l, &state, ChromeStyle::Gnome, 100));
    assert!(gnome.iter().any(|r| r == "Einstellungen"), "{gnome:?}");
}

#[test]
fn gnome_zoom_row_follows_the_text_size_bounds() {
    let l = L10n::new("en");
    let at = |zoom: ZoomState| {
        let items = primary_menu(
            &l,
            &MenuState {
                zoom,
                ..MenuState::default()
            },
            ChromeStyle::Gnome,
            100,
        );
        items
            .into_iter()
            .find_map(|i| match i {
                ChromeMenuItem::Zoom(row) => {
                    Some([row.out.disabled, row.reset.disabled, row.zoom_in.disabled])
                }
                _ => None,
            })
            .unwrap()
    };
    assert_eq!(at(ZoomState::default()), [false, true, false]);
    assert_eq!(
        at(ZoomState {
            can_zoom_in: false,
            can_zoom_out: true,
            can_reset: true,
        }),
        [false, false, true]
    );
}

/// Chat › Read Aloud follows the main window showing a chat, not the
/// chat commands: a read-only chat, a temporary one and a Hermes
/// session's are read too, as their answers' own Read Aloud does.
#[test]
fn read_aloud_follows_a_shown_chat_not_the_chat_commands() {
    let l = L10n::new("en");
    // A read-only chat: no chat commands, still read aloud.
    let read_only = build_menus(
        &l,
        &MenuState {
            read_aloud: true,
            ..MenuState::default()
        },
    );
    assert!(!disabled(menu(&read_only, "Chat"), "Read Aloud"));
    // No chat shown: nothing to read.
    let none = build_menus(&l, &MenuState::default());
    assert!(disabled(menu(&none, "Chat"), "Read Aloud"));
}

/// Chat › Ask Conduit follows a shown chat with a composer, not the
/// chat commands: a temporary chat and a Hermes session's take it, as
/// their answers' own Ask Conduit does, with no chat commands.
#[test]
fn ask_conduit_follows_a_chat_with_a_composer_not_the_chat_commands() {
    let l = L10n::new("en");
    let temporary = build_menus(
        &l,
        &MenuState {
            ask_conduit: true,
            ..MenuState::default()
        },
    );
    assert!(!disabled(menu(&temporary, "Chat"), "Ask Conduit"));
    assert!(disabled(menu(&temporary, "Chat"), "Rename…"));
    let no_composer = build_menus(&l, &open_chat(None));
    assert!(disabled(menu(&no_composer, "Chat"), "Ask Conduit"));
}

#[test]
fn go_lists_back_forward_and_the_shown_sections_in_order() {
    let l = L10n::new("en");
    let none = build_menus(&l, &MenuState::default());
    // Moving focus between the window's areas is always there: the
    // keyboard's way out of the terminal, whose Tab is the shell's.
    let focus = ["Move Focus to Next Area", "Move Focus to Previous Area"];
    assert_eq!(
        titles(menu(&none, "Go")),
        ["Back", "Forward", "—", focus[0], focus[1]]
    );
    assert!(disabled(menu(&none, "Go"), "Back"));
    let state = MenuState {
        areas: vec![Area::Chats, Area::Notes, Area::Channels, Area::Calendar],
        can_go_back: true,
        ..MenuState::default()
    };
    let menus = build_menus(&l, &state);
    let go = menu(&menus, "Go");
    // 0.2.0's order, the top rows' destinations among the sections.
    assert_eq!(
        titles(go),
        [
            "Back", "Forward", "—", "Chats", "Notes", "Channels", "Calendar", "—", focus[0],
            focus[1]
        ]
    );
    assert!(!disabled(go, "Back"));
    assert!(disabled(go, "Forward"));
    // Every area is listed, also one more than there are keys: a later one after
    // those that had theirs.
    let all = build_menus(
        &l,
        &MenuState {
            areas: crate::stores::areas::go_order(Area::ALL.to_vec()),
            ..MenuState::default()
        },
    );
    let listed = titles(menu(&all, "Go"));
    let listed = &listed[3..listed.len() - 3];
    assert_eq!(listed.len(), Area::ALL.len(), "{listed:?}");
    assert_eq!(listed[3], "Terminal");
    assert_eq!(listed[8], "Artifacts");
    // Between View and Chat, as Finder's sits after View.
    let names: Vec<String> = menus.iter().map(|m| m.name.to_string()).collect();
    let at = |n: &str| names.iter().position(|m| m == n).unwrap();
    assert_eq!(at("Go"), at("View") + 1);
    assert_eq!(at("Chat"), at("Go") + 1);
}

#[test]
fn view_names_what_the_sidebar_toggle_will_do() {
    let l = L10n::new("en");
    let shown = build_menus(&l, &MenuState::default());
    assert_eq!(titles(menu(&shown, "View"))[0], "Hide Sidebar");
    assert_eq!(
        titles(menu(&shown, "View")).last().map(String::as_str),
        Some("Enter Full Screen")
    );
    let hidden = build_menus(
        &l,
        &MenuState {
            sidebar_visible: false,
            full_screen: true,
            ..MenuState::default()
        },
    );
    assert_eq!(titles(menu(&hidden, "View"))[0], "Show Sidebar");
    assert_eq!(
        titles(menu(&hidden, "View")).last().map(String::as_str),
        Some("Exit Full Screen")
    );
}

/// View › Show or Hide Side Pane, after the sidebar's, only where the
/// side pane is offered.
#[test]
fn view_offers_the_side_pane_only_where_it_is_offered() {
    let l = L10n::new("en");
    let view = |side_pane| {
        let menus = build_menus(
            &l,
            &MenuState {
                side_pane,
                ..MenuState::default()
            },
        );
        titles(menu(&menus, "View"))
    };
    use SidePaneToggle as T;
    for (toggle, title) in [
        (T::Chats { open: false }, "Show Side Pane"),
        (T::Chats { open: true }, "Hide Side Pane"),
        (T::Page, "Hide Side Pane"),
        (T::Nothing, "Show Side Pane"),
    ] {
        assert_eq!(view(Some(toggle))[1], title, "{toggle:?}");
    }
    assert!(!view(None).iter().any(|t| t.contains("Side Pane")));
}

#[test]
fn every_bound_command_has_a_menu_item() {
    let l = L10n::new("en");
    let menus = build_menus(&l, &open_chat(None));
    assert_eq!(
        titles(menu(&menus, "File")),
        [
            "New Chat",
            "New Temporary Chat",
            "New Folder",
            "New Channel…",
            "—",
            "Close Window"
        ]
    );
    // An account that may not have them, with no model that may.
    let none = build_menus(
        &l,
        &MenuState {
            no_temporary: true,
            areas: vec![Area::Notes],
            ..MenuState::default()
        },
    );
    assert_eq!(
        titles(menu(&none, "File"))[..3],
        ["New Chat", "New Note", "New Folder"]
    );
    assert_eq!(
        titles(menu(&menus, "View")),
        [
            "Hide Sidebar",
            "—",
            "Search Chats and Commands…",
            "—",
            "Actual Size",
            "Zoom In",
            "Zoom Out",
            "—",
            "Enter Full Screen"
        ]
    );
    assert_eq!(
        titles(submenu(menu(&menus, "Edit"), "Find")),
        ["Find…", "Find Next", "Find Previous", "—", "Search Chats"]
    );
    let chat = titles(menu(&menus, "Chat"));
    for item in [
        "Choose a Model…",
        "Go to Message Field",
        "Regenerate",
        "Stop Generating",
        "Share Chat…",
    ] {
        assert!(chat.iter().any(|t| t == item), "{item} in {chat:?}");
    }
}

#[test]
fn notes_add_new_note_and_a_format_menu() {
    let l = L10n::new("en");
    let state = MenuState {
        areas: vec![Area::Chats, Area::Notes],
        ..MenuState::default()
    };
    let menus = build_menus(&l, &state);
    assert_eq!(
        titles(menu(&menus, "File"))[..4],
        ["New Chat", "New Temporary Chat", "New Note", "New Folder"]
    );
    let names: Vec<String> = menus.iter().map(|m| m.name.to_string()).collect();
    let edit = names.iter().position(|n| n == "Edit").unwrap();
    assert_eq!(names[edit + 1], "Format");
    let format = titles(menu(&menus, "Format"));
    for item in [
        "Title",
        "Bold",
        "Add Link…",
        "Checklist",
        "Mark as Checked",
        "Code Block",
    ] {
        assert!(format.iter().any(|t| t == item), "{item} in {format:?}");
    }
    // Without notes, neither.
    let none = build_menus(&l, &MenuState::default());
    assert!(none.iter().all(|m| m.name.as_ref() != "Format"));
}

#[test]
fn the_chat_menu_follows_the_open_chat() {
    let l = L10n::new("en");
    let none = build_menus(&l, &MenuState::default());
    let chat_menu = menu(&none, "Chat");
    // Every item that changes the chat is off without one, and the
    // settings sheets while there is nothing to show in them.
    for name in [
        "Rename…",
        "Delete…",
        "Regenerate",
        "Share Chat…",
        "Pin",
        "Ask Conduit",
        "Chat Settings…",
        "Tool Settings…",
        "Mark as Unread",
        "Generate Title",
        "Show Branches…",
        "Save Chat",
    ] {
        assert!(disabled(chat_menu, name), "{name}");
    }
    // A stored chat: nothing to save.
    assert!(disabled(
        menu(&build_menus(&l, &open_chat(None)), "Chat"),
        "Save Chat"
    ));
    let offered = build_menus(
        &l,
        &MenuState {
            chat_settings: true,
            tool_settings: true,
            save_chat: true,
            ..open_chat(None)
        },
    );
    assert!(!disabled(menu(&offered, "Chat"), "Chat Settings…"));
    assert!(!disabled(menu(&offered, "Chat"), "Tool Settings…"));
    assert!(!disabled(menu(&offered, "Chat"), "Save Chat"));
    // Export, as Move to, is told to AppKit too: off without a chat
    // the server holds.
    assert!(export_disabled(&MenuState::default()));
    assert!(!export_disabled(&open_chat(None)));
    // Move to too (AppKit is told again after the bar is installed,
    // since it enables any item holding a submenu).
    assert!(move_to_disabled(&MenuState::default()));
    assert!(submenu(chat_menu, "Move to").disabled);
    assert!(!move_to_disabled(&open_chat(None)));
    let no_folders = MenuState {
        folders: vec![],
        ..open_chat(None)
    };
    assert!(move_to_disabled(&no_folders));
    // Previous and Next Chat work from a new chat too (the first or
    // the last chat).
    assert!(!disabled(chat_menu, "Next Chat"));
    assert!(!disabled(chat_menu, "Previous Chat"));
    let filed = build_menus(&l, &open_chat(Some("f1")));
    let items = titles(menu(&filed, "Chat"));
    assert_eq!(
        items,
        [
            "Unpin",
            "Mark as Unread",
            "Rename…",
            "Generate Title",
            "Share Chat…",
            "Export Chat ▸",
            "Move to ▸",
            "Remove from Folder",
            "Archive",
            "—",
            "Chat Settings…",
            "Tool Settings…",
            "Show Branches…",
            "Save Chat",
            "—",
            "Delete…",
            "—",
            "Previous Chat",
            "Next Chat",
            "—",
            "Choose a Model…",
            "Go to Message Field",
            "Expand Editor",
            "Start Dictation",
            "Ask Conduit",
            "—",
            "Regenerate",
            "Stop Generating",
            "—",
            "Read Aloud",
            "Stop Speaking",
            "Start Voice Call",
            "—",
            "Copy Last Answer",
            "Copy Last Code Block"
        ]
    );
    // While dictating, the same item stops it.
    let dictating = build_menus(
        &l,
        &MenuState {
            dictating: true,
            ..open_chat(None)
        },
    );
    assert!(titles(menu(&dictating, "Chat")).contains(&"Stop Dictation".to_string()));
    // A call on: the same item ends it.
    let calling = build_menus(
        &l,
        &MenuState {
            in_call: true,
            ..open_chat(None)
        },
    );
    assert!(titles(menu(&calling, "Chat")).contains(&"End Voice Call".to_string()));
    assert!(titles(menu(&dictating, "Chat")).contains(&"Start Voice Call".to_string()));
    // Start Voice Call as the composer's call button: only when the core
    // admits a call; End Voice Call always.
    assert!(disabled(menu(&dictating, "Chat"), "Start Voice Call"));
    let ready = build_menus(
        &l,
        &MenuState {
            call_ready: true,
            ..open_chat(None)
        },
    );
    assert!(!disabled(menu(&ready, "Chat"), "Start Voice Call"));
    assert!(!disabled(menu(&calling, "Chat"), "End Voice Call"));
    let move_to = submenu(menu(&filed, "Chat"), "Move to");
    assert_eq!(titles(move_to), ["Garden", "Work"]);
    assert!(move_to.items[0].is_checked());
    assert!(!move_to.items[1].is_checked());
    // Not in a folder: nothing to remove it from.
    let loose = build_menus(&l, &open_chat(None));
    assert!(
        !titles(menu(&loose, "Chat"))
            .iter()
            .any(|t| t == "Remove from Folder")
    );
    // Without a server to hold the link, Share Chat is off.
    let mut local = open_chat(None);
    local.chat.as_mut().unwrap().offered.share = false;
    assert!(disabled(
        menu(&build_menus(&l, &local), "Chat"),
        "Share Chat…"
    ));
    // A Hermes session with a context window: Context & Usage… before
    // Delete…, as an ordinary chat's sheets are.
    let hermes = build_menus(
        &l,
        &MenuState {
            hermes: Some(conduit_protocol::HermesSessionDto {
                id: "s1".into(),
                chat_id: "local:hermes_s1".into(),
                title: "Pond plants".into(),
                preview: None,
                list_title: None,
                updated_at_ms: None,
                pinned: false,
                archived: false,
                hidden: false,
                source: None,
                running: false,
                unread: None,
                connection: None,
            }),
            hermes_context: true,
            ..MenuState::default()
        },
    );
    let items = titles(menu(&hermes, "Chat"));
    let context = items.iter().position(|t| t == "Context & Usage…");
    let delete = items.iter().position(|t| t == "Delete…");
    assert!(
        context.is_some_and(|c| delete.is_some_and(|d| c < d)),
        "{items:?}"
    );
    assert!(!disabled(menu(&hermes, "Chat"), "Context & Usage…"));
}

#[test]
fn a_hermes_sessions_chat_menu_has_its_commands_and_context_before_delete() {
    let l = L10n::new("en");
    let session: conduit_protocol::HermesSessionDto = serde_json::from_value(
        serde_json::json!({"id": "s1", "chatId": "local:hermes_s1", "title": "Tide tables"}),
    )
    .expect("a session");
    let state = MenuState {
        hermes: Some(session),
        hermes_context: true,
        ..open_chat(None)
    };
    let items = titles(menu(&build_menus(&l, &state), "Chat"));
    let head: Vec<&str> = items
        .iter()
        .take_while(|t| *t != "Previous Chat")
        .map(String::as_str)
        .collect();
    assert_eq!(
        head,
        [
            "Pin",
            "Rename…",
            "Fork",
            "Archive",
            "Hide",
            "—",
            "Context & Usage…",
            "—",
            "Delete…",
            "—"
        ]
    );
    // Without a context window to read, Delete… stands alone.
    let state = MenuState {
        hermes_context: false,
        ..state
    };
    let items = titles(menu(&build_menus(&l, &state), "Chat"));
    assert!(!items.iter().any(|t| t == "Context & Usage…"));
}

#[test]
fn a_gateways_session_adds_read_state_export_and_checkpoints() {
    let l = L10n::new("en");
    let session: conduit_protocol::HermesSessionDto = serde_json::from_value(serde_json::json!({
        "id": "s1",
        "chatId": "local:hermes_s1",
        "title": "Tide tables",
        "unread": true,
    }))
    .expect("a session");
    let state = MenuState {
        hermes: Some(session),
        hermes_context: true,
        hermes_checkpoints: true,
        hermes_gateway: true,
        ..open_chat(None)
    };
    let items = titles(menu(&build_menus(&l, &state), "Chat"));
    let head: Vec<&str> = items
        .iter()
        .take_while(|t| *t != "Previous Chat")
        .map(String::as_str)
        .collect();
    assert_eq!(
        head,
        [
            "Pin",
            "Mark as Read",
            "Rename…",
            "Export Chat…",
            "Fork",
            "Archive",
            "Hide",
            "—",
            "Context & Usage…",
            "Checkpoints…",
            "—",
            "Delete…",
            "—"
        ]
    );
}

#[test]
fn duplicate_is_offered_only_as_the_core_says() {
    let l = L10n::new("en");
    let none = titles(menu(&build_menus(&l, &open_chat(None)), "Chat"));
    assert!(!none.iter().any(|t| t == "Duplicate Chat"));
    let mut lc = open_chat(None);
    if let Some(chat) = lc.chat.as_mut() {
        // As the core offers them (a LibreChat chat, or an Open WebUI
        // one the account may clone).
        chat.offered = conduit_protocol::ChatMenuAbilities {
            share: true,
            duplicate: true,
            ..Default::default()
        };
    }
    lc.folders.clear();
    let names = titles(menu(&build_menus(&l, &lc), "Chat"));
    let at = |t: &str| names.iter().position(|n| n == t);
    // After Rename…, before Share Chat…, as on the phone.
    assert!(at("Duplicate Chat").is_some());
    assert!(at("Rename…") < at("Duplicate Chat"));
    assert!(at("Duplicate Chat") < at("Share Chat…"));
}

/// A backup is Open WebUI's alone: the other chats' Export Chat has the
/// transcripts only, another user's chat too, and an Open WebUI chat opened
/// after them has it again.
#[test]
fn export_chat_has_a_backup_only_where_one_can_be_made() {
    let l = L10n::new("en");
    let exports = |state: &MenuState| {
        let menus = build_menus(&l, state);
        titles(submenu(menu(&menus, "Chat"), &l.chat_export_action()))
    };
    let owui = open_chat(None);
    let mut direct = open_chat(None);
    if let Some(chat) = direct.chat.as_mut() {
        chat.offered.export_markdown_only = true;
    }
    let shared = |read_only_transcripts| MenuState {
        read_only_export: true,
        read_only_transcripts,
        ..MenuState::default()
    };
    let all = ExportKind::ALL.map(|kind| kind.label(&l));
    for (state, expected) in [
        (&owui, &all[..]),
        (&direct, &all[1..]),
        (&shared(true), &all[1..]),
        (&shared(false), &all[..]),
        (&owui, &all[..]),
    ] {
        assert_eq!(exports(state), expected);
    }
    assert!(owui != direct, "the menus would not be built again");
}

#[test]
fn chat_commands_keep_one_order() {
    // The order is total and every command has a place in it.
    let ranks: Vec<usize> = CHAT_COMMAND_ORDER.iter().map(|s| s.rank()).collect();
    assert_eq!(ranks, (0..CHAT_COMMAND_ORDER.len()).collect::<Vec<_>>());
    for command in [
        ChatCommand::Pin,
        ChatCommand::Unpin,
        ChatCommand::Rename,
        ChatCommand::Duplicate,
        ChatCommand::MarkUnread,
        ChatCommand::MarkRead,
        ChatCommand::GenerateTitle,
        ChatCommand::Tags,
        ChatCommand::Export(crate::views::chat::export::ExportKind::Backup),
        ChatCommand::Share,
        ChatCommand::MoveTo("f".into()),
        ChatCommand::RemoveFromFolder,
        ChatCommand::Archive,
        ChatCommand::Unarchive,
        ChatCommand::Select,
        ChatCommand::Delete,
    ] {
        assert!(ChatCommandSlot::of(&command).rank() < CHAT_COMMAND_ORDER.len());
    }
    // The menu bar's chat commands come in that order (a subset of it).
    let l = L10n::new("en");
    let filed = build_menus(&l, &open_chat(Some("f1")));
    let names = titles(menu(&filed, "Chat"));
    let slot = |t: &str| match t {
        "Pin" | "Unpin" => Some(ChatCommandSlot::Pin),
        "Mark as Unread" | "Mark as Read" => Some(ChatCommandSlot::MarkUnread),
        "Rename…" => Some(ChatCommandSlot::Rename),
        "Duplicate Chat" => Some(ChatCommandSlot::Duplicate),
        "Generate Title" => Some(ChatCommandSlot::GenerateTitle),
        "Share Chat…" => Some(ChatCommandSlot::Share),
        "Export Chat ▸" => Some(ChatCommandSlot::Export),
        "Move to ▸" => Some(ChatCommandSlot::MoveTo),
        "Remove from Folder" => Some(ChatCommandSlot::RemoveFromFolder),
        "Archive" | "Unarchive" => Some(ChatCommandSlot::Archive),
        "Delete…" => Some(ChatCommandSlot::Delete),
        _ => None,
    };
    let order: Vec<usize> = names
        .iter()
        .filter_map(|t| slot(t))
        .map(|s| s.rank())
        .collect();
    assert_eq!(order.len(), 10);
    assert!(order.windows(2).all(|w| w[0] < w[1]), "{names:?}");
}

#[test]
fn menus_end_in_an_ellipsis_only_when_they_ask_for_more() {
    let l = L10n::new("en");
    let menus = build_menus(&l, &open_chat(None));
    let find = titles(submenu(menu(&menus, "Edit"), "Find"));
    assert_eq!(find[0], "Find…");
    let help = titles(menu(&menus, "Help"));
    assert_eq!(help[1], "Keyboard Shortcuts");
    // No item uses three dots for an ellipsis.
    for m in &menus {
        for t in titles(m) {
            assert!(!t.contains("..."), "{t}");
        }
    }
}

#[test]
fn zoom_steps_a_point_within_the_text_size_bounds() {
    let mut a = Appearance::default();
    let start = a.effective_text_size();
    assert_eq!(
        ZoomState::of(&a),
        ZoomState {
            can_zoom_in: true,
            can_zoom_out: true,
            can_reset: false
        }
    );
    assert!(zoom(&mut a, ZoomStep::In));
    assert_eq!(a.effective_text_size(), start + 1.);
    assert!(ZoomState::of(&a).can_reset);
    assert!(zoom(&mut a, ZoomStep::Out));
    assert!(zoom(&mut a, ZoomStep::Out));
    assert_eq!(a.effective_text_size(), start - 1.);
    // Actual Size follows the density again.
    assert!(zoom(&mut a, ZoomStep::Actual));
    assert_eq!(a.text_size, None);
    assert!(!zoom(&mut a, ZoomStep::Actual), "already actual");
    // It stops at the bounds, and the menu greys the item out there.
    for _ in 0..40 {
        zoom(&mut a, ZoomStep::In);
    }
    assert_eq!(a.effective_text_size(), TEXT_SIZE_MAX);
    assert!(!zoom(&mut a, ZoomStep::In));
    assert!(!ZoomState::of(&a).can_zoom_in);
    for _ in 0..40 {
        zoom(&mut a, ZoomStep::Out);
    }
    assert_eq!(a.effective_text_size(), TEXT_SIZE_MIN);
    assert!(!ZoomState::of(&a).can_zoom_out);
    let l = L10n::new("en");
    let menus = build_menus(
        &l,
        &MenuState {
            zoom: ZoomState::of(&a),
            ..MenuState::default()
        },
    );
    let view = menu(&menus, "View");
    assert!(disabled(view, "Zoom Out"));
    assert!(!disabled(view, "Zoom In"));
    assert!(!disabled(view, "Actual Size"));
}

#[cfg(target_os = "macos")]
#[gpui_kit::test]
fn find_and_zoom_chords_are_bound_as_macos_writes_them(cx: &mut gpui_kit::TestAppContext) {
    cx.update(|cx| {
        cx.set_global(L10n::new("en"));
        bind_keys(&Keymap::default(), cx);
        let first = |action: &dyn gpui_kit::Action| -> String {
            cx.key_bindings()
                .borrow()
                .bindings_for_action(action)
                .find(|b| b.predicate().is_none())
                .map(|b| {
                    b.keystrokes()
                        .iter()
                        .map(|k| k.unparse(gpui_kit::OperatingSystem::Mac))
                        .collect::<Vec<_>>()
                        .join(" ")
                })
                .unwrap_or_default()
        };
        assert_eq!(first(&FindInChat), "cmd-f");
        assert_eq!(first(&FindNext), "cmd-g");
        assert_eq!(first(&FindPrevious), "cmd-shift-g");
        assert_eq!(first(&FindChats), "alt-cmd-f");
        assert_eq!(first(&NewTemporaryChat), "cmd-shift-n");
        assert_eq!(first(&NextChat), "ctrl-tab");
        assert_eq!(first(&PreviousChat), "ctrl-shift-tab");
        assert_eq!(first(&RegenerateLastAnswer), "cmd-r");
        assert_eq!(first(&ActualSize), "cmd-0");
        assert_eq!(first(&ZoomIn), "cmd-+");
        assert_eq!(first(&ZoomOut), "cmd--");
        // The rebindable ones label their menu items too.
        assert_eq!(first(&OpenPalette), "cmd-k");
        assert_eq!(first(&FocusModelPicker), "cmd-shift-m");
        assert_eq!(first(&FocusComposer), "shift-escape");
    });
}

/// The Notes editor's keys off the Mac: the Format chords Settings ›
/// Keyboard lists, with Ctrl, and nothing on the Windows or Super key,
/// on Ctrl+Alt (AltGr) or twice.
#[test]
fn the_notes_editor_keys_off_the_mac() {
    use crate::keymap::{AreaKey as K, KeyOs, area_shortcuts_on, from_gpui_on};
    use crate::views::notes::editor as e;
    use gpui_kit::Action as _;
    for os in [KeyOs::Windows, KeyOs::Linux] {
        let bindings = e::bindings_on(os);
        let mut seen = std::collections::HashSet::new();
        for b in &bindings {
            let ks = b.keystrokes()[0].inner();
            assert!(!ks.modifiers.platform, "{os:?}: {ks:?}");
            assert!(
                !(ks.modifiers.control && ks.modifiers.alt),
                "{os:?}: {ks:?} is AltGr's"
            );
            assert!(seen.insert(ks.clone()), "{os:?}: {ks:?} twice");
        }
        let action_for = |stroke: &KeyStroke| -> Option<&'static str> {
            bindings
                .iter()
                .find(|b| from_gpui_on(b.keystrokes()[0].inner(), os).as_ref() == Some(stroke))
                .map(|b| b.action().name())
        };
        for (key, stroke) in area_shortcuts_on(os) {
            let action: &dyn gpui_kit::Action = match key {
                K::Title => &e::Title,
                K::Heading => &e::Heading,
                K::Subheading => &e::Subheading,
                K::Body => &e::Body,
                K::Bold => &e::ToggleBold,
                K::Italic => &e::ToggleItalic,
                K::Strikethrough => &e::ToggleStrike,
                K::Code => &e::ToggleCode,
                K::Link => &e::AddLink,
                K::BulletedList => &e::BulletList,
                K::NumberedList => &e::NumberedList,
                K::Checklist => &e::Checklist,
                K::MarkChecked => &e::ToggleChecked,
                K::Quote => &e::QuoteBlock,
                K::CodeBlock => &e::CodeBlock,
                _ => continue,
            };
            assert_eq!(action_for(&stroke), Some(action.name()), "{os:?}: {key:?}");
        }
        // Windows' and Linux's text keys: Home and End for the line,
        // Ctrl with an arrow for a word; the Mac's Emacs keys are not
        // there to take Ctrl+A (Select All) and Ctrl+E (Code).
        let ks = |s: &'static str| gpui_kit::Keystroke::parse(s).unwrap();
        let name = |s: &'static str| {
            bindings
                .iter()
                .find(|b| b.keystrokes()[0].inner() == &ks(s))
                .map(|b| b.action().name())
        };
        assert_eq!(name("home"), Some(e::MoveLineStart.name()));
        assert_eq!(name("ctrl-end"), Some(e::MoveDocEnd.name()));
        assert_eq!(name("ctrl-left"), Some(e::MoveWordLeft.name()));
        assert_eq!(name("ctrl-a"), Some(e::SelectAll.name()));
        assert_eq!(name("ctrl-e"), Some(e::ToggleCode.name()));
        assert_eq!(name("ctrl-y"), Some(e::Redo.name()));
        let list = crate::views::notes::list::bindings_on(os);
        assert!(
            list.iter()
                .any(|b| b.keystrokes()[0].inner() == &ks("delete"))
        );
    }
}

/// Off the Mac a terminal's console gives Ctrl and a letter to the
/// shell, whatever the app binds them to elsewhere (Regenerate's
/// Ctrl+R is the shell's history search there), and takes its Copy,
/// Paste, Select All and Find with Shift.
#[gpui_kit::test]
fn off_the_mac_the_console_leaves_ctrl_letters_to_the_shell(cx: &mut gpui_kit::TestAppContext) {
    use gpui_kit::Action as _;
    use gpui_kit::component::input::{Copy, Paste};
    cx.update(|cx| {
        cx.set_global(L10n::new("en"));
        bind_keys(&Keymap::default(), cx);
        // Off the Mac the table binds Regenerate as Ctrl+R everywhere.
        cx.bind_keys([KeyBinding::new("ctrl-r", RegenerateLastAnswer, None)]);
        bind_console_keys(crate::keymap::KeyOs::Linux, &Keymap::default(), None, cx);
        let winner = |stroke: &'static str, stack: &[&str]| -> Option<&'static str> {
            let input = [gpui_kit::Keystroke::parse(stroke).unwrap()];
            let contexts: Vec<gpui_kit::KeyContext> = stack
                .iter()
                .map(|c| gpui_kit::KeyContext::parse(c).unwrap())
                .collect();
            let (bindings, _) = cx
                .key_bindings()
                .borrow()
                .bindings_for_input(&input, &contexts);
            bindings.first().map(|b| b.action().name())
        };
        let console = ["Window", crate::views::terminal::console::CONSOLE_CONTEXT];
        assert_eq!(
            winner("ctrl-r", &["Window"]),
            Some(RegenerateLastAnswer.name())
        );
        assert_eq!(winner("ctrl-r", &console), None, "the shell's");
        assert_eq!(winner("ctrl-shift-c", &console), Some(Copy.name()));
        assert_eq!(winner("ctrl-shift-v", &console), Some(Paste.name()));
        assert_eq!(winner("ctrl-shift-f", &console), Some(FindInChat.name()));
        assert_eq!(winner("ctrl-tab", &console), Some(NextChat.name()));
    });
}

/// Settings › Keyboard's Notes keys are the ones Notes binds, on every
/// OS.
#[gpui_kit::test]
fn the_notes_chords_settings_shows_are_bound(cx: &mut gpui_kit::TestAppContext) {
    use crate::keymap::AreaKey as K;
    use crate::views::notes::editor as e;
    cx.update(|cx| {
        cx.set_global(L10n::new("en"));
        bind_keys(&Keymap::default(), cx);
        for (key, stroke) in crate::keymap::area_shortcuts() {
            let action: Box<dyn gpui_kit::Action> = match key {
                K::NewNote => Box::new(crate::views::notes::NewNote),
                K::Title => Box::new(e::Title),
                K::Heading => Box::new(e::Heading),
                K::Subheading => Box::new(e::Subheading),
                K::Body => Box::new(e::Body),
                K::Bold => Box::new(e::ToggleBold),
                K::Italic => Box::new(e::ToggleItalic),
                K::Strikethrough => Box::new(e::ToggleStrike),
                K::Code => Box::new(e::ToggleCode),
                K::Link => Box::new(e::AddLink),
                K::BulletedList => Box::new(e::BulletList),
                K::NumberedList => Box::new(e::NumberedList),
                K::Checklist => Box::new(e::Checklist),
                K::MarkChecked => Box::new(e::ToggleChecked),
                K::Quote => Box::new(e::QuoteBlock),
                K::CodeBlock => Box::new(e::CodeBlock),
                K::TerminalFind => Box::new(FindInChat),
                K::TerminalClearScrollback => {
                    Box::new(crate::views::terminal::console::ClearScrollback)
                }
                // The Workspace editor, the Calendar, Scheduled Tasks,
                // a room's field, the scheduled agent sheet and a
                // terminal's PDF window take theirs in their own key
                // handlers; the console answers the Edit menu's Copy,
                // Paste and Select All.
                K::SaveWorkspaceItem
                | K::SavePdf
                | K::CalendarEarlier
                | K::CalendarLater
                | K::CalendarToday
                | K::DeleteCalendarItem
                | K::SaveCalendarEvent
                | K::DeleteScheduledTask
                | K::SaveScheduledTask
                | K::TerminalCopy
                | K::TerminalPaste
                | K::TerminalSelectAll
                | K::SendInRoom
                | K::SaveHermesJob
                // The sidebar's list takes it in its own key handler.
                | K::SwitchHistory => continue,
            };
            let bound = cx
                .key_bindings()
                .borrow()
                .bindings_for_action(action.as_ref())
                .any(|b| {
                    b.keystrokes().len() == 1
                        && crate::keymap::from_gpui(b.keystrokes()[0].inner()).as_ref()
                            == Some(&stroke)
                });
            assert!(bound, "{key:?} is not bound to {stroke:?}");
        }
    });
}

/// In Notes, ⌘N is New Note and the editor's ⌘K is Add Link, though
/// the shortcut table gives both chords to New Chat and the palette
/// everywhere else.
#[cfg(target_os = "macos")]
#[gpui_kit::test]
fn notes_keys_win_over_the_shortcut_table(cx: &mut gpui_kit::TestAppContext) {
    cx.update(|cx| {
        cx.set_global(L10n::new("en"));
        bind_keys(&Keymap::default(), cx);
        let winner = |stroke: &'static str, stack: &[&str]| -> &'static str {
            let input = [gpui_kit::Keystroke::parse(stroke).unwrap()];
            let contexts: Vec<gpui_kit::KeyContext> = stack
                .iter()
                .map(|c| gpui_kit::KeyContext::parse(c).unwrap())
                .collect();
            let (bindings, _) = cx
                .key_bindings()
                .borrow()
                .bindings_for_input(&input, &contexts);
            bindings.first().map_or("", |b| b.action().name())
        };
        use crate::views::notes::{editor, list, pane};
        use gpui_kit::Action as _;
        let new_note = crate::views::notes::NewNote.name();
        assert_eq!(
            winner("cmd-n", &["Window", list::NOTES_LIST_CONTEXT]),
            new_note
        );
        assert_eq!(
            winner("cmd-n", &["Window", pane::NOTE_PANE_CONTEXT]),
            new_note
        );
        assert_eq!(
            winner(
                "cmd-k",
                &["Window", pane::NOTE_PANE_CONTEXT, editor::EDITOR_CONTEXT]
            ),
            editor::AddLink.name()
        );
        // Elsewhere the table's own.
        assert_eq!(winner("cmd-n", &["Window"]), NewChat.name());
    });
}

fn contexts(stack: &[&str]) -> Vec<gpui_kit::KeyContext> {
    stack
        .iter()
        .map(|c| gpui_kit::KeyContext::parse(c).unwrap())
        .collect()
}

/// ☰ writes a chord beside a command only where the chord does that
/// command: New Chat's outside Notes and New Note's in it, as the Mac
/// binds them (C-3: ☰ wrote Ctrl+N beside both).
#[gpui_kit::test]
fn the_main_menu_writes_a_chord_only_where_it_does_that_command(cx: &mut gpui_kit::TestAppContext) {
    use crate::views::notes::{NewNote, editor, list, pane};
    cx.update(|cx| {
        cx.set_global(L10n::new("en"));
        bind_keys(&Keymap::default(), cx);
        let keymap = cx.key_bindings();
        let keymap = keymap.borrow();
        let chord = |action: &dyn gpui_kit::Action, stack: &[&str]| {
            shown_binding(&keymap, action, &contexts(stack))
                .and_then(|b| from_gpui(b.keystrokes().first()?.inner()))
        };
        let shows = |action: &dyn gpui_kit::Action, stack: &[&str]| chord(action, stack).is_some();
        let new_chat = Keymap::default().stroke(ShortcutAction::NewChat);
        let chat = ["Window"];
        let notes = ["Window", list::NOTES_LIST_CONTEXT];
        let note = ["Window", pane::NOTE_PANE_CONTEXT, editor::EDITOR_CONTEXT];
        assert_eq!(chord(&NewChat, &chat), Some(new_chat.clone()));
        assert!(!shows(&NewNote, &chat), "New Note wrote New Chat's chord");
        assert_eq!(chord(&NewNote, &notes), Some(new_chat));
        // There ⌘N makes a note; New Chat's other chord still works.
        assert_eq!(
            chord(&NewChat, &notes),
            Some(crate::keymap::new_chat_alias()),
            "in Notes the chord makes a note"
        );
        // The palette's chord is the editor's Add Link in a note.
        assert!(shows(&editor::AddLink, &note));
        assert!(!shows(&editor::AddLink, &chat));
        // A chord no other command takes stays beside its command.
        assert!(shows(&editor::ToggleStrike, &chat));
    });
}

/// ☰'s Edit › Copy is offered only where it would copy something: in a
/// text field, the terminal's console or a note, or with text selected
/// (C5: with nothing focused it was enabled and did nothing).
#[test]
fn copy_is_offered_only_where_it_would_copy_something() {
    use crate::views::notes::editor::EDITOR_CONTEXT;
    use crate::views::terminal::console::CONSOLE_CONTEXT;
    assert!(!copy_available(&contexts(&["Window"]), false));
    assert!(
        copy_available(&contexts(&["Window"]), true),
        "selected text"
    );
    assert!(copy_available(&contexts(&["Window", "Input"]), false));
    assert!(copy_available(
        &contexts(&["Window", CONSOLE_CONTEXT]),
        false
    ));
    assert!(copy_available(
        &contexts(&["Window", EDITOR_CONTEXT]),
        false
    ));
}

/// Settings › Keyboard's fixed chords are the ones bound (it shows
/// them, and refuses them to other commands), on every OS.
#[gpui_kit::test]
fn the_fixed_chords_settings_shows_are_bound(cx: &mut gpui_kit::TestAppContext) {
    cx.update(|cx| {
        cx.set_global(L10n::new("en"));
        bind_keys(&Keymap::default(), cx);
        for (command, stroke) in crate::keymap::fixed_shortcuts() {
            let action = fixed_action(command);
            let bound = cx
                .key_bindings()
                .borrow()
                .bindings_for_action(action.as_ref())
                .any(|b| {
                    b.keystrokes().len() == 1
                        && crate::keymap::from_gpui(b.keystrokes()[0].inner()).as_ref()
                            == Some(&stroke)
                });
            assert!(bound, "{command:?} is not bound to {stroke:?}");
        }
    });
}

#[test]
fn tooltips_learn_the_bound_chords() {
    let keymap = Keymap::default();
    let hints = shortcut_hints(&keymap, Some(&KeyStroke::new(" ").primary().shift()));
    if cfg!(target_os = "macos") {
        assert_eq!(hints.new_chat.as_deref(), Some("⌘N"));
        assert_eq!(hints.toggle_sidebar.as_deref(), Some("⌃⌘S"));
        assert_eq!(hints.settings.as_deref(), Some("⌘,"));
        // The sidebar's search field: ⌥⌘F, since ⌘F finds in the chat.
        assert_eq!(hints.find.as_deref(), Some("⌥⌘F"));
        assert_eq!(hints.quick_ask.as_deref(), Some("⇧⌘Space"));
        assert_eq!(hints.stop.as_deref(), Some("⎋"));
        // Every icon control whose command has a chord teaches it.
        assert_eq!(hints.temporary_chat.as_deref(), Some("⇧⌘N"));
        assert_eq!(hints.regenerate.as_deref(), Some("⌘R"));
        assert_eq!(hints.copy_last_reply.as_deref(), Some("⇧⌘C"));
        assert_eq!(hints.model_picker.as_deref(), Some("⇧⌘M"));
    }
    // A rebound shortcut is what the tooltip teaches.
    let mut k = Keymap::default();
    k.set(ShortcutAction::NewChat, KeyStroke::new("j").primary())
        .unwrap();
    assert_eq!(
        shortcut_hints(&k, None).new_chat.as_deref(),
        Some(describe(&KeyStroke::new("j").primary(), cfg!(target_os = "macos")).as_str())
    );
    assert!(shortcut_hints(&k, None).quick_ask.is_none());
}

/// Holds a drawn menu in a window, as the fallback menus are shown off the
/// Mac and Windows.
struct MenuHost(Option<gpui_kit::Entity<gpui_kit::component::menu::PopupMenu>>);

impl gpui_kit::Render for MenuHost {
    fn render(
        &mut self,
        _: &mut gpui_kit::Window,
        _: &mut gpui_kit::Context<Self>,
    ) -> impl gpui_kit::IntoElement {
        use gpui_kit::ParentElement;
        gpui_kit::div().children(self.0.clone())
    }
}

/// A drawn menu's own keys win while it has focus: Esc closes it, rather
/// than reaching Stop Generating (bound with no context, so as deep as any
/// focus, and bound after Kit's).
#[gpui_kit::test]
fn esc_closes_a_focused_drawn_menu(cx: &mut gpui_kit::TestAppContext) {
    use std::{cell::Cell, rc::Rc};
    cx.update(crate::views::test_globals);
    let stops = Rc::new(Cell::new(0));
    let seen = stops.clone();
    cx.update(|cx| {
        KitBindings::capture(cx);
        bind_keys(&Keymap::default(), cx);
        cx.on_action(move |_: &crate::actions::StopGenerating, _| seen.set(seen.get() + 1));
    });
    let (host, vcx) = cx.add_window_view(|_, _| MenuHost(None));
    let dismissed = Rc::new(Cell::new(false));
    let flag = dismissed.clone();
    host.update_in(vcx, |h, window, cx| {
        let menu = gpui_kit::component::menu::PopupMenu::build(window, cx, |m, _, _| {
            m.menu("New Chat", Box::new(crate::actions::NewChat))
        });
        cx.subscribe(&menu, move |_, _, _: &gpui_kit::DismissEvent, _| {
            flag.set(true)
        })
        .detach();
        let focus = gpui_kit::Focusable::focus_handle(menu.read(cx), cx);
        window.focus(&focus, cx);
        h.0 = Some(menu);
        cx.notify();
    });
    vcx.run_until_parked();
    vcx.simulate_keystrokes("escape");
    vcx.run_until_parked();
    assert!(dismissed.get(), "Esc left the menu open");
    assert_eq!(
        stops.get(),
        0,
        "Esc reached Stop Generating behind the menu"
    );
}
