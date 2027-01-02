//! One transcript row each: the user's messages (right-aligned bubbles,
//! edited in place) and the answers (typed blocks, then the action row).
//!
//! Every message is a labelled `Role::Article` carrying its text (a bare
//! TextView is invisible to VoiceOver). Actions:
//!
//! * answers: the message actions ([`super::actions`]: Copy, Regenerate,
//!   Retry Without Reasoning Effort, Merge Responses, Info, Branch in New
//!   Chat, Share and Delete, inline or in More as Settings › Chat says),
//!   Regenerate With, Copy as Markdown and the thumbs (`turns.rate`) in
//!   More, the version arrows and their list (`n / N`, switching the
//!   chat's branch on the server), and the sources pill once finished;
//!   a Compare Models answer draws each model's answer as a column, with
//!   Continue from Here on the others, and a merged response under them;
//! * questions: copy, edit in place (`turns.edit`), their versions, and
//!   Delete in More.
//!
//! The action row shows on hover, and always under the newest answer; it
//! is drawn transparent otherwise, so VoiceOver still reaches it.

use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::{IconName, icon};
use conduit_components::motion::{self, Crossfade, Reduced, Reveal, Tween, specs};
use conduit_components::theme::{ConduitTheme, with_alpha};
use conduit_components::views::focus::{ControlExt as _, RadioGroupExt as _, radio_option_id};
use conduit_components::views::kit::IconButton;
use conduit_protocol::{ChatSourceDto, MessageBlockKind};
use gpui_kit::component::input::{InputEvent, Textarea, TextareaState};
use gpui_kit::component::text::TextViewState;
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, ClipboardItem, Context, ElementId, Entity, EntityInputHandler as _,
    FontWeight, Role, SharedString, Subscription, Transformation, WeakEntity, Window, div,
    percentage, px, relative,
};

use super::actions::{MessageAction, RowCommand, RowContext, RunRowCommand};
use super::answer_lines;
use super::blocks::{ACTIVITY_GAP, error_text, file_list, spinner};
use super::lazy_chunk::ChunkPlace;
use super::markdown::chat_text_of;
use super::pace::Pace;
use crate::copy_turn::CopyTurn;
use crate::l10n::ActiveL10n as _;
use crate::stores::chat::{
    AnswerGroup, ChatAction, ChatStore, CompareColumn, Role as MessageRole, RowItem, words_of,
};
use crate::stores::composer::ComposerStore;
use crate::views::chat_pane::ChatPane;
use crate::views::proxy_sign_in_again::Way;
use crate::views::quick_ask::QuickAskView;
use queued::{QueuedAction, queued_actions, queued_said};
pub use queued::{queued_announcement, queued_words};

/// The view a row reports to: the "Copied" toast and follow-up questions.
#[derive(Clone)]
pub enum RowSink {
    /// The main window's chat pane.
    Pane(WeakEntity<ChatPane>),
    /// The Quick Ask window.
    QuickAsk(WeakEntity<QuickAskView>),
    /// Nothing (fixtures).
    None,
}

impl RowSink {
    /// The window an action ran in.
    pub(super) fn of(
        pane: &Option<WeakEntity<ChatPane>>,
        quick_ask: &Option<WeakEntity<QuickAskView>>,
    ) -> Self {
        match (pane, quick_ask) {
            (Some(p), _) => Self::Pane(p.clone()),
            (None, Some(q)) => Self::QuickAsk(q.clone()),
            (None, None) => Self::None,
        }
    }

    /// Something was copied.
    pub fn copied(&self, cx: &mut App) {
        match self {
            Self::Pane(p) => {
                let _ = p.update(cx, |p, cx| p.notify_copied(cx));
            }
            Self::QuickAsk(q) => {
                let _ = q.update(cx, |q, cx| q.notify_copied(cx));
            }
            Self::None => {}
        }
    }

    /// There was nothing to copy.
    fn nothing_to_copy(&self, cx: &mut App) {
        match self {
            Self::Pane(p) => {
                let _ = p.update(cx, |p, cx| p.notify_nothing_to_copy(cx));
            }
            Self::QuickAsk(q) => {
                let words = cx.l10n().desktop_nothing_to_copy();
                let _ = q.update(cx, |q, cx| q.say(words, cx));
            }
            Self::None => {}
        }
    }

    /// The window's stores.
    pub fn stores(&self, cx: &App) -> Option<crate::stores::Stores> {
        match self {
            Self::Pane(p) => Some(p.upgrade()?.read(cx).stores().clone()),
            Self::QuickAsk(q) => Some(q.upgrade()?.read(cx).stores().clone()),
            Self::None => None,
        }
    }

    /// Whether `store`'s chat is the one open there.
    pub fn has_open(&self, store: &WeakEntity<ChatStore>, cx: &App) -> bool {
        match self {
            Self::Pane(p) => p.upgrade().is_some_and(|p| p.read(cx).has_open(store, cx)),
            Self::QuickAsk(q) => q.upgrade().is_some_and(|q| {
                (q.read(cx).chat.as_ref()).is_some_and(|chat| chat.store.downgrade() == *store)
            }),
            Self::None => false,
        }
    }

    /// Sends `text`, a follow-up question, alone: what the composer holds stays
    /// for the person's own next message.
    pub fn send(&self, text: String, window: &mut Window, cx: &mut App) {
        match self {
            Self::Pane(p) => {
                let _ = p.update(cx, |p, cx| p.send_suggestion(text, window, cx));
            }
            Self::QuickAsk(q) => {
                let _ = q.update(cx, |q, cx| q.send_suggestion(text, window, cx));
            }
            Self::None => {}
        }
    }

    /// Whether [`Self::send_alone`] sends now.
    pub fn takes_words(&self, cx: &App) -> bool {
        match self {
            Self::Pane(p) => p.upgrade().is_some_and(|p| p.read(cx).takes_words(cx)),
            Self::QuickAsk(q) => q.upgrade().is_some_and(|q| q.read(cx).takes_words(cx)),
            Self::None => false,
        }
    }

    /// [`Self::send`], or nothing at all where it can't go out now. What it gives
    /// says whether the chat took it.
    pub fn send_alone(
        &self,
        text: String,
        window: &mut Window,
        cx: &mut App,
    ) -> Option<gpui_kit::Task<bool>> {
        match self {
            Self::Pane(p) => p.update(cx, |p, cx| p.send_alone(text, window, cx)),
            Self::QuickAsk(q) => q.update(cx, |q, cx| q.send_alone(text, window, cx)),
            Self::None => return None,
        }
        .ok()
        .flatten()
    }
}

/// What a row acts through.
#[derive(Clone)]
pub struct RowHost {
    pub store: WeakEntity<ChatStore>,
    pub pane: RowSink,
    /// The active account's id, for `/files`.
    pub server_id: Option<String>,
    /// The models on offer, to name an answer's model by its name rather
    /// than its id (a Direct model's id is an opaque key).
    pub composer: Option<WeakEntity<ComposerStore>>,
}

impl RowHost {
    /// The models Regenerate With offers, by id and name.
    pub fn models(&self, cx: &App) -> Vec<(String, String)> {
        self.composer
            .as_ref()
            .and_then(WeakEntity::upgrade)
            .and_then(|c| {
                c.read(cx)
                    .models
                    .as_ref()
                    .map(crate::stores::composer::regenerate_with_models)
            })
            .unwrap_or_default()
    }

    /// The name an answer's header shows: the core's (`named`). Until its
    /// turn has started there is none, and it is the one the picker gives the
    /// `model` asked.
    pub fn model_name(&self, named: Option<&str>, model: Option<&str>, cx: &App) -> String {
        if let Some(name) = named {
            return name.to_string();
        }
        let model = model.unwrap_or_default();
        let composer = self.composer.as_ref().and_then(WeakEntity::upgrade);
        let picked = composer
            .as_ref()
            .and_then(|c| crate::stores::composer::find_model(c.read(cx).models.as_ref()?, model));
        picked.map_or(model, |m| &m.name).to_string()
    }

    /// The account has notes (the composer's `ComposerOptions.notes`).
    pub fn notes(&self, cx: &App) -> bool {
        self.composer
            .as_ref()
            .and_then(WeakEntity::upgrade)
            .is_some_and(|c| c.read(cx).options.notes)
    }

    /// The chat talks to a coding agent (the composer's
    /// `ComposerOptions.agentChat`).
    pub fn agent_chat(&self, cx: &App) -> bool {
        self.composer
            .as_ref()
            .and_then(WeakEntity::upgrade)
            .is_some_and(|c| c.read(cx).agent_chat())
    }
}

/// Per-row flags from the chat.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct RowFlags {
    /// Edit and rate apply (a stored chat, nothing streaming).
    pub can_branch: bool,
    /// Regenerate applies (a temporary chat too, nothing streaming).
    pub can_run_again: bool,
    /// Follow-ups are offered (never in a read-only chat).
    pub can_follow_up: bool,
    /// A message waits in the chat's queue, or in its gateway's.
    pub message_waits: bool,
    /// The chat's own list of models isn't there yet, so no message can go.
    pub awaits_models: bool,
    /// What the chat offers (fork, delete, merge, branch, ...).
    pub abilities: conduit_protocol::ChatAbilities,
    /// A merge runs in the chat.
    pub merging: bool,
    /// Settings › Chat › Message Actions: the actions shown inline, in
    /// order, or `None` for Automatic.
    pub actions: Option<Vec<String>>,
    /// The answer being read aloud (its shown version's id), if any.
    pub reading: Option<String>,
    /// A Hermes session's chat: its answers are not rated, nor run again
    /// with another model (the agent is the model).
    pub hermes: bool,
    /// A card can sign in to the Hermes in use; else it opens its settings.
    pub hermes_sign_in: bool,
    /// A coding agent answers the chat (`ComposerOptions.agentChat`): Open
    /// WebUI takes only a new message at its end, so no answer is run
    /// again (Regenerate, Retry) and no message is edited.
    pub agent_chat: bool,
    /// The Open WebUI account's Interface settings (bubbles, your name,
    /// text direction, Markdown in your messages, code blocks, details).
    pub interface: conduit_protocol::InterfaceSettingsDto,
    /// The account has notes (`ComposerOptions.notes`): Save as Note.
    pub notes: bool,
}

mod flags;

/// The answer's More menu: rate it (`turns.rate`). Carries the chat's
/// store, so the app-wide handler ([`register_actions`]) reaches it
/// wherever focus is.
#[derive(Clone, Debug, PartialEq, gpui_kit::Action)]
#[action(namespace = conduit_chat, no_json)]
pub struct RateAnswer {
    pub store: WeakEntity<ChatStore>,
    pub key: String,
    pub rating: i64,
}

/// The answer's More menu: Rate This Answer…, the full rating sheet.
#[derive(Clone, Debug, PartialEq, gpui_kit::Action)]
#[action(namespace = conduit_chat, no_json)]
pub struct OpenRatingSheet {
    pub store: WeakEntity<ChatStore>,
    pub key: String,
}

/// The answer's More menu: copy its text with the Markdown formatting kept.
/// Carries where to say "Copied".
#[derive(Clone, Debug, PartialEq, gpui_kit::Action)]
#[action(namespace = conduit_chat, no_json)]
pub struct CopyAnswerMarkdown {
    /// What is copied when `stored` has no words of its own.
    pub markdown: String,
    /// The answer whose words as stored are copied, by its chat's store and
    /// its id; none copies `markdown` as it is (an error's details).
    pub stored: Option<(WeakEntity<ChatStore>, String)>,
    /// An answer of several messages: its parts, whose words as stored are
    /// copied, joined; none for one message.
    pub parts: Vec<String>,
    /// Copy with Thinking: the core's words for it, or none.
    pub with_thinking: bool,
    pub pane: Option<WeakEntity<ChatPane>>,
    pub quick_ask: Option<WeakEntity<QuickAskView>>,
}

/// Registers the rows' menu actions on the app.
pub fn register_actions(cx: &mut App) {
    super::actions::register(cx);
    super::speech_bar::register(cx);
    super::composer::register_actions(cx);
    cx.on_action(|a: &RateAnswer, cx| {
        let (key, rating) = (a.key.clone(), a.rating);
        let _ = a.store.update(cx, |s, cx| {
            if s.abilities().rate {
                s.rate(&key, rating, None, cx)
            }
        });
    });
    cx.on_action(|a: &OpenRatingSheet, cx| {
        super::rating_sheet::open(a.store.clone(), a.key.clone(), cx);
    });
    cx.on_action(|a: &CopyAnswerMarkdown, cx| {
        let sink = RowSink::of(&a.pane, &a.quick_ask);
        let Some((store, target)) = &a.stored else {
            copy_text(&a.markdown, &sink, cx);
            return;
        };
        let turn = CopyTurn::begin(cx);
        if a.with_thinking {
            let read = store.update(cx, |s, cx| s.answer_copy(target, &a.parts, true, cx));
            let (Ok(read), store) = (read, store.clone()) else {
                return;
            };
            cx.spawn(async move |cx| {
                let read = read.await;
                cx.update(|cx| match read {
                    _ if !turn.may_write(cx) => {}
                    Ok(text) => write_copy(&text, &sink, cx),
                    Err(e) => {
                        let _ = store.update(cx, |s, cx| s.failed(ChatAction::Copy, &e, cx));
                    }
                });
            })
            .detach();
            return;
        }
        let markdown = a.markdown.clone();
        super::actions::with_stored_text(store, target, &a.parts, markdown, cx, move |text, cx| {
            cx.update(|cx| {
                if turn.may_write(cx) {
                    write_copy(&text, &sink, cx);
                }
            });
        });
    });
}

/// An answer as Markdown: its words as drawn ([`words_of`]).
pub fn answer_markdown(item: &RowItem) -> String {
    words_of(&item.text, &item.blocks)
}

/// The Markdown of the whole answer `item`'s row acts on: every part's,
/// joined, for an answer of several messages.
pub fn whole_markdown(item: &RowItem) -> String {
    match &item.group {
        AnswerGroup::Owner { markdown, .. } => markdown.clone(),
        _ => answer_markdown(item),
    }
}

mod shown;
use shown::{Offered, nothing_to_show, offered_by, offers_follow_ups};

/// Whether an answer's text is one text, which Edit can rewrite: no tool
/// calls, code runs or other sections between its words, which the web app
/// edits block by block.
pub fn answer_is_one_text(item: &RowItem) -> bool {
    let mut texts = 0;
    let mut in_text = false;
    item.blocks.iter().all(|b| {
        let goes_on = std::mem::take(&mut in_text);
        match b.kind {
            // A plugin's drawing has its source in the text around it.
            MessageBlockKind::Text | MessageBlockKind::PluginDrawing => {
                in_text = true;
                texts += usize::from(!goes_on);
                texts <= 1
            }
            // Around the words, not between them.
            MessageBlockKind::Reasoning
            | MessageBlockKind::Files
            | MessageBlockKind::Status
            | MessageBlockKind::Sources
            | MessageBlockKind::FollowUps
            | MessageBlockKind::HermesShown
            | MessageBlockKind::Compaction => true,
            _ => false,
        }
    })
}

fn small_action(
    id: String,
    ic: IconName,
    label: SharedString,
    active: bool,
    t: &ConduitTheme,
) -> IconButton {
    IconButton::new(ElementId::Name(id.into()), ic, label)
        .size(28., 15.)
        .color(if active {
            t.roles.text
        } else {
            t.roles.text_subtle
        })
        .active(active)
}

/// Which of an answer's actions it offers.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(super) struct AnswerActions {
    /// The message actions it offers, in Settings' order (laid out inline
    /// or in More by [`super::actions::layout`]).
    pub available: Vec<MessageAction>,
    /// Good Answer / Bad Answer in More.
    pub rate: bool,
    /// More › Regenerate With, beside Regenerate.
    pub regenerate_with: bool,
    /// More › Copy Error Details, with what it copies.
    pub copy_error: Option<String>,
    /// More › Copy as Markdown.
    pub copy_markdown: bool,
    /// More › Copy with Thinking.
    pub copy_thinking: bool,
}

impl AnswerActions {
    /// What an answer offers. A failed answer's banner has Retry, which is
    /// the way on: its row keeps no second Retry (Regenerate), no Copy of
    /// nothing and no rating; More copies what went wrong (and what was
    /// written before it failed). Retry Without Reasoning Effort, Info,
    /// Branch in New Chat and Delete still apply. `pane` is the main
    /// window's chat (Quick Ask keeps to copying and regenerating).
    pub fn of(item: &RowItem, flags: &RowFlags, pane: bool, l10n: &crate::l10n::L10n) -> Self {
        Self::offered(item, flags, pane, crate::shell::share::OFFERED, l10n)
    }

    /// [`Self::of`] on an OS with a Share menu (`share_menu`) or without.
    fn offered(
        item: &RowItem,
        flags: &RowFlags,
        pane: bool,
        share_menu: bool,
        l10n: &crate::l10n::L10n,
    ) -> Self {
        use MessageAction as A;
        let error = item
            .blocks
            .iter()
            .find(|b| b.kind == MessageBlockKind::Error)
            .map(|b| error_text(b, l10n));
        let ab = &flags.abilities;
        let stored = item.stored && !item.streaming;
        let again = super::actions::runs_again(flags, item);
        let mut available = vec![];
        let reading = flags.reading.as_deref() == Some(shown_answer_id(item).as_str());
        available.extend(super::column_read::offered(
            item,
            pane,
            ab.read_aloud || reading,
        ));
        if error.is_none() && again {
            available.push(A::Regenerate);
        }
        if item.retry_without_effort && again {
            available.push(A::RetryWithoutEffort);
        }
        let mergeable = item.columns.len() > 1 && item.mergeable.len() > 1;
        if pane && error.is_none() && ((ab.merge && mergeable && !flags.merging) || item.merging) {
            available.push(A::Merge);
        }
        if super::popovers::has_usage(item.usage.as_ref()) {
            available.push(A::Usage);
        }
        if pane && ab.fork && stored && flags.can_branch {
            available.push(A::Fork);
        }
        // A Hermes chat's history, from the reply its session keeps (not an
        // older version shown in its place); Undo from its last reply.
        let kept = item.version.is_none_or(|(s, n)| s == n);
        if pane && ab.branch_from_here && stored && flags.can_branch && kept {
            available.push(A::BranchFromHere);
        }
        if pane && ab.undo_last_turn && stored && flags.can_branch && item.last_answer {
            available.push(A::UndoLastTurn);
        }
        // Open WebUI's answer editor: the account's own stored chat, an
        // answer whose text is one text (not split around tool calls).
        if pane
            && ab.branch
            && stored
            && flags.can_edit()
            && !flags.hermes
            && error.is_none()
            && item.columns.len() <= 1
            && answer_is_one_text(item)
        {
            available.push(A::EditAnswer);
        }
        // Open WebUI's Continue Response: the chat's last answer, once it
        // has finished, in a chat that offers it (as the core decides).
        if ab.continue_response
            && flags.takes_changes()
            && stored
            && item.last_answer
            && item.continuable
            && error.is_none()
            && item.columns.len() <= 1
            && !answer_markdown(item).trim().is_empty()
        {
            available.push(A::ContinueResponse);
        }
        if pane
            && flags.notes
            && error.is_none()
            && !item.streaming
            && !answer_markdown(item).trim().is_empty()
        {
            available.push(A::SaveAsNote);
        }
        if share_menu && error.is_none() && !whole_markdown(item).is_empty() && !item.streaming {
            available.push(A::Share);
        }
        if pane && ab.delete_messages && stored && flags.can_branch {
            available.push(A::Delete);
        }
        let current = item.version.is_none_or(|(s, n)| s == n) || !item.siblings.is_empty();
        Self {
            available,
            rate: error.is_none() && ab.rate && flags.can_branch && current && !flags.hermes,
            regenerate_with: error.is_none() && again && !flags.hermes,
            copy_markdown: error.is_none() || !whole_markdown(item).is_empty(),
            copy_thinking: stored && item.thinking,
            copy_error: error,
        }
    }
}

/// An action's glyph. `reading`: the answer is being read aloud.
fn action_icon(a: MessageAction, merging: bool, reading: bool) -> IconName {
    match a {
        MessageAction::Copy => IconName::Copy,
        MessageAction::ReadAloud if reading => IconName::Square,
        MessageAction::ReadAloud => IconName::AudioLines,
        MessageAction::Regenerate => IconName::RotateCcw,
        MessageAction::RetryWithoutEffort => IconName::CircleSlash,
        MessageAction::Merge if merging => IconName::Square,
        MessageAction::Merge => IconName::GitMerge,
        MessageAction::Usage => IconName::Info,
        MessageAction::Fork => IconName::GitBranch,
        MessageAction::BranchFromHere => IconName::Split,
        MessageAction::UndoLastTurn => IconName::Undo2,
        MessageAction::EditAnswer => IconName::Pencil,
        MessageAction::SaveAsNote => IconName::NotebookPen,
        MessageAction::ContinueResponse => IconName::Play,
        MessageAction::Share => IconName::Share,
        MessageAction::Delete => IconName::Trash,
    }
}

/// An action's label (its tooltip, VoiceOver's name, its menu item).
fn action_label(
    a: MessageAction,
    merging: bool,
    reading: bool,
    menu: bool,
    l10n: &crate::l10n::L10n,
) -> String {
    match a {
        MessageAction::Copy => l10n.copy(),
        MessageAction::ReadAloud if reading => l10n.desktop_stop_speaking(),
        MessageAction::ReadAloud => l10n.desktop_read_aloud(),
        MessageAction::Regenerate => l10n.regenerate(),
        MessageAction::RetryWithoutEffort => l10n.retry_without_reasoning_effort(),
        MessageAction::Merge if merging => l10n.chat_merge_stop_action(),
        MessageAction::Merge => l10n.chat_merge_responses_action(),
        MessageAction::Usage => l10n.usage_info(),
        MessageAction::Fork => l10n.chat_branch_fork_chat(),
        MessageAction::BranchFromHere => l10n.hermes_branch_from_here(),
        MessageAction::UndoLastTurn => l10n.hermes_undo_last_turn(),
        MessageAction::EditAnswer => l10n.edit(),
        MessageAction::SaveAsNote => l10n.composer_save_draft_as_note(),
        MessageAction::ContinueResponse => l10n.desktop_continue_response(),
        MessageAction::Share => l10n.share_system_sheet(),
        MessageAction::Delete if menu => l10n.desktop_delete_ellipsis(),
        MessageAction::Delete => l10n.delete(),
    }
}

/// What choosing `a` does for `item`.
pub(super) fn action_command(a: MessageAction, item: &RowItem) -> RowCommand {
    match a {
        MessageAction::Copy => RowCommand::Copy(whole_markdown(item)),
        MessageAction::ReadAloud => RowCommand::ReadAloud,
        MessageAction::Regenerate => RowCommand::Regenerate(None),
        MessageAction::RetryWithoutEffort => RowCommand::RetryWithoutEffort,
        MessageAction::Merge if item.merging => RowCommand::StopMerge,
        MessageAction::Merge => RowCommand::Merge,
        MessageAction::Usage => RowCommand::Usage,
        MessageAction::Fork => RowCommand::Fork,
        MessageAction::BranchFromHere => RowCommand::BranchFromHere,
        MessageAction::UndoLastTurn => RowCommand::UndoLastTurn,
        MessageAction::EditAnswer => RowCommand::EditAnswer,
        MessageAction::SaveAsNote => RowCommand::SaveAsNote(whole_markdown(item)),
        MessageAction::ContinueResponse => RowCommand::ContinueResponse,
        MessageAction::Share => RowCommand::Share(whole_markdown(item)),
        MessageAction::Delete => RowCommand::Delete,
    }
}

/// The More menu's Good Answer, Bad Answer and Rate This Answer… for the
/// answer on screen: a version the arrows chose is rated, even while the
/// chat is still being moved onto it.
fn rate_actions(
    store: &WeakEntity<ChatStore>,
    item: &RowItem,
) -> (RateAnswer, RateAnswer, OpenRatingSheet) {
    let key = shown_answer_id(item);
    let rate = |rating| RateAnswer {
        store: store.clone(),
        key: key.clone(),
        rating,
    };
    (
        rate(1),
        rate(-1),
        OpenRatingSheet {
            store: store.clone(),
            key: key.clone(),
        },
    )
}

/// Whether Regenerate With has somewhere to go: a model offered other than
/// the answer's own (`answer`), even when that one is no longer listed.
fn regenerate_with_offered(models: &[(String, String)], answer: Option<&str>) -> bool {
    models.iter().any(|(id, _)| Some(id.as_str()) != answer)
}

/// The id of the answer `item` shows (a version's while one is shown).
pub fn shown_answer_id(item: &RowItem) -> String {
    item.version
        .and_then(|(at, _)| item.siblings.get(at.wrapping_sub(1)).cloned())
        .unwrap_or_else(|| item.key.clone())
}

impl RowHost {
    /// The context an action on `item` runs in, asked at `position`.
    pub fn context(
        &self,
        item: &RowItem,
        position: gpui_kit::Point<gpui_kit::Pixels>,
    ) -> RowContext {
        let target = shown_answer_id(item);
        RowContext {
            store: self.store.clone(),
            pane: match &self.pane {
                RowSink::Pane(p) => Some(p.clone()),
                _ => None,
            },
            quick_ask: match &self.pane {
                RowSink::QuickAsk(q) => Some(q.clone()),
                _ => None,
            },
            key: item.key.clone(),
            target,
            parts: item.group.parts().to_vec(),
            mergeable: item.mergeable.clone(),
            position,
        }
    }
}

/// Says which version the arrows landed on (VoiceOver; focus stays on the
/// arrow), as the phone's switcher says it.
fn announce_version(step: Option<crate::stores::chat::VersionStep>, cx: &mut App) {
    if let Some(step) = step {
        let text = step.spoken(cx.l10n());
        conduit_components::announce::announce(
            text,
            conduit_components::announce::Priority::High,
            cx,
        );
    }
}

pub(super) fn copy_text(text: &str, pane: &RowSink, cx: &mut App) {
    CopyTurn::begin(cx);
    write_copy(text, pane, cx);
}

/// Puts `text` on the clipboard, or says that there is nothing to copy.
fn write_copy(text: &str, pane: &RowSink, cx: &mut App) {
    if text.trim().is_empty() {
        pane.nothing_to_copy(cx);
        return;
    }
    cx.write_to_clipboard(ClipboardItem::new_string(text.to_string()));
    pane.copied(cx);
}

/// Copies answer `key`'s words as [`with_copied_words`] reads them.
pub(super) fn copy_answer(
    store: &WeakEntity<ChatStore>,
    key: &str,
    parts: &[String],
    shown: String,
    sink: RowSink,
    cx: &mut App,
) {
    with_copied_words(store, key, parts, shown, cx, move |text, cx| {
        write_copy(&text, &sink, cx);
    });
}

/// Hands answer `key`'s words (every part's, of an answer of several `parts`)
/// to `then` as the core copies them, or `shown`, what is drawn, where it can't
/// say: only while the copy may still write ([`CopyTurn`]).
pub(crate) fn with_copied_words(
    store: &WeakEntity<ChatStore>,
    key: &str,
    parts: &[String],
    shown: String,
    cx: &mut App,
    then: impl FnOnce(String, &mut App) + 'static,
) {
    let turn = CopyTurn::begin(cx);
    let read = store
        .update(cx, |s, cx| s.answer_copy(key, parts, false, cx))
        .ok();
    cx.spawn(async move |cx| {
        let copied = match read {
            Some(read) => read.await.ok(),
            None => None,
        };
        let text = super::actions::stored_or_shown(copied, shown);
        cx.update(|cx| {
            if turn.may_write(cx) {
                then(text, cx);
            }
        });
    })
    .detach();
}

/// A question as it reads: Open WebUI's mention tokens (`<@U:id|Riley>`,
/// `<$id|Plain English>`) shown as their names (`@Riley`, `$Plain English`),
/// as conduit_markdown's `MentionInlineSyntax` shows the `@` ones on the
/// phone.
/// What a row hands its text views ([`super::markdown::chat_text`]), as
/// `(key, markdown)`: the key the code blocks in it carry (and Preview is
/// given) and the text they are parsed from. An answer's blocks (text,
/// reasoning, alerts, outputs, details) and its merged response go by the
/// row's key, a comparison column's blocks by that column's answer, and
/// your message (Render Markdown in Your Messages) by `user-` and the key.
pub fn drawn_texts(item: &RowItem) -> Vec<(String, String)> {
    let fields = |blocks: &[conduit_protocol::MessageBlockDto],
                  key: &str,
                  out: &mut Vec<(String, String)>| {
        for b in blocks {
            for text in [&b.markdown, &b.body, &b.output].into_iter().flatten() {
                out.push((key.to_string(), text.clone()));
            }
        }
    };
    let mut out = vec![];
    if item.role == crate::stores::chat::Role::User {
        out.push((format!("user-{}", item.key), item.shown().to_string()));
        return out;
    }
    fields(&item.blocks, &item.key, &mut out);
    if let Some(merged) = &item.merged {
        out.push((item.key.clone(), merged.clone()));
    }
    for column in &item.columns {
        fields(&column.blocks, &column.answer_id, &mut out);
    }
    out
}

impl RowItem {
    /// A question's text as it is drawn: the names of the models and skills
    /// picked in it, as the core gives them. Edit takes [`Self::text`].
    pub fn shown(&self) -> &str {
        self.shown_text.as_deref().unwrap_or(&self.text)
    }
}

// ── Answers ────────────────────────────────────────────────────────────────

/// Between a disclosure's line and its opened body.
const DISCLOSURE_GAP: f32 = 6.;

pub struct AssistantRow {
    pub(super) host: RowHost,
    pub(super) item: RowItem,
    pub(super) flags: RowFlags,
    pub(super) texts: HashMap<String, (String, Entity<TextViewState>)>,
    pub(super) expanded: HashSet<String>,
    /// Disclosures opening or closing: their height and chevron.
    opening: HashMap<String, Tween>,
    hovered: bool,
    /// The action row's focus scope, once drawn (the transcript scrolls a
    /// row Tab reaches into view).
    actions_focus: Option<gpui_kit::FocusHandle>,
    /// When this row's answer stopped streaming, if it was seen streaming:
    /// its actions and suggestions arrive together once it settles
    /// ([`motion::settled`]).
    finished: Option<Instant>,
    _settle: Option<gpui_kit::Task<()>>,
    /// Names this view's motion state. The row's key can change under it
    /// (a regenerate's answer gets its own id once the server takes it),
    /// and its fades carry on through that.
    motion_key: String,
    /// Each text block's steady release while the answer streams (by the
    /// block's ordinal).
    pub(super) paces: HashMap<usize, Pace>,
    /// The suggestions drawn last frame, if they were showing.
    follow_ups_shown: Option<Offered>,
    /// The room its suggestions take under the answer as last laid out
    /// (none without them): what of the row is the answer itself.
    suggestions_height: Rc<std::cell::Cell<gpui_kit::Pixels>>,
    /// A regenerate on its way: the old answer's suggestions, fading where
    /// they stand, their room kept until the new answer starts.
    stale_follow_ups: Option<Offered>,
    /// The old answer crossfading into a regenerate's first words.
    leaving: Option<Leaving>,
    /// The whole row's focus scope (not a stop): which row Tab is in.
    row_focus: Option<gpui_kit::FocusHandle>,
    /// A Compare Models answer's columns: one view each, by answer id.
    compare: Vec<(String, Entity<AssistantRow>)>,
    /// This view draws one column of a comparison.
    column_of: Option<ColumnOf>,
    /// The width the columns last had (for side by side or tabs).
    compare_width: Rc<std::cell::Cell<Option<f32>>>,
    /// The tab chosen, by answer id, while the columns are tabs.
    compare_tab: Option<String>,
    /// The one column shown while they are tabs (by its place); the others
    /// keep what they have released and do not hold the row's end back.
    compare_shown: Option<usize>,
    /// The columns are tabs and the one shown is not the answer the chat
    /// goes on from: the row's own actions (which act on that answer) wait
    /// for its tab.
    tab_off_current: bool,
    /// The charts and diagrams it draws.
    pub(super) drawings: super::visualization::row::Drawings,
    /// Rich content in the answer, by its place (kept across frames, so
    /// an opened page stays open).
    embeds: HashMap<String, Entity<super::embed::EmbedView>>,
    /// Where each settled chunk of a long answer was laid out, by its text
    /// state, so one far from the view can be held ([`LazyChunk`]).
    pub(super) places: HashMap<gpui_kit::EntityId, Rc<ChunkPlace>>,
    /// Find in Chat is revealing a match in this answer until then: every
    /// chunk is laid out, so the one with the match can scroll to it.
    pub(super) revealing_until: Option<Instant>,
    /// Whether the answer has a selection, worked out once for the frame
    /// being drawn (its long text blocks all ask).
    pub(super) selection_now: Option<bool>,
    /// The field the answer is edited in, while it is ([`RowItem::editing`]).
    answer_editor: Option<Entity<TextareaState>>,
    _answer_editor: Option<Subscription>,
    /// The rows of the message the server wrote that this answers.
    server: super::server_rows::ServerRowsState,
}

/// One column of a Compare Models answer.
#[derive(Clone, Debug, PartialEq)]
struct ColumnOf {
    /// The answer the chat goes on from.
    current: bool,
    /// The message the comparison belongs to.
    message: String,
    /// The column's answers, oldest first.
    versions: Vec<String>,
    /// Where the answer shown stands among them: `(n, N)`.
    version: (usize, usize),
    /// One of the row's answers is still being written: its own actions wait.
    row_writes: bool,
}

/// The row `col` of the comparison `item` is drawn as, and its flags, in a row
/// drawn with `flags`.
fn column_row(
    item: &RowItem,
    col: &CompareColumn,
    flags: &RowFlags,
) -> (RowItem, RowFlags, ColumnOf) {
    let row = RowItem {
        key: col.answer_id.clone(),
        role: MessageRole::Assistant,
        text: col.text.clone(),
        blocks: col.blocks.clone(),
        open_web_ui_links: col.open_web_ui_links,
        model: col.model.clone(),
        model_name: col.model_name.clone(),
        streaming: col.streaming,
        stored: item.stored,
        runs_again: col.runs_again(item),
        ..Default::default()
    };
    let mut flags = flags.clone();
    flags.can_follow_up = false;
    let of = ColumnOf {
        current: col.current,
        message: item.key.clone(),
        versions: col.versions.clone(),
        version: col.version,
        row_writes: item.streaming,
    };
    (row, flags, of)
}

/// The least width a Compare Models column is drawn at side by side; with
/// less, the answers are tabs.
pub const COMPARE_COLUMN_MIN: f32 = 220.;

/// Whether `count` columns fit side by side in `width` (each with its
/// hairline gap).
pub fn compare_columns_fit(count: usize, width: f32) -> bool {
    let gaps = count.saturating_sub(1) as f32 * 28.;
    count as f32 * COMPARE_COLUMN_MIN + gaps <= width
}

/// What a regenerate's old answer showed, drawn while it crossfades into
/// the new one.
struct Leaving {
    item: RowItem,
    texts: HashMap<String, (String, Entity<TextViewState>)>,
    /// Its disclosures that were open.
    expanded: HashSet<String>,
    /// Its pages and MCP Apps, its own while it fades (the new answer's
    /// embeds may have the same keys).
    embeds: HashMap<String, Entity<super::embed::EmbedView>>,
    follow_ups: Option<Offered>,
    start: Instant,
}

/// Every answer view's own motion key.
static ROW_SERIAL: AtomicU64 = AtomicU64::new(0);

impl AssistantRow {
    pub fn new(host: RowHost, item: RowItem, flags: RowFlags) -> Self {
        Self {
            host,
            item,
            flags,
            texts: HashMap::new(),
            expanded: HashSet::new(),
            opening: HashMap::new(),
            hovered: false,
            actions_focus: None,
            finished: None,
            _settle: None,
            motion_key: format!("answer{}", ROW_SERIAL.fetch_add(1, Ordering::Relaxed)),
            paces: HashMap::new(),
            follow_ups_shown: None,
            suggestions_height: Rc::default(),
            stale_follow_ups: None,
            leaving: None,
            row_focus: None,
            compare: vec![],
            column_of: None,
            compare_width: Rc::default(),
            compare_tab: None,
            compare_shown: None,
            tab_off_current: false,
            embeds: HashMap::new(),
            drawings: Default::default(),
            places: HashMap::new(),
            revealing_until: None,
            selection_now: None,
            answer_editor: None,
            _answer_editor: None,
            server: Default::default(),
        }
    }

    /// The rows of the message the server wrote that this row draws (see
    /// [`RowItem::server_rows`]).
    fn server_rows(
        &mut self,
        key: &str,
        item: &RowItem,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let state = &mut self.server;
        super::server_rows::draw_in(
            key,
            &item.server_rows,
            state,
            |r: &mut Self| &mut r.server,
            &self.host.pane,
            window,
            cx,
        )
    }

    /// The field Edit opens, made the first time the row draws it editing
    /// and dropped once it no longer is.
    fn sync_answer_editor(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let editing = self.item.editing && self.column_of.is_none();
        if !editing {
            self.answer_editor = None;
            self._answer_editor = None;
            return;
        }
        if self.answer_editor.is_some() {
            return;
        }
        // The answer's words as stored when the edit opened, or what was
        // typed since (also when this row was dropped and made again): never
        // the blocks' markdown, which is written for display.
        let text = self
            .host
            .store
            .upgrade()
            .and_then(|s| s.read(cx).answer_draft().map(str::to_string))
            .unwrap_or_default();
        let editor = cx.new(|cx| {
            let mut s = TextareaState::new(window, cx).auto_grow(3, 20);
            s.set_value(text, window, cx);
            s
        });
        editor.update(cx, |s, cx| s.focus(window, cx));
        let store = self.host.store.clone();
        self._answer_editor = Some(cx.subscribe(&editor, move |_, field, e: &InputEvent, cx| {
            if matches!(e, InputEvent::Change) {
                let text = field.read(cx).value().to_string();
                let _ = store.update(cx, |s, cx| s.set_answer_draft(text, cx));
            }
        }));
        self.answer_editor = Some(editor);
    }

    /// Save, or (`as_copy`) Save as Copy, on the edited answer, to the
    /// answer whose words filled the field; an unchanged text just closes
    /// the field.
    fn save_answer(&mut self, as_copy: bool, cx: &mut Context<Self>) {
        let Some(editor) = &self.answer_editor else {
            return;
        };
        let text = editor.read(cx).value().to_string();
        let _ = self
            .host
            .store
            .update(cx, |s, cx| s.save_answer_field(&text, as_copy, cx));
    }

    fn cancel_answer_edit(&mut self, cx: &mut Context<Self>) {
        let _ = self.host.store.update(cx, |s, cx| s.end_answer_edit(cx));
    }

    /// The edited answer: its text in a field, with Cancel, Save as Copy and
    /// Save under it.
    fn answer_editor_view(
        &self,
        editor: &Entity<TextareaState>,
        key: &str,
        t: &ConduitTheme,
        l10n: &crate::l10n::L10n,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        use conduit_components::views::kit::Button;
        let (r, m) = (t.roles, t.metrics);
        let this = cx.entity().downgrade();
        let button = |id: &str, label: String, run: fn(&mut Self, &mut Context<Self>)| {
            let this = this.clone();
            Button::new(ElementId::Name(format!("{id}-{key}").into()), label).on_click(
                std::rc::Rc::new(move |_, window, cx| {
                    let _ = this.update(cx, run);
                    back_to_message_box(window, cx);
                }),
            )
        };
        div()
            .w_full()
            .p(px(8.))
            .flex()
            .flex_col()
            .gap(px(6.))
            .rounded(px(12.))
            .border_1()
            .border_color(r.focus)
            .bg(t.surfaces.panel)
            .child(
                div().px(px(6.)).text_size(px(m.body)).child(
                    Textarea::new(editor)
                        .appearance(false)
                        .bordered(false)
                        .text_size(px(m.body))
                        .aria_label(l10n.desktop_edit_answer_label())
                        .accessibility_id("edit-answer-input"),
                ),
            )
            .child(
                div()
                    .flex()
                    .justify_end()
                    .gap(px(6.))
                    .child(button("edit-answer-cancel", l10n.cancel(), |row, cx| {
                        row.cancel_answer_edit(cx)
                    }))
                    .child(button(
                        "edit-answer-copy",
                        l10n.desktop_save_as_copy(),
                        |row, cx| row.save_answer(true, cx),
                    ))
                    .child(
                        button("edit-answer-save", l10n.save(), |row, cx| {
                            row.save_answer(false, cx)
                        })
                        .primary(),
                    ),
            )
            .into_any_element()
    }

    /// The row's new content; text states are reused (incremental
    /// `set_text`) when the next render draws them.
    pub fn set(&mut self, item: RowItem, flags: RowFlags, cx: &mut Context<Self>) {
        if item == self.item && flags == self.flags {
            return;
        }
        self.reconcile_hover(&item, cx);
        if super::embed::switched_version(&self.item, &item) {
            self.embeds.clear();
        }
        if self.item.streaming && !item.streaming {
            // Just finished: draw again when the wait for its suggestions
            // is over, if they have not come by then.
            let now = cx.background_executor().now();
            self.finished = Some(now);
            self._settle = Some(cx.spawn(async move |this: WeakEntity<Self>, cx| {
                cx.background_executor().timer(motion::SETTLE_WAIT).await;
                let _ = this.update(cx, |_, cx| cx.notify());
            }));
        } else if item.streaming {
            self.finished = None;
        }
        let now = cx.background_executor().now();
        if !self.item.stale && item.stale {
            // A regenerate starts: the suggestions showing fade where they
            // stand, keeping their room.
            self.stale_follow_ups = self.follow_ups_shown.clone();
        } else if self.item.stale && !item.stale {
            // Its first words: the old answer crossfades into them.
            let old = std::mem::replace(&mut self.item, item.clone());
            self.leaving = Some(Leaving {
                item: old,
                texts: std::mem::take(&mut self.texts),
                expanded: std::mem::take(&mut self.expanded),
                embeds: std::mem::take(&mut self.embeds),
                follow_ups: self.stale_follow_ups.take(),
                start: now,
            });
            self.opening.clear();
            self.paces.clear();
        }
        self.keep_released(&item, now);
        self.item = item;
        self.flags = flags;
        // An embed the answer no longer has (a new version, a replaced
        // answer) goes, its page and MCP App with it; a leaving answer keeps
        // its own until it has faded.
        let keep = super::blocks::embed_ids(&self.item.blocks);
        self.embeds.retain(|id, _| keep.contains(id));
        self.drawings.keep(&self.item, self.leaving.is_some());
        cx.notify();
    }

    /// `item` can cut the same words otherwise (one text where there were two around
    /// a thought): as many of them as are out stay out, wherever they are now.
    fn keep_released(&mut self, item: &RowItem, now: Instant) {
        fn texts(item: &RowItem) -> impl Iterator<Item = &str> {
            let texts = item
                .blocks
                .iter()
                .filter(|b| b.kind == MessageBlockKind::Text);
            texts.map(|b| b.markdown.as_deref().unwrap_or_default())
        }
        if self.paces.is_empty() || texts(&self.item).count() == texts(item).count() {
            return;
        }
        // Each text is drawn anew: one that grew into another's place would be read
        // off the main thread, and be short until then.
        self.texts.clear();
        let paces = std::mem::take(&mut self.paces);
        let mut out: usize = (texts(&self.item).enumerate())
            .map(|(n, md)| match paces.get(&n) {
                Some(pace) => md.get(..pace.shown()).unwrap_or(md).chars().count(),
                None => md.chars().count(),
            })
            .sum();
        for (n, md) in texts(item).enumerate() {
            let shown = md.char_indices().nth(out).map_or(md.len(), |(at, _)| at);
            out -= md[..shown].chars().count();
            if shown < md.len() || item.streaming {
                self.paces.insert(n, Pace::shown_to(md, shown, now));
            }
        }
    }

    pub fn item(&self) -> &RowItem {
        &self.item
    }

    /// A comparison's column views.
    pub(super) fn column_views(&self) -> Vec<Entity<AssistantRow>> {
        self.compare.iter().map(|(_, view)| view.clone()).collect()
    }

    /// The text states of a regenerate's old answer, while it crossfades.
    pub(super) fn leaving_texts(&self) -> impl Iterator<Item = &Entity<TextViewState>> {
        self.leaving
            .iter()
            .flat_map(|l| l.texts.values().map(|(_, state)| state))
    }

    /// The room its suggestions take under the answer as last laid out.
    pub(super) fn suggestions_height(&self) -> gpui_kit::Pixels {
        self.suggestions_height.get()
    }

    /// All of its text is out: no paced release is left to draw, in it or
    /// in any of a comparison's columns.
    pub(super) fn text_out(&self, cx: &App) -> bool {
        self.paces.is_empty()
            && self
                .compare
                .iter()
                .enumerate()
                .filter(|(i, _)| self.compare_shown.is_none_or(|shown| shown == *i))
                .all(|(_, (_, column))| column.read(cx).text_out(cx))
    }

    /// The newest answer, just finished, whose suggestions may still come
    /// (they follow the turn by a few hundred milliseconds; the actions wait
    /// for them, [`motion::settled`]).
    pub(super) fn awaits_suggestions(&self, now: Instant) -> bool {
        self.flags.can_follow_up
            && self.item.last_answer
            && !self.item.streaming
            && !self
                .item
                .blocks
                .iter()
                .any(|b| b.kind == MessageBlockKind::FollowUps)
            && !motion::settled(self.finished, false, now)
    }

    /// Opens or closes disclosure `key`: its height and chevron follow
    /// over 180 ms, turning back from where they are if clicked again
    /// (instant under Reduce Motion).
    pub(super) fn toggle(&mut self, key: &str, cx: &mut Context<Self>) {
        let open = !self.is_open(key);
        // `expanded` holds the disclosures turned away from the default.
        if !self.expanded.remove(key) {
            self.expanded.insert(key.to_string());
        }
        let now = cx.background_executor().now();
        let target = if open { 1. } else { 0. };
        if cx.reduce_motion() {
            self.opening.remove(key);
        } else {
            self.opening
                .entry(key.to_string())
                .or_insert_with(|| Tween::at(1. - target, now))
                .retarget(target, specs::DISCLOSURE, 1., now);
        }
        cx.notify();
    }

    /// How open disclosure `key` is (0…1) at `now`.
    pub(super) fn open_progress(&self, key: &str, now: Instant) -> f32 {
        match self.opening.get(key) {
            Some(tween) => tween.value(now),
            None if self.is_open(key) => 1.,
            None => 0.,
        }
    }

    /// Whether disclosure `key` is open: as Always Expand Details says
    /// (the Open WebUI account's Interface setting), unless turned the
    /// other way.
    pub(super) fn is_open(&self, key: &str) -> bool {
        self.expanded.contains(key) != self.flags.interface.expand_details
    }

    /// Whether disclosure `key`'s body is drawn: open, or still closing.
    pub(super) fn shows(&self, key: &str, cx: &App) -> bool {
        self.is_open(key) || self.open_progress(key, cx.background_executor().now()) > 0.001
    }

    /// The disclosure's chevron, turned a quarter as it opens.
    pub(super) fn chevron_for(&self, key: &str, t: &ConduitTheme, cx: &App) -> gpui_kit::Svg {
        let p = self.open_progress(key, cx.background_executor().now());
        // SPEC's Disclosure Row: a 12 chevron.
        icon(IconName::ChevronRight, 12., t.roles.text_subtle)
            .with_transformation(Transformation::rotate(percentage(0.25 * p)))
    }

    /// A disclosure's body, its height and opacity following how open it is.
    /// The space between its line and the body is part of what opens, so
    /// nothing below moves before the body starts to show.
    pub(super) fn reveal(&self, key: &str, body: impl IntoElement, cx: &App) -> AnyElement {
        let p = self.open_progress(key, cx.background_executor().now());
        // As much room under the body as over it, so the next line of a run
        // doesn't sit on it.
        let body = div()
            .pt(px(DISCLOSURE_GAP))
            .pb(px(DISCLOSURE_GAP))
            .child(body);
        if p >= 1. {
            return body.into_any_element();
        }
        Reveal::new(
            ElementId::Name(format!("reveal-{}-{key}", self.item.key).into()),
            p,
            div().opacity(p).child(body),
        )
        .into_any_element()
    }

    /// The TextView state for `key`, made or updated with `markdown`.
    /// The view for rich content at `id` in the answer: kept while the
    /// row is, so an opened page stays open as the answer redraws.
    pub(in crate::views) fn embed_view(
        &mut self,
        id: &str,
        embed: &conduit_protocol::EmbedDto,
        tool: bool,
        cx: &mut Context<Self>,
    ) -> Entity<super::embed::EmbedView> {
        if let Some(view) = self.embeds.get(id).cloned() {
            view.update(cx, |v, cx| v.set(embed, cx));
            self.lets_send(&view, cx);
            return view;
        }
        let key = format!("{}-{id}", self.item.key);
        let store = self.host.store.clone();
        let embed = embed.clone();
        let view = cx.new(|cx| super::embed::EmbedView::new(key, embed, tool, store, cx));
        self.embeds.insert(id.to_string(), view.clone());
        self.lets_send(&view, cx);
        view
    }

    pub(super) fn text_state(
        &mut self,
        key: &str,
        markdown: &str,
        _: &mut Window,
        cx: &mut Context<Self>,
    ) -> Entity<TextViewState> {
        self.ensure_text(key, markdown, cx)
    }

    /// [`Self::text_state`] outside a frame (Find in Chat makes the states
    /// of rows not drawn yet).
    pub(super) fn ensure_text(
        &mut self,
        key: &str,
        markdown: &str,
        cx: &mut Context<Self>,
    ) -> Entity<TextViewState> {
        match self.texts.get_mut(key) {
            Some((last, state)) => {
                if last != markdown {
                    *last = markdown.to_string();
                    state.update(cx, |s, cx| s.set_text(markdown, cx));
                }
                state.clone()
            }
            None => {
                let state = cx.new(|cx| TextViewState::markdown(markdown, cx).selectable(true));
                self.texts
                    .insert(key.to_string(), (markdown.to_string(), state.clone()));
                state
            }
        }
    }

    /// The text selected in this answer, unless the selection is blank
    /// (the core's `askConduitInsertionText`: offered for a non-blank
    /// selection, inserted as selected).
    pub fn selected_text(&self, cx: &App) -> Option<String> {
        self.texts
            .values()
            .map(|(_, state)| state.read(cx).selected_text())
            .find(|text| !text.trim().is_empty())
            // A Compare Models answer's text is in its columns' views.
            .or_else(|| {
                self.compare
                    .iter()
                    .find_map(|(_, column)| column.read(cx).selected_text(cx))
            })
    }

    /// What VoiceOver reads for the answer: the text blocks as drawn (as
    /// written while the answer streams, which costs nothing per frame).
    fn spoken(&self, cx: &App) -> String {
        if self.item.streaming {
            let written = self
                .item
                .blocks
                .iter()
                .filter(|b| b.kind == MessageBlockKind::Text)
                .filter_map(|b| b.markdown.as_deref())
                .collect::<Vec<_>>()
                .join(" ");
            return if written.trim().is_empty() {
                self.spoken_without_text(cx)
            } else {
                written
            };
        }
        let mut out = String::new();
        let mut ordinal = 0;
        for block in &self.item.blocks {
            if block.kind != MessageBlockKind::Text {
                continue;
            }
            let keys = spoken_keys(ordinal, |k| self.texts.contains_key(k));
            for key in keys {
                if let Some((_, state)) = self.texts.get(&key) {
                    let text = state.read(cx).rendered_text().as_str().to_string();
                    if !out.is_empty() {
                        out.push(' ');
                    }
                    out.push_str(text.trim());
                }
            }
            ordinal += 1;
        }
        if out.is_empty() {
            self.spoken_without_text(cx)
        } else {
            out
        }
    }

    /// What VoiceOver reads for an answer with no text: the headers its
    /// blocks show (a tool call's "Used …", a status line), never the
    /// markup it is stored with. With no blocks at all, its stored text is
    /// all there is.
    fn spoken_without_text(&self, cx: &App) -> String {
        if self.item.blocks.is_empty() {
            return self.item.text.trim().to_string();
        }
        let (l10n, t) = (cx.l10n(), cx.conduit());
        super::section_group::runs(&self.item.blocks)
            .iter()
            .filter_map(|run| super::section_group::header(run, l10n, t))
            .collect::<Vec<_>>()
            .join(". ")
    }

    fn sources_pill(
        &self,
        sources: &[ChatSourceDto],
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l10n = cx.l10n().clone();
        let r = t.roles;
        let key = &self.item.key;
        let label = l10n.desktop_sources_count(sources.len() as i64);
        div()
            .id(ElementId::Name(format!("sources-pill-{key}").into()))
            .role(Role::Button)
            .aria_label(SharedString::from(label.clone()))
            .h(px(24.))
            .px(px(9.))
            .ml(px(4.))
            .flex()
            .items_center()
            .gap(px(5.))
            .rounded_full()
            .border_1()
            .border_color(r.border)
            .hover(|s| s.bg(r.hover))
            .active(|s| s.bg(conduit_components::views::focus::pressed_fill(r.hover, t)))
            .cursor_pointer()
            .keyboard_border(cx)
            .text_size(px(t.metrics.small))
            .text_color(r.text_subtle)
            .child(icon(IconName::Globe, 12., r.text_subtle))
            .child(SharedString::from(label))
            .on_click({
                let sources = sources.to_vec();
                move |_, window, cx| {
                    super::sources::open_sheet(sources.clone(), window, cx);
                }
            })
            .into_any_element()
    }
}

impl AssistantRow {
    /// The merged response (Merge Responses) under a comparison: its title
    /// and text, with a spinner while it is written.
    fn merged_panel(
        &mut self,
        item: &RowItem,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let t = cx.conduit().clone();
        let l10n = cx.l10n().clone();
        let (r, m) = (t.roles, t.metrics);
        let key = item.key.clone();
        let md = item.merged.clone().unwrap_or_default();
        let state = (!md.trim().is_empty()).then(|| self.text_state("merged", &md, window, cx));
        let title = l10n.chat_merged_response_title();
        let server = item.open_web_ui_links;
        div()
            .id(ElementId::Name(format!("merged-{key}").into()))
            .role(Role::Group)
            .aria_label(SharedString::from(title.clone()))
            .rounded(t.card_radius())
            .border_1()
            .border_color(r.border)
            .px(px(12.))
            .py(px(10.))
            .flex()
            .flex_col()
            .gap(px(6.))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap(px(6.))
                    .child(icon(IconName::GitMerge, 13., r.text_subtle))
                    .child(
                        div()
                            .text_size(px(m.small))
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(r.text_subtle)
                            .child(SharedString::from(title)),
                    )
                    .when(item.merging, |d| {
                        d.child(spinner(
                            ElementId::Name(format!("merging-{key}").into()),
                            12.,
                            r.text_faint,
                        ))
                    }),
            )
            .children(state.map(|state| {
                div()
                    .text_size(px(m.body))
                    .line_height(relative(m.leading))
                    .text_color(r.text)
                    .child(chat_text_of(&state, key.clone().into(), server, &l10n))
            }))
            .into_any_element()
    }

    /// How a Compare Models answer's columns are laid out now: as tabs (and
    /// which one is chosen), or side by side. Decided before the row's own
    /// actions, which show only on the current answer's tab.
    fn compare_layout(&mut self, item: &RowItem) -> (bool, usize) {
        let count = item.columns.len();
        let tabs = self.flags.interface.multi_model_tabs
            || self
                .compare_width
                .get()
                .is_some_and(|w| !compare_columns_fit(count, w));
        // The tab chosen here, else the answer the chat goes on from.
        let chosen = self
            .compare_tab
            .as_ref()
            .and_then(|id| item.columns.iter().position(|c| &c.answer_id == id))
            .or_else(|| item.columns.iter().position(|c| c.current))
            .unwrap_or(0);
        self.tab_off_current = tabs && item.columns.get(chosen).is_some_and(|c| !c.current);
        self.compare_shown = tabs.then_some(chosen);
        (tabs, chosen)
    }

    /// A Compare Models answer's columns: each model's answer in a view of
    /// its own (so its text, disclosures and pace are its own). Side by
    /// side, a hairline between them, while each has room
    /// ([`COMPARE_COLUMN_MIN`]); otherwise, or when Settings › Interface
    /// says so (Open WebUI's "Display Multi-model Responses in Tabs"), one
    /// at a time under tabs named by model.
    fn columns(
        &mut self,
        item: &RowItem,
        (tabs, chosen): (bool, usize),
        current_actions: Option<AnyElement>,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let r = cx.conduit().roles;
        let mut next = vec![];
        for col in &item.columns {
            let (col_item, flags, of) = column_row(item, col, &self.flags);
            let view = match self.compare.iter().find(|(id, _)| *id == col.answer_id) {
                Some((_, view)) => {
                    view.update(cx, |row, cx| {
                        if row.column_of.as_ref() != Some(&of) {
                            row.column_of = Some(of.clone());
                            cx.notify();
                        }
                        row.set(col_item.clone(), flags.clone(), cx)
                    });
                    view.clone()
                }
                None => {
                    let host = self.host.clone();
                    cx.new(|_| {
                        let mut row = AssistantRow::new(host, col_item.clone(), flags.clone());
                        row.column_of = Some(of.clone());
                        row
                    })
                }
            };
            next.push((col.answer_id.clone(), view));
        }
        self.compare = next;
        let count = self.compare.len();
        // The room the columns have, measured as they are drawn: a window
        // made narrow enough turns them into tabs, and back.
        let measure = {
            let at = self.compare_width.clone();
            gpui_kit::canvas(
                move |b, window, _| {
                    let w = f32::from(b.size.width);
                    let before = at.replace(Some(w));
                    if before.is_none_or(|was| {
                        compare_columns_fit(count, was) != compare_columns_fit(count, w)
                    }) {
                        window.refresh();
                    }
                },
                |_, _, _, _| {},
            )
            .absolute()
            .top_0()
            .left_0()
            .size_full()
        };
        let group = SharedString::from(cx.l10n().chat_compare_models_action());
        let body = if tabs {
            let ids: Vec<String> = item.columns.iter().map(|c| c.answer_id.clone()).collect();
            let row = cx.entity().downgrade();
            let choose: conduit_components::views::kit::SelectHandler = Rc::new(move |i, _, cx| {
                let id = ids.get(i).cloned();
                let _ = row.update(cx, |row, cx| {
                    row.compare_tab = id;
                    cx.notify();
                });
            });
            let t = cx.conduit().clone();
            let group_id = format!("compare-tab-{}", item.key);
            // One tab per model, wrapping onto more lines rather than running
            // past the column: every model stays in reach, by pointer and by
            // the arrows (one key-view stop, as AppKit's radio groups).
            let tabs_row = div()
                .id(ElementId::Name(format!("compare-tabs-{}", item.key).into()))
                .role(Role::RadioGroup)
                .aria_label(group.clone())
                .flex()
                .flex_wrap()
                .gap(px(4.))
                .children(item.columns.iter().enumerate().map(|(i, c)| {
                    let on = i == chosen;
                    let (named, model) = (c.model_name.as_deref(), c.model.as_deref());
                    let name = SharedString::from(self.host.model_name(named, model, cx));
                    let pick = choose.clone();
                    div()
                        .id(radio_option_id(&group_id, i, on))
                        .role(Role::RadioButton)
                        .aria_label(name.clone())
                        .aria_toggled(if on {
                            gpui_kit::Toggled::True
                        } else {
                            gpui_kit::Toggled::False
                        })
                        .rounded(px(6.))
                        .child(
                            div()
                                .h(px(24.))
                                .px(px(10.))
                                .flex()
                                .items_center()
                                .rounded(px(6.))
                                .text_size(px(t.metrics.control - 0.5))
                                .when(on, |d| {
                                    d.bg(r.selected)
                                        .text_color(r.text)
                                        .font_weight(FontWeight::MEDIUM)
                                })
                                .when(!on, |d| {
                                    d.text_color(r.text_subtle).hover(|s| s.bg(r.hover))
                                })
                                .child(name),
                        )
                        .cursor_pointer()
                        .on_click(move |_, window, cx| pick(i, window, cx))
                        .radio_option_outline(on, 6., cx)
                }))
                .radio_group(chosen, item.columns.len(), Some(choose), cx);
            div()
                .w_full()
                .flex()
                .flex_col()
                .gap(px(10.))
                .child(tabs_row)
                .when_some(self.compare.get(chosen), |d, (_, view)| {
                    d.child(view.clone())
                })
                .into_any_element()
        } else {
            // The row's own actions (they act on the answer the chat goes on
            // from) sit under that answer, in its column: every column's
            // actions are its own, and Tab reaches them column by column.
            let mut current_actions = current_actions;
            let mut cols = Vec::with_capacity(self.compare.len());
            for (i, (_, view)) in self.compare.iter().enumerate() {
                let current = item.columns.get(i).is_some_and(|c| c.current);
                cols.push(
                    div()
                        .flex_1()
                        .min_w_0()
                        .flex()
                        .flex_col()
                        .when(i > 0, |d| d.pl(px(14.)).border_l_1().border_color(r.border))
                        .child(view.clone())
                        .children(if current {
                            current_actions.take()
                        } else {
                            None
                        }),
                );
            }
            div()
                .w_full()
                .flex()
                .gap(px(14.))
                .children(cols)
                .into_any_element()
        };
        div()
            .id(ElementId::Name(format!("compare-{}", item.key).into()))
            .role(Role::Group)
            .aria_label(group)
            .relative()
            .w_full()
            .child(measure)
            .child(body)
            .into_any_element()
    }

    /// A column's own actions: its versions' arrows (each makes that
    /// answer the one the chat goes on from, as Open WebUI's do), Copy and
    /// Regenerate (the current answer's are the row's own, under the
    /// columns), and Continue from Here on an answer the chat does not go
    /// on from. While it is written, Stop This Response, where one answer
    /// can be stopped alone.
    fn column_actions(&self, item: &RowItem, of: &ColumnOf, cx: &App) -> AnyElement {
        let t = cx.conduit().clone();
        let l10n = cx.l10n().clone();
        let (r, m) = (t.roles, t.metrics);
        let key = item.key.clone();
        let host = self.host.clone();
        // Wraps in a narrow column rather than running into the next one.
        let row = div()
            .ml(px(-6.))
            .mt(px(rhythm::ACTIONS_GAP - 10.))
            .min_h(px(rhythm::ACTIONS_HEIGHT))
            .flex()
            .flex_wrap()
            .items_center()
            .gap(px(4.));
        let offer = ColumnOffer::of(&self.flags, item, of);
        if item.streaming {
            let stoppable = offer.stops;
            let store = host.store.clone();
            let answer = key.clone();
            return row
                .when(stoppable, |d| {
                    d.child(
                        small_action(
                            format!("stop-answer-{key}"),
                            IconName::Square,
                            l10n.chat_comparison_stop_answer_action().into(),
                            false,
                            &t,
                        )
                        .on_click(Rc::new(move |_, _, cx| {
                            let _ = store.update(cx, |s, cx| s.stop_answer(&answer, cx));
                        })),
                    )
                })
                .into_any_element();
        }
        let ColumnOffer {
            continues,
            retries,
            rates,
            pager,
            ..
        } = offer;
        let (store, message, answer) = (host.store.clone(), of.message.clone(), key.clone());
        let (shown, total) = of.version;
        let pager = pager.then(|| {
            let step = |delta: isize| -> Option<String> {
                let at = (shown as isize - 1 + delta).clamp(0, total as isize - 1) as usize;
                (at + 1 != shown)
                    .then(|| of.versions.get(at).cloned())
                    .flatten()
            };
            let arrow = |id: String, ic: IconName, label: String, to: Option<String>| {
                let (store, message) = (host.store.clone(), of.message.clone());
                IconButton::new(ElementId::Name(id.into()), ic, label)
                    .size(24., 14.)
                    .color(r.text_faint)
                    .disabled(to.is_none())
                    .on_click(Rc::new(move |_, _, cx| {
                        if let Some(to) = &to {
                            let _ = store.update(cx, |s, cx| {
                                s.choose_version(&message, to, cx);
                            });
                        }
                    }))
            };
            let label = l10n.desktop_version_of(shown as i64, total as i64);
            div()
                .id(ElementId::Name(format!("column-versions-{key}").into()))
                .role(Role::Group)
                .aria_label(SharedString::from(label))
                .flex()
                .items_center()
                .gap(px(1.))
                .child(arrow(
                    format!("column-prev-{key}"),
                    IconName::ChevronLeft,
                    l10n.desktop_previous_answer(),
                    step(-1),
                ))
                .child(
                    div()
                        .text_size(px(m.small))
                        .text_color(r.text_subtle)
                        .child(SharedString::from(format!("{shown} / {total}"))),
                )
                .child(arrow(
                    format!("column-next-{key}"),
                    IconName::ChevronRight,
                    l10n.desktop_next_answer(),
                    step(1),
                ))
        });
        row.children(pager)
            .children(super::column_read::buttons(
                &host,
                item,
                of.current && !of.row_writes,
                self.flags.abilities.read_aloud,
                self.flags.reading.as_deref() == Some(key.as_str()),
                cx,
            ))
            // Rate This Answer… on every answer of the row: the sheet reads
            // what the server holds for this one.
            .when(rates, |d| {
                let (store, answer) = (host.store.clone(), key.clone());
                d.child(
                    small_action(
                        format!("rate-column-{key}"),
                        IconName::ThumbsUp,
                        l10n.desktop_rate_this_answer().into(),
                        false,
                        &t,
                    )
                    .on_click(Rc::new(move |_, _, cx| {
                        super::rating_sheet::open(store.clone(), answer.clone(), cx);
                    })),
                )
            })
            .when(retries, |d| {
                let (store, message, answer) =
                    (host.store.clone(), of.message.clone(), key.clone());
                d.child(
                    small_action(
                        format!("regenerate-column-{key}"),
                        IconName::RotateCcw,
                        l10n.regenerate().into(),
                        false,
                        &t,
                    )
                    .on_click(Rc::new(move |_, _, cx| {
                        let _ = store.update(cx, |s, cx| {
                            s.regenerate_column(&answer, &message, cx);
                        });
                    })),
                )
            })
            .when(continues, |d| {
                let label = l10n.chat_branch_continue_from_response();
                d.child(
                    div()
                        .id(ElementId::Name(format!("continue-{key}").into()))
                        .role(Role::Button)
                        .aria_label(SharedString::from(label.clone()))
                        .h(px(24.))
                        .px(px(9.))
                        .flex()
                        .items_center()
                        .gap(px(5.))
                        .rounded_full()
                        .border_1()
                        .border_color(r.border)
                        .hover(|s| s.bg(r.hover))
                        .active(|s| {
                            s.bg(conduit_components::views::focus::pressed_fill(r.hover, &t))
                        })
                        .cursor_pointer()
                        .keyboard_border(cx)
                        .text_size(px(m.small))
                        .text_color(r.text)
                        .child(icon(IconName::CornerDownLeft, 12., r.text_subtle))
                        .child(SharedString::from(label))
                        .on_click(move |_, _, cx| {
                            let _ = store.update(cx, |s, cx| {
                                s.set_current(&answer, Some(&message), cx).detach();
                            });
                        }),
                )
            })
            .into_any_element()
    }
}

/// An answer's or a question's `n / N` with its arrows: each arrow makes
/// the version before or after the chat's (on the server); the label opens
/// the list of every version.
fn version_pager(
    key: &str,
    shown: usize,
    total: usize,
    host: &RowHost,
    item: &RowItem,
    t: &ConduitTheme,
    l10n: &crate::l10n::L10n,
) -> AnyElement {
    let r = t.roles;
    let m = t.metrics;
    let (prev_store, next_store) = (host.store.clone(), host.store.clone());
    let (prev_key, next_key) = (key.to_string(), key.to_string());
    let (list_host, list_item) = (host.clone(), item.clone());
    let label = l10n.desktop_version_of(shown as i64, total as i64);
    div()
        .id(ElementId::Name(format!("versions-{key}").into()))
        .role(Role::Group)
        .aria_label(SharedString::from(label.clone()))
        .flex()
        .items_center()
        .gap(px(1.))
        .child(
            IconButton::new(
                ElementId::Name(format!("prev-version-{key}").into()),
                IconName::ChevronLeft,
                l10n.desktop_previous_answer(),
            )
            .size(24., 14.)
            .color(r.text_faint)
            .disabled(shown <= 1)
            .on_click(std::rc::Rc::new(move |_, _, cx| {
                let step = prev_store.update(cx, |s, cx| s.step_version(&prev_key, -1, cx));
                announce_version(step.ok().flatten(), cx);
            })),
        )
        .child(
            div()
                .id(ElementId::Name(format!("version-list-{key}").into()))
                .role(Role::Button)
                .aria_label(SharedString::from(l10n.chat_branch_sheet_title()))
                .h(px(22.))
                .px(px(4.))
                .flex()
                .items_center()
                .rounded(px(5.))
                .cursor_pointer()
                .hover(|s| s.bg(r.hover))
                .text_size(px(m.small))
                .text_color(r.text_subtle)
                .child(SharedString::from(format!("{shown} / {total}")))
                .tooltip(conduit_components::views::focus::tooltip_builder(
                    l10n.chat_branch_sheet_title().into(),
                    None,
                ))
                .on_click(move |e, window, cx| {
                    let ctx = list_host.context(&list_item, e.position());
                    super::actions::run(ctx, RowCommand::Versions, window, cx);
                }),
        )
        .child(
            IconButton::new(
                ElementId::Name(format!("next-version-{key}").into()),
                IconName::ChevronRight,
                l10n.desktop_next_answer(),
            )
            .size(24., 14.)
            .color(r.text_faint)
            .disabled(shown >= total)
            .on_click(std::rc::Rc::new(move |_, _, cx| {
                let step = next_store.update(cx, |s, cx| s.step_version(&next_key, 1, cx));
                announce_version(step.ok().flatten(), cx);
            })),
        )
        .into_any_element()
}

impl AssistantRow {
    /// The answer under its header: its blocks, then its actions (or, for a
    /// regenerate on its way, the waiting line in their place), sources and
    /// suggestions. `leaving` draws a regenerate's old answer as it was
    /// last shown, still, while it crossfades out.
    fn column(
        &mut self,
        leaving: bool,
        now: Instant,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let t = cx.conduit().clone();
        let l10n = cx.l10n().clone();
        let item = self.item.clone();
        let key = item.key.clone();
        let mk = if leaving {
            format!("{}-leaving", self.motion_key)
        } else {
            self.motion_key.clone()
        };
        let stale = item.stale || leaving;
        if !leaving {
            // A text block that is gone (the stored copy has fewer) has
            // nothing left to release.
            let texts = item
                .blocks
                .iter()
                .filter(|b| b.kind == MessageBlockKind::Text)
                .count();
            self.paces.retain(|ordinal, _| *ordinal < texts);
        }

        let mut parts: Vec<(bool, AnyElement)> = vec![];
        self.selection_now = None;
        for run in super::section_group::runs(&item.blocks) {
            let (block, (i, n)) = run[0];
            let el = match &block.group {
                Some(group) => Some(self.section_group(group, &run, window, cx)),
                None => self.render_block(i, n, block, window, cx),
            };
            parts.extend(el.map(|el| (draws_as_activity(block), el)));
        }
        let mut body: Vec<AnyElement> = group_activity(parts);
        // A comparison's columns are built once the row's own actions are,
        // which go into the current answer's column.
        let compare_layout = (!leaving && item.columns.len() > 1).then(|| {
            body.clear();
            self.compare_layout(&item)
        });
        // A regenerate's old answer dims while the new one is on its way.
        let dim = if leaving {
            0.35
        } else {
            motion::tween(
                ElementId::Name(format!("stale-{mk}").into()),
                if item.stale { 0.35 } else { 1. },
                specs::STALE,
                Reduced::Keep,
                window,
                cx,
            )
        };
        if dim < 1. && !body.is_empty() {
            body = vec![
                div()
                    .flex()
                    .flex_col()
                    .gap(px(10.))
                    .opacity(dim)
                    .children(body)
                    .into_any_element(),
            ];
        }
        // An answer under way with nothing to show yet (no blocks, a text
        // with no words released yet, a status with nothing to say):
        // "Waiting for the answer…" with a soft shimmer, alone under the
        // header, until something is drawn.
        // (Not while a regenerate's old answer crossfades into the first
        // words: they are what comes in.)
        // (A comparison's columns say it for themselves.)
        if item.streaming
            && !stale
            && self.leaving.is_none()
            && item.columns.len() < 2
            && nothing_to_show(&item.blocks, |n| self.paces.get(&n).map(|p| p.shown()))
        {
            body.push(answer_lines::waiting(&mk, &t, &l10n, window, cx));
        }
        // Suggestions open under the last answer once it is done (150 ms,
        // height and fade) and leave the moment the next message is sent
        // (150 ms). A row drawn with them already there shows them at once.
        // For a regenerate they fade where they stand (120 ms), keeping
        // their room until the new answer starts.
        let offered = offered_by(&item, &self.flags);
        // A just-finished answer's actions wait for its suggestions (briefly)
        // and for its text to be all out, and the two arrive together in one
        // 150 ms fade.
        let settled = motion::settled(self.finished, offered.is_some(), now)
            && (leaving || self.paces.is_empty());
        let wanted = offered.is_some() && offers_follow_ups(&item, settled && !stale);
        let actions_in = if leaving {
            0.
        } else {
            motion::tween(
                ElementId::Name(format!("actions-motion-{mk}").into()),
                if !item.streaming && settled { 1. } else { 0. },
                specs::REVEAL,
                Reduced::Keep,
                window,
                cx,
            )
        };
        let open = if leaving {
            0.
        } else {
            motion::tween_with(
                ElementId::Name(format!("follow-ups-motion-{mk}").into()),
                if wanted { 1. } else { 0. },
                specs::REVEAL,
                if item.stale {
                    specs::REGEN_OUT
                } else {
                    specs::REVEAL_OUT
                },
                Reduced::Keep,
                window,
                cx,
            )
        };
        let (follow_ups, keep_room) = if leaving {
            (
                self.leaving.as_ref().and_then(|l| l.follow_ups.clone()),
                true,
            )
        } else if item.stale {
            (self.stale_follow_ups.clone(), true)
        } else {
            (offered.filter(|_| open > 0.001), false)
        };
        if !leaving {
            self.follow_ups_shown = follow_ups.clone().filter(|_| !stale && open > 0.5);
        }
        let can_go = !self.flags.awaits_models;
        let sources = item.sources.clone();
        let pane_row = matches!(self.host.pane, RowSink::Pane(_));
        let offer = AnswerActions::of(&item, &self.flags, pane_row, &l10n);
        let reading = self.flags.reading.as_deref() == Some(shown_answer_id(&item).as_str());
        let (inline, more) =
            super::actions::layout(&offer.available, self.flags.actions.as_deref());
        // One row per answer, under its last part once its turn has ended.
        let show_actions = !item.streaming
            && !item.turn_running
            && !matches!(item.group, AnswerGroup::Part { .. });
        let hovered = self.hovered || item.group_hovered;
        let host = self.host.clone();

        // The row shows while the pointer is over the answer, and while Tab
        // has one of its buttons.
        let actions_focus = conduit_components::views::focus::control_focus_handle(
            &ElementId::Name(format!("answer-actions-{key}").into()),
            window,
            cx,
        );
        if !leaving {
            self.actions_focus = Some(actions_focus.clone());
        }
        let actions_visible =
            item.last_answer || hovered || actions_focus.contains_focused(window, cx);
        let show_actions = show_actions && !leaving;
        // The last answer's Copy and Regenerate are Chat › Copy Last Answer
        // (⇧⌘C) and Regenerate (⌘R) in the main window: their tooltips say
        // so (Quick Ask has no such chords).
        let chords = (item.last_answer && matches!(host.pane, RowSink::Pane(_)))
            .then(|| conduit_components::views::focus::hints(cx));
        let models = self.host.models(cx);
        let column_actions = self
            .column_of
            .clone()
            .filter(|_| !leaving)
            .map(|of| self.column_actions(&item, &of, cx));
        let show_actions = show_actions && self.column_of.is_none() && !self.tab_off_current;
        let actions = show_actions.then(|| {
            div()
                .track_focus(&actions_focus)
                .on_mouse_down(gpui_kit::MouseButton::Left, |_, window, _| {
                    window.prevent_default()
                })
                .ml(px(-6.))
                // Close under the answer (the column's 10 pt gap less 8): its
                // room is kept whether or not it shows, inside the turn gap.
                .mt(px(rhythm::ACTIONS_GAP - 10.))
                // Wraps inside a narrow comparison column.
                .min_h(px(rhythm::ACTIONS_HEIGHT))
                .flex()
                .flex_wrap()
                .items_center()
                .gap(px(2.))
                .opacity(if actions_visible { actions_in } else { 0. })
                .when_some(item.version, |d, (shown, total)| {
                    d.child(version_pager(&key, shown, total, &host, &item, &t, &l10n))
                })
                .children(inline.iter().map(|a| {
                    let a = *a;
                    let command = action_command(a, &item);
                    let (host, it) = (host.clone(), item.clone());
                    // The tooltip says what it does; VoiceOver also hears
                    // whose it is where a question's button says the same.
                    let shown = action_label(a, item.merging, reading, false, &l10n);
                    let spoken = match a {
                        MessageAction::Copy => l10n.desktop_copy_answer(),
                        _ => shown.clone(),
                    };
                    let mut button = small_action(
                        format!("{}-{key}", a.id()),
                        action_icon(a, item.merging, reading),
                        spoken.into(),
                        (a == MessageAction::Merge && item.merging)
                            || (a == MessageAction::ReadAloud && reading),
                        &t,
                    )
                    .tooltip(shown);
                    if let Some(k) = &chords {
                        button = match a {
                            MessageAction::Copy => button.shortcut(k.copy_last_reply.clone()),
                            MessageAction::Regenerate => button.shortcut(k.regenerate.clone()),
                            MessageAction::ReadAloud => button.shortcut(k.read_aloud.clone()),
                            _ => button,
                        };
                    }
                    button.on_click(std::rc::Rc::new(
                        move |e: &gpui_kit::ClickEvent, window, cx| {
                            let ctx = host.context(&it, e.position());
                            super::actions::run(ctx, command.clone(), window, cx);
                        },
                    ))
                }))
                .when(!sources.is_empty(), |d| {
                    d.child(self.sources_pill(&sources, &t, cx))
                })
                // More: what is not inline, Regenerate With, Copy as Markdown
                // and the rating, then Delete… on its own.
                .child({
                    let rating = item.rating;
                    let store = host.store.clone();
                    let (good, bad) = (l10n.desktop_good_response(), l10n.desktop_bad_response());
                    let rate_fully = l10n.desktop_rate_this_answer();
                    let copy_md = l10n.desktop_copy_as_markdown();
                    let copy_thinking = l10n.copy_with_thinking();
                    let markdown = whole_markdown(&item);
                    let copy_error = offer
                        .copy_error
                        .clone()
                        .map(|e| (l10n.desktop_copy_error_details(), e));
                    let offer = offer.clone();
                    let more = more.clone();
                    let models = models.clone();
                    let (host, it) = (host.clone(), item.clone());
                    let labels: Vec<String> = more
                        .iter()
                        .map(|a| action_label(*a, it.merging, reading, true, &l10n))
                        .collect();
                    let regenerate_with = l10n.desktop_regenerate_with();
                    let (pane, quick_ask) = match &host.pane {
                        RowSink::Pane(p) => (Some(p.clone()), None),
                        RowSink::QuickAsk(q) => (None, Some(q.clone())),
                        RowSink::None => (None, None),
                    };
                    small_action(
                        format!("more-{key}"),
                        IconName::Ellipsis,
                        l10n.desktop_more_actions_for_answer().into(),
                        rating.is_some(),
                        &t,
                    )
                    .tooltip(l10n.more())
                    .on_click(std::rc::Rc::new(
                        move |e: &gpui_kit::ClickEvent, window, cx| {
                            use gpui_kit::component::native_menu::NativeMenu;
                            let ctx = host.context(&it, e.position());
                            let run = |command: RowCommand| -> Box<dyn gpui_kit::Action> {
                                Box::new(RunRowCommand {
                                    ctx: ctx.clone(),
                                    command,
                                })
                            };
                            let (rate_up, rate_down, rate_sheet) = rate_actions(&store, &it);
                            let copy = |markdown: String,
                                        stored: Option<(WeakEntity<ChatStore>, String)>,
                                        parts: Vec<String>,
                                        with_thinking: bool|
                             -> Box<dyn gpui_kit::Action> {
                                Box::new(CopyAnswerMarkdown {
                                    markdown,
                                    stored,
                                    parts,
                                    with_thinking,
                                    pane: pane.clone(),
                                    quick_ask: quick_ask.clone(),
                                })
                            };
                            let mut menu = NativeMenu::new();
                            let mut delete = None;
                            for (a, label) in more.iter().zip(&labels) {
                                if *a == MessageAction::Delete {
                                    delete = Some(label.clone());
                                    continue;
                                }
                                menu = menu.menu(label.clone(), run(action_command(*a, &it)));
                            }
                            if offer.regenerate_with
                                && regenerate_with_offered(&models, it.model.as_deref())
                            {
                                let mut sub = NativeMenu::new();
                                for (id, name) in &models {
                                    sub = sub.menu_with_check(
                                        name.clone(),
                                        it.model.as_deref() == Some(id.as_str()),
                                        run(RowCommand::Regenerate(Some(id.clone()))),
                                    );
                                }
                                menu = menu.submenu(regenerate_with.clone(), sub);
                            }
                            if !menu.is_empty() {
                                menu = menu.separator();
                            }
                            if let Some((label, error)) = &copy_error {
                                menu = menu
                                    .menu(label.clone(), copy(error.clone(), None, vec![], false));
                            }
                            if offer.copy_markdown {
                                let stored = Some((store.clone(), ctx.target.clone()));
                                let parts = ctx.parts.clone();
                                menu = menu.menu(
                                    copy_md.clone(),
                                    copy(markdown.clone(), stored, parts, false),
                                );
                            }
                            if offer.copy_thinking {
                                let stored = Some((store.clone(), ctx.key.clone()));
                                menu = menu.menu(
                                    copy_thinking.clone(),
                                    copy(String::new(), stored, ctx.parts.clone(), true),
                                );
                            }
                            if offer.rate {
                                menu = menu
                                    .separator()
                                    .menu_with_check(
                                        good.clone(),
                                        rating == Some(1),
                                        Box::new(rate_up),
                                    )
                                    .menu_with_check(
                                        bad.clone(),
                                        rating == Some(-1),
                                        Box::new(rate_down),
                                    )
                                    .menu(rate_fully.clone(), Box::new(rate_sheet));
                            }
                            if let Some(label) = delete {
                                menu = menu.separator().menu(label, run(RowCommand::Delete));
                            }
                            menu.show(e.position(), window, cx);
                        },
                    ))
                })
        });

        // A regenerate on its way: the waiting line where the old answer's
        // actions were, so nothing under it moves.
        let waiting_slot = (stale && item.streaming).then(|| {
            let shown = if leaving {
                1.
            } else {
                motion::enter(
                    ElementId::Name(format!("waiting-in-{mk}").into()),
                    specs::REGEN_WAIT_IN,
                    Reduced::Keep,
                    window,
                    cx,
                )
            };
            div()
                .mt(px(rhythm::ACTIONS_GAP - 10.))
                .h(px(rhythm::ACTIONS_HEIGHT))
                .flex()
                .items_center()
                .opacity(shown)
                .child(answer_lines::waiting(&mk, &t, &l10n, window, cx))
        });

        let merged = (!leaving && (item.merged.is_some() || item.merging))
            .then(|| self.merged_panel(&item, window, cx));
        // An answer waiting to go out says so, with Retry and Remove, and
        // has no actions until it has gone (as on the phone).
        let queued = (!leaving)
            .then(|| item.queued.clone())
            .flatten()
            .map(|q| self.queued_banner(&key, &q, &t, cx));
        let ran_out =
            (item.question_ran_out && !stale).then(|| answer_lines::ran_out(&key, &t, &l10n));
        // Its buttons have their room while it is written: they come without moving it.
        let written = item.last_answer && (item.streaming || item.turn_running);
        let room = (written && !leaving && self.column_of.is_none() && waiting_slot.is_none())
            .then(|| {
                div()
                    .mt(px(rhythm::ACTIONS_GAP - 10.))
                    .h(px(rhythm::ACTIONS_HEIGHT))
                    .into_any_element()
            });
        let actions = actions.map(IntoElement::into_any_element).or(room);
        let mut actions = actions.filter(|_| queued.is_none());
        if let Some(layout) = compare_layout {
            let in_column = if layout.0 { None } else { actions.take() };
            let columns = self.columns(&item, layout, in_column, cx);
            body = vec![if dim < 1. {
                div().opacity(dim).child(columns).into_any_element()
            } else {
                columns
            }];
        }
        let measure = self.suggestions_height.clone();
        if follow_ups.is_none() {
            measure.set(px(0.));
        }
        div()
            .flex()
            .flex_col()
            .gap(px(rhythm::BLOCK_GAP))
            .children(body)
            .children(merged)
            .children(queued)
            .children(ran_out)
            .children(actions)
            .children(column_actions)
            .children(waiting_slot)
            .when_some(follow_ups, |d, offered| {
                let ring = offered.ring_room();
                let list = div()
                    .relative()
                    .opacity(open)
                    .child(match &offered {
                        Offered::Suggestions(items) => follow_up_list(&key, items, &host, &t, cx),
                        Offered::Answers(question) => {
                            answers::answer_buttons(&key, question, can_go, &host, cx)
                        }
                    })
                    .child(
                        gpui_kit::canvas(
                            move |b, _, _| measure.set(b.size.height + px(rhythm::BLOCK_GAP)),
                            |_, _, _, _| {},
                        )
                        .absolute()
                        .size_full(),
                    )
                    .when(!wanted, |d| {
                        d.child(
                            div()
                                .id(ElementId::Name(format!("follow-ups-leaving-{mk}").into()))
                                .absolute()
                                .inset_0()
                                .occlude(),
                        )
                    });
                // Coming in, they take their whole room in the frame they
                // start to fade in with the actions (one change at the end of
                // the answer, which the view eases after), never a reveal
                // that uncovers them a row at a time; going, they close up.
                let height = if cx.reduce_motion() || keep_room || wanted {
                    1.
                } else {
                    open
                };
                let id = ElementId::Name(format!("follow-ups-reveal-{mk}").into());
                d.child(Reveal::new(id, height, list).bleed(ring))
            })
            .into_any_element()
    }

    /// The banner on an answer waiting to go out (the phone's
    /// `_buildQueuedCompletionBanner`): queued while offline, waiting to be
    /// sent, or failed; Retry (and Retry Without Reasoning Effort when the
    /// provider refused it) and Remove.
    fn queued_banner(
        &self,
        key: &str,
        queued: &conduit_protocol::QueuedCompletionDto,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l10n = cx.l10n().clone();
        let r = t.roles;
        let m = t.metrics;
        let state = crate::stores::chat::QueuedState::of(queued);
        let way = Way::now(cx);
        let (title, message) = queued_words(state, &l10n, way);
        let glyph = match state {
            crate::stores::chat::QueuedState::Failed { .. }
            | crate::stores::chat::QueuedState::ParentGone => IconName::CircleAlert,
            crate::stores::chat::QueuedState::ProxySignIn => IconName::Clock,
            _ if queued.offline => IconName::CloudOff,
            _ => IconName::Clock,
        };
        let accent = if queued.failed { r.danger } else { r.text };
        let busy = self
            .host
            .store
            .upgrade()
            .is_some_and(|s| s.read(cx).queued_busy.contains(key));
        let button = |id: &str, label: String, glyph: Option<IconName>, run: QueuedAction| {
            let store = self.host.store.clone();
            let message = key.to_string();
            let mut b = conduit_components::views::kit::Button::new(
                ElementId::Name(format!("queued-{id}-{key}").into()),
                label,
            )
            .disabled(busy || run == QueuedAction::UseHttps && queued::moving(&self.host.store, cx))
            .on_click(std::rc::Rc::new(move |_, window, cx| {
                queued::press(run, &store, &message, window, cx)
            }));
            if let Some(g) = glyph {
                b = b.icon(g);
            }
            b.into_any_element()
        };
        let buttons: Vec<AnyElement> = queued_actions(state, queued.reasoning_effort_rejected, way)
            .into_iter()
            .map(|action| match action {
                QueuedAction::Retry => button(
                    "retry",
                    l10n.retry(),
                    Some(IconName::RotateCcw),
                    QueuedAction::Retry,
                ),
                QueuedAction::SignInToProxy => button(
                    "proxy",
                    way.button(&l10n),
                    None,
                    QueuedAction::SignInToProxy,
                ),
                QueuedAction::ServerSettings => button(
                    "server-settings",
                    way.button(&l10n),
                    None,
                    QueuedAction::ServerSettings,
                ),
                QueuedAction::RetryWithout => button(
                    "retry-without",
                    l10n.retry_without_reasoning_effort(),
                    None,
                    QueuedAction::RetryWithout,
                ),
                QueuedAction::UseHttps => button(
                    "use-https",
                    l10n.server_https_offer_accept(),
                    None,
                    QueuedAction::UseHttps,
                ),
                QueuedAction::Remove => button(
                    "remove",
                    l10n.desktop_queued_remove(),
                    Some(IconName::X),
                    QueuedAction::Remove,
                ),
            })
            .collect();
        let said = SharedString::from(queued_said(&title, &message));
        div()
            .id(ElementId::Name(format!("queued-{key}").into()))
            .role(Role::Status)
            // Heard through the chat's store, once per change of state
            // (ChatStoreEvent::Queued): this row leaves and comes back as
            // the transcript scrolls.
            .aria_label(said)
            .max_w(px(560.))
            .p(px(12.))
            .flex()
            .flex_col()
            .gap(px(8.))
            .rounded(px(8.))
            .border_1()
            .border_color(with_alpha(accent, 0.22))
            .bg(with_alpha(accent, if t.dark { 0.10 } else { 0.05 }))
            .child(
                div()
                    .flex()
                    .items_start()
                    .gap(px(8.))
                    .child(div().pt(px(1.)).child(icon(glyph, 16., accent)))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .flex()
                            .flex_col()
                            .gap(px(2.))
                            .child(
                                div()
                                    .text_size(px(m.control))
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .text_color(r.text)
                                    .child(SharedString::from(title)),
                            )
                            .when(!message.is_empty(), |d| {
                                d.child(
                                    div()
                                        .text_size(px(m.small))
                                        .text_color(r.text_subtle)
                                        .child(SharedString::from(message)),
                                )
                            })
                            .when_some(queued.error.clone().filter(|_| queued.failed), |d, e| {
                                d.child(
                                    div()
                                        .text_size(px(m.caption))
                                        .text_color(r.text_faint)
                                        .child(SharedString::from(e)),
                                )
                            }),
                    ),
            )
            .child(div().flex().flex_wrap().gap(px(6.)).children(buttons))
            .into_any_element()
    }

    /// The regenerate's old answer as it was last shown: drawn with its own
    /// item and text states, put back after.
    fn leaving_column(
        &mut self,
        now: Instant,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let mut l = self.leaving.take()?;
        std::mem::swap(&mut self.item, &mut l.item);
        std::mem::swap(&mut self.texts, &mut l.texts);
        std::mem::swap(&mut self.expanded, &mut l.expanded);
        std::mem::swap(&mut self.embeds, &mut l.embeds);
        let opening = std::mem::take(&mut self.opening);
        self.leaving = Some(l);
        let column = self.column(true, now, window, cx);
        let mut l = self.leaving.take().expect("put back above");
        std::mem::swap(&mut self.item, &mut l.item);
        std::mem::swap(&mut self.texts, &mut l.texts);
        std::mem::swap(&mut self.expanded, &mut l.expanded);
        std::mem::swap(&mut self.embeds, &mut l.embeds);
        self.opening = opening;
        self.leaving = Some(l);
        Some(column)
    }

    /// How far a regenerate's old answer has crossfaded into the new one
    /// (0…1), while it does.
    fn handover(&mut self, now: Instant) -> Option<f32> {
        let start = self.leaving.as_ref()?.start;
        let p = now.saturating_duration_since(start).as_secs_f32()
            / specs::REGEN_CROSSFADE.duration.as_secs_f32();
        if p >= 1. {
            self.leaving = None;
            return None;
        }
        Some(p.max(0.))
    }
}

impl Render for AssistantRow {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let now = cx.background_executor().now();
        self.opening.retain(|_, tween| tween.moving(now));
        if !self.opening.is_empty() {
            window.request_animation_frame();
        }
        let t = cx.conduit().clone();
        let l10n = cx.l10n().clone();
        let r = t.roles;
        let m = t.metrics;
        let item = self.item.clone();
        let key = item.key.clone();
        // Its code blocks find this chat's store by the row's key (Run).
        super::code_runs::host(&self.host.store, cx);
        let mk = self.motion_key.clone();
        let model = self
            .host
            .model_name(item.model_name.as_deref(), item.model.as_deref(), cx);

        let handover = self.handover(now);
        let column = self.column(false, now, window, cx);
        // A regenerate's first words: the old answer crossfades into the new
        // one in place (150 ms) and the height follows (at once under
        // Reduce Motion, which keeps the fade).
        let content = match handover.and_then(|p| Some((p, self.leaving_column(now, window, cx)?)))
        {
            Some((p, from)) => {
                window.request_animation_frame();
                let eased = specs::REGEN_CROSSFADE.curve.sample(p);
                let size = if cx.reduce_motion() { 1. } else { eased };
                Crossfade::new(
                    ElementId::Name(format!("answer-crossfade-{mk}").into()),
                    div().opacity(eased).child(column),
                )
                .from(
                    div()
                        .id(ElementId::Name(format!("answer-leaving-{mk}").into()))
                        .opacity(1. - eased)
                        .child(from),
                    size,
                )
                .into_any_element()
            }
            None => Crossfade::new(
                ElementId::Name(format!("answer-crossfade-{mk}").into()),
                column,
            )
            .into_any_element(),
        };

        self.sync_answer_editor(window, cx);
        let content = match self.answer_editor.clone() {
            Some(editor) => self.answer_editor_view(&editor, &key, &t, &l10n, cx),
            None => content,
        };

        let spoken = self.spoken(cx);
        let compared = item.columns.len() > 1;
        // A Bot Chat's replies are its bot's: its name and face.
        let bot = self
            .host
            .store
            .upgrade()
            .and_then(|s| s.read(cx).hermes().and_then(|h| h.bot.clone()));
        let name = if let Some(bot) = &bot {
            bot.title.clone()
        } else if compared {
            l10n.chat_compare_models_action()
        } else if model.is_empty() {
            "Assistant".to_string()
        } else {
            model.clone()
        };
        let current_column = self.column_of.as_ref().is_some_and(|c| c.current);
        let label = if item.streaming {
            format!("{}: {spoken}", l10n.desktop_writing(&name))
        } else {
            format!("{name}: {spoken}")
        };

        // Who wrote it, over the text, only where two speakers would
        // otherwise read as one (`ChatStore::names_speaker`) and on each
        // column of a comparison. In a one-model chat the header's model
        // line says who answered; a Bot Chat's header names its bot; a
        // comparison's tabs and columns name their models.
        let speaker = self.column_of.is_some()
            || (bot.is_none()
                && !compared
                && self
                    .host
                    .store
                    .upgrade()
                    .is_some_and(|s| s.read(cx).names_speaker(&key)));
        // The model's glyph and its name in the secondary tone, over a
        // reply that shares its edge. The glyph stands alone at 15 pt (as
        // an SF Symbol beside a label), not shrunk into a tile.
        let header = speaker.then(|| {
            div()
                .debug_selector({
                    let key = key.clone();
                    move || format!("answer-speaker-{key}")
                })
                .h(px(16.))
                .flex()
                .items_center()
                .gap(px(5.))
                .child(match &bot {
                    Some(bot) => {
                        let face = cx
                            .try_global::<crate::stores::hermes_rooms::HermesRoomsGlobal>()
                            .map(|g| crate::views::hermes_faces::bot_face(bot, g.0.read(cx)))
                            .unwrap_or_else(|| crate::views::hermes_faces::Face {
                                shape: bot.shape.clone(),
                                color: crate::views::hermes_faces::parse_color(&bot.color),
                                image: None,
                            });
                        crate::views::hermes_faces::face(
                            ElementId::Name(format!("answer-face-{key}").into()),
                            &face,
                            16.,
                            false,
                            true,
                        )
                    }
                    None => icon(
                        if compared {
                            IconName::Columns2
                        } else {
                            IconName::Sparkles
                        },
                        15.,
                        r.text_subtle,
                    )
                    .into_any_element(),
                })
                .child(
                    div()
                        .text_size(px(m.small))
                        .text_color(r.text_subtle)
                        .child(SharedString::from(name)),
                )
                .when(current_column, |d| {
                    d.child(
                        div()
                            .text_size(px(m.caption))
                            .text_color(r.text_faint)
                            .child(SharedString::from(l10n.desktop_compare_current())),
                    )
                })
        });
        let row_focus = self
            .row_focus
            .get_or_insert_with(|| cx.focus_handle())
            .clone();
        let server_rows = self.server_rows(&key, &item, window, cx);
        let summary = item.context_summary.as_deref().map(|summary| {
            let this = cx.entity().downgrade();
            super::compaction::label(
                &key,
                summary,
                self.expanded.contains(COMPACTION_SUMMARY),
                Rc::new(move |_, cx| {
                    let _ = this.update(cx, |row, cx| {
                        if !row.expanded.remove(COMPACTION_SUMMARY) {
                            row.expanded.insert(COMPACTION_SUMMARY.to_string());
                        }
                        cx.notify();
                    });
                }),
                &l10n,
                window,
                cx,
            )
        });
        div()
            .id(ElementId::Name(format!("message-{key}").into()))
            .track_focus(&row_focus)
            .role(Role::Article)
            .aria_label(SharedString::from(label))
            .w_full()
            .flex()
            .flex_col()
            .gap(px(6.))
            // A right-click on selected text: Ask Conduit, and Copy.
            .on_mouse_down(
                gpui_kit::MouseButton::Right,
                cx.listener(|this, e: &gpui_kit::MouseDownEvent, window, cx| {
                    if this.selected_text(cx).is_some() {
                        let l10n = cx.l10n().clone();
                        gpui_kit::component::native_menu::NativeMenu::new()
                            .menu(
                                l10n.ask_conduit_action(),
                                Box::new(crate::actions::AskConduit),
                            )
                            .separator()
                            .menu(l10n.copy(), Box::new(crate::actions::CopySelection))
                            .show(e.position, window, cx);
                        cx.stop_propagation();
                    }
                }),
            )
            .on_hover(cx.listener(|this, hovered: &bool, _, cx| {
                if this.hovered != *hovered {
                    this.hovered = *hovered;
                    this.hover_group(*hovered, cx);
                    cx.notify();
                }
            }))
            .children(header)
            .children(server_rows)
            .children(summary)
            .child(
                div()
                    .on_children_prepainted(super::found::scroll_to_shown)
                    .debug_selector({
                        let key = key.clone();
                        move || format!("answer-text-{key}")
                    })
                    .when(
                        reads_right_to_left(self.flags.interface.chat_direction, &item.text),
                        |d| d.text_right(),
                    )
                    .child(content),
            )
    }
}

/// The key of an answer's open compaction summary among its disclosures.
const COMPACTION_SUMMARY: &str = "compaction-summary";

mod answers;
mod follow_ups;
use follow_ups::follow_up_list;

// ── Questions ──────────────────────────────────────────────────────────────

/// The bubble's padding at the sides of its text (SPEC: 12 in both
/// densities).
pub const BUBBLE_PADDING_X: f32 = 12.;

pub struct UserRow {
    host: RowHost,
    item: RowItem,
    flags: RowFlags,
    hovered: bool,
    editor: Option<Entity<TextareaState>>,
    _editor: Option<Subscription>,
    actions_focus: Option<gpui_kit::FocusHandle>,
    /// The whole row's focus scope (not a stop): which row Tab is in.
    row_focus: Option<gpui_kit::FocusHandle>,
    /// Find in Chat's matches in the text, with their fills.
    find: Vec<(std::ops::Range<usize>, gpui_kit::Hsla)>,
    /// The text as Markdown (Render Markdown in Your Messages), with the
    /// text it was made from.
    markdown: Option<(String, Entity<TextViewState>)>,
    /// The compaction summary on this message is open.
    summary_open: bool,
    /// The rows drawn in place of the bubble, for a message the server
    /// wrote with no reply of its own yet.
    server: super::server_rows::ServerRowsState,
}

impl UserRow {
    pub fn new(host: RowHost, item: RowItem, flags: RowFlags) -> Self {
        Self {
            host,
            item,
            flags,
            hovered: false,
            editor: None,
            _editor: None,
            actions_focus: None,
            row_focus: None,
            find: vec![],
            markdown: None,
            summary_open: false,
            server: Default::default(),
        }
    }

    /// The rows of the message the server wrote that this row draws (see
    /// [`RowItem::server_rows`]).
    fn server_rows(
        &mut self,
        key: &str,
        item: &RowItem,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let state = &mut self.server;
        super::server_rows::draw_in(
            key,
            &item.server_rows,
            state,
            |r: &mut Self| &mut r.server,
            &self.host.pane,
            window,
            cx,
        )
    }

    /// The text's Markdown view, made again when the text changed.
    fn markdown_state(&mut self, text: &str, cx: &mut Context<Self>) -> Entity<TextViewState> {
        match &self.markdown {
            Some((made_from, state)) if made_from == text => state.clone(),
            _ => {
                let source = text.to_string();
                let state = cx.new(|cx| TextViewState::markdown(&source, cx).selectable(true));
                self.markdown = Some((source, state.clone()));
                state
            }
        }
    }

    pub fn set(&mut self, item: RowItem, flags: RowFlags, cx: &mut Context<Self>) {
        if item == self.item && flags == self.flags {
            return;
        }
        self.item = item;
        self.flags = flags;
        cx.notify();
    }

    /// The question's text, as the bubble shows it (mentions by name), so
    /// Find's ranges fall on what is drawn.
    pub fn item_text(&self) -> String {
        // A message the server wrote draws its rows, not its text.
        if !self.item.server_rows.is_empty() {
            return String::new();
        }
        self.item.shown().to_string()
    }

    /// Find in Chat's matches in the text (byte ranges), painted behind it.
    ///
    /// Answers whether the row is now drawn another way, so its height may
    /// have changed: with Render Markdown in Your Messages, a question with
    /// matches shows as plain text, and as Markdown again without.
    pub fn set_find_highlights(
        &mut self,
        ranges: Vec<(std::ops::Range<usize>, gpui_kit::Hsla)>,
        cx: &mut Context<Self>,
    ) -> bool {
        if ranges == self.find {
            return false;
        }
        let redrawn = self.flags.interface.render_markdown_in_user_messages
            && ranges.is_empty() != self.find.is_empty();
        self.find = ranges;
        cx.notify();
        redrawn
    }

    pub fn editing(&self) -> bool {
        self.editor.is_some()
    }

    /// Edit in place: the bubble becomes a field with Cancel and Send. A
    /// field already open keeps its words, and the cursor goes back to it.
    pub fn start_editing(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.flags.can_edit() || !self.item.stored || self.item.server_wrote() {
            return;
        }
        if let Some(editor) = &self.editor {
            editor.update(cx, |s, cx| s.focus(window, cx));
            return;
        }
        let key = self.item.key.clone();
        // One message is edited at a time: while another's field holds the
        // edit, this one does not open (its words are not taken over).
        let other = self
            .host
            .store
            .upgrade()
            .is_some_and(|s| s.read(cx).edits_another_question(&key));
        if other {
            return;
        }
        // An edit the chat kept (this row was made again, the chat was
        // opened again, or its send was refused) comes back as it was.
        let kept = self
            .host
            .store
            .upgrade()
            .and_then(|s| s.read(cx).kept_question_edit(&key).map(str::to_string));
        let text = kept.unwrap_or_else(|| self.item.text.clone());
        let _ = self
            .host
            .store
            .update(cx, |s, cx| s.set_question_edit(&key, text.clone(), cx));
        let editor = cx.new(|cx| {
            let mut s = TextareaState::new(window, cx)
                .auto_grow(1, 12)
                .submit_on_enter(true);
            s.set_value(text, window, cx);
            s
        });
        editor.update(cx, |s, cx| s.focus(window, cx));
        let sub = cx.subscribe_in(
            &editor,
            window,
            |this, state, e: &InputEvent, window, cx| {
                if let InputEvent::Change = e {
                    let (key, text) = (this.item.key.clone(), state.read(cx).value().to_string());
                    let _ = this
                        .host
                        .store
                        .update(cx, |s, cx| s.set_question_edit(&key, text, cx));
                }
                if let InputEvent::PressEnter {
                    shift: false,
                    secondary: false,
                } = e
                {
                    let composing =
                        state.update(cx, |s, cx| s.marked_text_range(window, cx).is_some());
                    if !composing {
                        this.save(cx);
                    }
                }
            },
        );
        self.editor = Some(editor);
        self._editor = Some(sub);
        cx.notify();
    }

    /// Cancel: the field closes and its words go.
    pub fn cancel(&mut self, cx: &mut Context<Self>) {
        let key = self.item.key.clone();
        let _ = self
            .host
            .store
            .update(cx, |s, cx| s.end_question_edit(&key, cx));
        self.close_editor(cx);
    }

    fn close_editor(&mut self, cx: &mut Context<Self>) {
        self.editor = None;
        self._editor = None;
        cx.notify();
    }

    /// Sends the edited text (`turns.edit`).
    pub fn save(&mut self, cx: &mut Context<Self>) {
        let Some(editor) = &self.editor else {
            return;
        };
        let text = editor.read(cx).value().to_string();
        let key = self.item.key.clone();
        let unanswered = self
            .host
            .store
            .upgrade()
            .is_some_and(|s| s.read(cx).question_unanswered(&key));
        if text.trim().is_empty() || text == self.item.text && !unanswered {
            self.cancel(cx);
            return;
        }
        // The chat keeps the edit until the send is taken: a refused one
        // opens the field again with these words.
        let _ = self
            .host
            .store
            .update(cx, |s, cx| s.edit(&key, text.trim().to_string(), cx));
        self.close_editor(cx);
    }
}

/// After a click on a button of an edit: the click gives the keyboard to the row, which stays.
fn back_to_message_box(window: &mut Window, cx: &mut App) {
    window.dispatch_action(Box::new(crate::actions::FocusComposer), cx);
}

impl Render for UserRow {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        // An edit the chat kept for this message, with no field open here
        // (the row was made again, or its send was refused): it opens.
        let kept = self.editor.is_none()
            && self.host.store.upgrade().is_some_and(|s| {
                let s = s.read(cx);
                !s.is_streaming() && s.question_edit().is_some_and(|(k, _)| k == self.item.key)
            });
        if kept {
            self.start_editing(window, cx);
        }
        let t = cx.conduit().clone();
        let l10n = cx.l10n().clone();
        let r = t.roles;
        let m = t.metrics;
        let item = self.item.clone();
        let key = item.key.clone();
        // A message the server wrote, with no reply yet: its rows in place
        // of the bubble, with no actions (as on the web).
        if let Some(rows) = self.server_rows(&key, &item, window, cx) {
            let row_focus = self
                .row_focus
                .get_or_insert_with(|| cx.focus_handle())
                .clone();
            let label = item
                .server_rows
                .iter()
                .map(|row| super::server_rows::line_text(row, &l10n))
                .collect::<Vec<_>>()
                .join(". ");
            return div()
                .id(ElementId::Name(format!("message-{key}").into()))
                .track_focus(&row_focus)
                .role(Role::Article)
                .aria_label(SharedString::from(label))
                .w_full()
                .flex()
                .flex_col()
                .items_start()
                .child(rows);
        }
        // One the server wrote that no row reads: its words, plain and quiet,
        // with no actions; never the person's.
        if item.server_written {
            // Its own focus scope, as every row has, for Tab to land on.
            let row_focus = self
                .row_focus
                .get_or_insert_with(|| cx.focus_handle())
                .clone();
            return super::server_rows::plain(&key, &self.item_text(), &self.find, cx)
                .track_focus(&row_focus);
        }
        let interface = self.flags.interface.clone();
        let author = item.author.clone();
        let you = author.unwrap_or_else(|| your_name(&interface, &l10n, cx));
        let rtl = reads_right_to_left(interface.chat_direction, &item.text);
        let bubbles = interface.chat_bubble;
        let held = item.held.then(|| l10n.desktop_held_message_waiting());
        let label = match &held {
            Some(waiting) => format!("{you}: {}. {waiting}", item.shown()),
            None => format!("{you}: {}", item.shown()),
        };
        let files = (!item.files.is_empty()).then(|| {
            let chat = self.host.chat_id(cx);
            file_list(
                &format!("user-{key}"),
                &item.files,
                self.host.files_of(&chat),
                &l10n,
                &t,
                window,
                cx,
            )
            .when(bubbles != rtl, |d| d.justify_end())
        });

        let row_focus = self
            .row_focus
            .get_or_insert_with(|| cx.focus_handle())
            .clone();
        let article = div()
            .id(ElementId::Name(format!("message-{key}").into()))
            .track_focus(&row_focus)
            .role(Role::Article)
            .aria_label(SharedString::from(label))
            .w_full()
            .flex()
            .flex_col()
            .map(|d| {
                // Bubbles sit at the trailing edge; flat messages, as the
                // answers, at the leading one (mirrored right to left).
                if bubbles != rtl {
                    d.items_end()
                } else {
                    d.items_start()
                }
            })
            .gap(px(6.))
            .on_hover(cx.listener(|this, hovered: &bool, _, cx| {
                if this.hovered != *hovered {
                    this.hovered = *hovered;
                    cx.notify();
                }
            }));

        if let Some(editor) = &self.editor {
            return article.child(
                div()
                    .w_full()
                    .max_w(relative(0.85))
                    .p(px(8.))
                    .flex()
                    .flex_col()
                    .gap(px(6.))
                    .rounded(px(16.))
                    .border_1()
                    .border_color(r.focus)
                    .bg(t.surfaces.panel)
                    .child(
                        div().px(px(6.)).text_size(px(m.body)).child(
                            Textarea::new(editor)
                                .appearance(false)
                                .bordered(false)
                                .text_size(px(m.body))
                                .aria_label(l10n.desktop_edit_message_label())
                                .accessibility_id("edit-message-input"),
                        ),
                    )
                    .child(
                        div()
                            .flex()
                            .justify_end()
                            .gap(px(6.))
                            .child(
                                conduit_components::views::kit::Button::new(
                                    ElementId::Name(format!("edit-cancel-{key}").into()),
                                    l10n.cancel(),
                                )
                                .on_click(std::rc::Rc::new({
                                    let this = cx.entity().downgrade();
                                    move |_, window, cx| {
                                        let _ = this.update(cx, |row, cx| row.cancel(cx));
                                        back_to_message_box(window, cx);
                                    }
                                })),
                            )
                            .child(
                                conduit_components::views::kit::Button::new(
                                    ElementId::Name(format!("edit-send-{key}").into()),
                                    l10n.send(),
                                )
                                .primary()
                                .on_click(std::rc::Rc::new({
                                    let this = cx.entity().downgrade();
                                    move |_, window, cx| {
                                        let _ = this.update(cx, |row, cx| row.save(cx));
                                        back_to_message_box(window, cx);
                                    }
                                })),
                            ),
                    ),
            );
        }

        let actions_focus = conduit_components::views::focus::control_focus_handle(
            &ElementId::Name(format!("question-actions-{key}").into()),
            window,
            cx,
        );
        self.actions_focus = Some(actions_focus.clone());
        let visible = self.hovered || actions_focus.contains_focused(window, cx);
        let pane = self.host.pane.clone();
        let copy_value = item.shown().to_string();
        let this = cx.entity().downgrade();
        // Copy and Edit show beside the bubble, at its leading edge, on
        // hover (and while Tab has one): they take no height, so a question
        // sits as close over its answer whether or not they show.
        let actions_selector = format!("question-actions-{key}");
        let actions = div()
            .debug_selector(move || actions_selector)
            // Shown on hover, and while Tab has one of its buttons.
            .track_focus(&actions_focus)
            .on_mouse_down(gpui_kit::MouseButton::Left, |_, window, _| {
                window.prevent_default()
            })
            .flex_none()
            .flex()
            .items_center()
            .gap(px(2.))
            .opacity(if visible { 1. } else { 0. })
            .child(
                small_action(
                    format!("copy-{key}"),
                    IconName::Copy,
                    l10n.desktop_copy_message().into(),
                    false,
                    &t,
                )
                .tooltip(l10n.copy())
                .on_click(std::rc::Rc::new(move |_, _, cx| {
                    copy_text(&copy_value, &pane, cx)
                })),
            )
            .when(self.flags.can_edit() && item.stored, |d| {
                d.child(
                    small_action(
                        format!("edit-{key}"),
                        IconName::Pencil,
                        l10n.desktop_edit_message().into(),
                        false,
                        &t,
                    )
                    .tooltip(l10n.edit())
                    .on_click(std::rc::Rc::new(move |_, window, cx| {
                        let _ = this.update(cx, |row, cx| row.start_editing(window, cx));
                    })),
                )
            })
            // More: Delete… (the question takes its answers with it).
            .when(
                matches!(self.host.pane, RowSink::Pane(_))
                    && self.flags.abilities.delete_messages
                    && self.flags.can_branch
                    && item.stored,
                |d| {
                    let (host, it) = (self.host.clone(), item.clone());
                    let delete = l10n.desktop_delete_ellipsis();
                    d.child(
                        small_action(
                            format!("more-{key}"),
                            IconName::Ellipsis,
                            l10n.desktop_more_actions_for_message().into(),
                            false,
                            &t,
                        )
                        .tooltip(l10n.more())
                        .on_click(std::rc::Rc::new(
                            move |e: &gpui_kit::ClickEvent, window, cx| {
                                let ctx = host.context(&it, e.position());
                                gpui_kit::component::native_menu::NativeMenu::new()
                                    .menu(
                                        delete.clone(),
                                        Box::new(RunRowCommand {
                                            ctx,
                                            command: RowCommand::Delete,
                                        }),
                                    )
                                    .show(e.position(), window, cx);
                            },
                        )),
                    )
                },
            );
        // An edited question's versions, under it (its answers follow it).
        let versions = item
            .version
            .filter(|_| item.stored)
            .map(|(shown, total)| version_pager(&key, shown, total, &self.host, &item, &t, &l10n));
        let shown = item.shown().to_string();
        // Markdown (Render Markdown in Your Messages) except while Find
        // paints its matches on the text as drawn.
        let text: Option<AnyElement> = (!item.text.is_empty()).then(|| {
            if interface.render_markdown_in_user_messages && self.find.is_empty() {
                let state = self.markdown_state(&shown, cx);
                let key = SharedString::from(format!("user-{key}"));
                super::markdown::chat_question_text(&state, key, bubbles, &l10n).into_any_element()
            } else {
                gpui_kit::StyledText::new(SharedString::from(shown.clone()))
                    .with_highlights(self.find.iter().map(|(range, fill)| {
                        (
                            range.clone(),
                            gpui_kit::HighlightStyle {
                                background_color: Some(*fill),
                                ..Default::default()
                            },
                        )
                    }))
                    .into_any_element()
            }
        });
        // SPEC's User Bubble: 12 × 8 (Comfortable 12 × 9) round the text,
        // radius 18 (20), the text at body size and leading, at most 440
        // (480) wide; an unbreakable run wraps inside it.
        let radius = t.radii().bubble;
        let body = text.map(|text| {
            div()
                .debug_selector({
                    let key = key.clone();
                    move || format!("question-bubble-{key}")
                })
                .min_w_0()
                .text_size(px(m.body))
                .line_height(relative(m.leading))
                .text_color(r.text)
                .when(rtl, |d| d.text_right())
                .map(|d| {
                    if bubbles {
                        d.max_w(px(m.bubble_text_width + 2. * BUBBLE_PADDING_X))
                            .px(px(BUBBLE_PADDING_X))
                            .py(px(m.bubble_padding_y))
                            .rounded(px(radius))
                            .bg(r.bubble)
                    } else {
                        d.w_full()
                    }
                })
                .child(text)
        });
        let summary = item.context_summary.as_deref().map(|summary| {
            let this = cx.entity().downgrade();
            super::compaction::label(
                &key,
                summary,
                self.summary_open,
                Rc::new(move |_, cx| {
                    let _ = this.update(cx, |row, cx| {
                        row.summary_open = !row.summary_open;
                        cx.notify();
                    });
                }),
                &l10n,
                window,
                cx,
            )
        });
        let name = div()
            .id(ElementId::Name(format!("question-author-{key}").into()))
            .text_size(px(m.small))
            .font_weight(FontWeight::SEMIBOLD)
            .text_color(r.text_subtle)
            .child(SharedString::from(you.clone()));
        let article = article.children(summary).children(files);
        let article = if bubbles {
            // Only somebody else's needs a name there.
            let name = item.author.is_some().then(|| name.px(px(BUBBLE_PADDING_X)));
            article.children(name).child(
                div()
                    .w_full()
                    .flex()
                    // Right to left, the bubble and its actions mirror.
                    .when(rtl, |d| d.flex_row_reverse())
                    .justify_end()
                    .items_end()
                    .gap(px(4.))
                    // Level with a one-line bubble; by its last line on a longer
                    // one.
                    .child(div().mb(px(5.)).child(actions))
                    .children(body),
            )
        } else {
            // Flat, as the answers: the author's name over the text, the
            // actions beside the name.
            article
                .child(
                    div()
                        .h(px(16.))
                        .flex()
                        .when(rtl, |d| d.flex_row_reverse())
                        .items_center()
                        .gap(px(6.))
                        .child(name)
                        .child(actions),
                )
                .children(body)
        };
        article
            .children(held.map(|waiting| {
                div()
                    .text_size(px(m.caption))
                    .text_color(r.text_subtle)
                    .child(waiting)
            }))
            .children(versions.map(|v| div().opacity(if visible { 1. } else { 0.6 }).child(v)))
    }
}

/// How your messages are signed: your account's name with Show Your Name
/// Instead of "You", else "You".
fn your_name(
    interface: &conduit_protocol::InterfaceSettingsDto,
    l10n: &crate::l10n::L10n,
    cx: &App,
) -> String {
    interface
        .show_username
        .then(|| {
            cx.try_global::<crate::AppState>()
                .and_then(|s| {
                    s.stores
                        .accounts
                        .read(cx)
                        .active()
                        .map(crate::stores::accounts::display_name)
                })
                .filter(|n| !n.trim().is_empty())
        })
        .flatten()
        .unwrap_or_else(|| l10n.you())
}

/// Whether a message reads right to left: as Text Direction says, or with
/// Automatic as its first letter does.
pub fn reads_right_to_left(direction: conduit_protocol::ChatTextDirectionDto, text: &str) -> bool {
    use conduit_protocol::ChatTextDirectionDto as D;
    match direction {
        D::LeftToRight => false,
        D::RightToLeft => true,
        D::Auto | D::Unknown => first_letter_right_to_left(text).unwrap_or(false),
    }
}

/// The core's `readsRightToLeft`, on every word of an answer that streams in:
/// `reading_direction.json` has the cases. None without a letter or a mark
/// that says it; a letter drawn as an emoji (ℹ️) does not.
pub fn first_letter_right_to_left(text: &str) -> Option<bool> {
    let emoji = |after: usize| text[after..].starts_with('\u{FE0F}');
    text.char_indices()
        .find(|&(at, c)| {
            (c.is_alphabetic() || matches!(c, '\u{200E}' | '\u{200F}' | '\u{061C}'))
                && !emoji(at + c.len_utf8())
        })
        .map(|(_, c)| {
            matches!(c as u32,
                0x200F | 0x0590..=0x08FF | 0xFB1D..=0xFDFF | 0xFE70..=0xFEFF | 0x10800..=0x10FFF | 0x1E800..=0x1EFFF)
        })
}

/// A row's view: an answer or a question.
#[derive(Clone)]
pub enum RowView {
    Assistant(Entity<AssistantRow>),
    User(Entity<UserRow>),
}

/// Whether a block draws as an activity line ("Searched 3 sites",
/// "Thought for 6 seconds", "Used Tide Table · Port Wren", "Ran code").
fn is_activity(kind: MessageBlockKind) -> bool {
    matches!(
        kind,
        MessageBlockKind::Status
            | MessageBlockKind::Reasoning
            | MessageBlockKind::ToolCalls
            | MessageBlockKind::CodeInterpreter
            | MessageBlockKind::CodeExecution
            | MessageBlockKind::Details
    )
}

/// Whether `block` stands among the activity lines: one that draws a
/// visualization doesn't.
fn draws_as_activity(block: &conduit_protocol::MessageBlockDto) -> bool {
    is_activity(block.kind) && !super::visualization::row::drawn_in(block)
}

/// The runs of `flags` (start, end, value): consecutive equal flags.
fn runs(flags: &[bool]) -> Vec<(usize, usize, bool)> {
    let mut out: Vec<(usize, usize, bool)> = vec![];
    for (i, &f) in flags.iter().enumerate() {
        match out.last_mut() {
            Some((_, end, value)) if *value == f => *end = i + 1,
            _ => out.push((i, i + 1, f)),
        }
    }
    out
}

/// An answer's blocks with each run of activity lines as one group on one
/// pitch ([`ACTIVITY_ROW`] rows, [`ACTIVITY_GAP`] apart), standing
/// [`rhythm::ACTIVITY_RUN`] from the text around it.
fn group_activity(parts: Vec<(bool, AnyElement)>) -> Vec<AnyElement> {
    let flags: Vec<bool> = parts.iter().map(|(a, _)| *a).collect();
    let spans = runs(&flags);
    let count = spans.len();
    let mut parts = parts.into_iter();
    let mut out = vec![];
    for (n, (start, end, activity)) in spans.into_iter().enumerate() {
        let run: Vec<AnyElement> = parts.by_ref().take(end - start).map(|(_, e)| e).collect();
        if !activity {
            out.extend(run);
            continue;
        }
        // The column's own gap, plus what makes up a run's.
        let extra = rhythm::ACTIVITY_RUN - rhythm::BLOCK_GAP;
        out.push(
            div()
                .flex()
                .flex_col()
                .gap(px(ACTIVITY_GAP))
                .when(n > 0, |d| d.mt(px(extra)))
                .when(n + 1 < count, |d| d.mb(px(extra)))
                .children(run)
                .into_any_element(),
        );
    }
    out
}

/// The text states block `ordinal` is read from: one per chunk of a long
/// answer once it has them (the whole-block state made while it streamed
/// short holds only its start), else the one state.
fn spoken_keys(ordinal: usize, has: impl Fn(&str) -> bool) -> Vec<String> {
    let chunks: Vec<String> = (0..)
        .map(|k| format!("text{ordinal}.{k}"))
        .take_while(|k| has(k))
        .collect();
    if !chunks.is_empty() {
        return chunks;
    }
    let whole = format!("text{ordinal}");
    if has(&whole) { vec![whole] } else { vec![] }
}

/// Whether a column's answer can be stopped alone here: the chat offers it
/// (an admin's Open WebUI chat) and this window is writing it. The server
/// names an unfinished stored answer's task by chat only, so a column
/// written elsewhere has no task this window can stop.
fn stops_alone(flags: &RowFlags, item: &RowItem) -> bool {
    flags.abilities.stop_answer && !item.stored
}

/// What a comparison column's own actions offer ([`AssistantRow::column_actions`]).
#[derive(Clone, Copy, Debug, Default, PartialEq)]
struct ColumnOffer {
    /// Stop This Response, while it is written.
    stops: bool,
    /// Its versions' arrows.
    pager: bool,
    /// Rate This Answer….
    rates: bool,
    /// Regenerate.
    retries: bool,
    /// Continue from Here.
    continues: bool,
}

impl ColumnOffer {
    fn of(flags: &RowFlags, item: &RowItem, of: &ColumnOf) -> Self {
        let branch = flags.abilities.branch && flags.can_branch && item.stored;
        Self {
            stops: stops_alone(flags, item),
            pager: branch && of.version.1 > 1,
            // The current answer's rating is in the row's own More menu.
            rates: !of.current
                && item.stored
                && flags.can_branch
                && flags.abilities.rate
                && !flags.hermes
                && !item
                    .blocks
                    .iter()
                    .any(|b| b.kind == MessageBlockKind::Error),
            retries: !of.current && branch && super::actions::runs_again(flags, item),
            continues: !of.current && branch,
        }
    }
}

#[cfg(test)]
mod activity_tests {
    use super::*;

    /// Stop This Response shows on a column this window is writing, where
    /// the chat offers it; a column written elsewhere (a stored answer
    /// still unfinished) has no task here to stop.
    #[test]
    fn only_a_column_written_here_stops_alone() {
        let mut flags = RowFlags::default();
        flags.abilities.stop_answer = true;
        let live = RowItem {
            streaming: true,
            ..Default::default()
        };
        let stored = RowItem {
            stored: true,
            ..live.clone()
        };
        assert!(stops_alone(&flags, &live));
        assert!(!stops_alone(&flags, &stored));
        flags.abilities.stop_answer = false;
        assert!(!stops_alone(&flags, &live));
    }

    /// Regenerate With shows while one listed model differs from the
    /// answer's own, also when its own is no longer listed.
    #[test]
    fn regenerate_with_needs_another_model() {
        let models = |ids: &[&str]| {
            ids.iter()
                .map(|id| (id.to_string(), id.to_string()))
                .collect::<Vec<_>>()
        };
        assert!(regenerate_with_offered(
            &models(&["kestrel"]),
            Some("heron")
        ));
        assert!(regenerate_with_offered(
            &models(&["heron", "kestrel"]),
            Some("heron")
        ));
        assert!(!regenerate_with_offered(&models(&["heron"]), Some("heron")));
        assert!(!regenerate_with_offered(&models(&[]), None));
    }

    /// While the arrows' version is on its way to being the one the chat
    /// goes on from, the More menu's rating items name that version, the
    /// answer on screen.
    #[test]
    fn rating_items_name_the_version_shown() {
        let item = RowItem {
            key: "a1".into(),
            version: Some((1, 2)),
            siblings: vec!["a0".into(), "a1".into()],
            ..Default::default()
        };
        let (up, down, sheet) = rate_actions(&WeakEntity::new_invalid(), &item);
        assert_eq!(
            [up.key, down.key, sheet.key],
            ["a0", "a0", "a0"].map(String::from)
        );
        assert_eq!((up.rating, down.rating), (1, -1));
    }

    #[test]
    fn text_direction_reads_the_setting_or_the_first_letter() {
        use conduit_protocol::ChatTextDirectionDto as D;
        assert!(reads_right_to_left(D::Auto, "שלום"));
        assert!(!reads_right_to_left(D::Auto, "123"));
        assert!(reads_right_to_left(D::RightToLeft, "Hello"));
        assert!(!reads_right_to_left(D::LeftToRight, "שלום"));
    }

    #[test]
    fn a_long_answer_is_spoken_from_its_chunks_not_its_first_state() {
        let made = ["text0", "text0.0", "text0.1", "text1"];
        let has = |k: &str| made.contains(&k);
        assert_eq!(spoken_keys(0, has), vec!["text0.0", "text0.1"]);
        assert_eq!(spoken_keys(1, has), vec!["text1"]);
        assert!(spoken_keys(2, has).is_empty());
    }

    #[test]
    fn activity_lines_run_together_between_text() {
        assert_eq!(runs(&[]), vec![]);
        assert_eq!(
            runs(&[true, true, true, false, true, false, false]),
            vec![(0, 3, true), (3, 4, false), (4, 5, true), (5, 7, false)]
        );
        assert!(is_activity(MessageBlockKind::Reasoning));
        assert!(is_activity(MessageBlockKind::ToolCalls));
        assert!(!is_activity(MessageBlockKind::Text));
        assert!(!is_activity(MessageBlockKind::Files));
        assert!(!is_activity(MessageBlockKind::Error));
    }

    fn answer(blocks: Vec<conduit_protocol::MessageBlockDto>, text: &str) -> RowItem {
        RowItem {
            server_rows: vec![],
            group: AnswerGroup::Alone,
            group_hovered: false,
            turn_running: false,
            server_written: false,
            runs_again: true,
            context_summary: None,
            usage: None,
            merged: None,
            merging: false,
            retry_without_effort: false,
            columns: vec![],
            mergeable: vec![],
            siblings: vec![],
            key: "a1".into(),
            role: MessageRole::Assistant,
            text: text.into(),
            blocks,
            stored: true,
            last_answer: true,
            continuable: true,
            ..Default::default()
        }
    }

    #[test]
    fn edit_is_offered_for_an_answer_of_one_text_in_a_chat_that_branches() {
        use crate::stores::chat::empty_block;
        use MessageAction as A;
        let l10n = crate::l10n::L10n::new("en");
        let text = |md: &str| conduit_protocol::MessageBlockDto {
            markdown: Some(md.into()),
            ..empty_block(MessageBlockKind::Text)
        };
        let flags = RowFlags {
            can_follow_up: true,
            abilities: conduit_protocol::ChatAbilities {
                branch: true,
                ..Default::default()
            },
            notes: true,
            ..RowFlags::own_chat()
        };
        let plain = answer(vec![text("Fire it at cone 6.")], "Fire it at cone 6.");
        let offered = AnswerActions::of(&plain, &flags, true, &l10n).available;
        assert!(offered.contains(&A::EditAnswer) && offered.contains(&A::SaveAsNote));
        // Its sources and suggestions, and what Hermes wanted to show, come after
        // its words, not between.
        let cited = answer(
            vec![
                text("Fire it at cone 6."),
                empty_block(MessageBlockKind::Sources),
                empty_block(MessageBlockKind::HermesShown),
                empty_block(MessageBlockKind::FollowUps),
            ],
            "Fire it at cone 6.",
        );
        assert!(
            AnswerActions::of(&cited, &flags, true, &l10n)
                .available
                .contains(&A::EditAnswer),
            "what stands under the words hid Edit"
        );
        // Words around a tool call are edited block by block on the web.
        let split = answer(
            vec![
                text("Looking it up."),
                empty_block(MessageBlockKind::ToolCalls),
                text("Cone 6."),
            ],
            "Looking it up. Cone 6.",
        );
        assert!(
            !AnswerActions::of(&split, &flags, true, &l10n)
                .available
                .contains(&A::EditAnswer)
        );
        // Not where the chat cannot branch (LibreChat, another user's), nor
        // in Quick Ask; no notes, no Save as Note.
        let no_branch = RowFlags {
            abilities: Default::default(),
            notes: false,
            ..flags.clone()
        };
        let offered = AnswerActions::of(&plain, &no_branch, true, &l10n).available;
        assert!(!offered.contains(&A::EditAnswer) && !offered.contains(&A::SaveAsNote));
        let quick = AnswerActions::of(&plain, &flags, false, &l10n).available;
        assert!(!quick.contains(&A::EditAnswer) && !quick.contains(&A::SaveAsNote));
    }

    #[test]
    fn continue_response_is_offered_on_the_last_finished_answer_where_the_chat_offers_it() {
        use crate::stores::chat::empty_block;
        use MessageAction as A;
        let l10n = crate::l10n::L10n::new("en");
        let text = conduit_protocol::MessageBlockDto {
            markdown: Some("Fire it at cone 6.".into()),
            ..empty_block(MessageBlockKind::Text)
        };
        let flags = RowFlags {
            abilities: conduit_protocol::ChatAbilities {
                branch: true,
                continue_response: true,
                ..Default::default()
            },
            ..RowFlags::own_chat()
        };
        let offers = |item: &RowItem, flags: &RowFlags| {
            AnswerActions::of(item, flags, true, &l10n)
                .available
                .contains(&A::ContinueResponse)
        };
        let last = answer(vec![text.clone()], "Fire it at cone 6.");
        assert!(offers(&last, &flags));
        // Always in More, as Edit is.
        let (inline, more) = super::super::actions::layout(&[A::Copy, A::ContinueResponse], None);
        assert_eq!((inline, more), (vec![A::Copy], vec![A::ContinueResponse]));
        // Not on an earlier answer, nor one still writing or that failed.
        let earlier = RowItem {
            last_answer: false,
            ..last.clone()
        };
        assert!(!offers(&earlier, &flags));
        // Only where the daemon carries it out (the store's `continuable`).
        let elsewhere = RowItem {
            continuable: false,
            ..last.clone()
        };
        assert!(!offers(&elsewhere, &flags));
        let writing = RowItem {
            streaming: true,
            stored: false,
            ..last.clone()
        };
        assert!(!offers(&writing, &flags));
        let failed = answer(
            vec![text.clone(), empty_block(MessageBlockKind::Error)],
            "Fire it at cone 6.",
        );
        assert!(!offers(&failed, &flags));
        // Not on a Compare Models row: continuing one column's answer would
        // leave the others behind.
        let column = |id: &str, current: bool| crate::stores::chat::CompareColumn {
            answer_id: id.into(),
            model: Some("m".into()),
            current,
            ..Default::default()
        };
        let compared = RowItem {
            columns: vec![column("a1", true), column("b1", false)],
            ..last.clone()
        };
        assert!(!offers(&compared, &flags));
        // Not where the chat doesn't offer it, nor while another answer runs
        // in it, nor in a coding agent's chat.
        let not_offered = RowFlags {
            abilities: conduit_protocol::ChatAbilities {
                branch: true,
                ..Default::default()
            },
            ..flags.clone()
        };
        assert!(!offers(&last, &not_offered));
        let busy = RowFlags {
            can_branch: false,
            ..flags.clone()
        };
        assert!(!offers(&last, &busy));
        let agent = RowFlags {
            agent_chat: true,
            ..flags.clone()
        };
        assert!(!offers(&last, &agent));
    }

    #[test]
    fn a_shared_chats_comparison_offers_none_of_its_write_actions() {
        use crate::stores::chat::empty_block;
        use MessageAction as A;
        let l10n = crate::l10n::L10n::new("en");
        let text = conduit_protocol::MessageBlockDto {
            markdown: Some("Fire it at cone 6.".into()),
            ..empty_block(MessageBlockKind::Text)
        };
        let column = |id: &str, current: bool| crate::stores::chat::CompareColumn {
            answer_id: id.into(),
            model: Some("m".into()),
            current,
            ..Default::default()
        };
        let row = RowItem {
            columns: vec![column("a1", true), column("b1", false)],
            ..answer(vec![text], "Fire it at cone 6.")
        };
        // A shared chat is read-only: nothing branches, follows up or has
        // an ability.
        let shared = RowFlags::default();
        let offer = AnswerActions::of(&row, &shared, true, &l10n);
        for write in [
            A::Regenerate,
            A::ContinueResponse,
            A::EditAnswer,
            A::Merge,
            A::Delete,
        ] {
            assert!(!offer.available.contains(&write), "{write:?}");
        }
        assert!(!offer.rate && !offer.regenerate_with);
        for (current, stored, streaming) in [
            (true, true, false),
            (false, true, false),
            (false, false, true),
        ] {
            let item = RowItem {
                stored,
                streaming,
                ..Default::default()
            };
            let of = ColumnOf {
                current,
                message: "a1".into(),
                versions: vec!["b0".into(), "b1".into()],
                version: (2, 2),
                row_writes: false,
            };
            assert_eq!(ColumnOffer::of(&shared, &item, &of), ColumnOffer::default());
        }
        // The same columns in the account's own chat do offer them.
        let mine = RowFlags {
            abilities: conduit_protocol::ChatAbilities {
                branch: true,
                rate: true,
                stop_answer: true,
                ..Default::default()
            },
            ..RowFlags::own_chat()
        };
        let other = ColumnOf {
            current: false,
            message: "a1".into(),
            versions: vec!["b0".into(), "b1".into()],
            version: (2, 2),
            row_writes: false,
        };
        let stored = answer(vec![], "");
        assert_eq!(
            ColumnOffer::of(&mine, &stored, &other),
            ColumnOffer {
                stops: false,
                pager: true,
                rates: true,
                retries: true,
                continues: true,
            }
        );
    }

    #[test]
    fn find_reads_a_question_as_its_bubble_shows_it() {
        let mut item = answer(vec![], "Ask <@U:u-1|Riley> about bread");
        item.role = MessageRole::User;
        item.shown_text = Some("Ask @Riley about bread".into());
        let host = RowHost {
            store: WeakEntity::new_invalid(),
            pane: RowSink::None,
            server_id: None,
            composer: None,
        };
        let row = UserRow::new(host, item, RowFlags::default());
        // "bread" is found where it is drawn, after "@Riley".
        assert_eq!(row.item_text(), "Ask @Riley about bread");
    }

    #[test]
    fn a_failed_answer_offers_only_more_beside_its_retry() {
        use crate::stores::chat::empty_block;
        use MessageAction as A;
        let l10n = crate::l10n::L10n::new("en");
        let flags = RowFlags {
            can_follow_up: true,
            abilities: conduit_protocol::ChatAbilities {
                rate: true,
                ..Default::default()
            },
            ..RowFlags::own_chat()
        };
        let error = conduit_protocol::MessageBlockDto {
            error: Some("The tide service did not answer in time.".into()),
            ..empty_block(MessageBlockKind::Error)
        };
        // Nothing written before it failed: More copies the error alone.
        let offer = AnswerActions::of(&answer(vec![error.clone()], ""), &flags, true, &l10n);
        assert!(offer.available.is_empty() && !offer.rate && !offer.copy_markdown);
        assert_eq!(
            offer.copy_error.as_deref(),
            Some("The tide service did not answer in time.")
        );
        // Some words, then the error: they can be copied from More too.
        let text = conduit_protocol::MessageBlockDto {
            markdown: Some("High water is at".into()),
            ..empty_block(MessageBlockKind::Text)
        };
        let mut thought = RowItem {
            thinking: true,
            ..answer(vec![], "High water is at six.")
        };
        for (stored, streaming, offered) in [
            (true, false, true),
            (true, true, false),
            (false, false, false),
        ] {
            (thought.stored, thought.streaming) = (stored, streaming);
            let offer = AnswerActions::of(&thought, &flags, true, &l10n);
            assert_eq!(offer.copy_thinking, offered);
        }
        let failed = answer(vec![text.clone(), error], "");
        let offer = AnswerActions::of(&failed, &flags, true, &l10n);
        assert!(offer.available.is_empty() && !offer.rate);
        assert!(offer.copy_markdown && offer.copy_error.is_some());
        // A rejected reasoning effort: the retry that drops it.
        let effort = RowItem {
            retry_without_effort: true,
            ..failed
        };
        let offer = AnswerActions::of(&effort, &flags, true, &l10n);
        assert_eq!(offer.available, vec![A::RetryWithoutEffort]);
        // A server that gave no words: a plain sentence.
        let bare = empty_block(MessageBlockKind::Error);
        let offer = AnswerActions::of(&answer(vec![bare], ""), &flags, true, &l10n);
        assert_eq!(
            offer.copy_error.as_deref(),
            Some(l10n.desktop_something_went_wrong().as_str())
        );
        // A finished answer keeps Copy, Read Aloud, Regenerate, Share (where
        // the OS has a Share menu) and the rating; Quick Ask has no Read
        // Aloud (no playback bar there).
        let finished = answer(vec![text], "High water is at");
        let offer = AnswerActions::offered(&finished, &flags, true, true, &l10n);
        assert_eq!(
            offer.available,
            vec![A::Copy, A::ReadAloud, A::Regenerate, A::Share]
        );
        // Windows and Linux have no Share menu: no Share… is offered.
        let without = AnswerActions::offered(&finished, &flags, true, false, &l10n);
        assert_eq!(
            without.available,
            vec![A::Copy, A::ReadAloud, A::Regenerate]
        );
        let quick = AnswerActions::offered(&finished, &flags, false, true, &l10n);
        assert!(!quick.available.contains(&A::ReadAloud));
        assert!(offer.rate && offer.copy_markdown && offer.regenerate_with);
        assert_eq!(offer.copy_error, None);
    }

    #[test]
    fn what_the_chat_offers_decides_the_rest() {
        use MessageAction as A;
        let l10n = crate::l10n::L10n::new("en");
        let text = conduit_protocol::MessageBlockDto {
            markdown: Some("Two coats.".into()),
            ..crate::stores::chat::empty_block(MessageBlockKind::Text)
        };
        let mut item = answer(vec![text], "Two coats.");
        item.usage = Some(conduit_protocol::ChatUsageDto {
            generation_per_second: None,
            generation_tokens: Some(12),
            prompt_per_second: None,
            prompt_tokens: None,
            reasoning_tokens: None,
            total_tokens: None,
            total_seconds: None,
            queue_seconds: None,
            load_seconds: None,
            hermes_recent_calls_per_second: None,
            context_length: None,
            context_tokens: None,
            incomplete: false,
        });
        item.columns = vec![Default::default(), Default::default()];
        item.mergeable = vec!["a".into(), "b".into()];
        let flags = RowFlags {
            can_follow_up: true,
            abilities: conduit_protocol::ChatAbilities {
                fork: true,
                merge: true,
                delete_messages: true,
                ..Default::default()
            },
            ..RowFlags::own_chat()
        };
        let all = vec![
            A::Copy,
            A::ReadAloud,
            A::Regenerate,
            A::Merge,
            A::Usage,
            A::Fork,
            A::Share,
            A::Delete,
        ];
        let offered = |pane, share_menu| {
            AnswerActions::offered(&item, &flags, pane, share_menu, &l10n).available
        };
        assert_eq!(offered(true, true), all);
        // Quick Ask: no merging, branching or deleting there.
        assert_eq!(
            offered(false, true),
            vec![A::Copy, A::Regenerate, A::Usage, A::Share]
        );
        // Off the Mac, the same less Share….
        let without: Vec<_> = all.iter().copied().filter(|a| *a != A::Share).collect();
        assert_eq!(offered(true, false), without);
        assert_eq!(
            offered(false, false),
            vec![A::Copy, A::Regenerate, A::Usage]
        );
        // A merge running elsewhere in the chat: not a second one.
        let busy = RowFlags {
            merging: true,
            ..flags.clone()
        };
        assert!(
            !AnswerActions::of(&item, &busy, true, &l10n)
                .available
                .contains(&A::Merge)
        );
        // Automatic: three inline, the rest in More.
        let (inline, more) = super::super::actions::layout(&all, None);
        assert_eq!(inline, vec![A::Copy, A::ReadAloud, A::Regenerate]);
        assert_eq!(more, vec![A::Merge, A::Usage, A::Fork, A::Share, A::Delete]);
    }
}

/// The transcript's vertical rhythm, as Messages and the chat apps group a
/// turn: a question sits close over its answer, and turns stand a constant
/// [`TURN_GAP`](rhythm::TURN_GAP) apart, whether or not an answer's action
/// row is showing (its room is kept, inside that gap).
pub mod rhythm {
    /// From a question's bubble to its answer's first line (the answer has
    /// no header over it in a one-model chat; `v3-chat-light` sets it 14).
    pub const QUESTION_TO_ANSWER: f32 = 14.;
    /// From the end of an answer's text (or of a list under its actions) to
    /// the next question.
    pub const TURN_GAP: f32 = 40.;
    /// Between an answer's blocks (text, images, files).
    pub const BLOCK_GAP: f32 = 10.;
    /// Between a run of activity lines and the text before or after it
    /// (the first heading).
    pub const ACTIVITY_RUN: f32 = 12.;
    /// From an answer's last block to its action row.
    pub const ACTIONS_GAP: f32 = 2.;
    /// The action row's height (its 28 pt buttons).
    pub const ACTIONS_HEIGHT: f32 = 28.;
    /// A question row's room above its bubble: what is left of the turn
    /// gap under the answer before it.
    pub const QUESTION_TOP: f32 = TURN_GAP - ACTIONS_GAP - ACTIONS_HEIGHT;
    pub const QUESTION_BOTTOM: f32 = 12.;
    pub const ANSWER_TOP: f32 = QUESTION_TO_ANSWER - QUESTION_BOTTOM;
    /// Under a list that follows the action row (sources), so the next
    /// question still sits a turn gap from its last line (whose row keeps
    /// ~6 pt of its own under the text).
    pub const AFTER_LIST: f32 = TURN_GAP - QUESTION_TOP - 6.;
}

pub mod again;
mod hover;
pub(super) mod parts;
pub mod queued;
mod row_view;

#[cfg(test)]
mod embed_tests;
#[cfg(test)]
mod switched_off_tests;

/// The core's shared cases for what may be done to a chat's messages
/// (`transcript/message_gates.json`, the core's `chatMessagesEditable` and
/// `assistantAllowsRegenerate`) against [`RowFlags`]. Whether messages may be
/// deleted is the daemon's answer (`ChatAbilities.deleteMessages`), and a
/// question's menu is drawn in [`UserRow`]: neither is covered here.
#[cfg(test)]
mod shared_case_tests;
