//! What a temporary chat has not told the account's server, or a connection:
//! the daemon refuses a turn that would send it there until the person has said
//! yes (`SendTurn.earlierMessages`).

use super::*;
use crate::l10n::L10n;

/// The question such a refusal asks for, from its `args`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EarlierMessages {
    /// What a yes sends along: it is for this chat, this server and what was
    /// said until now.
    pub agreement: String,
    server: String,
    model: String,
    /// Documents whose text stays on this computer.
    documents: bool,
    /// Documents whose text goes along.
    documents_sent: bool,
    /// Hermes answers, which keeps the question and the answer.
    hermes_keeps: bool,
    /// Nothing said before goes along: only what Hermes keeps is asked about.
    stays_here: bool,
    /// Every chat of the account is temporary: it goes without saying.
    only_temporary: bool,
}

/// An answer asked for again, as Regenerate and Retry ask.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RunAgain {
    pub message_id: String,
    pub model: Option<String>,
    pub without_effort: bool,
}

/// What this window keeps of an answer and [`ChatStore::run_again`] lets go:
/// the words it ended with while the stored copy lacks them, the version shown,
/// and the artifacts it was told of.
pub(super) struct BeforeAgain {
    finished: Option<LiveTurn>,
    version: Option<usize>,
    baseline: bool,
    told: Option<ArtifactsSeen>,
}

impl EarlierMessages {
    /// `None` for any other refusal.
    pub fn of(args: &BTreeMap<String, String>) -> Option<Self> {
        if args.get("reason").map(String::as_str) != Some("earlierMessagesNotSent") {
            return None;
        }
        let said = |key: &str| args.get(key).cloned().unwrap_or_default();
        Some(Self {
            agreement: args.get("agreement")?.clone(),
            server: match args.get("serverHost") {
                Some(host) => format!("{} ({host})", said("server")),
                None => said("server"),
            },
            model: said("model"),
            documents: args.contains_key("documents"),
            documents_sent: args.contains_key("documentsSent"),
            hermes_keeps: args.contains_key("hermesKeeps"),
            stays_here: args.contains_key("staysHere"),
            only_temporary: args.contains_key("onlyTemporary"),
        })
    }

    pub fn title(&self, l10n: &L10n) -> String {
        if self.stays_here {
            return l10n.hermes_keeps_title(&self.server);
        }
        l10n.earlier_messages_title(&self.server)
    }

    /// Which model the turn is on, and that the chat's messages go to its
    /// server; where none do, what Hermes keeps. Also why waiting messages do
    /// not go.
    pub fn goes_to(&self, l10n: &L10n) -> String {
        if self.stays_here {
            return l10n.hermes_keeps_message();
        }
        l10n.earlier_messages_message(&self.model, &self.server)
    }

    pub fn message(&self, l10n: &L10n) -> String {
        if self.stays_here {
            return self.goes_to(l10n);
        }
        let mut sentences = vec![self.goes_to(l10n)];
        if !self.only_temporary {
            sentences.push(l10n.earlier_messages_stays_temporary());
        }
        if self.documents {
            sentences.push(l10n.earlier_messages_documents());
        }
        if self.documents_sent {
            sentences.push(l10n.earlier_messages_documents_sent());
        }
        if self.hermes_keeps {
            sentences.push(l10n.hermes_keeps_message());
        }
        sentences.join(" ")
    }
}

impl ChatStore {
    pub(super) fn before_again(&self, answer: &str) -> BeforeAgain {
        let key = self.artifact_key(answer);
        BeforeAgain {
            finished: self.live.clone(),
            version: self.versions.get(answer).copied(),
            baseline: self.artifacts_baseline.contains(&key),
            told: self.artifacts_told.get(&key).cloned(),
        }
    }

    /// Nothing was asked again: it was refused, or a yes is waited for, and a no
    /// changes nothing.
    pub(super) fn not_asked_again(
        &mut self,
        answer: &str,
        before: BeforeAgain,
        cx: &mut Context<Self>,
    ) {
        let chat = self.chat_id.clone();
        cx.default_global::<ToldFailures>().not_run(&chat, answer);
        // Its stored copy can have come meanwhile.
        if self.live.is_none() {
            self.live = before.finished.filter(|l| {
                let messages = self.messages();
                !stored_has_answer(messages, &l.message_id, l.stale_text.as_deref())
                    || stored_behind(messages, &l.message_id, &l.text)
            });
        }
        let key = self.artifact_key(answer);
        if let Some(version) = before.version {
            self.versions.insert(answer.to_string(), version);
        }
        if before.baseline {
            self.artifacts_baseline.insert(key.clone());
        }
        match before.told {
            Some(told) => self.artifacts_told.insert(key, told),
            None => self.artifacts_told.remove(&key),
        };
    }

    /// Lets the waiting messages go: Send, or Try Again after a refusal. The
    /// task says what has to be asked first, and `agreed` is a yes to that.
    /// With `draft_id`, a refused Stop & Send goes on, with that one alone.
    pub fn queue_retry(
        &mut self,
        agreed: Option<String>,
        draft_id: Option<String>,
        cx: &mut Context<Self>,
    ) -> Task<Option<EarlierMessages>> {
        let went_on = agreed.is_some();
        let asked = self.chat_id.clone();
        let call = self
            .rpc
            .call::<methods::QueueRetry>(&conduit_protocol::QueueRetry {
                id: asked.clone(),
                earlier_messages: agreed,
                draft_id,
            });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            this.update(cx, |s, cx| match result {
                Ok(queue) => {
                    // They wait in the chat that took this one's place, whose
                    // `route.remap` can come later. One that came first is
                    // the newer word: the store has left `asked`.
                    if went_on {
                        s.remap(&asked, &queue.chat_id, cx);
                    }
                    s.set_queue(queue, cx);
                    None
                }
                Err(e) => {
                    let earlier = EarlierMessages::of(&e.args);
                    if earlier.is_none() {
                        s.failed(ChatAction::Queue, &e, cx);
                    }
                    earlier
                }
            })
            .ok()
            .flatten()
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn asked(args: &[(&str, &str)]) -> Option<EarlierMessages> {
        let args = args.iter().map(|(k, v)| (k.to_string(), v.to_string()));
        EarlierMessages::of(&args.collect())
    }

    #[test]
    fn the_question_says_only_what_holds_for_the_chat() {
        let l10n = L10n::new("en");
        let all = [
            ("reason", "earlierMessagesNotSent"),
            ("agreement", "up-to-m4"),
            ("model", "Kestrel"),
            ("server", "Harbour"),
            ("serverHost", "chat.example.org"),
            ("documents", "true"),
            ("onlyTemporary", "true"),
        ];
        let few = asked(&all[..4]).unwrap();
        assert!(few.title(&l10n).contains("Harbour?"));
        let going = l10n.earlier_messages_message("Kestrel", "Harbour");
        assert!(going.starts_with("Kestrel runs on Harbour."), "{going}");
        let stays = l10n.earlier_messages_stays_temporary();
        assert_eq!(few.message(&l10n), format!("{going} {stays}"));

        let named = "Harbour (chat.example.org)";
        let going = l10n.earlier_messages_message("Kestrel", named);
        let documents = l10n.earlier_messages_documents();
        let many = asked(&all).unwrap();
        assert!(many.title(&l10n).contains(named));
        assert_eq!(many.message(&l10n), format!("{going} {documents}"));

        let sent = asked(&[
            all[0],
            all[1],
            all[2],
            all[3],
            ("documentsSent", "true"),
            all[6],
        ]);
        let going = l10n.earlier_messages_message("Kestrel", "Harbour");
        let documents = l10n.earlier_messages_documents_sent();
        assert_eq!(sent.unwrap().message(&l10n), format!("{going} {documents}"));

        let keeps = l10n.hermes_keeps_message();
        let along = asked(&[
            all[0],
            all[1],
            all[2],
            all[3],
            ("hermesKeeps", "true"),
            all[6],
        ]);
        assert_eq!(along.unwrap().message(&l10n), format!("{going} {keeps}"));
        let hermes = [("hermesKeeps", "true"), ("staysHere", "true")];
        let alone = asked(&[all[0], all[1], all[2], all[3], hermes[0], hermes[1]]).unwrap();
        assert_eq!(alone.title(&l10n), l10n.hermes_keeps_title("Harbour"));
        assert_eq!(alone.message(&l10n), keeps);
        assert_eq!(alone.goes_to(&l10n), keeps);

        assert_eq!(asked(&[("reason", "stopped"), ("agreement", "x")]), None);
    }
}
