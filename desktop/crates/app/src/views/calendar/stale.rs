//! What says that the agenda may be out of date: a banner over the page's lower edge, as the
//! window's others are. Among the days it would move them as it comes and goes, and the
//! calendar's bar has no room for it.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::views::kit::Button;
use gpui_kit::{App, Div, Entity, IntoElement as _};

use crate::l10n::ActiveL10n as _;
use crate::stores::calendar::CalendarStore;
use crate::views::status::notice_banner;

pub fn banner(calendar: &Entity<CalendarStore>, cx: &App) -> Option<Div> {
    if !calendar.read(cx).agenda.as_ref().is_some_and(|a| a.stale) {
        return None;
    }
    let l = cx.l10n();
    let store = calendar.clone();
    let retry = Button::new("calendar-stale-retry", l.desktop_try_again()).on_click(Rc::new(
        move |_, _, cx| store.update(cx, |c, cx| c.refresh(cx)),
    ));
    Some(notice_banner(
        "calendar-stale",
        icon(IconName::TriangleAlert, 14., cx.conduit().roles.warning),
        l.calendar_stale().into(),
        Some(retry.into_any_element()),
        cx,
    ))
}
