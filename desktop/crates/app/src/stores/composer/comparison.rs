//! Compare Models: which of the chosen models alone use a switch that is on,
//! as the core says it (`composer.comparison`).

use conduit_protocol::{ComparisonFeaturesDto, ComparisonQuery, methods};
use gpui_kit::{AsyncApp, Context, Task, WeakEntity};

use super::{ComposerStore, has_params};

/// What was asked last, by whom and in which daemon session, and its answer:
/// nothing until it is there, and nothing when it can't be had.
#[derive(Default)]
pub(super) struct Comparison {
    asked: Option<(u64, u64, ComparisonQuery)>,
    answer: ComparisonFeaturesDto,
    _task: Option<Task<()>>,
}

impl ComposerStore {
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
                chat_params: (list.chat_id.is_none() && has_params(&self.draft_params))
                    .then(|| self.draft_params.clone()),
                chat_id: list.chat_id,
                models,
                open_chat: false,
            };
            (self.scope, self.session, query)
        });
        if self.comparison.asked == asked {
            return;
        }
        let call = asked
            .as_ref()
            .map(|(_, _, query)| self.rpc.call::<methods::ComposerComparison>(query));
        self.comparison = Comparison {
            asked,
            ..Default::default()
        };
        cx.notify();
        let Some(call) = call else { return };
        // Replaced, and its answer with it, by the next one asked for.
        self.comparison._task = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let answer = call.await;
                let _ = this.update(cx, |s, cx| match answer {
                    Ok(answer) => {
                        s.comparison.answer = answer;
                        cx.notify();
                    }
                    Err(e) => log::info!("composer.comparison: {e}"),
                });
            },
        ));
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
