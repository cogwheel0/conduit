//! Asking before a temporary chat's earlier messages go to the account's
//! server ([`EarlierMessages`]), for a message, an answer asked for again,
//! the queue and a voice call.
//! A yes asks the daemon again with the agreement, which it can refuse anew
//! where more has been said since. A no changes nothing.

use conduit_daemon::RpcError;
use conduit_protocol::{CallStart, SendTurn, SendTurnAccepted};
use gpui_kit::{AnyWindowHandle, App, AsyncWindowContext, Context, Entity, Task, Window};

use super::ChatPane;
use crate::l10n::ActiveL10n as _;
use crate::shell::sheet::{SheetCloser, SheetSpec};
use crate::stores::Stores;
use crate::stores::chat::{ChatStore, EarlierMessages, PendingMessage, RunAgain};
use crate::views::sheet::ask_for_account_closable;

/// Asks for the account in use when it was made, before the daemon was called:
/// a refusal can come after another account has taken over.
pub struct Asker {
    stores: Stores,
    account: Option<String>,
}

impl Asker {
    pub fn new(stores: &Stores, cx: &App) -> Self {
        Self {
            stores: stores.clone(),
            account: stores.accounts.read(cx).scope_key(),
        }
    }

    /// Whether its account is still the one in use.
    pub(super) fn in_use(&self, cx: &App) -> bool {
        !self.stores.accounts.read(cx).is_another(&self.account)
    }

    /// Answers no, unasked, once another account is in use.
    fn ask(&self, earlier: &EarlierMessages, window: &Window, cx: &mut App) -> Task<bool> {
        self.ask_closable(earlier, window, cx).0
    }

    fn ask_closable(
        &self,
        earlier: &EarlierMessages,
        window: &Window,
        cx: &mut App,
    ) -> (Task<bool>, SheetCloser) {
        if !self.in_use(cx) {
            return (Task::ready(false), SheetCloser::default());
        }
        let l10n = cx.l10n();
        let spec = SheetSpec::new(
            earlier.title(l10n),
            earlier.message(l10n),
            l10n.send(),
            l10n.cancel(),
        );
        ask_for_account_closable(&self.stores, window, spec, cx)
    }
}

/// The end of `sent`, the first send of `turn` in `store`'s chat: a refusal
/// that has to be asked about is, and stays the answer after a no. `again` once it goes
/// out another time.
pub async fn send_asking(
    asker: &Asker,
    store: Entity<ChatStore>,
    mut turn: SendTurn,
    pending: PendingMessage,
    sent: Task<Result<SendTurnAccepted, RpcError>>,
    again: impl Fn(&mut App),
    cx: &mut AsyncWindowContext,
) -> Result<SendTurnAccepted, RpcError> {
    let mut result = sent.await;
    while let Err(refused) = &result
        && let Some(earlier) = EarlierMessages::of(&refused.args)
        && let Ok(asked) = cx.update(|window, cx| asker.ask(&earlier, window, cx))
        && asked.await
    {
        turn.earlier_messages = Some(earlier.agreement);
        let sent = store.update(cx, |s, cx| s.send(turn.clone(), pending.clone(), cx));
        let _ = cx.update(|_, cx| again(cx));
        result = sent.await;
    }
    result
}

/// Asks before the answer `again` names is asked for again, where its question
/// has not been yet ([`ChatStoreEvent::AsksEarlier`]). The yes counts for the
/// account it named: the daemon asks anew in another. The question goes with its
/// chat, as when a link opens another one.
pub fn ask_to_run_again(
    asker: Asker,
    store: &Entity<ChatStore>,
    earlier: EarlierMessages,
    again: RunAgain,
    window: AnyWindowHandle,
    cx: &mut App,
) {
    let store = store.downgrade();
    cx.spawn(async move |cx| {
        let up = window.update(cx, |_, window, cx| {
            let chat = store.upgrade()?;
            let (asked, closer) = asker.ask_closable(&earlier, window, cx);
            let gone = cx.observe_release(&chat, move |_, cx| closer.close(cx));
            Some((asked, gone))
        });
        if let Ok(Some((asked, _gone))) = up
            && asked.await
        {
            let _ = store.update(cx, |s, cx| s.run_again(again, Some(earlier.agreement), cx));
        }
    })
    .detach();
}

impl ChatPane {
    /// Send, or Try Again after a refusal, on the card of waiting messages.
    pub fn retry_queue(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(chat) = &self.chat {
            let asker = Asker::new(&self.stores, cx);
            Self::retry_queue_of(asker, chat.store.clone(), None, window, cx);
        }
    }

    /// Lets the waiting messages of `store`'s chat go, whichever chat shows by
    /// now; with `draft_id`, Stop & Send of that one goes on.
    pub(super) fn retry_queue_of(
        asker: Asker,
        store: Entity<ChatStore>,
        draft_id: Option<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let mut sent = store.update(cx, |s, cx| s.queue_retry(None, draft_id.clone(), cx));
        cx.spawn_in(window, async move |_, cx| {
            while let Some(earlier) = sent.await
                && let Ok(asked) = cx.update(|window, cx| asker.ask(&earlier, window, cx))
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
        let asker = Asker::new(&self.stores, cx);
        let calls = self.stores.call.clone();
        let window = self.window;
        let mut started = calls.update(cx, |c, cx| c.begin(call.clone(), cx));
        cx.spawn(async move |_, cx| {
            while let Some(earlier) = started.await
                && let Ok(asked) =
                    window.update(cx, |_, window, cx| asker.ask(&earlier, window, cx))
                && asked.await
            {
                call.earlier_messages = Some(earlier.agreement);
                started = calls.update(cx, |c, cx| c.begin(call.clone(), cx));
            }
        })
        .detach();
    }
}
