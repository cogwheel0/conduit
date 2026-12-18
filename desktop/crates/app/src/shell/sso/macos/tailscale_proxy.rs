//! Configures `WKWebsiteDataStore.proxyConfigurations` (macOS 14+) to route
//! matching traffic through Conduit's authenticated loopback Tailscale
//! HTTP CONNECT proxy.

use std::ffi::{CString, c_char, c_void};

use conduit_protocol::TailscaleWebViewProxyDto;
use gpui_kit::{App, Task};
use objc2::msg_send;
use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2_foundation::NSArray;
use wry::WebViewExtMacOS as _;

#[link(name = "Network", kind = "framework")]
unsafe extern "C" {
    fn nw_endpoint_create_host(hostname: *const c_char, port: *const c_char) -> *mut c_void;
    fn nw_proxy_config_create_http_connect(
        proxy_endpoint: *mut c_void,
        proxy_tls_options: *mut c_void,
    ) -> *mut c_void;
    fn nw_proxy_config_set_username_and_password(
        proxy_config: *mut c_void,
        username: *const c_char,
        password: *const c_char,
    );
    fn nw_proxy_config_add_match_domain(config: *mut c_void, match_domain: *const c_char);
    fn nw_proxy_config_add_excluded_domain(config: *mut c_void, excluded_domain: *const c_char);
    fn nw_release(obj: *mut c_void);
}

/// The daemon's proxy rule for a window opening `target_url`, in
/// every Tailscale state ([`crate::stores::tailscale::TailscaleStore::webview_proxy`]).
pub fn fetch(
    target_url: String,
    cx: &App,
) -> Option<Task<Result<Option<TailscaleWebViewProxyDto>, String>>> {
    let state = cx.try_global::<crate::AppState>()?;
    Some(
        state
            .stores
            .tailscale
            .read(cx)
            .webview_proxy(target_url, cx),
    )
}

/// Keeps an open window's proxy current: a node that restarts
/// serves its proxy on another port with other credentials, which
/// the settings applied when the window opened no longer name, and
/// one that connects after the window opened has a proxy to give it.
pub fn follow(
    target_url: String,
    applied: Option<TailscaleWebViewProxyDto>,
    cx: &mut gpui_kit::Context<gpui_webview::WebView>,
) {
    let Some(store) = cx
        .try_global::<crate::AppState>()
        .map(|state| state.stores.tailscale.clone())
    else {
        return;
    };
    let applied = std::rc::Rc::new(std::cell::RefCell::new(applied));
    // Lookups answered out of order: only the newest one's answer counts.
    let asked = std::rc::Rc::new(std::cell::Cell::new(0u64));
    cx.observe(&store, move |_, _, cx| {
        let Some(fetching) = fetch(target_url.clone(), cx) else {
            return;
        };
        let ticket = asked.get() + 1;
        asked.set(ticket);
        let asked = asked.clone();
        let applied = applied.clone();
        let target = target_url.clone();
        cx.spawn(
            async move |webview: gpui_kit::WeakEntity<gpui_webview::WebView>,
                        cx: &mut gpui_kit::AsyncApp| {
                // A lookup that failed keeps what the window has. No
                // rule (nothing the page needs goes through the
                // node) lifts the one it had.
                let Ok(next) = fetching.await else {
                    return;
                };
                if asked.get() != ticket || *applied.borrow() == next {
                    return;
                }
                let before = applied.borrow().clone();
                let _ = webview.update(cx, |webview, _| {
                    match next.as_ref() {
                        Some(cfg) => apply(webview.raw(), cfg),
                        None => clear(webview.raw()),
                    }
                    let at_start = webview
                        .raw()
                        .url()
                        .is_ok_and(|url| url.is_empty() || url == "about:blank" || url == target);
                    if super::loads_first_page_again(
                        before.as_ref(),
                        next.as_ref(),
                        at_start,
                        &target,
                    ) {
                        let _ = webview.raw().load_url(&target);
                    }
                });
                *applied.borrow_mut() = next;
            },
        )
        .detach();
    })
    .detach();
}

/// Takes every proxy off `webview`'s data store: it goes as the
/// system routes it.
pub fn clear(webview: &wry::WebView) {
    unsafe {
        let wk = webview.webview();
        let configuration: Retained<AnyObject> = msg_send![&*wk, configuration];
        let data_store: Retained<AnyObject> = msg_send![&*configuration, websiteDataStore];
        let empty: Retained<NSArray<AnyObject>> = msg_send![objc2::class!(NSArray), array];
        let _: () = msg_send![&*data_store, setProxyConfigurations: &*empty];
    }
}

/// Attaches `cfg` to `webview`'s non-persistent `WKWebsiteDataStore`
/// via `setProxyConfigurations:` (macOS 14+).
pub fn apply(webview: &wry::WebView, cfg: &TailscaleWebViewProxyDto) {
    if !cfg.enabled || cfg.port <= 0 {
        return;
    }
    let Ok(host) = CString::new(cfg.host.as_str()) else {
        return;
    };
    let Ok(port) = CString::new(cfg.port.to_string()) else {
        return;
    };
    unsafe {
        let endpoint = nw_endpoint_create_host(host.as_ptr(), port.as_ptr());
        if endpoint.is_null() {
            return;
        }
        let proxy = nw_proxy_config_create_http_connect(endpoint, std::ptr::null_mut());
        nw_release(endpoint);
        if proxy.is_null() {
            return;
        }
        if !cfg.username.is_empty()
            && let (Ok(user), Ok(pass)) = (
                CString::new(cfg.username.as_str()),
                CString::new(cfg.password.as_str()),
            )
        {
            nw_proxy_config_set_username_and_password(proxy, user.as_ptr(), pass.as_ptr());
        }
        for domain in &cfg.match_domains {
            if let Ok(c) = CString::new(domain.as_str()) {
                nw_proxy_config_add_match_domain(proxy, c.as_ptr());
            }
        }
        for domain in &cfg.excluded_domains {
            if let Ok(c) = CString::new(domain.as_str()) {
                nw_proxy_config_add_excluded_domain(proxy, c.as_ptr());
            }
        }

        let wk = webview.webview();
        let configuration: Retained<AnyObject> = msg_send![&*wk, configuration];
        let data_store: Retained<AnyObject> = msg_send![&*configuration, websiteDataStore];
        let array: Retained<NSArray<AnyObject>> =
            msg_send![objc2::class!(NSArray), arrayWithObject: proxy as *const AnyObject];
        let _: () = msg_send![&*data_store, setProxyConfigurations: &*array];
        nw_release(proxy);
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{
        TailscaleConfigDto, TailscaleSnapshotDto, TailscaleStatusDto, TailscaleWebViewProxyDto,
        methods,
    };
    use gpui_kit::TestAppContext;

    use super::fetch;
    use crate::stores::rpc::fake::FakeDaemon;

    /// #1860: the lookup every sign-in window makes asks the daemon whatever
    /// the node is doing (off, or starting), and is given the rule that
    /// refuses what needs the node; nothing on this side decides to go
    /// without one.
    #[gpui_kit::test]
    fn a_sign_in_window_asks_for_its_rule_while_the_node_is_off_or_starting(
        cx: &mut TestAppContext,
    ) {
        for state in ["disabled", "starting"] {
            let daemon = FakeDaemon::new();
            let refusing = TailscaleWebViewProxyDto {
                enabled: true,
                host: "127.0.0.1".into(),
                port: 1,
                username: String::new(),
                password: String::new(),
                match_domains: vec!["ai.internal.lan".into()],
                excluded_domains: vec![],
            };
            daemon.returns::<methods::TailscaleWebviewProxy>(refusing.clone());
            let temp = crate::temp_dir_for_test();
            let stores =
                cx.update(|cx| crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx));
            stores.tailscale.update(cx, |store, _| {
                store.snapshot = TailscaleSnapshotDto {
                    config: TailscaleConfigDto::default(),
                    status: TailscaleStatusDto {
                        state: state.into(),
                        ..TailscaleStatusDto::default()
                    },
                };
                store.loaded = true;
            });
            cx.update(|cx| crate::install_state_for_test(stores, cx));

            let task = cx
                .update(|cx| fetch("https://ai.internal.lan/".into(), cx))
                .expect("the app's state is installed");
            let rule = cx.foreground_executor().block_test(task);
            assert!(rule == Ok(Some(refusing)), "{state}");
            assert_eq!(
                daemon.calls::<methods::TailscaleWebviewProxy>().len(),
                1,
                "{state}"
            );
        }
    }
}
