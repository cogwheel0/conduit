//! What a sidebar search shows: the account's chats and the Hermes sessions
//! found, put together from the parts that have answered.

use std::collections::HashMap;

use conduit_daemon::RpcError;
use conduit_protocol::{ChatSearchHit, ChatSearchResults, HermesSessionSearchResults};

use super::ChatListStore;

/// What a search shows of the parts that have answered: the account's
/// hits, then the Hermes sessions found, as chats to open
/// (`local:hermes_<session>`). Nothing until the account has answered;
/// with its search failed, the sessions found still show.
pub(super) fn merged_search(
    account: &Option<Result<ChatSearchResults, RpcError>>,
    hermes: &Option<Result<HermesSessionSearchResults, RpcError>>,
) -> Option<Result<ChatSearchResults, RpcError>> {
    let hits: Vec<ChatSearchHit> = match hermes {
        Some(Ok(found)) if found.offered => hermes_hits(found),
        _ => vec![],
    };
    match account.as_ref()? {
        Ok(results) => {
            let mut results = results.clone();
            results.hits.extend(hits);
            Some(Ok(results))
        }
        Err(_) if !hits.is_empty() => Some(Ok(ChatSearchResults {
            hits,
            complete: false,
        })),
        Err(_) if hermes.is_none() => None,
        Err(e) => Some(Err(e.clone())),
    }
}

/// The Hermes sessions found, as chats to open (`local:hermes_<session>`).
fn hermes_hits(found: &HermesSessionSearchResults) -> Vec<ChatSearchHit> {
    found
        .hits
        .iter()
        .map(|hit| ChatSearchHit {
            deletable: true,
            chat_id: hit.chat_id.clone(),
            title: hit.title.clone(),
            snippet: hit.snippet.clone(),
            updated_at_ms: hit.updated_at_ms.unwrap_or(0),
            summary: None,
        })
        .collect()
}

/// One history's own part of a search, with Hermes beside the account
/// ([`ChatListStore::side_search`]): each side says what is true of its
/// own search, whatever the other's did.
#[derive(Clone, Debug, PartialEq)]
pub enum SideSearch {
    /// Its part has not answered yet.
    Waiting,
    /// Its part failed (for Hermes: also no search offered).
    Failed,
    /// Its hits; `complete` is false while the account's index is still
    /// being built (Hermes's answer is whole).
    Found {
        hits: Vec<ChatSearchHit>,
        complete: bool,
    },
}

/// The connection each session found was read from, by chat id.
pub(super) fn connections_of(
    hermes: &Option<Result<HermesSessionSearchResults, RpcError>>,
) -> HashMap<String, String> {
    let hits = hermes.iter().flatten().flat_map(|found| &found.hits);
    hits.filter_map(|hit| Some((hit.chat_id.clone(), hit.connection.clone()?)))
        .collect()
}

impl ChatListStore {
    /// The search's part for one history (`hermes`: Hermes's sessions,
    /// else the account's chats), as that part answered.
    pub fn side_search(&self, hermes: bool) -> SideSearch {
        if hermes {
            match &self.search_hermes {
                None => SideSearch::Waiting,
                Some(Ok(found)) if found.offered => SideSearch::Found {
                    hits: hermes_hits(found),
                    complete: true,
                },
                Some(_) => SideSearch::Failed,
            }
        } else {
            match &self.search_account {
                None => SideSearch::Waiting,
                Some(Ok(results)) => SideSearch::Found {
                    hits: results.hits.clone(),
                    complete: results.complete,
                },
                Some(Err(_)) => SideSearch::Failed,
            }
        }
    }

    /// The connection the shown Hermes hit `chat_id` was read from.
    pub fn hit_connection(&self, chat_id: &str) -> Option<String> {
        if let Some(Ok(found)) = &self.search_hermes
            && let Some(hit) = found.hits.iter().find(|hit| hit.chat_id == chat_id)
        {
            return hit.connection.clone();
        }
        let shown = self.results.as_ref()?;
        let up = shown.hits.iter().any(|hit| hit.chat_id == chat_id);
        self.hit_connections.get(chat_id).filter(|_| up).cloned()
    }
}
