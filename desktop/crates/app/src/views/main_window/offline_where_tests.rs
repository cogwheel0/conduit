//! The account's server is away: which pages say so, and where Send waits.

use conduit_protocol::methods;
use gpui_kit::{TestAppContext, VisualTestContext};
use serde_json::json;

use super::area_toasts_tests::{connect, drawn, server};
use super::*;
use crate::stores::rpc::fake::FakeDaemon;

const AFAR: &str = "https://hermes.example";
const HERE: &str = "http://localhost:8642";

/// Said where the page needs the server. A page with a server of its own misses only the
/// network, and one that talks to this computer nothing; Send agrees with that.
#[gpui_kit::test]
fn a_server_that_is_away_is_news_only_where_it_is_needed(cx: &mut TestAppContext) {
    let daemon = FakeDaemon::new();
    let picked = std::sync::Arc::new(std::sync::Mutex::new(String::new()));
    let selected = picked.clone();
    daemon.on::<methods::ModelsList>(move |_| {
        let own = |id: &str| json!({"id": id, "name": "Tern", "fromDevice": true});
        Ok(json!({"selectedId": *selected.lock().unwrap(), "models": [
            {"id": "kestrel", "name": "Kestrel"},
            // Kept by the server, which passes its messages on.
            {"id": "direct:p9:reed", "name": "Reed", "connection": "Shed"},
            own("direct:afar:tern"), own("direct:here:tern"), own("direct:late:tern"),
            own("direct:apple-pcc:tern"), own("direct:apple-on-device:tern"),
        ]}))
    });
    daemon.on::<methods::ChatsGet>(|asked| {
        Ok(
            json!({"chat": {"readOnly": false, "messages": [], "summary": {
                "id": asked["id"], "title": "Tides", "updatedAtMs": 1, "pinned": false,
                "archived": false, "tags": [], "shared": false, "readOnly": false,
            }}}),
        )
    });
    let (stores, view, vcx) = super::chat_menu_tests::bench(&daemon, cx);
    connect(&stores, vcx);
    server("reachable", &stores, &view, vcx);
    let connection = |id: &str, address: &str| {
        json!({"id": id, "name": id, "kind": "openai", "baseUrl": address,
            "apiMode": "chat", "enabled": true})
    };
    let direct: conduit_protocol::DirectConnectionList = serde_json::from_value(json!({
        "connections": [
            connection("afar", "https://models.example/v1"),
            connection("here", "http://127.0.0.1:11434/v1"),
        ],
    }))
    .unwrap();

    let chat = |id: &str| Selection::Chat(id.into());
    let room = || Selection::Area(AreaItem::HermesRoom("r1".into()));
    // (page, its model and an `@` one, Hermes's address, said online, said without a network)
    for (n, (page, model, hermes, online, no_network)) in [
        (chat("c0"), "kestrel", AFAR, true, true),
        (chat("c1"), "direct:p9:reed", AFAR, true, true),
        (chat("c2"), "direct:afar:tern", AFAR, false, true),
        (chat("c3"), "direct:apple-pcc:tern", AFAR, false, true),
        (chat("c4"), "direct:here:tern", AFAR, false, false),
        (
            chat("c5"),
            "direct:apple-on-device:tern",
            AFAR,
            false,
            false,
        ),
        (chat("c6"), "kestrel @hermes:agent:fern", AFAR, false, true),
        (chat("c7"), "kestrel @hermes:agent:fern", HERE, false, false),
        (chat("c8"), "direct:here:tern @kestrel", HERE, true, true),
        (chat("local:hermes_s1"), "kestrel", AFAR, false, true),
        (chat("local:hermes_s2"), "kestrel", HERE, false, false),
        (room(), "kestrel", AFAR, false, true),
        (room(), "kestrel", HERE, false, false),
        (
            Selection::Area(AreaItem::Calendar),
            "kestrel",
            HERE,
            true,
            true,
        ),
    ]
    .into_iter()
    .enumerate()
    {
        let case = format!("{n}: {page:?}, {model}, {hermes}");
        let (model, mentioned) = model
            .split_once(" @")
            .map_or((model, None), |(m, at)| (m, Some(at)));
        *picked.lock().unwrap() = model.into();
        stores.session.update(vcx, |s, cx| {
            s.direct = Some(direct.clone());
            s.hermes = serde_json::from_value(json!({
                "enabled": true, "usable": true, "baseUrl": hermes, "mode": "desktop",
            }))
            .ok();
            assert!(s.hermes.is_some());
            cx.notify();
        });
        stores.navigation.update(vcx, |nav, cx| match &page {
            Selection::Chat(id) => nav.open(id.clone(), cx),
            Selection::Area(item) => nav.open_item(item.clone(), cx),
            Selection::New { .. } => unreachable!(),
        });
        drawn(&view, vcx);
        if let Some(id) = mentioned {
            let store = view.read_with(vcx, |w, cx| w.chat_pane.read(cx).composer_store.clone());
            let model = json!({"id": id, "name": "Fern", "fromDevice": id.starts_with("direct:")});
            store.update(vcx, |c, cx| {
                c.set_mention(serde_json::from_value(model).ok(), cx)
            });
            assert!(store.read_with(vcx, |c, _| c.mention.is_some()));
        }
        for (network, said) in [(true, online), (false, no_network)] {
            stores
                .connection
                .update(vcx, |c, cx| c.set_online(network, cx));
            server("unreachable", &stores, &view, vcx);
            let shown = vcx.debug_bounds("banner").is_some();
            assert_eq!(shown, said, "{case}, network {network}");
            if matches!(page, Selection::Chat(_)) {
                let waits = view.read_with(vcx, |w, cx| {
                    let pane = w.chat_pane.read(cx);
                    pane.composer.read(cx).offline
                });
                assert_eq!(waits, !network && no_network, "{case}, network {network}");
            }
        }
        stores
            .connection
            .update(vcx, |c, cx| c.set_online(true, cx));
        server("reachable", &stores, &view, vcx);
        assert!(vcx.debug_bounds("banner").is_none(), "{case}");
    }

    // The address comes, or is another one, once the composer has settled.
    for (id, model) in [("c9", "direct:late:tern"), ("local:hermes_s3", "kestrel")] {
        *picked.lock().unwrap() = model.into();
        let at = |address: Option<&str>, vcx: &mut VisualTestContext| {
            stores.session.update(vcx, |s, cx| {
                let connections: Vec<_> = (address.iter())
                    .map(|address| connection("late", address))
                    .collect();
                s.direct = serde_json::from_value(json!({"connections": connections})).ok();
                s.hermes = address.and_then(|address| {
                    let hermes = json!({"enabled": true, "usable": true, "mode": "desktop",
                        "baseUrl": address});
                    serde_json::from_value(hermes).ok()
                });
                cx.notify();
            });
            drawn(&view, vcx);
        };
        at(None, vcx);
        stores
            .navigation
            .update(vcx, |nav, cx| nav.open(id.to_string(), cx));
        drawn(&view, vcx);
        stores
            .connection
            .update(vcx, |c, cx| c.set_online(false, cx));
        server("unreachable", &stores, &view, vcx);
        for (address, waits) in [(None, true), (Some(HERE), false), (Some(AFAR), true)] {
            at(address, vcx);
            let said = vcx.debug_bounds("banner").is_some();
            let sends =
                view.read_with(vcx, |w, cx| !w.chat_pane.read(cx).composer.read(cx).offline);
            assert_eq!((said, sends), (waits, !waits), "{id} at {address:?}");
        }
        stores
            .connection
            .update(vcx, |c, cx| c.set_online(true, cx));
    }
}
