//! Settings of the selected model that are on their way (its effort, Fast tier
//! or own controls), and the reads of what it offers beside them.

use conduit_protocol::ModelOptionsDto;

use super::{ComposerStore, new_chat};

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

impl Asked {
    pub(super) fn is_for(&self, model_id: Option<&str>) -> bool {
        model_id == Some(self.model_id.as_str())
    }
}

/// What the model menu's options answer for: the model, the chat, and a new
/// one's own settings, which can set the effort.
#[derive(Clone, Debug, PartialEq)]
pub(super) struct AskedFor {
    model_id: String,
    chat_id: Option<String>,
    settings: Option<new_chat::Version>,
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
        asked.round.is_none_or(|round| round == self.draft_round) && self.asked_of_shown(asked)
    }

    /// Whether `asked` was asked for the model shown, by this account and
    /// daemon session.
    pub(super) fn asked_of_shown(&self, asked: &Asked) -> bool {
        self.asked_here(asked) && asked.is_for(self.selected_model().map(|m| m.id.as_str()))
    }

    /// Whether `asked` was asked by this account and daemon session.
    pub(super) fn asked_here(&self, asked: &Asked) -> bool {
        self.scope == asked.scope && self.session == asked.session
    }

    /// What the model menu's options have to answer for now.
    pub(super) fn options_asked_for(&self) -> Option<AskedFor> {
        let chat_id = self.chat_id();
        Some(AskedFor {
            model_id: self.selected_model()?.id.clone(),
            settings: chat_id.is_none().then(|| self.new_chat.version()),
            chat_id,
        })
    }

    /// The answer to a setting made last: the options as they are now.
    pub(super) fn show_model_options(&mut self, options: ModelOptionsDto) {
        self.model_options_for = self.options_asked_for();
        self.model_options = Some(options);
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

    use serde_json::json;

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
                    assert!(
                        s.draft_params().is_null(),
                        "it went to the text from outside"
                    );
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
                assert_eq!(s.draft_params()["reasoning_effort"], expected);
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

        // A text from outside, for the same model, sends none of them, and is
        // not shown the draft's, not even while its own are asked for.
        let answer = daemon.hold::<methods::ModelsOptions>();
        store.update(cx, |s, cx| {
            assert!(s.begin_outside("", vec![], cx));
            assert!(s.answered_model_options().is_none());
        });
        drop(answer);
        assert_eq!(shown(cx), "low");
        // Its message is taken once the draft is back: it takes its own.
        let sent = store.update(cx, |s, cx| {
            let sent = s.sent_params();
            s.end_outside(cx);
            s.forget_sent_params(sent, cx);
            sent
        });
        assert_eq!(shown(cx), "high");
        store.update(cx, |s, cx| {
            assert!(s.begin_outside("", vec![], cx));
            s.forget_sent_params(sent, cx);
            s.end_outside(cx);
        });
        assert_eq!(shown(cx), "high");

        // Settings saved while an effort is on its way: they are what is sent,
        // and what is shown once it is answered.
        daemon.on::<methods::ModelsSetReasoningEffort>(|params| {
            Ok(serde_json::json!({
                "modelId": "a",
                "reasoning": {"current": params["effort"]},
                "draft": {"reasoning_effort": params["effort"]},
            }))
        });
        let effort = daemon.hold_one::<methods::ModelsSetReasoningEffort>(0);
        store.update(cx, |s, cx| {
            s.set_reasoning_effort("minimal", cx);
            s.set_draft_params(serde_json::json!({"reasoning_effort": "medium"}), cx);
        });
        cx.run_until_parked();
        effort.release();
        assert_eq!(shown(cx), "medium");
        store.read_with(cx, |s, _| {
            assert_eq!(s.draft_params()["reasoning_effort"], "medium")
        });

        store.update(cx, |s, cx| {
            s.switch_draft(Some(draft(Some("c1"))), "", cx);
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
                (true, true, true),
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
                        Sent if taken => s.forget_sent_params(sent, cx),
                        Sent => {}
                        Back => s.end_outside(cx),
                    });
                    cx.run_until_parked();
                }
                let left = store.read_with(cx, |s, _| s.draft_params());
                let kept = match (taken, picked_after) {
                    (true, false) => serde_json::Value::Null,
                    // The settings from before the Send went with it.
                    (true, true) => serde_json::json!({"reasoning_effort": "high"}),
                    (false, _) => picked,
                };
                assert_eq!(left, kept, "{order:?} {before} {taken} {picked_after}");
            }
        }
    }

    /// Two efforts picked one right after the other, answered in either order
    /// and either refused: the last one that was not is what the new chat
    /// sends and what the menu shows, and only the last one's refusal is told.
    /// A second one picked in a text from outside is that one's alone; both can
    /// have been picked before that came.
    #[gpui_kit::test]
    fn an_effort_counts_whatever_becomes_of_the_next(cx: &mut TestAppContext) {
        let places = [(false, false), (true, false), (false, true)];
        let cases = places.into_iter().flat_map(|outside| {
            [false, true].into_iter().flat_map(move |newest_first| {
                [(true, true), (true, false), (false, true), (false, false)]
                    .map(|made| (outside, newest_first, made))
            })
        });
        for ((outside, aside), newest_first, (low, high)) in cases {
            let case = format!("{outside} {aside} {newest_first} {low} {high}");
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
                    "reasoning": {"current": effort.unwrap_or("automatic")},
                }))
            });
            daemon.on::<methods::ModelsSetReasoningEffort>(move |params| {
                let effort = params["effort"].as_str().unwrap();
                if !(if effort == "low" { low } else { high }) {
                    return Err(conduit_daemon::protocol::error(
                        "transport.disconnected",
                        "dropped",
                    ));
                }
                Ok(serde_json::json!({
                    "modelId": "a",
                    "reasoning": {"current": effort},
                    "draft": {"reasoning_effort": effort},
                }))
            });
            let store = store(&daemon, Arc::default(), cx);
            store.update(cx, |s, cx| {
                let new_chat = DraftKey {
                    chat_id: None,
                    folder_id: None,
                };
                s.switch_draft(Some(new_chat), "", cx);
                s.refresh_models(cx);
                s.set_draft_params(serde_json::json!({"reasoning_effort": "medium"}), cx);
            });
            cx.run_until_parked();
            let answers = daemon.hold::<methods::ModelsSetReasoningEffort>();
            store.update(cx, |s, cx| {
                s.set_reasoning_effort("low", cx);
                if outside {
                    assert!(s.begin_outside("", vec![], cx));
                }
                s.set_reasoning_effort("high", cx);
                if aside {
                    assert!(s.begin_outside("", vec![], cx));
                }
            });
            cx.run_until_parked();
            let told = std::rc::Rc::new(std::cell::Cell::new(0));
            let tells = told.clone();
            let _told = cx.update(|cx| {
                cx.subscribe(&store, move |_, event, _| {
                    if matches!(event, ComposerEvent::ControlNotSaved(_)) {
                        tells.set(tells.get() + 1);
                    }
                })
            });
            let read = daemon.calls::<methods::ModelsOptions>().len();
            if newest_first {
                answers.release_newest();
                cx.run_until_parked();
            }
            answers.release();
            cx.run_until_parked();
            let refusals = usize::from(!high) + usize::from(outside && !low);
            assert_eq!(told.get(), refusals, "{case}");
            if !outside && !low && high {
                let again = daemon.calls::<methods::ModelsOptions>().len();
                assert_eq!(again, read, "{case}: asked for what is shown");
            }
            let sent_and_shown = |cx: &mut TestAppContext| {
                store.read_with(cx, |s, _| {
                    let shown = s.answered_model_options();
                    (
                        s.draft_params()["reasoning_effort"]
                            .as_str()
                            .map(String::from),
                        shown.map(|o| o.reasoning.current.clone()),
                    )
                })
            };
            let both = |effort: &str| (Some(effort.to_string()), Some(effort.to_string()));
            let first = if low { "low" } else { "medium" };
            if outside {
                let theirs = match high {
                    true => both("high"),
                    false => (None, Some("automatic".to_string())),
                };
                assert_eq!(sent_and_shown(cx), theirs, "{case}");
                store.update(cx, |s, cx| s.end_outside(cx));
                cx.run_until_parked();
                assert_eq!(sent_and_shown(cx), both(first), "{case}");
            } else {
                let last = if high { "high" } else { first };
                if aside {
                    store.update(cx, |s, cx| s.end_outside(cx));
                    cx.run_until_parked();
                }
                assert_eq!(sent_and_shown(cx), both(last), "{case}");
            }
        }
    }

    /// A text from outside waits while a stored chat is shown, and what was set
    /// for it waits with it: also an effort answered meanwhile or once it is back,
    /// but not what a message took along.
    #[gpui_kit::test]
    fn settings_wait_with_the_text_from_outside(cx: &mut TestAppContext) {
        for (refused, sent, back_first) in [
            (false, false, false),
            (true, false, false),
            (false, true, false),
            (false, false, true),
        ] {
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
                    "reasoning": {"current": effort.unwrap_or("automatic")},
                }))
            });
            daemon.on::<methods::ModelsSetReasoningEffort>(move |params| {
                if refused {
                    return Err(conduit_daemon::protocol::error(
                        "transport.disconnected",
                        "dropped",
                    ));
                }
                let mut draft = params["draft"].clone();
                draft["reasoning_effort"] = "high".into();
                Ok(serde_json::json!({
                    "modelId": "a", "reasoning": {"current": "high"}, "draft": draft,
                }))
            });
            let store = store(&daemon, Arc::default(), cx);
            let show = |chat: Option<&str>, cx: &mut TestAppContext| {
                let key = DraftKey {
                    chat_id: chat.map(str::to_string),
                    folder_id: None,
                };
                store.update(cx, |s, cx| s.switch_draft(Some(key), "Half a thought", cx));
                cx.run_until_parked();
            };
            show(None, cx);
            store.update(cx, |s, cx| {
                s.refresh_models(cx);
                s.set_draft_params(serde_json::json!({"temperature": 0.9}), cx);
                assert!(s.begin_outside("", vec![], cx));
                s.set_draft_params(serde_json::json!({"temperature": 0.3}), cx);
            });
            cx.run_until_parked();
            let answer = daemon.hold::<methods::ModelsSetReasoningEffort>();
            let took = store.update(cx, |s, cx| {
                let took = s.sent_params();
                s.set_reasoning_effort("high", cx);
                took
            });
            show(Some("c1"), cx);
            store.update(cx, |s, cx| {
                assert!(s.draft_params().is_null(), "it went to a stored chat");
                if sent {
                    s.forget_sent_params(took, cx);
                }
            });
            if back_first {
                show(None, cx);
            }
            answer.release();
            cx.run_until_parked();
            show(None, cx);
            let mut set = serde_json::Map::new();
            if !sent {
                set.insert("temperature".into(), 0.3.into());
            }
            if !refused {
                set.insert("reasoning_effort".into(), "high".into());
            }
            store.read_with(cx, |s, _| {
                assert!(s.from_outside());
                assert_eq!(s.draft_params(), serde_json::Value::Object(set));
                let shown = &s.answered_model_options().unwrap().reasoning.current;
                assert_eq!(shown, if refused { "automatic" } else { "high" });
            });
            store.update(cx, |s, cx| s.end_outside(cx));
            store.read_with(cx, |s, _| {
                assert_eq!(s.draft_params(), serde_json::json!({"temperature": 0.9}));
            });
        }
    }

    /// Back in New Chat, what the model offers is asked once: with the settings
    /// of what is back, an effort answered meanwhile among them, and also when a
    /// read for what was shown before is still on its way.
    #[gpui_kit::test]
    fn what_is_back_asks_for_its_options_once(cx: &mut TestAppContext) {
        for (draft, late, picked) in [
            (false, false, true),
            (true, false, true),
            (true, true, true),
            // Nothing changed, and the older read must not take its place.
            (true, true, false),
        ] {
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
                    "reasoning": {"current": effort.unwrap_or("automatic")},
                }))
            });
            daemon.on::<methods::ModelsSetReasoningEffort>(|params| {
                Ok(serde_json::json!({
                    "modelId": "a", "reasoning": {"current": params["effort"]},
                    "draft": {"reasoning_effort": params["effort"]},
                }))
            });
            let store = store(&daemon, Arc::default(), cx);
            let key = |chat: Option<&str>| {
                Some(DraftKey {
                    chat_id: chat.map(str::to_string),
                    folder_id: None,
                })
            };
            store.update(cx, |s, cx| {
                s.switch_draft(key(None), "", cx);
                s.refresh_models(cx);
            });
            cx.run_until_parked();
            if !draft {
                store.update(cx, |s, cx| assert!(s.begin_outside("", vec![], cx)));
                cx.run_until_parked();
            }
            let answer = daemon.hold::<methods::ModelsSetReasoningEffort>();
            if picked {
                store.update(cx, |s, cx| s.set_reasoning_effort("high", cx));
            }
            cx.run_until_parked();
            let reading = late.then(|| daemon.hold::<methods::ModelsOptions>());
            store.update(cx, |s, cx| match draft {
                true => assert!(s.begin_outside("", vec![], cx)),
                false => s.switch_draft(key(Some("c1")), "Half a thought", cx),
            });
            cx.run_until_parked();
            answer.release();
            cx.run_until_parked();
            let before = daemon.calls::<methods::ModelsOptions>().len();
            store.update(cx, |s, cx| match draft {
                true => s.end_outside(cx),
                false => s.switch_draft(key(None), "", cx),
            });
            cx.run_until_parked();
            if let Some(reading) = reading {
                reading.release();
                cx.run_until_parked();
            }
            let asked = daemon.calls::<methods::ModelsOptions>()[before..].to_vec();
            let efforts: Vec<_> = asked
                .iter()
                .map(|call| call["draft"]["reasoning_effort"].clone())
                .collect();
            let effort = if picked { json!("high") } else { json!(null) };
            assert_eq!(efforts, [effort], "{draft} {late} {picked}");
            store.read_with(cx, |s, _| {
                let shown = &s.answered_model_options().unwrap().reasoning.current;
                assert_eq!(shown, if picked { "high" } else { "automatic" });
            });
        }
    }
}
