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

/// How long a click on Stop does nothing once it has taken Send's place: a
/// second click meant for Send (`kStopTakesSendsPlace`).
const STOP_TAKES_SENDS_PLACE: std::time::Duration = std::time::Duration::from_millis(500);

impl ChatComposer {
    /// What the round button is now, for a frame: notes when Stop comes.
    pub(super) fn round_button_drawn(&mut self, cx: &App) -> RoundButton {
        let button = self.round_button(cx);
        self.stop_since = (button == RoundButton::Stop).then(|| {
            self.stop_since
                .unwrap_or_else(|| cx.background_executor().now())
        });
        button
    }

    /// A press on the round button while it is Stop. A key's and VoiceOver's
    /// stop at once, as every other way does.
    pub(super) fn stop_pressed(&mut self, event: &gpui_kit::ClickEvent, cx: &mut Context<Self>) {
        let meant_for_send = matches!(event, gpui_kit::ClickEvent::Mouse(_))
            && self.stop_since.is_some_and(|since| {
                cx.background_executor().now().duration_since(since) < STOP_TAKES_SENDS_PLACE
            });
        if !meant_for_send {
            cx.emit(ChatComposerEvent::Stop);
        }
    }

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
