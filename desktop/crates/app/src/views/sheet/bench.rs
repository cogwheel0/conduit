use gpui_kit::{TestAppContext, VisualTestContext};

use crate::stores::Stores;
use crate::stores::accounts::tests::{account, list};
use crate::stores::rpc::fake::{FakeDaemon, Hold};

struct Parent;

impl gpui_kit::Render for Parent {
    fn render(
        &mut self,
        _: &mut gpui_kit::Window,
        _: &mut gpui_kit::Context<Self>,
    ) -> impl gpui_kit::IntoElement {
        gpui_kit::div()
    }
}

pub fn bench(cx: &mut TestAppContext) -> (FakeDaemon, Stores, &mut VisualTestContext) {
    let daemon = FakeDaemon::new();
    let scratch = crate::temp_dir_kept_for_test();
    let stores = cx.update(|cx| {
        crate::views::test_globals(cx);
        // Questions answer "no" (keep editing) unless a test says, and
        // beeps are counted.
        cx.set_global(crate::shell::sheet::AutoAnswer(Some(false)));
        cx.set_global(crate::shell::sheet::Beeps::default());
        Stores::for_test(daemon.rpc(), &scratch, cx)
    });
    stores.accounts.update(cx, |a, cx| {
        a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
    });
    let (_, vcx) = cx.add_window_view(|_, _| Parent);
    (daemon, stores, vcx)
}

/// The daemon is connected to anew, as after it ended.
pub fn comes_back(stores: &Stores, vcx: &mut VisualTestContext) {
    use crate::stores::session::tests::{handshake, request};
    let event = crate::stores::connection::ConnectionEvent::Connected {
        handshake: Box::new(handshake(Some(false))),
        request: request(),
    };
    vcx.update(|_, cx| stores.on_connection(&event, cx));
    vcx.run_until_parked();
}

/// LibreChat's account `id` in charge. No Open WebUI account is in use beside it.
pub fn libre_chat(id: &str) -> conduit_protocol::AccountList {
    conduit_protocol::AccountList {
        primary: conduit_protocol::PrimaryAccount::LibreChat,
        active_libre_chat_account_id: Some(id.into()),
        ..list(vec![
            account("a", "Avery", false, true),
            account("b", "Blake", false, true),
        ])
    }
}

/// Settings makes Blake's account the active one.
pub fn switch_account(stores: &Stores, vcx: &mut VisualTestContext) {
    stores.accounts.update(vcx, |a, cx| {
        a.adopt(
            list(vec![
                account("a", "Avery", false, true),
                account("b", "Blake", true, true),
            ]),
            cx,
        )
    });
    vcx.run_until_parked();
}

/// What is wrong with the question `ask` puts under the account in charge, with `next`
/// in charge before its Yes: it is closed by then, and nothing is `sent`. With no
/// `next` it stays, and its Yes sends one.
pub fn wrongly_asked(
    stores: &Stores,
    next: Option<conduit_protocol::AccountList>,
    sent: impl Fn() -> usize,
    vcx: &mut VisualTestContext,
    ask: impl FnOnce(&mut VisualTestContext),
) -> Option<String> {
    use crate::shell::sheet::HeldAnswers;

    vcx.update(|_, cx| cx.set_global(HeldAnswers::default()));
    let before = sent();
    ask(vcx);
    vcx.run_until_parked();
    let mut held = vcx.update(|_, cx| std::mem::take(&mut cx.global_mut::<HeldAnswers>().0));
    assert_eq!(held.len(), 1, "one question is asked");
    assert_eq!(sent(), before, "sent before it was answered");
    let yes = held.remove(0);
    let switched = next.is_some();
    if let Some(next) = next {
        stores.accounts.update(vcx, |a, cx| a.adopt(next, cx));
        vcx.run_until_parked();
    }
    let closed = yes.is_canceled();
    let _ = yes.send(true);
    vcx.run_until_parked();
    let sent = sent() - before;
    (closed != switched || sent != usize::from(!switched))
        .then(|| format!("switched {switched}: closed {closed}, {sent} sent"))
}

/// Hermes with `active` of its connections in use.
pub fn hermes(active: &str) -> conduit_protocol::HermesConnections {
    let one = |id: &str, name: &str| {
        serde_json::json!({
            "id": id, "name": name, "baseUrl": "http://127.0.0.1:20401", "mode": "desktop",
            "desktopAuthKind": "nativePkce", "active": active == id,
        })
    };
    serde_json::from_value(serde_json::json!({
        "enabled": true, "activeId": active, "connection": format!("0a1b2c3d:{active}"),
        "connections": [one("a", "Potting shed"), one("b", "Greenhouse"), one("c", "Orchard")],
    }))
    .unwrap()
}

/// How a switch of the Hermes connection and an answer of the last one's can meet.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Leaving {
    /// The answer first, as a switch cuts what is out.
    AnsweredOnItsWay,
    /// The switch first; the daemon's word of it is still to come.
    AnsweredAfter,
    /// As the first, and the switch fails.
    Failed,
}

/// Presses what a gateway answers, which `press` holds, under one connection, and
/// goes to another. What is wrong with the notices of the answer: there is one, once
/// the switch failed, and none else.
pub fn wrongly_told(
    daemon: &FakeDaemon,
    stores: &Stores,
    leaving: Leaving,
    vcx: &mut VisualTestContext,
    press: impl FnOnce(&mut VisualTestContext) -> Hold,
) -> Option<String> {
    use conduit_protocol::methods::HermesConnectionsActivate;

    (stores.hermes_admin).update(vcx, |a, cx| a.adopt_connections(hermes("a"), cx));
    vcx.run_until_parked();
    let answer = press(vcx);
    vcx.run_until_parked();
    stores.toasts.update(vcx, |t, _| t.toasts.clear());
    daemon.once::<HermesConnectionsActivate>(match leaving {
        Leaving::Failed => Err(conduit_daemon::protocol::error("x", "no")),
        _ => Ok(hermes("b")),
    });
    let switch = daemon.hold::<HermesConnectionsActivate>();
    vcx.update(|_, cx| crate::stores::hermes_admin::activate(stores, "b", cx));
    let told = |vcx: &mut VisualTestContext| {
        vcx.run_until_parked();
        let failed = crate::l10n::L10n::new("en").hermes_switch_connection_failed();
        stores.toasts.read_with(vcx, |t, _| {
            let said = t.toasts.iter().map(|t| t.message.clone());
            said.filter(|said| *said != failed).collect::<Vec<_>>()
        })
    };
    let early = if leaving == Leaving::AnsweredAfter {
        drop(switch);
        vcx.run_until_parked();
        drop(answer);
        vec![]
    } else {
        drop(answer);
        let early = told(vcx);
        drop(switch);
        early
    };
    let late = told(vcx);
    vcx.update(|_, cx| crate::views::sheet::dismiss(cx));
    vcx.run_until_parked();
    let right = early.is_empty() && late.len() == usize::from(leaving == Leaving::Failed);
    (!right).then(|| format!("{leaving:?}: {early:?} on its way, {late:?} once it ended"))
}

pub const LEAVING: [Leaving; 3] = [
    Leaving::AnsweredOnItsWay,
    Leaving::AnsweredAfter,
    Leaving::Failed,
];

/// One frame, if the window asks for one: a window at rest draws none.
pub fn frame(vcx: &mut VisualTestContext) -> bool {
    vcx.run_until_parked();
    let asked = vcx.update(|window, cx| window.simulate_next_frame(cx)) > 0;
    vcx.run_until_parked();
    asked
}

/// The window at rest.
pub fn drawn(vcx: &mut VisualTestContext) {
    for _ in 0..20 {
        if !frame(vcx) {
            return;
        }
    }
}

/// The sheet in `vcx` is scrolled to `fraction` of its body by hand.
pub fn scrolled(fraction: f32, vcx: &mut VisualTestContext) {
    vcx.update(|window, cx| {
        super::scroll_to(fraction, cx);
        // From inside its own update it isn't reached.
        window.refresh();
    });
    drawn(vcx);
}

/// Whether `what` lies above the sheet's buttons, whole.
pub fn in_view(what: &'static str, vcx: &mut VisualTestContext) -> bool {
    let place = (vcx.debug_bounds(what)).unwrap_or_else(|| panic!("no {what}"));
    let end = vcx.debug_bounds("sheet-footer").expect("its buttons").top();
    place.top() >= gpui_kit::px(0.) && place.bottom() <= end
}
