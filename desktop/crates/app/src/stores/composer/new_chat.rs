//! A new chat's own settings: what Chat Settings saved for its first message,
//! and the effort picked in the model menu since.
//!
//! They belong to one composition and go where it goes: aside while something
//! from outside has the box, and back. Every save, pick and send in it counts
//! on, so one question decides whatever is answered late: which came first. A
//! message takes what was there as it was sent and leaves what was made after;
//! a save ends the picks before it.

use serde_json::Value;

/// The setting a pick in the model menu changes.
const EFFORT: &str = "reasoning_effort";

#[derive(Clone, Debug)]
pub(super) struct NewChatSettings {
    /// This composition's. No other ever has it.
    id: u64,
    count: u64,
    saved: Option<(u64, Value)>,
    /// The effort as the daemon put it (null: automatic; none: it leaves none
    /// in the settings).
    effort: Option<(u64, Option<Value>)>,
    /// The save or send up to which picks are over.
    over: u64,
    last_pick: u64,
}

/// A pick, or a send, in one composition.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Turn {
    id: u64,
    at: u64,
}

/// Which settings an answer was asked for.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Version {
    id: u64,
    saved: u64,
    effort: u64,
}

impl NewChatSettings {
    pub(super) fn new(id: u64) -> Self {
        Self {
            id,
            count: 0,
            saved: None,
            effort: None,
            over: 0,
            last_pick: 0,
        }
    }

    /// The settings the first message takes; null when there are none.
    pub(super) fn params(&self) -> Value {
        let saved = self.saved.as_ref().map_or(Value::Null, |(_, p)| p.clone());
        let Some((_, effort)) = &self.effort else {
            return saved;
        };
        let mut params = match saved {
            Value::Object(params) => params,
            _ => Default::default(),
        };
        params.remove(EFFORT);
        if let Some(effort) = effort {
            params.insert(EFFORT.into(), effort.clone());
        }
        Value::Object(params)
    }

    pub(super) fn version(&self) -> Version {
        Version {
            id: self.id,
            saved: self.saved.as_ref().map_or(0, |(at, _)| *at),
            effort: self.effort.as_ref().map_or(0, |(at, _)| *at),
        }
    }

    pub(super) fn save(&mut self, params: Value) {
        self.count += 1;
        self.over = self.count;
        self.effort = None;
        self.saved = (!params.is_null()).then_some((self.count, params));
    }

    /// An effort goes out.
    pub(super) fn pick(&mut self) -> Turn {
        self.count += 1;
        self.last_pick = self.count;
        self.now()
    }

    /// Whether another effort was picked here after `pick`: its answer tells
    /// what became of the effort.
    pub(super) fn overtaken(&self, pick: Turn) -> bool {
        self.has(pick) && pick.at < self.last_pick
    }

    /// All that was made in it by now: what a message sent now takes.
    pub(super) fn now(&self) -> Turn {
        Turn {
            id: self.id,
            at: self.count,
        }
    }

    pub(super) fn has(&self, turn: Turn) -> bool {
        self.id == turn.id
    }

    /// Whether `pick` counts: made here, and neither a save nor a send came
    /// after it.
    pub(super) fn counts(&self, pick: Turn) -> bool {
        self.has(pick) && pick.at > self.over
    }

    /// The daemon answered `pick` with `draft`, of which the effort alone is
    /// its: the rest is what it was asked with.
    pub(super) fn picked(&mut self, pick: Turn, draft: &Value) {
        let newest = self.effort.as_ref().is_none_or(|(at, _)| *at < pick.at);
        if self.counts(pick) && newest {
            self.effort = Some((pick.at, draft.get(EFFORT).cloned()));
        }
    }

    /// The message of `sent` was taken.
    pub(super) fn taken(&mut self, sent: Turn) {
        if !self.has(sent) {
            return;
        }
        self.over = self.over.max(sent.at);
        self.saved.take_if(|(at, _)| *at <= sent.at);
        self.effort.take_if(|(at, _)| *at <= sent.at);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Clone, Copy, Debug, PartialEq)]
    enum Made {
        Save,
        Low,
        High,
        Send,
    }
    use Made::*;

    const REFUSED: [&[Made]; 4] = [&[], &[Low], &[High], &[Low, High]];

    fn orders(of: &[Made]) -> Vec<Vec<Made>> {
        if of.is_empty() {
            return vec![vec![]];
        }
        let mut all = vec![];
        for (i, first) in of.iter().enumerate() {
            let mut rest = of.to_vec();
            rest.remove(i);
            for mut order in orders(&rest) {
                order.insert(0, *first);
                all.push(order);
            }
        }
        all
    }

    /// Whatever order a save, two picks and a send were made in, and whatever
    /// order the picks and the send are answered in, what is left is what was
    /// made after the send, a pick before a save being over. A message or a
    /// pick that was refused changes nothing.
    #[test]
    fn what_is_left_goes_by_when_it_was_made_not_answered() {
        let effort = |made: Made| serde_json::json!(if made == Low { "low" } else { "high" });
        for made in orders(&[Save, Low, High, Send]) {
            for answered in orders(&[Low, High, Send]) {
                for (taken, refused) in [true, false]
                    .into_iter()
                    .flat_map(|taken| REFUSED.map(|refused| (taken, refused)))
                {
                    let mut settings = NewChatSettings::new(1);
                    let mut turns = vec![];
                    for step in &made {
                        match step {
                            Save => settings.save(serde_json::json!({"temperature": 0.3})),
                            Send => turns.push((Send, settings.now())),
                            pick => turns.push((*pick, settings.pick())),
                        }
                    }
                    for step in &answered {
                        let turn = turns.iter().find(|(s, _)| s == step).unwrap().1;
                        match step {
                            Send if taken => settings.taken(turn),
                            Send => {}
                            pick if refused.contains(pick) => {}
                            // With what it was asked with, sent since or not.
                            pick => settings.picked(
                                turn,
                                &serde_json::json!({
                                    "temperature": 0.9, EFFORT: effort(*pick)
                                }),
                            ),
                        }
                    }
                    let at = |step: Made| made.iter().position(|s| *s == step).unwrap();
                    let left = |step: Made| !taken || at(step) > at(Send);
                    let mut want = serde_json::Map::new();
                    if left(Save) {
                        want.insert("temperature".into(), 0.3.into());
                    }
                    let picks = made.iter().rev().filter(|s| matches!(s, Low | High));
                    if let Some(last) = picks.copied().find(|pick| !refused.contains(pick))
                        && left(last)
                        && at(last) > at(Save)
                    {
                        want.insert(EFFORT.into(), effort(last));
                    }
                    let want = match want.is_empty() {
                        true => Value::Null,
                        false => Value::Object(want),
                    };
                    let case = format!("{made:?} {answered:?} {taken} {refused:?}");
                    assert_eq!(settings.params(), want, "{case}");
                }
            }
        }
    }

    /// Another composition's send and picks are no concern of this one.
    #[test]
    fn what_another_composition_sends_takes_nothing_here() {
        let mut draft = NewChatSettings::new(1);
        draft.save(serde_json::json!({"temperature": 0.3}));
        let mut outside = NewChatSettings::new(2);
        let pick = outside.pick();
        draft.picked(pick, &serde_json::json!({EFFORT: "high"}));
        draft.taken(outside.now());
        assert_eq!(draft.params(), serde_json::json!({"temperature": 0.3}));
    }
}
