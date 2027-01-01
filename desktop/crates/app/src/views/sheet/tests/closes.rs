//! Which change of the accounts a sheet closes with.

use conduit_protocol::{AccessResourceKind, AccountList, PersonalKind};
use gpui_kit::{TestAppContext, VisualTestContext};

use super::*;
use crate::stores::Stores;
use crate::stores::accounts::tests::{other, two};
use crate::views::sheet::bench::libre_chat;
use crate::views::{
    access_sheet, calendar, channels, chat, chat_settings, direct, folder_settings,
    hermes_room_sheets, settings, tasks, valves, workspace,
};

/// Whose a sheet is.
#[derive(Clone, Copy, PartialEq)]
enum Whose {
    /// The account's in charge.
    InCharge,
    /// Of Hermes's rooms, whose store goes by the Open WebUI account in use.
    Rooms,
    /// This computer's.
    Nobodys,
}

type Open = Box<dyn Fn(Stores, &mut Window, &mut App)>;

fn with<V: SheetBody>(
    build: impl Fn(Stores, &mut Window, &mut Context<V>) -> V + Clone + 'static,
) -> Open {
    Box::new(move |stores, window, cx| {
        let build = build.clone();
        open(window, 480., cx, move |window, cx| {
            build(stores, window, cx)
        });
    })
}

fn sheets() -> Vec<(&'static str, Whose, Open)> {
    use Whose::{InCharge, Nobodys, Rooms};
    let direct = |open_web_ui: bool| -> Open {
        Box::new(move |s, w, cx| {
            direct::editor::DirectEditorSheet::open(
                s,
                None,
                open_web_ui,
                Rc::new(|_: &mut App| {}),
                w,
                cx,
            );
        })
    };
    vec![
        (
            "default parameters",
            InCharge,
            Box::new(chat_settings::open_defaults),
        ),
        (
            "folder settings",
            InCharge,
            Box::new(|s, w, cx| folder_settings::open(s, "f1", w, cx)),
        ),
        (
            "tool settings",
            InCharge,
            with(|s, w, cx| {
                let tool = serde_json::json!({"kind": "tool", "id": "t1", "label": "Tides"});
                let targets = vec![serde_json::from_value(tool).unwrap()];
                valves::ValvesSheet::new(s, targets, w, cx)
            }),
        ),
        (
            "a workspace tool's settings",
            InCharge,
            with(|s, w, cx| {
                let (id, name) = ("t1".into(), "Tides".into());
                valves::ValvesSheet::for_tool(s, id, name, true, true, w, cx)
            }),
        ),
        (
            "access",
            InCharge,
            with(|s, w, cx| {
                let (id, name) = ("f1".into(), "Maps".into());
                access_sheet::AccessSheet::new(s, AccessResourceKind::Folder, id, name, w, cx)
            }),
        ),
        (
            "Share Chat",
            InCharge,
            Box::new(|s, w, cx| {
                chat::sheets::open(w, 480., 356., "Share", cx, move |w, cx| {
                    chat::share_sheet::ShareSheet::new(s, "c1".into(), w, cx)
                });
            }),
        ),
        (
            "New Calendar",
            InCharge,
            Box::new(calendar::new_calendar::open),
        ),
        (
            "an event",
            InCharge,
            Box::new(|s, w, cx| calendar::event_sheet::open(s, "k1".into(), w, cx)),
        ),
        (
            "the event editor",
            InCharge,
            Box::new(|s, w, cx| calendar::editor::open(s, None, None, w, cx)),
        ),
        (
            "the task editor",
            InCharge,
            Box::new(|s, w, cx| tasks::editor::open(s, None, w, cx)),
        ),
        ("New Channel", InCharge, Box::new(channels::form::open_new)),
        (
            "a channel's members",
            InCharge,
            Box::new(|s, w, cx| channels::members::open(s, "c1".into(), w, cx)),
        ),
        (
            "a form of the workspace",
            InCharge,
            Box::new(|s, w, cx| {
                let run: workspace::sheets::SheetRun =
                    Rc::new(|_, _| gpui_kit::Task::ready(Ok(())));
                let (title, save) = ("New Folder".into(), "Save".into());
                workspace::sheets::open_form(s, title, None, save, vec![], run, w, cx);
            }),
        ),
        (
            "a prompt's comparison",
            InCharge,
            Box::new(|s, w, cx| {
                let diff = serde_json::from_value(serde_json::json!({"lines": ["+Plan"]}));
                workspace::sheets::open_diff(&s, diff.unwrap(), w, cx)
            }),
        ),
        ("a connection kept in the account", InCharge, direct(true)),
        (
            "a notification destination",
            InCharge,
            Box::new(|s, w, cx| {
                let (owner, events) = ("w1".into(), vec![]);
                settings::webhook_editor::WebhookEditorSheet::open(
                    s,
                    owner,
                    events,
                    None,
                    Rc::new(|_, _: &mut App| {}),
                    w,
                    cx,
                );
            }),
        ),
        (
            "a personal connection",
            InCharge,
            Box::new(|s, w, cx| {
                let (owner, kind) = ("p1".into(), PersonalKind::ToolServer);
                settings::connection_editor::ConnectionEditorSheet::open(
                    s,
                    owner,
                    kind,
                    None,
                    Rc::new(|_, _: &mut App| {}),
                    w,
                    cx,
                );
            }),
        ),
        ("a connection of this computer", Nobodys, direct(false)),
        (
            "New Room",
            Rooms,
            with(hermes_room_sheets::CreateRoomSheet::new),
        ),
        (
            "a room",
            Rooms,
            Box::new(|s, w, cx| hermes_room_sheets::open_info(s, "r1", false, w, cx)),
        ),
    ]
}

/// A sheet closes once the account it belongs to is in charge no longer, and with no
/// other change: not as the accounts are read again, as after conduitd started anew.
#[gpui_kit::test]
fn a_sheet_closes_with_the_account_it_belongs_to(cx: &mut TestAppContext) {
    use Whose::{InCharge, Rooms};
    let nobody = || AccountList {
        active_account_id: None,
        ..two()
    };
    let changes: [(&str, AccountList, AccountList, &[Whose]); 6] = [
        ("the same again", two(), two(), &[]),
        ("another", two(), other(), &[InCharge, Rooms]),
        ("LibreChat's", two(), libre_chat("l"), &[InCharge, Rooms]),
        ("nobody", two(), nobody(), &[InCharge, Rooms]),
        (
            "LibreChat's same again",
            libre_chat("l"),
            libre_chat("l"),
            &[],
        ),
        (
            "LibreChat's other",
            libre_chat("l"),
            libre_chat("m"),
            &[InCharge],
        ),
    ];
    let mut wrong = vec![];
    for (name, whose, open) in sheets() {
        for (change, before, after, closes) in &changes {
            let (_daemon, stores, vcx) = bench::bench(cx);
            stores
                .accounts
                .update(vcx, |a, cx| a.adopt(before.clone(), cx));
            let s = stores.clone();
            vcx.update(|window, cx| open(s, window, cx));
            vcx.run_until_parked();
            let up = |vcx: &mut VisualTestContext| vcx.update(|_, cx| is_open(cx));
            assert!(up(vcx), "{name} doesn't open");
            stores.accounts.update(vcx, |a, cx| a.reset(cx));
            vcx.run_until_parked();
            if !up(vcx) {
                wrong.push(format!("{name}, {change}: closed as they are read"));
            }
            stores
                .accounts
                .update(vcx, |a, cx| a.adopt(after.clone(), cx));
            vcx.run_until_parked();
            if up(vcx) == closes.contains(&whose) {
                wrong.push(format!("{name}, {change}: still up: {}", up(vcx)));
            }
            vcx.update(|_, cx| dismiss(cx));
            vcx.run_until_parked();
        }
    }
    assert!(wrong.is_empty(), "{wrong:#?}");
}
