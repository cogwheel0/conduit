//! What keeps a web view that shows someone else's page (a preview, HTML a
//! tool returned, an MCP App) to the hosts it may reach, below the page's own
//! policy, which WebKit does not ask for every connection:
//!
//! * content rules ([`host_rules`]), and the page is loaded only once they are
//!   set ([`HeldPage`]); where they can't be set, no page is;
//! * [`frame_scripts`] in every frame, before the page's own scripts.

use std::cell::{Cell, RefCell};
use std::rc::Rc;

use futures::channel::oneshot;
use serde_json::{Value, json};

/// Takes WebRTC, which neither a policy nor a content rule covers, out of a
/// frame (the core's `webEmbedBlockedNetworkScript`).
pub const NETWORK_SCRIPT: &str = r#"  (() => {
    for (const name of [
      'RTCPeerConnection', 'webkitRTCPeerConnection', 'RTCIceTransport',
    ]) {
      try {
        Object.defineProperty(window, name, {
          value: undefined, writable: false, configurable: false,
        });
      } catch (_) {}
    }
  })();
"#;

/// Marks a page's script elements with the nonce its policy asks for, without
/// which none of them run (the core's `pageScriptNoncesScript`).
const SCRIPT_NONCES: &str = r#"(() => {
  if (location.protocol !== 'about:') return;
  const mark = (node) => {
    // The attribute: a clone has no more than that.
    if (node.localName === 'script') node.setAttribute('nonce', 'conduit');
  };
  const markIn = (root) => {
    root.querySelectorAll('script').forEach(mark);
    return root;
  };
  const wrap = (owner, name, make) => {
    const own = owner.prototype[name];
    owner.prototype[name] = function (...of) { return make.call(this, own, of); };
  };
  for (const name of ['createElement', 'createElementNS']) {
    wrap(Document, name, function (make, of) {
      const made = make.apply(this, of);
      mark(made);
      return made;
    });
  }
  wrap(Range, 'createContextualFragment', function (make, of) {
    return markIn(make.apply(this, of));
  });
  // What a template holds is in no page that is watched, and runs as soon as it
  // is put into one.
  const template = HTMLTemplateElement.prototype;
  const content = Object.getOwnPropertyDescriptor(template, 'content');
  Object.defineProperty(template, 'content', {
    ...content,
    get() { return markIn(content.get.call(this)); },
  });
  for (const name of ['write', 'writeln']) {
    wrap(Document, name, function (write, of) {
      return write.call(this,
        of.join('').replace(/<script(?=[\s/>])/gi, '$& nonce=conduit '));
    });
  }
  const watch = (root) => observer.observe(root, {childList: true, subtree: true});
  const observer = new MutationObserver((records) => {
    for (const {addedNodes} of records) {
      for (const node of addedNodes) {
        mark(node);
        if (!node.shadowRoot) continue;
        watch(markIn(node.shadowRoot));
      }
    }
  });
  watch(document);
})();
"#;

/// What runs first in every frame of a held page.
pub fn frame_scripts() -> String {
    format!("{NETWORK_SCRIPT}\n{SCRIPT_NONCES}")
}

const SCHEMES: [&str; 2] = ["^https?://", "^wss?://"];

/// The WebKit content rules of the core's `webViewHostRules`, which says what
/// each is for; `host_rules.json` holds the two together.
pub fn host_rules(hosts: &[String], frame_hosts: &[String]) -> Value {
    let rule = |action: &str, address: &str| {
        json!({
            "trigger": {"url-filter": address, "url-filter-is-case-sensitive": false},
            "action": {"type": action},
        })
    };
    let mut rules: Vec<Value> = SCHEMES
        .iter()
        .map(|scheme| {
            let mut block = rule("block", scheme);
            block["trigger"]["resource-type"] = json!([
                "document",
                "font",
                "image",
                "media",
                "raw",
                "script",
                "style-sheet",
                "svg-document"
            ]);
            block
        })
        .collect();
    let patterns = |hosts: &[String], out: &mut Vec<String>| {
        for host in hosts.iter().filter_map(|h| Declared::read(h)) {
            let host = host.pattern();
            if !out.contains(&host) {
                out.push(host);
            }
        }
    };
    let (mut allowed, mut sites) = (vec![], vec![]);
    patterns(hosts, &mut allowed);
    patterns(frame_hosts, &mut allowed);
    patterns(frame_hosts, &mut sites);
    for host in allowed {
        for scheme in SCHEMES {
            rules.push(rule("ignore-previous-rules", &format!("{scheme}{host}")));
        }
    }
    if !sites.is_empty() {
        let sites: Vec<_> = sites
            .iter()
            .map(|site| format!("^https?://{site}"))
            .collect();
        let mut inside = rule("ignore-previous-rules", ".*");
        inside["trigger"]["load-context"] = json!(["child-frame"]);
        inside["trigger"]["if-frame-url"] = json!(sites);
        rules.push(inside);
    }
    Value::Array(rules)
}

/// A host as an MCP App declares it.
struct Declared {
    scheme: String,
    /// Every host under it, not itself.
    under: bool,
    host: String,
    port: u32,
    own_port: bool,
}

impl Declared {
    /// None for one that is not written as a host.
    fn read(declared: &str) -> Option<Self> {
        let declared = declared.trim().to_lowercase();
        let (scheme, rest) = declared.split_once("://")?;
        let standard = match scheme {
            "https" | "wss" => 443,
            "http" | "ws" => 80,
            _ => return None,
        };
        let rest = rest.strip_suffix('/').unwrap_or(rest);
        let (under, rest) = match rest.strip_prefix("*.") {
            Some(rest) => (true, rest),
            None => (false, rest),
        };
        let (host, port) = if rest.starts_with('[') {
            let (host, port) = rest.split_at(rest.find(']')? + 1);
            let inside = &host[1..host.len() - 1];
            let six = |c: char| c.is_ascii_hexdigit() || c == ':';
            (!inside.is_empty() && inside.chars().all(six)).then_some((host, port))?
        } else {
            let (host, port) = rest.split_at(rest.find(':').unwrap_or(rest.len()));
            let named = |c: char| c.is_ascii_alphanumeric() || c == '.' || c == '-';
            (!host.is_empty() && host.chars().all(named)).then_some((host, port))?
        };
        let port = match port.strip_prefix(':') {
            None if port.is_empty() => standard,
            Some(digits) if digits.len() <= 5 && digits.bytes().all(|b| b.is_ascii_digit()) => {
                digits.parse().ok()?
            }
            _ => return None,
        };
        Some(Self {
            scheme: scheme.to_string(),
            under,
            host: host.to_string(),
            port,
            own_port: port == standard,
        })
    }

    /// Its address pattern, after the scheme.
    fn pattern(&self) -> String {
        let mut out = String::from(if self.under { r"[^/]*\." } else { "" });
        for c in self.host.chars() {
            if matches!(c, '.' | '[' | ']') {
                out.push('\\');
            }
            out.push(c);
        }
        // An address leaves its scheme's own port out.
        if !self.own_port {
            out.push_str(&format!(":{}", self.port));
        }
        out.push('/');
        out
    }

    fn names(&self, url: &url::Url) -> bool {
        url.scheme() == self.scheme
            && url.port_or_known_default().map(u32::from) == Some(self.port)
            && url.username().is_empty()
            && url.password().is_none()
            && url.host_str().is_some_and(|host| {
                if self.under {
                    host.strip_suffix(&self.host)
                        .is_some_and(|sub| sub.len() > 1 && sub.ends_with('.'))
                } else {
                    host == self.host
                }
            })
    }
}

/// Whether `url` has a user's place with something in it. A lone `:` there is
/// gone once parsed, and the core refuses it.
fn has_user_place(url: &str) -> bool {
    let after = url.split_once("://").map_or("", |(_, after)| after);
    let authority = after.split(['/', '\\', '?', '#']).next().unwrap_or("");
    authority
        .rsplit_once('@')
        .is_some_and(|(user, _)| !user.is_empty())
}

/// Whether `url` is a document that a page wrote into a frame of its own (the
/// core's `isOwnFrameDocument`).
fn own_frame_document(url: &str) -> bool {
    url == "about:srcdoc" || url.starts_with("about:srcdoc#")
}

/// A web view's answer to where its page may go, by `may`. The view starts the
/// page it is given at `about:blank`, and doesn't say which frame asks: so that
/// one passes once, before anything of the page runs.
pub fn from_its_start(may: impl Fn(&str) -> bool) -> impl Fn(String) -> bool {
    let started = std::cell::Cell::new(false);
    move |url| url == "about:blank" && !started.replace(true) || may(&url)
}

/// Whether a frame of a page may show `url`: its own documents, and the sites
/// of `frame_hosts`.
pub fn frame_may_show(url: &str, frame_hosts: &[String]) -> bool {
    own_frame_document(url)
        || !has_user_place(url)
            && url::Url::parse(url).is_ok_and(|url| {
                frame_hosts
                    .iter()
                    .filter_map(|host| Declared::read(host))
                    .any(|host| host.names(&url))
            })
}

/// For a page that is loaded once and never goes anywhere: whether it may go to
/// an address. Its own document and the frame in it may, once each. After that
/// nothing may, not even an empty page: a link to `#there` in such a frame leads
/// to one, and it would take the place of what the page shows.
pub fn only_its_start() -> impl Fn(&str) -> bool {
    let left = [Cell::new(true), Cell::new(true)];
    move |url| match url {
        "about:blank" => left[0].replace(false),
        "about:srcdoc" => left[1].replace(false),
        _ => false,
    }
}

/// A web view's side of [`HeldPage`].
pub trait PageView {
    /// Sets content rules (a rule list's JSON), then says whether they are.
    fn set_rules(&self, rules: &str, done: Box<dyn FnOnce(bool)>);
    fn load(&self, page: &Page);
}

/// What a [`HeldPage`] shows.
#[derive(Clone, Debug, PartialEq)]
pub enum Page {
    Html(String),
    /// The page at an address.
    At(String),
}

enum Stage {
    /// The rules are on their way; the page to load after them.
    Waiting(Option<Page>),
    Held,
    Refused,
}

struct Shared<V> {
    view: V,
    stage: RefCell<Stage>,
}

/// A web view whose pages load only once its content rules are set.
pub struct HeldPage<V> {
    shared: Rc<Shared<V>>,
    refused: RefCell<Option<oneshot::Receiver<()>>>,
}

impl<V: PageView + 'static> HeldPage<V> {
    pub fn new(view: V, rules: &Value) -> Self {
        let shared = Rc::new(Shared {
            view,
            stage: RefCell::new(Stage::Waiting(None)),
        });
        let (tx, rx) = oneshot::channel();
        let weak = Rc::downgrade(&shared);
        shared.view.set_rules(
            &rules.to_string(),
            Box::new(move |set| {
                // A view that is gone takes no page.
                let Some(shared) = weak.upgrade() else { return };
                let next = if set { Stage::Held } else { Stage::Refused };
                let before = shared.stage.replace(next);
                if !set {
                    let _ = tx.send(());
                } else if let Stage::Waiting(Some(page)) = before {
                    shared.view.load(&page);
                }
            }),
        );
        Self {
            shared,
            refused: RefCell::new(Some(rx)),
        }
    }

    /// Loads `html`, or keeps it (the last page asked for) until the rules are set.
    pub fn load(&self, html: &str) {
        self.show(Page::Html(html.to_string()));
    }

    /// As [`Self::load`], for the page at `address`.
    pub fn go(&self, address: &str) {
        self.show(Page::At(address.to_string()));
    }

    fn show(&self, page: Page) {
        let mut stage = self.shared.stage.borrow_mut();
        match &mut *stage {
            Stage::Waiting(next) => *next = Some(page),
            Stage::Held => {
                drop(stage);
                self.shared.view.load(&page);
            }
            Stage::Refused => {}
        }
    }

    /// Answers when the rules can't be set, once; cancelled when they are.
    pub fn refused(&self) -> Option<oneshot::Receiver<()>> {
        self.refused.borrow_mut().take()
    }
}

#[cfg(target_os = "macos")]
pub use mac::{Web, hold_at};

#[cfg(target_os = "macos")]
mod mac {
    use std::cell::Cell;
    use std::sync::atomic::{AtomicU64, Ordering};

    use block2::RcBlock;
    use objc2::rc::Retained;
    use objc2::runtime::AnyObject;
    use objc2::{class, msg_send};
    use objc2_foundation::{NSString, NSURL, NSURLRequest};
    use objc2_web_kit::{WKUserContentController, WKWebView};
    use serde_json::Value;
    use wry::WebViewExtMacOS as _;

    use super::{HeldPage, Page, PageView};

    pub struct Web {
        pub view: Retained<WKWebView>,
        pub content: Retained<WKUserContentController>,
        /// The address its pages load at; without one, a blank page's.
        pub address: Option<String>,
    }

    /// Holds `webview` to `rules`, an array of them, and to
    /// [`crate::shell::web_gate::PLAIN_HTTP`]: its pages load through what this
    /// returns, at `address`. Called by the gate alone.
    pub fn hold_at(
        address: Option<String>,
        webview: &wry::WebView,
        rules: &Value,
    ) -> HeldPage<Web> {
        HeldPage::new(
            Web {
                view: Retained::into_super(webview.webview()),
                content: webview.manager(),
                address,
            },
            rules,
        )
    }

    /// A name no other list has, in this process or another. WebKit writes a
    /// list to a file of its name, then reads back whatever is there by then:
    /// under a shared name that can be another process's, read as nonsense.
    fn list_name() -> Retained<NSString> {
        static LISTS: AtomicU64 = AtomicU64::new(0);
        let since = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_nanos());
        NSString::from_str(&format!(
            "held-page-{}-{since}-{}",
            std::process::id(),
            LISTS.fetch_add(1, Ordering::Relaxed)
        ))
    }

    impl PageView for Web {
        /// The rule for plain http is a list of its own: what one list lets through
        /// says nothing to another.
        fn set_rules(&self, rules: &str, done: Box<dyn FnOnce(bool)>) {
            let content = self.content.clone();
            let rules = rules.to_string();
            let plain = crate::shell::web_gate::plain_http_rules().to_string();
            add_list(
                self.content.clone(),
                &plain,
                Box::new(move |set| {
                    if set && rules != "[]" {
                        add_list(content, &rules, done);
                    } else {
                        done(set);
                    }
                }),
            );
        }

        fn load(&self, page: &Page) {
            let url = |a: &str| NSURL::URLWithString(&NSString::from_str(a));
            // SAFETY: as wry's own `load_html` and `load_url`.
            unsafe {
                match page {
                    Page::Html(html) => {
                        let base = self.address.as_deref().and_then(url);
                        self.view
                            .loadHTMLString_baseURL(&NSString::from_str(html), base.as_deref());
                    }
                    Page::At(address) => {
                        if let Some(url) = url(address) {
                            self.view.loadRequest(&NSURLRequest::requestWithURL(&url));
                        }
                    }
                }
            }
        }
    }

    /// Adds the content `rules` to a web view's `content`, then says whether it did.
    fn add_list(
        content: Retained<WKUserContentController>,
        rules: &str,
        done: Box<dyn FnOnce(bool)>,
    ) {
        // SAFETY: WebKit's class method, on the main thread.
        let store: Option<Retained<AnyObject>> =
            unsafe { msg_send![class!(WKContentRuleListStore), defaultStore] };
        let Some(store) = store else {
            log::error!("web view: no place for its content rules");
            done(false);
            return;
        };
        let name = list_name();
        let done = Cell::new(Some(done));
        let compiled = {
            let (store, name) = (store.clone(), name.clone());
            RcBlock::new(move |list: *mut AnyObject, _error: *mut AnyObject| {
                if list.is_null() {
                    log::error!("web view: its content rules could not be set");
                } else {
                    // SAFETY: the compiled list, alive for this call; the
                    // controller keeps it. WebKit answers on the main thread.
                    let _: () = unsafe { msg_send![&*content, addContentRuleList: list] };
                }
                // The list in use keeps its content; only the file goes.
                let removed = RcBlock::new(|_error: *mut AnyObject| {});
                // SAFETY: as below.
                let _: () = unsafe {
                    msg_send![
                        &*store,
                        removeContentRuleListForIdentifier: &*name,
                        completionHandler: &*removed
                    ]
                };
                if let Some(done) = done.take() {
                    done(!list.is_null());
                }
            })
        };
        // SAFETY: WebKit on the main thread; the store copies the block.
        unsafe {
            let _: () = msg_send![
                &*store,
                compileContentRuleListForIdentifier: &*name,
                encodedContentRuleList: &*NSString::from_str(rules),
                completionHandler: &*compiled
            ];
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The cases every UI with such pages runs.
    fn host_cases() -> Value {
        serde_json::from_str(include_str!(
            "../../../../../../packages/conduit_core/test/fixtures/web_embed/host_rules.json"
        ))
        .unwrap()
    }

    #[test]
    fn declared_hosts_become_the_cores_rules() {
        let fixture = host_cases();
        let cases = fixture["cases"].as_array().unwrap();
        assert!(!cases.is_empty());
        for case in cases {
            let hosts = |key: &str| serde_json::from_value::<Vec<String>>(case[key].clone());
            assert_eq!(
                host_rules(&hosts("hosts").unwrap(), &hosts("frameHosts").unwrap()),
                case["rules"],
                "{}",
                case["name"]
            );
        }
    }

    #[test]
    fn a_frame_shows_its_own_documents_and_the_declared_sites() {
        let addresses = &host_cases()["addresses"];
        let frames: Vec<String> = serde_json::from_value(addresses["hosts"].clone()).unwrap();
        for case in host_cases()["ownDocuments"].as_array().unwrap() {
            let url = case["address"].as_str().unwrap();
            assert_eq!(frame_may_show(url, &[]), case["own"], "{url}");
        }
        let held = from_its_start(|url| frame_may_show(url, &frames));
        for (url, may) in [
            ("about:blank", true),
            ("about:srcdoc", true),
            ("about:blank", false),
            ("about:srcdoc#pier", true),
        ] {
            assert_eq!(held(url.into()), may, "{url}");
        }
        let cases = addresses["cases"].as_array().unwrap();
        assert!(!cases.is_empty());
        for case in cases {
            let url = case["address"].as_str().unwrap();
            assert_eq!(frame_may_show(url, &frames), case["allowed"], "{url}");
        }
    }

    #[test]
    fn a_page_that_is_there_goes_nowhere() {
        let may = only_its_start();
        assert!(!may("https://example.com/"));
        assert!(may("about:blank") && may("about:srcdoc"));
        for url in [
            "about:blank",
            "about:srcdoc",
            "about:blank#there",
            "about:srcdoc#there",
            "data:text/html,x",
        ] {
            assert!(!may(url), "{url}");
        }
    }

    /// The page the daemon makes for an MCP App (`McpAppsService.hostPage`)
    /// is held to the same names by its own test.
    #[test]
    fn the_window_and_an_apps_page_agree_on_names_and_scripts() {
        use crate::views::chat::web_guard::{APP_DELIVER, post_script};
        let shared: Value = serde_json::from_str(include_str!(
            "../../../../../../packages/conduit_core/test/fixtures/mcp_apps/desktop_page.json"
        ))
        .unwrap();
        assert_eq!(shared["bridge"], format!("(m) => {}", post_script("m")));
        assert_eq!(shared["deliverName"], APP_DELIVER);
        assert_eq!(shared["frameScripts"], frame_scripts());
    }

    type Done = Box<dyn FnOnce(bool)>;

    /// A web view that answers for its rules when told to.
    #[derive(Clone, Default)]
    struct FakeView {
        asked: Rc<RefCell<Option<Done>>>,
        loaded: Rc<RefCell<Vec<String>>>,
    }

    impl FakeView {
        fn answer(&self, set: bool) {
            let done = self.asked.borrow_mut().take().expect("asked for rules");
            done(set);
        }
    }

    impl PageView for FakeView {
        fn set_rules(&self, _: &str, done: Done) {
            *self.asked.borrow_mut() = Some(done);
        }
        fn load(&self, page: &Page) {
            let (Page::Html(page) | Page::At(page)) = page;
            self.loaded.borrow_mut().push(page.into());
        }
    }

    #[test]
    fn no_page_loads_before_its_rules_are_set() {
        let view = FakeView::default();
        let page = HeldPage::new(view.clone(), &host_rules(&[], &[]));
        page.load("light");
        page.go("dark");
        assert!(view.loaded.borrow().is_empty());
        view.answer(true);
        assert_eq!(*view.loaded.borrow(), ["dark"], "the last one, once");
        page.load("again");
        assert_eq!(*view.loaded.borrow(), ["dark", "again"]);
        assert!(page.refused().unwrap().try_recv().is_err());
    }

    #[test]
    fn a_page_whose_rules_cannot_be_set_never_loads_and_says_so() {
        let view = FakeView::default();
        let page = HeldPage::new(view.clone(), &host_rules(&[], &[]));
        let mut refused = page.refused().unwrap();
        page.load("one");
        assert_eq!(refused.try_recv(), Ok(None));
        view.answer(false);
        page.load("two");
        assert!(view.loaded.borrow().is_empty());
        assert_eq!(refused.try_recv(), Ok(Some(())));
    }
}
