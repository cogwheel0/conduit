//! What the server says later pushes nothing down.

use conduit_protocol::methods;
use gpui_kit::TestAppContext;

use super::*;
use crate::stores::rpc::fake::FakeDaemon;

/// The server's own connections, read later, leave this Mac's in place.
#[gpui_kit::test]
fn the_servers_connections_leave_this_macs_in_place(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let scratch = crate::temp_dir_kept_for_test();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        Stores::for_test(daemon.rpc(), &scratch, cx)
    });
    let list = |servers: usize| DirectConnectionList {
        open_web_ui_available: true,
        connections: (0..servers)
            .map(|n| {
                serde_json::from_value(serde_json::json!({
                    "id": format!("server-{n}"),
                    "name": format!("Greenhouse {n}"),
                    "kind": "openai",
                    "baseUrl": "https://greenhouse.example/v1",
                    "openWebUi": true,
                }))
                .expect("a synthetic connection")
            })
            .collect(),
        ..Default::default()
    };
    daemon.returns::<methods::DirectReload>(list(0));
    let (pane, vcx) = cx.add_window_view(move |window, cx| DirectPane::new(stores, window, cx));
    let add = |vcx: &mut gpui_kit::VisualTestContext| {
        vcx.run_until_parked();
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        vcx.debug_bounds("direct-add-button")
            .expect("this Mac's Add")
    };
    let before = add(vcx);
    pane.update(vcx, |p, cx| {
        p.adopt_list(list(3), p.history_writes);
        cx.notify();
    });
    assert_eq!(add(vcx), before);
    assert!(vcx.debug_bounds("direct-add-owui-more-button").is_some());
}
