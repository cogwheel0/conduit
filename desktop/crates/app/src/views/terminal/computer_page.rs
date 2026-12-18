//! The page the Computer viewer runs in: mobile's viewer script, bundled,
//! with the messages it posts and the address field's rules.

use serde_json::Value;

/// Mobile's viewer script, bundled.
const VIEWER_JS: &str = include_str!("../../../../../../assets/computer/viewer.js");

/// Where the page claims to come from: mobile's origin, which the core's
/// relay checks on every socket.
pub const ORIGIN: &str = "http://127.0.0.1";

/// The page around the viewer, as mobile builds it; the viewer reports to
/// the window through wry's IPC where mobile's goes through its WebView
/// plugin.
pub fn document() -> String {
    format!(
        r#"<!doctype html><html><head>
<meta name="viewport" content="width=device-width,initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src blob: data:; media-src blob:; connect-src ws://127.0.0.1:* data:; base-uri 'none'; form-action 'none'">
<style>
html,body{{margin:0;width:100%;height:100%;background:transparent;overflow:auto;overscroll-behavior:none;-webkit-user-select:none;user-select:none}}
#surface{{width:100%;height:100%;display:flex;align-items:center;justify-content:center;overflow:auto}}
#surface.zoomed{{align-items:flex-start;justify-content:flex-start}}
#frame{{display:block;max-width:100%;max-height:100%;object-fit:contain;flex-shrink:0}}
#frame.zoomed{{max-width:none;max-height:none;width:200%;align-self:flex-start}}
</style></head><body><div id="surface"><canvas id="frame" width="1" height="1"></canvas></div>
<script>
window.flutter_inappwebview = {{ callHandler: (name, message) => {{ if (name === "computer") window.ipc.postMessage(JSON.stringify(message)); }} }};
(async () => {{{}}})();</script></body></html>"#,
        VIEWER_JS.replace("</script", "<\\/script")
    )
}

/// What a viewer message says.
#[derive(Clone, Debug, PartialEq)]
pub enum ViewerNote {
    /// connecting, live, reconnecting, unavailable, watching.
    Status(String),
    State {
        title: String,
        url: String,
        back: bool,
        forward: bool,
    },
    Audio {
        available: Option<bool>,
        enabled: bool,
        failed: bool,
    },
    /// The trackpad's drag (mobile only): not a change of connection.
    Pointer,
}

/// Reads a message the viewer posted.
pub fn viewer_note(message: &str) -> Option<ViewerNote> {
    let value: Value = serde_json::from_str(message).ok()?;
    let status = value.get("status")?.as_str()?;
    let text = |k: &str| {
        value
            .get(k)
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string()
    };
    let flag = |k: &str| value.get(k).and_then(Value::as_bool) == Some(true);
    Some(match status {
        "state" => ViewerNote::State {
            title: text("title"),
            url: text("url"),
            back: flag("canGoBack"),
            forward: flag("canGoForward"),
        },
        "audio" => ViewerNote::Audio {
            available: value.get("available").and_then(Value::as_bool),
            enabled: flag("enabled"),
            failed: flag("failed"),
        },
        "pointer" => ViewerNote::Pointer,
        other => ViewerNote::Status(other.to_string()),
    })
}

/// What the address field must be set to so it shows `url`, the page's
/// address now, given `shown`, what the field holds: nothing while it is
/// being edited (`editing`), or while it already shows `url`. An edit left
/// without navigating is put back.
pub fn address_sync<'a>(shown: &str, url: &'a str, editing: bool) -> Option<&'a str> {
    (!editing && shown != url).then_some(url)
}

/// What typed text in the address field opens: mobile's rule, a bare host
/// (or host and port) is an https address.
pub fn address_url(typed: &str) -> String {
    let address = typed.trim();
    let lower = address.to_ascii_lowercase();
    let has_scheme = address.split_once("://").is_some_and(|(s, _)| {
        !s.is_empty()
            && s.chars()
                .all(|c| c.is_ascii_alphanumeric() || "+.-".contains(c))
    }) || ["about:", "data:", "blob:", "view-source:", "mailto:"]
        .iter()
        .any(|p| lower.starts_with(p));
    if has_scheme {
        address.to_string()
    } else {
        format!("https://{address}")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The address field shows where the page is now, and leaves what is
    /// being typed into it alone.
    #[test]
    fn the_address_field_follows_the_page_unless_being_edited() {
        assert_eq!(
            address_sync("", "https://docs.example.com/", false),
            Some("https://docs.example.com/")
        );
        assert_eq!(
            address_sync("https://a.example.com/", "https://b.example.com/", false),
            Some("https://b.example.com/")
        );
        assert_eq!(
            address_sync("https://a.example.com/", "https://b.example.com/", true),
            None,
            "typing in the field was overwritten"
        );
        assert_eq!(
            address_sync("https://a.example.com/", "https://a.example.com/", false),
            None
        );
        // Typed, then left without going there: the page's address comes back.
        assert_eq!(
            address_sync("https://half-typ", "https://a.example.com/", false),
            Some("https://a.example.com/")
        );
    }

    #[test]
    fn the_page_wraps_mobiles_viewer_and_reports_through_ipc() {
        let page = document();
        assert!(page.contains("connect-src ws://127.0.0.1:*"));
        assert!(page.contains("window.ipc.postMessage"));
        assert!(page.contains("window.computer="), "the viewer script is in");
        assert!(!page[page.find("<script>").unwrap()..].contains("</script>\n<"));
    }

    #[test]
    fn viewer_messages_read_as_mobile_reads_them() {
        assert_eq!(
            viewer_note(r#"{"status":"live"}"#),
            Some(ViewerNote::Status("live".into()))
        );
        assert_eq!(
            viewer_note(
                r#"{"status":"state","title":"Docs","url":"https://example.com/","canGoBack":true}"#
            ),
            Some(ViewerNote::State {
                title: "Docs".into(),
                url: "https://example.com/".into(),
                back: true,
                forward: false,
            })
        );
        assert_eq!(
            viewer_note(r#"{"status":"audio","available":true,"enabled":false}"#),
            Some(ViewerNote::Audio {
                available: Some(true),
                enabled: false,
                failed: false,
            })
        );
        assert_eq!(
            viewer_note(r#"{"status":"pointer","dragging":true}"#),
            Some(ViewerNote::Pointer)
        );
        assert_eq!(viewer_note("nonsense"), None);
    }

    #[test]
    fn typed_addresses_become_https_as_in_a_browser() {
        assert_eq!(address_url("example.com"), "https://example.com");
        assert_eq!(address_url(" localhost:3000 "), "https://localhost:3000");
        assert_eq!(
            address_url("http://localhost:3000/x"),
            "http://localhost:3000/x"
        );
        assert_eq!(address_url("about:blank"), "about:blank");
    }
}
