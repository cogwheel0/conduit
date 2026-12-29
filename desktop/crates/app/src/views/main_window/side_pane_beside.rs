//! The side pane beside the chat or the Artifacts page's list, and the
//! sidebar's edge.

use super::*;
#[cfg(target_os = "macos")]
use crate::menus::SidePaneToggle;

/// Draws the window anew with its side pane, and the View menu once a page of
/// the Artifacts page's list has come or gone.
#[cfg(target_os = "macos")]
pub(super) fn follow(
    pane: &Entity<crate::views::side_pane::SidePane>,
    cx: &mut Context<MainWindow>,
) -> gpui_kit::Subscription {
    let mut listed = false;
    cx.observe(pane, move |_, pane, cx| {
        let now = pane.read(cx).has_listed();
        if now != listed {
            listed = now;
            cx.defer(crate::menus::refresh_menus);
        }
        cx.notify();
    })
}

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

    /// The side pane, when it belongs beside what shows
    /// ([`Self::side_pane_wanted`]) and the window has room for it beside a chat
    /// column ([`crate::views::side_pane::fitted_width`]);
    /// otherwise its page is let go.
    #[cfg(target_os = "macos")]
    pub(super) fn side_pane(
        &mut self,
        reveal: f32,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        // Its page goes with the list it was opened from.
        if !self.lists_artifacts(cx) && self.side_pane.read(cx).has_listed() {
            self.release_side_pane(cx);
        }
        let width = self
            .side_pane_wanted(cx)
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

    /// Whether the side pane belongs beside what shows now: a chat while it is
    /// open, and the Artifacts page while one of its list is.
    #[cfg(target_os = "macos")]
    fn side_pane_wanted(&self, cx: &App) -> bool {
        if self.shows_chat(cx) {
            self.layout.read(cx).state.side_pane_open
        } else {
            self.lists_artifacts(cx) && self.side_pane.read(cx).has_listed()
        }
    }

    /// What View › Show or Hide Side Pane acts on: by what is on screen.
    #[cfg(target_os = "macos")]
    pub fn side_pane_toggle(&self, cx: &App) -> SidePaneToggle {
        if !self.shows_main(cx) {
            SidePaneToggle::Nothing
        } else if self.shows_chat(cx) {
            let open = self.layout.read(cx).state.side_pane_open;
            SidePaneToggle::Chats { open }
        } else if self.lists_artifacts(cx) && self.side_pane.read(cx).has_listed() {
            SidePaneToggle::Page
        } else {
            SidePaneToggle::Nothing
        }
    }

    /// `root` with View › Show or Hide Side Pane (⌥⌘0) and the chat toolbar's
    /// button, only while there is a pane to toggle: AppKit greys an item only
    /// while nothing takes its action.
    #[cfg(target_os = "macos")]
    pub(super) fn takes_side_pane<E: InteractiveElement + FluentBuilder>(
        &self,
        root: E,
        cx: &mut Context<Self>,
    ) -> E {
        root.when(self.side_pane_toggle(cx) != SidePaneToggle::Nothing, |d| {
            d.on_action(
                cx.listener(|this, _: &crate::actions::ToggleSidePane, _, cx| {
                    this.toggle_side_pane(cx)
                }),
            )
        })
    }

    #[cfg(not(target_os = "macos"))]
    pub(super) fn takes_side_pane<E>(&self, root: E, _: &mut Context<Self>) -> E {
        root
    }

    /// View › Show or Hide Side Pane. The page beside the Artifacts page's list
    /// goes without a word to the chats' pane.
    #[cfg(target_os = "macos")]
    fn toggle_side_pane(&mut self, cx: &mut Context<Self>) {
        match self.side_pane_toggle(cx) {
            SidePaneToggle::Chats { open } => self
                .layout
                .update(cx, |l, cx| l.set_side_pane_open(!open, cx)),
            SidePaneToggle::Page => self.side_pane.update(cx, |p, cx| p.close_listed(None, cx)),
            SidePaneToggle::Nothing => {}
        }
    }

    /// Whether the Artifacts page shows.
    pub fn lists_artifacts(&self, cx: &App) -> bool {
        *self.stores.navigation.read(cx).selection() == Selection::Area(AreaItem::Artifacts)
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

    /// The side pane's width this frame, when it shows.
    #[cfg(target_os = "macos")]
    pub(super) fn side_pane_beside_chat(
        &self,
        reveal: f32,
        window: &Window,
        cx: &App,
    ) -> Option<f32> {
        self.side_pane_wanted(cx)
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
        self.side_pane.update(cx, |p, cx| {
            let listed = p.has_listed();
            p.release();
            // Drawing lets it go, too, and only then once.
            if listed {
                cx.notify();
            }
        });
        #[cfg(not(target_os = "macos"))]
        let _ = cx;
    }
}
