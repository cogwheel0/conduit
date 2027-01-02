//! Where the page of Settings shown is scrolled to. All pages share the
//! window's one scroll.

use gpui_kit::{App, ElementId, Pixels, Point, ScrollHandle, Window};

use super::Tab;

#[derive(Default)]
pub struct PageScroll {
    pub handle: ScrollHandle,
    /// The page a deep page was opened from, and where it stood then.
    behind: Option<(Tab, Point<Pixels>)>,
}

impl PageScroll {
    /// The scroll for `page`, the one shown, with an answer that came on it in view.
    pub fn showing(&self, page: Tab, window: &mut Window, cx: &mut App) -> ScrollHandle {
        let of = ElementId::Name(format!("answers-{}", page.id()).into());
        crate::views::sheet::show_answers_of(of, &self.handle, window, cx);
        self.handle.clone()
    }

    /// `to` opens in place of `from`, at its top. From one deep page to another
    /// of the same page, the place of that one stays.
    pub fn open(&mut self, from: Tab, to: Tab) {
        if to.parent() == Some(from) {
            self.behind = Some((from, self.handle.offset()));
        } else {
            self.behind = self.behind.filter(|(tab, _)| to.parent() == Some(*tab));
        }
        self.handle.set_offset(Point::default());
    }

    /// Where `page` stood as the deep page now shown was opened from it: its
    /// top if it wasn't.
    pub fn behind(&self, page: Tab) -> Point<Pixels> {
        self.behind
            .filter(|(tab, _)| *tab == page)
            .map_or(Point::default(), |(_, at)| at)
    }
}
