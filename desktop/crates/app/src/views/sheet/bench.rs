use gpui_kit::{TestAppContext, VisualTestContext};

use crate::stores::Stores;
use crate::stores::accounts::tests::{account, list};
use crate::stores::rpc::fake::FakeDaemon;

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
