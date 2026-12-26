//! What a temporary chat of a Direct or Apple model has not told the
//! account's server: the daemon refuses a turn that would send it there until
//! the person has said yes (`SendTurn.earlierMessages`).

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
    documents: bool,
    /// Every chat of the account is temporary: it goes without saying.
    only_temporary: bool,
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
            only_temporary: args.contains_key("onlyTemporary"),
        })
    }

    pub fn title(&self, l10n: &L10n) -> String {
        l10n.earlier_messages_title(&self.server)
    }

    /// Which model the turn is on, and that the chat's messages go to its
    /// server: also why waiting messages do not go.
    pub fn goes_to(&self, l10n: &L10n) -> String {
        l10n.earlier_messages_message(&self.model, &self.server)
    }

    pub fn message(&self, l10n: &L10n) -> String {
        let mut sentences = vec![self.goes_to(l10n)];
        if !self.only_temporary {
            sentences.push(l10n.earlier_messages_stays_temporary());
        }
        if self.documents {
            sentences.push(l10n.earlier_messages_documents());
        }
        sentences.join(" ")
    }
}

impl ChatStore {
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

        assert_eq!(asked(&[("reason", "stopped"), ("agreement", "x")]), None);
    }
}
