//! Asking before the key or the headers go to a server unencrypted: the
//! daemon refuses such a Test or Save until the edit says it was agreed to.

use conduit_daemon::RpcError;
use gpui_kit::{Context, WeakEntity, Window};

use super::DirectView;
use crate::l10n::ActiveL10n as _;
use crate::shell::sheet::present_sheet;
use crate::views::forms;
use crate::views::hermes::{is_plain_http, plain_http_question};

impl DirectView {
    /// Whether this form was already told yes for the server at `address`.
    pub(super) fn agreed_to(&self, address: &str) -> bool {
        self.plain_http_agreed
            .iter()
            .any(|agreed| !forms::another_server(address, agreed))
    }

    /// Asks when `e` refused the Test or Save sent to `address` for that, and
    /// has `again` send it once agreed. A no leaves the form as it is.
    /// Whether it asked.
    pub(super) fn asks_plain_http(
        &mut self,
        e: &RpcError,
        address: &str,
        again: fn(&mut Self, &mut Window, &mut Context<Self>),
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        if !is_plain_http(e) || self.agreed_to(address) {
            return false;
        }
        let ask = present_sheet(window, plain_http_question(cx.l10n()), cx);
        let address = address.to_string();
        cx.spawn_in(window, async move |this: WeakEntity<Self>, cx| {
            if !ask.await {
                return;
            }
            let _ = this.update_in(cx, |s, window, cx| {
                s.plain_http_agreed.push(address);
                again(s, window, cx);
            });
        })
        .detach();
        true
    }
}

#[cfg(test)]
mod tests {
    use conduit_daemon::RpcError;
    use conduit_protocol::{DirectConnectionList, DirectTestResult, methods};
    use gpui_kit::{Entity, TestAppContext, VisualTestContext};
    use serde_json::{Value, json};

    use super::super::{DirectNote, DirectView};
    use crate::shell::sheet::AutoAnswer;
    use crate::stores::Stores;
    use crate::stores::rpc::fake::FakeDaemon;

    fn refusal() -> RpcError {
        serde_json::from_value(
            json!({"code": "rpc.invalidParams", "args": {"reason": "plainHttpConsent"}}),
        )
        .unwrap()
    }

    /// A new connection to `greenhouse.example` over plain HTTP, with a key,
    /// at a daemon that refuses it until the edit says yes.
    fn bench(
        cx: &mut TestAppContext,
        yes: bool,
    ) -> (FakeDaemon, Entity<DirectView>, &mut VisualTestContext) {
        let daemon = FakeDaemon::new();
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            cx.set_global(AutoAnswer(Some(yes)));
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let asks = |edit: &Value| edit["allowPlainHttp"] != json!(true);
        daemon.on::<methods::DirectTest>(move |edit| {
            if asks(edit) {
                return Err(refusal());
            }
            Ok(serde_json::to_value(DirectTestResult {
                reachable: true,
                model_count: Some(2),
                message: None,
            })
            .unwrap())
        });
        daemon.on::<methods::DirectSave>(move |edit| {
            if asks(edit) {
                return Err(refusal());
            }
            Ok(serde_json::to_value(DirectConnectionList::default()).unwrap())
        });
        let (view, vcx) =
            cx.add_window_view(move |window, cx| DirectView::new(stores, false, window, cx));
        type_in(&view, vcx, "http://greenhouse.example:8080/v1");
        (daemon, view, vcx)
    }

    fn type_in(view: &Entity<DirectView>, vcx: &mut VisualTestContext, address: &str) {
        view.update_in(vcx, |v, window, cx| {
            v.base_url
                .update(cx, |i, cx| i.set_value(address.to_string(), window, cx));
            v.api_key
                .update(cx, |i, cx| i.set_value("invented-key-0000", window, cx));
        });
        vcx.run_until_parked();
    }

    fn allowed(edits: Vec<Value>) -> Vec<bool> {
        edits
            .iter()
            .map(|e| e["allowPlainHttp"] == json!(true))
            .collect()
    }

    /// A yes sends what was asked again, and holds for the server: Save after
    /// Test asks no more, another server is asked about.
    #[gpui_kit::test]
    fn a_yes_holds_for_its_server(cx: &mut TestAppContext) {
        let (daemon, view, vcx) = bench(cx, true);
        view.update_in(vcx, |v, window, cx| v.test(window, cx));
        vcx.run_until_parked();
        assert_eq!(
            allowed(daemon.calls::<methods::DirectTest>()),
            [false, true]
        );
        view.read_with(vcx, |v, _| {
            assert!(matches!(v.note, Some(DirectNote::Tested(_))));
        });
        view.update_in(vcx, |v, window, cx| v.save(window, cx));
        vcx.run_until_parked();
        assert_eq!(allowed(daemon.calls::<methods::DirectSave>()), [true]);

        type_in(&view, vcx, "http://greenhouse.example:8081/v1");
        view.update_in(vcx, |v, window, cx| v.test(window, cx));
        vcx.run_until_parked();
        assert_eq!(
            allowed(daemon.calls::<methods::DirectTest>())[2..],
            [false, true]
        );
    }

    /// A no sends nothing more, keeps what was typed and shows no error; the
    /// next Save asks again.
    #[gpui_kit::test]
    fn a_no_keeps_the_form(cx: &mut TestAppContext) {
        let (daemon, view, vcx) = bench(cx, false);
        for sent in 1..=2 {
            view.update_in(vcx, |v, window, cx| v.save(window, cx));
            vcx.run_until_parked();
            assert_eq!(
                allowed(daemon.calls::<methods::DirectSave>()),
                vec![false; sent]
            );
            view.read_with(vcx, |v, cx| {
                assert_eq!(v.api_key.read(cx).value().as_ref(), "invented-key-0000");
                assert_eq!((v.error.clone(), v.busy), (None, false));
            });
        }
    }
}
