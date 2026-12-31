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

/// The images per request are there at once; a connection that names its models
/// later is told of, and their context limits come then.
#[gpui_kit::test]
fn the_images_are_there_before_a_connection_names_its_models(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let scratch = crate::temp_dir_kept_for_test();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        Stores::for_test(daemon.rpc(), &scratch, cx)
    });
    let images = DirectOptions {
        images_per_request: 10,
        images_per_request_choices: vec![1, 10],
        context_limit_choices: vec![4096],
        ..Default::default()
    };
    daemon.returns::<methods::DirectReload>(DirectConnectionList::default());
    daemon.returns::<methods::DirectOptions>(images.clone());
    let connection = stores.connection.clone();
    let (pane, vcx) = cx.add_window_view(move |window, cx| DirectPane::new(stores, window, cx));
    vcx.run_until_parked();
    let shown = |vcx: &mut gpui_kit::VisualTestContext| {
        pane.read_with(vcx, |p, _| {
            p.options
                .as_ref()
                .map(|o| (o.images_per_request, o.context_models.len()))
        })
    };
    assert_eq!(shown(vcx), Some((10, 0)));

    daemon.returns::<methods::DirectOptions>(DirectOptions {
        context_models: vec![conduit_protocol::DirectContextModel {
            id: "direct:shed:reef".into(),
            name: "reef".into(),
            connection: Some("Shed".into()),
            limit: 4096,
            ollama: false,
            logo: None,
        }],
        ..images
    });
    connection.update(vcx, |_, cx| {
        cx.emit(ConnectionEvent::Daemon(Box::new(Event::ModelsChanged)))
    });
    vcx.run_until_parked();
    assert_eq!(shown(vcx), Some((10, 1)));
}
