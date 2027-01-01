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
/// second click meant for Send (`kStopTakesSendsPlace`, held to
/// `stop_and_ask_again.json`).
pub(super) const STOP_TAKES_SENDS_PLACE: std::time::Duration =
    std::time::Duration::from_millis(500);

impl ChatComposer {
    /// A message written here goes out, and is no command the app answers itself.
    pub fn went_out(&mut self) {
        self.just_sent = true;
    }

    /// Another chat is shown, not one the message sent here made: its Stop has
    /// not taken this Send's place.
    pub(super) fn forget_sent(&mut self) {
        self.just_sent = false;
        self.stop_since = None;
    }

    /// What the round button is now, for a frame: notes when a message sent
    /// from here puts Stop in Send's place. Not a Stop that comes with a chat
    /// whose answer already runs.
    pub(super) fn round_button_drawn(&mut self, cx: &App) -> RoundButton {
        let button = self.round_button(cx);
        if button != RoundButton::Stop {
            self.stop_since = None;
            // Given back, or something new: that message brings no Stop.
            self.just_sent &= !self.can_send(cx);
        } else if !self.stop_drawn {
            let sent = std::mem::take(&mut self.just_sent);
            self.stop_since = sent.then(|| cx.background_executor().now());
        }
        self.stop_drawn = button == RoundButton::Stop;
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
        let told = self.told && !self.has_something_to_send(cx);
        if self.streaming && !self.waits || told {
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
