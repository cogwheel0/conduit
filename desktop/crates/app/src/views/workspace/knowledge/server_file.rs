//! The sheet that picks a file of the user's on the server for a knowledge base.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::Button;
use conduit_protocol::ServerFile;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, Context, Entity, FontWeight, Role, SharedString, Subscription, WeakEntity,
    Window, div, px,
};

use super::KnowledgeEditor;
use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::rpc::Rpc;
use crate::views::forms;
use crate::views::server_files::{ServerFilesEvent, ServerFilesPicker};
use crate::views::sheet::{self, SheetBody};

/// Attach Server File…'s sheet: the user's files on the server, to pick
/// one (the composer's Server Files picker), with Cancel.
pub struct ServerFileSheet {
    pub picker: Entity<ServerFilesPicker>,
    editor: WeakEntity<KnowledgeEditor>,
    _subscription: Subscription,
    /// Another account signs in: the sheet, and the last account's files
    /// listed in it, go.
    _account: Subscription,
}

impl ServerFileSheet {
    pub(super) fn new(
        stores: &Stores,
        rpc: Rpc,
        editor: WeakEntity<KnowledgeEditor>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let picker = cx.new(|cx| ServerFilesPicker::new(rpc, window, cx));
        let subscription = cx.subscribe_in(&picker, window, |this, _, e, window, cx| match e {
            ServerFilesEvent::Picked(file) => this.pick(file.clone(), cx),
            ServerFilesEvent::Dismissed => this.cancel(window, cx),
        });
        Self {
            picker,
            editor,
            _subscription: subscription,
            _account: sheet::close_with_account(stores, cx),
        }
    }

    /// Attaches `file` to the knowledge base and closes the sheet.
    pub fn pick(&mut self, file: ServerFile, cx: &mut Context<Self>) {
        let _ = self
            .editor
            .update(cx, |e, cx| e.attach_server_file(file, cx));
        sheet::dismiss(cx);
    }
}

impl SheetBody for ServerFileSheet {
    fn cancel(&mut self, _: &mut Window, cx: &mut Context<Self>) {
        sheet::dismiss(cx);
    }

    fn label(&self, cx: &App) -> SharedString {
        cx.l10n().composer_attach_server_files().into()
    }

    fn footer(&mut self, _: &mut Window, cx: &mut Context<Self>) -> Option<AnyElement> {
        let l = cx.l10n().clone();
        let cancel = cx.entity().downgrade();
        Some(
            forms::form_buttons(vec![
                Button::new("server-file-cancel", l.cancel())
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = cancel.update(cx, |v, cx| v.cancel(window, cx));
                    }))
                    .into_any_element(),
            ])
            .into_any_element(),
        )
    }
}

impl Render for ServerFileSheet {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let l = cx.l10n().clone();
        div()
            .id("knowledge-server-file-sheet")
            .w_full()
            .flex()
            .flex_col()
            .gap(px(14.))
            .child(
                div()
                    .id("sheet-title")
                    .role(Role::Heading)
                    .text_size(px(t.metrics.body + 2.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(l.composer_attach_server_files()),
            )
            .child(self.picker.clone())
    }
}
