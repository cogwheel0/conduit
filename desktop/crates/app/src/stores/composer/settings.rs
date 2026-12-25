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

    /// Where a read beside `settings` stands, as it begins and as it is
    /// answered: it is shown only if both are the same, and not None. Then one
    /// is on its way, whose answer brings what the read would.
    pub(super) fn settled(&self, settings: &Settings) -> Option<u64> {
        let out = settings.out.as_ref();
        (!out.is_some_and(|asked| self.still_asking(asked))).then_some(settings.count)
    }
}
