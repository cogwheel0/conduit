use super::*;

#[test]
fn cookie_domains_match_like_a_browser() {
    // Host-only and domain cookies.
    assert!(cookie_matches(Some("chat.example.org"), "chat.example.org"));
    assert!(cookie_matches(Some(".example.org"), "chat.example.org"));
    assert!(cookie_matches(Some("example.org"), "chat.example.org"));
    assert!(cookie_matches(Some("CHAT.Example.org"), "chat.example.org"));
    // Not a suffix on a label boundary, or another site.
    assert!(!cookie_matches(Some("ample.org"), "chat.example.org"));
    assert!(!cookie_matches(Some("other.org"), "chat.example.org"));
    assert!(!cookie_matches(
        Some("sub.chat.example.org"),
        "chat.example.org"
    ));
    // IP hosts match only themselves (cookies_for_url missed these).
    assert!(cookie_matches(Some("192.168.1.10"), "192.168.1.10"));
    assert!(!cookie_matches(Some(".168.1.10"), "192.168.1.10"));
    assert!(cookie_matches(Some("::1"), "[::1]"));
    assert!(!cookie_matches(None, "chat.example.org"));
    assert!(!cookie_matches(Some("."), "chat.example.org"));
}

fn c<'a>(domain: &'a str, host_only: bool, name: &'a str, value: &'a str) -> Captured<'a> {
    Captured {
        domain: Some(domain),
        host_only,
        secure: false,
        path: Some("/"),
        name,
        value,
    }
}

#[test]
fn the_more_specific_cookie_wins() {
    let jar = [
        c("chat.example.org", true, "token", "host"),
        c("example.org", false, "token", "parent"),
        c("example.org", false, "_oauth2_proxy", "p"),
        c("evil.org", false, "token", "no"),
    ];
    let got = cookies_for_server(jar, "https://chat.example.org");
    assert_eq!(got.get("token").map(String::as_str), Some("host"));
    assert_eq!(got.get("_oauth2_proxy").map(String::as_str), Some("p"));
    assert_eq!(got.len(), 2);
}

#[test]
fn only_what_a_browser_would_send_the_server_is_taken() {
    // An identity provider on the parent host: its host-only session
    // is never the server's.
    let idp = c("example.org", true, "idp_session", "s");
    let shared = c("example.org", false, "_proxy", "p");
    let got = cookies_for_server([idp, shared.clone()], "https://chat.example.org");
    assert_eq!(got.keys().collect::<Vec<_>>(), vec!["_proxy"]);
    // A Secure cookie never goes to a plain-http server.
    let secure = Captured {
        secure: true,
        ..shared.clone()
    };
    assert!(cookies_for_server([secure.clone()], "http://chat.example.org").is_empty());
    assert_eq!(
        cookies_for_server([secure], "https://chat.example.org").len(),
        1
    );
    // Paths: a provider's token under /idp is not the app's under /owui.
    let jar = [
        Captured {
            path: Some("/idp"),
            ..c("chat.example.org", true, "token", "provider")
        },
        Captured {
            path: Some("/owui"),
            ..c("example.org", false, "token", "owui")
        },
    ];
    let got = cookies_for_server(jar, "https://chat.example.org/owui");
    assert_eq!(got.get("token").map(String::as_str), Some("owui"));
    // A proxy may set its session for the API alone.
    let gate = |path| Captured {
        path: Some(path),
        ..c("chat.example.org", true, "_gate", "g")
    };
    for (path, sent) in [("/owui/api", true), ("/api", false), ("/owui/admin", false)] {
        let got = cookies_for_server([gate(path)], "https://chat.example.org/owui");
        assert_eq!(got.contains_key("_gate"), sent, "{path}");
    }
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn a_domain_cookie_is_told_from_a_host_only_one_as_wry_builds_them() {
    let domain = wry::cookie::CookieBuilder::new("a", "1")
        .domain(".example.org")
        .build();
    let host = wry::cookie::CookieBuilder::new("a", "1")
        .domain("example.org")
        .build();
    assert!(!web_window::host_only(&domain));
    assert!(web_window::host_only(&host));
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[test]
fn a_parent_domain_session_reaches_the_daemon_as_a_domain_cookie() {
    let parent = wry::cookie::CookieBuilder::new("hermes_session_at", "1")
        .domain(".example.org")
        .build();
    let own = wry::cookie::CookieBuilder::new("hermes_session_at", "1")
        .domain("agent.example.org")
        .build();
    assert_eq!(
        web_window::dashboard_cookie(&parent, "agent.example.org").domain,
        ".example.org"
    );
    assert_eq!(
        web_window::dashboard_cookie(&own, "agent.example.org").domain,
        "agent.example.org"
    );
}

#[test]
fn the_flow_ends_back_on_the_server() {
    let origin = "https://chat.example.org";
    // The sign-in page itself, no token yet: keep going.
    assert!(!is_done(
        "https://chat.example.org/auth",
        origin,
        false,
        false
    ));
    // Back from the identity provider with a session.
    assert!(is_done(
        "https://chat.example.org/auth#token",
        origin,
        true,
        true
    ));
    // A proxy let the user through: the daemon decides.
    assert!(is_done("https://chat.example.org/", origin, true, false));
    // A token already (a trusted-header proxy).
    assert!(is_done("https://chat.example.org/", origin, false, true));
    // Still at the provider.
    assert!(!is_done(
        "https://idp.example.com/login",
        origin,
        true,
        true
    ));
}

#[test]
fn librechat_navigations_read_as_the_core_reads_them() {
    let origins = vec!["https://chat.example.com".to_string()];
    let nav = |url: &str| librechat_nav(url, &origins, "");
    // The provider's own pages, and LibreChat's sign-in routes.
    assert_eq!(
        nav("https://idp.example.org/authorize"),
        LibreChatNav::Allow
    );
    assert_eq!(
        nav("https://chat.example.com/oauth/openid"),
        LibreChatNav::Allow
    );
    assert_eq!(
        nav("https://chat.example.com/api/auth/refresh"),
        LibreChatNav::Allow
    );
    // Back from the provider.
    assert_eq!(
        nav("https://chat.example.com/oauth/openid/callback?code=x"),
        LibreChatNav::ProviderReturned
    );
    // The web app, and its sign-in page with an error.
    assert_eq!(nav("https://chat.example.com/c/new"), LibreChatNav::AppPage);
    assert_eq!(nav("https://chat.example.com/"), LibreChatNav::AppPage);
    assert_eq!(
        nav("https://chat.example.com/login?error=auth_failed"),
        LibreChatNav::Fail
    );
    assert_eq!(nav("https://chat.example.com/login"), LibreChatNav::AppPage);
    // Another port is another origin.
    assert_eq!(
        nav("https://chat.example.com:8443/c/new"),
        LibreChatNav::Allow
    );
}

#[test]
fn a_librechat_server_under_a_path_keeps_its_routes() {
    let origins = vec!["https://example.com".to_string()];
    let nav = |url: &str| librechat_nav(url, &origins, "/oauth/librechat");
    // Its web app under `/oauth/librechat` is not an OAuth route.
    assert_eq!(
        nav("https://example.com/oauth/librechat/c/new"),
        LibreChatNav::AppPage
    );
    assert_eq!(
        nav("https://example.com/oauth/librechat/oauth/github/callback"),
        LibreChatNav::ProviderReturned
    );
}

#[test]
fn a_proxy_lets_the_window_through_to_open_webuis_sign_in() {
    let server = "https://chat.example.org";
    for page in [
        "https://chat.example.org/auth",
        "https://chat.example.org/auth?redirect=%2F",
        "https://chat.example.org/auth/",
        "https://chat.example.org/oauth/oidc/callback",
        "https://chat.example.org/api/v1/auths/",
    ] {
        assert!(is_open_webui_auth_page(page, server), "{page}");
    }
    for page in [
        "https://chat.example.org/",
        "https://chat.example.org/oauth2/sign_in",
        "https://login.example.org/auth",
        "http://chat.example.org/auth",
        "not a url",
    ] {
        assert!(!is_open_webui_auth_page(page, server), "{page}");
    }
    // Under a path prefix.
    assert!(is_open_webui_auth_page(
        "https://example.org/owui/auth",
        "https://example.org/owui/"
    ));
    assert!(!is_open_webui_auth_page(
        "https://example.org/auth",
        "https://example.org/owui"
    ));
}

#[test]
fn the_dashboard_window_goes_where_the_phones_does() {
    let origin = "http://127.0.0.1:8642";
    let start = DashboardNav::default();
    // The dashboard's own pages.
    let (ok, s) = start.step("http://127.0.0.1:8642/login", origin);
    assert!(ok);
    assert_eq!(s, start);
    // Out to an HTTPS identity provider once, and back.
    let (ok, s) = s.step("https://idp.example.org/authorize", origin);
    assert!(ok);
    assert!(s.left && !s.returned);
    let (ok, s) = s.step("http://127.0.0.1:8642/auth/callback", origin);
    assert!(ok);
    assert!(s.returned);
    // Never out again, and never to plain HTTP elsewhere.
    assert!(!s.step("https://idp.example.org/again", origin).0);
    assert!(!start.step("http://evil.example/", origin).0);
    // Another port is another origin.
    assert!(!start.step("http://127.0.0.1:9000/", origin).0);
}

/// #1909: the first page went to the provider before anything
/// committed, and the window asks for it again (a new Tailscale rule):
/// that is the flow starting over, not its return, so the provider may
/// still be reached. Once a page committed, coming back is the return.
#[test]
fn a_retried_first_page_starts_the_dashboard_flow_over() {
    let origin = "https://agent.example.org";
    let login = "https://agent.example.org/login";
    let idp = "https://idp.example.org/authorize";
    let (_, left) = DashboardNav::default().step(login, origin);
    let (_, left) = left.step(idp, origin);
    assert!(left.left && !left.returned);

    let (ok, retried) = left.asking(login, login, false).step(login, origin);
    assert!(ok);
    assert!(retried.asking(idp, login, false).step(idp, origin).0);

    let (_, back) = left.asking(login, login, true).step(login, origin);
    assert!(back.returned);
    assert!(!back.asking(idp, login, true).step(idp, origin).0);
}

#[test]
fn a_signed_in_page_is_one_back_on_the_dashboard() {
    let origin = "https://agent.example.org";
    assert!(dashboard_page_signed_in_maybe(
        "https://agent.example.org/",
        origin
    ));
    assert!(dashboard_page_signed_in_maybe(
        "https://agent.example.org/sessions",
        origin
    ));
    assert!(!dashboard_page_signed_in_maybe(
        "https://agent.example.org/login?next=/",
        origin
    ));
    assert!(!dashboard_page_signed_in_maybe(
        "https://idp.example.org/",
        origin
    ));
}

#[test]
fn dashboard_session_cookies_by_their_base_name() {
    assert!(is_dashboard_session_cookie("hermes_session_at"));
    assert!(is_dashboard_session_cookie("__Host-hermes_session_rt"));
    assert!(is_dashboard_session_cookie(
        "__Secure-hermes_session_at_0123456789abcdef"
    ));
    assert!(!is_dashboard_session_cookie("hermes_session_provider"));
    assert!(!is_dashboard_session_cookie("hermes_session_at_XYZ"));
    assert!(!is_dashboard_session_cookie("token"));
}

#[test]
fn start_urls_keep_a_path_prefix() {
    assert_eq!(
        start_url("https://chat.example.org/").as_deref(),
        Some("https://chat.example.org/auth")
    );
    assert_eq!(
        start_url("http://10.0.0.2:8080/owui").as_deref(),
        Some("http://10.0.0.2:8080/owui/auth")
    );
    assert_eq!(start_url("file:///x"), None);
    // A query stays in the query, a fragment goes.
    assert_eq!(
        start_url("https://chat.example.org/owui?tenant=a#top").as_deref(),
        Some("https://chat.example.org/owui/auth?tenant=a")
    );
    assert_eq!(
        origin_of("http://10.0.0.2:8080/owui/auth").as_deref(),
        Some("http://10.0.0.2:8080")
    );
}
