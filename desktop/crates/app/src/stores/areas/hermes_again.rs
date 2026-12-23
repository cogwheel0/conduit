//! Hermes's conversations when they could not be read: nothing tells of the
//! gateway's return, so they are asked for again every so often while the
//! sidebar shows them and the app is in front, and at once when it shows them
//! anew. The phone's lists do the same (`hermes_list_reads.dart` in the core).
//! A sign-in Hermes refused is left to the person.

use std::rc::Rc;
use std::time::Duration;

use super::*;
use crate::views::sidebar_model::{History, histories, shown_history};

/// The core's `kHermesFailedListWait`.
const WAIT: Duration = Duration::from_secs(15);

#[derive(Default)]
pub(super) struct Again {
    /// Whether somebody looks at the conversations.
    looking: Option<Rc<dyn Fn(&App) -> bool>>,
    /// Hermes refused the sign-in when they were last read.
    pub(super) refused: bool,
    waiting: Option<Task<()>>,
}

impl Again {
    pub(super) fn stop(&mut self) {
        self.refused = false;
        self.waiting = None;
    }
}

impl AreasStore {
    /// The conversations, or their archived ones, could not be read.
    fn hermes_failed(&self) -> bool {
        self.failed.contains(&Area::Hermes)
            || self.hermes.as_ref().is_some_and(|h| h.archived_failed)
    }

    pub(super) fn ask_hermes_again_soon(&mut self, cx: &mut Context<Self>) {
        if !self.hermes_failed() || self.hermes_again.refused {
            self.hermes_again.waiting = None;
        } else if self.hermes_again.waiting.is_none() {
            self.hermes_again.waiting = Some(cx.spawn(
                async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                    loop {
                        cx.background_executor().timer(WAIT).await;
                        if this.update(cx, |s, cx| s.look_at_hermes(cx)).is_err() {
                            break;
                        }
                    }
                },
            ));
        }
    }

    /// Reads the conversations again when they failed and somebody looks at
    /// them (and no read of them is out).
    pub fn look_at_hermes(&mut self, cx: &mut Context<Self>) {
        let looking = self.hermes_again.looking.clone();
        if self.hermes_failed() && !self.hermes_out && looking.is_some_and(|looking| looking(cx)) {
            self.read_list(Area::Hermes, true, cx);
        }
    }
}

/// Tells `stores.areas` when somebody looks at Hermes's conversations.
pub(super) fn wire(stores: &Stores, cx: &mut App) {
    let s = stores.clone();
    let shown = move |cx: &App| {
        let areas = visible_areas(&s.session.read(cx).capabilities());
        let remembered = s.sections.read(cx).last_history();
        let on_screen = History::of_selection(s.navigation.read(cx).selection());
        let chosen = remembered.and_then(History::from_id);
        shown_history(&histories(&areas), chosen, on_screen, None)
            .is_none_or(|history| history == History::Hermes)
    };
    stores.areas.update(cx, |a, _| {
        let shown = shown.clone();
        a.hermes_again.looking = Some(Rc::new(move |cx| cx.active_window().is_some() && shown(cx)));
    });
    // The sidebar turned to Hermes's side.
    let areas = stores.areas.clone();
    let mut before = shown(cx);
    cx.observe(&stores.sections, move |_, cx| {
        let now = shown(cx);
        if now && !before {
            areas.update(cx, |a, cx| a.look_at_hermes(cx));
        }
        before = now;
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use gpui_kit::{Entity, TestAppContext, VisualTestContext};

    use super::*;
    use crate::stores::event_tests::{over_network, unreachable};
    use crate::stores::rpc::fake::FakeDaemon;

    fn sessions() -> HermesSessions {
        serde_json::from_value(serde_json::json!({
            "sessions": [{"id": "s1", "chatId": "local:hermes_s1", "title": "Kite repairs"}],
        }))
        .unwrap()
    }

    struct Blank;

    impl gpui_kit::Render for Blank {
        fn render(
            &mut self,
            _: &mut gpui_kit::Window,
            _: &mut Context<Self>,
        ) -> impl gpui_kit::IntoElement {
            gpui_kit::div()
        }
    }

    fn wait(cx: &mut VisualTestContext) {
        cx.executor().advance_clock(WAIT);
        cx.run_until_parked();
    }

    fn failed(areas: &Entity<AreasStore>, cx: &mut VisualTestContext) -> bool {
        areas.read_with(cx, |a, _| a.failed.contains(&Area::Hermes))
    }

    /// Failed, they come back by themselves while the app is in front, say
    /// meanwhile that they failed, and are left alone once read. A later
    /// failure keeps the rows.
    #[gpui_kit::test]
    fn failed_conversations_come_back_while_looked_at(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::HermesSessions>(Err(unreachable()));
        let (stores, _scratch) = over_network(&daemon, cx);
        cx.update(|cx| super::wire(&stores, cx));
        let (_, cx) = cx.add_window_view(|_, _| Blank);
        cx.update(|window, _| window.activate_window());
        let asked = || daemon.calls::<methods::HermesSessions>().len();
        let areas = stores.areas.clone();
        areas.update(cx, |a, cx| a.set_wanted(&[Area::Hermes], cx));
        cx.run_until_parked();
        assert!(failed(&areas, cx));

        // Behind other apps nobody looks.
        cx.deactivate_window();
        wait(cx);
        assert_eq!(asked(), 1);

        cx.update(|window, _| window.activate_window());
        daemon.returns::<methods::HermesSessions>(sessions());
        let held = daemon.hold::<methods::HermesSessions>();
        wait(cx);
        assert_eq!(asked(), 2);
        assert!(failed(&areas, cx), "asked again, it still says it failed");
        wait(cx);
        assert_eq!(asked(), 2, "one read at a time");
        held.release();
        cx.run_until_parked();
        assert!(!failed(&areas, cx));
        wait(cx);
        assert_eq!(asked(), 2, "read, they are left alone");

        daemon.once::<methods::HermesSessions>(Err(unreachable()));
        areas.update(cx, |a, cx| a.refresh(Area::Hermes, cx));
        cx.run_until_parked();
        assert!(failed(&areas, cx));
        areas.read_with(cx, |a, _| assert_eq!(a.hermes, Some(sessions())));
        wait(cx);
        assert!(!failed(&areas, cx));
    }

    /// While the sidebar shows the account's chats nobody looks at Hermes's;
    /// turned to Hermes's side, they are read at once.
    #[gpui_kit::test]
    fn turning_to_hermes_reads_failed_conversations_at_once(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::HermesSessions>(Err(unreachable()));
        daemon.returns::<methods::HermesSessions>(sessions());
        let (stores, _scratch) = over_network(&daemon, cx);
        stores.session.update(cx, |s, _| {
            s.system_capabilities = Some(Capabilities {
                hermes: true,
                ..Default::default()
            });
        });
        stores.sections.update(cx, |s, cx| {
            s.set_scope("account:a".into(), cx);
            s.set_last_history(History::Chats.id(), cx);
        });
        cx.update(|cx| super::wire(&stores, cx));
        let (_, cx) = cx.add_window_view(|_, _| Blank);
        cx.update(|window, _| window.activate_window());
        let asked = || daemon.calls::<methods::HermesSessions>().len();
        stores
            .areas
            .update(cx, |a, cx| a.set_wanted(&[Area::Chats, Area::Hermes], cx));
        cx.run_until_parked();
        wait(cx);
        assert_eq!(asked(), 1);
        stores
            .sections
            .update(cx, |s, cx| s.set_last_history(History::Hermes.id(), cx));
        cx.run_until_parked();
        assert_eq!(asked(), 2);
        assert!(!failed(&stores.areas, cx));
    }

    /// A refused sign-in is for the person to settle.
    #[gpui_kit::test]
    fn a_refused_sign_in_is_not_asked_again_by_itself(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::HermesSessions>(Err(RpcError::new(ErrorCode::Unauthorized)));
        let (stores, _scratch) = over_network(&daemon, cx);
        cx.update(|cx| super::wire(&stores, cx));
        let (_, cx) = cx.add_window_view(|_, _| Blank);
        cx.update(|window, _| window.activate_window());
        stores
            .areas
            .update(cx, |a, cx| a.set_wanted(&[Area::Hermes], cx));
        cx.run_until_parked();
        wait(cx);
        wait(cx);
        assert_eq!(daemon.calls::<methods::HermesSessions>().len(), 1);
    }
}
