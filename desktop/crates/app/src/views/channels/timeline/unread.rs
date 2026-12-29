//! What stands in a channel or a thread where messages are missing: that nobody
//! wrote, or why they could not be read, with Try Again.

use std::rc::Rc;

use conduit_components::views::kit::Button;
use conduit_daemon::RpcError;
use conduit_protocol::ErrorCode;

use super::*;
use crate::views::words;

/// Why messages could not be read: that the server was not reached, or that
/// something went wrong, as the phones tell the two apart.
pub fn why_not_read(error: &RpcError, l: &L10n) -> String {
    if let Some(refused) = words::tailscale_always_refusal(error, l) {
        return refused;
    }
    match error.code {
        ErrorCode::ConnectionFailed
        | ErrorCode::Offline
        | ErrorCode::Timeout
        | ErrorCode::TailscaleNotConnected => l.desktop_couldnt_reach_server(),
        _ => l.error_message(),
    }
}

impl ChannelTimeline {
    /// Why there is nothing to show, and Try Again until a read goes through.
    pub(super) fn unread_row(
        &self,
        l: &L10n,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let store = self.store.read(cx);
        let (error, asked) = match &self.source {
            Source::Channel => (store.failed.as_ref(), store.fetching),
            Source::Thread(_) => match &store.thread {
                Some(thread) => (thread.failed.as_ref(), thread.loading),
                None => (None, false),
            },
        };
        let Some(says) = error.filter(|_| !asked).map(|e| why_not_read(e, l)) else {
            return loading_row("unread", l.desktop_loading(), t);
        };
        let weak = cx.entity().downgrade();
        let retry = Button::new("unread-retry", l.desktop_try_again()).on_click(Rc::new(
            move |_, _, cx| {
                let _ = weak.update(cx, |t, cx| t.read_again(cx));
            },
        ));
        nothing("unread", says, t).child(retry).into_any_element()
    }

    /// Try Again on messages that could not be read.
    pub(super) fn read_again(&mut self, cx: &mut Context<Self>) {
        let source = self.source.clone();
        self.store.update(cx, |s, cx| match source {
            Source::Channel => s.retry(cx),
            Source::Thread(_) => s.retry_replies(cx),
        });
    }
}

/// The earlier page failed: why, and Try Again.
pub(super) fn older_failed_row(
    l: &L10n,
    t: &ConduitTheme,
    retry: conduit_components::views::kit::ClickHandler,
) -> AnyElement {
    div()
        .id("older-failed")
        .min_h(px(40.))
        .py(px(6.))
        .flex()
        .items_center()
        .justify_center()
        .gap(px(10.))
        .child(
            div()
                .id("older-failed-text")
                .role(Role::Status)
                .text_size(px(t.metrics.small))
                .text_color(t.roles.text_subtle)
                .says(SharedString::from(l.desktop_channel_older_failed())),
        )
        .child(
            conduit_components::views::kit::Button::new("older-retry", l.desktop_try_again())
                .on_click(retry),
        )
        .into_any_element()
}

/// Nobody wrote yet.
pub(super) fn empty_row(says: String, t: &ConduitTheme) -> AnyElement {
    nothing("empty", says, t).into_any_element()
}

fn nothing(id: &'static str, says: String, t: &ConduitTheme) -> gpui_kit::Stateful<gpui_kit::Div> {
    div()
        .id(id)
        .role(Role::Status)
        .aria_label(SharedString::from(says.clone()))
        .px(px(16.))
        .py(px(48.))
        .flex()
        .flex_col()
        .items_center()
        .gap(px(10.))
        .child(icon(IconName::MessageSquare, 28., t.roles.text_faint))
        .child(
            div()
                .text_center()
                .text_size(px(t.metrics.body))
                .text_color(t.roles.text_subtle)
                .child(SharedString::from(says)),
        )
}

#[cfg(test)]
mod tests {
    use conduit_daemon::RpcError;
    use conduit_protocol::{ChannelMessages, methods};
    use gpui_kit::{TestAppContext, VisualTestContext};

    use super::*;
    use crate::stores::channel::tests::{details, message, page};
    use crate::stores::rpc::fake::FakeDaemon;

    /// A channel, and a thread in it, that can't be read says whether the server
    /// was reached, with Try Again, and never that nobody wrote. What a read
    /// brought stays when a later one fails.
    #[gpui_kit::test]
    fn what_could_not_be_read_says_why_until_it_is_read(cx: &mut TestAppContext) {
        let l = L10n::new("en");
        let away = l.desktop_couldnt_reach_server();
        for (thread, code, says) in [
            (false, ErrorCode::ConnectionFailed, &away),
            (false, ErrorCode::ServerError, &l.error_message()),
            (true, ErrorCode::Timeout, &away),
            (true, ErrorCode::Internal, &l.error_message()),
        ] {
            let name = format!("thread {thread}, {code:?}");
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::ChannelsOpen>(details("c1"));
            daemon.returns::<methods::ChannelsMessages>(page(
                vec![message("m1", 10, "Two ropes")],
                false,
            ));
            let rpc = daemon.rpc();
            let fail = || {
                daemon.once::<methods::ChannelsMessages>(Err::<ChannelMessages, _>(RpcError::new(
                    code.clone(),
                )));
            };
            cx.update(crate::views::test_globals);
            if !thread {
                fail();
            }
            let store = cx.new(|cx| ChannelStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
            cx.run_until_parked();
            let source = if thread {
                fail();
                store.update(cx, |s, cx| s.open_thread(Some("p1".into()), cx));
                cx.run_until_parked();
                Source::Thread("p1".into())
            } else {
                Source::Channel
            };
            let shown = store.clone();
            let (timeline, vcx) = cx.add_window_view(move |_, cx| {
                ChannelTimeline::new(shown, WeakEntity::new_invalid(), source, cx)
            });
            let rows = |vcx: &mut VisualTestContext| {
                let keys = timeline.read_with(vcx, |t, _| {
                    t.rows().iter().map(TimelineRow::key).collect::<Vec<_>>()
                });
                let nodes = crate::views::test_nodes(vcx);
                let has =
                    |role: &str, label: &str| nodes.iter().any(|(r, l)| r == role && l == label);
                assert!(!has("Status", &l.desktop_channel_loading_older()), "{name}");
                (
                    keys.join(" "),
                    has("Status", says),
                    has("Button", &l.desktop_try_again()),
                )
            };
            assert_eq!(rows(vcx), ("unread".into(), true, true), "{name}");

            // Asked again, it waits for that answer: the same, then the messages.
            fail();
            let held = daemon.hold::<methods::ChannelsMessages>();
            timeline.update(vcx, |t, cx| t.read_again(cx));
            vcx.run_until_parked();
            assert_eq!(rows(vcx), ("unread".into(), false, false), "{name}");
            let nodes = crate::views::test_nodes(vcx);
            let loading = l.desktop_loading();
            assert!(
                nodes.iter().any(|(r, l)| r == "Status" && *l == loading),
                "{name}"
            );
            held.release();
            vcx.run_until_parked();
            assert_eq!(rows(vcx), ("unread".into(), true, true), "{name}");
            timeline.update(vcx, |t, cx| t.read_again(cx));
            vcx.run_until_parked();
            let (keys, ..) = rows(vcx);
            assert!(keys.ends_with("m-m1"), "{name}: {keys}");

            fail();
            timeline.update(vcx, |t, cx| t.read_again(cx));
            vcx.run_until_parked();
            assert_eq!(rows(vcx), (keys, false, false), "{name}: a later read");
        }
    }
}
