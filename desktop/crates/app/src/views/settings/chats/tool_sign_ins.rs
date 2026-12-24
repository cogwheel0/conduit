//! Settings › Chat › Tool Sign-Ins: the tools of the Open WebUI account the
//! user signed in to themselves, and the way out of each.

use std::collections::HashSet;
use std::rc::Rc;

use conduit_components::views::kit::{Button, settings_row};
use conduit_components::views::settings::settings_section;
use conduit_protocol::{
    ComposerOptionsQuery, Event, ToolSignInStart, ToolSummary, events, methods,
};
use gpui_kit::prelude::*;
use gpui_kit::{AsyncApp, Context, ElementId, SharedString, Task, WeakEntity, Window};

use crate::l10n::ActiveL10n as _;
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::stores::composer::tool_sign_in::SignedOutHere;
use crate::stores::connection::ConnectionEvent;

pub struct ToolSignInsSection {
    stores: Stores,
    tools: Vec<ToolSummary>,
    pending: HashSet<String>,
    failed: bool,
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
            pending: HashSet::new(),
            failed: false,
            _read: None,
        };
        this.refresh(cx);
        this
    }

    pub fn is_empty(&self) -> bool {
        self.tools.is_empty()
    }

    fn refresh(&mut self, cx: &mut Context<Self>) {
        let rpc = self.stores.connection.read(cx).rpc();
        let options = rpc.call::<methods::ComposerOptions>(&ComposerOptionsQuery::default());
        self._read = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let options = options.await;
                let _ = this.update(cx, |s, cx| match options {
                    Ok(options) => {
                        s.tools = options.tools;
                        s.tools.retain(|t| t.signed_in);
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
        let ask = present_sheet(window, spec, cx);
        let id = tool.id.clone();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if !ask.await {
                return;
            }
            // Gone with the account it was drawn for: nothing is asked then.
            let Ok(Some(call)) = this.update(cx, |s, cx| {
                if !s.pending.insert(id.clone()) {
                    return None;
                }
                s.failed = false;
                cx.notify();
                SignedOutHere::add(&id, cx);
                let rpc = s.stores.connection.read(cx).rpc();
                Some(rpc.call::<methods::ComposerSignOutTool>(&ToolSignInStart {
                    tool_id: id.clone(),
                }))
            }) else {
                return;
            };
            let answer = call.await;
            if let Err(e) = &answer {
                log::warn!("composer.signOutTool: {e}");
                cx.update(|cx| SignedOutHere::remove(&id, cx));
            }
            let _ = this.update(cx, |s, cx| {
                s.pending.remove(&id);
                s.failed = answer.is_err();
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
                let button = Button::new(
                    ElementId::NamedInteger("tool-sign-out".into(), i as u64),
                    l10n.sign_out(),
                )
                .danger()
                .disabled(self.pending.contains(&tool.id))
                .on_click(Rc::new(move |_, window, cx| {
                    let _ = view.update(cx, |s, cx| s.sign_out(&out, window, cx));
                }));
                settings_row(None, tool.name.clone(), None, button, cx).into_any_element()
            })
            .collect::<Vec<_>>();
        let footer: SharedString = if self.failed {
            l10n.tool_sign_out_failed()
        } else {
            l10n.tool_sign_ins_description()
        }
        .into();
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
        daemon.returns::<methods::ComposerOptions>(ComposerOptions {
            tools: vec![tool("ferry", true), tool("tides", false)],
            ..Default::default()
        });
        daemon.returns::<methods::ComposerSignOutTool>(OkResult { ok: true });
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let (view, vcx) = cx.add_window_view(move |_, cx| ToolSignInsSection::new(stores, cx));
        vcx.run_until_parked();
        let ids = |s: &ToolSignInsSection| s.tools.iter().map(|t| t.id.clone()).collect::<Vec<_>>();
        view.read_with(vcx, |s, _| assert_eq!(ids(s), ["ferry"]));

        let sign_out = |answer: bool, vcx: &mut gpui_kit::VisualTestContext| {
            vcx.update(|_, cx| cx.set_global(AutoAnswer(Some(answer))));
            view.update_in(vcx, |s, window, cx| {
                s.sign_out(&tool("ferry", true), window, cx)
            });
            vcx.run_until_parked();
        };
        let known = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.update(|_, cx| SignedOutHere::has("ferry", cx))
        };
        sign_out(false, vcx);
        assert!(daemon.calls::<methods::ComposerSignOutTool>().is_empty());

        daemon.once::<methods::ComposerSignOutTool>(Err(RpcError::new(ErrorCode::SignInFailed)));
        sign_out(true, vcx);
        view.read_with(vcx, |s, _| assert!(s.failed && s.pending.is_empty()));
        assert!(!known(vcx));

        daemon.returns::<methods::ComposerOptions>(ComposerOptions {
            tools: vec![tool("ferry", false)],
            ..Default::default()
        });
        sign_out(true, vcx);
        view.read_with(vcx, |s, _| assert!(!s.failed && ids(s).is_empty()));
        assert!(known(vcx));
        assert_eq!(daemon.calls::<methods::ComposerSignOutTool>().len(), 2);
    }
}
