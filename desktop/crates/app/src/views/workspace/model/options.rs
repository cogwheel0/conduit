//! What the model editor offers to choose from: base models, knowledge, tools,
//! skills, filters and actions. They come together, or not at all: until then
//! nothing can be chosen, and what the model has stays as it is.

use std::rc::Rc;

use conduit_protocol::methods;
use gpui_kit::{AnyElement, AsyncApp, Context, WeakEntity};

use super::{ModelEditor, Relation};
use crate::l10n::L10n;
use crate::views::not_loaded::{Unread, unread_row};

impl ModelEditor {
    pub(super) fn load_options(&mut self, cx: &mut Context<Self>) {
        self.options_unread = self.options_unread.map(|_| Unread::AskedAgain);
        let call = self
            .rpc
            .call::<methods::WorkspaceModelOptions>(&conduit_protocol::NoParams);
        self._options = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    match result {
                        Ok(options) => {
                            // A new model starts on the first base model.
                            if s.id.is_none() && s.model.base_model_id.is_none() {
                                s.model.base_model_id =
                                    options.base_models.first().map(|b| b.id.clone());
                                s.initial.base_model_id = s.model.base_model_id.clone();
                            }
                            s.options = Some(options);
                            s.options_unread = None;
                        }
                        Err(e) => {
                            log::warn!("workspace.modelOptions: {e}");
                            s.options_unread = s.options.is_none().then_some(Unread::Failed);
                        }
                    }
                    cx.notify();
                });
            }),
        );
    }

    /// `says`, with Try Again, where what there is to choose from couldn't be
    /// read.
    fn options_unread_row(
        &self,
        id: &'static str,
        says: String,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let unread = self.options_unread?;
        let view = cx.entity().downgrade();
        let retry = Rc::new(move |_: &_, _: &mut _, cx: &mut _| {
            let _ = view.update(cx, |v, cx| {
                v.load_options(cx);
                cx.notify();
            });
        });
        Some(unread_row(id, says, unread, retry, cx))
    }

    /// The row under Base Model where the models couldn't be read.
    pub(super) fn base_unread_row(&self, l: &L10n, cx: &mut Context<Self>) -> Option<AnyElement> {
        self.options_unread_row("model-base-retry", l.unable_to_load_models(), cx)
    }

    /// The rows of the Relationships section, after one that says so where
    /// what they choose from couldn't be read.
    pub(super) fn relation_rows(&self, l: &L10n, cx: &mut Context<Self>) -> Vec<AnyElement> {
        let says = l.desktop_workspace_model_options_unread();
        let mut rows = vec![];
        rows.extend(self.options_unread_row("model-options-retry", says, cx));
        rows.extend(Relation::ALL.map(|relation| self.relation_row(relation, l, cx)));
        rows
    }
}

#[cfg(test)]
mod tests {
    use conduit_daemon::RpcError;
    use conduit_daemon::protocol::ErrorCode;
    use conduit_protocol::{WorkspaceModelOptions, WorkspaceSectionAccess};
    use gpui_kit::prelude::*;

    use super::*;
    use crate::views::sheet::bench::bench;
    use crate::views::workspace::editor::ItemEditor as _;

    /// Until they are read, what the model has can't be changed, and a save
    /// sends it as it was.
    #[gpui_kit::test]
    fn choices_that_could_not_be_read_say_so_and_take_nothing_from_the_model(
        cx: &mut gpui_kit::TestAppContext,
    ) {
        let (daemon, stores, vcx) = bench(cx);
        daemon.once::<methods::WorkspaceModelOptions>(Err(RpcError::new(
            ErrorCode::ConnectionFailed,
        )));
        daemon.returns::<methods::WorkspaceModelOptions>(WorkspaceModelOptions::default());
        let access = WorkspaceSectionAccess {
            manage: true,
            ..Default::default()
        };
        let editor = vcx.update(|window, cx| {
            cx.new(|cx| {
                ModelEditor::new(stores, WeakEntity::new_invalid(), None, access, window, cx)
            })
        });
        vcx.run_until_parked();
        editor.update_in(vcx, |e, window, cx| {
            assert_eq!(e.options_unread, Some(Unread::Failed));
            e.model.id = "trail-guide".into();
            e.model.base_model_id = Some("base".into());
            e.model.tool_ids = vec!["ferry".into()];
            e.set_field("name", "Trail Guide", window, cx);
            e.set_field("id", "trail-guide", window, cx);
            e.choose(Relation::Tools, window, cx);
            e.save(window, cx);
        });
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::WorkspaceSave>();
        assert_eq!(
            sent[0]["detail"]["model"]["toolIds"],
            serde_json::json!(["ferry"])
        );

        editor.update(vcx, |e, cx| e.load_options(cx));
        vcx.run_until_parked();
        editor.read_with(vcx, |e, _| {
            assert_eq!(e.options_unread, None);
            assert!(e.options.is_some());
        });
    }
}
