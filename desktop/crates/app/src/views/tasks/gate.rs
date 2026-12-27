//! The Scheduled Tasks pane where the section is off.

use super::*;

impl TasksPane {
    /// What the pane shows when Advanced is off, or the server does not
    /// allow scheduled tasks.
    pub(super) fn gate(&self, cx: &mut Context<Self>) -> AnyElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let l = cx.l10n().clone();
        let c = self.stores.session.read(cx).capabilities();
        let app_settings = self.stores.app_settings.clone();
        let mut page = div()
            .id("tasks-gate")
            .role(Role::Status)
            .flex_1()
            .flex()
            .flex_col()
            .items_center()
            .justify_center()
            .gap(px(10.))
            .px(px(40.))
            .pb(px(40.))
            .text_center()
            .child(icon(IconName::CalendarClock, 28., r.text_faint));
        if c.automations {
            page = page
                .aria_label(l.advanced_required_title())
                .aria_description(l.advanced_required_message(&l.scheduled_tasks_title()))
                .child(
                    div()
                        .text_size(px(t.metrics.body + 2.))
                        .font_weight(FontWeight::SEMIBOLD)
                        .child(SharedString::from(l.advanced_required_title())),
                )
                .child(
                    div()
                        .max_w(px(420.))
                        .text_size(px(t.metrics.control))
                        .line_height(relative(1.4))
                        .text_color(r.text_subtle)
                        .child(SharedString::from(
                            l.advanced_required_message(&l.scheduled_tasks_title()),
                        )),
                )
                .child(
                    Button::new("tasks-turn-on-advanced", l.advanced_turn_on())
                        .primary()
                        .on_click(Rc::new(move |_, _, cx| {
                            app_settings.update(cx, |s, cx| {
                                s.set(
                                    AppSettingsPatch {
                                        advanced_features_enabled: Some(true),
                                        ..Default::default()
                                    },
                                    cx,
                                )
                            })
                        })),
                );
        } else {
            page = page.aria_label(l.scheduled_tasks_unavailable()).child(
                div()
                    .max_w(px(420.))
                    .text_size(px(t.metrics.control))
                    .text_color(r.text_subtle)
                    .child(SharedString::from(l.scheduled_tasks_unavailable())),
            );
        }
        page.into_any_element()
    }
}
