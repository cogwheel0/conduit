//! The agenda's first row while it may be out of date.

use super::*;

impl CalendarPane {
    pub(super) fn stale_row(&self, cx: &mut Context<Self>) -> AnyElement {
        let t = cx.conduit().clone();
        let l = cx.l10n().clone();
        let entity = cx.entity().downgrade();
        div()
            .id("calendar-stale")
            .role(Role::Status)
            .aria_label(SharedString::from(l.calendar_stale()))
            .h(px(NOTICE_HEIGHT))
            .px(px(18.))
            .flex()
            .items_center()
            .gap(px(10.))
            .child(icon(IconName::TriangleAlert, 14., t.roles.text_subtle))
            .child(
                div()
                    .flex_1()
                    .text_size(px(t.metrics.control))
                    .text_color(t.roles.text_subtle)
                    .child(SharedString::from(l.calendar_stale())),
            )
            .child(
                Button::new("calendar-stale-retry", l.desktop_try_again()).on_click(Rc::new(
                    move |_, _, cx| {
                        let _ = entity.update(cx, |p, cx| {
                            p.stores.calendar.update(cx, |c, cx| c.refresh(cx))
                        });
                    },
                )),
            )
            .into_any_element()
    }
}
