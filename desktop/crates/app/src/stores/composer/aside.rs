//! What comes from outside (a Shortcut, a link, shared files, a handoff) is a
//! composition of its own in New Chat. The draft that was there is put aside
//! whole, as [`ComposerStore::take_draft`] takes one, and comes back once that
//! composition was sent, emptied, or left for New Chat.
//!
//! New Chat's stored draft stays as it is meanwhile (it counts as not known, so
//! nothing is written over it), with one exception: words from outside that the
//! user changed are stored in front of it, to outlive the app.

use conduit_protocol::ModelOptionsDto;

use super::kept_model::WordsFor;
use super::lasting::Held;
use super::new_chat_model::{ModelFrom, OwnModel, Said};
use super::settings::Asked;
use super::*;

/// What is put aside is always New Chat's, in no folder.
pub(super) static NEW_CHAT: DraftKey = DraftKey {
    chat_id: None,
    folder_id: None,
};

/// New Chat's draft while something from outside has the box, and after that
/// was sent, until New Chat is shown again.
pub(super) struct Aside {
    /// Its words. While it is [`Self::unread`], those typed over it, if any.
    text: Option<DraftWords>,
    pub(super) used: OneShot,
    /// Its own settings.
    settings: new_chat::NewChatSettings,
    /// The model shown with it, named or not.
    shown: Option<String>,
    /// What is stored for it, with words from outside in front of it or
    /// without.
    saved: DraftWords,
    alone: DraftWords,
    /// The words from outside are stored in front of it: what is beside them is
    /// then too.
    in_front: bool,
    /// It was put aside in a temporary chat: nothing more of it is stored.
    temporary: bool,
    /// The stored draft is being read, or could not be and is asked for again.
    unread: bool,
    /// There is none to store it in.
    unknown: bool,
    /// When it was put aside, in milliseconds since the epoch.
    at: i64,
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_millis() as i64)
}

impl Aside {
    fn unread(&self) -> bool {
        self.unread && !self.unknown
    }
}

/// The settings of a composition that waits, and the model shown with it.
type Waiting<'a> = (&'a mut new_chat::NewChatSettings, Option<&'a str>);

/// The composition from outside, until it is sent or ends.
#[derive(Default)]
pub(super) struct Outside {
    /// The words and what is beside them, as they came in. None: not all in,
    /// or it has an earlier one's words too.
    came: Option<(String, Vec<String>)>,
    /// Its words as the user changed them, while the draft they are to be stored
    /// with is unread.
    waits: Option<DraftWords>,
    /// The text that came last, and the words in the box with it.
    last: (String, String),
    /// Its words and their mentions while another chat is shown.
    left: (String, Vec<ComposerMentionDto>),
    /// Its own settings, while another chat is shown, and the model shown with
    /// it.
    settings: Option<new_chat::NewChatSettings>,
    shown: Option<String>,
    /// It was left in a temporary chat.
    temporary: bool,
}

/// What a request brings belongs to the new chat it opened: to its draft, or to
/// what came in over it since, while no fresh request came after it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct RequestTicket {
    draft: CompositionTicket,
    fresh: u64,
}

impl OneShot {
    /// Whether it was taken in the account `other` was.
    pub fn same_account(&self, other: &OneShot) -> bool {
        self.scope == other.scope
    }
}

impl ComposerStore {
    /// The composer shows New Chat (in no folder), temporary or not.
    fn in_new_chat(&self) -> bool {
        self.new_chat_folder.is_none() && self.draft.as_ref().is_none_or(|k| k.chat_id.is_none())
    }

    /// Whether the composition shown came from outside.
    pub fn from_outside(&self) -> bool {
        self.outside.is_some() && self.in_new_chat()
    }

    /// The message shown takes the recordings begun after this along as it is
    /// sent: older ones belong to the draft put aside. None: all of them.
    pub fn takes_recordings_after(&self) -> Option<i64> {
        let aside = self.aside.as_ref().filter(|_| self.from_outside());
        aside.map(|aside| aside.at)
    }

    /// What the box holds beside its words.
    fn beside_the_words(&self) -> Vec<String> {
        let files = self.attachments.iter().map(|a| format!("f{}", a.local_id));
        let knowledge = self.knowledge.iter().map(|k| format!("k{}", k.id));
        let context = self.context.iter().map(|c| format!("c{}", c.id));
        let models = self.mention.iter().chain(&self.compare_with);
        files
            .chain(knowledge)
            .chain(context)
            .chain(models.map(|m| format!("m{}", m.id)))
            .collect()
    }

    /// Something comes in from outside, over `text` and its `mentions`. True
    /// when it has the box for itself; false when an earlier one, not sent
    /// yet, stays in the box with it.
    pub fn begin_outside(
        &mut self,
        text: &str,
        mentions: Vec<ComposerMentionDto>,
        cx: &mut Context<Self>,
    ) -> bool {
        if self.from_outside() {
            if !self.outside_ends(false, text) {
                self.outside = Some(Outside::default());
                return false;
            }
            self.start_over(cx);
            self.no_settings();
            // A handoff's model went with its message.
            let own = self.own_model();
            if own.is_some_and(|own| own.from == ModelFrom::Handoff) {
                self.outside_is_on_the_drafts();
                self.ask_shown_models_options(cx);
            }
        } else {
            let read = self.draft_reading.is_none();
            let words = DraftWords::new(text, &mentions);
            if let Some(key) = self.draft.clone()
                && read
                && !self.draft_unknown
                && self.may_store(text)
                && words != self.draft_saved
            {
                self.save_now(&key, words.clone(), cx);
                self.draft_saved = words.clone();
            }
            self.outside_takes_own();
            self.aside = Some(Aside {
                text: read.then_some(words),
                settings: self.no_settings(),
                shown: self.selected_model().map(|m| m.id.clone()),
                alone: self.draft_saved.clone(),
                saved: std::mem::take(&mut self.draft_saved),
                in_front: false,
                temporary: self.temporary,
                unread: !read || self.draft_unknown,
                unknown: self.draft.is_none(),
                at: now_ms(),
                used: self.take_draft(cx).with_mentions(mentions),
            });
            self._draft = None;
            self._draft_read = None;
            self.draft_unknown = true;
            self.end_draft_read(cx);
            if self.aside.as_ref().is_some_and(Aside::unread) {
                self.read_aside(cx);
            }
        }
        self.outside = Some(Outside::default());
        // It has settings of its own: none.
        self.follow_model_options(cx);
        true
    }

    /// The stored draft, for the one put aside before it was read: asked for until
    /// it is, and then above what was typed over it.
    fn read_aside(&mut self, cx: &mut Context<Self>) {
        self._draft_read = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                for wait in std::iter::once(Duration::ZERO).chain(owed::waits()) {
                    cx.background_executor().timer(wait).await;
                    let asked = this.update(cx, |s, cx| {
                        let unread = s.aside.as_ref().is_some_and(Aside::unread);
                        let key = s.draft.clone().filter(|_| unread)?;
                        Some(s.get_draft(&key, cx))
                    });
                    let Ok(Some(call)) = asked else {
                        return;
                    };
                    let draft = match call.await {
                        Ok(draft) => draft,
                        Err(e) => {
                            log::warn!("drafts.get: {e}");
                            continue;
                        }
                    };
                    let _ = this.update(cx, |s, cx| s.aside_was_read(draft, cx));
                    return;
                }
            },
        ));
    }

    fn aside_was_read(&mut self, draft: DraftWords, cx: &mut Context<Self>) {
        let Some(aside) = &mut self.aside else {
            return;
        };
        let typed = aside.text.take().unwrap_or_default();
        let whole = owed::joined(draft.clone(), typed);
        aside.alone = match aside.temporary {
            true => draft.clone(),
            false => whole.clone(),
        };
        (aside.text, aside.saved) = (Some(whole), draft);
        aside.unread = false;
        // Changed words from outside are stored as their wait ends.
        if self._draft.is_none() {
            self.store_with_aside("", cx);
        }
    }

    /// Its words changed: stored 400 ms after they last did, as a draft's.
    pub(super) fn outside_changed(&mut self, text: &str, cx: &mut Context<Self>) {
        self.outside_waits(text);
        let text = text.to_string();
        self._draft = Some(Typing {
            words: None,
            unread: false,
            _save: cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                cx.background_executor()
                    .timer(Duration::from_millis(400))
                    .await;
                // Again while the draft it goes in front of is still read.
                while this
                    .update(cx, |s, _| s.aside.as_ref().is_some_and(Aside::unread))
                    .is_ok_and(|unread| unread)
                {
                    cx.background_executor()
                        .timer(Duration::from_millis(400))
                        .await;
                }
                let _ = this.update(cx, |s, cx| s.store_with_aside(&text, cx));
            }),
        });
    }

    /// [`Self::outside_changed`] without its wait.
    pub(super) fn save_outside(&mut self, text: &str, cx: &mut Context<Self>) {
        self.outside_waits(text);
        if !self.aside.as_ref().is_some_and(Aside::unread) {
            self._draft = None;
            self.store_with_aside(text, cx);
        }
    }

    /// The box holds `text` from outside: kept for [`Self::unstored_aside`].
    fn outside_waits(&mut self, text: &str) {
        let waits = self.box_words(text);
        if let Some(outside) = &mut self.outside {
            let as_it_came = outside.came.as_ref().is_some_and(|(came, _)| came == text);
            outside.waits = (!as_it_came).then_some(waits);
        }
    }

    /// The words that wait for a draft put aside unread, for when the window or the
    /// account goes before it is read: those from outside that the user changed, but
    /// for a temporary chat's, and those typed over it.
    pub(super) fn unstored_aside(&self) -> impl Iterator<Item = DraftWords> {
        let aside = self.aside.as_ref().filter(|aside| aside.unread());
        let shown = self.from_outside();
        let outside = self.outside.as_ref().filter(|outside| {
            let temporary = if shown {
                self.temporary
            } else {
                outside.temporary
            };
            aside.is_some() && !temporary
        });
        let typed = aside.filter(|aside| !aside.temporary);
        let words = [
            outside.and_then(|outside| outside.waits.clone()),
            typed.and_then(|aside| aside.text.clone()),
        ];
        words
            .into_iter()
            .flatten()
            .filter(|words| !words.trim().is_empty())
    }

    /// Stores the draft put aside, behind `text` from outside when the user
    /// changed that.
    fn store_with_aside(&mut self, text: &str, cx: &mut Context<Self>) {
        let (Some(aside), Some(outside), Some(key)) =
            (&self.aside, &self.outside, self.draft.clone())
        else {
            return;
        };
        if aside.unknown || aside.unread || !self.may_store(text) {
            return;
        }
        let Some(typed) = &aside.text else {
            return;
        };
        let draft = if self.temporary { &aside.alone } else { typed };
        let words = self.box_words(text);
        let as_it_came = outside.came.as_ref().is_some_and(|(came, _)| came == text);
        let in_front = !as_it_came && !text.trim().is_empty();
        let row = match (in_front, draft.is_empty()) {
            (false, _) => draft.clone(),
            (true, true) => words,
            (true, false) => words.above(draft.clone()),
        };
        let changed = row != aside.saved;
        // First: whose model goes along with the words depends on it.
        let aside = self.aside.as_mut().expect("just read");
        (aside.saved, aside.in_front) = (row.clone(), in_front);
        if changed {
            self.save_now(&key, row, cx);
        }
        // What is beside the words is stored with them, or no more.
        cx.notify();
    }

    /// The composition from outside goes to a temporary chat: nothing of it is
    /// stored from now on, also not what was. The draft put aside stays.
    pub(super) fn take_outside_along(&mut self, cx: &mut Context<Self>) {
        self._draft = None;
        self.store_with_aside("", cx);
    }

    /// All of what came in is in the box, `text` with it.
    pub fn outside_landed(&mut self, text: &str) {
        let beside = self.beside_the_words();
        if let Some(outside) = &mut self.outside {
            outside.came = Some((text.to_string(), beside));
            outside.waits = None;
        }
    }

    /// `text` came in, and the box says `words` with it.
    pub fn outside_said(&mut self, text: &str, words: &str) {
        if let Some(outside) = &mut self.outside {
            outside.last = (text.to_string(), words.to_string());
        }
    }

    /// Whether `text` is what came in last, and nobody changed the `words` in
    /// the box since: it is one request, whatever was put beside them.
    pub fn outside_said_last(&self, text: &str, words: &str) -> bool {
        let outside = self.outside.as_ref().filter(|_| self.from_outside());
        outside.is_some_and(|o| !text.is_empty() && o.last.0 == text && o.last.1 == words)
    }

    /// What is in the box from outside stays there when more comes in, as if it
    /// had been changed.
    pub fn keep_outside(&mut self) {
        if let Some(outside) = &mut self.outside {
            outside.came = None;
        }
    }

    /// Whether the words from outside are all that New Chat's stored draft holds: they
    /// are in front of an empty one.
    pub(super) fn outside_is_the_draft(&self) -> bool {
        let text = self.aside.as_ref().and_then(|aside| aside.text.as_ref());
        self.outside_is_stored() && text.is_some_and(|text| text.trim().is_empty())
    }

    /// Whether the words from outside are stored ([`Self::store_with_aside`]).
    pub(super) fn outside_is_stored(&self) -> bool {
        self.outside.is_some() && self.aside.as_ref().is_some_and(|aside| aside.in_front)
    }

    /// Whether the composition from outside that waits was left in a temporary
    /// chat.
    pub(super) fn outside_was_temporary(&self) -> bool {
        self.outside.as_ref().is_some_and(|left| left.temporary)
    }

    pub(super) fn aside_was_temporary(&self) -> bool {
        self.aside.as_ref().is_some_and(|aside| aside.temporary)
    }

    pub(super) fn has_aside(&self) -> bool {
        self.aside.is_some()
    }

    pub(super) fn aside_is_read(&self) -> bool {
        (self.aside.as_ref()).is_some_and(|aside| !aside.unread && !aside.unknown)
    }

    pub(super) fn aside_held(&self) -> Option<(&DraftKey, Held<'_>)> {
        let aside = self.aside.as_ref()?;
        Some((&NEW_CHAT, (&aside.used).into()))
    }

    /// The draft put aside, if that is `key`'s.
    pub(super) fn aside_of(&mut self, key: &DraftKey) -> Option<&mut OneShot> {
        let aside = self.aside.as_mut().filter(|_| *key == NEW_CHAT)?;
        Some(&mut aside.used)
    }

    /// The model a handoff suggests, for its composition alone: New Chat's
    /// pick stays.
    pub fn suggest_model(&mut self, id: &str, cx: &mut Context<Self>) {
        self.choose_own(WordsFor::Model(OwnModel {
            id: id.to_string(),
            from: ModelFrom::Handoff,
            said: Said::Chosen,
        }));
        self.own_model_changed(cx);
    }

    /// Whether the composition from outside, with `text` in the box, gives
    /// way to the draft: once it is empty, and for `new_chat` also when
    /// nobody changed it.
    pub fn outside_ends(&self, new_chat: bool, text: &str) -> bool {
        let Some(outside) = self.outside.as_ref().filter(|_| self.from_outside()) else {
            return false;
        };
        let beside = self.beside_the_words();
        let untouched = outside
            .came
            .as_ref()
            .is_some_and(|(words, came)| words == text && *came == beside);
        let empty = text.is_empty()
            && self.attachments.is_empty()
            && self.knowledge.is_empty()
            && self.context.is_empty();
        empty || new_chat && untouched
    }

    /// The composition from outside goes, and the draft is back.
    pub fn end_outside(&mut self, cx: &mut Context<Self>) {
        self.store_with_aside("", cx);
        self.outside = None;
        self.discard_message(cx);
        self.show_new_chat(cx);
        self.put_unsent_back(cx);
        self.ask_shown_models_options(cx);
    }

    /// Files and Send wait for what the model shown now takes.
    pub(super) fn ask_shown_models_options(&mut self, cx: &mut Context<Self>) {
        // Pending: asked for the model that has gone, whose answer is dropped.
        if self.route_pending || !self.options_answered() {
            self.refresh_options(cx);
            self.follow_model_options(cx);
        }
    }

    /// Its chat was made: the draft waits for New Chat.
    pub(super) fn outside_sent(&mut self, cx: &mut Context<Self>) {
        if self.from_outside() {
            self.store_with_aside("", cx);
        }
        self.outside = None;
    }

    /// Another chat is shown instead: what is left of it stays, for New Chat.
    pub(super) fn leave_outside(&mut self, text: &str, cx: &mut Context<Self>) {
        if !self.from_outside() {
            return;
        }
        self.outside_waits(text);
        self.store_with_aside(text, cx);
        if self.outside_ends(false, text) {
            self.outside = None;
        } else {
            let settings = self.no_settings();
            let shown = self.selected_model().map(|m| m.id.clone());
            let temporary = self.temporary;
            if let Some(outside) = &mut self.outside {
                outside.temporary = temporary;
                outside.left.0 = text.to_string();
                (outside.settings, outside.shown) = (Some(settings), shown);
            }
            cx.emit(ComposerEvent::OutsideLeft);
        }
    }

    /// The mentions in the words from outside, as they were left.
    pub fn left_mentions(&self) -> Option<Vec<ComposerMentionDto>> {
        let outside = self.outside.as_ref().filter(|_| self.from_outside());
        outside.map(|outside| outside.left.1.clone())
    }

    pub fn leave_mentions(&mut self, mentions: Vec<ComposerMentionDto>) {
        if let Some(outside) = &mut self.outside {
            outside.left.1 = mentions;
        }
    }

    /// New Chat is shown again, with the draft that was put aside or the
    /// composition from outside. False: neither, its stored draft is read.
    pub(super) fn show_new_chat(&mut self, cx: &mut Context<Self>) -> bool {
        if !self.in_new_chat() {
            return false;
        }
        if let Some(outside) = &mut self.outside {
            self.draft_unknown = true;
            if let Some(settings) = outside.settings.take() {
                self.new_chat = settings;
            }
            cx.emit(ComposerEvent::DraftBack(outside.left.0.clone(), vec![]));
            if self.aside.as_ref().is_some_and(Aside::unread) {
                self.read_aside(cx);
            }
            self.ask_what_is_back(cx);
            return true;
        }
        let Some(mut aside) = self.aside.take() else {
            return false;
        };
        self.draft_round = aside.used.draft;
        self.draft_saved = aside.saved;
        let unread = aside.unread || aside.unknown;
        self.draft_unknown = unread;
        self.new_chat = aside.settings;
        // The words have them, too.
        aside.used.mentions.clear();
        self.put_draft(aside.used, cx);
        self.ask_what_is_back(cx);
        cx.notify();
        match aside.text {
            Some(words) => {
                let (text, mentions) = words.into_parts();
                cx.emit(ComposerEvent::DraftBack(text, mentions))
            }
            None => cx.emit(ComposerEvent::DraftBack(String::new(), vec![])),
        }
        // Not read before: it goes in front of the words that are back.
        if unread && let Some(key) = self.draft.clone() {
            self.read_draft(key, cx);
        }
        true
    }

    /// What the model offers what is back. Its effort can have been answered
    /// while it waited, and a read for what was shown can still be on its way.
    fn ask_what_is_back(&mut self, cx: &mut Context<Self>) {
        self.ask_kept_model(cx);
        self.refresh_model_options(cx);
        self.follow_model_options(cx);
    }

    /// The draft put aside, and the composition from outside while another chat
    /// is shown.
    fn waiting(&mut self) -> impl Iterator<Item = Waiting<'_>> {
        let aside = self.aside.iter_mut();
        let outside = self.outside.iter_mut();
        aside
            .map(|a| (&mut a.settings, a.shown.as_deref()))
            .chain(outside.filter_map(|o| Some((o.settings.as_mut()?, o.shown.as_deref()))))
    }

    /// The answer to an effort `asked` for a composition that waits since, with
    /// the same model: its own settings take it. What the model offers is read
    /// again when it is back.
    pub(super) fn effort_for_waiting(
        &mut self,
        asked: &Asked,
        pick: Turn,
        answer: Result<ModelOptionsDto, RpcError>,
        cx: &mut Context<Self>,
    ) {
        if !self.asked_here(asked) {
            return;
        }
        let Some((settings, _)) = self
            .waiting()
            .find(|(settings, shown)| settings.has(pick) && asked.is_for(*shown))
        else {
            return;
        };
        match answer {
            Ok(options) => {
                if let Some(draft) = &options.draft {
                    settings.picked(pick, draft);
                }
            }
            Err(e) => {
                log::warn!("models.setReasoningEffort: {e}");
                if !settings.overtaken(pick) {
                    cx.emit(ComposerEvent::ControlNotSaved(e.to_string()));
                }
            }
        }
    }

    /// The settings `sent` with a message of a composition that waits went with
    /// it.
    pub(super) fn waiting_taken(&mut self, sent: Turn) {
        for (settings, _) in self.waiting() {
            settings.taken(sent);
        }
    }

    /// Another account: the draft put aside goes, and the daemon lets go of
    /// the files it holds for it.
    pub(super) fn drop_aside(&mut self, cx: &mut Context<Self>) {
        self.outside = None;
        if let Some(aside) = self.aside.take() {
            let held = aside.used.attachments.iter();
            self.release_held_ids(held.filter_map(Attachment::held_id).collect(), cx);
        }
    }

    /// `words` are stored again for the draft put aside, if that is `ticket`'s.
    pub(super) fn stored_aside(&mut self, ticket: CompositionTicket, words: &DraftWords) -> bool {
        let aside = self.aside.as_mut();
        let Some(aside) = aside.filter(|aside| aside.used.draft == ticket.round) else {
            return false;
        };
        (aside.saved, aside.alone) = (words.clone(), words.clone());
        aside.in_front = false;
        true
    }

    /// The draft's own ticket, while something from outside has the box too.
    fn draft_ticket(&self) -> CompositionTicket {
        let aside = self.aside.as_ref().filter(|_| self.from_outside());
        CompositionTicket {
            round: aside.map_or(self.draft_round, |aside| aside.used.draft),
            ..self.ticket()
        }
    }

    pub fn request_ticket(&self) -> RequestTicket {
        RequestTicket {
            draft: self.draft_ticket(),
            fresh: self.fresh_requests,
        }
    }

    /// Another new chat is begun while the last one's first message is on its
    /// way. That took its own settings with it, but not what is typed since.
    pub fn begin_beside_first(&mut self, cx: &mut Context<Self>) {
        self.new_round();
        self.no_settings();
        self.follow_model_options(cx);
    }

    /// Whether `ticket`'s composition is shown, or put aside for now.
    pub fn keeps(&self, ticket: CompositionTicket) -> bool {
        let aside = self.aside.as_ref().map(|aside| aside.used.draft);
        self.holds(ticket) || ticket.scope == self.scope && aside == Some(ticket.round)
    }

    /// Whether an unsent message for `key`'s chat has a composition to go back
    /// to, which `used` is then for: its own, the chat's when that is `shown`,
    /// or New Chat's, put aside or not. Words of a `temporary` chat go into no
    /// composition that is stored.
    pub fn finds_back(
        &self,
        key: &DraftKey,
        shown: bool,
        temporary: bool,
        used: &mut OneShot,
    ) -> bool {
        if !self.takes_back(used) {
            return false;
        }
        let new_chat = key.chat_id.is_none();
        if new_chat && self.keeps(self.goes_back_to(used)) {
            return true;
        }
        let aside = (self.aside.as_ref()).filter(|_| new_chat && key.folder_id.is_none());
        used.draft = if shown {
            self.draft_round
        } else if temporary && !self.temporary {
            return false;
        } else if new_chat && self.draft.as_ref() == Some(key) {
            self.draft_ticket().round
        } else if let Some(aside) = aside.filter(|_| !temporary) {
            aside.used.draft
        } else {
            return false;
        };
        true
    }

    /// A refused message is back in the box. In a draft it never was, it adds
    /// what it had, but its models were chosen for it alone.
    pub fn put_refused(&mut self, mut used: OneShot, cx: &mut Context<Self>) {
        if used.from_outside && !self.from_outside() {
            (used.mention, used.compare_with) = (None, vec![]);
            for item in std::mem::take(&mut used.knowledge) {
                self.add_knowledge(item, cx);
            }
            for item in std::mem::take(&mut used.context) {
                self.add_context(item, cx);
            }
        }
        self.put_draft(used, cx);
    }

    /// The composition a refused message goes back to: its own, or the draft
    /// when what came from outside has gone.
    pub fn goes_back_to(&self, used: &OneShot) -> CompositionTicket {
        let gone = used.from_outside && used.draft != self.draft_round;
        let draft = match &self.aside {
            Some(aside) => Some(aside.used.draft),
            None => self.in_new_chat().then_some(self.draft_round),
        };
        CompositionTicket {
            scope: used.scope,
            round: draft.filter(|_| gone).unwrap_or(used.draft),
        }
    }
}
