//! `$`: Open WebUI's skills, and behind them those on the machine of the
//! terminal the chat uses, which the server hands to the model as well.

use std::time::Duration;

use conduit_protocol::{ComposerOptionsQuery, ComposerSearch, SkillSummary, methods};
use gpui_kit::{AsyncApp, Context, Task, WeakEntity};

use super::{ComposerStore, OptionsKey, Search, SearchState, search};

/// The machine's answer for the query typed last.
#[derive(Default)]
pub(super) struct TerminalSkills {
    rows: Vec<SkillSummary>,
    asked: Option<(String, OptionsKey)>,
    asking: Option<Task<()>>,
}

impl ComposerStore {
    /// `skills.search` for what follows a `$`, of the server and of the chat's
    /// machine side by side. A menu that `opens` lists no machine's skills from
    /// before: another terminal may have been chosen since.
    pub fn search_skills(&mut self, query: &str, opens: bool, cx: &mut Context<Self>) {
        if opens {
            self.terminal_skills = TerminalSkills::default();
        }
        self.search::<methods::SkillsSearch>(
            Search::Skills,
            query,
            search(query),
            cx,
            |s, list| {
                s.skill_results = list.items;
                if s.terminal_skills.asking.is_some() {
                    // They match the words typed before.
                    s.terminal_skills.rows.clear();
                }
            },
        );
        self.search_terminal_skills(query, cx);
    }

    /// The chat as its next message goes out: that one's machine is asked.
    fn machine_key(&self) -> OptionsKey {
        let (chat, _, folder, temporary) = self.options_key();
        (chat, self.turn_model(), folder, temporary)
    }

    /// Asks the machine, unless it was asked for these words, this chat and this
    /// model: also as the model is changed while the menu is open.
    pub(crate) fn search_terminal_skills(&mut self, query: &str, cx: &mut Context<Self>) {
        let key = (query.to_string(), self.machine_key());
        if self.terminal_skills.asked.as_ref() == Some(&key) {
            return;
        }
        if (self.terminal_skills.asked.as_ref()).is_some_and(|(_, chat)| *chat != key.1) {
            self.terminal_skills.rows.clear();
        }
        let (chat_id, model_id, folder_id, temporary) = key.1.clone();
        let params = ComposerSearch {
            query: query.to_string(),
            on_terminal_of: Some(ComposerOptionsQuery {
                chat_id,
                model_id,
                folder_id,
                temporary,
            }),
        };
        self.terminal_skills.asked = Some(key);
        let rpc = self.rpc.clone();
        self.terminal_skills.asking = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                cx.background_executor()
                    .timer(Duration::from_millis(150))
                    .await;
                let result = rpc.call::<methods::SkillsSearch>(&params).await;
                let _ = this.update(cx, |s, cx| {
                    let skills = &mut s.terminal_skills;
                    if let Some(task) = skills.asking.take() {
                        task.detach();
                    }
                    skills.rows = match result {
                        Ok(list) => list.items,
                        Err(e) => {
                            log::info!("the terminal's skills: {e}");
                            vec![]
                        }
                    };
                    cx.notify();
                });
            },
        ));
    }

    /// The skills on the chat's machine that match what was typed: none of the
    /// machine of a model chosen before.
    pub fn terminal_skills(&self) -> &[SkillSummary] {
        match &self.terminal_skills.asked {
            Some((_, chat)) if *chat == self.machine_key() => &self.terminal_skills.rows,
            _ => &[],
        }
    }

    /// Whether the server or the machine has answered for the words typed last.
    pub(crate) fn skills_answered(&self) -> bool {
        self.terminal_skills.asking.is_none()
            || self.search_state(Search::Skills) != SearchState::Searching
    }

    /// The state of both searches as one: whether anything matches is known
    /// once both have answered. That the machine did not answer is not said.
    pub fn skills_state(&self) -> SearchState {
        if self.terminal_skills.asking.is_some() {
            SearchState::Searching
        } else {
            self.search_state(Search::Skills)
        }
    }
}
