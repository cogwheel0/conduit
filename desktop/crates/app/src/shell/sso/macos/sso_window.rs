//! The window every sign-in shows its pages in.

use conduit_components::ActiveConduitTheme as _;
use conduit_components::window::{TOOLBAR_HEIGHT, drag_region};
use futures::channel::oneshot;
use gpui_kit::prelude::*;
use gpui_kit::{Context, Entity, SharedString, Window, div, px};
use gpui_webview::WebView;

use crate::shell::sso::new_window::{NewWindowLine, NewWindows};

pub(super) struct SsoWindow {
    title: SharedString,
    pub(super) webview: Entity<WebView>,
    new_windows: Entity<NewWindowLine>,
    /// Dropped with the window: that is how closing it cancels.
    _closed: oneshot::Sender<()>,
}

impl SsoWindow {
    pub(super) fn new(
        title: &str,
        webview: Entity<WebView>,
        new_windows: &NewWindows,
        closed: oneshot::Sender<()>,
        cx: &mut Context<Self>,
    ) -> Self {
        Self {
            title: title.to_string().into(),
            webview,
            new_windows: cx.new(|cx| NewWindowLine::new(new_windows, cx)),
            _closed: closed,
        }
    }
}

impl Render for SsoWindow {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        div()
            .size_full()
            .flex()
            .flex_col()
            .bg(t.roles.window)
            .child(
                drag_region("sso-titlebar")
                    .h(px(TOOLBAR_HEIGHT))
                    .flex_none()
                    .flex()
                    .items_center()
                    .justify_center()
                    .text_size(px(t.metrics.control))
                    .text_color(t.roles.text_subtle)
                    .child(self.title.clone()),
            )
            .child(self.new_windows.clone())
            .child(div().flex_1().min_h_0().child(self.webview.clone()))
    }
}
