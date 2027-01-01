//! Settings › Chat › Tool Sign-Ins: the tools of the Open WebUI account the
//! user signed in to themselves, and the way out of each.

use std::collections::HashMap;
use std::rc::Rc;

use conduit_components::views::kit::{Button, settings_row};
use conduit_components::views::settings::settings_section;
use conduit_protocol::{
    ComposerOptionsQuery, Event, ToolSignInStart, ToolSummary, events, methods,
};
use gpui_kit::prelude::*;
use gpui_kit::{AsyncApp, Context, ElementId, SharedString, Task, WeakEntity, Window};

use crate::l10n::ActiveL10n as _;
use crate::shell::sheet::SheetSpec;
use crate::stores::Stores;
use crate::stores::composer::tool_sign_in::{ToolSignOut, replaced};
use crate::stores::connection::ConnectionEvent;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum SignOut {
    Pending,
    Failed,
}

pub struct ToolSignInsSection {
    stores: Stores,
    tools: Vec<ToolSummary>,
    /// Each sign-out asked for, by tool id, until it is done.
    asked: HashMap<String, SignOut>,
    _read: Option<Task<()>>,
}

impl ToolSignInsSection {
    pub fn new(stores: Stores, cx: &mut Context<Self>) -> Self {
        stores.connection.update(cx, |c, _| {
            c.subscribe("tool-sign-ins", &[events::MODELS_CHANGED], vec![])
        });
        cx.subscribe(&stores.connection, |this: &mut Self, _, event, cx| {
            let changed = match event {
                ConnectionEvent::Connected { .. } | ConnectionEvent::Gap => true,
                ConnectionEvent::Daemon(event) => {
                    matches!(event.as_ref(), Event::ModelsChanged)
                }
                _ => false,
            };
            if changed {
                this.refresh(cx);
            }
        })
        .detach();
        let mut this = Self {
            stores,
            tools: vec![],
            asked: HashMap::new(),
            _read: None,
        };
        this.refresh(cx);
        this
    }

    pub fn is_empty(&self) -> bool {
        self.tools.is_empty()
    }

    pub(super) fn refresh(&mut self, cx: &mut Context<Self>) {
        let rpc = self.stores.connection.read(cx).rpc();
        let options = rpc.call::<methods::ComposerOptions>(&ComposerOptionsQuery::default());
        self._read = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let options = options.await;
                let _ = this.update(cx, |s, cx| match options {
                    Ok(options) => {
                        // A failure is of the sign-in it was asked for, and
                        // over once that one ended after all. A tool not
                        // listed says nothing: the list may be unread.
                        s.tools = options.tools;
                        for tool in s.tools.extract_if(.., |t| !t.signed_in) {
                            if s.asked.get(&tool.id) == Some(&SignOut::Failed) {
                                s.asked.remove(&tool.id);
                            }
                        }
                        cx.notify();
                    }
                    Err(e) => log::warn!("composer.options: {e}"),
                });
            }),
        );
    }

    /// Asks, then signs out of `tool`.
    fn sign_out(&mut self, tool: &ToolSummary, window: &mut Window, cx: &mut Context<Self>) {
        let l10n = cx.l10n().clone();
        let spec = SheetSpec::new(
            tool.name.clone(),
            l10n.tool_sign_out_confirm(&tool.name),
            l10n.sign_out(),
            l10n.cancel(),
        )
        .destructive();
        let ask = crate::views::sheet::ask_for_account(&self.stores, window, spec, cx);
        let id = tool.id.clone();
        let accounts = self.stores.accounts.clone();
        let account = accounts.read(cx).scope_key();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if !ask.await {
                return;
            }
            // Gone with the account it was drawn for: nothing is asked then.
            // Another account's tool can have the same id.
            let Ok(Some(call)) = this.update(cx, |s, cx| {
                if accounts.read(cx).is_another(&account) {
                    return None;
                }
                if s.asked.insert(id.clone(), SignOut::Pending) == Some(SignOut::Pending) {
                    return None;
                }
                cx.set_global(ToolSignOut {
                    id: id.clone(),
                    done: false,
                });
                cx.notify();
                let rpc = s.stores.connection.read(cx).rpc();
                Some(rpc.call::<methods::ComposerSignOutTool>(&ToolSignInStart {
                    tool_id: id.clone(),
                }))
            }) else {
                return;
            };
            let answer = call.await;
            let current = cx.update(|cx| !accounts.read(cx).is_another(&account))
                && !answer.as_ref().is_err_and(replaced);
            match &answer {
                Ok(_) if current => cx.update(|cx| {
                    cx.set_global(ToolSignOut {
                        id: id.clone(),
                        done: true,
                    })
                }),
                Ok(_) => {}
                Err(e) => log::warn!("composer.signOutTool: {e}"),
            }
            let _ = this.update(cx, |s, cx| {
                if !current {
                    s.asked.remove(&id);
                } else if answer.is_ok() {
                    // The daemon answers once its own list says so.
                    s.asked.remove(&id);
                    s.tools.retain(|t| t.id != id);
                } else {
                    s.asked.insert(id, SignOut::Failed);
                }
                s.refresh(cx);
                cx.notify();
            });
        })
        .detach();
    }
}

impl Render for ToolSignInsSection {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let l10n = cx.l10n().clone();
        let rows = self
            .tools
            .iter()
            .enumerate()
            .map(|(i, tool)| {
                let view = cx.entity().downgrade();
                let out = tool.clone();
                let asked = self.asked.get(&tool.id).copied();
                let failed = (asked == Some(SignOut::Failed)).then(|| l10n.tool_sign_out_failed());
                let button = Button::new(
                    ElementId::NamedInteger("tool-sign-out".into(), i as u64),
                    l10n.sign_out(),
                )
                .danger()
                .disabled(asked == Some(SignOut::Pending))
                .on_click(Rc::new(move |_, window, cx| {
                    let _ = view.update(cx, |s, cx| s.sign_out(&out, window, cx));
                }));
                settings_row(None, tool.name.clone(), failed.map(Into::into), button, cx)
                    .into_any_element()
            })
            .collect::<Vec<_>>();
        let footer: SharedString = l10n.tool_sign_ins_description().into();
        settings_section(l10n.tool_sign_ins_title(), Some(footer), rows, cx)
    }
}

#[cfg(test)]
mod tests {
    use conduit_daemon::RpcError;
    use conduit_protocol::{ComposerOptions, ErrorCode, OkResult};
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::shell::sheet::AutoAnswer;
    use crate::stores::rpc::fake::FakeDaemon;

    #[gpui_kit::test]
    fn a_tool_is_signed_out_of_once_the_user_says_so(cx: &mut TestAppContext) {
        let tool = |id: &str, signed_in: bool| ToolSummary {
            id: id.into(),
            name: "Ferry desk".into(),
            description: None,
            device: false,
            needs_sign_in: !signed_in,
            signed_in,
        };
        let daemon = FakeDaemon::new();
        let offers = |tools: Vec<ToolSummary>| {
            daemon.returns::<methods::ComposerOptions>(ComposerOptions {
                tools,
                ..Default::default()
            });
        };
        offers(vec![
            tool("ferry", true),
            tool("lamp", true),
            tool("tides", false),
        ]);
        daemon.returns::<methods::ComposerSignOutTool>(OkResult { ok: true });
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let accounts = stores.accounts.clone();
        let (view, vcx) = cx.add_window_view(move |_, cx| ToolSignInsSection::new(stores, cx));
        vcx.run_until_parked();
        // The tools listed, each with where its sign-out stands.
        let rows = |vcx: &mut gpui_kit::VisualTestContext| {
            view.read_with(vcx, |s, _| {
                let row = |t: &ToolSummary| (t.id.clone(), s.asked.get(&t.id).copied());
                s.tools.iter().map(row).collect::<Vec<_>>()
            })
        };
        let row = |id: &str, asked| (id.to_string(), asked);
        assert_eq!(rows(vcx), [row("ferry", None), row("lamp", None)]);

        let sign_out = |id: &str, answer: bool, vcx: &mut gpui_kit::VisualTestContext| {
            vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(answer))));
            view.update_in(vcx, |s, window, cx| s.sign_out(&tool(id, true), window, cx));
            vcx.run_until_parked();
        };
        sign_out("ferry", false, vcx);
        assert!(daemon.calls::<methods::ComposerSignOutTool>().is_empty());

        daemon.once::<methods::ComposerSignOutTool>(Err(RpcError::new(ErrorCode::SignInFailed)));
        sign_out("ferry", true, vcx);
        let failed = row("ferry", Some(SignOut::Failed));
        assert_eq!(rows(vcx), [failed.clone(), row("lamp", None)]);
        let said = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.update(|_, cx| cx.global::<ToolSignOut>().clone())
        };
        let told = |id: &str, done: bool| ToolSignOut {
            id: id.into(),
            done,
        };
        // The message boxes let go of it at once, whatever the server says.
        assert_eq!(said(vcx), told("ferry", false));

        // The other's sign-out leaves what is said of the first. Its row goes
        // with the answer, also when the tools can't be read again.
        let held = daemon.hold_one::<methods::ComposerSignOutTool>(0);
        sign_out("lamp", true, vcx);
        assert_eq!(
            rows(vcx),
            [failed.clone(), row("lamp", Some(SignOut::Pending))]
        );
        assert_eq!(said(vcx), told("lamp", false));
        daemon.once::<methods::ComposerOptions>(Err(RpcError::new(ErrorCode::ConnectionFailed)));
        held.release();
        vcx.run_until_parked();
        assert_eq!(rows(vcx), [failed]);
        assert_eq!(said(vcx), told("lamp", true));

        // A list that couldn't be read has none of the tools: what is said of
        // the first is there again with it. Signed out of after all, or
        // elsewhere, then in again: a new sign-in, not failed.
        let failed = row("ferry", Some(SignOut::Failed));
        for (tools, expected) in [
            (vec![], vec![]),
            (vec![tool("ferry", true)], vec![failed]),
            (vec![tool("ferry", false)], vec![]),
            (vec![tool("ferry", true)], vec![row("ferry", None)]),
        ] {
            offers(tools);
            view.update(vcx, |s, cx| s.refresh(cx));
            vcx.run_until_parked();
            assert_eq!(rows(vcx), expected);
        }

        // Answered once another account is in charge: nothing is said of its
        // tool of that id, whether it worked or not.
        let signed_in_as = |id: &str| conduit_protocol::AccountList {
            active_account_id: Some(id.into()),
            ..Default::default()
        };
        for (account, refused) in [("b", false), ("c", true)] {
            if refused {
                daemon.once::<methods::ComposerSignOutTool>(Err(RpcError::new(
                    ErrorCode::SessionExpired,
                )));
            }
            let held = daemon.hold_one::<methods::ComposerSignOutTool>(0);
            sign_out("ferry", true, vcx);
            assert_eq!(rows(vcx), [row("ferry", Some(SignOut::Pending))]);
            accounts.update(vcx, |a, _| a.list = Some(signed_in_as(account)));
            held.release();
            vcx.run_until_parked();
            assert_eq!(rows(vcx), [row("ferry", None)]);
            assert_eq!(said(vcx), told("ferry", false));
        }

        // Another session of the same account took over meanwhile.
        let mut superseded = RpcError::new(ErrorCode::SessionExpired);
        superseded.args.insert("reason".into(), "superseded".into());
        daemon.once::<methods::ComposerSignOutTool>(Err(superseded));
        sign_out("ferry", true, vcx);
        assert_eq!(rows(vcx), [row("ferry", None)]);

        // Another account by the time the user says so: nothing is asked.
        let calls = daemon.calls::<methods::ComposerSignOutTool>().len();
        view.update_in(vcx, |s, window, cx| {
            s.sign_out(&tool("ferry", true), window, cx);
            accounts.update(cx, |a, _| a.list = Some(signed_in_as("d")));
        });
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ComposerSignOutTool>().len(), calls);
        assert_eq!(rows(vcx), [row("ferry", None)]);
    }

    /// The question before a tool is signed out of closes as another account takes charge.
    #[gpui_kit::test]
    fn a_tools_sign_out_is_asked_of_one_account(cx: &mut TestAppContext) {
        use crate::stores::accounts::tests::other;
        use crate::views::sheet::bench::{bench, wrongly_asked};
        let mut wrong = vec![];
        for next in [None, Some(other())] {
            let (daemon, stores, vcx) = bench(cx);
            let s = stores.clone();
            let view = vcx.update(|_, cx| cx.new(|cx| ToolSignInsSection::new(s, cx)));
            vcx.run_until_parked();
            let tool: ToolSummary = serde_json::from_value(serde_json::json!({
                "id": "ferry", "name": "Ferry desk", "signedIn": true,
            }))
            .unwrap();
            let sent = || daemon.calls::<methods::ComposerSignOutTool>().len();
            wrong.extend(wrongly_asked(&stores, next, sent, vcx, |vcx| {
                view.update_in(vcx, |s, window, cx| s.sign_out(&tool, window, cx))
            }));
        }
        assert!(wrong.is_empty(), "{wrong:#?}");
    }
}
