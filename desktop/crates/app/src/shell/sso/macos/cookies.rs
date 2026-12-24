//! A sign-in window's cookies, as wry reads them from WebKit.

use std::collections::BTreeMap;

use crate::shell::sso::{Captured, cookies_for_server};

/// The cookies `webview` would itself send to `server_url`, by name.
/// Call it outside any GPUI borrow: wry pumps the run loop while it
/// waits for WKHTTPCookieStore.
pub(in crate::shell::sso) fn cookies_sent_to(
    webview: &wry::WebView,
    server_url: &str,
) -> Result<BTreeMap<String, String>, String> {
    let all = webview.cookies().map_err(|e| e.to_string())?;
    Ok(cookies_for_server(
        all.iter().map(|c| Captured {
            domain: c.domain(),
            host_only: host_only(c),
            secure: c.secure().unwrap_or(false),
            path: c.path(),
            name: c.name(),
            value: c.value(),
        }),
        server_url,
    ))
}

/// Whether WebKit holds `cookie` as host-only: NSHTTPCookie names a
/// domain cookie's domain with a leading dot, which wry keeps in the
/// cookie it builds, though `domain()` strips it.
pub(in crate::shell::sso) fn host_only(cookie: &wry::cookie::Cookie<'_>) -> bool {
    !format!("{cookie:?}").contains("domain: Some(Concrete(\".")
}

/// `cookie` as the daemon takes it: a domain cookie's domain keeps its
/// leading dot ([`host_only`]), so a session set for a parent domain
/// (`Domain=example.org`) is still sent to the gateway's host.
pub(in crate::shell::sso) fn dashboard_cookie(
    cookie: &wry::cookie::Cookie<'_>,
    host: &str,
) -> conduit_protocol::HermesCookieDto {
    let domain = cookie.domain().unwrap_or(host);
    conduit_protocol::HermesCookieDto {
        name: cookie.name().to_string(),
        value: cookie.value().to_string(),
        domain: if host_only(cookie) {
            domain.to_string()
        } else {
            format!(".{domain}")
        },
        path: cookie.path().unwrap_or("/").to_string(),
        secure: cookie.secure().unwrap_or(false),
        http_only: cookie.http_only().unwrap_or(false),
        expires_ms: cookie.expires_datetime().map(|t| t.unix_timestamp() * 1000),
    }
}
