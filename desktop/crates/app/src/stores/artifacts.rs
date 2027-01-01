//! The artifacts the account's Open WebUI server keeps (`artifacts.*`), as the
//! Artifacts page shows them. The daemon holds the list (core's
//! `SavedArtifacts`): this keeps its last answer. It lists when the page is
//! shown, from the server again after the first time, and after a reconnect.
//! Everything goes when the account changes.

use conduit_protocol::{
    ArtifactList, ArtifactListQuery, ArtifactRef, RpcError, SavedArtifactDto, methods,
};
use gpui_kit::{App, AsyncApp, Context, Task, WeakEntity};

use super::Stores;
use super::connection::ConnectionEvent;
use super::leaving::Leaving;
use super::rpc::Rpc;

/// Whose artifacts the list shows: the wire's `shown`, in the page's order.
pub const SHOWN: [&str; 3] = ["all", "mine", "shared"];

pub struct SavedArtifactsStore {
    rpc: Rpc,
    pub list: Option<ArtifactList>,
    /// Those deleted here that the daemon has not answered for.
    leaving: Leaving<SavedArtifactDto>,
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
            leaving: Leaving::default(),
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
            Ok(mut list) => {
                self.reads += u64::from(list.failure.is_none());
                list.total -= self.leaving.hide(&mut list.items, |a| &a.id) as i64;
                self.list = Some(list);
            }
            Err(e) => log::warn!("artifacts.list: {}", e.code.as_str()),
        }
        cx.notify();
    }

    /// Deletes the account's own `id`, for everybody it is shared with. It
    /// leaves the list at once, and is back in its place with an error, which
    /// says why it wasn't deleted, or that it isn't known.
    pub fn delete(&mut self, id: &str, cx: &mut Context<Self>) -> Task<Result<(), RpcError>> {
        let call = self
            .rpc
            .call::<methods::ArtifactsDelete>(&ArtifactRef { id: id.into() });
        self.leaving.leave(id);
        if let Some(list) = &mut self.list {
            list.total -= self.leaving.hide(&mut list.items, |a| &a.id) as i64;
        }
        cx.notify();
        let id = id.to_string();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let answer = call.await;
            this.update(cx, |s, cx| match answer {
                Ok(list) => {
                    // Nothing for the next account.
                    if s.leaving.gone(&id) {
                        // Newer than what a call on its way brings, which began before.
                        s.asked += 1;
                        s.answered(s.asked, Ok(list), cx);
                    }
                    Ok(())
                }
                Err(e) => {
                    if let Some(list) = &mut s.list
                        && s.leaving.back(&id, &mut list.items, |a| &a.id)
                    {
                        list.total += 1;
                    }
                    s.leaving.gone(&id);
                    cx.notify();
                    Err(e)
                }
            })
            .unwrap_or(Ok(()))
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

    /// Ordering: two are deleted, a list read meanwhile still has both, and the
    /// first is refused.
    #[gpui_kit::test]
    fn a_deleted_one_is_back_in_its_place_where_it_is_refused(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::ArtifactsList>(|_| Ok(list(&["a", "b", "c"], false)));
        daemon.once::<methods::ArtifactsDelete>(Err(conduit_daemon::protocol::error(
            "server.error",
            "no",
        )));
        let store = cx.new(|_| SavedArtifactsStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.show(cx));
        cx.run_until_parked();
        let held = daemon.hold::<methods::ArtifactsDelete>();
        let (a, _b) = store.update(cx, |s, cx| (s.delete("a", cx), s.delete("b", cx)));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        let total =
            |cx: &TestAppContext| store.read_with(cx, |s, _| s.list.as_ref().unwrap().total);
        assert_eq!((ids(&store, cx), total(cx)), (vec!["c".to_string()], 7));
        held.release_one();
        cx.run_until_parked();
        assert!(cx.foreground_executor().block_test(a).is_err());
        assert_eq!((ids(&store, cx).join(" "), total(cx)), ("a c".into(), 8));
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
        assert_eq!(ids(&store, cx), ["b"]);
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

        // A delete the last account asked for: its list is not shown to the next, whose
        // own is read on.
        daemon.on::<methods::ArtifactsList>(|_| Ok(list(&["next"], false)));
        for read_first in [false, true] {
            let delete = daemon.hold::<methods::ArtifactsDelete>();
            let deleted = store.update(cx, |s, cx| s.delete("a", cx));
            cx.run_until_parked();
            let read = daemon.hold::<methods::ArtifactsList>();
            store.update(cx, |s, cx| s.reset(cx));
            cx.run_until_parked();
            if read_first {
                read.release();
                cx.run_until_parked();
                delete.release();
            } else {
                delete.release();
                cx.run_until_parked();
                store.read_with(cx, |s, _| assert!(s.list.is_none() && s.loading));
                read.release();
            }
            cx.run_until_parked();
            assert!(cx.foreground_executor().block_test(deleted).is_ok());
            assert_eq!(ids(&store, cx), ["next"], "read first: {read_first}");
        }
    }
}
