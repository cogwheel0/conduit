//! What a window subscribes: the union of every follower's events and
//! scopes, with the events every window takes.

use std::collections::{BTreeMap, BTreeSet};

use conduit_protocol::EventSubscription;

use super::{ConnectionStore, WINDOW_EVENTS};

impl ConnectionStore {
    /// Registers what `key` wants delivered; the union of every key's events
    /// and scopes is subscribed (now, and after each reconnect). A follower
    /// leaves by subscribing its key to nothing, which removes the key.
    pub fn subscribe(&mut self, key: &'static str, events: &[&'static str], scopes: Vec<String>) {
        if events.is_empty() && scopes.is_empty() {
            self.subscriptions.remove(key);
        } else {
            // A key is one follower's: it may change its scopes, but another
            // follower's events under the same key would replace these (the
            // union is built from one entry per key).
            debug_assert!(
                self.subscriptions
                    .get(key)
                    .is_none_or(|(held, _)| held.as_slice() == events),
                "two followers share the event subscription key {key:?}"
            );
            self.subscriptions.insert(key, (events.to_vec(), scopes));
        }
        let all = union(&self.subscriptions);
        let names: Vec<&str> = all.events.iter().map(String::as_str).collect();
        self.client.subscribe(&names, &all.scopes);
    }

    /// Whether the daemon sends this window `event`.
    #[cfg(test)]
    pub fn follows(&self, event: &str) -> bool {
        union(&self.subscriptions).events.iter().any(|e| e == event)
    }
}

/// The union of `followers`' events and scopes, and [`WINDOW_EVENTS`].
fn union(
    followers: &BTreeMap<&'static str, (Vec<&'static str>, Vec<String>)>,
) -> EventSubscription {
    let mut names: BTreeSet<&'static str> = WINDOW_EVENTS.iter().copied().collect();
    let mut scopes: BTreeSet<String> = BTreeSet::new();
    for (events, held) in followers.values() {
        names.extend(events.iter().copied());
        scopes.extend(held.iter().cloned());
    }
    EventSubscription {
        events: names.into_iter().map(String::from).collect(),
        scopes: scopes.into_iter().collect(),
    }
}
