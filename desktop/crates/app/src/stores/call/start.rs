//! Starting a call (`calls.start`).

use super::*;
use crate::stores::chat::EarlierMessages;

impl CallStore {
    /// Starts a call in `chat_id` (a new chat when None) with `model`, where
    /// nothing has to be asked first ([`Self::begin`]).
    pub fn start(
        &mut self,
        chat_id: Option<String>,
        model: Option<String>,
        folder_id: Option<String>,
        temporary: bool,
        cx: &mut Context<Self>,
    ) {
        let call = CallStart {
            chat_id,
            model,
            folder_id,
            temporary,
            earlier_messages: None,
        };
        self.begin(call, cx).detach();
    }

    /// Starts `call`. The task says what has to be asked before the chat's
    /// words go to the account's server; any other refusal is said here.
    pub fn begin(
        &mut self,
        call: CallStart,
        cx: &mut Context<Self>,
    ) -> Task<Option<EarlierMessages>> {
        if self.is_active() {
            return Task::ready(None);
        }
        self.failure = None;
        self.collapsed = false;
        self.follow_new = call.chat_id.is_none();
        let started = self.rpc.call::<methods::CallsStart>(&call);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = started.await;
            this.update(cx, |s, cx| {
                let error = match result {
                    Ok(state) => {
                        s.apply(state, cx);
                        return None;
                    }
                    Err(e) => e,
                };
                let earlier = EarlierMessages::of(&error.args);
                if earlier.is_none() {
                    Self::refused(&error, cx);
                }
                earlier
            })
            .ok()
            .flatten()
        })
    }

    /// A call is on: a reading stops, as the call owns the speaker. Not
    /// while it starts, as that can still be refused, or asked about first.
    pub(super) fn takes_speaker(cx: &mut Context<Self>) {
        if let Some(speech) = cx
            .try_global::<crate::AppState>()
            .map(|s| s.stores.speech.clone())
        {
            speech.update(cx, |s, cx| {
                if s.is_active() {
                    s.stop(cx);
                }
            });
        }
    }

    /// A `calls.*` call that failed: said in a toast.
    pub(super) fn refused(error: &conduit_daemon::RpcError, cx: &mut Context<Self>) {
        log::warn!("calls: {error}");
        let text = refusal_text(error, cx.l10n());
        if let Some(toasts) = cx
            .try_global::<crate::AppState>()
            .map(|s| s.stores.toasts.clone())
        {
            toasts.update(cx, |t, cx| {
                t.show(conduit_protocol::NoticeLevel::Error, text, cx)
            });
        }
    }
}

/// What the window says of a `calls.*` call refused with `error`.
fn refusal_text(error: &conduit_daemon::RpcError, l10n: &crate::l10n::L10n) -> String {
    match error.args.get("reason").map(String::as_str) {
        Some("temporaryChatCannotGoOn") => l10n.temporary_chat_cannot_go_on(),
        _ => l10n.voice_call_failed(),
    }
}

#[cfg(test)]
mod tests {
    use super::refusal_text;

    #[test]
    fn a_call_says_that_the_account_may_not_have_the_chat() {
        let l10n = crate::l10n::L10n::new("en");
        let mut error = conduit_daemon::protocol::error("unsupported", "not allowed");
        assert_eq!(refusal_text(&error, &l10n), l10n.voice_call_failed());
        error
            .args
            .insert("reason".into(), "temporaryChatCannotGoOn".into());
        assert_eq!(
            refusal_text(&error, &l10n),
            l10n.temporary_chat_cannot_go_on()
        );
    }
}
