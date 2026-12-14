//! The main window's frame in a (test) window: Tab goes from the sidebar to
//! its edge (the splitter that resizes it), then into the content, whatever
//! page the content holds.

use conduit_components::theme::{ConduitTheme, DesignPrefs, install};
use conduit_components::views::focus::KeyboardAccess;
use conduit_components::views::shell::MainWindowFrame;
use gpui_kit::prelude::*;
use gpui_kit::{Context, FocusHandle, TestAppContext, Window, div, px};

struct Frame {
    sidebar: FocusHandle,
    edge: FocusHandle,
    content: FocusHandle,
}

impl Render for Frame {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        let stop = |id: &'static str, handle: &FocusHandle| {
            div().id(id).w(px(20.)).h(px(20.)).track_focus(handle)
        };
        MainWindowFrame::new(stop("content", &self.content))
            .sidebar(stop("sidebar", &self.sidebar))
            .sidebar_edge(stop("edge", &self.edge))
    }
}

#[gpui_kit::test]
fn tab_reaches_the_sidebar_edge_between_the_sidebar_and_the_content(cx: &mut TestAppContext) {
    cx.update(|cx| {
        gpui_kit::init(cx);
        install(
            ConduitTheme::new("conduit", false, DesignPrefs::default(), gpui_kit::black()),
            cx,
        );
        cx.set_global(conduit_components::Strings::default());
        cx.set_global(KeyboardAccess { all_controls: true });
    });
    let (view, vcx) = cx.add_window_view(|_, cx| Frame {
        sidebar: cx.focus_handle().tab_stop(true),
        edge: cx.focus_handle().tab_stop(true),
        content: cx.focus_handle().tab_stop(true),
    });
    vcx.update(|window, cx| window.draw(cx).clear(cx));
    vcx.run_until_parked();
    let mut order = vec![];
    for _ in 0..3 {
        vcx.update(|window, cx| window.focus_next(cx));
        vcx.update(|window, cx| window.draw(cx).clear(cx));
        let at = vcx.update(|window, cx| {
            let f = view.read(cx);
            [
                ("sidebar", &f.sidebar),
                ("edge", &f.edge),
                ("content", &f.content),
            ]
            .into_iter()
            .find(|(_, h)| h.is_focused(window))
            .map(|(name, _)| name)
        });
        order.push(at);
    }
    assert_eq!(order, [Some("sidebar"), Some("edge"), Some("content")]);
}
