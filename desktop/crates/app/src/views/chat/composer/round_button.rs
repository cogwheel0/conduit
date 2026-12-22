//! Which button stands at the message box's end: Stop, a voice call or Send.

use super::*;

/// The message box's round button. Send also queues, where the queue is
/// offered.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum RoundButton {
    Stop,
    Call,
    Send,
}

impl ChatComposer {
    /// What the round button is now.
    pub(super) fn round_button(&self, cx: &App) -> RoundButton {
        if self.streaming && !self.waits {
            RoundButton::Stop
        } else if !self.waits && self.offers_call(cx) {
            RoundButton::Call
        } else {
            RoundButton::Send
        }
    }

    /// The call button stands where Send would: nothing to send.
    pub(super) fn offers_call(&self, cx: &App) -> bool {
        // Not "not ready": a message waiting on an upload or the connection
        // keeps its Send.
        let composer = self.composer.read(cx);
        self.call_offer
            && self.text(cx).trim().is_empty()
            && !composer.has_attachments()
            && !composer.uploading()
            && !composer.send_blocked()
    }
}
