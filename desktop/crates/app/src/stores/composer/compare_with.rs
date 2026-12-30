//! Compare Models: the models one message goes to beside the chosen one.

use conduit_protocol::ModelSummary;
use gpui_kit::Context;

use super::ComposerStore;

impl ComposerStore {
    /// Whether one message may go to several models, as far as the core has
    /// said for the chat and the model that answers, an `@` one too
    /// (`ComposerOptions.comparedAnswer`). Until it has, the daemon decides,
    /// which refuses such a message where it may not.
    fn may_compare(&self) -> bool {
        match self.mention {
            Some(_) => self.mention_answer().is_none_or(|m| m.compared),
            None => self.answered_options().is_none_or(|o| o.compared_answer),
        }
    }

    /// Several models are chosen, but only one may answer now: the name of
    /// the one that does. Never in a temporary chat, which shows no others.
    pub fn comparison_off(&self) -> Option<String> {
        if self.may_compare() || self.temporary || self.compare_with.is_empty() {
            return None;
        }
        self.next_model().map(|m| m.name.clone())
    }

    /// Compare Models: the models the next message goes to, the one it goes
    /// to first, each once but for a folder's own pair
    /// ([`Self::answers_twice`]); none unless at least two answer. Never beside a
    /// coding agent, which answers alone, nor where only one model may answer.
    pub(super) fn compare_models(&self) -> Vec<String> {
        let Some(first) = self.next_model() else {
            return vec![];
        };
        if !self.may_compare()
            || first.agent.is_some()
            || self.compare_with.iter().any(|m| m.agent.is_some())
        {
            return vec![];
        }
        let mut ids = vec![first.id.clone()];
        for m in &self.compare_with {
            if !ids.contains(&m.id) || self.answers_twice() {
                ids.push(m.id.clone());
            }
        }
        if ids.len() < 2 { vec![] } else { ids }
    }

    /// Compare Models: the next message is also answered by `model`, side by
    /// side with the others chosen; chosen again, it no longer is.
    pub fn toggle_compare_with(&mut self, model: ModelSummary, cx: &mut Context<Self>) {
        self.chosen_to_compare(&model);
        match self.compare_with.iter().position(|m| m.id == model.id) {
            Some(at) => {
                self.compare_with.remove(at);
            }
            None => self.compare_with.push(model),
        }
        cx.notify();
    }

    /// Compare Models: `id` no longer answers the next message.
    pub fn remove_compare_with(&mut self, id: &str, cx: &mut Context<Self>) {
        let before = self.compare_with.len();
        self.compare_with.retain(|m| m.id != id);
        if self.compare_with.len() != before {
            cx.notify();
        }
    }

    /// Compare Models: the next message goes to its one model only.
    pub fn clear_compare(&mut self, cx: &mut Context<Self>) {
        if !self.compare_with.is_empty() {
            self.compare_with.clear();
            cx.notify();
        }
    }
}
