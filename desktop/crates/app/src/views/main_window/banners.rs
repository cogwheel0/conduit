//! The window's banner, and where it lies. One that stays (the server out of reach, a
//! server newer than the app, a proxy's sign-in, What's New) floats over the lower edge of
//! an area's page: over none of its controls, and nothing moves for it. Where a message box
//! or an editor's Save is there, it is a row under the header. Over a terminal's console and
//! the chat, and while the connection is made again, it floats under the toolbar.

use gpui_kit::Div;

use super::*;
use crate::views::status::{
    EndRoom, at_the_end, in_layout, offline_banner, reconnect_banner, server_version_banner,
};

/// It is in one of them at most.
#[derive(Default)]
pub(super) struct Banners {
    pub over_window: Option<Div>,
    pub over_page: Option<Div>,
    /// Over the approval's card, which has the page's lower edge.
    pub over_card: Option<Div>,
}

impl MainWindow {
    /// Before the page is drawn: it leaves room at its end, or has the banner as a row.
    pub(super) fn banners(
        &mut self,
        status: &Status,
        blocked: bool,
        shows_main: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Banners {
        let l = cx.l10n().clone();
        let mut banner = match status {
            Status::Reconnecting { .. } if !blocked => {
                Some(reconnect_banner(l.desktop_core_reconnecting().into(), cx))
            }
            Status::Connecting | Status::CoreStarting if !blocked => {
                Some(reconnect_banner(l.desktop_core_connecting().into(), cx))
            }
            // Opened from what the daemon stored, with the server out of
            // reach: say so, as the phone does, until it answers again.
            _ if shows_main && self.stores.session.read(cx).server_unreachable(cx) => {
                Some(offline_banner(l.desktop_offline().into(), cx))
            }
            // A server newer than this app knows; after an update, What's
            // New. Each until it is put away.
            _ if shows_main => proxy_sign_in_again::banner(&self.proxy, cx)
                .or_else(|| server_version_banner(&self.stores.session, cx))
                .or_else(|| crate::views::release_notes::banner(window, cx)),
            _ => None,
        };
        let area = self.area_pane.read(cx);
        let stays_on_page = shows_main
            && matches!(status, Status::Connected)
            && !self.shows_chat(cx)
            && area.console_bottom(cx).is_none();
        let (item, end) = (area.item(cx), area.free_end(cx));
        let mut banners = Banners::default();
        let mut row = None;
        match end.filter(|_| stays_on_page) {
            Some(above) if banner.is_some() => {
                self.end_room = item.clone();
                if self.approvals.read(cx).has_request(cx) {
                    banners.over_card = banner.take().map(in_layout);
                } else {
                    banners.over_page = banner.take().map(|b| at_the_end(b, above));
                }
            }
            None if stays_on_page => row = banner.take().map(in_layout),
            _ => {}
        }
        banners.over_window = banner;
        self.area_pane.update(cx, |pane, _| pane.banner = row);
        if self.end_room != item {
            self.end_room = None;
        }
        let room = (self.end_room.as_ref()).map_or(0., |_| EndRoom::OF_A_BANNER);
        cx.set_global(EndRoom(room));
        banners
    }
}
