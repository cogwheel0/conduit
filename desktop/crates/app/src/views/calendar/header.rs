//! The agenda's bar: the days shown, the way to others, and New Event.

use super::*;

/// The arrows, and a range of days beside them. With less the buttons go below.
const RANGE_MIN_WIDTH: f32 = 176.;

impl CalendarPane {
    pub(super) fn header(
        &mut self,
        agenda: Option<&CalendarAgenda>,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let l = cx.l10n().clone();
        let store = self.stores.calendar.read(cx);
        let paging = store.paging;
        let starts_today = store.starts_today();
        let entity = cx.entity().downgrade();
        let (prev_e, next_e, today_e, new_e) = (
            entity.clone(),
            entity.clone(),
            entity.clone(),
            entity.clone(),
        );
        let days = agenda.map(|a| a.day_count).unwrap_or(14);
        let range = agenda
            .map(|a| format::range_label(a, &l))
            .unwrap_or_default();
        div()
            .debug_selector(|| "calendar-header".into())
            .flex_none()
            .min_h(px(52.))
            .px(px(16.))
            .py(px(8.))
            .flex()
            .flex_wrap()
            .items_center()
            .content_center()
            .gap(px(6.))
            .border_b_1()
            .border_color(r.divider)
            .child(
                div()
                    .flex_1()
                    .min_w(px(RANGE_MIN_WIDTH))
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .child(
                        IconButton::new(
                            "calendar-earlier",
                            IconName::ChevronLeft,
                            l.calendar_previous_days(days),
                        )
                        .size(28., 15.)
                        .round()
                        .shortcut(Some(area_keys(AreaKey::CalendarEarlier).into()))
                        .disabled(agenda.is_none())
                        .on_click(Rc::new(move |_, _, cx| {
                            let _ = prev_e.update(cx, |p, cx| p.previous(cx));
                        })),
                    )
                    .child(
                        IconButton::new(
                            "calendar-later",
                            IconName::ChevronRight,
                            l.calendar_next_days(days),
                        )
                        .size(28., 15.)
                        .round()
                        .shortcut(Some(area_keys(AreaKey::CalendarLater).into()))
                        .disabled(agenda.is_none())
                        .on_click(Rc::new(move |_, _, cx| {
                            let _ = next_e.update(cx, |p, cx| p.next(cx));
                        })),
                    )
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .flex()
                            .items_center()
                            .gap(px(8.))
                            .pl(px(4.))
                            .child(
                                heading(
                                    "calendar-range",
                                    SharedString::from(range.clone()),
                                    2,
                                    t.metrics.body + 3.,
                                    FontWeight::SEMIBOLD,
                                    r.text,
                                )
                                .truncate(),
                            )
                            // The range is heard as the arrows move it, as the
                            // phone's header is.
                            .child(live_text(
                                "calendar-range-live",
                                (!range.is_empty()).then(|| range.into()),
                                Priority::Medium,
                            ))
                            .when(paging, |d| {
                                d.child(
                                    div()
                                        .id("calendar-paging")
                                        .role(Role::ProgressIndicator)
                                        .aria_label(SharedString::from(l.desktop_loading()))
                                        .text_size(px(t.metrics.small))
                                        .text_color(r.text_subtle)
                                        .child(SharedString::from(l.desktop_loading())),
                                )
                            }),
                    ),
            )
            .child(
                div()
                    .max_w_full()
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .child(
                        Button::new("calendar-today", l.calendar_today())
                            .shrinks()
                            .shortcut(area_keys(AreaKey::CalendarToday))
                            .disabled(agenda.is_none() || starts_today)
                            .on_click(Rc::new(move |_, _, cx| {
                                let _ = today_e.update(cx, |p, cx| p.today(cx));
                            })),
                    )
                    .child(
                        Button::new("calendar-add-event", l.calendar_add_event())
                            .shrinks()
                            .icon(IconName::Plus)
                            .disabled(agenda.is_none_or(|a| !a.can_create))
                            .on_click(Rc::new(move |_, window, cx| {
                                let _ = new_e.update(cx, |p, cx| p.new_event(window, cx));
                            })),
                    ),
            )
            .into_any_element()
    }
}
