//! Settings of the selected model that are on their way (its effort, Fast tier
//! or own controls), and the reads of what it offers beside them.

use super::ComposerStore;

/// Whose setting it is: the account, the daemon session, the draft and the
/// model it was asked for.
#[derive(Clone, Debug, PartialEq)]
pub(super) struct Asked {
    scope: u64,
    session: u64,
    /// None where the setting is the model's own, in whatever chat.
    round: Option<u64>,
    model_id: String,
}

/// The settings of one kind: a read under way beside one of them says nothing of
/// it, whichever is answered first.
#[derive(Default)]
pub(super) struct Settings {
    count: u64,
    out: Option<Asked>,
}

impl Settings {
    /// A setting goes out: its number.
    pub(super) fn begin(&mut self, asked: Asked) -> u64 {
        self.count += 1;
        self.out = Some(asked);
        self.count
    }

    /// Setting `number` is answered: whether none was made after it.
    pub(super) fn end(&mut self, number: u64) -> bool {
        let newest = self.count == number;
        if newest {
            self.out = None;
        }
        newest
    }
}

impl ComposerStore {
    /// Who asks now for `model_id`, in this draft only or (`own`) for the
    /// model wherever it is used.
    pub(super) fn asking(&self, model_id: &str, own: bool) -> Asked {
        Asked {
            scope: self.scope,
            session: self.session,
            round: (!own).then_some(self.draft_round),
            model_id: model_id.to_string(),
        }
    }

    /// Whether the answer to `asked` is still this composer's: same account,
    /// same daemon session, same draft, same model.
    pub(super) fn still_asking(&self, asked: &Asked) -> bool {
        self.scope == asked.scope
            && self.session == asked.session
            && asked.round.is_none_or(|round| round == self.draft_round)
            && self
                .selected_model()
                .is_some_and(|m| m.id == asked.model_id)
    }

    /// Whether `asked` was asked in draft `round` for `model_id`, by this
    /// account and daemon session.
    pub(super) fn asked_in(&self, asked: &Asked, round: u64, model_id: &str) -> bool {
        self.scope == asked.scope
            && self.session == asked.session
            && asked.round == Some(round)
            && asked.model_id == model_id
    }

    /// Where a read beside `settings` stands, as it begins and as it is
    /// answered: it is shown only if both are the same, and not None. Then one
    /// is on its way, whose answer brings what the read would.
    pub(super) fn settled(&self, settings: &Settings) -> Option<u64> {
        let out = settings.out.as_ref();
        (!out.is_some_and(|asked| self.still_asking(asked))).then_some(settings.count)
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use conduit_protocol::{ComposerOptions, ModelList, ModelOptionsDto, methods};
    use gpui_kit::TestAppContext;

    use super::super::tests::{model, store, verdicts_with};
    use super::super::{ComposerEvent, DraftKey};
    use crate::stores::rpc::fake::FakeDaemon;

    /// A text from outside takes the box while an effort picked for the draft
    /// is on its way: the draft has it when it is back, whichever came first,
    /// and the text from outside never does.
    #[gpui_kit::test]
    fn an_effort_reaches_the_draft_it_was_picked_for(cx: &mut TestAppContext) {
        let options = |effort: &str| ModelOptionsDto {
            model_id: Some("a".into()),
            reasoning: conduit_protocol::ReasoningOptions {
                current: effort.into(),
                ..Default::default()
            },
            draft: Some(serde_json::json!({"reasoning_effort": effort})),
            ..Default::default()
        };
        for (refused, back_first, moved) in [
            (false, false, false),
            (false, true, false),
            (true, false, false),
            // Another model is picked in the draft before the answer.
            (false, false, true),
        ] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::ModelsList>(ModelList {
                models: vec![model("a", "A"), model("b", "B")],
                selected_id: Some("a".into()),
                ..Default::default()
            });
            daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
            daemon.returns::<methods::ModelsOptions>(options("low"));
            daemon.returns::<methods::DraftsGet>(conduit_protocol::Draft::default());
            let store = store(&daemon, Arc::default(), cx);
            let new_chat = DraftKey {
                chat_id: None,
                folder_id: None,
            };
            store.update(cx, |s, cx| {
                s.switch_draft(Some(new_chat), "", cx);
                s.refresh_models(cx);
            });
            cx.run_until_parked();
            let failures = Arc::new(std::sync::atomic::AtomicUsize::new(0));
            let counted = failures.clone();
            let _told = cx.update(|cx| {
                cx.subscribe(&store, move |_, event, _| {
                    if matches!(event, ComposerEvent::ControlNotSaved(_)) {
                        counted.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                    }
                })
            });
            if refused {
                daemon.once::<methods::ModelsSetReasoningEffort>(Err(
                    conduit_daemon::protocol::error("transport.disconnected", "dropped"),
                ));
            } else {
                daemon.returns::<methods::ModelsSetReasoningEffort>(options("high"));
            }
            let answer = daemon.hold_one::<methods::ModelsSetReasoningEffort>(0);
            store.update(cx, |s, cx| {
                s.set_draft_params(serde_json::json!({"reasoning_effort": "low"}), cx);
                s.set_reasoning_effort("high", cx);
                if moved {
                    s.models.as_mut().unwrap().selected_id = Some("b".into());
                }
                assert!(s.begin_outside("Half a thought", vec![], cx));
            });
            cx.run_until_parked();
            if back_first {
                store.update(cx, |s, cx| s.end_outside(cx));
                answer.release();
            } else {
                answer.release();
                cx.run_until_parked();
                store.update(cx, |s, cx| {
                    assert!(s.draft_params.is_null(), "it went to the text from outside");
                    if let Some(shown) = s.answered_model_options() {
                        assert_eq!(shown.reasoning.current, "low");
                    }
                    // Changed since: it is read again with the draft.
                    if !refused && !moved {
                        daemon.returns::<methods::ModelsOptions>(ModelOptionsDto {
                            fast_tier: Some(true),
                            ..options("high")
                        });
                    }
                    s.end_outside(cx);
                });
            }
            cx.run_until_parked();
            let expected = if refused || moved { "low" } else { "high" };
            store.read_with(cx, |s, _| {
                assert_eq!(s.draft_params["reasoning_effort"], expected);
                if !moved {
                    let shown = s.answered_model_options().unwrap();
                    assert_eq!(shown.reasoning.current, expected, "{back_first}");
                    let read_again = !refused && !back_first;
                    assert_eq!(shown.fast_tier, read_again.then_some(true));
                }
                assert!(s.turn_options(vec![]).chat_params.is_some());
            });
            let told = failures.load(std::sync::atomic::Ordering::SeqCst);
            assert_eq!(told, usize::from(refused));
        }
    }
    /// The menu shows the effort a new chat's own settings send, as the daemon
    /// answers it for them, once they change; a stored chat's never go by them.
    #[gpui_kit::test]
    fn a_new_chats_settings_decide_the_effort_shown(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("a", "A")],
            selected_id: Some("a".into()),
            ..Default::default()
        });
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        daemon.returns::<methods::DraftsGet>(conduit_protocol::Draft::default());
        daemon.on::<methods::ModelsOptions>(|params| {
            let effort = params["draft"]["reasoning_effort"].as_str();
            Ok(serde_json::json!({
                "modelId": "a",
                "reasoning": {"current": effort.unwrap_or("low")},
            }))
        });
        let store = store(&daemon, Arc::default(), cx);
        let draft = |chat_id: Option<&str>| DraftKey {
            chat_id: chat_id.map(Into::into),
            folder_id: None,
        };
        let shown = |cx: &mut TestAppContext| {
            cx.run_until_parked();
            store.read_with(cx, |s, _| {
                let options = s.answered_model_options().unwrap();
                options.reasoning.current.clone()
            })
        };
        store.update(cx, |s, cx| {
            s.switch_draft(Some(draft(None)), "", cx);
            s.refresh_models(cx);
        });
        assert_eq!(shown(cx), "low");
        store.update(cx, |s, cx| {
            s.set_draft_params(serde_json::json!({"reasoning_effort": "high"}), cx);
        });
        assert_eq!(shown(cx), "high");
        store.update(cx, |s, cx| {
            s.switch_draft(Some(draft(Some("c1"))), "", cx);
            s.refresh_model_options(cx);
        });
        assert_eq!(shown(cx), "low");
    }
    /// An effort picked before a new chat's Send ends with that message,
    /// whenever it is answered: a draft put aside meanwhile keeps none of the
    /// settings once the message is taken, and all of them once it is refused.
    /// One picked after the Send stays with the draft.
    #[gpui_kit::test]
    fn a_taken_send_takes_the_effort_picked_before_it(cx: &mut TestAppContext) {
        #[derive(Clone, Copy, Debug, PartialEq)]
        enum Step {
            Effort,
            Aside,
            Sent,
            Back,
        }
        use Step::*;
        let options = |params: &serde_json::Value| ModelOptionsDto {
            model_id: Some("a".into()),
            draft: Some(params.clone()),
            ..Default::default()
        };
        for order in [
            [Aside, Effort, Sent, Back],
            [Aside, Sent, Effort, Back],
            [Aside, Sent, Back, Effort],
            [Effort, Aside, Sent, Back],
        ] {
            for (before, taken, picked_after) in [
                (true, true, false),
                (false, true, false),
                (true, false, false),
                (false, false, false),
                (false, true, true),
            ] {
                let daemon = FakeDaemon::new();
                daemon.returns::<methods::ModelsList>(ModelList {
                    models: vec![model("a", "A")],
                    selected_id: Some("a".into()),
                    ..Default::default()
                });
                daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
                daemon.returns::<methods::DraftsGet>(conduit_protocol::Draft::default());
                daemon.returns::<methods::ModelsOptions>(options(&serde_json::Value::Null));
                let mut picked = serde_json::json!({"reasoning_effort": "high"});
                if before {
                    picked["temperature"] = 0.3.into();
                }
                daemon.returns::<methods::ModelsSetReasoningEffort>(options(&picked));
                let store = store(&daemon, Arc::default(), cx);
                store.update(cx, |s, cx| {
                    let new_chat = DraftKey {
                        chat_id: None,
                        folder_id: None,
                    };
                    s.switch_draft(Some(new_chat), "", cx);
                    s.refresh_models(cx);
                });
                cx.run_until_parked();
                let mut effort = Some(daemon.hold_one::<methods::ModelsSetReasoningEffort>(0));
                let sent = store.update(cx, |s, cx| {
                    if before {
                        s.set_draft_params(serde_json::json!({"temperature": 0.3}), cx);
                    }
                    let sent = picked_after.then(|| s.sent_params());
                    s.set_reasoning_effort("high", cx);
                    sent.unwrap_or_else(|| s.sent_params())
                });
                for step in order {
                    store.update(cx, |s, cx| match step {
                        Effort => effort.take().unwrap().release(),
                        Aside => assert!(s.begin_outside("", vec![], cx)),
                        Sent if taken => s.forget_sent_params(&sent, cx),
                        Sent => {}
                        Back => s.end_outside(cx),
                    });
                    cx.run_until_parked();
                }
                let left = store.read_with(cx, |s, _| s.draft_params.clone());
                let went = taken && !picked_after;
                let kept = if went {
                    serde_json::Value::Null
                } else {
                    picked
                };
                assert_eq!(left, kept, "{order:?} {before} {taken} {picked_after}");
            }
        }
    }
}
