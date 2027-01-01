//! What a card says beside its question: whose it is, how many wait, and how its answer
//! goes. A card that leaves keeps it as it was drawn, though nobody waits any more: a line
//! less, and the rest of it would jump.

use super::*;

#[derive(Clone)]
pub(super) struct Around {
    /// The chat it came from: its id and name.
    chat: Option<(String, String)>,
    alert: Option<String>,
    /// How many wait, where that is said.
    queue: Option<usize>,
    note: Option<String>,
    answering: bool,
    /// Folded to the answer given, the card says how that goes itself.
    folded: Option<folded::Folded>,
}

impl ApprovalsView {
    /// What stands around the card for `top` now.
    pub(super) fn around(&self, top: &UiRequest, l10n: &L10n, cx: &App) -> Around {
        let (count, answering, error, hermes_failed) = self.at(cx, |u, place| {
            (
                u.count_at(place),
                u.answering.contains(&top.request_id),
                u.error
                    .clone()
                    .filter(|_| u.error_for.as_deref() == Some(top.request_id.as_str())),
                u.hermes_failed.get(&top.request_id).cloned(),
            )
        });
        let kind = card(top);
        // A paused LibreChat reply's card shows its place among the calls
        // or questions the reply paused on instead.
        let stepped = matches!(
            &kind,
            Card::LibreChatTool(LibreChatTool {
                progress: Some(_),
                ..
            }) | Card::LibreChatQuestion(LibreChatQuestion {
                progress: Some(_),
                ..
            })
        );
        let folded = self.fold(top, answering, l10n, cx);
        let failed = matches!(kind, Card::Hermes { .. })
            && top.detail.get(conduit_protocol::ui_request_detail::FAILED)
                == Some(&serde_json::Value::Bool(true));
        Around {
            chat: self.chat_of(top, cx),
            alert: held_back_words(&top.detail, l10n)
                .or_else(|| failed.then(|| l10n.libre_chat_answer_failed()))
                .filter(|_| folded.is_none()),
            queue: Some(count).filter(|count| *count > 1 && !stepped),
            answering,
            note: if folded.is_some() {
                None
            } else if answering {
                Some(l10n.prompt_answer_sending())
            } else if let Some(error) = hermes_failed {
                Some(hermes_answer_failed(&kind, error.as_ref(), l10n))
            } else {
                error.map(|_| l10n.desktop_approval_failed())
            },
            folded,
        }
    }

    /// The card for `top`: folded, or open with all it asks.
    pub(super) fn drawn_as(
        &mut self,
        top: &UiRequest,
        around: &Around,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> ApprovalCard {
        match around.folded.clone() {
            Some(folded) => self.folded_card(top, folded, l10n, cx).room(self.room),
            None => self.card_for(top, l10n, window, cx),
        }
    }

    /// Whether the answer to `id` is on its way. It was for a card that leaves, which
    /// goes as it stood then, its buttons out.
    pub(super) fn is_answering(&self, id: &str, cx: &App) -> bool {
        let requests = self.stores.ui_requests.read(cx);
        let waits = requests.queue.iter().any(|r| r.request_id == id);
        requests.answering.contains(id)
            || !waits
                && (self.last.as_ref())
                    .is_some_and(|(last, around)| last.request_id == id && around.answering)
    }

    pub(super) fn with_around(&self, mut card: ApprovalCard, around: Around) -> ApprovalCard {
        if let Some((_, name)) = around.chat.as_ref().filter(|_| self.without_chats) {
            card = card.from_unopened(name.clone());
        } else if let Some((id, name)) = around.chat {
            let navigation = self.stores.navigation.clone();
            card = card.from(name, move |_, _, cx| {
                navigation.update(cx, |n, cx| n.open(id.clone(), cx))
            });
        }
        if let Some(why) = around.alert {
            card = card.alert(why);
        }
        if let Some(count) = around.queue {
            card = card.queue(1, count);
        }
        if let Some(note) = around.note {
            card = card.note(note);
        }
        card
    }
}
