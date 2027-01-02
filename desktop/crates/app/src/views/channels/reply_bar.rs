//! The line over a channel's box that says whom the next message answers, or that the
//! message is gone.

use super::*;

impl ChannelPane {
    pub(super) fn reply_bar(
        &self,
        l: &L10n,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let store = self.store.read(cx);
        let id = store.replying_to.clone()?;
        let says = if store.answers_gone() {
            l.reply_message_deleted()
        } else {
            let name = (store.message(&id).map(|m| timeline::sender_name(m, l)))
                .or_else(|| store.kept_name(&id))
                .unwrap_or_else(|| l.channel_unknown_member());
            l.replying_to_user(&name)
        };
        let r = t.roles;
        let store = self.store.downgrade();
        Some(
            div()
                .id("channel-replying")
                .role(Role::Status)
                .aria_label(SharedString::from(says.clone()))
                .mx(px(4.))
                .mb(px(6.))
                .px(px(10.))
                .h(px(30.))
                .flex()
                .items_center()
                .gap(px(8.))
                .rounded(t.control_radius())
                .bg(with_alpha(r.text, 0.05))
                .child(icon(IconName::Reply, 14., r.text_subtle))
                .child(
                    div()
                        .flex_1()
                        .truncate()
                        .text_size(px(t.metrics.small))
                        .text_color(r.text_subtle)
                        .child(SharedString::from(says)),
                )
                .child(
                    IconButton::new(
                        "channel-reply-cancel",
                        IconName::X,
                        l.desktop_channel_cancel_reply(),
                    )
                    .size(22., 12.)
                    .round()
                    .on_click(Rc::new(move |_, _, cx| {
                        let _ = store.update(cx, |s, cx| s.reply_to(None, cx));
                    })),
                )
                .into_any_element(),
        )
    }
}
