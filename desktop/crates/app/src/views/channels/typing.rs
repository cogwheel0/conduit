//! The line of who is typing in a channel.

use gpui_kit::relative;

use super::*;

/// What the list keeps free at its end, where the line lies.
pub(super) const STRIP: f32 = 22.;

impl ChannelPane {
    /// Who is typing, over the messages' last strip ([`STRIP`]): it takes
    /// no room, so none of them moves as it comes and goes.
    pub(super) fn typing_line(&self, l: &L10n, t: &ConduitTheme, cx: &App) -> Option<AnyElement> {
        let text = model::typing_text(&self.store.read(cx).typing, l)?;
        let line = div()
            .id("channel-typing")
            .debug_selector(|| "channel-typing".into())
            .role(Role::Status)
            .aria_label(SharedString::from(text.clone()))
            .px(px(4.))
            .pb(px(4.))
            .rounded(t.control_radius())
            .bg(t.roles.content)
            .text_size(px(t.metrics.caption))
            .italic()
            .text_color(t.roles.text_subtle)
            .child(SharedString::from(text));
        let column = div().w_full().max_w(px(timeline::COLUMN)).flex();
        Some(
            div()
                .absolute()
                .bottom(relative(1.))
                .left_0()
                .right_0()
                .px(px(16.))
                .flex()
                .justify_center()
                .child(column.child(line))
                .into_any_element(),
        )
    }
}

#[cfg(test)]
mod tests {
    use gpui_kit::{ListOffset, TestAppContext, VisualTestContext};

    use super::super::*;
    use crate::stores::channel::tests::{details, message, page};
    use crate::views::sheet::bench::bench;

    /// The pane as the main window holds it.
    struct Hosted(Entity<ChannelPane>);

    impl Render for Hosted {
        fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
            (div().w(px(800.)).h(px(600.)).flex().flex_col()).child(self.0.clone())
        }
    }

    /// No message moves as somebody types, at the channel's end or further up, and the line
    /// covers none at the end.
    #[gpui_kit::test]
    fn who_is_typing_moves_no_message(cx: &mut TestAppContext) {
        let (daemon, stores, vcx) = bench(cx);
        daemon.returns::<methods::ChannelsOpen>(details("c1"));
        let messages = (0..60)
            .rev()
            .map(|n: i64| message(&format!("m{n}"), n * 600_000, &format!("Bed {n} is up")));
        daemon.returns::<methods::ChannelsMessages>(page(messages.collect(), false));
        let (host, vcx) = vcx.add_window_view(|window, cx| {
            Hosted(cx.new(|cx| ChannelPane::new(stores.clone(), "c1".into(), window, cx)))
        });
        let pane = host.read_with(vcx, |host, _| host.0.clone());
        vcx.run_until_parked();
        // Each text on the screen, by the hash of what it says, and where it stands.
        let places = |vcx: &mut VisualTestContext| {
            let (_, texts) = gpui_kit::watch_text(|| {
                vcx.update(|window, cx| window.draw(cx).clear(cx));
            });
            vcx.run_until_parked();
            texts
                .into_iter()
                .map(|text| (text.says, text.bounds))
                .collect::<Vec<_>>()
        };
        let types = |names: &[&str], vcx: &mut VisualTestContext| {
            let names = names.iter().map(|name| name.to_string()).collect();
            pane.update(vcx, |p, cx| {
                p.store.update(cx, |s, cx| {
                    s.typing = names;
                    cx.notify();
                })
            });
            vcx.run_until_parked();
        };
        let messages = |vcx: &mut VisualTestContext| {
            let end = vcx
                .debug_bounds("channel-box")
                .expect("the message box")
                .top();
            let mut all = places(vcx);
            all.retain(|(_, place)| place.bottom() <= end);
            all
        };
        places(vcx);
        for further_up in [false, true] {
            if further_up {
                pane.read_with(vcx, |p, cx| {
                    p.timeline.read(cx).list_state().scroll_to(ListOffset {
                        item_ix: 20,
                        offset_in_item: px(5.),
                    })
                });
                places(vcx);
            }
            let before = messages(vcx);
            assert!(before.len() > 10, "{} texts", before.len());
            types(&["Robin"], vcx);
            let now = messages(vcx);
            let line = vcx.debug_bounds("channel-typing").expect("the line shows");
            let moved = before.iter().filter(|text| !now.contains(text)).count();
            assert_eq!(moved, 0, "it comes, further up: {further_up}");
            assert_eq!(now.len(), before.len() + 1, "the line alone is new");
            if !further_up {
                let last = before.iter().map(|(_, place)| place.bottom());
                assert!(last.max() <= Some(line.top()), "it covers the last message");
            }
            types(&[], vcx);
            assert_eq!(messages(vcx), before, "it goes, further up: {further_up}");
            assert!(vcx.debug_bounds("channel-typing").is_none());
        }
    }
}
