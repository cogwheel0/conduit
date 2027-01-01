//! The gate every web view of the app goes through, right after it is built.
//!
//! macOS lets the app's web views load plain http ([`PLAIN_HTTP`] says what that is
//! for). One that is [`shut`] is held off it by a WebKit content rule, and loads no page
//! before that is set. Only a sign-in window goes without ([`for_sign_in`]). A web
//! view that is not put through here fails this module's test.

#[cfg(target_os = "macos")]
use crate::views::chat::held_page::{HeldPage, Web, hold_at};

/// The key of the bundle's `Info.plist` for it: an Open WebUI server at home often has
/// no https, and its sign-in page is on it.
pub const PLAIN_HTTP: &str = "NSAllowsArbitraryLoadsInWebContent";

/// The hosts that macOS lets plain http go to without the key, as patterns: names
/// without a dot, `.local` ones, this Mac, and the private and link-local addresses.
/// Each was tried; Tailscale's (100.64.0.0/10) are not among them.
const WITHOUT_THE_KEY: [&str; 12] = [
    "[^.:/?#@]+",
    r"[^:/?#@]+\.local",
    r"127\.[0-9]+\.[0-9]+\.[0-9]+",
    r"10\.[0-9]+\.[0-9]+\.[0-9]+",
    r"172\.1[6-9]\.[0-9]+\.[0-9]+",
    r"172\.2[0-9]\.[0-9]+\.[0-9]+",
    r"172\.3[01]\.[0-9]+\.[0-9]+",
    r"192\.168\.[0-9]+\.[0-9]+",
    r"169\.254\.[0-9]+\.[0-9]+",
    r"\[::1\]",
    r"\[f[cd][0-9a-f][0-9a-f]:[0-9a-f:]*\]",
    r"\[fe[89ab][0-9a-f]:[0-9a-f:]*\]",
];

/// The content rules that leave plain http as it is without the key.
pub fn plain_http_rules() -> serde_json::Value {
    let rule = |action: &str, address: String| serde_json::json!({"trigger": {"url-filter": address}, "action": {"type": action}});
    ["http", "ws"]
        .iter()
        .flat_map(|scheme| {
            let past = WITHOUT_THE_KEY.iter().map(move |host| {
                rule(
                    "ignore-previous-rules",
                    format!("^{scheme}://{host}(:[0-9]+)?/"),
                )
            });
            std::iter::once(rule("block", format!("^{scheme}://"))).chain(past)
        })
        .collect()
}

/// Puts the app's rules on `webview`: no plain http, and no camera or microphone
/// ([`super::web_media`]). Its pages load through what this returns.
#[cfg(target_os = "macos")]
#[must_use]
pub fn shut(webview: &wry::WebView) -> HeldPage<Web> {
    shut_to(webview, None, None)
}

/// [`shut`], held to the content `rules` too, with its pages loaded at `address`.
#[cfg(target_os = "macos")]
#[must_use]
pub fn shut_to(
    webview: &wry::WebView,
    address: Option<&str>,
    rules: Option<&serde_json::Value>,
) -> HeldPage<Web> {
    super::web_media::guard(webview);
    let none = serde_json::json!([]);
    hold_at(address.map(str::to_string), webview, rules.unwrap_or(&none))
}

/// A sign-in window's web view: it loads the server's page and those that leads to,
/// plain http too. Never for a page that a model, a tool or a server's text chose.
pub fn for_sign_in(webview: &wry::WebView) {
    super::web_media::guard(webview);
}

/// Loads `address`, where the app is not on a Mac.
#[cfg(not(target_os = "macos"))]
pub fn go(webview: &wry::WebView, address: &str) {
    let _ = webview.load_url(address);
}

/// Loads `html`, where the app is not on a Mac.
#[cfg(not(target_os = "macos"))]
pub fn load(webview: &wry::WebView, html: &str) {
    let _ = webview.load_html(html);
}

#[cfg(test)]
mod tests {
    use std::path::{Path, PathBuf};

    use super::super::web_media::tests::code_only;
    use super::PLAIN_HTTP;

    fn sources(dir: &Path, out: &mut Vec<PathBuf>) {
        for entry in std::fs::read_dir(dir).unwrap().flatten() {
            let path = entry.path();
            if path.is_dir() {
                sources(&path, out);
            } else if path.extension().is_some_and(|e| e == "rs") {
                out.push(path);
            }
        }
    }

    /// What `code`, the file at `name`, does past the gate.
    fn past_the_gate(name: &str, code: &str) -> Vec<String> {
        let count = |what: &str| code.matches(what).count();
        let sign_in = name == "shell/sso.rs" || name.starts_with("shell/sso/");
        let mut past = vec![];
        let builds = count("build_as_child(") + count("WebView::build(");
        let gates = count("web_gate::shut(") + count("web_gate::shut_to(");
        let opened = count("web_gate::for_sign_in(");
        if builds > gates + opened {
            past.push(format!(
                "{builds} web views built, {gates} shut, {opened} opened"
            ));
        }
        if opened > 0 && !sign_in {
            past.push("opened, and no sign-in".into());
        }
        if count("web_media::guard(") > 0 {
            past.push("its media policy alone".into());
        }
        // A page loaded by itself does not wait for the rule.
        for load in [".with_url(", ".with_html(", ".load_url(", ".load_html("] {
            if count(load) > 0 && !sign_in {
                past.push(format!("a page by {load}"));
            }
        }
        for load in [
            ".loadHTMLString",
            ".loadRequest",
            ".loadFileURL",
            ".loadData",
            " loadHTMLString:",
            " loadRequest:",
        ] {
            if count(load) > 0 && name != "views/chat/held_page.rs" {
                past.push(format!("a page by {load}"));
            }
        }
        past
    }

    #[test]
    fn every_web_view_goes_through_the_gate() {
        let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
        let mut files = vec![];
        sources(&root, &mut files);
        let mut built = 0;
        let mut past = vec![];
        for path in files {
            let name = path
                .strip_prefix(&root)
                .unwrap()
                .to_string_lossy()
                .replace('\\', "/");
            // The gate, the policy it puts on, and two fixtures: one builds a web view past it, to check that
            // wry's own delegate denies the microphone too, the other has a sign-in's.
            if matches!(
                name.as_str(),
                "shell/web_gate.rs"
                    | "shell/web_media.rs"
                    | "web_media_fixture.rs"
                    | "plain_http_fixture.rs"
            ) {
                continue;
            }
            let code = code_only(&std::fs::read_to_string(&path).unwrap());
            built +=
                code.matches("build_as_child(").count() + code.matches("WebView::build(").count();
            let found = past_the_gate(&name, &code);
            past.extend(found.iter().map(|why| format!("{name}: {why}")));
        }
        assert!(built > 5, "the search found {built} web views");
        assert!(past.is_empty(), "past the gate: {past:#?}");
    }

    #[test]
    fn what_goes_past_the_gate_is_found() {
        for (name, code, found) in [
            (
                "views/new.rs",
                "let v = b.build_as_child(&p); web_gate::shut(&v);",
                false,
            ),
            ("views/new.rs", "let v = b.build_as_child(&p);", true),
            ("views/new.rs", "let v = WebView::build(b, w, cx);", true),
            (
                "views/new.rs",
                "WebView::build(b, w, cx); web_gate::for_sign_in(&v);",
                true,
            ),
            (
                "shell/sso.rs",
                "WebView::build(b, w, cx); web_gate::for_sign_in(&v);",
                false,
            ),
            ("views/new.rs", "web_gate::shut(&v); v.load_url(u);", true),
            ("views/new.rs", "b.with_url(u)", true),
            ("views/new.rs", "view.loadRequest(&r)", true),
            ("views/new.rs", "msg_send![&*view, loadRequest: &*r]", true),
            ("views/new.rs", "UploadRequest { to }", false),
        ] {
            assert_eq!(
                !past_the_gate(name, code).is_empty(),
                found,
                "{name}: {code}"
            );
        }
    }

    /// The rules that the phones have too: the core's test goes through the addresses.
    #[test]
    fn plain_http_is_held_by_the_rules_the_phones_have() {
        let fixture: serde_json::Value = serde_json::from_str(include_str!(
            "../../../../../packages/conduit_core/test/fixtures/web_embed/plain_http.json"
        ))
        .unwrap();
        assert_eq!(super::plain_http_rules(), fixture["rules"]);
    }

    /// The one key the sign-in needs, and not the one for all the app loads.
    #[test]
    fn the_bundle_opens_plain_http_to_web_views_alone() {
        let plist = include_str!("../../../../packaging/macos/Info.plist");
        let after = plist
            .split_once("<key>NSAppTransportSecurity</key>")
            .unwrap()
            .1;
        let dict = after.split_once("</dict>").unwrap().0;
        let lines: Vec<_> = dict.split_whitespace().collect();
        assert_eq!(
            lines,
            [
                "<dict>",
                format!("<key>{PLAIN_HTTP}</key>").as_str(),
                "<true/>"
            ]
        );
    }
}
