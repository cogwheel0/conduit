//! Open Chat's list.

use conduit_protocol::{IntentChat, IntentChatsQuery, methods};
use gpui_kit::AsyncApp;

use super::{ChatOut, Failure};
use crate::AppState;
use crate::l10n::{ActiveL10n as _, L10n};

/// How many chats the list offers at once.
const CHAT_LIMIT: i64 = 20;

/// The list, by id, search or recency.
pub(super) async fn chats(
    ids: Vec<String>,
    query: Option<String>,
    cx: &mut AsyncApp,
) -> Result<Vec<ChatOut>, Failure> {
    let rpc = cx.update(|cx| cx.global::<AppState>().connection.read(cx).rpc());
    let query = IntentChatsQuery {
        ids,
        query: query.filter(|q| !q.trim().is_empty()),
        limit: CHAT_LIMIT,
    };
    let found = rpc
        .call::<methods::IntentsChats>(&query)
        .await
        .map_err(|e| {
            log::warn!("intents.chats: {e}");
            Failure::from_rpc(&e)
        })?;
    let l10n = cx.update(|cx| cx.l10n().clone());
    Ok(offered(found.chats, &l10n))
}

/// The chats as the list names them: one without a name is New Chat, as in
/// the sidebar.
fn offered(chats: Vec<IntentChat>, l10n: &L10n) -> Vec<ChatOut> {
    chats
        .into_iter()
        .map(|c| ChatOut {
            id: c.id,
            title: if c.title.trim().is_empty() {
                l10n.new_chat()
            } else {
                c.title
            },
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_chat_without_a_name_is_new_chat_in_the_apps_language() {
        let chat = |id: &str, title: &str| IntentChat {
            id: id.into(),
            title: title.into(),
            updated_at_ms: 0,
            pinned: false,
        };
        let named: Vec<_> = offered(vec![chat("a", ""), chat("b", "Gezeiten")], &L10n::new("de"))
            .into_iter()
            .map(|c| c.title)
            .collect();
        assert_eq!(named, ["Neuer Chat", "Gezeiten"]);
    }
}
