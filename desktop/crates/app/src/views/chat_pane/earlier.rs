//! Asking before a temporary chat's earlier messages go to the account's
//! server ([`EarlierMessages`]), for a message, the queue and a voice call.
//! A yes asks the daemon again with the agreement, which it can refuse anew
//! where more has been said since. A no changes nothing.

use conduit_daemon::RpcError;
use conduit_protocol::{CallStart, SendTurn, SendTurnAccepted};
use gpui_kit::{App, AsyncWindowContext, Context, Entity, Task, Window};

use super::ChatPane;
use crate::l10n::ActiveL10n as _;
use crate::shell::sheet::SheetSpec;
use crate::stores::Stores;
use crate::stores::chat::{ChatStore, EarlierMessages, PendingMessage};
use crate::views::sheet::ask_for_account;

fn ask(stores: &Stores, earlier: &EarlierMessages, window: &Window, cx: &mut App) -> Task<bool> {
    let l10n = cx.l10n();
    let spec = SheetSpec::new(
        earlier.title(l10n),
        earlier.message(l10n),
        l10n.send(),
        l10n.cancel(),
    );
    ask_for_account(stores, window, spec, cx)
}

/// The end of `sent`, the first send of `turn` in `store`'s chat: a refusal
/// that has to be asked about is, and stays the answer after a no.
pub async fn send_asking(
    stores: &Stores,
    store: Entity<ChatStore>,
    mut turn: SendTurn,
    pending: PendingMessage,
    sent: Task<Result<SendTurnAccepted, RpcError>>,
    cx: &mut AsyncWindowContext,
) -> Result<SendTurnAccepted, RpcError> {
    let mut result = sent.await;
    while let Err(refused) = &result
        && let Some(earlier) = EarlierMessages::of(&refused.args)
        && let Ok(asked) = cx.update(|window, cx| ask(stores, &earlier, window, cx))
        && asked.await
    {
        turn.earlier_messages = Some(earlier.agreement);
        let again = store.update(cx, |s, cx| s.send(turn.clone(), pending.clone(), cx));
        result = again.await;
    }
    result
}

impl ChatPane {
    /// The waiting messages were refused until that is asked.
    pub(super) fn queue_unsaid(&self, cx: &App) -> bool {
        self.chat.as_ref().is_some_and(|chat| {
            let refusal = &chat.store.read(cx).queue.refusal_args;
            refusal.as_ref().and_then(EarlierMessages::of).is_some()
        })
    }

    /// Send, or Try Again after a refusal, on the card of waiting messages;
    /// with `draft_id`, Stop & Send of that one goes on.
    pub fn retry_queue(
        &mut self,
        draft_id: Option<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(chat) = &self.chat else {
            return;
        };
        let store = chat.store.clone();
        let stores = self.stores.clone();
        let mut sent = store.update(cx, |s, cx| s.queue_retry(None, draft_id.clone(), cx));
        cx.spawn_in(window, async move |_, cx| {
            while let Some(earlier) = sent.await
                && let Ok(asked) = cx.update(|window, cx| ask(&stores, &earlier, window, cx))
                && asked.await
            {
                sent = store.update(cx, |s, cx| {
                    s.queue_retry(Some(earlier.agreement), draft_id.clone(), cx)
                });
            }
        })
        .detach();
    }

    pub(super) fn call_asking(&self, mut call: CallStart, cx: &mut Context<Self>) {
        let stores = self.stores.clone();
        let window = self.window;
        let mut started = stores.call.update(cx, |c, cx| c.begin(call.clone(), cx));
        cx.spawn(async move |_, cx| {
            while let Some(earlier) = started.await
                && let Ok(asked) =
                    window.update(cx, |_, window, cx| ask(&stores, &earlier, window, cx))
                && asked.await
            {
                call.earlier_messages = Some(earlier.agreement);
                started = stores.call.update(cx, |c, cx| c.begin(call.clone(), cx));
            }
        })
        .detach();
    }
}
