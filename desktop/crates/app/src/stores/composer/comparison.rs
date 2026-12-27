//! Compare Models: which of the chosen models alone use a switch that is on,
//! as the core says it (`composer.comparison`).

use conduit_protocol::{
    ComparisonFeaturesDto, ComparisonQuery, Event, ModelList, ModelSummary, methods,
};
use gpui_kit::{AsyncApp, Context, Task, WeakEntity};

use super::{ComposerStore, find_model};

/// What was asked last, by whom and in which daemon session, and its answer:
/// nothing until it is there, and nothing when it can't be had.
#[derive(Default)]
pub(super) struct Comparison {
    asked: Option<(u64, u64, ComparisonQuery)>,
    /// Something the answer goes by, and the question doesn't name, may have
    /// changed since: a saved chat's settings, the account's, what a model can.
    stale: bool,
    answer: ComparisonFeaturesDto,
    _task: Option<Task<()>>,
    /// Every model chosen so far: one refused as it is gone from the list is
    /// still called what it was.
    chosen: Vec<ModelSummary>,
}

impl ComposerStore {
    /// The models the next message can be compared with, as the core offers
    /// them: not the one it goes to first.
    pub fn comparable_models(&self) -> Vec<ModelSummary> {
        let first = self.next_model().map(|m| &m.id);
        self.models
            .iter()
            .flat_map(|list| &list.models)
            .filter(|m| m.comparable && Some(&m.id) != first)
            .cloned()
            .collect()
    }

    pub(super) fn chosen_to_compare(&mut self, model: &ModelSummary) {
        let chosen = &mut self.comparison.chosen;
        chosen.retain(|m| m.id != model.id);
        chosen.push(model.clone());
    }

    /// The models to name in a sentence: those listed, and those chosen to
    /// compare with that no longer are.
    pub fn models_to_name(&self) -> Option<ModelList> {
        let mut list = self.models.clone().unwrap_or_default();
        for model in &self.comparison.chosen {
            if find_model(&list, &model.id).is_none() {
                list.models.push(model.clone());
            }
        }
        (!list.models.is_empty() || self.models.is_some()).then_some(list)
    }

    /// Asks for the next message's comparison once it differs from the last one
    /// asked for. Nothing is asked while no switch is on that it could tell of.
    pub fn ask_comparison(&mut self, cx: &mut Context<Self>) {
        let list = self.list_query();
        let models = if (self.web_search || self.image_generation) && !list.temporary {
            self.compare_models()
        } else {
            vec![]
        };
        let asked = (!models.is_empty()).then(|| {
            let query = ComparisonQuery {
                chat_params: self.new_chat_params(),
                chat_id: list.chat_id,
                models,
                open_chat: false,
            };
            (self.scope, self.session, query)
        });
        let same = self.comparison.asked == asked;
        if same && !self.comparison.stale {
            return;
        }
        let call = asked
            .as_ref()
            .map(|(_, _, query)| self.rpc.call::<methods::ComposerComparison>(query));
        // To the same question the last answer stands until the next is there.
        let last = std::mem::take(&mut self.comparison);
        self.comparison = Comparison {
            chosen: last.chosen,
            asked,
            answer: if same {
                last.answer
            } else {
                Default::default()
            },
            ..Default::default()
        };
        cx.notify();
        let Some(call) = call else { return };
        // Replaced, and its answer with it, by the next one asked for.
        self.comparison._task = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let answer = call.await;
                let _ = this.update(cx, |s, cx| {
                    s.comparison.answer = answer.unwrap_or_else(|e| {
                        log::info!("composer.comparison: {e}");
                        Default::default()
                    });
                    cx.notify();
                });
            },
        ));
    }

    /// The answer is asked for again, if one was asked for.
    pub(super) fn comparison_changed(&mut self, cx: &mut Context<Self>) {
        if self.comparison.asked.is_some() {
            self.comparison.stale = true;
            cx.notify();
        }
    }

    /// A chat's settings, the account's for all of them, or what the server and
    /// the account may do, can be others now.
    pub fn comparison_heard(&mut self, event: &Event, cx: &mut Context<Self>) {
        let ours = match event {
            Event::ChatsChanged(e) => e.chat_id.is_none() || e.chat_id == self.chat_id(),
            Event::SettingsInterfaceChanged | Event::CapabilitiesChanged => true,
            _ => false,
        };
        if ours {
            self.comparison_changed(cx);
        }
    }

    /// The models that alone search the web, and those that alone make
    /// pictures, for each of the two that is on.
    pub fn compared_alone(&self) -> (&[String], &[String]) {
        let answer = &self.comparison.answer;
        (
            if self.web_search {
                &answer.web_search
            } else {
                &[]
            },
            if self.image_generation {
                &answer.images
            } else {
                &[]
            },
        )
    }
}
