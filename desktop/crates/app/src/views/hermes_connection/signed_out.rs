//! The editor after its own Sign Out.

use gpui_kit::Context;

use super::HermesConnectionSheet;
use crate::views::forms;

impl HermesConnectionSheet {
    /// Signing out of Hermes took the saved token and headers along: that is
    /// how the connection is saved now, and what the form was filled with.
    pub(super) fn signed_out(&mut self, token_hint: String, cx: &mut Context<Self>) {
        let Some(c) = &mut self.existing else {
            return;
        };
        c.has_legacy_token = false;
        c.access_header_names.clear();
        forms::set_hint(&self.token, token_hint, cx);
        // A row with a value typed is a header still to save.
        self.headers
            .retain(|r| !forms::raw(&r.value, cx).is_empty());
        self.header_saved = vec![None; self.headers.len()];
        self.initial.headers.clear();
        cx.notify();
    }
}
