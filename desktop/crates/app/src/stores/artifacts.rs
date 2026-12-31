//! The artifacts the account's Open WebUI server keeps (`artifacts.*`), as the
//! Artifacts page shows them. The daemon holds the list (core's
//! `SavedArtifacts`): this keeps its last answer. It lists when the page is
//! shown, from the server again after the first time, and after a reconnect.
//! Everything goes when the account changes.

use conduit_protocol::{ArtifactList, ArtifactListQuery, ArtifactRef, RpcError, methods};
use gpui_kit::{App, AsyncApp, Context, Task, WeakEntity};

use super::Stores;
use super::connection::ConnectionEvent;
use super::rpc::Rpc;

/// Whose artifacts the list shows: the wire's `shown`, in the page's order.
pub const SHOWN: [&str; 3] = ["all", "mine", "shared"];

pub struct SavedArtifactsStore {
    rpc: Rpc,
    pub list: Option<ArtifactList>,
    /// The first page of what was asked for is on its way.
    pub loading: bool,
    pub loading_more: bool,
    /// The last call itself was refused.
    pub failed: bool,
    /// How often the server gave a list.
    pub reads: u64,
    /// The search and the choice last asked for, shown while their list loads.
    pub query: String,
    pub shown: String,
    /// The page was shown.
    wanted: bool,
    /// Moves on with each call, and with the account: an older answer is
    /// dropped.
    asked: u64,
    _call: Option<Task<()>>,
}

impl SavedArtifactsStore {
    pub fn new(rpc: Rpc) -> Self {
        Self {
            rpc,
            list: None,
            loading: false,
            loading_more: false,
            failed: false,
            reads: 0,
            query: String::new(),
            shown: SHOWN[0].into(),
            wanted: false,
            asked: 0,
            _call: None,
        }
    }

    /// The page is showing.
    pub fn show(&mut self, cx: &mut Context<Self>) {
        self.wanted = true;
        self.refresh(cx);
    }

    pub fn refresh(&mut self, cx: &mut Context<Self>) {
        let refresh = self.list.is_some() || self.failed;
        self.ask(
            ArtifactListQuery {
                refresh,
                ..Default::default()
            },
            cx,
        );
    }

    /// The list as the daemon has it: one of them turned out to be gone.
    pub fn read_again(&mut self, cx: &mut Context<Self>) {
        if self.wanted && !self.loading {
            self.ask(ArtifactListQuery::default(), cx);
        }
    }

    /// Lists those with the words of `query` in their titles.
    pub fn search(&mut self, query: &str, cx: &mut Context<Self>) {
        let query = query.trim();
        if query != self.query {
            self.list_for(query.to_string(), self.shown.clone(), cx);
        }
    }

    /// Lists one of [`SHOWN`].
    pub fn choose(&mut self, shown: &str, cx: &mut Context<Self>) {
        if shown != self.shown {
            self.list_for(self.query.clone(), shown.to_string(), cx);
        }
    }

    pub fn show_all(&mut self, cx: &mut Context<Self>) {
        self.list_for(String::new(), SHOWN[0].into(), cx);
    }

    fn list_for(&mut self, query: String, shown: String, cx: &mut Context<Self>) {
        self.query = query;
        self.shown = shown;
        self.ask(
            ArtifactListQuery {
                query: Some(self.query.clone()),
                shown: Some(self.shown.clone()),
                ..Default::default()
            },
            cx,
        );
    }

    /// The next page, once.
    pub fn load_more(&mut self, cx: &mut Context<Self>) {
        let more = self.list.as_ref().is_some_and(|l| l.has_more);
        if !more || self.loading || self.loading_more {
            return;
        }
        self.ask(
            ArtifactListQuery {
                more: true,
                ..Default::default()
            },
            cx,
        );
    }

    fn ask(&mut self, query: ArtifactListQuery, cx: &mut Context<Self>) {
        self.asked += 1;
        let asked = self.asked;
        self.loading = !query.more;
        self.loading_more = query.more;
        cx.notify();
        let call = self.rpc.call::<methods::ArtifactsList>(&query);
        self._call = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let answer = call.await;
                this.update(cx, |s, cx| s.answered(asked, answer, cx)).ok();
            }),
        );
    }

    fn answered(
        &mut self,
        asked: u64,
        answer: Result<ArtifactList, RpcError>,
        cx: &mut Context<Self>,
    ) {
        if asked != self.asked {
            return;
        }
        self.loading = false;
        self.loading_more = false;
        self.failed = answer.is_err();
        match answer {
            Ok(list) => {
                self.reads += u64::from(list.failure.is_none());
                self.list = Some(list);
            }
            Err(e) => log::warn!("artifacts.list: {}", e.code.as_str()),
        }
        cx.notify();
    }

    /// Deletes the account's own `id`, for everybody it is shared with; the
    /// list comes back without it. An error says why it wasn't, or that it
    /// isn't known.
    pub fn delete(&mut self, id: &str, cx: &mut Context<Self>) -> Task<Result<(), RpcError>> {
        let call = self
            .rpc
            .call::<methods::ArtifactsDelete>(&ArtifactRef { id: id.into() });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let list = call.await?;
            this.update(cx, |s, cx| {
                // Newer than what a call on its way brings, which began before.
                s.asked += 1;
                s.answered(s.asked, Ok(list), cx);
            })
            .ok();
            Ok(())
        })
    }

    /// Another account (or none): everything goes, and a page still showing
    /// lists the new one's.
    pub fn reset(&mut self, cx: &mut Context<Self>) {
        *self = Self {
            wanted: self.wanted,
            asked: self.asked + 1,
            ..Self::new(self.rpc.clone())
        };
        cx.notify();
        if self.wanted {
            self.ask(ArtifactListQuery::default(), cx);
        }
    }
}

/// Follows the daemon and the account for `stores.artifacts`.
pub fn wire(stores: &Stores, cx: &mut App) {
    let s = stores.clone();
    cx.subscribe(&stores.connection, move |_, event, cx| {
        if let ConnectionEvent::Connected { .. } | ConnectionEvent::Gap = event {
            s.artifacts.update(cx, |a, cx| {
                if a.wanted {
                    a.refresh(cx);
                }
            });
        }
    })
    .detach();
    let mut last = None;
    let s = stores.clone();
    cx.observe(&stores.accounts, move |accounts, cx| {
        // A list being read again (a reconnect) names nobody.
        if accounts.read(cx).list.is_none() {
            return;
        }
        let account = accounts.read(cx).scope_key();
        if last.replace(account.clone()).is_some_and(|l| l != account) {
            s.artifacts.update(cx, |a, cx| a.reset(cx));
        }
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use gpui_kit::{AppContext as _, TestAppContext};
    use serde_json::json;

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    fn list(ids: &[&str], more: bool) -> serde_json::Value {
        let items: Vec<_> = ids
            .iter()
            .map(|id| json!({"id": id, "mine": true}))
            .collect();
        json!({"items": items, "total": 9, "hasMore": more})
    }

    fn ids(store: &gpui_kit::Entity<SavedArtifactsStore>, cx: &TestAppContext) -> Vec<String> {
        store.read_with(cx, |s, _| {
            let list = s.list.as_ref().unwrap();
            list.items.iter().map(|i| i.id.clone()).collect()
        })
    }

    #[gpui_kit::test]
    fn only_the_last_answer_counts_and_one_next_page_is_asked_for(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::ArtifactsList>(|asked| {
            Ok(match asked["query"].as_str() {
                Some("tide") => list(&["tide"], false),
                _ if asked["more"] == json!(true) => list(&["a", "b", "c"], false),
                _ => list(&["a", "b"], true),
            })
        });
        let store = cx.new(|_| SavedArtifactsStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.show(cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.load_more(cx);
            s.load_more(cx);
        });
        cx.run_until_parked();
        assert_eq!(ids(&store, cx), ["a", "b", "c"]);
        store.update(cx, |s, cx| s.load_more(cx));
        assert_eq!(daemon.calls::<methods::ArtifactsList>().len(), 2);

        // Typed while the list is read again: the late answer is dropped.
        let held = daemon.hold_one::<methods::ArtifactsList>(0);
        store.update(cx, |s, cx| {
            s.refresh(cx);
            s.search(" tide ", cx);
            // As it stands: not asked for again.
            s.search("tide", cx);
        });
        cx.run_until_parked();
        held.release();
        cx.run_until_parked();
        assert_eq!(ids(&store, cx), ["tide"]);
        let calls = daemon.calls::<methods::ArtifactsList>();
        assert_eq!(calls.len(), 4);
        assert_eq!(
            (&calls[3]["query"], &calls[3]["shown"]),
            (&json!("tide"), &json!("all"))
        );
    }

    #[gpui_kit::test]
    fn a_deleted_one_stays_away_and_another_account_starts_anew(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::ArtifactsList>(|_| Ok(list(&["a", "b"], false)));
        daemon.on::<methods::ArtifactsDelete>(|_| Ok(list(&["b"], false)));
        let store = cx.new(|_| SavedArtifactsStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.show(cx));
        cx.run_until_parked();
        let held = daemon.hold_one::<methods::ArtifactsList>(0);
        store.update(cx, |s, cx| s.refresh(cx));
        let deleted = store.update(cx, |s, cx| s.delete("a", cx));
        cx.run_until_parked();
        held.release();
        cx.run_until_parked();
        assert!(cx.foreground_executor().block_test(deleted).is_ok());
        assert_eq!(ids(&store, cx), ["b"]);
        store.read_with(cx, |s, _| assert!(!s.loading));

        let held = daemon.hold::<methods::ArtifactsList>();
        store.update(cx, |s, cx| {
            s.search("tide", cx);
            s.reset(cx);
            assert!(s.list.is_none() && s.query.is_empty() && s.loading);
        });
        held.release();
        cx.run_until_parked();
        let last = daemon.calls::<methods::ArtifactsList>().pop().unwrap();
        assert!(last["query"].is_null(), "the last account's search: {last}");
    }
}
