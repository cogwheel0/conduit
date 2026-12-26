//! The side pane beside the chat, and the sidebar's edge.

use super::*;

impl MainWindow {
    /// The sidebar's trailing edge, over its border: it resizes the
    /// sidebar between its range and what the window leaves the content.
    pub(super) fn sidebar_edge(&self, window: &Window, cx: &App) -> AnyElement {
        use conduit_components::views::split_edge::{Sizes, SplitEdge};
        let width = SidebarWidth::of(cx);
        let max = crate::prefs::sidebar_max_width(ContentWidth::of(window, cx));
        let (resize, reset) = (self.layout.clone(), self.layout.clone());
        div()
            .absolute()
            .top_0()
            .bottom_0()
            .left(px(width - 3.))
            .child(SplitEdge::new(
                "sidebar-edge",
                cx.l10n().desktop_resize_sidebar(),
                Sizes::Before,
                width,
                (crate::prefs::SIDEBAR_MIN_WIDTH, max),
                crate::prefs::SIDEBAR_WIDTH_STEP,
                std::rc::Rc::new(move |w, _, cx| {
                    resize.update(cx, |l, cx| l.set_sidebar_width(w, cx))
                }),
                std::rc::Rc::new(move |_, cx| reset.update(cx, |l, cx| l.reset_sidebar_width(cx))),
            ))
            .into_any_element()
    }

    /// The side pane beside the chat, when it is open and the window has
    /// room for it beside a chat column ([`crate::views::side_pane::fitted_width`]);
    /// otherwise its page is let go.
    #[cfg(target_os = "macos")]
    pub(super) fn side_pane(
        &mut self,
        reveal: f32,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let open = self.layout.read(cx).state.side_pane_open;
        let width = open
            .then(|| self.side_pane_width(reveal, window, cx))
            .flatten();
        match width {
            Some(width) => Some(
                self.side_pane
                    .update(cx, |p, cx| p.element(width, window, cx)),
            ),
            None => {
                self.release_side_pane(cx);
                None
            }
        }
    }

    /// The width the side pane takes in this window, open or not, with the
    /// sidebar showing `reveal` of itself; `None` when the window has no
    /// room for it beside a chat column.
    #[cfg(target_os = "macos")]
    fn side_pane_width(&self, reveal: f32, window: &Window, cx: &App) -> Option<f32> {
        let wanted = self.layout.read(cx).state.side_pane_width;
        let sidebar = SidebarWidth::of(cx) * reveal;
        let available = ContentWidth::of(window, cx) - sidebar;
        crate::views::side_pane::fitted_width(available, wanted)
    }

    /// The side pane's width beside the chat this frame, when it shows.
    #[cfg(target_os = "macos")]
    pub(super) fn side_pane_beside_chat(
        &self,
        reveal: f32,
        window: &Window,
        cx: &App,
    ) -> Option<f32> {
        (self.shows_chat(cx) && self.layout.read(cx).state.side_pane_open)
            .then(|| self.side_pane_width(reveal, window, cx))
            .flatten()
    }

    #[cfg(not(target_os = "macos"))]
    pub(super) fn side_pane_beside_chat(&self, _: f32, _: &Window, _: &App) -> Option<f32> {
        None
    }

    /// Whether the side pane has room in this window now: Preview on a block
    /// opens it there, else in a Preview window.
    #[cfg(target_os = "macos")]
    pub fn side_pane_fits(&self, window: &Window, cx: &App) -> bool {
        let visible = self.layout.read(cx).state.sidebar_visible;
        let reveal = SidebarReveal::of(visible, cx);
        self.side_pane_width(reveal, window, cx).is_some()
    }

    #[cfg(not(target_os = "macos"))]
    pub(super) fn side_pane(
        &mut self,
        _: f32,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<AnyElement> {
        None
    }

    /// The side pane is not drawn: its page stops.
    pub(super) fn release_side_pane(&mut self, cx: &mut Context<Self>) {
        #[cfg(target_os = "macos")]
        self.side_pane.update(cx, |p, _| p.release());
        #[cfg(not(target_os = "macos"))]
        let _ = cx;
    }
}
