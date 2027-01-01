//! The window's banner, and where it lies. One that stays (the server out of reach, a
//! server newer than the app, a proxy's sign-in, a calendar that may be out of date, What's
//! New) floats over the lower edge of an area's page: over none of its controls, and nothing
//! moves for it. In an editor that has its Save there, it stands on that. Over a terminal's
//! console, over a chat, a channel and a group chat, and while the connection is made again,
//! it floats under the toolbar.

use gpui_kit::Div;

use super::*;
use crate::views::channels::THREAD_WIDTH;
use crate::views::status::{
    Docked, EndRoom, at_the_end, in_layout, offline_banner, over_messages, reconnect_banner,
    server_version_banner,
};
use crate::views::talks_to::TalksTo;

/// It is in one of them at most.
#[derive(Default)]
pub(super) struct Banners {
    pub over_window: Option<Div>,
    pub over_page: Option<Div>,
    /// Over the approval's card, which has the page's lower edge.
    pub over_card: Option<Div>,
}

impl MainWindow {
    fn page_misses_its_server(&self, cx: &App) -> bool {
        let composer = self.chat_pane.read(cx).composer_store.read(cx);
        TalksTo::of_page(&self.stores, composer, cx).misses(&self.stores, cx)
    }

    /// Not beside the offline notice, which says why: it comes once that has gone, if the
    /// calendar was not read again by then.
    fn stale_agenda(&self, cx: &App) -> Option<Div> {
        let shown = self.area_pane.read(cx).item(cx) == Some(AreaItem::Calendar);
        (shown && !self.shows_chat(cx))
            .then(|| crate::views::calendar::stale::banner(&self.stores.calendar, cx))
            .flatten()
    }

    /// Before the page is drawn: it leaves room at its end.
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
            // reach: say so until it answers again, where the page needs it.
            _ if shows_main && self.page_misses_its_server(cx) => {
                Some(offline_banner(l.desktop_offline().into(), cx))
            }
            // A server newer than this app knows; after an update, What's
            // New. Each until it is put away.
            _ if shows_main => proxy_sign_in_again::banner(&self.proxy, cx)
                .or_else(|| self.stale_agenda(cx))
                .or_else(|| server_version_banner(&self.stores.session, cx))
                .or_else(|| crate::views::release_notes::banner(window, cx)),
            _ => None,
        };
        let area = self.area_pane.read(cx);
        let (item, end) = (area.item(cx), area.free_end(cx));
        let messages = matches!(item, Some(AreaItem::Channel(_) | AreaItem::HermesRoom(_)));
        // A thread open beside a channel has a column of its own.
        let thread = matches!(item, Some(AreaItem::Channel(_)))
            && (area.channel.as_ref()).is_some_and(|c| c.read(cx).thread.is_some());
        let stays_on_page = shows_main
            && matches!(status, Status::Connected)
            && !self.shows_chat(cx)
            && !messages
            && area.console_bottom(cx).is_none();
        let mut banners = Banners::default();
        let mut docked = None;
        if stays_on_page && banner.is_some() {
            self.end_room = item.clone();
            let banner = banner.take();
            if self.approvals.read(cx).has_request(cx) {
                banners.over_card = banner.map(in_layout);
            } else if let Some(above) = end {
                banners.over_page = banner.map(|b| at_the_end(b, above));
            } else {
                docked = banner;
            }
        }
        cx.set_global(Docked(docked));
        banners.over_window = match shows_main && messages {
            true => banner.map(|b| over_messages(b, cx).when(thread, |d| d.pr(px(THREAD_WIDTH)))),
            false => banner,
        };
        if self.end_room != item {
            self.end_room = None;
        }
        let room = (self.end_room.as_ref()).map_or(0., |_| EndRoom::OF_A_BANNER);
        cx.set_global(EndRoom(room));
        banners
    }
}
