//! A Hermes session's menu names the connection its row was read from: another
//! gateway in use by the time of the pick can have a session of the same id.

use conduit_protocol::{HermesSessionDto, HermesSessions, methods};
use gpui_kit::{Action, TestAppContext, VisualTestContext};
use serde_json::Value;

use super::*;
use crate::stores::rpc::fake::FakeDaemon;
use crate::views::hermes_sessions::{self, HermesCommand, HermesMenu};

fn listed(connection: &str) -> HermesSessions {
    let session: HermesSessionDto = serde_json::from_value(serde_json::json!({
        "id": "s1",
        "chatId": "local:hermes_s1",
        "title": "Ferry times",
        "connection": connection,
    }))
    .unwrap();
    HermesSessions {
        sessions: vec![session],
        ..Default::default()
    }
}

fn pick(stores: &Stores, command: HermesCommand, vcx: &mut VisualTestContext) -> Box<dyn Action> {
    let session = vcx.update(|_, cx| hermes_sessions::listed(stores, "s1", cx));
    Box::new(HermesMenu { session, command })
}

#[gpui_kit::test]
fn a_menu_acts_on_its_rows_connection(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let (stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
    stores.session.update(vcx, |s, cx| {
        s.system_capabilities = Some(conduit_protocol::Capabilities {
            hermes: true,
            ..Default::default()
        });
        cx.notify();
    });
    let adopt = |connection: &str, vcx: &mut VisualTestContext| {
        stores
            .areas
            .update(vcx, |a, cx| a.adopt_hermes(listed(connection), cx));
        vcx.run_until_parked();
    };
    type Calls = fn(&FakeDaemon) -> Vec<Value>;
    let updates: Calls = |d| d.calls::<methods::HermesSessionsUpdate>();
    let cases: [(HermesCommand, Calls); 5] = [
        (HermesCommand::Pin, updates),
        (HermesCommand::Archive, updates),
        (HermesCommand::Fork, |d| {
            d.calls::<methods::HermesForkSession>()
        }),
        (HermesCommand::Delete, |d| {
            d.calls::<methods::HermesDeleteSession>()
        }),
        (HermesCommand::Rename, |d| {
            d.calls::<methods::HermesRenameSession>()
        }),
    ];
    for (command, calls) in cases {
        adopt("run1:2", vcx);
        let action = pick(&stores, command, vcx);
        adopt("run1:3", vcx);
        vcx.update(|window, cx| window.dispatch_action(action, cx));
        vcx.run_until_parked();
        if command == HermesCommand::Rename {
            vcx.simulate_input("Regatta");
            view.read_with(vcx, |v, _| v.sidebar.clone())
                .update_in(vcx, |s, window, cx| s.commit_rename(window, cx));
            vcx.run_until_parked();
        }
        let sent = calls(&daemon);
        let sent = sent
            .last()
            .unwrap_or_else(|| panic!("{command:?}: nothing asked"));
        assert_eq!(
            (&sent["id"], &sent["connection"]),
            (&Value::from("s1"), &Value::from("run1:2")),
            "{command:?}"
        );
    }
}

/// The open Hermes chat is deleted: the new chat in its place is one with
/// Hermes while the sidebar shows Hermes's list, as its own button starts one,
/// and the usual one while it shows the account's.
#[gpui_kit::test]
fn the_new_chat_after_a_deleted_hermes_chat_is_the_lists(cx: &mut TestAppContext) {
    use crate::stores::composer::HERMES_DEFAULT_AGENT;
    use crate::stores::navigation::{AreaItem, Selection};
    for (section, hermes) in [(2, true), (1, false)] {
        let daemon = FakeDaemon::new();
        let (stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
        vcx.update(|_, cx| cx.set_global(crate::shell::sheet::AutoAnswer(Some(true))));
        daemon.returns::<methods::HermesDeleteSession>(conduit_protocol::HermesSessions::default());
        stores.session.update(vcx, |s, cx| {
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                hermes: true,
                ..Default::default()
            });
            cx.notify();
        });
        stores.areas.update(vcx, |a, cx| {
            a.adopt_hermes(
                serde_json::from_value(serde_json::json!({"sessions": [
                    {"id": "s1", "chatId": "local:hermes_s1", "title": "Tide tables"},
                ]}))
                .unwrap(),
                cx,
            )
        });
        stores.navigation.update(vcx, |n, cx| {
            n.open_item(AreaItem::HermesSession("s1".into()), cx)
        });
        vcx.run_until_parked();
        view.update_in(vcx, |v, window, cx| v.go_to_section(section, window, cx));
        vcx.run_until_parked();
        let before = daemon.calls::<methods::ModelsSelect>().len();
        vcx.update(|window, cx| {
            let session = conduit_protocol::HermesSessionRef {
                id: "s1".into(),
                connection: None,
            };
            hermes_sessions::run(&stores, &session, HermesCommand::Delete, window, cx)
        });
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesDeleteSession>().len(), 1);
        stores.navigation.read_with(vcx, |n, _| {
            assert_eq!(n.selection(), &Selection::New { temporary: false })
        });
        let picks = daemon.calls::<methods::ModelsSelect>().split_off(before);
        let picked: Vec<_> = picks.iter().map(|p| p["id"].as_str().unwrap()).collect();
        let wanted: &[&str] = if hermes { &[HERMES_DEFAULT_AGENT] } else { &[] };
        assert_eq!(picked, wanted, "section {section}");
    }
}
