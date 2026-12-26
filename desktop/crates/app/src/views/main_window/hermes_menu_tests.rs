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
