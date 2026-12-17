//! What a window subscribes: the union of every follower's events and
//! scopes, with the events every window takes.

use std::collections::{BTreeMap, BTreeSet};

use conduit_protocol::EventSubscription;

use super::WINDOW_EVENTS;

/// The union of `followers`' events and scopes, and [`WINDOW_EVENTS`].
pub(super) fn union(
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
