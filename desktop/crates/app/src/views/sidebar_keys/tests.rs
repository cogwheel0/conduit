//! The source list's keyboard rules (moved whole from `sidebar_keys.rs`).

use conduit_protocol::{ChatSummary, FolderSummary};

use super::super::sidebar_model::{DateBucket, Hint, Section};
use super::*;

fn clicked(id: &str) -> KeyRow {
    KeyRow::Chat(id.into())
}

fn chat(id: &str, depth: usize) -> SidebarItem {
    SidebarItem::Chat {
        chat: serde_json::from_value::<ChatSummary>(serde_json::json!({
            "id": id,
            "title": id,
            "updatedAtMs": 0,
        }))
        .unwrap(),
        depth,
    }
}

fn folder(id: &str, depth: usize, expanded: bool) -> SidebarItem {
    SidebarItem::Folder {
        folder: serde_json::from_value::<FolderSummary>(serde_json::json!({
            "id": id,
            "name": id,
        }))
        .unwrap(),
        depth,
        expanded,
        count: 1,
    }
}

/// [Folders] garden (open) › seeds (closed), g1 / [Chats] Pinned: p1 /
/// Today: t1, t2
fn rows() -> Vec<SidebarItem> {
    vec![
        SidebarItem::GroupHeader {
            group: ListGroup::Folders,
            expanded: true,
        },
        folder("garden", 0, true),
        folder("seeds", 1, false),
        chat("g1", 1),
        SidebarItem::AreaHeader {
            area: Area::Chats,
            expanded: true,
        },
        SidebarItem::Header(Section::Pinned, Some(true)),
        chat("p1", 0),
        SidebarItem::Header(Section::Date(DateBucket::Today), Some(true)),
        chat("t1", 0),
        chat("t2", 0),
        SidebarItem::Hint(Hint::NoResults),
    ]
}

#[test]
fn arrows_skip_headers_and_stop_at_the_ends() {
    let r = rows();
    // The sections' headings are stops, and so are the chats' own
    // (Pinned, the dates), which stand where the Chats heading did.
    assert_eq!(navigate(&r, Some(3), ListKey::Down), ListMove::Cursor(4));
    assert_eq!(navigate(&r, Some(4), ListKey::Down), ListMove::Cursor(5));
    assert_eq!(navigate(&r, Some(6), ListKey::Down), ListMove::Cursor(7));
    assert_eq!(navigate(&r, Some(8), ListKey::Up), ListMove::Cursor(7));
    assert_eq!(navigate(&r, Some(9), ListKey::Down), ListMove::Stay);
    assert_eq!(navigate(&r, Some(0), ListKey::Up), ListMove::Stay);
    assert_eq!(navigate(&r, Some(3), ListKey::Home), ListMove::Cursor(0));
    assert_eq!(navigate(&r, Some(3), ListKey::End), ListMove::Cursor(9));
}

/// The hidden-runs row is a stop for the arrows (Return shows the
/// runs), so its Show is reached without Full Keyboard Access.
#[test]
fn the_arrows_stop_on_the_hidden_scheduled_runs_row() {
    let r = vec![
        SidebarItem::HermesScheduledHidden { count: 2 },
        SidebarItem::HermesConnection {
            name: "Shed".into(),
            count: 1,
        },
    ];
    assert_eq!(navigate(&r, None, ListKey::Down), ListMove::Cursor(0));
    assert_eq!(navigate(&r, Some(1), ListKey::Up), ListMove::Cursor(0));
    assert_eq!(KeyRow::of(&r[0]), Some(KeyRow::HermesScheduledHidden));
}

/// Hermes's Conversations, Archived, Bots and Rooms headings are stops,
/// as Models' and Folders' are: a closed one is reached and → opens
/// it; → on an open one steps in; ← from a row under one goes up to it
/// and ← on it closes it.
#[test]
fn hermes_headings_are_stops_that_open_and_close() {
    let heading = |group: HermesGroup, expanded: bool| SidebarItem::HermesGroup {
        group,
        count: 1,
        expanded,
        can_create: false,
    };
    let r = vec![
        SidebarItem::HermesConnection {
            name: "Shed".into(),
            count: 1,
        },
        heading(HermesGroup::Conversations, false),
        heading(HermesGroup::Bots, true),
        SidebarItem::HermesScheduledHidden { count: 2 },
    ];
    assert_eq!(navigate(&r, Some(0), ListKey::Down), ListMove::Cursor(1));
    assert_eq!(
        KeyRow::of(&r[1]),
        Some(KeyRow::HermesGroup(HermesGroup::Conversations))
    );
    assert_eq!(
        navigate(&r, Some(1), ListKey::Right),
        ListMove::ToggleHermesGroup(HermesGroup::Conversations)
    );
    assert_eq!(navigate(&r, Some(1), ListKey::Left), ListMove::Stay);
    assert_eq!(navigate(&r, Some(2), ListKey::Right), ListMove::Cursor(3));
    assert_eq!(navigate(&r, Some(3), ListKey::Left), ListMove::Cursor(2));
    assert_eq!(
        navigate(&r, Some(2), ListKey::Left),
        ListMove::ToggleHermesGroup(HermesGroup::Bots)
    );
    // Go › Hermes on its bare list still lands on its first row.
    assert_eq!(go_landing(&r, Area::Hermes), Some(0));
}

/// A project's heading is a stop: → opens it and steps in, ← closes it.
#[test]
fn a_project_opens_and_closes_from_the_keyboard() {
    let project = |id: Option<&str>, expanded: bool| {
        SidebarItem::HermesProject(crate::views::sidebar_model::HermesProjectHead {
            id: id.map(String::from),
            name: "Lighthouse".into(),
            color: None,
            count: 1,
            expanded,
        })
    };
    let rows = [
        project(Some("p_light"), true),
        chat("lens", 0),
        project(None, false),
    ];
    let toggle = |id: Option<&str>| ListMove::ToggleHermesProject(id.map(String::from));
    assert_eq!(
        navigate(&rows, Some(0), ListKey::Right),
        ListMove::Cursor(1)
    );
    assert_eq!(navigate(&rows, Some(1), ListKey::Left), ListMove::Cursor(0));
    assert_eq!(
        navigate(&rows, Some(0), ListKey::Left),
        toggle(Some("p_light"))
    );
    assert_eq!(navigate(&rows, Some(1), ListKey::Down), ListMove::Cursor(2));
    assert_eq!(navigate(&rows, Some(2), ListKey::Right), toggle(None));
    assert_eq!(index_of(&rows, &KeyRow::HermesProject(None)), Some(2));
}

#[test]
fn from_outside_the_list_down_starts_at_the_top_and_up_at_the_bottom() {
    let r = rows();
    assert_eq!(navigate(&r, None, ListKey::Down), ListMove::Cursor(0));
    assert_eq!(navigate(&r, None, ListKey::Up), ListMove::Cursor(9));
    assert_eq!(navigate(&[], None, ListKey::Down), ListMove::Stay);
}

#[test]
fn left_and_right_close_open_and_climb_folders() {
    let r = rows();
    // An open folder closes; a closed one opens.
    assert_eq!(
        navigate(&r, Some(1), ListKey::Left),
        ListMove::Toggle("garden".into())
    );
    assert_eq!(
        navigate(&r, Some(2), ListKey::Right),
        ListMove::Toggle("seeds".into())
    );
    // A row inside a folder goes up to it.
    assert_eq!(navigate(&r, Some(3), ListKey::Left), ListMove::Cursor(1));
    assert_eq!(navigate(&r, Some(2), ListKey::Left), ListMove::Cursor(1));
    // → on an open folder steps into it.
    assert_eq!(navigate(&r, Some(1), ListKey::Right), ListMove::Cursor(2));
    // A top-level chat goes up to its group's heading (Pinned); →
    // does nothing.
    assert_eq!(navigate(&r, Some(6), ListKey::Left), ListMove::Cursor(5));
    assert_eq!(navigate(&r, Some(6), ListKey::Right), ListMove::Stay);
    // The Folders heading closes and steps in as an area's does.
    assert_eq!(
        navigate(&r, Some(0), ListKey::Left),
        ListMove::ToggleGroup(ListGroup::Folders)
    );
    assert_eq!(navigate(&r, Some(0), ListKey::Right), ListMove::Cursor(1));
    let mut closed = r.clone();
    closed[0] = SidebarItem::GroupHeader {
        group: ListGroup::Folders,
        expanded: false,
    };
    assert_eq!(
        navigate(&closed, Some(0), ListKey::Right),
        ListMove::ToggleGroup(ListGroup::Folders)
    );
    assert_eq!(navigate(&closed, Some(0), ListKey::Left), ListMove::Stay);
}

#[test]
fn the_arrows_select_a_folder_without_opening_it() {
    let r = rows();
    // ↓ from the Folders heading lands on the open Garden folder, then
    // the closed Seeds: both selected as they are, neither toggled.
    assert_eq!(navigate(&r, Some(0), ListKey::Down), ListMove::Cursor(1));
    assert_eq!(navigate(&r, Some(1), ListKey::Down), ListMove::Cursor(2));
    let seeds = KeyRow::Folder("seeds".into());
    let t1 = KeyRow::Chat("t1".into());
    assert_eq!(
        selection_row(&r, true, Some(&seeds), Some(&t1)),
        Some(seeds.clone()),
        "the folder is the one selection while the list has focus"
    );
}

#[test]
fn the_open_chat_is_selected_while_the_list_is_not_focused() {
    let r = rows();
    let seeds = KeyRow::Folder("seeds".into());
    let (t1, t2) = (KeyRow::Chat("t1".into()), KeyRow::Chat("t2".into()));
    assert_eq!(
        selection_row(&r, false, Some(&seeds), Some(&t1)),
        Some(t1.clone())
    );
    // A cursor no longer listed (its folder closed) gives way too.
    let gone = KeyRow::Chat("gone".into());
    assert_eq!(
        selection_row(&r, true, Some(&gone), Some(&t2)),
        Some(t2.clone())
    );
    assert_eq!(selection_row(&r, false, None, None), None);
}

fn set(ids: &[&str]) -> BTreeSet<String> {
    ids.iter().map(|s| s.to_string()).collect()
}

#[test]
fn command_click_adds_to_the_open_chat_and_takes_rows_back_out() {
    let r = rows();
    let any = |_: &str| true;
    assert_eq!(Pick::of(true, false), Pick::Toggle);
    assert_eq!(Pick::of(false, true), Pick::Range);
    assert_eq!(Pick::of(true, true), Pick::AddRange);
    assert_eq!(Pick::of(false, false), Pick::Only);
    // ⌘-click beside the open chat: both selected, anchored on the click.
    let two = pick(
        &r,
        None,
        Some("t1"),
        None,
        &clicked("p1"),
        Pick::Toggle,
        &any,
    );
    assert_eq!(
        two,
        Picked::Many {
            chats: set(&["p1", "t1"]),
            anchor: clicked("p1")
        }
    );
    // A third, then that one out again.
    let three = pick(
        &r,
        Some(&set(&["p1", "t1"])),
        Some("t1"),
        Some(&clicked("p1")),
        &clicked("g1"),
        Pick::Toggle,
        &any,
    );
    assert!(matches!(&three, Picked::Many { chats, .. } if chats == &set(&["g1", "p1", "t1"])));
    // Down to one chat: that one opens, with no multiple selection.
    assert_eq!(
        pick(
            &r,
            Some(&set(&["p1", "t1"])),
            Some("t1"),
            Some(&clicked("p1")),
            &clicked("p1"),
            Pick::Toggle,
            &any
        ),
        Picked::Open("t1".into())
    );
    // ⌘-click on the open chat alone deselects everything.
    assert_eq!(
        pick(
            &r,
            None,
            Some("t1"),
            None,
            &clicked("t1"),
            Pick::Toggle,
            &any
        ),
        Picked::Nothing
    );
    // A plain click is that chat alone.
    assert_eq!(
        pick(
            &r,
            Some(&set(&["p1", "t1"])),
            Some("t1"),
            None,
            &clicked("t2"),
            Pick::Only,
            &any
        ),
        Picked::Open("t2".into())
    );
}

#[test]
fn shift_click_takes_in_the_chats_between_in_list_order() {
    let r = rows();
    let any = |_: &str| true;
    // From the open chat (no anchor yet) up to the pinned chat: every
    // chat row between, headers passed over.
    assert_eq!(
        pick(
            &r,
            None,
            Some("t1"),
            None,
            &clicked("p1"),
            Pick::Range,
            &any
        ),
        Picked::Many {
            chats: set(&["p1", "t1"]),
            anchor: clicked("t1")
        }
    );
    // From a folder's chat across the Chats heading, Pinned and Today.
    assert_eq!(
        pick(
            &r,
            None,
            Some("g1"),
            None,
            &clicked("t2"),
            Pick::Range,
            &any
        ),
        Picked::Many {
            chats: set(&["g1", "p1", "t1", "t2"]),
            anchor: clicked("g1")
        }
    );
    // A range replaces what was picked; ⌘⇧ adds to it.
    let picked = set(&["p1", "t2"]);
    assert_eq!(
        pick(
            &r,
            Some(&picked),
            Some("t2"),
            Some(&clicked("g1")),
            &clicked("t1"),
            Pick::Range,
            &any
        ),
        Picked::Many {
            chats: set(&["g1", "p1", "t1"]),
            anchor: clicked("g1")
        }
    );
    assert!(matches!(
        pick(&r, Some(&picked), Some("t2"), Some(&clicked("g1")), &clicked("t1"), Pick::AddRange, &any),
        Picked::Many { chats, .. } if chats == set(&["g1", "p1", "t1", "t2"])
    ));
    // Another user's chat is never picked, though the range runs over it.
    let not_g1 = |id: &str| id != "g1";
    assert_eq!(
        chat_range(&r, &clicked("g1"), &clicked("t2"), &not_g1),
        vec!["p1".to_string(), "t1".into(), "t2".into()]
    );
    assert_eq!(
        chat_range(&r, &clicked("gone"), &clicked("t2"), &any),
        vec!["t2".to_string()]
    );
    assert!(chat_range(&r, &clicked("p1"), &clicked("gone"), &any).is_empty());
}

#[test]
fn next_and_previous_chat_follow_the_list_and_wrap() {
    let r = rows();
    // g1, p1, t1, t2: folders and headers passed over.
    assert_eq!(step_chat(&r, Some("g1"), true).as_deref(), Some("p1"));
    assert_eq!(step_chat(&r, Some("p1"), true).as_deref(), Some("t1"));
    assert_eq!(step_chat(&r, Some("t2"), true).as_deref(), Some("g1"));
    assert_eq!(step_chat(&r, Some("g1"), false).as_deref(), Some("t2"));
    assert_eq!(step_chat(&r, Some("t1"), false).as_deref(), Some("p1"));
    // A new chat (none open): the first, or the last going back.
    assert_eq!(step_chat(&r, None, true).as_deref(), Some("g1"));
    assert_eq!(step_chat(&r, None, false).as_deref(), Some("t2"));
    assert_eq!(step_chat(&r, Some("gone"), true).as_deref(), Some("g1"));
    assert_eq!(step_chat(&[], None, true), None);
}

#[test]
fn focus_starts_on_the_open_chat() {
    let r = rows();
    assert_eq!(
        initial_cursor(&r, Some(&KeyRow::Chat("t1".into()))),
        Some(KeyRow::Chat("t1".into()))
    );
    assert_eq!(
        initial_cursor(&r, Some(&KeyRow::Chat("gone".into()))),
        Some(KeyRow::Group(ListGroup::Folders))
    );
    assert_eq!(index_of(&r, &KeyRow::Folder("seeds".into())), Some(2));
    assert_eq!(ListKey::from_key("down"), Some(ListKey::Down));
    assert_eq!(ListKey::from_key("j"), None);
}

/// A list holding only a closed date heading (Today closed, a new chat,
/// no folders or pinned models) still starts on a row: the heading.
#[test]
fn focus_starts_on_a_lone_heading() {
    let today = Section::Date(DateBucket::Today);
    let r = vec![SidebarItem::Header(today, Some(false))];
    let cursor = initial_cursor(&r, None);
    assert_eq!(cursor, Some(KeyRow::Section(today)));
    // Right opens it from there.
    assert_eq!(
        navigate(&r, Some(0), ListKey::Right),
        ListMove::ToggleSection(today)
    );
}

/// Where Go › an area lands, for each shape the list takes.
#[test]
fn go_lands_inside_its_own_section() {
    let heading = |area: Area| SidebarItem::AreaHeader {
        area,
        expanded: true,
    };
    let group = |group: ListGroup, expanded: bool| SidebarItem::GroupHeader { group, expanded };
    let model = SidebarItem::Model(
        serde_json::from_value(serde_json::json!({"id": "kestrel", "name": "Kestrel"})).unwrap(),
    );
    let models = [group(ListGroup::Models, true), model];
    let listed = [
        &models[..],
        &[group(ListGroup::Folders, true), folder("garden", 0, false)],
        &[heading(Area::Chats), chat("c1", 0)],
    ]
    .concat();
    let filed_open = [
        &models[..],
        &[heading(Area::Notes)],
        &[group(ListGroup::Folders, true), folder("garden", 0, false)],
    ]
    .concat();
    let filed_closed = [&models[..], &[group(ListGroup::Folders, false)]].concat();
    let bare = vec![chat("c1", 0), chat("c2", 0)];
    // The chats under their own headings (no Chats heading): Pinned
    // above Folders, the dates below.
    let dated = [
        &models[..],
        &[
            heading(Area::Notes),
            SidebarItem::Header(Section::Pinned, Some(true)),
            chat("p1", 0),
        ],
        &[
            group(ListGroup::Folders, true),
            folder("garden", 0, true),
            chat("f1", 1),
        ],
        &[
            SidebarItem::Header(Section::Date(DateBucket::Today), Some(true)),
            chat("c1", 0),
        ],
    ]
    .concat();
    // Every chat group closed, no folders, a channel listed under its
    // destination row above them: no row of Chats to land on (never
    // the channel).
    let closed = vec![
        SidebarItem::Top {
            row: TopRow::Channels,
            expanded: Some(true),
        },
        SidebarItem::AreaRow(crate::views::sidebar_model::AreaRow {
            item: AreaItem::Channel("c1".into()),
            title: String::new(),
            updated_at_ms: None,
            unread: 0,
            pinned: false,
            session: None,
            icon: None,
            dimmed: false,
            bot: None,
            room: None,
        }),
        SidebarItem::Header(Section::Pinned, Some(false)),
        SidebarItem::Header(Section::Date(DateBucket::Today), Some(false)),
    ];
    assert_eq!(go_landing(&closed, Area::Chats), None);
    let table: [(&str, &[SidebarItem], Area, Option<KeyRow>); 7] = [
        (
            "Chats listed",
            &listed,
            Area::Chats,
            Some(KeyRow::Area(Area::Chats)),
        ),
        (
            "every chat filed, Folders open, Models and Notes above",
            &filed_open,
            Area::Chats,
            Some(KeyRow::Group(ListGroup::Folders)),
        ),
        (
            "every chat filed, Folders closed",
            &filed_closed,
            Area::Chats,
            Some(KeyRow::Group(ListGroup::Folders)),
        ),
        (
            "a lone section, bare",
            &bare,
            Area::Chats,
            Some(KeyRow::Chat("c1".into())),
        ),
        (
            "the chats under their own headings: the first of them",
            &dated,
            Area::Chats,
            Some(KeyRow::Chat("p1".into())),
        ),
        (
            "another area's heading",
            &filed_open,
            Area::Notes,
            Some(KeyRow::Area(Area::Notes)),
        ),
        ("an area not listed", &listed, Area::Hermes, None),
    ];
    for (shape, rows, area, want) in table {
        let got = go_landing(rows, area).and_then(|ix| KeyRow::of(&rows[ix]));
        assert_eq!(got, want, "{shape}");
    }
}

/// [Chats] c1 / [Notes] n1, Show All / [Calendar] (closed)
fn area_rows() -> Vec<SidebarItem> {
    use crate::views::sidebar_model::AreaRow;
    let row = |item: AreaItem| {
        SidebarItem::AreaRow(AreaRow {
            item,
            title: String::new(),
            updated_at_ms: None,
            unread: 0,
            pinned: false,
            session: None,
            icon: None,
            dimmed: false,
            bot: None,
            room: None,
        })
    };
    vec![
        SidebarItem::AreaHeader {
            area: Area::Chats,
            expanded: true,
        },
        SidebarItem::Header(Section::Date(DateBucket::Today), Some(true)),
        chat("c1", 0),
        SidebarItem::AreaHeader {
            area: Area::Notes,
            expanded: true,
        },
        row(AreaItem::Note("n1".into())),
        SidebarItem::ShowAll {
            area: Area::Notes,
            all: false,
        },
        SidebarItem::AreaHeader {
            area: Area::Calendar,
            expanded: false,
        },
    ]
}

#[test]
fn arrows_cross_areas_and_their_headings() {
    let r = area_rows();
    // ↓ from the last chat: the next area's heading, then its item.
    assert_eq!(navigate(&r, Some(2), ListKey::Down), ListMove::Cursor(3));
    assert_eq!(navigate(&r, Some(3), ListKey::Down), ListMove::Cursor(4));
    assert_eq!(navigate(&r, Some(5), ListKey::Down), ListMove::Cursor(6));
    // ↑ from the first chat: its date's heading, a stop, then Chats.
    assert_eq!(navigate(&r, Some(2), ListKey::Up), ListMove::Cursor(1));
    assert_eq!(navigate(&r, Some(1), ListKey::Up), ListMove::Cursor(0));
    // ← on an item goes up to its heading; ← there closes it; → on a
    // closed one opens it, and on an open one steps in.
    assert_eq!(navigate(&r, Some(4), ListKey::Left), ListMove::Cursor(3));
    assert_eq!(navigate(&r, Some(2), ListKey::Left), ListMove::Cursor(1));
    assert_eq!(
        navigate(&r, Some(3), ListKey::Left),
        ListMove::ToggleArea(Area::Notes)
    );
    assert_eq!(
        navigate(&r, Some(6), ListKey::Right),
        ListMove::ToggleArea(Area::Calendar)
    );
    assert_eq!(navigate(&r, Some(6), ListKey::Left), ListMove::Stay);
    assert_eq!(navigate(&r, Some(3), ListKey::Right), ListMove::Cursor(4));
    assert_eq!(navigate(&r, Some(0), ListKey::Right), ListMove::Cursor(1));
}

#[test]
fn arrows_run_from_the_list_onto_the_top_rows_and_back() {
    use TopRow::*;
    let top = [Workspace, Notes, Calendar];
    let r = area_rows();
    let at = |row: KeyRow| navigate_all(&top, &r, Some(&row), ListKey::Up);
    // ↑ from the list's first row: the last top row, then up them.
    assert_eq!(at(KeyRow::Area(Area::Chats)), ListMove::Top(Calendar));
    assert_eq!(at(KeyRow::Top(Calendar)), ListMove::Top(Notes));
    assert_eq!(at(KeyRow::Top(Workspace)), ListMove::Stay);
    // ↓ down them, then into the list's first row.
    let down = |row: KeyRow| navigate_all(&top, &r, Some(&row), ListKey::Down);
    assert_eq!(down(KeyRow::Top(Workspace)), ListMove::Top(Notes));
    assert_eq!(down(KeyRow::Top(Calendar)), ListMove::Cursor(0));
    // Inside the list the arrows are the list's own.
    assert_eq!(down(KeyRow::Chat("c1".into())), ListMove::Cursor(3));
    assert_eq!(at(KeyRow::Chat("c1".into())), ListMove::Cursor(1));
    // Home is the first top row; End the list's last row.
    let c1 = KeyRow::Chat("c1".into());
    assert_eq!(
        navigate_all(&top, &r, Some(&c1), ListKey::Home),
        ListMove::Top(Workspace)
    );
    assert_eq!(
        navigate_all(&top, &r, Some(&KeyRow::Top(Notes)), ListKey::End),
        ListMove::Cursor(6)
    );
    // ← and → on a top row: nothing to open or close.
    for key in [ListKey::Left, ListKey::Right] {
        assert_eq!(
            navigate_all(&top, &r, Some(&KeyRow::Top(Notes)), key),
            ListMove::Stay
        );
    }
    // From outside: ↓ the first top row, ↑ the list's last row.
    assert_eq!(
        navigate_all(&top, &r, None, ListKey::Down),
        ListMove::Top(Workspace)
    );
    assert_eq!(
        navigate_all(&top, &r, None, ListKey::Up),
        ListMove::Cursor(6)
    );
    // An empty list (Hermes alone, loading): the top rows still walk.
    assert_eq!(
        navigate_all(&top, &[], Some(&KeyRow::Top(Calendar)), ListKey::Down),
        ListMove::Stay
    );
    assert_eq!(
        navigate_all(&top, &[], None, ListKey::Up),
        ListMove::Top(Calendar)
    );
    // A row the account lost is no stop.
    assert_eq!(
        navigate_all(&[Workspace], &r, Some(&KeyRow::Top(Notes)), ListKey::Down),
        ListMove::Top(Workspace)
    );
    // Every section in Open WebUI's order, one run of ↓ from the top
    // rows to the last chat and ↑ all the way back: the hairline
    // between channel groups and Chats' own headers are passed over.
    use crate::views::sidebar_model::AreaRow;
    let item = |item: AreaItem| {
        SidebarItem::AreaRow(AreaRow {
            item,
            title: String::new(),
            updated_at_ms: None,
            unread: 0,
            pinned: false,
            session: None,
            icon: None,
            dimmed: false,
            bot: None,
            room: None,
        })
    };
    let open = |area: Area| SidebarItem::AreaHeader {
        area,
        expanded: true,
    };
    let full = vec![
        SidebarItem::GroupHeader {
            group: ListGroup::Models,
            expanded: true,
        },
        SidebarItem::Model(
            serde_json::from_value(serde_json::json!({"id": "kestrel", "name": "Kestrel"}))
                .unwrap(),
        ),
        open(Area::Notes),
        item(AreaItem::Note("n1".into())),
        open(Area::Channels),
        item(AreaItem::Channel("c1".into())),
        SidebarItem::Hairline,
        item(AreaItem::Channel("d1".into())),
        SidebarItem::GroupHeader {
            group: ListGroup::Folders,
            expanded: true,
        },
        folder("garden", 0, false),
        open(Area::Chats),
        SidebarItem::Header(Section::Pinned, Some(true)),
        chat("p1", 0),
    ];
    let walk = [
        KeyRow::Top(Workspace),
        KeyRow::Top(Notes),
        KeyRow::Top(Calendar),
        KeyRow::Group(ListGroup::Models),
        KeyRow::Model("kestrel".into()),
        KeyRow::Area(Area::Notes),
        KeyRow::Item(AreaItem::Note("n1".into())),
        KeyRow::Area(Area::Channels),
        KeyRow::Item(AreaItem::Channel("c1".into())),
        KeyRow::Item(AreaItem::Channel("d1".into())),
        KeyRow::Group(ListGroup::Folders),
        KeyRow::Folder("garden".into()),
        KeyRow::Area(Area::Chats),
        KeyRow::Section(Section::Pinned),
        KeyRow::Chat("p1".into()),
    ];
    let land = |m: ListMove| match m {
        ListMove::Top(t) => Some(KeyRow::Top(t)),
        ListMove::Cursor(ix) => KeyRow::of(&full[ix]),
        _ => None,
    };
    for pair in walk.windows(2) {
        let down = navigate_all(&top, &full, Some(&pair[0]), ListKey::Down);
        assert_eq!(land(down).as_ref(), Some(&pair[1]), "↓ from {:?}", pair[0]);
        let up = navigate_all(&top, &full, Some(&pair[1]), ListKey::Up);
        assert_eq!(land(up).as_ref(), Some(&pair[0]), "↑ from {:?}", pair[1]);
    }
}

/// The chats' own headings (Pinned, the dates, Archived) are stops
/// where the Chats heading was: ← from an unfiled chat goes to its
/// group's heading (not to Folders), ← there closes it, → opens a
/// closed one or steps in, and ↑ ↓ pass through them.
#[test]
fn the_chats_own_headings_are_stops() {
    let header = |s: Section, open: bool| SidebarItem::Header(s, Some(open));
    let today = Section::Date(DateBucket::Today);
    let yesterday = Section::Date(DateBucket::Yesterday);
    let week = Section::Date(DateBucket::Previous7Days);
    let r = vec![
        SidebarItem::GroupHeader {
            group: ListGroup::Folders,
            expanded: true,
        },
        folder("f", 0, false),
        header(today, true),
        chat("c1", 0),
        chat("c2", 0),
        header(yesterday, false),
        header(week, true),
        chat("c3", 0),
        SidebarItem::Header(Section::Results, None),
    ];
    assert_eq!(KeyRow::of(&r[2]), Some(KeyRow::Section(today)));
    assert_eq!(KeyRow::of(&r[8]), None, "search results are no stop");
    assert_eq!(navigate(&r, Some(4), ListKey::Left), ListMove::Cursor(2));
    assert_eq!(navigate(&r, Some(7), ListKey::Left), ListMove::Cursor(6));
    assert_eq!(
        navigate(&r, Some(2), ListKey::Left),
        ListMove::ToggleSection(today)
    );
    assert_eq!(navigate(&r, Some(2), ListKey::Right), ListMove::Cursor(3));
    assert_eq!(
        navigate(&r, Some(5), ListKey::Right),
        ListMove::ToggleSection(yesterday)
    );
    assert_eq!(navigate(&r, Some(5), ListKey::Left), ListMove::Stay);
    assert_eq!(navigate(&r, Some(1), ListKey::Down), ListMove::Cursor(2));
    assert_eq!(navigate(&r, Some(3), ListKey::Up), ListMove::Cursor(2));
    assert_eq!(navigate(&r, Some(4), ListKey::Down), ListMove::Cursor(5));
}

/// A heading's open state is the store's, carried on its row, never
/// read from what follows it: a closed last group with Load More (or
/// the archived Load More) after it is closed (→ opens it, ← leaves it
/// closed), and an open Archived with only its Load More under it is
/// open.
#[test]
fn a_closed_last_group_before_load_more_reads_as_closed() {
    let today = Section::Date(DateBucket::Today);
    let yesterday = Section::Date(DateBucket::Yesterday);
    for more in [SidebarItem::LoadMore, SidebarItem::LoadMoreArchived] {
        let r = vec![
            SidebarItem::Header(today, Some(true)),
            chat("c1", 0),
            SidebarItem::Header(yesterday, Some(false)),
            more.clone(),
        ];
        assert_eq!(
            navigate(&r, Some(2), ListKey::Right),
            ListMove::ToggleSection(yesterday),
            "{more:?}"
        );
        assert_eq!(
            navigate(&r, Some(2), ListKey::Left),
            ListMove::Stay,
            "{more:?}"
        );
        let archived = vec![
            SidebarItem::Header(Section::Archived, Some(false)),
            more.clone(),
        ];
        assert_eq!(
            navigate(&archived, Some(0), ListKey::Right),
            ListMove::ToggleSection(Section::Archived),
            "{more:?}"
        );
    }
    // Archived open with none of its chats listed yet (its read failed
    // or is on its way), only its Load More under it: still open, so ←
    // closes it and → steps onto its Load More.
    let r = vec![
        SidebarItem::Header(Section::Archived, Some(true)),
        SidebarItem::LoadMoreArchived,
    ];
    assert_eq!(
        navigate(&r, Some(0), ListKey::Left),
        ListMove::ToggleSection(Section::Archived)
    );
    assert_eq!(navigate(&r, Some(0), ListKey::Right), ListMove::Cursor(1));
    // Open, its chats under it: ← closes, → steps in.
    let r = vec![
        SidebarItem::Header(today, Some(true)),
        chat("c1", 0),
        SidebarItem::LoadMore,
    ];
    assert_eq!(
        navigate(&r, Some(0), ListKey::Left),
        ListMove::ToggleSection(today)
    );
    assert_eq!(navigate(&r, Some(0), ListKey::Right), ListMove::Cursor(1));
}

/// Channels opens and closes as a folder does: → opens it or steps
/// into its channels, ← closes it, and ← from a channel goes back up
/// to it; the destination rows drawn in the list are no stops of the
/// list's own.
#[test]
fn channels_opens_closes_and_holds_its_channels() {
    use crate::views::sidebar_model::AreaRow;
    use TopRow::*;
    let item = |id: &str| {
        SidebarItem::AreaRow(AreaRow {
            item: AreaItem::Channel(id.into()),
            title: String::new(),
            updated_at_ms: None,
            unread: 0,
            pinned: false,
            session: None,
            icon: None,
            dimmed: false,
            bot: None,
            room: None,
        })
    };
    let top = [Notes, Channels];
    let open = vec![
        SidebarItem::Top {
            row: Notes,
            expanded: None,
        },
        SidebarItem::Top {
            row: Channels,
            expanded: Some(true),
        },
        item("c1"),
        item("d1"),
        SidebarItem::Header(Section::Pinned, Some(true)),
        chat("p1", 0),
    ];
    let on = |rows: &[SidebarItem], row: KeyRow, key| navigate_all(&top, rows, Some(&row), key);
    assert_eq!(
        on(&open, KeyRow::Top(Channels), ListKey::Right),
        ListMove::Cursor(2)
    );
    assert_eq!(
        on(&open, KeyRow::Top(Channels), ListKey::Left),
        ListMove::ToggleArea(Area::Channels)
    );
    assert_eq!(
        on(&open, KeyRow::Top(Channels), ListKey::Down),
        ListMove::Cursor(2)
    );
    for c in ["c1", "d1"] {
        assert_eq!(
            on(
                &open,
                KeyRow::Item(AreaItem::Channel(c.into())),
                ListKey::Left
            ),
            ListMove::Top(Channels),
            "← from {c}"
        );
    }
    assert_eq!(
        on(
            &open,
            KeyRow::Item(AreaItem::Channel("c1".into())),
            ListKey::Up
        ),
        ListMove::Top(Channels)
    );
    assert_eq!(index_of(&open, &KeyRow::Top(Channels)), Some(1));
    assert_eq!(KeyRow::of(&open[0]), None);
    let closed = vec![
        SidebarItem::Top {
            row: Notes,
            expanded: None,
        },
        SidebarItem::Top {
            row: Channels,
            expanded: Some(false),
        },
        SidebarItem::Header(Section::Pinned, Some(true)),
        chat("p1", 0),
    ];
    assert_eq!(
        on(&closed, KeyRow::Top(Channels), ListKey::Right),
        ListMove::ToggleArea(Area::Channels)
    );
    assert_eq!(
        on(&closed, KeyRow::Top(Channels), ListKey::Left),
        ListMove::Stay
    );
    // Another destination holds nothing.
    for key in [ListKey::Left, ListKey::Right] {
        assert_eq!(on(&open, KeyRow::Top(Notes), key), ListMove::Stay);
    }
}

#[test]
fn a_pane_a_top_row_opens_selects_that_row() {
    use TopRow::*;
    let r = area_rows();
    let top = [HermesHidden, Notes, Workspace];
    // n1 is listed; p7 is pinned past the rows drawn (it will be).
    let has_row = |item: &AreaItem| {
        index_of(&r, &KeyRow::Item(item.clone())).is_some() || *item == AreaItem::Note("p7".into())
    };
    let of = |item: AreaItem| row_of_selection(&Selection::Area(item), &top, &has_row);
    assert_eq!(of(AreaItem::AllNotes), Some(KeyRow::Top(Notes)));
    assert_eq!(
        of(AreaItem::Workspace(
            crate::stores::navigation::WorkspaceSection::Skills
        )),
        Some(KeyRow::Top(Workspace))
    );
    // A note the section lists is its own row; another, the Notes row.
    assert_eq!(
        of(AreaItem::Note("n1".into())),
        Some(KeyRow::Item(AreaItem::Note("n1".into())))
    );
    assert_eq!(of(AreaItem::Note("n9".into())), Some(KeyRow::Top(Notes)));
    assert_eq!(
        of(AreaItem::Note("p7".into())),
        Some(KeyRow::Item(AreaItem::Note("p7".into())))
    );
    // No Calendar row: no stand-in.
    assert_eq!(
        of(AreaItem::Calendar),
        Some(KeyRow::Item(AreaItem::Calendar))
    );
    // A new chat selects no row (New Chat is a command).
    assert_eq!(
        row_of_selection(&Selection::New { temporary: false }, &top, &has_row),
        None
    );
}

#[test]
fn an_open_item_is_the_selection_and_where_focus_starts() {
    let r = area_rows();
    let note = KeyRow::Item(AreaItem::Note("n1".into()));
    let open = KeyRow::of_selection(&Selection::Area(AreaItem::Note("n1".into())));
    assert_eq!(open.as_ref(), Some(&note));
    assert_eq!(
        selection_row(&r, false, None, open.as_ref()),
        Some(note.clone())
    );
    assert_eq!(initial_cursor(&r, open.as_ref()), Some(note));
    assert_eq!(
        KeyRow::of_selection(&Selection::New { temporary: false }),
        None
    );
    // Nothing open: the first heading.
    assert_eq!(initial_cursor(&r, None), Some(KeyRow::Area(Area::Chats)));
}

/// Pinned: p, b / [Folders] f (open): p, a / Today: r, with Pinned open,
/// or closed (`pinned_open` false: no Pinned rows).
fn two_rows(pinned_open: bool) -> Vec<SidebarItem> {
    let pin = |item: SidebarItem| match item {
        SidebarItem::Chat { mut chat, depth } => {
            chat.pinned = true;
            SidebarItem::Chat { chat, depth }
        }
        other => other,
    };
    let mut r = vec![SidebarItem::Header(Section::Pinned, Some(pinned_open))];
    if pinned_open {
        r.extend([pin(chat("p", 0)), pin(chat("b", 0))]);
    }
    r.extend([
        SidebarItem::GroupHeader {
            group: ListGroup::Folders,
            expanded: true,
        },
        folder("f", 0, true),
        pin(chat("p", 1)),
        chat("a", 1),
        SidebarItem::Header(Section::Date(DateBucket::Today), Some(true)),
        chat("r", 0),
    ]);
    r
}

/// A case of [`a_pinned_chats_two_rows`]: its name, whether Pinned is
/// open, what it reads from the rows, and what that should be.
type RowCase<'a> = (
    &'static str,
    bool,
    Box<dyn Fn(&[SidebarItem]) -> String + 'a>,
    &'static str,
);

/// A pinned chat in an open folder has two rows. Each is a row of its own
/// for what stands on a row (the cursor, a range's end), and the chat has
/// one place in ⌃Tab's order and one row standing for it.
#[test]
fn a_pinned_chats_two_rows() {
    let any = |_: &str| true;
    let copy = KeyRow::PinnedInFolder("p".into());
    let ix = |r: &[SidebarItem], k: &KeyRow| index_of(r, k);
    let cases: Vec<RowCase> = vec![
        (
            "↓ from the folder stands on its copy of the pinned chat",
            true,
            Box::new(|r| format!("{:?}", navigate(r, Some(4), ListKey::Down))),
            "Cursor(5)",
        ),
        (
            "↓ from the copy goes on, not back to Pinned",
            true,
            Box::new(|r| format!("{:?}", navigate(r, ix(r, &copy), ListKey::Down))),
            "Cursor(6)",
        ),
        (
            "with Pinned closed, ↓ from the folder reaches the pinned chat",
            false,
            Box::new(|r| format!("{:?}", navigate(r, Some(2), ListKey::Down))),
            "Cursor(3)",
        ),
        (
            "the two rows are told apart",
            true,
            Box::new(|r| format!("{:?} {:?}", ix(r, &clicked("p")), ix(r, &copy))),
            "Some(1) Some(5)",
        ),
        (
            "the row standing for the chat is under Pinned",
            true,
            Box::new(|r| format!("{:?}", chat_home(r, "p"))),
            "Some(Chat(\"p\"))",
        ),
        (
            "with Pinned closed, it is the folder's",
            false,
            Box::new(|r| format!("{:?}", chat_home(r, "p"))),
            "Some(PinnedInFolder(\"p\"))",
        ),
        (
            "⌃Tab visits the chat once, at its first row",
            true,
            Box::new(|r| {
                let mut at = Some("r".to_string());
                let mut seen = vec![];
                for _ in 0..4 {
                    at = step_chat(r, at.as_deref(), true);
                    seen.push(at.clone().unwrap_or_default());
                }
                seen.join(" ")
            }),
            "p b a r",
        ),
        (
            "⌃⇧Tab goes back through the same order",
            true,
            Box::new(|r| {
                let back = step_chat(r, Some("a"), false);
                format!("{back:?} {:?}", step_chat(r, back.as_deref(), false))
            }),
            "Some(\"b\") Some(\"p\")",
        ),
        (
            "⇧-click on the copy ends the range there",
            true,
            Box::new(|r| format!("{:?}", chat_range(r, &clicked("r"), &copy, &any))),
            "[\"p\", \"a\", \"r\"]",
        ),
        (
            "with Pinned closed, ⇧-click on the copy still makes a range",
            false,
            Box::new(|r| {
                format!(
                    "{:?}",
                    pick(r, None, Some("r"), None, &copy, Pick::Range, &any)
                )
            }),
            "Many { chats: {\"a\", \"p\", \"r\"}, anchor: Chat(\"r\") }",
        ),
        (
            "from the copy as anchor, the nearer row of it starts the range",
            true,
            Box::new(|r| format!("{:?}", chat_range(r, &copy, &clicked("r"), &any))),
            "[\"p\", \"a\", \"r\"]",
        ),
    ];
    let more: Vec<RowCase> = vec![
        (
            "a range keeps the row it started from, not the chat's nearer row",
            true,
            Box::new(|r| {
                let from = clicked("p");
                format!(
                    "{:?}",
                    pick(r, None, None, Some(&from), &clicked("a"), Pick::Range, &any)
                )
            }),
            "Many { chats: {\"a\", \"b\", \"p\"}, anchor: Chat(\"p\") }",
        ),
        (
            "⇧↓ from the Pinned row onto the folder row keeps what lies between",
            true,
            Box::new(|r| {
                let from = clicked("p");
                format!(
                    "{:?}",
                    pick(r, None, None, Some(&from), &copy, Pick::Range, &any)
                )
            }),
            "Many { chats: {\"b\", \"p\"}, anchor: Chat(\"p\") }",
        ),
        (
            "a range from the folder row the open chat was opened on stays below Pinned",
            true,
            Box::new(|r| {
                format!(
                    "{:?}",
                    pick(
                        r,
                        None,
                        Some("p"),
                        Some(&copy),
                        &clicked("a"),
                        Pick::Range,
                        &any
                    )
                )
            }),
            "Many { chats: {\"a\", \"p\"}, anchor: PinnedInFolder(\"p\") }",
        ),
        (
            "with Pinned closed, a range from the open chat keeps its folder row",
            false,
            Box::new(|r| {
                format!(
                    "{:?}",
                    pick(r, None, Some("p"), None, &clicked("r"), Pick::Range, &any)
                )
            }),
            "Many { chats: {\"a\", \"p\", \"r\"}, anchor: PinnedInFolder(\"p\") }",
        ),
        (
            "a starting row gone: its chat's row nearest the end",
            false,
            Box::new(|r| format!("{:?}", chat_range(r, &clicked("p"), &clicked("r"), &any))),
            "[\"p\", \"a\", \"r\"]",
        ),
        (
            "a chat opened from its folder row stays on that row",
            true,
            Box::new(|r| format!("{:?}", chat_row_near(r, "p", Some(&copy)))),
            "Some(PinnedInFolder(\"p\"))",
        ),
        (
            "a chat opened from elsewhere stands on its first row",
            true,
            Box::new(|r| format!("{:?}", chat_row_near(r, "p", Some(&clicked("b"))))),
            "Some(Chat(\"p\"))",
        ),
        (
            "with Pinned closed, the cursor's Pinned row is gone: the folder row",
            false,
            Box::new(|r| format!("{:?}", chat_row_near(r, "p", Some(&clicked("p"))))),
            "Some(PinnedInFolder(\"p\"))",
        ),
    ];
    for (name, pinned_open, got, want) in cases.into_iter().chain(more) {
        assert_eq!(got(&two_rows(pinned_open)), want, "{name}");
    }
}

#[test]
fn the_arrows_pass_over_a_folder_being_made() {
    let rows = [
        folder("garden", 0, false),
        folder("local:making:1", 0, false),
        folder("local:1", 0, false),
    ];
    assert_eq!(KeyRow::of(&rows[1]), None);
    // A stored one that the server is still to get is a folder like any other.
    assert_eq!(navigate(&rows, Some(0), ListKey::Down), ListMove::Cursor(2));
    assert_eq!(KeyRow::of(&rows[2]), Some(KeyRow::Folder("local:1".into())));
}
