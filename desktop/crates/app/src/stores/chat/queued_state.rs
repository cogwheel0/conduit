//! What an answer that waits to go out waits for.

use conduit_protocol::{ChatMessageDto, MessageBlockKind, QueuedCompletionDto};

use super::ChatStore;

/// What an answer waiting to go out waits for, as its banner says.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum QueuedState {
    /// The server can't be reached: it goes once it can.
    Offline,
    /// Its turn behind the replies before it.
    Pending,
    /// Its last try failed as the account's settings could not be read; the
    /// next follows.
    SettingsUnread,
    /// Its server takes messages at its `https` address only, and is saved
    /// with `http`.
    HttpsOnly,
    /// The proxy in front of its server asks for its sign-in: that in place of
    /// Retry, and it goes by itself then.
    ProxySignIn,
    /// Waiting, offline or not, for its server, set to always use Tailscale
    /// while Tailscale can't reach it; or because the saved servers couldn't
    /// be read.
    Always {
        offline: bool,
        reason: crate::views::words::AlwaysReason,
    },
    /// Sending it failed: Retry or Remove. `settings_unread`: the account's
    /// settings, which hold a tool server or terminal picked for it, could
    /// not be read. `not_allowed`: the account may not do this on its server.
    Failed {
        settings_unread: bool,
        not_allowed: bool,
    },
    /// Sending it failed because the message it follows is gone from the
    /// server: sent again it fails again, so only Remove.
    ParentGone,
}

impl ChatStore {
    /// Whether an answer that waited to go out is here now: its server can be
    /// reached, also after a time away that nothing else noticed. Once for each.
    pub(super) fn waited_got_through(&mut self) -> bool {
        let messages = self.detail.iter().flat_map(|d| &d.messages);
        let mut through = false;
        for m in messages.filter(|m| m.role == "assistant") {
            if m.queued.is_some() {
                self.waited.insert(m.id.clone());
            } else if answered(m) {
                through |= self.waited.remove(&m.id);
            }
        }
        through
    }
}

/// Whether `m` holds something of an answer, which may be a file or a tool's
/// work alone. An error can stand there though nothing was reached.
fn answered(m: &ChatMessageDto) -> bool {
    !m.content.trim().is_empty()
        || !m.files.is_empty()
        || (m.blocks.iter()).any(|b| b.kind != MessageBlockKind::Error)
}

impl QueuedState {
    pub fn of(queued: &QueuedCompletionDto) -> Self {
        if queued.failed && queued.parent_gone {
            Self::ParentGone
        } else if queued.failed {
            Self::Failed {
                settings_unread: queued.error_type.as_deref() == Some("settingsUnread"),
                not_allowed: queued.error_type.as_deref() == Some("notAllowed"),
            }
        } else if let Some(reason) = &queued.always_refused {
            Self::Always {
                offline: queued.offline,
                reason: crate::views::words::AlwaysReason::of(Some(reason)),
            }
        } else if queued.error_type.as_deref() == Some("proxySignIn") {
            Self::ProxySignIn
        } else if queued.offline {
            Self::Offline
        } else if queued.error_type.as_deref() == Some("httpsOnly") {
            Self::HttpsOnly
        } else if queued.error_type.as_deref() == Some("settingsUnread") {
            Self::SettingsUnread
        } else {
            Self::Pending
        }
    }
}
