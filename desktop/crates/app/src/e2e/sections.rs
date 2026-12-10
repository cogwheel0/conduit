//! `--e2e sections`: the sidebar's areas, on the seeded server.
//!
//! Signs in to the local Open WebUI (seven notes, three channels, an admin
//! who manages every workspace section), then: New Chat and the
//! destinations (Notes, Workspace, Calendar, Scheduled Tasks, Terminal) are
//! the rows above the search field, and the pinned notes, Channels and
//! Chats the list's sections under their headings, in Open WebUI's order,
//! as `system.capabilities` says; a channel shows its unread count; a heading
//! closes its section and the state is written per account; the arrow keys
//! cross the sections, ← and → close and open them, and ↑ from the list's
//! first row reaches the top rows; `conduit://note` and `conduit://channel`
//! open the item's pane; Go › a destination or section and Back and
//! Forward; a note saved and a channel made appear on `notes.changed` and
//! `channels.changed`; Scheduled Tasks waits for Settings' Advanced, as on
//! the phone; and Hermes switched on and off adds and takes away its
//! history beside the account's, with the switcher (`capabilities.changed`).
//! Screenshots in light and dark, and AccessKit checks of the headings.

use std::path::Path;
use std::time::Duration;

use conduit_daemon::RpcMethod;
use conduit_protocol::{ChannelEdit, HermesSettingsEdit, NoteSave, methods};
use gpui_kit::{AnyWindowHandle, App, AsyncApp};

use super::shell_links;
use super::{
    E2eInputs, NO_SERVER, ax, connect_server, fresh_profile, has, in_main, in_setup, ok, press,
    run_tag, settle, shoot_main, sign_in_password, wait_main, wait_route, wait_setup, wait_until,
};
use crate::AppState;
use crate::smoke::current_route;
use crate::stores::navigation::{Area, AreaItem, Selection, WorkspaceSection};
use crate::stores::session::Route;
use crate::views::sidebar_keys::{KeyRow, ListKey};
use crate::views::sidebar_model::{AREA_FIRST, HermesGroup, History, SidebarItem, TopRow};

/// The sidebar's rows, as drawn last.
fn rows(cx: &mut App) -> Vec<SidebarItem> {
    let Some(view) = cx
        .try_global::<AppState>()
        .and_then(|s| s.main_view.clone())
    else {
        return vec![];
    };
    view.read(cx).sidebar.read(cx).rows().to_vec()
}

/// The areas under headings, in order, with whether each is open.
fn headings(cx: &mut App) -> Vec<(Area, bool)> {
    rows(cx)
        .iter()
        .filter_map(|r| match r {
            SidebarItem::AreaHeader { area, expanded } => Some((*area, *expanded)),
            _ => None,
        })
        .collect()
}

/// The items listed in `area`, in order.
fn items(area: Area, cx: &mut App) -> Vec<AreaItem> {
    rows(cx)
        .iter()
        .filter_map(SidebarItem::area_item)
        .filter(|i| i.area() == area)
        .cloned()
        .collect()
}

/// The rows above the search field.
fn top(cx: &mut App) -> Vec<TopRow> {
    let Some(view) = cx
        .try_global::<AppState>()
        .and_then(|s| s.main_view.clone())
    else {
        return vec![];
    };
    view.read(cx).sidebar.read(cx).top(cx)
}

fn selection(cx: &mut App) -> Selection {
    cx.global::<AppState>()
        .stores
        .navigation
        .read(cx)
        .selection()
        .clone()
}

fn cursor(cx: &mut App) -> Option<KeyRow> {
    let view = cx.global::<AppState>().main_view.clone()?;
    view.read(cx).sidebar.read(cx).cursor().cloned()
}

async fn call<M: RpcMethod>(params: &M::Params, cx: &mut AsyncApp) -> bool
where
    M::Result: Send + 'static,
{
    let rpc = cx.update(|cx| cx.global::<AppState>().connection.read(cx).rpc());
    match rpc.call::<M>(params).await {
        Ok(_) => true,
        Err(e) => {
            println!("SMOKE note {} failed: {e}", M::NAME);
            false
        }
    }
}

/// Sends `action` to window `main` once it offers it, as a key press or a
/// menu pick meets it; false if it never does. The window answers Go › Back
/// and Forward only with a step to go to, as of the frame it last drew, so
/// Forward is there only once it has drawn the step Back made.
async fn go(main: AnyWindowHandle, action: Box<dyn gpui_kit::Action>, cx: &mut AsyncApp) -> bool {
    let offered = wait_until(cx, Duration::from_secs(5), |cx| {
        main.update(cx, |_, window, cx| {
            window.is_action_available(action.as_ref(), cx)
        })
        .unwrap_or(false)
    })
    .await;
    if offered {
        cx.update(|cx| {
            let _ = main.update(cx, |_, window, cx| window.dispatch_action(action, cx));
        });
    }
    offered
}

/// The sidebar's sections file, as written.
fn sections_file(cx: &mut App) -> String {
    let path = cx
        .global::<AppState>()
        .paths
        .user_data
        .join("sidebar-sections.json");
    std::fs::read_to_string(path).unwrap_or_default()
}

pub async fn run(inputs: &E2eInputs, dir: &Path, cx: &mut AsyncApp) -> bool {
    let Some((url, email, password)) = inputs.owui() else {
        return ok(NO_SERVER, false);
    };
    // An unread message of this run's own in trail-crew: another pass may
    // have read the seed's.
    let trail = inputs.get("OWUI_CHANNEL");
    let posted = trail.as_deref().is_some_and(|t| {
        let text = format!("Sections check {}", run_tag());
        super::channels::peer(inputs.env_path.as_deref(), &["post", t, &text]).is_some()
    });
    let routed = wait_until(cx, Duration::from_secs(90), |cx| {
        current_route(cx) != Route::Unknown
    })
    .await;
    let mut pass = ok("routed", routed);
    pass &= ok("Riley posts a message in trail-crew", posted);
    if cx.update(current_route) != Route::Onboarding {
        pass &= fresh_profile(cx).await;
    }
    pass &= ok("the setup window opened", wait_setup(cx).await.is_some());
    in_setup(cx, |sw, window, cx| {
        sw.onboarding.update(cx, |o, cx| o.choose(window, cx))
    });
    settle(cx, 500).await;
    connect_server(&url, "Lab server", cx).await;
    pass &= wait_route(cx, Route::SignIn, Duration::from_secs(60)).await;
    sign_in_password(&email, &password, cx).await;
    pass &= wait_route(cx, Route::Main, Duration::from_secs(60)).await;
    let Some(main) = wait_main(cx).await else {
        return ok("main window", false);
    };

    // ── Scheduled tasks wait for Settings' Advanced, as on the phone ──
    // The seed's server offers a terminal (owui.sh's "Build box").
    let without = [
        TopRow::Notes,
        TopRow::Workspace,
        TopRow::Calendar,
        TopRow::Terminal,
        TopRow::Channels,
    ];
    let gated = wait_until(cx, Duration::from_secs(60), move |cx| top(cx) == without).await;
    pass &= ok("with Advanced off there is no Scheduled Tasks row", gated);
    cx.update(|cx| {
        let settings = cx.global::<AppState>().stores.app_settings.clone();
        settings.update(cx, |s, cx| {
            s.set(
                conduit_protocol::AppSettingsPatch {
                    advanced_features_enabled: Some(true),
                    ..Default::default()
                },
                cx,
            )
        })
    });

    // ── Top rows and sections, as the capabilities say ────────────────
    // The seed's server offers a terminal (owui.sh's "Build box"), and
    // pins notes.
    let expected = [
        Area::Chats,
        Area::Notes,
        Area::Terminal,
        Area::Channels,
        Area::Workspace,
        Area::Calendar,
        Area::Automations,
    ];
    // No New Chat row (compose is a button); Channels last, its channels
    // listed under it.
    let rows_expected = [
        TopRow::Notes,
        TopRow::Workspace,
        TopRow::Calendar,
        TopRow::ScheduledTasks,
        TopRow::Terminal,
        TopRow::Channels,
    ];
    // Notes keeps its heading (the pinned notes); the chats sit under
    // their own headings (Pinned, the dates), with no Chats heading.
    let listed = [Area::Notes];
    let shown = wait_until(cx, Duration::from_secs(60), |cx| {
        top(cx) == rows_expected
            && headings(cx).iter().map(|(a, _)| *a).collect::<Vec<_>>() == listed
    })
    .await;
    let now: Vec<Area> = cx.update(|cx| headings(cx).iter().map(|(a, _)| *a).collect());
    let now_top = cx.update(top);
    pass &= ok(
        &format!("an Open WebUI admin's top rows ({now_top:?}) and sections ({now:?})"),
        shown,
    );
    let caps = cx.update(|cx| {
        cx.global::<AppState>()
            .stores
            .session
            .read(cx)
            .system_capabilities
            .clone()
    });
    pass &= ok(
        "system.capabilities answers with the account's real flags",
        caps.as_ref().is_some_and(|c| {
            c.notes
                && c.channels
                && c.calendar
                && c.automations
                && c.scheduled_tasks
                && c.workspace_prompts
                && c.folders
                && c.terminal
                && !c.hermes_only
        }),
    );

    // Notes: the section lists the pinned notes only (pins arrive with the
    // sync, a moment after the first list).
    let pinned_only = wait_until(cx, Duration::from_secs(60), |cx| {
        let listed = items(Area::Notes, cx);
        let store = cx.global::<AppState>().stores.areas.read(cx);
        let pinned = store.notes.iter().flatten().filter(|n| n.pinned).count();
        pinned >= 2
            && listed.len() == AREA_FIRST.min(pinned)
            && listed.iter().all(|i| match i {
                AreaItem::Note(id) => store.note(id).is_some_and(|n| n.pinned),
                _ => false,
            })
    })
    .await;
    pass &= ok("the Notes section lists the pinned notes only", pinned_only);
    // Channels: the group with unread messages says how many (this run's
    // message at least).
    let trail_unread = |cx: &mut App| {
        cx.global::<AppState>()
            .stores
            .areas
            .read(cx)
            .channels
            .iter()
            .flatten()
            .find(|c| Some(&c.id) == trail.as_ref())
            .map_or(0, |c| c.unread)
    };
    let unread = wait_until(cx, Duration::from_secs(30), |cx| trail_unread(cx) >= 1).await;
    let unread_now = cx.update(trail_unread);
    pass &= ok(
        &format!("a channel shows its unread count ({unread_now})"),
        unread,
    );
    // A fresh profile has opened no section yet: the row opens the first
    // an admin may manage, Models.
    in_main(cx, |mw, window, cx| {
        mw.sidebar
            .update(cx, |s, cx| s.activate_top(TopRow::Workspace, window, cx))
    });
    let opened = wait_until(cx, Duration::from_secs(10), |cx| {
        selection(cx) == Selection::Area(AreaItem::Workspace(WorkspaceSection::Models))
    })
    .await;
    let now = cx.update(selection);
    pass &= ok(
        &format!("the Workspace row opens Models on a fresh profile ({now:?})"),
        opened,
    );
    pass &= ok(
        "the workspace's sections leave the list",
        cx.update(|cx| items(Area::Workspace, cx)).is_empty() && WorkspaceSection::ALL.len() == 5,
    );
    settle(cx, 600).await;
    shoot_main(dir, "sections", cx).await;
    // The list draws only what is on screen: everything open first (the
    // destinations, Channels' channels, the Notes section), then with
    // Channels closed, every heading in view.
    settle(cx, 600).await;
    shoot_main(dir, "sections-overview", cx).await;
    let controls = ax(main, "sections", dir, cx).await;
    in_main(cx, |mw, _, cx| {
        mw.sidebar
            .update(cx, |s, cx| s.toggle_area(Area::Channels, cx))
    });
    settle(cx, 600).await;
    let headings_ax = ax(main, "sections-headings", dir, cx).await;
    in_main(cx, |mw, _, cx| {
        mw.sidebar
            .update(cx, |s, cx| s.toggle_area(Area::Channels, cx))
    });
    let row_says = |ax: &[String], label: &str, state: &str| {
        ax.iter()
            .any(|c| c.starts_with(&format!("TreeItem:{label}")) && c.contains(state))
    };
    pass &= ok(
        "the sections are headings that say they are open, and Channels says so as a row",
        has(&headings_ax, "Heading", "Notes [expanded]")
            && headings_ax
                .iter()
                .filter(|c| c.starts_with("Heading:") && c.contains("[expanded]"))
                .count()
                >= 2
            && row_says(&headings_ax, "Channels", "collapsed")
            && row_says(&controls, "Channels", "expanded"),
    );
    pass &= ok(
        "the destination rows and an area's rows are labelled tree items",
        has(&controls, "TreeItem", "Notes")
            && has(&controls, "TreeItem", "Scheduled Tasks")
            && has(&controls, "TreeItem", "Channels")
            && has(&controls, "Button", "New Chat")
            && has(&controls, "TreeItem", "Garden plan for spring")
            && has(&controls, "TreeItem", &format!("{unread_now} unread")),
    );

    // ── A heading closes its section, kept per account ────────────────
    in_main(cx, |mw, _, cx| {
        mw.sidebar.update(cx, |s, cx| {
            s.toggle_area(Area::Notes, cx);
            s.toggle_area(Area::Channels, cx);
        })
    });
    let closed = wait_until(cx, Duration::from_secs(5), |cx| {
        headings(cx).contains(&(Area::Notes, false)) && items(Area::Notes, cx).is_empty()
    })
    .await;
    pass &= ok("a heading closes its section", closed);
    let written = wait_until(cx, Duration::from_secs(5), |cx| {
        let text = sections_file(cx);
        text.contains("\"notes\"") && text.contains("\"channels\"") && text.contains("account:")
    })
    .await;
    pass &= ok("what is closed is written for this account", written);
    shoot_main(dir, "sections-collapsed", cx).await;
    settle(cx, 400).await;
    let collapsed_ax = ax(main, "sections-collapsed", dir, cx).await;
    pass &= ok(
        "a closed section's heading says so",
        has(&collapsed_ax, "Heading", "Notes [collapsed]"),
    );

    // ── The keyboard crosses the sections ─────────────────────────────
    // Go › Channels: its row, its channels opened under it.
    in_main(cx, |mw, window, cx| {
        mw.sidebar
            .update(cx, |s, cx| s.go_to_area(Area::Channels, window, cx))
    });
    settle(cx, 300).await;
    pass &= ok(
        "Go to Channels puts the keyboard on its row, its channels open",
        cx.update(cursor) == Some(KeyRow::Top(TopRow::Channels))
            && !cx.update(|cx| items(Area::Channels, cx)).is_empty(),
    );
    press(main, "left", cx);
    let shut = wait_until(cx, Duration::from_secs(5), |cx| {
        items(Area::Channels, cx).is_empty()
    })
    .await;
    pass &= ok("← on Channels closes its list", shut);
    // ↓ from Channels: the closed Notes heading (its rows are hidden).
    press(main, "down", cx);
    settle(cx, 200).await;
    pass &= ok(
        "↓ goes to the section below",
        cx.update(cursor) == Some(KeyRow::Area(Area::Notes)),
    );
    press(main, "right", cx);
    let opened = wait_until(cx, Duration::from_secs(5), |cx| {
        headings(cx).contains(&(Area::Notes, true))
    })
    .await;
    pass &= ok("→ opens a closed section", opened);
    press(main, "right", cx);
    settle(cx, 300).await;
    let on_note = cx.update(cursor);
    // Its first row is a pinned note, which opens.
    pass &= ok(
        &format!("→ again steps into it, and its first row opens ({on_note:?})"),
        matches!(&on_note, Some(KeyRow::Item(AreaItem::Note(_))))
            && on_note.as_ref().and_then(|k| match k {
                KeyRow::Item(item) => Some(Selection::Area(item.clone())),
                _ => None,
            }) == Some(cx.update(selection)),
    );
    press(main, "left", cx);
    settle(cx, 200).await;
    pass &= ok(
        "← goes up to the heading",
        cx.update(cursor) == Some(KeyRow::Area(Area::Notes)),
    );
    press(main, "left", cx);
    let shut = wait_until(cx, Duration::from_secs(5), |cx| {
        headings(cx).contains(&(Area::Notes, false))
    })
    .await;
    pass &= ok("← there closes it", shut);
    in_main(cx, |mw, _, cx| {
        mw.sidebar.update(cx, |s, cx| s.key(ListKey::Right, cx))
    });
    settle(cx, 300).await;
    // Go › Chats: its first chat outside the folders (the chats sit under
    // their own headings); ↑ then ↓ comes back to it.
    in_main(cx, |mw, window, cx| {
        mw.sidebar
            .update(cx, |s, cx| s.go_to_area(Area::Chats, window, cx))
    });
    settle(cx, 200).await;
    let first_chat = cx.update(cursor);
    press(main, "up", cx);
    settle(cx, 200).await;
    let above = cx.update(cursor);
    press(main, "down", cx);
    settle(cx, 200).await;
    pass &= ok(
        &format!("↓ from the row above the chats comes back to the first ({above:?})"),
        matches!(&first_chat, Some(KeyRow::Chat(_)))
            && above.is_some()
            && above != first_chat
            && cx.update(cursor) == first_chat,
    );
    // ↑ from the list's first section: up onto the destination rows,
    // Channels (the last) first, which opens nothing.
    in_main(cx, |mw, window, cx| {
        mw.sidebar
            .update(cx, |s, cx| s.go_to_area(Area::Notes, window, cx))
    });
    settle(cx, 200).await;
    for _ in 0..40 {
        if matches!(cx.update(cursor), Some(KeyRow::Top(_))) {
            break;
        }
        press(main, "up", cx);
        settle(cx, 150).await;
    }
    settle(cx, 300).await;
    pass &= ok(
        "↑ from the list's first section reaches the destination rows",
        cx.update(cursor) == Some(KeyRow::Top(TopRow::Channels)),
    );
    let up_ax = ax(main, "sections-top-row-focus", dir, cx).await;
    pass &= ok(
        "the screen reader's focus follows ↑ onto the Channels row",
        up_ax
            .iter()
            .any(|c| c.starts_with("TreeItem:Channels") && c.contains("focused")),
    );
    press(main, "home", cx);
    settle(cx, 200).await;
    pass &= ok(
        "Home goes to the first destination, Notes, which opens its pane",
        cx.update(cursor) == Some(KeyRow::Top(TopRow::Notes))
            && cx.update(selection) == Selection::Area(AreaItem::AllNotes),
    );
    shoot_main(dir, "sections-keyboard", cx).await;

    // ── Links open the item's pane ────────────────────────────────────
    if let Some(note) = inputs.get("OWUI_NOTE") {
        shell_links(&[&format!("conduit://note/{note}")], cx);
        let shown = wait_until(cx, Duration::from_secs(10), |cx| {
            selection(cx) == Selection::Area(AreaItem::Note(note.clone()))
        })
        .await;
        pass &= ok("conduit://note/<id> opens the note's pane", shown);
        let title = in_main(cx, |mw, _, cx| mw.area_pane.read(cx).title(cx)).flatten();
        pass &= ok(
            &format!("the pane names the note ({title:?})"),
            title.as_deref() == Some("Garden plan for spring"),
        );
        settle(cx, 400).await;
        shoot_main(dir, "sections-note-pane", cx).await;
        let pane_ax = ax(main, "sections-note-pane", dir, cx).await;
        pass &= ok(
            "the pane's title is a heading",
            has(&pane_ax, "Heading", "Garden plan for spring"),
        );
    } else {
        pass &= ok("OWUI_NOTE in the env file (owui.sh reset)", false);
    }
    if let Some(channel) = inputs.get("OWUI_CHANNEL") {
        shell_links(&[&format!("conduit://channel/{channel}")], cx);
        let shown = wait_until(cx, Duration::from_secs(10), |cx| {
            selection(cx) == Selection::Area(AreaItem::Channel(channel.clone()))
        })
        .await;
        pass &= ok("conduit://channel/<id> opens the channel's pane", shown);
        shoot_main(dir, "sections-channel-pane", cx).await;
    }

    // ── Go › Back and Forward ─────────────────────────────────────────
    let dispatch = |action: Box<dyn gpui_kit::Action>, handle: AnyWindowHandle, cx: &mut App| {
        let _ = handle.update(cx, |_, window, cx| window.dispatch_action(action, cx));
    };
    let back = go(main, Box::new(crate::actions::GoBack), cx).await
        && wait_until(cx, Duration::from_secs(5), |cx| {
            matches!(selection(cx), Selection::Area(AreaItem::Note(_)))
        })
        .await;
    pass &= ok("Back shows the note again", back);
    let forward = go(main, Box::new(crate::actions::GoForward), cx).await
        && wait_until(cx, Duration::from_secs(5), |cx| {
            matches!(selection(cx), Selection::Area(AreaItem::Channel(_)))
        })
        .await;
    pass &= ok("Forward shows the channel again", forward);
    let menus = cx.update(|cx| crate::menus::menu_state(cx));
    pass &= ok(
        "the Go menu lists the sections and can go back",
        menus.areas == expected && menus.can_go_back && !menus.can_go_forward,
    );
    cx.update(|cx| dispatch(Box::new(crate::actions::GoToSection { index: 1 }), main, cx));
    settle(cx, 300).await;
    pass &= ok(
        "⌘1 goes to the first section, Chats, as in 0.2.0: its first chat",
        matches!(cx.update(cursor), Some(KeyRow::Chat(_))),
    );
    // Notes keeps ⌘2 and opens every note, with the keyboard (and the
    // screen reader's focus) on its row.
    cx.update(|cx| dispatch(Box::new(crate::actions::GoToSection { index: 2 }), main, cx));
    settle(cx, 300).await;
    pass &= ok(
        "⌘2 opens every note, the keyboard on the Notes row",
        cx.update(cursor) == Some(KeyRow::Top(TopRow::Notes))
            && cx.update(selection) == Selection::Area(AreaItem::AllNotes),
    );
    let go_ax = ax(main, "sections-go-notes", dir, cx).await;
    pass &= ok(
        "the screen reader's focus is on the Notes row",
        go_ax
            .iter()
            .any(|c| c.starts_with("TreeItem:Notes") && c.contains("focused")),
    );

    // ── Lists follow notes.changed and channels.changed ───────────────
    let saved = call::<methods::NotesSave>(
        &NoteSave {
            id: None,
            title: "Kite knots".into(),
            ops: None,
            markdown: None,
            page_id: None,
            base_ops: None,
            account_id: None,
        },
        cx,
    )
    .await;
    let appeared = saved
        && wait_until(cx, Duration::from_secs(30), |cx| {
            cx.global::<AppState>()
                .stores
                .areas
                .read(cx)
                .notes
                .iter()
                .flatten()
                .any(|n| n.title == "Kite knots")
        })
        .await;
    pass &= ok("a note saved elsewhere appears (notes.changed)", appeared);
    let made = call::<methods::ChannelsSave>(
        &ChannelEdit {
            id: None,
            name: "seed-swap".into(),
            description: Some("Swapping saved seeds.".into()),
            private: false,
        },
        cx,
    )
    .await;
    let listed = made
        && wait_until(cx, Duration::from_secs(30), |cx| {
            cx.global::<AppState>()
                .stores
                .areas
                .read(cx)
                .channels
                .iter()
                .flatten()
                .any(|c| c.name == "seed-swap")
        })
        .await;
    pass &= ok(
        "a channel made elsewhere appears (channels.changed)",
        listed,
    );

    // ── Hermes on and off: its section comes and goes ─────────────────
    match (inputs.get("FAKE_HERMES_URL"), inputs.get("FAKE_HERMES_KEY")) {
        (Some(base_url), Some(key)) => {
            let edit = |enabled: bool| -> HermesSettingsEdit {
                serde_json::from_value(serde_json::json!({
                    "enabled": enabled,
                    "baseUrl": base_url,
                    "apiKey": key,
                }))
                .expect("a Hermes edit")
            };
            pass &= ok(
                "Hermes switched on",
                call::<methods::HermesSaveSettings>(&edit(true), cx).await,
            );
            // A history of its own: the switcher at the bottom left picks
            // it; the account's list holds no Hermes heading.
            let shown = |cx: &mut App| -> Option<History> {
                cx.try_global::<AppState>()
                    .and_then(|s| s.main_view.clone())
                    .and_then(|v| v.read(cx).sidebar.read(cx).shown_history(cx))
            };
            let added = wait_until(cx, Duration::from_secs(30), |cx| shown(cx).is_some()).await;
            pass &= ok(
                "Hermes is a history beside the account's, not a section after its chats \
                 (capabilities.changed)",
                added
                    && cx.update(shown) == Some(History::Chats)
                    && !cx.update(headings).iter().any(|(a, _)| *a == Area::Hermes),
            );
            // The backend switcher: each backend a labelled radio button
            // (the dump lists controls, not their group).
            settle(cx, 400).await;
            let switcher_ax = ax(main, "sections-switcher", dir, cx).await;
            pass &= ok(
                "the backend switcher's backends are labelled radio buttons",
                switcher_ax
                    .iter()
                    .filter(|c| c.starts_with("RadioButton:"))
                    .count()
                    == 2
                    && has(&switcher_ax, "RadioButton", "Open WebUI")
                    && has(&switcher_ax, "RadioButton", "Hermes"),
            );
            // Go › Hermes: its list, bare, shaped as Hermes Desktop's: the
            // connection in use atop (which comes with the connection list
            // a moment after); beside the account, Scheduled Agents (when
            // the connection runs them) and Hidden Chats lead it; then the
            // conversations under their heading.
            in_main(cx, |mw, window, cx| {
                mw.sidebar
                    .update(cx, |s, cx| s.go_to_area(Area::Hermes, window, cx))
            });
            // The first row after the destination rows, which lead the
            // list on either side.
            let switcher = wait_until(cx, Duration::from_secs(30), |cx| {
                matches!(
                    rows(cx)
                        .iter()
                        .find(|r| !matches!(r, SidebarItem::Top { .. })),
                    Some(SidebarItem::HermesConnection { .. })
                )
            })
            .await;
            pass &= ok(
                "Go › Hermes shows Hermes's list, the connection in use atop",
                switcher && cx.update(shown) == Some(History::Hermes),
            );
            settle(cx, 800).await;
            let laid = cx.update(rows);
            pass &= ok(
                "Hermes's list has no heading of its own",
                !laid
                    .iter()
                    .any(|r| matches!(r, SidebarItem::AreaHeader { .. })),
            );
            let at = |want: &dyn Fn(&AreaItem) -> bool| {
                laid.iter().position(|r| r.area_item().is_some_and(want))
            };
            let jobs = at(&|i| *i == AreaItem::HermesJobs);
            // The first conversation: a pinned one sits above the heading.
            let first_chat = laid.iter().position(|r| {
                matches!(r, SidebarItem::AreaRow(row)
                    if matches!(row.item, AreaItem::HermesSession(_)) && !row.pinned)
            });
            pass &= ok(
                &format!("Scheduled Agents sits above the chats ({jobs:?} before {first_chat:?})"),
                match (jobs, first_chat) {
                    (Some(j), Some(c)) => j < c,
                    _ => true,
                },
            );
            let hidden = at(&|i| *i == AreaItem::HermesHidden);
            let conversations = laid.iter().position(|r| {
                matches!(
                    r,
                    SidebarItem::HermesGroup {
                        group: HermesGroup::Conversations,
                        ..
                    }
                )
            });
            pass &= ok(
                &format!(
                    "Hidden Chats leads the list, above Conversations \
                     ({hidden:?} before {conversations:?})"
                ),
                matches!((hidden, conversations), (Some(h), Some(c)) if h < c),
            );
            pass &= ok(
                "every conversation comes after the Conversations heading",
                first_chat.is_none_or(|c| conversations.is_some_and(|v| v < c)),
            );
            shoot_main(dir, "sections-hermes", cx).await;
            pass &= ok(
                "Hermes switched off",
                call::<methods::HermesSaveSettings>(&edit(false), cx).await,
            );
            let gone = wait_until(cx, Duration::from_secs(30), |cx| {
                shown(cx).is_none()
                    && !rows(cx)
                        .iter()
                        .any(|r| matches!(r, SidebarItem::HermesConnection { .. }))
            })
            .await;
            pass &= ok("and goes when it is off, with the switcher", gone);
        }
        _ => pass &= ok("FAKE_HERMES_URL and FAKE_HERMES_KEY in the env file", false),
    }

    // Open everything again for whoever runs next on this profile.
    in_main(cx, |mw, _, cx| {
        mw.sidebar.update(cx, |s, cx| {
            if s.area_collapsed(Area::Channels, cx) {
                s.toggle_area(Area::Channels, cx);
            }
            if s.area_collapsed(Area::Notes, cx) {
                s.toggle_area(Area::Notes, cx);
            }
        })
    });
    settle(cx, 500).await;
    pass
}
