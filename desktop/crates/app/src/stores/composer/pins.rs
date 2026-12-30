//! Pinning a model: shown at once, over whatever list arrives until the server
//! has answered, and taken back when it refuses.

use std::collections::HashMap;

use conduit_protocol::{ModelList, ModelSummary, methods};
use gpui_kit::{AsyncApp, Context, WeakEntity};

use super::{ComposerEvent, ComposerStore};

/// The pins on their way, by model.
pub(super) type Pins = HashMap<String, Pin>;

/// The newest one's number and what it asks for; what the server last said, and
/// to which one; and how many are still to be answered.
pub(super) struct Pin {
    /// None once refused: what the server says is shown from then on.
    newest: Option<u64>,
    pinned: bool,
    confirmed: bool,
    taken: u64,
    out: usize,
}

/// Every row of `list` the picker can pin.
fn rows(list: &mut ModelList) -> impl Iterator<Item = &mut ModelSummary> {
    list.models.iter_mut().chain(&mut list.agents)
}

impl ComposerStore {
    /// Pins or unpins a model in the account's settings.
    pub fn set_pinned(&mut self, id: &str, pinned: bool, cx: &mut Context<Self>) {
        let query = self.list_query();
        let (scope, session) = (self.scope, self.session);
        let seq = self.next_list_seq();
        let confirmed = self.shows_pin(id).unwrap_or(!pinned);
        let pin = self.pins.entry(id.to_string()).or_insert(Pin {
            newest: None,
            pinned,
            confirmed,
            taken: 0,
            out: 0,
        });
        (pin.newest, pin.pinned) = (Some(seq), pinned);
        pin.out += 1;
        // Shown at once; the daemon's answer replaces it.
        self.show_pin(id, pinned);
        cx.notify();
        let call = self
            .rpc
            .call::<methods::ModelsSetPinned>(&conduit_protocol::SetModelPinned {
                id: id.to_string(),
                pinned,
                chat_id: self.chat_id(),
            });
        let id = id.to_string();
        // Its own task: no read of the list, nor another pin, replaces it.
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            // The sidebar lists the pinned models, and a pin publishes no
            // `models.changed`: it reads them again, whatever this composer
            // shows by now.
            cx.update(|cx| {
                if let Some(list) = cx
                    .try_global::<crate::AppState>()
                    .map(|a| a.stores.chat_list.clone())
                {
                    list.update(cx, |c, cx| c.refresh_pinned_models(cx));
                }
            });
            let _ = this.update(cx, |s, cx| {
                // Another account's or daemon session's: listed anew since.
                if s.scope != scope || s.session != session {
                    return;
                }
                let newest = s.pins.get(&id).is_some_and(|pin| pin.newest == Some(seq));
                if newest && result.is_err() {
                    cx.emit(ComposerEvent::PinNotSaved);
                }
                s.pin_answered(&id, seq, pinned, result.is_ok());
                cx.notify();
                match result {
                    // The pin answers with the chat's list: shown while that
                    // chat is (when newer than the list shown), read again
                    // otherwise. A temporary chat's is read again too: the
                    // pin's answer is New Chat's. So is one asked for since,
                    // whose answer can be from before the pin.
                    Ok(list)
                        if s.list_query() == query && !query.temporary && s.list_seq == seq =>
                    {
                        if s.newer_answer(&query, (session, list.revision, seq)) {
                            s.set_models(list, query, seq, cx);
                            // It can show a pick whose own answer it
                            // overtook, which then never asks for options.
                            if !s.options_answered() {
                                s.refresh_options(cx);
                            }
                        }
                    }
                    Ok(_) => s.refresh_models(cx),
                    Err(e) => {
                        log::warn!("models.setPinned: {e}");
                        s.refresh_models(cx);
                    }
                }
            });
        })
        .detach();
    }

    /// Pin `seq` of model `id` is answered: the newest one is shown, or once
    /// that is refused what the server took last, whichever answer came first.
    fn pin_answered(&mut self, id: &str, seq: u64, pinned: bool, taken: bool) {
        let Some(pin) = self.pins.get_mut(id) else {
            return;
        };
        pin.out -= 1;
        if taken && seq > pin.taken {
            (pin.taken, pin.confirmed) = (seq, pinned);
        } else if !taken && pin.newest == Some(seq) {
            pin.newest = None;
        }
        if pin.newest.is_none() {
            pin.pinned = pin.confirmed;
        }
        let (shown, last) = (pin.pinned, pin.out == 0);
        if last {
            self.pins.remove(id);
        }
        self.show_pin(id, shown);
    }

    /// A list can be older than the pins on their way, which stay shown.
    pub(super) fn lay_pins_over(&mut self, list: &mut ModelList) {
        for m in rows(list) {
            if let Some(pin) = self.pins.get_mut(&m.id) {
                pin.confirmed = m.pinned;
                match pin.newest {
                    Some(_) => m.pinned = pin.pinned,
                    None => pin.pinned = m.pinned,
                }
            }
        }
    }

    /// Whether model `id` is shown pinned, where it is shown.
    fn shows_pin(&self, id: &str) -> Option<bool> {
        let kept = self.picker_list.as_ref().map(|k| &k.list);
        let mut lists = self.models.iter().chain(kept);
        lists.find_map(|list| Some(super::find_model(list, id)?.pinned))
    }

    /// Shows the pin of model `id` in the list, and on the row the open picker
    /// keeps where the list has it no more.
    fn show_pin(&mut self, id: &str, pinned: bool) {
        let kept = self.picker_list.as_mut().map(|k| &mut k.list);
        for list in self.models.as_mut().into_iter().chain(kept) {
            if let Some(m) = rows(list).find(|m| m.id == id) {
                m.pinned = pinned;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use gpui_kit::TestAppContext;

    use super::super::tests::{model, store};
    use super::super::{DraftKey, find_model};
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    fn refused() -> conduit_daemon::RpcError {
        conduit_daemon::protocol::error("transport.disconnected", "dropped")
    }

    fn is_pinned(s: &ComposerStore, id: &str) -> bool {
        find_model(s.picker_list().unwrap(), id).unwrap().pinned
    }

    /// A row the open picker keeps though its model is gone: a pin the server
    /// refuses goes from it again, also when the list is read in between.
    #[gpui_kit::test]
    fn a_refused_pin_goes_from_a_kept_row(cx: &mut TestAppContext) {
        for read_between in [false, true] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::ModelsList>(ModelList {
                models: vec![model("a", "Alder")],
                selected_id: Some("a".into()),
                ..Default::default()
            });
            daemon.once::<methods::ModelsList>(Ok(ModelList {
                models: vec![model("a", "Alder"), model("b", "Birch")],
                selected_id: Some("a".into()),
                ..Default::default()
            }));
            daemon.on::<methods::ModelsSetPinned>(|_| Err(refused()));
            let store = store(&daemon, Arc::default(), cx);
            let told = std::rc::Rc::new(std::cell::Cell::new(0));
            let count = told.clone();
            let _told = cx.update(|cx| {
                cx.subscribe(&store, move |_, event, _| {
                    if matches!(event, ComposerEvent::PinNotSaved) {
                        count.set(count.get() + 1);
                    }
                })
            });
            store.update(cx, |s, cx| s.refresh_models(cx));
            cx.run_until_parked();
            store.update(cx, |s, cx| s.picker_opened(cx));
            cx.run_until_parked();
            let answer = daemon.hold_one::<methods::ModelsSetPinned>(0);
            store.update(cx, |s, cx| {
                s.set_pinned("b", true, cx);
                assert!(is_pinned(s, "b"));
                if read_between {
                    s.refresh_models(cx);
                }
            });
            cx.run_until_parked();
            store.read_with(cx, |s, _| assert!(is_pinned(s, "b")));
            answer.release();
            cx.run_until_parked();
            store.read_with(cx, |s, _| assert!(!is_pinned(s, "b"), "{read_between}"));
            assert_eq!(told.get(), 1);
        }
    }

    /// Two pins at once: what answers the first, a refusal or a list from
    /// before the second, leaves the second be.
    #[gpui_kit::test]
    fn each_pin_has_its_own_answer(cx: &mut TestAppContext) {
        let list = |pinned: [bool; 2]| {
            let mut models = vec![model("a", "Alder"), model("b", "Birch")];
            (models[0].pinned, models[1].pinned) = (pinned[0], pinned[1]);
            ModelList {
                models,
                selected_id: Some("a".into()),
                ..Default::default()
            }
        };
        for taken in [false, true] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::ModelsList>(list([false, false]));
            let store = store(&daemon, Arc::default(), cx);
            store.update(cx, |s, cx| s.refresh_models(cx));
            cx.run_until_parked();
            // Read again after the first answer, with only that one in it.
            daemon.returns::<methods::ModelsList>(list([taken, false]));
            daemon.once::<methods::ModelsSetPinned>(if taken {
                Ok(list([true, false]))
            } else {
                Err(refused())
            });
            daemon.returns::<methods::ModelsSetPinned>(list([taken, true]));
            let second = daemon.hold_one::<methods::ModelsSetPinned>(1);
            store.update(cx, |s, cx| {
                s.set_pinned("a", true, cx);
                s.set_pinned("b", true, cx);
            });
            cx.run_until_parked();
            store.read_with(cx, |s, _| {
                assert_eq!(is_pinned(s, "a"), taken);
                assert!(is_pinned(s, "b"), "the other pin went with it");
            });
            daemon.returns::<methods::ModelsList>(list([taken, true]));
            // Read before the second was taken, and answered after it.
            daemon.once::<methods::ModelsList>(Ok(list([taken, false])));
            let read = daemon.hold_one::<methods::ModelsList>(0);
            store.update(cx, |s, cx| s.refresh_models(cx));
            cx.run_until_parked();
            second.release();
            cx.run_until_parked();
            read.release();
            cx.run_until_parked();
            store.read_with(cx, |s, _| {
                assert_eq!((is_pinned(s, "a"), is_pinned(s, "b")), (taken, true));
            });
        }
    }

    /// A model pinned and unpinned again while neither is answered, on a row
    /// whose model is gone: it ends as the server last had it.
    #[gpui_kit::test]
    fn a_refusal_goes_back_to_what_the_server_said(cx: &mut TestAppContext) {
        let gone = || ModelList {
            models: vec![model("a", "Alder")],
            selected_id: Some("a".into()),
            ..Default::default()
        };
        for first_taken in [false, true] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::ModelsList>(gone());
            daemon.once::<methods::ModelsList>(Ok(ModelList {
                models: vec![model("a", "Alder"), model("b", "Birch")],
                ..gone()
            }));
            let store = store(&daemon, Arc::default(), cx);
            store.update(cx, |s, cx| s.refresh_models(cx));
            cx.run_until_parked();
            store.update(cx, |s, cx| s.picker_opened(cx));
            cx.run_until_parked();
            daemon.on::<methods::ModelsSetPinned>(|_| Err(refused()));
            if first_taken {
                daemon.once::<methods::ModelsSetPinned>(Ok(gone()));
            }
            store.update(cx, |s, cx| {
                s.set_pinned("b", true, cx);
                s.set_pinned("b", false, cx);
            });
            cx.run_until_parked();
            store.read_with(cx, |s, _| assert_eq!(is_pinned(s, "b"), first_taken));
        }
    }

    /// The newest pin is refused before the older one is taken: the row ends as
    /// the server has it, a coding agent's as well as a model's.
    #[gpui_kit::test]
    fn an_older_pin_taken_after_the_newest_was_refused_counts(cx: &mut TestAppContext) {
        let list = |rows: Vec<ModelSummary>, agents: Vec<ModelSummary>| ModelList {
            models: rows,
            agents,
            selected_id: Some("a".into()),
            ..Default::default()
        };
        for agent in [false, true] {
            let daemon = FakeDaemon::new();
            let a = || vec![model("a", "Alder")];
            daemon.returns::<methods::ModelsList>(list(a(), vec![]));
            daemon.once::<methods::ModelsList>(Ok(if agent {
                list(a(), vec![model("b", "Birch")])
            } else {
                list(vec![model("a", "Alder"), model("b", "Birch")], vec![])
            }));
            daemon.returns::<methods::DraftsGet>(conduit_protocol::Draft::default());
            let store = store(&daemon, Arc::default(), cx);
            // A saved chat: a temporary one offers no coding agent.
            let chat = DraftKey {
                chat_id: Some("c1".into()),
                folder_id: None,
            };
            store.update(cx, |s, cx| s.switch_draft(Some(chat), "", cx));
            cx.run_until_parked();
            store.update(cx, |s, cx| s.picker_opened(cx));
            cx.run_until_parked();
            daemon.on::<methods::ModelsSetPinned>(|_| Err(refused()));
            daemon.once::<methods::ModelsSetPinned>(Ok(list(a(), vec![])));
            let older = daemon.hold_one::<methods::ModelsSetPinned>(0);
            store.update(cx, |s, cx| {
                s.set_pinned("b", true, cx);
                assert!(is_pinned(s, "b"), "not shown at once");
                s.set_pinned("b", false, cx);
            });
            cx.run_until_parked();
            store.read_with(cx, |s, _| assert!(!is_pinned(s, "b")));
            older.release();
            cx.run_until_parked();
            store.read_with(cx, |s, _| assert!(is_pinned(s, "b"), "{agent}"));
        }
    }
}
