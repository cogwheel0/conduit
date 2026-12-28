//! What an account's empty chat list says.

use conduit_protocol::SyncState;

use crate::views::sidebar_model::Hint;

/// "No conversations yet" is only true once a sync has finished, or when
/// there is no server to sync with (direct or Hermes only).
pub fn hint(sync: Option<&SyncState>, has_account: bool) -> Hint {
    match sync {
        Some(s) if has_account && !s.ever_completed => {
            if s.running || s.last_error.is_none() {
                Hint::Syncing
            } else {
                Hint::ListFailed
            }
        }
        _ => Hint::NoChats,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_empty_list_is_syncing_only_until_its_first_sync_has_failed() {
        for (running, failed, ever_completed, says) in [
            (true, false, false, Hint::Syncing),
            (true, true, false, Hint::Syncing),
            (false, false, false, Hint::Syncing),
            (false, true, false, Hint::ListFailed),
            (false, true, true, Hint::NoChats),
        ] {
            let sync = SyncState {
                running,
                progress: None,
                ever_completed,
                last_error: failed.then(|| "net.connectionFailed".into()),
                online: true,
            };
            assert_eq!(hint(Some(&sync), true), says);
            assert_eq!(hint(Some(&sync), false), Hint::NoChats);
        }
    }
}
