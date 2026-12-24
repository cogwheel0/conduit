//! What the form does once its Test or Save was refused.

use conduit_daemon::RpcError;
use conduit_protocol::ErrorCode;
use gpui_kit::{Context, Window};

use super::{DirectEvent, DirectView};
use crate::l10n::L10n;
use crate::views::words;

impl DirectView {
    /// Says `said`. After a conflict the list the form was opened from is out
    /// of date too.
    pub(super) fn refused(
        &mut self,
        said: String,
        e: &RpcError,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.error = Some(said);
        self.focus_invalid(Some(e), window, cx);
        if e.code == ErrorCode::Conflict {
            cx.emit(DirectEvent::Conflict);
        }
    }
}

/// What a refused save says.
pub(super) fn save_error(e: &RpcError, l10n: &L10n) -> String {
    match e.code {
        ErrorCode::Conflict => l10n.direct_connection_save_conflict(),
        ErrorCode::Unsupported => l10n.open_web_ui_direct_connection_unsupported_auth(),
        _ => words::connect_error(e, l10n),
    }
}
