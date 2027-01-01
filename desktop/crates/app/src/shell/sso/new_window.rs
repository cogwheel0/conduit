//! What a sign-in window says of a page that asks for a window of its own. It opens
//! none, and the page that asked stays: a line above it says so, with the other's host.

use std::cell::RefCell;
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::announce::{Priority, announce};
use conduit_components::assets::IconName;
use conduit_components::views::kit::IconButton;
use futures::StreamExt as _;
use futures::channel::mpsc;
use gpui_kit::prelude::*;
use gpui_kit::{Context, SharedString, Task, Window, div, px};

use crate::l10n::ActiveL10n as _;

/// The most of a host that is shown.
const SHOWN: usize = 60;

/// Where `url` is, for the user: its host, with a port of its own, or the scheme of
/// another app's address. No more of it, which can carry a code. A long host is cut at
/// its front: whose it is stands at its end.
pub fn address(url: &str) -> String {
    let Ok(parsed) = url::Url::parse(url) else {
        return "?".into();
    };
    let named = match (parsed.scheme(), parsed.host_str(), parsed.port()) {
        ("http" | "https", Some(host), Some(port)) => format!("{host}:{port}"),
        ("http" | "https", Some(host), None) => host.to_string(),
        ("about", ..) => "about:blank".into(),
        (scheme, ..) => format!("{scheme}:"),
    };
    // All of it is ASCII, as the parser writes it.
    match named.len().checked_sub(SHOWN) {
        Some(over) if over > 0 => format!("…{}", &named[over..]),
        _ => named,
    }
}

type Told = mpsc::UnboundedReceiver<Option<String>>;

/// The windows that a sign-in's pages asked for.
#[derive(Clone)]
pub struct NewWindows {
    /// The address of one, or none once the window shows another page.
    told: mpsc::UnboundedSender<Option<String>>,
    heard: Rc<RefCell<Option<Told>>>,
}

impl Default for NewWindows {
    fn default() -> Self {
        let (told, heard) = mpsc::unbounded();
        let heard = Rc::new(RefCell::new(Some(heard)));
        Self { told, heard }
    }
}

impl NewWindows {
    /// The web view's answer to each.
    pub fn handler(
        &self,
    ) -> impl Fn(String, wry::NewWindowFeatures) -> wry::NewWindowResponse + Send + Sync + 'static
    {
        let told = self.told.clone();
        move |url, _| {
            let _ = told.unbounded_send(Some(address(&url)));
            wry::NewWindowResponse::Deny
        }
    }

    /// One to `url`, which the window's rule stopped before the web view was asked.
    pub fn asked_for(&self, url: &str) {
        let _ = self.told.unbounded_send(Some(address(url)));
    }

    #[cfg(test)]
    pub fn last_asked(&self) -> Option<String> {
        let mut heard = self.heard.borrow_mut();
        heard.as_mut()?.try_recv().ok().flatten()
    }

    pub fn page_shown(&self) {
        let _ = self.told.unbounded_send(None);
    }
}

/// The line above the page.
pub struct NewWindowLine {
    address: Option<String>,
    _told: Task<()>,
}

impl NewWindowLine {
    pub fn new(windows: &NewWindows, cx: &mut Context<Self>) -> Self {
        let heard = windows.heard.take();
        let told = cx.spawn(async move |this, cx| {
            let Some(mut heard) = heard else { return };
            while let Some(address) = heard.next().await {
                let here = this.update(cx, |line: &mut Self, cx| line.hear(address, cx));
                if here.is_err() {
                    return;
                }
            }
        });
        Self {
            address: None,
            _told: told,
        }
    }

    fn hear(&mut self, address: Option<String>, cx: &mut Context<Self>) {
        if let Some(address) = &address {
            let text = cx.l10n().desktop_sign_in_no_second_window(address);
            announce(text, Priority::High, cx);
        }
        self.address = address;
        cx.notify();
    }
}

impl Render for NewWindowLine {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let Some(address) = &self.address else {
            return div();
        };
        let (t, l) = (cx.conduit().clone(), cx.l10n().clone());
        let text = SharedString::from(l.desktop_sign_in_no_second_window(address));
        let line = cx.entity().downgrade();
        let close = IconButton::new("sso-new-window-close", IconName::X, l.close()).on_click(
            Rc::new(move |_, _, cx| {
                let _ = line.update(cx, |line, cx| {
                    line.address = None;
                    cx.notify();
                });
            }),
        );
        div()
            .debug_selector(|| "sso-new-window".into())
            .flex_none()
            .flex()
            .items_center()
            .gap(px(8.))
            .px(px(16.))
            .py(px(8.))
            .border_b_1()
            .border_color(t.roles.separator)
            .child(
                div()
                    .id("sso-new-window-text")
                    .role(gpui_kit::Role::Alert)
                    .aria_label(text.clone())
                    .flex_1()
                    .min_w_0()
                    .text_size(px(t.metrics.control))
                    .text_color(t.roles.text)
                    .child(text),
            )
            .child(
                div()
                    .debug_selector(|| "sso-new-window-close".into())
                    .child(close),
            )
    }
}

#[cfg(test)]
mod tests {
    use conduit_components::announce::AnnouncementLog;
    use gpui_kit::{Modifiers, TestAppContext, VisualTestContext, size};

    use super::*;

    #[gpui_kit::test]
    fn a_window_asked_for_is_named_until_another_page_shows(cx: &mut TestAppContext) {
        cx.update(|cx| {
            crate::views::test_globals(cx);
            AnnouncementLog::install(cx);
        });
        let windows = NewWindows::default();
        let asked = windows.clone();
        let (_, vcx) = cx.add_window_view(|_, cx| NewWindowLine::new(&windows, cx));
        vcx.simulate_resize(size(px(420.), px(480.)));
        let there = |vcx: &mut VisualTestContext| {
            vcx.run_until_parked();
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            vcx.debug_bounds("sso-new-window").is_some()
        };
        asked.page_shown();
        assert!(!there(vcx));

        asked.asked_for("https://login.example/popup?code=secret");
        assert!(there(vcx));
        let said = vcx.update(|_, cx| AnnouncementLog::texts(cx));
        assert_eq!(said.len(), 1);
        assert!(said[0].contains("login.example"), "{said:?}");
        assert!(!said[0].contains("secret"), "{said:?}");
        asked.page_shown();
        assert!(!there(vcx));

        asked.asked_for("mailto:ada@example.org");
        assert!(there(vcx));
        let close = vcx.debug_bounds("sso-new-window-close").unwrap().center();
        vcx.simulate_click(close, Modifiers::none());
        assert!(!there(vcx));
    }

    #[test]
    fn a_page_is_named_by_its_host_alone_and_in_short() {
        let long = format!("https://{}.login.example/", ["harbour"; 20].join("."));
        for (url, named) in [
            ("http://127.0.0.1:9091/login?state=s", "127.0.0.1:9091"),
            ("http://[::1]:8080/", "[::1]:8080"),
            ("https://ada:secret@login.example/a#t", "login.example"),
            ("ferrydesk://callback?code=c", "ferrydesk:"),
            ("mailto:ada@example.org", "mailto:"),
            ("about:blank", "about:blank"),
            ("http://ada:secret@bad host/a?code=c", "?"),
        ] {
            assert_eq!(address(url), named, "{url}");
        }
        let cut = address(&long);
        assert_eq!(cut.chars().count(), SHOWN + 1);
        assert!(cut.starts_with('…') && cut.ends_with(".login.example"));
        let scheme = address(&format!("{}:x", "a".repeat(900)));
        assert_eq!(scheme.chars().count(), SHOWN + 1);
    }
}
