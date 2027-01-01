//! Configures `WKWebsiteDataStore.proxyConfigurations` (macOS 14+) to route
//! matching traffic through Conduit's authenticated loopback Tailscale
//! HTTP CONNECT proxy.

use std::ffi::{CString, c_char, c_void};

use conduit_protocol::TailscaleWebViewProxyDto;
use futures::FutureExt as _;
use futures::channel::oneshot;
use gpui_kit::{App, Task};
use objc2::msg_send;
use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2_foundation::NSArray;
use wry::WebViewExtMacOS as _;

use super::{NoPage, load_failure};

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
    routing: Option<String>,
    cx: &App,
) -> Option<Task<Result<Option<TailscaleWebViewProxyDto>, String>>> {
    let state = cx.try_global::<crate::AppState>()?;
    Some(
        state
            .stores
            .tailscale
            .read(cx)
            .webview_proxy(target_url, routing, cx),
    )
}

/// Runs `open` with the daemon's rule for `target_url` as it stands then:
/// a rule asked for while a `tailscale.changed` came in is asked for again.
/// `open` (which builds the window and starts [`follow`]ing changes) runs
/// in the same turn as that last check, so no change falls between the
/// answer and the window's subscription. `failed` takes a lookup that
/// failed, or a rule that shows no page while the saved servers can't be
/// read: no window opens then. Without the app's state, `open` runs with no rule.
pub fn with_current_rule<T: 'static>(
    target_url: String,
    routing: Option<String>,
    cx: &mut App,
    open: impl FnOnce(Option<TailscaleWebViewProxyDto>, &mut App) -> Task<T> + 'static,
    failed: impl FnOnce(NoPage) -> T + 'static,
) -> Task<T> {
    let Some(store) = cx
        .try_global::<crate::AppState>()
        .map(|state| state.stores.tailscale.clone())
    else {
        return open(None, cx);
    };
    cx.spawn(async move |cx: &mut gpui_kit::AsyncApp| {
        let mut open = Some(open);
        loop {
            let (seen, asking) = cx.update(|cx| {
                let store = store.read(cx);
                (
                    store.changes(),
                    store.webview_proxy(target_url.clone(), routing.clone(), cx),
                )
            });
            let rule = match asking.await {
                Ok(rule) => rule,
                Err(e) => return failed(NoPage::Rule(e)),
            };
            let unread = servers_unread(rule.as_ref(), &target_url);
            let opened = cx.update(|cx| {
                (store.read(cx).changes() == seen).then(|| {
                    let open = open.take().filter(|_| !unread)?;
                    Some(open(rule, cx))
                })
            });
            match opened {
                Some(Some(opened)) => return opened.await,
                Some(None) => return failed(NoPage::ServersUnread),
                None => {}
            }
        }
    })
}

/// Whether a navigation committed in a window since its first page was
/// last asked for: wry's `PageLoadEvent::Started` is WebKit's
/// `didCommitNavigation`. Of one that failed, or that the window's rule stopped,
/// [`load_failure`] tells.
#[derive(Clone, Default)]
pub struct Commits(
    std::rc::Rc<std::cell::Cell<bool>>,
    pub(super) load_failure::Stopped,
);

impl Commits {
    /// Whether a navigation committed since the first page was last asked for.
    pub fn any(&self) -> bool {
        self.0.get()
    }

    /// Takes a page-load `event` from the window's web view.
    pub fn saw(&self, event: &wry::PageLoadEvent) {
        if matches!(event, wry::PageLoadEvent::Started) {
            self.0.set(true);
            self.1.new_windows.page_shown();
        }
    }
}

/// Keeps an open window's proxy current: a node that restarts
/// serves its proxy on another port with other credentials, which
/// the settings applied when the window opened no longer name, and
/// one that connects after the window opened has a proxy to give it.
/// A rule that cannot be read again, or attached, may leave the window
/// going past what is saved now: `refuse` then takes why, once, and the
/// window ends ([`cut_short`]), as one whose first rule cannot be read
/// never opens. So does one that shows no page yet and gets none because the
/// saved servers can't be read, one whose page WebKit can't load, and one whose
/// page goes to an address that the window's rule keeps it from.
pub(super) fn follow(
    webview: &wry::WebView,
    target_url: String,
    routing: Option<String>,
    shown: super::Shown,
    commits: Commits,
    refuse: oneshot::Sender<NoPage>,
    cx: &mut gpui_kit::Context<gpui_webview::WebView>,
) {
    let refuse = Refuse::new(refuse);
    let failed = refuse.clone();
    let failures = load_failure::tell(webview, commits.1.clone(), move |why| failed.with(why));
    let shown = std::cell::RefCell::new(shown);
    let target = target_url.clone();
    let take = move |webview: &mut gpui_webview::WebView,
                     next: Option<TailscaleWebViewProxyDto>| {
        let before = shown.borrow().seen(commits.0.get());
        if !before.takes(next.as_ref()) {
            return Ok(());
        }
        // No rule (nothing the page needs goes through the node) lifts the
        // one it had.
        if !attach(webview.raw(), next.as_ref()) {
            let why = "the Tailscale rule could not be attached";
            return Err(NoPage::Rule(why.into()));
        }
        if before.page != super::Page::Shown && servers_unread(next.as_ref(), &target) {
            return Err(NoPage::ServersUnread);
        }
        let at_start = before.at_start(|| current_url(webview.raw()), &target);
        let reloaded = before.loads_again(next.as_ref(), at_start, &target);
        if reloaded {
            commits.0.set(false);
            let _ = webview.raw().load_url(&target);
        }
        *shown.borrow_mut() = before.after(next, reloaded, &target);
        Ok(())
    };
    let following = follow_page(target_url, routing, or_refuse(refuse, take), cx);
    cx.on_release(move |_, _| drop((following, failures)))
        .detach();
}

/// Ends a window with why, once.
#[derive(Clone)]
struct Refuse(std::rc::Rc<std::cell::Cell<Option<oneshot::Sender<NoPage>>>>);

impl Refuse {
    fn new(refuse: oneshot::Sender<NoPage>) -> Self {
        Self(std::rc::Rc::new(std::cell::Cell::new(Some(refuse))))
    }

    fn with(&self, why: NoPage) {
        if let Some(refuse) = self.0.take() {
            // A blocked page's host is the user's own business.
            match &why {
                NoPage::Blocked(_) => log::warn!("sso: the window ends: a page was blocked"),
                _ => log::warn!("sso: the window ends: {why:?}"),
            }
            let _ = refuse.send(why);
        }
    }
}

/// Whether `rule` keeps the page at `target` off because the saved servers
/// can't be read.
fn servers_unread(rule: Option<&TailscaleWebViewProxyDto>, target: &str) -> bool {
    rule.is_some_and(|rule| rule.servers_unread && refuses(rule, target))
}

/// A window's rule for [`follow_page`]: `take` says why the window can't go on
/// with it. `refuse` takes, once, that or why a rule could not be read.
fn or_refuse<T>(
    refuse: Refuse,
    take: impl Fn(&mut T, Option<TailscaleWebViewProxyDto>) -> Result<(), NoPage>,
) -> impl Fn(&mut T, Result<Option<TailscaleWebViewProxyDto>, String>, &mut gpui_kit::Context<T>) {
    move |window, next, _| {
        let why = match next {
            Ok(next) => match take(window, next) {
                Ok(()) => return,
                Err(why) => why,
            },
            Err(why) => NoPage::Rule(why),
        };
        refuse.with(why);
    }
}

/// What ends a window that is neither closed nor done: `timed_out` at its
/// `timeout`, or `failed` with why once [`follow`] `refused` it.
pub(super) async fn cut_short<T, W>(
    timeout: impl Future<Output = ()>,
    refused: impl Future<Output = Result<W, oneshot::Canceled>>,
    timed_out: T,
    failed: impl FnOnce(W) -> T,
) -> T {
    let (timeout, refused) = (timeout.fuse(), refused.fuse());
    futures::pin_mut!(timeout, refused);
    futures::select_biased! {
        why = refused => match why {
            Ok(why) => failed(why),
            Err(_) => {
                timeout.await;
                timed_out
            }
        },
        _ = timeout => timed_out,
    }
}

/// Keeps the rule of a page (an embed, a port preview, a sign-in window)
/// current while it is held. Dropping it, as the page goes, also drops the
/// lookup under way.
pub struct Following {
    _changes: gpui_kit::Subscription,
    /// The newest lookup: starting another drops the one before it.
    _lookup: std::rc::Rc<std::cell::RefCell<Option<Task<()>>>>,
}

/// Asks for the rule for `target`, with a `routing` typed for it, again
/// whenever Tailscale changes, and gives `take` the answer. `take` ends the
/// page when the lookup failed or the rule can't be attached: under the rule
/// it had, the page could reach a server set to Always since, on the ordinary
/// network.
pub fn follow_page<V: 'static>(
    target: String,
    routing: Option<String>,
    take: impl Fn(&mut V, Result<Option<TailscaleWebViewProxyDto>, String>, &mut gpui_kit::Context<V>)
    + 'static,
    cx: &mut gpui_kit::Context<V>,
) -> Option<Following> {
    let take = std::rc::Rc::new(take);
    let store = cx.try_global::<crate::AppState>()?.stores.tailscale.clone();
    let lookup = std::rc::Rc::new(std::cell::RefCell::new(None));
    let newest = std::rc::Rc::downgrade(&lookup);
    let changes = cx.observe(&store, move |_, _, cx| {
        let Some(newest) = newest.upgrade() else {
            return;
        };
        let Some(asking) = fetch(target.clone(), routing.clone(), cx) else {
            return;
        };
        let take = take.clone();
        *newest.borrow_mut() = Some(cx.spawn(
            async move |this: gpui_kit::WeakEntity<V>, cx: &mut gpui_kit::AsyncApp| {
                let rule = asking.await;
                let _ = this.update(cx, |page, cx| take(page, rule, cx));
            },
        ));
    });
    Some(Following {
        _changes: changes,
        _lookup: lookup,
    })
}

/// Gives `webview` this `rule`, or none. False when it can't be attached.
#[must_use]
pub fn attach(webview: &wry::WebView, rule: Option<&TailscaleWebViewProxyDto>) -> bool {
    let attached = match rule {
        Some(rule) => apply(webview, rule),
        None => {
            set_page_script(&webview.manager(), "");
            clear(webview);
            true
        }
    };
    if !attached {
        log::error!("the Tailscale rule could not be attached to a web view");
    }
    attached
}

/// Attaches a window's first `rule` and loads `target` under it, when it
/// could be attached, and says what the window has. A window with no rule
/// loads its page from the builder already.
pub(super) fn open_first_page(
    webview: &wry::WebView,
    rule: Option<&TailscaleWebViewProxyDto>,
    target: &str,
) -> super::Shown {
    let Some(rule) = rule else {
        return super::Shown::opened(None, true, target);
    };
    let attached = apply(webview, rule);
    if !attached {
        log::error!("sso: the Tailscale rule could not be attached");
    }
    let shown = super::Shown::opened(Some(rule.clone()), attached, target);
    if shown.page == super::Page::Pending {
        let _ = webview.load_url(target);
    }
    shown
}

/// Whether `rule` keeps a page at `target` off: it covers the page and
/// does not carry it through a working proxy (the node is not ready).
pub fn refuses(rule: &TailscaleWebViewProxyDto, target: &str) -> bool {
    super::Shown::opened(Some(rule.clone()), true, target).page == super::Page::KeptOff
}

/// The web view's URL, or none while it has none: before a navigation
/// commits, or after a first one failed. `wry`'s own `url()` unwraps that
/// (`url_from_webview` in `lb-wry` 0.53.3, `src/wkwebview/mod.rs`), which
/// would panic; this reads WebKit's optional `URL` as it is.
fn current_url(webview: &wry::WebView) -> Option<String> {
    let wk = webview.webview();
    let url: Option<Retained<objc2_foundation::NSURL>> = unsafe { msg_send![&*wk, URL] };
    let text: Option<Retained<objc2_foundation::NSString>> =
        unsafe { msg_send![&*url?, absoluteString] };
    text.map(|text| text.to_string())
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

/// What a script of [`set_page_script`] starts with, to be known by.
const PAGE_SCRIPT_MARK: &str = "// Conduit's Tailscale page script\n";

/// Gives the pages a web view with this `content` controller loads from now on
/// `script`, for every frame and before their own
/// ([`TailscaleWebViewProxyDto::page_script`]), in place of the one it had.
/// Empty is none. Every other script stays.
fn set_page_script(content: &AnyObject, script: &str) {
    use objc2::rc::Allocated;
    use objc2_foundation::NSString;
    let wanted: Vec<String> = (!script.is_empty())
        .then(|| format!("{PAGE_SCRIPT_MARK}{script}"))
        .into_iter()
        .collect();
    // SAFETY: WebKit's documented API, on the main thread.
    unsafe {
        let has: Retained<NSArray<AnyObject>> = msg_send![content, userScripts];
        let (mut own, mut others) = (vec![], vec![]);
        for script in has.iter() {
            let source: Retained<NSString> = msg_send![&*script, source];
            let source = source.to_string();
            if source.starts_with(PAGE_SCRIPT_MARK) {
                own.push(source);
            } else {
                others.push(script);
            }
        }
        if own == wanted {
            return;
        }
        // WebKit takes away all of them or none.
        let _: () = msg_send![content, removeAllUserScripts];
        for script in &others {
            let _: () = msg_send![content, addUserScript: &**script];
        }
        for source in &wanted {
            let alloc: Allocated<AnyObject> = msg_send![objc2::class!(WKUserScript), alloc];
            // WKUserScriptInjectionTimeAtDocumentStart.
            let script: Retained<AnyObject> = msg_send![
                alloc,
                initWithSource: &*NSString::from_str(source),
                injectionTime: 0isize,
                forMainFrameOnly: false
            ];
            let _: () = msg_send![content, addUserScript: &*script];
        }
    }
}

/// Attaches `cfg` to `webview`'s non-persistent `WKWebsiteDataStore`
/// via `setProxyConfigurations:` (macOS 14+). False when a rule that was
/// needed could not be attached: a page it covers must not be loaded then.
#[must_use]
pub fn apply(webview: &wry::WebView, cfg: &TailscaleWebViewProxyDto) -> bool {
    set_page_script(&webview.manager(), &cfg.page_script);
    if !cfg.enabled || cfg.port <= 0 {
        return true;
    }
    let Ok(host) = CString::new(cfg.host.as_str()) else {
        return false;
    };
    let Ok(port) = CString::new(cfg.port.to_string()) else {
        return false;
    };
    unsafe {
        let endpoint = nw_endpoint_create_host(host.as_ptr(), port.as_ptr());
        if endpoint.is_null() {
            return false;
        }
        let proxy = nw_proxy_config_create_http_connect(endpoint, std::ptr::null_mut());
        nw_release(endpoint);
        if proxy.is_null() {
            return false;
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
    true
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{
        TailscaleConfigDto, TailscaleSnapshotDto, TailscaleStatusDto, TailscaleWebViewProxyDto,
        methods,
    };
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::{NoPage, Refuse, cut_short, fetch, follow_page, or_refuse, with_current_rule};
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
                page_script: String::new(),
                servers_unread: false,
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
                .update(|cx| fetch("https://ai.internal.lan/".into(), None, cx))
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

    /// A `tailscale.changed` that reaches the app while a window's rule is
    /// being asked for may leave that rule stale.
    #[gpui_kit::test]
    fn a_change_while_the_rule_is_asked_for_asks_again_before_the_window_opens(
        cx: &mut TestAppContext,
    ) {
        let daemon = FakeDaemon::new();
        let refusing = TailscaleWebViewProxyDto {
            page_script: String::new(),
            servers_unread: false,
            enabled: true,
            host: "127.0.0.1".into(),
            port: 1,
            username: String::new(),
            password: String::new(),
            match_domains: vec!["ai.internal.lan".into()],
            excluded_domains: vec![],
        };
        let none = TailscaleWebViewProxyDto {
            enabled: false,
            port: 0,
            match_domains: vec![],
            ..refusing.clone()
        };
        daemon
            .once::<methods::TailscaleWebviewProxy>(Ok(none))
            .returns::<methods::TailscaleWebviewProxy>(refusing.clone());
        let temp = crate::temp_dir_for_test();
        let stores = cx.update(|cx| crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx));
        let tailscale = stores.tailscale.clone();
        cx.update(|cx| crate::install_state_for_test(stores, cx));

        let held = daemon.hold::<methods::TailscaleWebviewProxy>();
        let opened = std::rc::Rc::new(std::cell::RefCell::new(Vec::new()));
        let task = cx.update(|cx| {
            let opened = opened.clone();
            with_current_rule(
                "https://ai.internal.lan/".into(),
                None,
                cx,
                move |rule, _| {
                    opened.borrow_mut().push(rule);
                    gpui_kit::Task::ready(())
                },
                |_| (),
            )
        });
        cx.run_until_parked();
        tailscale.update(cx, |store, cx| {
            store.apply_event(
                TailscaleSnapshotDto {
                    config: TailscaleConfigDto::default(),
                    status: TailscaleStatusDto::default(),
                },
                cx,
            )
        });
        held.release();
        cx.foreground_executor().block_test(task);

        assert!(*opened.borrow() == vec![Some(refusing)]);
        assert_eq!(daemon.calls::<methods::TailscaleWebviewProxy>().len(), 2);
    }

    /// While the saved servers can't be read no window opens, and whoever asked
    /// for it is told why; a page the rule lets through opens all the same.
    #[gpui_kit::test]
    fn no_window_opens_while_the_saved_servers_are_unread(cx: &mut TestAppContext) {
        let unread = TailscaleWebViewProxyDto {
            enabled: true,
            host: "127.0.0.1".into(),
            port: 1,
            servers_unread: true,
            ..TailscaleWebViewProxyDto::default()
        };
        let through = TailscaleWebViewProxyDto {
            port: 1055,
            username: "u".into(),
            servers_unread: false,
            ..unread.clone()
        };
        for (rule, opens) in [(unread, false), (through, true)] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::TailscaleWebviewProxy>(rule);
            let temp = crate::temp_dir_for_test();
            let stores =
                cx.update(|cx| crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx));
            cx.update(|cx| crate::install_state_for_test(stores, cx));
            let task = cx.update(|cx| {
                let url = "https://ai.internal.lan/".to_string();
                with_current_rule(url, None, cx, |_, _| gpui_kit::Task::ready(Ok(())), Err)
            });
            let came = cx.foreground_executor().block_test(task);
            assert_eq!(
                came,
                if opens {
                    Ok(())
                } else {
                    Err(NoPage::ServersUnread)
                }
            );
        }
    }

    /// #1864: an open window whose rule cannot be read again at a Tailscale
    /// change, or cannot be attached, is refused with why, not left on its
    /// old rule. One whose rule is had, or a failure a newer lookup
    /// overtook, goes on.
    #[gpui_kit::test]
    fn an_open_window_whose_rule_cannot_be_refreshed_is_refused(cx: &mut TestAppContext) {
        let lost = || {
            Err(conduit_daemon::protocol::error(
                conduit_daemon::protocol::codes::DISCONNECTED,
                "lost",
            ))
        };
        let rule = TailscaleWebViewProxyDto {
            page_script: String::new(),
            servers_unread: false,
            enabled: true,
            host: "127.0.0.1".into(),
            port: 1,
            username: String::new(),
            password: String::new(),
            match_domains: vec!["ai.internal.lan".into()],
            excluded_domains: vec![],
        };
        struct Window {
            _following: Option<super::Following>,
        }
        for (case, first, attaches, changes, refused) in [
            ("the rule is had", Ok(rule.clone()), true, 1, false),
            ("not read", lost(), true, 1, true),
            ("not attached", Ok(rule.clone()), false, 1, true),
            ("a newer lookup is answered", lost(), true, 2, false),
        ] {
            let daemon = FakeDaemon::new();
            daemon
                .once::<methods::TailscaleWebviewProxy>(first)
                .returns::<methods::TailscaleWebviewProxy>(rule.clone());
            let temp = crate::temp_dir_for_test();
            let stores =
                cx.update(|cx| crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx));
            let tailscale = stores.tailscale.clone();
            cx.update(|cx| crate::install_state_for_test(stores, cx));
            let (refuse, mut why) = futures::channel::oneshot::channel::<NoPage>();
            let window = cx.new(|cx| Window {
                _following: follow_page(
                    "https://ai.internal.lan/".into(),
                    None,
                    or_refuse(Refuse::new(refuse), move |_: &mut Window, _| {
                        attaches.then_some(()).ok_or(NoPage::ServersUnread)
                    }),
                    cx,
                ),
            });
            let held = daemon.hold::<methods::TailscaleWebviewProxy>();
            for _ in 0..changes {
                tailscale.update(cx, |_, cx| cx.notify());
                cx.run_until_parked();
            }
            held.release();
            cx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::TailscaleWebviewProxy>().len(),
                changes,
                "{case}"
            );
            assert_eq!(matches!(why.try_recv(), Ok(Some(_))), refused, "{case}");
            drop(window);
        }
    }

    /// A refused window ends as failed with why; one that is not runs out
    /// its time, also once nothing can refuse it any more.
    #[test]
    fn a_refused_window_fails_with_the_reason() {
        use futures::channel::oneshot;
        use futures::executor::block_on;
        let end = |refused, timeout: bool| {
            block_on(async move {
                let timer = async move {
                    if !timeout {
                        futures::future::pending::<()>().await;
                    }
                };
                cut_short(timer, refused, "timed out".to_string(), |why| why).await
            })
        };
        let (refuse, refused) = oneshot::channel();
        refuse.send("no rule".to_string()).unwrap();
        assert_eq!(end(refused, false), "no rule");
        let (refuse, refused) = oneshot::channel::<String>();
        assert_eq!(end(refused, true), "timed out");
        drop(refuse);
        let (_, refused) = oneshot::channel::<String>();
        assert_eq!(end(refused, true), "timed out");
    }

    /// A page is given only the newest lookup's answer, a failed one too,
    /// and none once it stopped following.
    #[gpui_kit::test]
    fn a_page_takes_the_newest_answer_until_it_goes(cx: &mut TestAppContext) {
        #[derive(Default)]
        struct Page {
            taken: Vec<Result<bool, ()>>,
            following: Option<super::Following>,
        }

        let daemon = FakeDaemon::new();
        daemon
            .once::<methods::TailscaleWebviewProxy>(Ok(TailscaleWebViewProxyDto::default()))
            .once::<methods::TailscaleWebviewProxy>(Err(conduit_daemon::protocol::error(
                conduit_daemon::protocol::codes::DISCONNECTED,
                "lost",
            )))
            .returns::<methods::TailscaleWebviewProxy>(TailscaleWebViewProxyDto::default());
        let temp = crate::temp_dir_for_test();
        let stores = cx.update(|cx| crate::stores::Stores::for_test(daemon.rpc(), temp.path(), cx));
        let tailscale = stores.tailscale.clone();
        cx.update(|cx| crate::install_state_for_test(stores, cx));
        let page = cx.new(|cx| Page {
            taken: vec![],
            following: follow_page(
                String::new(),
                None,
                |page: &mut Page, rule, _| {
                    page.taken
                        .push(rule.map(|rule| rule.is_some()).map_err(|_| ()))
                },
                cx,
            ),
        });
        let change = |cx: &mut TestAppContext| {
            tailscale.update(cx, |store, cx| {
                store.apply_event(
                    TailscaleSnapshotDto {
                        config: TailscaleConfigDto::default(),
                        status: TailscaleStatusDto::default(),
                    },
                    cx,
                )
            });
            cx.run_until_parked();
        };

        let held = daemon.hold::<methods::TailscaleWebviewProxy>();
        change(cx);
        change(cx);
        held.release();
        cx.run_until_parked();
        page.read_with(cx, |page, _| assert_eq!(page.taken, vec![Err(())]));

        let held = daemon.hold::<methods::TailscaleWebviewProxy>();
        change(cx);
        page.update(cx, |page, _| page.following = None);
        held.release();
        cx.run_until_parked();
        change(cx);
        page.read_with(cx, |page, _| assert_eq!(page.taken.len(), 1));
        assert_eq!(daemon.calls::<methods::TailscaleWebviewProxy>().len(), 3);
    }
}
