use super::*;

#[test]
fn page_messages_are_read_strictly() {
    assert_eq!(
        page_message(r#"{"type":"height","height":412.5}"#),
        Some(PageMessage::Height(412.5))
    );
    assert_eq!(page_message(r#"{"type":"height","height":-1}"#), None);
    assert_eq!(
        page_message(r#"{"type":"open","url":"https://example.com/a"}"#),
        Some(PageMessage::Open("https://example.com/a".into()))
    );
    assert_eq!(
        page_message(r#"{"type":"escape"}"#),
        Some(PageMessage::Escape)
    );
    assert_eq!(
        page_message(r#"{"type":"part","top":640.5}"#),
        Some(PageMessage::Part(640.5))
    );
    for top in ["\"640\"", "null", "1e999"] {
        let body = format!("{{\"type\":\"part\",\"top\":{top}}}");
        assert_eq!(page_message(&body), None, "{top}");
    }
    assert_eq!(
        page_message(r#"{"type":"open","url":"file:///etc/hosts"}"#),
        None
    );
    assert_eq!(
        page_message(r#"{"type":"sendMessage","text":"Show June"}"#),
        Some(PageMessage::Send("Show June".into()))
    );
    assert_eq!(page_message(r#"{"type":"sendMessage","text":6}"#), None);
    assert_eq!(page_message("not json"), None);
}

/// The cases every UI with embeds runs. Left to others here: how a web view
/// tells of a tap (the app sees the click itself), what loads in the main
/// frame (wry doesn't say which frame asks), a page that failed to load
/// (wry doesn't tell), and which links stay in their page (the core's
/// scripts, before a window is asked for).
///
/// `blocked` is an inline page here, which loads nothing. A site by its address
/// loads what it needs, so its frames go by the other cases; that its own stays
/// with its origin is the policy of the core's page ([`may_load`]).
#[test]
fn a_page_goes_and_leads_where_the_core_lets_it() {
    let fixture: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../../../../packages/conduit_core/test/fixtures/web_embed/navigation.json"
    ))
    .unwrap();
    let mut ran = std::collections::BTreeMap::new();
    for case in fixture["cases"].as_array().unwrap() {
        let (rule, input) = (case["rule"].as_str().unwrap(), &case["input"]);
        let target = input["targetUrl"].as_str();
        let page = |url: &serde_json::Value| {
            let url = url.as_str().unwrap_or_default();
            url.split('#').next().unwrap().to_string()
        };
        let got = match rule {
            "automatic" if input["isForMainFrame"] != true => {
                may_load(target.unwrap(), input["network"] != "blocked")
            }
            // An empty page would take the place of this one, which has no
            // address here (`frame_may_show`).
            "inlineFragment" if target == Some("about:blank#pier") => continue,
            // The others are no part of an inline page, which this rule
            // doesn't ask.
            "inlineFragment" if case["expected"] == true => may_load(target.unwrap(), false),
            "openExternally" if page(&input["targetUrl"]) != page(&input["currentUrl"]) => {
                window_link(target.unwrap(), || input["userActivated"] == true).is_some()
            }
            // A card that closed hears of no window.
            "createWindow" if input["requestIsCurrent"] == true => {
                window_link(target.unwrap_or_default(), || true).is_some()
            }
            "automatic" | "inlineFragment" | "openExternally" | "createWindow"
            | "userActivation" | "surfaceLoadFailure" => continue,
            other => panic!("a rule this doesn't know: {other}"),
        };
        assert_eq!(got, case["expected"], "{rule}: {}", case["name"]);
        *ran.entry(rule.to_string()).or_insert(0) += 1;
    }
    assert_eq!(ran.len(), 4, "{ran:?}");
}

#[test]
fn a_page_opens_one_mail_for_one_click_in_it() {
    use std::time::Instant;

    use crate::views::chat::web_guard::Gate;

    const MAIL: &str = "mailto:harbour@example.test?subject=Tides";
    let now = Instant::now();
    let mut gate = Gate::<&str>::default();
    let mut ask = |url: &str, click: Option<&'static str>| {
        if let Some(place) = click {
            gate.press(place);
            gate.release(now);
        }
        window_link(url, || gate.take(now, |place| *place == "page"))
    };
    assert_eq!(ask(MAIL, None), None, "nobody clicked");
    assert_eq!(ask(MAIL, Some("transcript")), None, "clicked elsewhere");
    assert_eq!(ask(MAIL, Some("page")).as_deref(), Some(MAIL));
    assert_eq!(ask(MAIL, None), None, "asked twice");
    assert_eq!(ask("https://tides.example/", None), None, "and another way");
    for other in [
        "tel:+15550100",
        "sms:+15550100",
        "facetime:harbour@example.test",
        "tidesapp://open",
    ] {
        assert_eq!(ask(other, Some("page")), None, "{other}");
    }
    // What can't open uses no click up.
    assert!(ask("https://tides.example/", None).is_some());
}

/// The daemon's page comes with the rules that hold it: a page of HTML
/// without them is not shown, and neither is one that didn't come.
#[gpui_kit::test]
fn html_is_shown_only_with_its_rules(cx: &mut gpui_kit::TestAppContext) {
    use std::rc::Rc;

    use gpui_kit::AppContext as _;

    use crate::stores::chat::{ChatStore, Subscribe};
    use crate::stores::rpc::fake::FakeDaemon;

    cx.update(crate::views::test_globals);
    let temp = crate::temp_dir_for_test();
    let page = |rules: Option<&str>| {
        Ok(EmbedDocument {
            html: "<p>Tides</p>".into(),
            base_url: "https://embed.example/".into(),
            page_script: String::new(),
            frame_scripts: String::new(),
            content_rules: rules.map(str::to_string),
        })
    };
    let gone = conduit_daemon::protocol::error("disconnected", "lost");
    // The Tailscale rule is asked for only once there is a page to load.
    for (answer, goes_on) in [
        (page(Some("[]")), 1),
        (page(None), 0),
        (page(Some("not a list")), 0),
        (Err(gone), 0),
    ] {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::EmbedsDocument>(answer);
        let stores = cx.update(|cx| crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx));
        cx.update(|cx| crate::install_state_for_test(stores, cx));
        let subscribe: Subscribe = Rc::new(|_, _| {});
        let rpc = daemon.rpc();
        // Under no server's rule, which the page would wait for.
        let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "local:hermes_s1".into(), cx));
        let embed = serde_json::json!({"kind": "html", "source": "<p>Tides</p>"});
        let embed: EmbedDto = serde_json::from_value(embed).unwrap();
        let weak = store.downgrade();
        let (view, vcx) =
            cx.add_window_view(move |_, cx| EmbedView::new("e0.0".into(), embed, true, weak, cx));
        view.update_in(vcx, |v, window, cx| v.open(window, cx));
        vcx.run_until_parked();
        let asked = daemon.calls::<methods::EmbedsDocument>();
        assert_eq!(asked.len(), 1);
        assert_eq!(asked[0]["reportsHeight"], true);
        // A test window has no web view, so none of them shows.
        view.read_with(vcx, |v, _| assert!(v.failure().is_some()));
        if cfg!(target_os = "macos") {
            assert_eq!(
                daemon.calls::<methods::TailscaleWebviewProxy>().len(),
                goes_on
            );
        }
    }
}

/// An HTML page goes with the rule of its account's server: another one asks for
/// it again, and with another account in charge it is gone before the next rule is
/// there.
#[gpui_kit::test]
fn an_html_page_goes_with_the_rule_it_is_under(cx: &mut gpui_kit::TestAppContext) {
    use std::rc::Rc;

    use gpui_kit::AppContext as _;

    use crate::stores::accounts::tests::two;
    use crate::stores::chat::{ChatStore, Subscribe};
    use crate::stores::rpc::fake::FakeDaemon;

    cx.update(crate::views::test_globals);
    let daemon = FakeDaemon::new();
    let _loading = daemon.hold::<methods::EmbedsDocument>();
    let temp = crate::temp_dir_for_test();
    let stores = cx.update(|cx| crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx));
    let (session, accounts) = (stores.session.clone(), stores.accounts.clone());
    cx.update(|cx| crate::install_state_for_test(stores, cx));
    let say = |rule: &str, cx: &mut gpui_kit::App| {
        session.update(cx, |s, cx| {
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                embed_rule: Some(rule.into()),
                ..Default::default()
            });
            cx.notify();
        });
    };
    cx.update(|cx| say("", cx));
    let subscribe: Subscribe = Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
    let embed = serde_json::json!({"kind": "html", "source": "<p>Tides</p>"});
    let embed: EmbedDto = serde_json::from_value(embed).unwrap();
    let weak = store.downgrade();
    let (view, vcx) =
        cx.add_window_view(move |_, cx| EmbedView::new("e0.0".into(), embed, true, weak, cx));
    // Not those that only have the daemon ask for the rule.
    let asked = || {
        let calls = daemon.calls::<methods::EmbedsDocument>();
        assert!(calls.iter().all(|c| c["underServerRule"] == true));
        calls.iter().filter(|c| c["reportsHeight"] == true).count()
    };
    view.update_in(vcx, |v, window, cx| v.open(window, cx));
    vcx.run_until_parked();
    assert_eq!(asked(), 1);
    // Said again, and the same.
    vcx.update(|_, cx| say("", cx));
    assert_eq!(asked(), 1);
    vcx.update(|_, cx| say("script-src 'none'", cx));
    assert_eq!(asked(), 2);

    accounts.update(vcx, |a, cx| a.adopt(two(), cx));
    vcx.run_until_parked();
    view.read_with(vcx, |v, cx| {
        assert!(v._page.is_none() && v.view.is_none());
        let words = cx.l10n().we_couldnt_reach_server();
        assert_eq!(v.failure(), Some(words.as_str()));
    });
    assert_eq!(asked(), 2);
    vcx.update(|_, cx| say("", cx));
    assert_eq!(asked(), 3);
    // Closed, it follows no rule any more.
    view.update(vcx, |v, cx| v.close(cx));
    vcx.update(|_, cx| say("script-src 'none'", cx));
    assert_eq!(asked(), 3);
}

/// In a Direct chat the rule of the account's server is not the page's, whatever
/// it is, and the page doesn't wait for one that isn't known.
#[gpui_kit::test]
fn a_direct_chats_page_is_under_no_servers_rule(cx: &mut gpui_kit::TestAppContext) {
    use std::rc::Rc;

    use gpui_kit::AppContext as _;

    use crate::stores::chat::{ChatStore, Subscribe};
    use crate::stores::rpc::fake::FakeDaemon;

    cx.update(crate::views::test_globals);
    let temp = crate::temp_dir_for_test();
    for rule in [Some("script-src 'none'"), None] {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::ChatsGet>(|_| {
            Ok(serde_json::json!({"chat": {
                "summary": {"id": "local:harbour", "title": "Tides", "updatedAtMs": 1},
                "abilities": {},
                "messages": [],
            }}))
        });
        let _loading = daemon.hold::<methods::EmbedsDocument>();
        let stores = cx.update(|cx| crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx));
        stores.session.update(cx, |s, _| {
            s.system_capabilities = Some(conduit_protocol::Capabilities {
                embed_rule: rule.map(str::to_string),
                ..Default::default()
            });
        });
        cx.update(|cx| crate::install_state_for_test(stores, cx));
        let subscribe: Subscribe = Rc::new(|_, _| {});
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "local:harbour".into(), cx));
        cx.run_until_parked();
        let embed = serde_json::json!({"kind": "html", "source": "<p>Tides</p>"});
        let embed: EmbedDto = serde_json::from_value(embed).unwrap();
        let weak = store.downgrade();
        let (view, vcx) =
            cx.add_window_view(move |_, cx| EmbedView::new("e0.0".into(), embed, true, weak, cx));
        view.update_in(vcx, |v, window, cx| v.open(window, cx));
        vcx.run_until_parked();
        let asked = daemon.calls::<methods::EmbedsDocument>();
        assert_eq!(asked.len(), 1, "{rule:?}");
        assert_eq!(asked[0]["underServerRule"], false, "{rule:?}");
        view.read_with(vcx, |v, _| assert_eq!(v.failure(), None, "{rule:?}"));
    }
}

/// #1863: an embed loads nothing before the daemon's Tailscale rule is
/// attached. A page by its address that the rule refuses (its server is
/// set to Always, the node is not ready) is not loaded and says why; an
/// embed whose rule could not be looked up loads nothing either, and an
/// app the daemon started for it is closed. The Mac's only: elsewhere
/// embeds have no web view and ask for no rule.
#[cfg(target_os = "macos")]
#[gpui_kit::test]
fn an_embed_waits_for_its_tailscale_rule_and_a_refused_page_says_why(
    cx: &mut gpui_kit::TestAppContext,
) {
    use std::rc::Rc;

    use conduit_protocol::TailscaleWebViewProxyDto;
    use gpui_kit::AppContext as _;

    use crate::stores::chat::{ChatStore, Subscribe};
    use crate::stores::rpc::fake::FakeDaemon;

    cx.update(crate::views::test_globals);
    let l10n = cx.update(|cx| cx.l10n().clone());
    let page = "https://board.tailnet-example.test/view";
    let refusing = TailscaleWebViewProxyDto {
        page_script: String::new(),
        servers_unread: false,
        enabled: true,
        host: "127.0.0.1".into(),
        port: 1,
        username: String::new(),
        password: String::new(),
        match_domains: vec!["board.tailnet-example.test".into()],
        excluded_domains: vec![],
    };
    let list_unread = TailscaleWebViewProxyDto {
        match_domains: vec![],
        servers_unread: true,
        ..refusing.clone()
    };
    let url_embed = serde_json::json!({"kind": "url", "source": page});
    let app_embed = serde_json::json!({
        "kind": "mcpApp",
        "app": {"serverId": "s1", "toolName": "board", "binding": "ui://board"},
    });
    for (embed, rule, asked, said, closed) in [
        (
            url_embed.clone(),
            Ok(list_unread),
            page,
            l10n.desktop_embed_servers_unread(),
            0,
        ),
        (
            url_embed,
            Ok(refusing),
            page,
            l10n.desktop_embed_needs_tailscale(),
            0,
        ),
        (
            app_embed,
            Err(conduit_daemon::protocol::error(
                conduit_daemon::protocol::codes::DISCONNECTED,
                "lost",
            )),
            "",
            l10n.desktop_embed_load_failed(),
            1,
        ),
    ] {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::TailscaleWebviewProxy>(rule);
        daemon.on::<methods::EmbedsDocument>(|_| {
            Ok(serde_json::json!({"html": "<p>Synthetic</p>", "baseUrl": "https://embed.example/"}))
        });
        daemon.on::<methods::McpAppsOpen>(|_| {
            Ok(serde_json::json!({"appId": "app-1", "document": "<p>Synthetic app</p>"}))
        });
        daemon.on::<methods::McpAppsClose>(|_| Ok(serde_json::json!({"accepted": true})));
        let temp = crate::temp_dir_for_test();
        let stores = cx.update(|cx| crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx));
        cx.update(|cx| crate::install_state_for_test(stores, cx));
        let subscribe: Subscribe = Rc::new(|_, _| {});
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
        let embed: EmbedDto = serde_json::from_value(embed).unwrap();
        let weak = store.downgrade();
        let (view, vcx) =
            cx.add_window_view(move |_, cx| EmbedView::new("e0.0".into(), embed, true, weak, cx));
        view.update_in(vcx, |v, window, cx| v.open(window, cx));
        vcx.run_until_parked();

        let calls = daemon.calls::<methods::TailscaleWebviewProxy>();
        assert_eq!(calls.len(), 1, "{asked}: the rule was asked for");
        assert_eq!(calls[0]["targetUrl"], asked);
        view.read_with(vcx, |v, _| {
            assert_eq!(v.failure(), Some(said.as_str()));
            assert!(v.view.is_none());
        });
        assert_eq!(daemon.calls::<methods::McpAppsClose>().len(), closed);
    }
}

/// An open embed whose rule can't be asked for again ends, with the app
/// the daemon runs for it: under the old rule it could go on to a server
/// set to Always since.
#[cfg(target_os = "macos")]
#[gpui_kit::test]
fn an_open_embed_ends_when_its_rule_cannot_be_refreshed(cx: &mut gpui_kit::TestAppContext) {
    use std::rc::Rc;

    use gpui_kit::AppContext as _;

    use crate::stores::chat::{ChatStore, Subscribe};
    use crate::stores::rpc::fake::FakeDaemon;

    cx.update(crate::views::test_globals);
    let l10n = cx.update(|cx| cx.l10n().clone());
    let daemon = FakeDaemon::new();
    daemon.once::<methods::TailscaleWebviewProxy>(Err(conduit_daemon::protocol::error(
        conduit_daemon::protocol::codes::DISCONNECTED,
        "lost",
    )));
    daemon.on::<methods::McpAppsClose>(|_| Ok(serde_json::json!({"accepted": true})));
    let temp = crate::temp_dir_for_test();
    let stores = cx.update(|cx| crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx));
    let tailscale = stores.tailscale.clone();
    cx.update(|cx| crate::install_state_for_test(stores, cx));
    let subscribe: Subscribe = Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
    let embed: EmbedDto = serde_json::from_value(serde_json::json!({
        "kind": "mcpApp",
        "app": {"serverId": "s1", "toolName": "board", "binding": "ui://board"},
    }))
    .unwrap();
    let weak = store.downgrade();
    let (view, vcx) =
        cx.add_window_view(move |_, cx| EmbedView::new("e0.0".into(), embed, true, weak, cx));
    // As `show_with` leaves it; a test window has no web view.
    view.update(vcx, |v, cx| {
        v.app_id = Some("app-1".into());
        v.state = State::Open;
        v.follow_rule(String::new(), cx);
    });
    tailscale.update(vcx, |_, cx| cx.notify());
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| {
        assert_eq!(v.failure(), Some(l10n.desktop_embed_load_failed().as_str()));
    });
    assert_eq!(daemon.calls::<methods::McpAppsClose>().len(), 1);
}

/// The chat is told of an app once that runs, or first takes more room. One
/// that never starts has only waited, and its card is small again.
#[gpui_kit::test]
fn the_chat_is_told_of_an_app_once_it_runs(cx: &mut gpui_kit::TestAppContext) {
    use std::cell::Cell;
    use std::rc::Rc;

    use conduit_protocol::{McpAppEvent, McpAppEventKind as Kind};
    use gpui_kit::AppContext as _;

    use crate::stores::chat::{ChatStore, ChatStoreEvent, Subscribe};
    use crate::stores::rpc::fake::FakeDaemon;

    cx.update(crate::views::test_globals);
    for (kinds, told) in [
        (vec![Kind::Closed], 0),
        (vec![Kind::Started, Kind::Closed], 1),
        (vec![Kind::Started, Kind::Resize, Kind::Resize], 1),
        (vec![Kind::Resize], 1),
        (vec![Kind::Resize, Kind::Resize, Kind::Started], 1),
    ] {
        let daemon = FakeDaemon::new();
        let subscribe: Subscribe = Rc::new(|_, _| {});
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
        let heard = Rc::new(Cell::new(0));
        let hear = heard.clone();
        let _heard = cx.update(|cx| {
            cx.subscribe(&store, move |_, event: &ChatStoreEvent, _| {
                if matches!(event, ChatStoreEvent::EmbedOpened) {
                    hear.set(hear.get() + 1);
                }
            })
        });
        let embed: EmbedDto = serde_json::from_value(serde_json::json!({
            "kind": "mcpApp",
            "app": {"serverId": "s1", "toolName": "board", "binding": "ui://board"},
        }))
        .unwrap();
        let weak = store.downgrade();
        let view = cx.new(|cx| EmbedView::new("e0.0".into(), embed, true, weak, cx));
        view.update(cx, |v, cx| {
            v.app_id = Some("app-1".into());
            v.opened(None, cx);
        });
        for kind in &kinds {
            let event = McpAppEvent {
                app_id: "app-1".into(),
                kind: *kind,
                message: None,
                height: Some(800.),
            };
            view.update(cx, |v, cx| v.app_event(&event, cx));
        }
        cx.run_until_parked();
        assert_eq!(heard.get(), told, "{kinds:?}");
    }
}

/// The window turns dark or light: a running app is told once per change,
/// one still on its way as soon as it runs, and a closed one never.
#[gpui_kit::test]
fn an_app_is_told_of_each_change_of_the_theme(cx: &mut gpui_kit::TestAppContext) {
    use std::rc::Rc;

    use conduit_components::theme::{ConduitTheme, DesignPrefs, install};
    use gpui_kit::AppContext as _;

    use crate::stores::chat::{ChatStore, Subscribe};
    use crate::stores::rpc::fake::FakeDaemon;

    cx.update(crate::views::test_globals);
    let turn = |dark: bool, cx: &mut gpui_kit::App| {
        let accent = gpui_kit::black();
        install(
            ConduitTheme::new("conduit", dark, DesignPrefs::default(), accent),
            cx,
        )
    };
    cx.update(|cx| turn(false, cx));
    let daemon = FakeDaemon::new();
    daemon.on::<methods::McpAppsOpen>(|_| {
        Ok(serde_json::json!({"appId": "app-1", "document": "<p>Synthetic app</p>"}))
    });
    daemon.on::<methods::McpAppsClose>(|_| Ok(serde_json::json!({"ok": true})));
    daemon.on::<methods::McpAppsContext>(|_| Ok(serde_json::json!({"ok": true})));
    let subscribe: Subscribe = Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
    let embed: EmbedDto = serde_json::from_value(serde_json::json!({
        "kind": "mcpApp",
        "app": {"serverId": "s1", "toolName": "board", "binding": "ui://board"},
    }))
    .unwrap();
    let weak = store.downgrade();
    let (view, vcx) =
        cx.add_window_view(move |_, cx| EmbedView::new("e0.0".into(), embed, true, weak, cx));
    let told = || -> Vec<String> {
        let calls = daemon.calls::<methods::McpAppsContext>();
        assert!(calls.iter().all(|c| c["appId"] == "app-1"));
        let theme = |c: &serde_json::Value| c["theme"].as_str().unwrap().to_string();
        calls.iter().map(theme).collect()
    };
    // Not running: nothing to tell.
    vcx.update(|_, cx| turn(true, cx));
    vcx.update(|_, cx| turn(false, cx));
    vcx.run_until_parked();
    assert!(told().is_empty());

    // It turns dark while the page is on its way.
    let opening = daemon.hold::<methods::McpAppsOpen>();
    view.update_in(vcx, |v, window, cx| v.open(window, cx));
    vcx.update(|_, cx| turn(true, cx));
    vcx.run_until_parked();
    assert!(told().is_empty());
    opening.release();
    vcx.run_until_parked();
    assert_eq!(told(), ["dark"]);
    assert_eq!(daemon.calls::<methods::McpAppsOpen>()[0]["theme"], "light");

    // Running (a test window has no web view, so the view above ended).
    view.update(vcx, |v, _| v.app_id = Some("app-1".into()));
    vcx.update(|_, cx| turn(true, cx));
    vcx.run_until_parked();
    assert_eq!(told(), ["dark"], "the same theme again is no change");
    vcx.update(|_, cx| turn(false, cx));
    vcx.run_until_parked();
    assert_eq!(told(), ["dark", "light"]);

    view.update(vcx, |v, cx| v.close(cx));
    vcx.update(|_, cx| turn(true, cx));
    vcx.run_until_parked();
    assert_eq!(told(), ["dark", "light"], "closed");
}

#[gpui_kit::test]
fn an_app_whose_view_never_showed_is_closed(cx: &mut gpui_kit::TestAppContext) {
    use std::rc::Rc;

    use gpui_kit::AppContext as _;

    use crate::stores::chat::{ChatStore, Subscribe};
    use crate::stores::rpc::fake::FakeDaemon;

    cx.update(crate::views::test_globals);
    let daemon = FakeDaemon::new();
    daemon.on::<methods::McpAppsOpen>(|_| {
        Ok(serde_json::json!({"appId": "app-1", "document": "<p>Synthetic app</p>"}))
    });
    daemon.on::<methods::McpAppsClose>(|_| Ok(serde_json::json!({"accepted": true})));
    let subscribe: Subscribe = Rc::new(|_, _| {});
    let rpc = daemon.rpc();
    let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
    let embed: EmbedDto = serde_json::from_value(serde_json::json!({
        "kind": "mcpApp",
        "app": {"serverId": "s1", "toolName": "board", "binding": "ui://board"},
    }))
    .unwrap();
    let weak = store.downgrade();
    let (view, vcx) =
        cx.add_window_view(move |_, cx| EmbedView::new("e0.0".into(), embed, true, weak, cx));
    // A test window has no native view: the web view can't be made.
    view.update_in(vcx, |v, window, cx| v.open(window, cx));
    vcx.run_until_parked();
    view.read_with(vcx, |v, _| assert!(v.failure().is_some()));
    assert_eq!(
        daemon.calls::<methods::McpAppsClose>(),
        vec![serde_json::json!({"appId": "app-1"})],
        "the daemon's app stayed open"
    );
}
