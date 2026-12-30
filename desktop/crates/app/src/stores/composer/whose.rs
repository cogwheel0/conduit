//! Whose stored drafts an account has (`Draft.kept_in`), over every window: after a
//! sign-in there is another one, whose message box knows nothing of those before.

use std::collections::HashMap;

use gpui_kit::App;

use super::*;

/// The stored drafts each account had as one was last read.
#[derive(Default)]
pub struct DraftsRead {
    of: HashMap<String, String>,
    /// How often an account turned out to have others than before.
    others: u64,
}

impl gpui_kit::Global for DraftsRead {}

impl DraftsRead {
    pub fn others(cx: &App) -> u64 {
        cx.try_global::<Self>().map_or(0, |read| read.others)
    }

    /// A draft of `account` was read, one of those `now`.
    pub(super) fn say(account: &str, now: &str, cx: &mut App) {
        let read = cx.default_global::<Self>();
        let before = read.of.insert(account.into(), now.into());
        read.others += u64::from(before.is_some_and(|before| before != now));
    }

    /// Somebody signed in to `account`: asks which drafts it has, as there may be no window
    /// that reads one. Not where none was read before: nothing is told by it then.
    pub fn ask(account: String, rpc: Rpc, cx: &App) -> Option<Task<()>> {
        cx.try_global::<Self>()?.of.get(&account)?;
        Some(cx.spawn(async move |cx: &mut AsyncApp| {
            for wait in std::iter::once(Duration::ZERO).chain(owed::waits()) {
                cx.background_executor().timer(wait).await;
                let call = rpc.call::<methods::DraftsGet>(&DraftRef {
                    chat_id: None,
                    folder_id: None,
                });
                if let Ok(Some(now)) = call.await.map(|draft| draft.kept_in) {
                    cx.update(|cx| Self::say(&account, &now, cx));
                    return;
                }
            }
        }))
    }
}

impl ComposerStore {
    pub(super) fn drafts_were_read(&self, now: &str, cx: &mut Context<Self>) {
        if let Some(account) = &self.accounts.in_charge {
            DraftsRead::say(account, now, cx);
        }
    }
}
