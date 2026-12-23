//! One open chat: its stored transcript, the answer streaming into it, the
//! message this window just sent, and this window's own choices about it.
//!
//! * **Stored copy:** `chats.get`, whose assistant messages carry typed
//!   `blocks`. Refetched on `chats.changed` for this chat (or a general
//!   one), on a reconnect or an event gap, and after a turn ends. Every
//!   fetch has a generation, so a slow answer never overwrites a newer one.
//! * **Live overlay:** the turn streaming into this chat, from the scoped
//!   `turn.*` events. Each `turn.blocks` *replaces* the blocks wholesale
//!   (they are full snapshots), and kinds this build does not know are
//!   skipped. The overlay takes the place of the stored row with its id
//!   (the empty placeholder the server made), or of the answer a
//!   regenerate replaces; otherwise it goes at the end. Once the turn has
//!   ended and the stored copy has the answer, the overlay *settles* and
//!   the stored row shows. `turn.failed` keeps the partial answer and adds
//!   the error block when the daemon's blocks have none. An answer the
//!   daemon queued instead of starting (sent while the server is away) has
//!   no turn events; its overlay settles once the stored row shows it
//!   queued.
//! * **Pending message:** what this window sent, until the stored copy has
//!   it. An edit hides the question it replaces and everything after it.
//!   While `turns.send` (or `turns.edit`) is on its way the answer's header
//!   and "Waiting for the answer…" show under it ([`Row::Waiting`]) and the
//!   chat counts as streaming (Stop shows), until the turn's own overlay
//!   takes over; a Stop pressed meanwhile is sent once the turn exists.
//! * **Subscription:** `turn.*` events are scoped to the chat id, so the
//!   store asks for its scope through the `subscribe` hook (the app passes
//!   [`super::connection::ConnectionStore::subscribe`]). Subscribing again
//!   makes the daemon replay a running turn (and one that ended while this
//!   window was not listening), which is how reopening a chat mid-answer,
//!   or a reconnect, catches up.
//! * **Remaps:** `route.remap` moves the store to the chat's new id; it
//!   resubscribes and refetches.
//! * **Versions and branches:** a version's arrows, the version list and
//!   Continue from This Response make another answer the chat's current
//!   one on the server (`chats.setCurrent`); the chosen answer shows at once
//!   and the stored copy the daemon answers with replaces the transcript.
//!   A chat that cannot branch (temporary, read-only) only changes which
//!   version this window shows.
//! * **Compare Models:** a comparison turn's other answers (the
//!   `companionIds` of `turn.started`) stream as overlays of their own,
//!   drawn as columns beside the first.
//! * **This window only:** which answer version each message shows,
//!   ratings given here that the stored copy may not show yet (rolled back
//!   if refused), and how many of the newest messages the transcript shows
//!   (older ones load a page at a time as the user scrolls up).

use std::collections::{BTreeMap, HashMap, HashSet};
use std::rc::Rc;

use conduit_daemon::RpcError;
use conduit_protocol::{
    AcceptedResult, AddMessagePair, AnswerRef, AnswerText, ArtifactDto, ChatAbilities,
    ChatCompacted, ChatCurrent, ChatDetail, ChatElicitationAction, ChatElicitationValueDto,
    ChatFileDto, ChatForked, ChatMessageDto, ChatPromptAnswer, ChatPromptAnswerItem,
    ChatPromptDecision, ChatPromptDto, ChatPromptElicitation, ChatPromptKind, ChatPromptRef,
    ChatPromptState, ChatRef, ChatSourceDto, ChatTaskDto, ChatUsageDto, CompactChat,
    ComposerMentionDto, ContinueTurn, DeleteMessages, EditAnswer, EditTurn, Event, ForkChat,
    McpAppEvent, MergeProgress, MergeTurn, MessageBlockDto, MessageBlockKind, QueueAdd,
    QueueDraftRef, QueueEdit, QueueSendNowResult, QueueState, QueuedCompletionDto, QueuedTurnRef,
    RateTurn, RatingDetailsDto, RegenerateTurn, SendTurn, SendTurnAccepted, ServerWrittenRowDto,
    SteerResult, SteerTurn, StopTurn, TurnFeedback, events, methods,
};
use gpui_kit::{
    App, AppContext as _, AsyncApp, Context, Entity, EventEmitter, Subscription, Task, WeakEntity,
};

use super::hermes_work::HermesWorkStore;
use super::rpc::Rpc;

mod code_runs;
pub use code_runs::{CodeBlockAt, CodeRun, RunOutput};
mod turn_options;
pub use turn_options::{ReadSwitches, TurnOptions, TurnSwitches, empty_queue};
mod answer_group;
mod queue_read;
pub use answer_group::{AnswerGroup, hover_moves};

/// The events an open chat follows (`turn.*` scoped to its id;
/// `chats.changed` and `turn.finished` are unscoped).
pub const CHAT_EVENTS: &[&str] = &[
    events::TURN_STARTED,
    events::TURN_DELTA,
    events::TURN_BLOCKS,
    events::TURN_COMPLETED,
    events::TURN_FAILED,
    events::TURN_FINISHED,
    events::CHATS_CHANGED,
    events::QUEUE_CHANGED,
    events::MESSAGES_MERGE,
    events::CHAT_PROMPTS_CHANGED,
    events::MCP_APPS_EVENT,
    events::HERMES_WORK_CHANGED,
    // Words the core gives the chat's composer (a kept Hermes message).
    events::COMPOSER_INSERT_TEXT,
    // A model's terminal tool showing a file (the chat pane opens it).
    events::TERMINAL_DISPLAY_FILE,
];

/// How many of the newest messages show at first, and how many more each
/// "load older" adds.
pub const PAGE: usize = 100;

/// How often, and how far apart, a finished answer is fetched again while
/// the stored copy is still behind it, before the stored copy wins anyway.
const BEHIND_TRIES: u8 = 8;
const BEHIND_RETRY: std::time::Duration = std::time::Duration::from_millis(250);

/// Asks the connection for `Some(chat id)`'s scope (or none).
pub type Subscribe = Rc<dyn Fn(Option<&str>, &mut App)>;

/// Where a live turn is.
#[derive(Clone, Debug, PartialEq)]
pub enum LivePhase {
    Streaming,
    Completed,
    Failed {
        code: String,
        /// The server's own words, when it gave any.
        detail: Option<String>,
        /// Their code, when the daemon knows one (an error block's `type`,
        /// such as Apple's engine's `appleFailure.*`).
        kind: Option<String>,
    },
}

/// The answer streaming into this chat (or just finished, until the
/// stored copy has it).
#[derive(Clone, Debug, PartialEq)]
pub struct LiveTurn {
    pub message_id: String,
    pub model: Option<String>,
    /// The raw text so far (for copying).
    pub text: String,
    /// The last `turn.blocks` snapshot, unknown kinds removed.
    pub blocks: Vec<MessageBlockDto>,
    /// That snapshot's artifacts.
    pub artifacts: Vec<ArtifactDto>,
    pub phase: LivePhase,
    /// A regenerate answered under a new id: the answer it replaces, whose
    /// row the overlay takes over until it settles.
    pub replaces: Option<String>,
    /// A regenerate that keeps the answer's id (Direct does): the old text,
    /// which the stored copy still has until the new answer is synced.
    pub stale_text: Option<String>,
    /// A regenerate made before the daemon named its answer: the overlay
    /// stands under the old answer's id until `turns.regenerate` replies or
    /// the turn's first event names the new one, whichever comes first.
    pub awaiting_id: bool,
    /// Fetches since the turn ended that found the stored copy behind the
    /// answer (see [`stored_behind`]).
    pub behind: u8,
    /// Continue Response: the answer goes on in place, so its row keeps the
    /// version pager it had (no new version is made).
    pub continued: Option<Option<(usize, usize)>>,
    /// A `turn.*` event has named this answer. The overlay this window
    /// opens for its own send, edit or regenerate has not been named yet;
    /// one the daemon queued instead of starting (sent while the server is
    /// away) never is, and gives way to the stored row that shows it
    /// queued ([`ChatStore::settle`]).
    pub heard: bool,
    /// The store's newest `chats.get` when the overlay opened or its turn
    /// started: a copy asked for by then knows nothing of this turn.
    since: u64,
}

impl LiveTurn {
    fn new(message_id: impl Into<String>) -> Self {
        Self {
            message_id: message_id.into(),
            model: None,
            text: String::new(),
            blocks: vec![],
            artifacts: vec![],
            phase: LivePhase::Streaming,
            replaces: None,
            stale_text: None,
            awaiting_id: false,
            behind: 0,
            continued: None,
            heard: false,
            since: 0,
        }
    }

    pub fn streaming(&self) -> bool {
        self.phase == LivePhase::Streaming
    }

    /// The error block a failed turn's row shows.
    fn error_block(&self) -> Option<MessageBlockDto> {
        self.display_blocks()
            .into_iter()
            .find(|b| b.kind == MessageBlockKind::Error)
            .filter(|_| matches!(self.phase, LivePhase::Failed { .. }))
    }

    /// The blocks to draw: the snapshot, plus the error when the turn
    /// failed and the snapshot does not say so.
    pub fn display_blocks(&self) -> Vec<MessageBlockDto> {
        let mut blocks = self.blocks.clone();
        if let LivePhase::Failed { detail, kind, .. } = &self.phase
            && !blocks.iter().any(|b| b.kind == MessageBlockKind::Error)
        {
            let mut error = empty_block(MessageBlockKind::Error);
            error.error = Some(detail.clone().unwrap_or_default());
            error.r#type = kind.clone();
            // Before sources and follow-ups, after the content.
            let at = blocks
                .iter()
                .position(|b| {
                    matches!(
                        b.kind,
                        MessageBlockKind::CodeExecution
                            | MessageBlockKind::Sources
                            | MessageBlockKind::FollowUps
                    )
                })
                .unwrap_or(blocks.len());
            blocks.insert(at, error);
        }
        blocks
    }
}

/// Which of a chat's answers (by their models, oldest first) name who
/// wrote them. In a chat one model answers, none do: the header's model
/// line says who it is, as on the phone. Once two models have answered,
/// the first answer and each one whose model is not the one before it's
/// are named, so two speakers never read as one. An answer whose model is
/// unknown is not named and does not count as a change.
pub fn speakers_named(models: &[Option<&str>]) -> Vec<bool> {
    let distinct: std::collections::HashSet<&str> = models.iter().flatten().copied().collect();
    if distinct.len() < 2 {
        return vec![false; models.len()];
    }
    let mut last: Option<&str> = None;
    models
        .iter()
        .map(|m| match m {
            Some(m) => {
                let named = last != Some(*m);
                last = Some(m);
                named
            }
            None => false,
        })
        .collect()
}

/// [`ChatStore::names_speaker`]'s answers, and what they were worked out
/// from.
struct SpeakerCache {
    rev: u64,
    live: Option<(String, Option<String>)>,
    named: HashSet<String>,
}

/// A block with only its kind set.
pub fn empty_block(kind: MessageBlockKind) -> MessageBlockDto {
    MessageBlockDto {
        kind,
        markdown: None,
        summary: None,
        title: None,
        duration_seconds: None,
        done: None,
        pending: None,
        body: None,
        calls: None,
        code: None,
        language: None,
        output: None,
        id: None,
        name: None,
        error: None,
        is_error: None,
        r#type: None,
        statuses: None,
        files: None,
        sources: None,
        follow_ups: None,
        embeds: None,
        changed_files: None,
        hermes_error: None,
        group: None,
    }
}

/// The files of `block` that are drawn: a terminal's is left out while the
/// window cannot open one.
pub fn drawn_files(block: &MessageBlockDto) -> Vec<ChatFileDto> {
    let files = block.files.as_deref().unwrap_or_default();
    files
        .iter()
        .filter(|f| f.terminal.is_none())
        .cloned()
        .collect()
}

/// Whether `blocks` draw anything in the answer's body: a text with more
/// than white space, a status with a line to show, files, or any other
/// section. Sources and suggestions are drawn under the answer, not in it.
pub fn shows_anything(blocks: &[MessageBlockDto]) -> bool {
    blocks.iter().any(shows)
}

/// Whether `block` draws anything in the answer's body (see
/// [`shows_anything`]).
pub fn shows(block: &MessageBlockDto) -> bool {
    let words = |s: Option<&str>| s.is_some_and(|s| !s.trim().is_empty());
    match block.kind {
        MessageBlockKind::Text => words(block.markdown.as_deref()),
        MessageBlockKind::Sources | MessageBlockKind::FollowUps | MessageBlockKind::Unknown => {
            false
        }
        MessageBlockKind::Files => !drawn_files(block).is_empty(),
        MessageBlockKind::Status => {
            words(block.summary.as_deref())
                || words(
                    block
                        .statuses
                        .as_ref()
                        .and_then(|s| s.last())
                        .map(|s| s.description.as_str()),
                )
        }
        _ => true,
    }
}

/// `blocks` without the kinds this build cannot draw.
pub fn known_blocks(blocks: &[MessageBlockDto]) -> Vec<MessageBlockDto> {
    blocks
        .iter()
        .filter(|b| b.kind != MessageBlockKind::Unknown)
        .cloned()
        .collect()
}

/// What this window sent, until the stored copy has it.
#[derive(Clone, Debug, PartialEq)]
pub struct PendingMessage {
    /// Known once `turns.send` (or `turns.edit`) answers.
    pub message_id: Option<String>,
    pub text: String,
    pub files: Vec<ChatFileDto>,
    /// The question an edit replaces.
    pub replaces: Option<String>,
}

impl PendingMessage {
    pub fn new(text: impl Into<String>) -> Self {
        Self {
            message_id: None,
            text: text.into(),
            files: vec![],
            replaces: None,
        }
    }
}

/// One row of the transcript.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Row {
    /// `messages[i]` of the stored copy.
    Stored(usize),
    Pending,
    /// The answer to a message still on its way to the daemon: its header
    /// and a waiting line, until the turn's own overlay shows.
    Waiting,
    Live,
}

/// Whether a finished answer can be read aloud from the stored copy
/// ([`ChatStore::answer_readiness`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AnswerReadiness {
    Ready,
    Waiting,
    Gone,
}

/// A row as the views draw it.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct RowItem {
    /// Stable across frames: the message id, or `pending`.
    pub key: String,
    pub role: Role,
    /// The message's text (the shown version's, for answers).
    pub text: String,
    /// Answers: the shown version's blocks.
    pub blocks: Vec<MessageBlockDto>,
    pub files: Vec<ChatFileDto>,
    pub sources: Vec<ChatSourceDto>,
    pub model: Option<String>,
    /// The name the answer's model went by when it answered, as the stored
    /// copy keeps it: the header's fallback for a model not on offer.
    pub model_name: Option<String>,
    pub timestamp_ms: Option<i64>,
    pub streaming: bool,
    /// The thumb shown (this window's override first).
    pub rating: Option<i64>,
    /// `(shown, total)`, 1-based, when an answer has other versions.
    pub version: Option<(usize, usize)>,
    /// Shown as the stored copy has it (not a pending or live row).
    pub stored: bool,
    /// The newest answer of the transcript, with nothing sent after it
    /// (follow-ups show only here).
    pub last_answer: bool,
    /// Continue Response takes it, as the daemon decides
    /// (`continuableAnswer`): the stored current answer (not a version shown
    /// while a switch is on its way) and the chat's final message.
    pub continuable: bool,
    /// A regenerate's old answer, shown dimmed until the new one starts.
    pub stale: bool,
    /// Tokens and timing, when the provider reported them (Usage).
    pub usage: Option<ChatUsageDto>,
    /// The merged response (Merge Responses): saved, or arriving.
    pub merged: Option<String>,
    /// A merge is writing into this answer now.
    pub merging: bool,
    /// Retry Without Reasoning Effort applies (the daemon's reading of the
    /// error).
    pub retry_without_effort: bool,
    /// A Compare Models answer: each model's column, in order (two or
    /// more); empty for an ordinary answer.
    pub columns: Vec<CompareColumn>,
    /// Of the columns' answers, those Merge Responses may read.
    pub mergeable: Vec<String>,
    /// The message and its versions, by id, in the server's order (for the
    /// version list); empty without versions.
    pub siblings: Vec<String>,
    /// An answer waiting to go out (sent while offline, or failed).
    pub queued: Option<QueuedCompletionDto>,
    /// A question the server holds until a reply still running in the chat
    /// ends, and answers then.
    pub held: bool,
    /// The answer is open for editing in place.
    pub editing: bool,
    /// Open WebUI's summary of the messages before this one (the chat was
    /// compacted here): the transcript's "Context compacted" label.
    pub context_summary: Option<String>,
    /// Counts the changes to its code blocks' runs (Run): a run starting
    /// or ending draws the row again.
    pub code_runs: u64,
    /// The rows of a message Open WebUI's server wrote (a sub-agent's
    /// report, a timer, a message from another chat): on its reply, drawn
    /// at its top; on a user row, drawn in place of the bubble, with no
    /// actions.
    pub server_rows: Vec<ServerWrittenRowDto>,
    /// Where an answer sits in its answer of several messages: one row, on
    /// its last part, acts on them all.
    pub group: AnswerGroup,
    /// The pointer is over another part of the answer whose row this owns.
    pub group_hovered: bool,
    /// An answer of the turn still being answered: no row until it ends.
    pub turn_running: bool,
    /// A message Open WebUI's server wrote, rows or none: never the
    /// person's, and it offers no action.
    pub server_written: bool,
}

impl RowItem {
    /// Whether the server wrote what this row draws in place of a bubble.
    pub fn server_wrote(&self) -> bool {
        self.server_written || !self.server_rows.is_empty()
    }
}

/// A rating's save on its way ([`ChatStore::rating_save`]): done once the
/// daemon has answered, whatever it answered.
pub type RatingSave = futures::future::Shared<futures::channel::oneshot::Receiver<()>>;

/// One model's answer in a Compare Models row.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct CompareColumn {
    pub answer_id: String,
    pub model: Option<String>,
    pub text: String,
    pub blocks: Vec<MessageBlockDto>,
    pub streaming: bool,
    /// The answer the chat goes on from (the transcript's own message).
    pub current: bool,
    /// The column's answers by id, oldest first (regenerating the column
    /// adds one).
    pub versions: Vec<String>,
    /// Where the answer shown stands among them: `(n, N)`, from 1.
    pub version: (usize, usize),
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Role {
    #[default]
    User,
    Assistant,
}

/// `text` without the blank lines before it and the blank space after it,
/// its first line's indentation kept.
fn without_blank_edges(text: &str) -> &str {
    let text = text.trim_end();
    let start = text
        .char_indices()
        .take_while(|(_, c)| c.is_whitespace())
        .filter(|(_, c)| *c == '\n')
        .last()
        .map_or(0, |(i, _)| i + 1);
    &text[start..]
}

/// The edits open in each chat, by chat id, kept while another chat is
/// shown: a chat opened again gets them back. Dropped when another account
/// takes charge ([`forget_held_edits`]).
#[derive(Default)]
pub struct HeldEdits {
    edits: HashMap<String, Edits>,
    /// Bumped by each account change: a store made before it (one still
    /// open, or a save still out) holds nothing for the account now in
    /// charge.
    epoch: u64,
}

impl gpui_kit::Global for HeldEdits {}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Edits {
    answer: Option<String>,
    answer_target: Option<String>,
    answer_original: Option<String>,
    answer_draft: Option<String>,
    question: Option<(String, String)>,
    parked_questions: HashMap<String, String>,
}

/// Another account is in charge: no chat's open edits carry over, and no
/// store made before writes one back.
pub fn forget_held_edits(cx: &mut App) {
    let held = cx.default_global::<HeldEdits>();
    held.edits.clear();
    held.epoch += 1;
}

/// What a change's reply did to the transcript.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Adoption {
    /// The chat it answered with is shown.
    Adopted,
    /// It landed, with no chat to show here.
    Accepted,
    /// The daemon refused it.
    Refused,
}

/// What a failed action was, for the window's notice.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ChatAction {
    Load,
    Send,
    Stop,
    Regenerate,
    /// Continue Response (`turns.continue`) was refused.
    Continue,
    Edit,
    Rate,
    /// A `queue.*` change the daemon refused.
    Queue,
    /// Another version or branch (`chats.setCurrent`) was refused.
    Branch,
    /// `messages.delete` was refused.
    Delete,
    /// Fork Chat was refused; the reason is the core's `ChatBranchFailure`.
    Fork,
    /// Merge Responses failed; the reason is the core's
    /// `ComparisonMergeFailure` (`unavailable`, `notMergeable`, ...).
    Merge,
    /// Save Chat (a temporary chat) was refused.
    Save,
    /// Answering an Open WebUI prompt failed.
    Prompt,
    /// Retrying or removing a queued answer failed.
    Queued,
    /// Stop This Response (one answer of a comparison) was refused.
    StopAnswer,
}

#[derive(Clone, Debug, PartialEq)]
pub enum ChatStoreEvent {
    /// An action the daemon refused (the store already rolled back).
    /// `reason` is the daemon's own word for why, when it gave one.
    Failed {
        action: ChatAction,
        error: String,
        reason: Option<String>,
        /// The rest of the daemon's refusal (a refused comparison's
        /// `models`, a Hermes file refusal's `refusal`).
        args: BTreeMap<String, String>,
    },
    /// The chat no longer exists (deleted elsewhere).
    Missing,
    /// An MCP App's host has something for its view.
    McpApp(McpAppEvent),
    /// Words the core gives the chat's composer (`composer.insertText`):
    /// what Hermes prefills.
    InsertText { text: String },
    /// The answer being written failed: `error` is the error block its row
    /// shows, for screen readers to hear.
    AnswerFailed { error: Box<MessageBlockDto> },
    /// An answer waiting to go out is now in `state`, as its banner shows,
    /// for screen readers to hear ([`ToldQueued`]).
    Queued { state: QueuedState },
    /// Another version of a message is shown (the version pager, or a pick
    /// from the versions card).
    VersionShown,
    /// An answer this chat waited for completed, with its final text, as
    /// the turn ended (not when its stored copy arrives). A comparison
    /// tells each of its answers as it completes.
    AnswerFinished { message_id: String, text: String },
    /// An answer being written here completed another HTML or SVG block
    /// that makes an artifact: told once per artifact, never for those it
    /// already had when this store first heard of it (a chat opened again
    /// mid-answer), so the side pane can open by itself.
    ArtifactCompleted {
        message_id: String,
        /// The key its artifacts go by in [`ChatStore::artifacts`].
        key: String,
    },
}

/// The artifacts an answer has had, by place and kind: a snapshot holding
/// one not among them completed an artifact. More CSS or JavaScript joining
/// a page changes neither; a page where a picture stood (an answer's first
/// HTML block after an SVG one) is new.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ArtifactsSeen(std::collections::HashSet<(usize, conduit_protocol::ArtifactKindDto)>);

impl ArtifactsSeen {
    pub fn of(artifacts: &[ArtifactDto]) -> Self {
        Self(artifacts.iter().map(|a| a.kind).enumerate().collect())
    }

    /// Takes in `artifacts`; true when one was not seen before.
    pub fn take(&mut self, artifacts: &[ArtifactDto]) -> bool {
        let mut new = false;
        for at in artifacts.iter().map(|a| a.kind).enumerate() {
            new |= self.0.insert(at);
        }
        new
    }
}

/// The artifacts of answer `id` of `m`: the message itself or one of the
/// versions it keeps (a comparison's other columns).
fn answer_artifacts(m: &ChatMessageDto, id: &str) -> Vec<ArtifactDto> {
    if m.id == id {
        return m.artifacts.clone();
    }
    m.versions
        .iter()
        .find(|v| v.id == id)
        .map(|v| v.artifacts.clone())
        .unwrap_or_default()
}

/// One artifact of the chat as this window shows it.
#[derive(Clone, Debug, PartialEq)]
pub struct ShownArtifact {
    /// The row it is in ([`ChatStore::row_key`]).
    pub key: String,
    pub artifact: ArtifactDto,
}

/// What an answer waiting to go out waits for, as its banner says.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum QueuedState {
    /// The server can't be reached: it goes once it can.
    Offline,
    /// Its turn behind the replies before it.
    Pending,
    /// Waiting, offline or not, for its server, set to always use Tailscale
    /// while Tailscale can't reach it.
    Always {
        offline: bool,
        reason: crate::views::words::AlwaysReason,
    },
    /// Sending it failed: Retry or Remove. `settings_unread`: the account's
    /// settings, which hold a tool server or terminal picked for it, could
    /// not be read.
    Failed { settings_unread: bool },
    /// Sending it failed because the message it follows is gone from the
    /// server: sent again it fails again, so only Remove.
    ParentGone,
}

impl QueuedState {
    pub fn of(queued: &QueuedCompletionDto) -> Self {
        if queued.failed && queued.parent_gone {
            Self::ParentGone
        } else if queued.failed {
            Self::Failed {
                settings_unread: queued.error_type.as_deref() == Some("settingsUnread"),
            }
        } else if let Some(reason) = &queued.always_refused {
            Self::Always {
                offline: queued.offline,
                reason: crate::views::words::AlwaysReason::of(Some(reason)),
            }
        } else if queued.offline {
            Self::Offline
        } else {
            Self::Pending
        }
    }
}

/// The states each queued answer was told in ([`ChatStoreEvent::Queued`]),
/// by chat and answer, for every chat store: its banner leaves and comes
/// back as the transcript scrolls, and a chat opened again gets a new
/// store. Each state is heard once: Quick Ask and the main window read the
/// chat with stores of their own, which finish in any order, and nothing a
/// read brings says which is newer, so a state heard before is never said
/// again. Once a Retry comes back, whatever its attempt reaches is heard
/// anew, and a copy read before then shows the old failure, which isn't
/// ([`ChatStore::retried`]).
#[derive(Default)]
struct ToldQueued(std::collections::HashSet<(String, String, QueuedState)>);

impl gpui_kit::Global for ToldQueued {}

/// The finished answers Auto-Copy and Auto-Playback acted on, by chat,
/// answer and a hash of the words: a chat shown in two windows has two
/// stores, and each tells the answer. A chat's are let go once no window
/// has it open (its last tracked store is released), as nothing tells its
/// answers again until one opens it. A store's chat is followed through
/// [`ChatStore::remap`].
#[derive(Default)]
pub(crate) struct ActedAnswers {
    chats: HashMap<String, ActedInChat>,
    /// Each tracked store's chat.
    stores: HashMap<gpui_kit::EntityId, String>,
}

#[derive(Default)]
struct ActedInChat {
    stores: usize,
    answers: std::collections::HashSet<(String, u64)>,
}

impl gpui_kit::Global for ActedAnswers {}

impl ActedAnswers {
    /// Counts `store` for its chat until it is released.
    pub(crate) fn track(store: &Entity<ChatStore>, cx: &mut App) {
        let chat_id = store.read(cx).chat_id().to_string();
        let key = store.entity_id();
        let acted = cx.default_global::<ActedAnswers>();
        acted.chats.entry(chat_id.clone()).or_default().stores += 1;
        acted.stores.insert(key, chat_id);
        store.update(cx, |_, cx| {
            cx.on_release(move |_, cx| {
                let acted = cx.default_global::<ActedAnswers>();
                if let Some(chat_id) = acted.stores.remove(&key) {
                    acted.leave(&chat_id);
                }
            })
            .detach();
        });
    }

    fn leave(&mut self, chat_id: &str) {
        if let Some(chat) = self.chats.get_mut(chat_id) {
            chat.stores = chat.stores.saturating_sub(1);
            if chat.stores == 0 {
                self.chats.remove(chat_id);
            }
        }
    }

    /// Store `key` now shows chat `to`: its count, and what was acted on in
    /// its old chat, go with it.
    fn remapped(key: gpui_kit::EntityId, to: &str, cx: &mut App) {
        let acted = cx.default_global::<ActedAnswers>();
        let Some(from) = acted.stores.get(&key).cloned().filter(|from| from != to) else {
            return;
        };
        let answers = acted
            .chats
            .get(&from)
            .map(|c| c.answers.clone())
            .unwrap_or_default();
        acted.leave(&from);
        let chat = acted.chats.entry(to.to_string()).or_default();
        chat.stores += 1;
        chat.answers.extend(answers);
        acted.stores.insert(key, to.to_string());
    }

    /// Whether this answer and words are new (and now acted on).
    pub(crate) fn insert(chat_id: &str, message_id: &str, text: &str, cx: &mut App) -> bool {
        use std::hash::{Hash, Hasher};
        let mut words = std::collections::hash_map::DefaultHasher::new();
        text.hash(&mut words);
        cx.default_global::<ActedAnswers>()
            .chats
            .entry(chat_id.to_string())
            .or_default()
            .answers
            .insert((message_id.to_string(), words.finish()))
    }
}

/// The failed answers already told ([`ChatStoreEvent::AnswerFailed`]), for
/// every chat store: a chat opened again gets its last turn replayed, and
/// one shown in Quick Ask and the main window has two stores, yet a failure
/// is heard once. Running an answer again under its own id (Direct's
/// regenerate, Hermes' Retry) starts a new attempt, whose failure is told.
#[derive(Default)]
struct ToldFailures {
    /// The attempt each answer is on, by chat and answer.
    attempts: HashMap<(String, String), u64>,
    told: std::collections::HashSet<(String, String, u64)>,
}

impl gpui_kit::Global for ToldFailures {}

impl ToldFailures {
    /// Whether this attempt's failure is told now for the first time.
    fn first_telling(&mut self, chat: &str, answer: &str) -> bool {
        let key = (chat.to_string(), answer.to_string());
        let attempt = self.attempts.get(&key).copied().unwrap_or(0);
        self.told.insert((key.0, key.1, attempt))
    }

    fn run_again(&mut self, chat: &str, answer: &str) {
        *self
            .attempts
            .entry((chat.to_string(), answer.to_string()))
            .or_default() += 1;
    }
}

/// Where a step of an answer's version arrows landed: version `index`
/// (1-based) of `total`, and whether it switched the chat's branch on the
/// server (what VoiceOver is told: "Continuing from version 2 of 3", or the
/// arrows' own "Answer 2 of 3").
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct VersionStep {
    pub index: usize,
    pub total: usize,
    pub branch: bool,
}

impl VersionStep {
    /// What VoiceOver hears for this step, in the phone's words.
    pub fn spoken(self, l: &crate::l10n::L10n) -> String {
        if self.branch {
            l.chat_branch_selected_notice(self.index as i64, self.total as i64)
        } else {
            l.desktop_version_of(self.index as i64, self.total as i64)
        }
    }
}

/// What a message typed while a Hermes turn runs does with it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BusyMode {
    /// Goes as the next message, after the turn.
    Next,
    /// Steers the turn after its next tool call.
    Steer,
    /// Changes the turn's course to it, keeping its work so far.
    Redirect,
}

pub struct ChatStore {
    rpc: Rpc,
    subscribe: Subscribe,
    chat_id: String,
    /// A temporary chat: never stored, no history to branch.
    pub temporary: bool,
    /// The model the next answer is from, for the live row's name until
    /// `turn.started` says (a new chat subscribes after it went out).
    pub model_hint: Option<String>,
    /// A Compare Models turn's models, in order: the other answers' names
    /// while they stream.
    pub compare_hint: Vec<String>,
    pub detail: Option<ChatDetail>,
    pub loading: bool,
    pub missing: bool,
    pub live: Option<LiveTurn>,
    pub pending: Option<PendingMessage>,
    /// `turns.send` or `turns.edit` is on its way: an answer is coming.
    awaiting: bool,
    /// The answers this chat waits for (sent or run again from here, or
    /// seen starting): the one that then completes is told once
    /// ([`ChatStoreEvent::AnswerFinished`]).
    expected: std::collections::HashSet<String>,
    /// Stop was pressed before the daemon took the turn: sent once it has.
    stop_requested: bool,
    /// Each answer heard streaming here, with the artifacts it has had
    /// ([`ArtifactsSeen`]): what [`ChatStoreEvent::ArtifactCompleted`]
    /// tells is measured against it.
    artifacts_told: HashMap<String, ArtifactsSeen>,
    /// Answers asked for from this window (a send's, an edit's or a
    /// regenerate's, by id) whose start has not been heard yet: that start
    /// makes every page they write news. Apart from [`Self::expected`],
    /// which also holds answers only heard starting.
    asked: std::collections::HashSet<String>,
    /// Answers (by [`Self::artifact_key`]) whose next snapshot is taken as
    /// their count without being told ([`Self::tell_artifacts`]).
    artifacts_baseline: std::collections::HashSet<String>,
    /// Shown answer version per message (index into `versions`, or
    /// `versions.len()` for the message's own content).
    versions: HashMap<String, usize>,
    /// Ratings given (`Some`) or taken off (`None`) here, until the stored
    /// copy agrees.
    ratings: HashMap<String, Option<i64>>,
    /// Numbers each rating given or taken off ([`Self::rating_saves`]).
    rating_round: u64,
    /// Each answer's rating save still on its way, with its round.
    rating_saves: HashMap<String, (u64, RatingSave)>,
    /// A regenerate's answer (by its new id) and the row key it keeps: the
    /// key of the answer it replaced, so the transcript's row (and what it
    /// is fading) stays one row from the first event to the stored copy.
    row_keys: HashMap<String, String>,
    /// Each such key's newest answer: the one its row shows.
    newest_for_key: HashMap<String, String>,
    /// How many of the newest messages show.
    window: usize,
    rows: Vec<Row>,
    /// Rows that draw, at their top, the rows of a message the server wrote
    /// (`messages[i]`, hidden): its reply's.
    carried: Vec<(Row, usize)>,
    hidden: usize,
    /// Whether older pages remain on the server beyond `detail.messages`.
    remote_has_older: bool,
    /// True while a `chats.loadOlder` RPC is in flight.
    loading_older: bool,
    generation: u64,
    /// What [`Self::queue`] was last asked about (`stored_reply`); `None`
    /// after a read that failed.
    queue_about: Option<Option<(String, bool)>>,
    /// How often [`Self::queue`] was told: a read that fails takes back
    /// nothing told since it was asked.
    queue_told: u64,
    /// The read (its [`Self::generation`]) whose stored copy is shown.
    shown_read: u64,
    /// Answers that finished here, with the read asked for as each ended:
    /// until that read has answered, the stored copy can still be the one
    /// saved mid-stream, whatever overlay now stands.
    ended_at: HashMap<String, u64>,
    /// Bumped when anything but the live answer changes (rows, the stored
    /// copy, versions, ratings), and when the live answer does.
    stored_rev: u64,
    live_rev: u64,
    /// Which answers name their speaker, as last worked out
    /// ([`Self::names_speaker`]).
    speakers: std::cell::RefCell<Option<SpeakerCache>>,
    #[cfg(test)]
    speaker_scans: std::cell::Cell<usize>,
    /// Bumped when the answer being written, or a comparison's other
    /// answer, has other artifacts: what [`Self::artifacts`] reads changes
    /// with this and [`Self::stored_rev`] only, not with every word.
    artifacts_rev: u64,
    /// Messages queued behind the running answer (`queue.*`), and whether
    /// one typed now would be.
    pub queue: QueueState,
    /// A Compare Models turn's other answers, streaming beside `live`.
    pub companions: Vec<LiveTurn>,
    /// The merge writing into an answer (`messages.merge`), until the stored
    /// copy has it.
    pub merge: Option<MergeProgress>,
    /// A version switch on its way to the daemon.
    switching: bool,
    /// A version chosen while a switch was on its way: made the chat's once
    /// that one has landed (the last choice wins).
    queued_version: Option<String>,
    /// The answer edited in place (its row's key), if one is.
    editing_answer: Option<String>,
    /// The parts the pointer is over, by the answer row that acts on them.
    hovered_parts: HashMap<String, String>,
    /// The answer the edit saves to (the version whose text filled the
    /// field), and its words as stored when the edit opened or last saved.
    answer_target: Option<String>,
    answer_original: Option<String>,
    /// The text in the answer's field now: kept here, not only in the row,
    /// which the transcript may drop.
    answer_draft: Option<String>,
    /// [`HeldEdits::epoch`] when this store was made.
    held_epoch: u64,
    /// A message being edited in place, with what its field holds now.
    question_edit: Option<(String, String)>,
    /// What was typed in the edits of messages on a branch no longer shown,
    /// by message: kept until Edit opens that message again or its edit
    /// ends. One message is edited at a time; these wait their turn.
    parked_questions: HashMap<String, String>,
    /// A Save of the answer being edited is on its way: another waits.
    saving_answer: bool,
    /// Bumped whenever the answer being edited is opened, asked for or
    /// closed: a read of an answer's words that answers after another of
    /// these opens nothing.
    answer_edit_round: u64,
    /// A message pair is on its way: another waits.
    adding_pair: bool,
    /// Open WebUI's question or approval waiting in this chat.
    pub prompt: Option<ChatPromptDto>,
    /// Its answer is on its way.
    pub prompt_busy: bool,
    /// Its last answer failed.
    pub prompt_failed: bool,
    /// An MCP form's accept was refused: the field (by name) whose value
    /// did not pass.
    pub prompt_invalid: Option<String>,
    /// A Compact is on its way: another waits.
    pub compacting: bool,
    /// Open WebUI's task checklist for this chat.
    pub tasks: Vec<ChatTaskDto>,
    /// A Hermes agent's work in this chat: subagents, processes, plan.
    pub hermes: Entity<HermesWorkStore>,
    /// Queued answers whose Retry or Remove is on its way.
    pub queued_busy: std::collections::HashSet<String>,
    /// The read each queued answer's last Retry came back at: a copy read
    /// by then shows the failure that Retry answered.
    retried_at: HashMap<String, u64>,
    /// Answers whose turn ended held (`turn.finished` with `held`): the
    /// server holds their question and answers it under new ids, so a reply
    /// that names one later starts no overlay for it.
    held_answers: std::collections::HashSet<String>,
    /// Bumped by every `chatPrompts.get` asked and every
    /// `chatPrompts.changed`: a reply asked before the latest is dropped.
    prompt_round: u64,
    /// The `chatPrompts.get` on its way.
    _prompt_fetch: Option<Task<()>>,
    /// The answer or decision on its way (never dropped by a fetch, which
    /// would leave the card busy).
    _prompt: Option<Task<()>>,
    _fetch: Option<Task<()>>,
    _older_fetch: Option<Task<()>>,
    _refetch: Option<Task<()>>,
    _queue: Option<Task<()>>,
    _hermes: Subscription,
    /// The composer's switches and tools now, for a regenerate or an edit:
    /// the turn goes out with what the composer shows, as a send does.
    switches: Option<ReadSwitches>,
    /// Code blocks run here (Run), each with the round it was started in:
    /// on screen only, as Open WebUI's web client keeps them, and gone with
    /// the store.
    code_runs: HashMap<CodeBlockAt, (u64, CodeRun)>,
    code_round: u64,
    /// [`RowItem::code_runs`], by the answer (shown version) the runs are of.
    code_run_revs: HashMap<String, u64>,
}

impl EventEmitter<ChatStoreEvent> for ChatStore {}

impl ChatStore {
    /// Opens `chat_id`: subscribes to its scope and fetches it.
    pub fn new(rpc: Rpc, subscribe: Subscribe, chat_id: String, cx: &mut Context<Self>) -> Self {
        let hermes = cx.new(|_| HermesWorkStore::new(rpc.clone(), chat_id.clone()));
        let hermes_seen = cx.observe(&hermes, |_, _, cx| cx.notify());
        let mut store = Self {
            rpc,
            subscribe,
            chat_id,
            temporary: false,
            model_hint: None,
            compare_hint: vec![],
            detail: None,
            loading: true,
            missing: false,
            live: None,
            pending: None,
            awaiting: false,
            expected: Default::default(),
            stop_requested: false,
            artifacts_told: HashMap::new(),
            asked: Default::default(),
            artifacts_baseline: Default::default(),
            versions: HashMap::new(),
            ratings: HashMap::new(),
            rating_round: 0,
            rating_saves: HashMap::new(),
            row_keys: HashMap::new(),
            newest_for_key: HashMap::new(),
            window: PAGE,
            rows: vec![],
            carried: vec![],
            hidden: 0,
            remote_has_older: false,
            loading_older: false,
            generation: 0,
            queue_about: None,
            queue_told: 0,
            shown_read: 0,
            ended_at: HashMap::new(),
            stored_rev: 0,
            live_rev: 0,
            speakers: Default::default(),
            #[cfg(test)]
            speaker_scans: Default::default(),
            artifacts_rev: 0,
            queue: empty_queue(String::new()),
            companions: vec![],
            merge: None,
            switching: false,
            queued_version: None,
            editing_answer: None,
            hovered_parts: HashMap::new(),
            answer_target: None,
            answer_original: None,
            answer_draft: None,
            held_epoch: 0,
            question_edit: None,
            parked_questions: HashMap::new(),
            saving_answer: false,
            answer_edit_round: 0,
            adding_pair: false,
            prompt: None,
            prompt_busy: false,
            prompt_failed: false,
            prompt_invalid: None,
            compacting: false,
            prompt_round: 0,
            _prompt_fetch: None,
            tasks: vec![],
            hermes,
            queued_busy: Default::default(),
            retried_at: HashMap::new(),
            held_answers: Default::default(),
            _prompt: None,
            _fetch: None,
            _older_fetch: None,
            _refetch: None,
            _queue: None,
            _hermes: hermes_seen,
            switches: None,
            code_runs: HashMap::new(),
            code_round: 0,
            code_run_revs: HashMap::new(),
        };
        store.queue.chat_id = store.chat_id.clone();
        // Edits left open when this chat was last shown come back.
        let held = cx.default_global::<HeldEdits>();
        store.held_epoch = held.epoch;
        if let Some(held) = held.edits.get(&store.chat_id).cloned() {
            store.editing_answer = held.answer;
            store.answer_target = held.answer_target;
            store.answer_original = held.answer_original;
            store.answer_draft = held.answer_draft;
            store.question_edit = held.question;
            store.parked_questions = held.parked_questions;
        }
        store.resubscribe(cx);
        store.fetch(cx);
        store.refresh_queue(cx);
        store
    }

    // ── Open WebUI prompts ──────────────────────────────────────────────

    /// `chatPrompts.get`: the question or approval waiting in this chat (a
    /// saved one is looked up again each time).
    pub fn refresh_prompt(&mut self, cx: &mut Context<Self>) {
        if self.temporary {
            return;
        }
        let call = self.rpc.call::<methods::ChatPromptsGet>(&ChatPromptRef {
            chat_id: self.chat_id.clone(),
        });
        self.prompt_round += 1;
        let round = self.prompt_round;
        self._prompt_fetch = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                if let Ok(state) = call.await {
                    let _ = this.update(cx, |s, cx| {
                        // A `chatPrompts.changed` came after it was asked.
                        if s.prompt_round == round {
                            s.set_prompt(state, cx);
                        }
                    });
                }
            },
        ));
    }

    fn set_prompt(&mut self, state: ChatPromptState, cx: &mut Context<Self>) {
        if state.chat_id != self.chat_id {
            return;
        }
        let same = self.prompt.as_ref().map(|p| &p.id) == state.prompt.as_ref().map(|p| &p.id);
        if !same {
            self.prompt_busy = false;
            self.prompt_failed = false;
            self.prompt_invalid = None;
        }
        if self.prompt != state.prompt || !same {
            self.prompt = state.prompt;
            cx.notify();
        }
    }

    /// Answers the waiting `askUser` prompt's questions.
    pub fn answer_prompt(&mut self, answers: Vec<ChatPromptAnswerItem>, cx: &mut Context<Self>) {
        let Some(prompt) = &self.prompt else { return };
        if self.prompt_busy {
            return;
        }
        let call = self
            .rpc
            .call::<methods::ChatPromptsAnswer>(&ChatPromptAnswer {
                chat_id: self.chat_id.clone(),
                prompt_id: prompt.id.clone(),
                answers,
            });
        self.prompt_call(call, cx);
    }

    /// Approves or refuses the waiting approval or confirmation, or
    /// declines the questions.
    pub fn decide_prompt(&mut self, approved: bool, cx: &mut Context<Self>) {
        let Some(prompt) = &self.prompt else { return };
        if self.prompt_busy {
            return;
        }
        let call = self
            .rpc
            .call::<methods::ChatPromptsDecide>(&ChatPromptDecision {
                chat_id: self.chat_id.clone(),
                prompt_id: prompt.id.clone(),
                approved,
            });
        self.prompt_call(call, cx);
    }

    /// Answers the waiting MCP server's request: its form accepted with
    /// `values`, declined or cancelled. A value that does not pass leaves
    /// the request waiting, with the field named in `prompt_invalid`.
    pub fn elicit_prompt(
        &mut self,
        action: ChatElicitationAction,
        values: Vec<ChatElicitationValueDto>,
        cx: &mut Context<Self>,
    ) {
        let Some(prompt) = &self.prompt else { return };
        if self.prompt_busy || prompt.kind != ChatPromptKind::Elicitation {
            return;
        }
        let prompt_id = prompt.id.clone();
        let call = self
            .rpc
            .call::<methods::ChatPromptsElicit>(&ChatPromptElicitation {
                chat_id: self.chat_id.clone(),
                prompt_id: prompt_id.clone(),
                action,
                values,
            });
        self.prompt_busy = true;
        self.prompt_failed = false;
        self.prompt_invalid = None;
        cx.notify();
        self._prompt = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    // A reply about a request that has since gone says
                    // nothing about the one on screen.
                    if s.prompt.as_ref().map(|p| &p.id) != Some(&prompt_id) {
                        return;
                    }
                    match result {
                        Ok(r) if r.accepted => {}
                        Ok(r) => {
                            s.prompt_busy = false;
                            if r.invalid_field.is_some() {
                                s.prompt_invalid = r.invalid_field;
                                cx.notify();
                            } else {
                                s.refresh_prompt(cx);
                            }
                        }
                        Err(e) => {
                            s.prompt_busy = false;
                            s.prompt_failed = true;
                            s.failed(ChatAction::Prompt, &e, cx);
                            cx.notify();
                        }
                    }
                });
            }),
        );
    }

    fn prompt_call(
        &mut self,
        call: impl std::future::Future<Output = Result<AcceptedResult, RpcError>> + 'static,
        cx: &mut Context<Self>,
    ) {
        self.prompt_busy = true;
        self.prompt_failed = false;
        cx.notify();
        self._prompt = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| match result {
                    // The card goes with `chatPrompts.changed`; until then
                    // it stays busy.
                    Ok(AcceptedResult { accepted: true }) => {}
                    // Already answered (elsewhere, or timed out).
                    Ok(_) => {
                        s.prompt_busy = false;
                        s.refresh_prompt(cx);
                    }
                    Err(e) => {
                        s.prompt_busy = false;
                        s.prompt_failed = true;
                        s.failed(ChatAction::Prompt, &e, cx);
                        cx.notify();
                    }
                });
            }),
        );
    }

    // ── Queued answers ──────────────────────────────────────────────────

    /// Sends a queued answer again now (optionally without the reasoning
    /// effort the provider refused).
    pub fn retry_queued(
        &mut self,
        message_id: &str,
        without_reasoning_effort: bool,
        cx: &mut Context<Self>,
    ) {
        let call = self.rpc.call::<methods::TurnsRetryQueued>(&QueuedTurnRef {
            chat_id: self.chat_id.clone(),
            message_id: message_id.to_string(),
            without_reasoning_effort,
        });
        let call = async move { call.await.map(|_| conduit_protocol::OkResult { ok: true }) };
        self.queued_call(message_id, call, true, cx);
    }

    /// Removes a queued answer before it goes out.
    pub fn remove_queued(&mut self, message_id: &str, cx: &mut Context<Self>) {
        let call = self.rpc.call::<methods::TurnsRemoveQueued>(&QueuedTurnRef {
            chat_id: self.chat_id.clone(),
            message_id: message_id.to_string(),
            without_reasoning_effort: false,
        });
        self.queued_call(message_id, call, false, cx);
    }

    /// Runs a queued answer's Retry (`retry`) or Remove, then reads the
    /// chat again.
    fn queued_call(
        &mut self,
        message_id: &str,
        call: impl std::future::Future<Output = Result<conduit_protocol::OkResult, RpcError>> + 'static,
        retry: bool,
        cx: &mut Context<Self>,
    ) {
        if !self.queued_busy.insert(message_id.to_string()) {
            return;
        }
        cx.notify();
        let id = message_id.to_string();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                s.queued_busy.remove(&id);
                match result {
                    Err(e) => s.failed(ChatAction::Queued, &e, cx),
                    Ok(r) if retry && r.ok => s.retried(&id, cx),
                    Ok(_) => {}
                }
                s.fetch(cx);
                cx.notify();
            });
        })
        .detach();
    }

    // ── Queue ───────────────────────────────────────────────────────────

    /// A message typed now would be queued behind the running answer, or
    /// behind an answer that waits in the outbox (sent while offline): the
    /// daemon still writes that one, and a turn sent beside it is refused
    /// as the chat is busy. Queued, it goes out once that answer has (as
    /// on the phone).
    pub fn queue_offered(&self) -> bool {
        self.queue.offer && (self.is_streaming() || self.answer_queued() || self.question_held())
    }

    /// The newest message is a question the server holds until a reply
    /// still running in the chat ends: a message sent now would go under
    /// it, and the server answers a held question only while nothing does.
    pub fn question_held(&self) -> bool {
        self.messages()
            .last()
            .is_some_and(|m| m.role == "user" && m.held)
    }

    /// The newest answer waits in the outbox: its stored row shows it
    /// queued.
    pub fn answer_queued(&self) -> bool {
        self.messages()
            .last()
            .is_some_and(|m| m.role == "assistant" && m.queued.is_some())
    }

    /// The newest answer is streaming still, and is known to be none to stop:
    /// it only waits to be sent (it shows as queued), or the daemon follows a
    /// reply here that is not this account's (`queue.stop`). Where nothing is
    /// known, a reply keeps its Stop, the only way out of one a crash left
    /// streaming.
    pub fn answer_waits(&self) -> bool {
        self.is_streaming()
            && !self.writes()
            && !self.queue.stop
            && (self.queue.answering || self.answer_queued())
    }

    fn set_queue(&mut self, queue: QueueState, cx: &mut Context<Self>) {
        if queue.chat_id != self.chat_id {
            return;
        }
        self.queue_told += 1;
        if queue != self.queue {
            self.queue = queue;
            cx.notify();
        }
    }

    /// Runs a `queue.*` call and shows the queue it answers with; a refusal
    /// is reported (the task says whether it went through).
    fn queue_call<M>(&mut self, params: M::Params, cx: &mut Context<Self>) -> Task<bool>
    where
        M: conduit_daemon::protocol::RpcMethod<Result = QueueState>,
    {
        let call = self.rpc.call::<M>(&params);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            this.update(cx, |s, cx| match result {
                Ok(queue) => {
                    s.set_queue(queue, cx);
                    true
                }
                Err(e) => {
                    s.failed(ChatAction::Queue, &e, cx);
                    false
                }
            })
            .unwrap_or(false)
        })
    }

    /// Queues a message behind the running answer.
    pub fn queue_add(&mut self, add: QueueAdd, cx: &mut Context<Self>) -> Task<bool> {
        self.queue_call::<methods::QueueAdd>(add, cx)
    }

    pub fn queue_edit(&mut self, draft_id: &str, text: &str, cx: &mut Context<Self>) -> Task<bool> {
        let edit = QueueEdit {
            chat_id: self.chat_id.clone(),
            draft_id: draft_id.to_string(),
            text: text.to_string(),
        };
        self.queue_call::<methods::QueueEdit>(edit, cx)
    }

    pub fn queue_remove(&mut self, draft_id: &str, cx: &mut Context<Self>) -> Task<bool> {
        let draft = QueueDraftRef {
            chat_id: self.chat_id.clone(),
            draft_id: draft_id.to_string(),
        };
        self.queue_call::<methods::QueueRemove>(draft, cx)
    }

    pub fn queue_retry(&mut self, cx: &mut Context<Self>) -> Task<bool> {
        let chat = ChatRef {
            id: self.chat_id.clone(),
        };
        self.queue_call::<methods::QueueRetry>(chat, cx)
    }

    /// Stops the running answer and sends one queued message now. The task
    /// says the core's outcome (`admitted`, `stopFailed`, ...).
    pub fn queue_send_now(
        &mut self,
        draft_id: &str,
        cx: &mut Context<Self>,
    ) -> Task<Option<String>> {
        let call = self.rpc.call::<methods::QueueSendNow>(&QueueDraftRef {
            chat_id: self.chat_id.clone(),
            draft_id: draft_id.to_string(),
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            this.update(cx, |s, cx| match result {
                Ok(QueueSendNowResult { outcome, queue }) => {
                    s.set_queue(queue, cx);
                    Some(outcome)
                }
                Err(e) => {
                    s.failed(ChatAction::Queue, &e, cx);
                    None
                }
            })
            .ok()
            .flatten()
        })
    }

    // ── Hermes busy turn ────────────────────────────────────────────────

    /// A message typed while Hermes works: steers the running turn,
    /// redirects it, or goes as the next message (`turns.steer`).
    pub fn steer(
        &mut self,
        text: String,
        mentions: Vec<ComposerMentionDto>,
        mode: BusyMode,
        cx: &mut Context<Self>,
    ) -> Task<Result<SteerResult, RpcError>> {
        let call = self.rpc.call::<methods::TurnsSteer>(&SteerTurn {
            chat_id: self.chat_id.clone(),
            text,
            mentions,
            steer: mode == BusyMode::Steer,
            redirect: mode == BusyMode::Redirect,
        });
        cx.background_spawn(call)
    }

    /// A chat this window just started with `turns.send`: the message sent
    /// and the answer it waits for show at once.
    pub fn started(
        &mut self,
        pending: PendingMessage,
        accepted: &SendTurnAccepted,
        temporary: bool,
        cx: &mut Context<Self>,
    ) {
        self.temporary = temporary;
        self.pending = Some(PendingMessage {
            message_id: Some(accepted.user_message_id.clone()),
            ..pending
        });
        self.expect_answer(&accepted.assistant_message_id, None);
        self.rebuild(cx);
    }

    /// The daemon, for what a chat's views call themselves (an MCP App).
    pub fn rpc(&self) -> Rpc {
        self.rpc.clone()
    }

    pub fn chat_id(&self) -> &str {
        &self.chat_id
    }

    pub fn title(&self) -> Option<&str> {
        self.detail.as_ref().map(|d| d.summary.title.as_str())
    }

    pub fn messages(&self) -> &[ChatMessageDto] {
        self.detail
            .as_ref()
            .map(|d| d.messages.as_slice())
            .unwrap_or_default()
    }

    fn resubscribe(&self, cx: &mut App) {
        (self.subscribe)(Some(&self.chat_id), cx);
    }

    // ── Fetching ────────────────────────────────────────────────────────

    /// `chats.get`, then settle what the stored copy now has.
    pub fn fetch(&mut self, cx: &mut Context<Self>) {
        // A saved prompt goes and comes with the stored copy.
        self.refresh_prompt(cx);
        self.generation += 1;
        let generation = self.generation;
        let call = self.rpc.call::<methods::ChatsGet>(&ChatRef {
            id: self.chat_id.clone(),
        });
        self.loading_older = false;
        self._older_fetch = None;
        self.loading = self.detail.is_none();
        self._fetch = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| s.fetched(generation, result, cx));
            }),
        );
    }

    fn fetched(
        &mut self,
        generation: u64,
        result: Result<conduit_protocol::ChatResult, RpcError>,
        cx: &mut Context<Self>,
    ) {
        if generation != self.generation {
            return;
        }
        self.read_answered();
        self.loading = false;
        match result {
            Ok(result) => match result.chat {
                Some(detail) => {
                    self.tasks = detail.tasks.clone();
                    // A Hermes agent works here: follow its work while the
                    // chat is open.
                    if detail.abilities.hermes_work && !self.hermes.read(cx).watching() {
                        self.hermes.update(cx, |h, cx| h.watch(cx));
                    }
                    self.remote_has_older = detail.has_older;
                    self.detail = Some(detail);
                    self.shown_read = generation;
                    self.missing = false;
                    if self.settle() {
                        self.fetch_again(cx);
                    }
                    self.follow_stored_reply(cx);
                }
                // A temporary chat is not stored until the daemon has it in
                // memory; only a chat that is neither pending nor live is
                // gone.
                None if self.pending.is_none() && self.live.is_none() => {
                    self.missing = true;
                    cx.emit(ChatStoreEvent::Missing);
                }
                None => {}
            },
            Err(e) => {
                log::warn!("chats.get: {e}");
                // A Hermes chat whose history may have changed on the
                // gateway, which could not be read: what it showed before is
                // not shown as current.
                if e.args.get("reason").map(String::as_str) == Some("staleNotRead")
                    && let Some(detail) = self.detail.as_mut()
                {
                    detail.messages.clear();
                }
                cx.emit(ChatStoreEvent::Failed {
                    action: ChatAction::Load,
                    error: e.to_string(),
                    reason: None,
                    args: Default::default(),
                });
            }
        }
        self.rebuild(cx);
    }

    /// Drops the pending message and a finished (or queued) overlay once
    /// the stored copy has them, and ratings the stored copy now agrees
    /// with. Returns whether the overlay stays because the stored copy is
    /// behind it.
    ///
    /// The answer finishes in place: right after a turn ends the server
    /// can still hold the copy it saved mid-stream, the answer's opening
    /// words. Swapping that in would collapse the answer for a moment, so
    /// the overlay stays until the stored copy has caught up (or a few
    /// fetches later, when the stored copy wins).
    fn settle(&mut self) -> bool {
        let Some(detail) = &self.detail else {
            return false;
        };
        let messages = &detail.messages;
        if let Some(pending) = &self.pending
            && let Some(id) = &pending.message_id
            && messages.iter().any(|m| &m.id == id)
        {
            self.pending = None;
        }
        let mut behind = false;
        // An answer the daemon queued instead of starting gets no turn
        // events, so its overlay never stops streaming: the stored row that
        // shows it queued takes its place. An answer that has streamed
        // keeps its overlay until the turn's own events end it.
        // A continuation that has ended may leave the stored text as it
        // was (nothing added): only a copy behind its final text waits.
        let stale = self.live.as_ref().and_then(|l| {
            if l.continued.is_some() && !l.streaming() {
                None
            } else {
                l.stale_text.as_deref()
            }
        });
        // A comparison's first answer holds the columns: it stays until the
        // others have ended too.
        let others = self.companions.iter().any(LiveTurn::streaming);
        if let Some(live) = &self.live
            && ((!live.streaming() && !others)
                || (!live.heard && stored_queued(messages, &live.message_id)))
            && stored_has_answer(messages, &live.message_id, stale)
        {
            if live.behind < BEHIND_TRIES && stored_behind(messages, &live.message_id, &live.text) {
                behind = true;
            } else {
                self.live = None;
            }
        }
        // A held finish missed while away: the stored copy ends with the
        // held question, and the answer the overlay waits for is gone from it
        // for good. A send still on its way keeps its overlay, and so does a
        // turn that started after this copy was asked for.
        if self.pending.is_none()
            && let Some(live) = &self.live
            && !live.awaiting_id
            && self.generation > live.since
            && messages.last().is_some_and(|m| m.role == "user" && m.held)
            && !messages.iter().any(|m| m.id == live.message_id)
        {
            self.held_answers.insert(live.message_id.clone());
            self.live = None;
            self.companions.clear();
        }
        // A comparison's other answers settle once the stored copy has each
        // (they are versions of the first answer there).
        if self.live.is_none() {
            self.companions
                .retain(|c| c.streaming() || !stored_has_answer(messages, &c.message_id, None));
        }
        // A finished merge, once the stored copy shows it (or it failed).
        if let Some(merge) = &self.merge
            && !merge.running
            && (merge.error.is_some() || stored_merged(messages, &merge.target_id).is_some())
        {
            self.merge = None;
        }
        self.ratings
            .retain(|id, rating| !messages.iter().any(|m| &m.id == id && m.rating == *rating));
        behind
    }

    /// The stored copy is behind the finished answer: fetch again shortly.
    fn fetch_again(&mut self, cx: &mut Context<Self>) {
        let Some(live) = &mut self.live else {
            return;
        };
        live.behind += 1;
        self._refetch = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                cx.background_executor().timer(BEHIND_RETRY).await;
                let _ = this.update(cx, |s, cx| s.fetch(cx));
            }),
        );
    }

    // ── Events ──────────────────────────────────────────────────────────

    /// Tells the views that answer `message_id` failed, with the error its
    /// row shows, once per attempt ([`ToldFailures`]).
    fn tell_failed(
        &mut self,
        message_id: &str,
        error: Option<MessageBlockDto>,
        cx: &mut Context<Self>,
    ) {
        let Some(error) = error else {
            return;
        };
        if cx
            .default_global::<ToldFailures>()
            .first_telling(&self.chat_id, message_id)
        {
            cx.emit(ChatStoreEvent::AnswerFailed {
                error: Box::new(error),
            });
        }
    }

    /// What "an artifact completed" means, in one place. Answer
    /// `message_id`, streaming, now has `artifacts`: told when one is new to
    /// it ([`ArtifactsSeen`]). The rule: an answer's next snapshot is a
    /// silent baseline whenever its start (or a reconnect's catch-up) is
    /// heard and this window did not ask for it at that moment, and when it
    /// was never heard before; only a start this window asked for begins
    /// from what it set (nothing for a send or a regenerate, the pages it
    /// has for Continue Response); pages added after that are told.
    fn tell_artifacts(
        &mut self,
        message_id: &str,
        artifacts: &[ArtifactDto],
        cx: &mut Context<Self>,
    ) {
        // Counted, and told, under the answer's one key: a regenerate's new
        // id shares the count its start reset under the row's key.
        let key = self.artifact_key(message_id);
        let resumed = self.artifacts_baseline.remove(&key);
        let new = match self.artifacts_told.get_mut(&key) {
            Some(seen) if !resumed => seen.take(artifacts),
            _ => {
                self.artifacts_told
                    .insert(key.clone(), ArtifactsSeen::of(artifacts));
                false
            }
        };
        if new {
            cx.emit(ChatStoreEvent::ArtifactCompleted {
                message_id: message_id.to_string(),
                key,
            });
        }
    }

    /// Answer `message_id`, asked for here, starts (again) from
    /// `artifacts`, whatever was heard of it before
    /// ([`Self::tell_artifacts`]).
    fn start_artifacts(&mut self, message_id: &str, artifacts: &[ArtifactDto]) {
        let key = self.artifact_key(message_id);
        self.artifacts_baseline.remove(&key);
        self.artifacts_told
            .insert(key, ArtifactsSeen::of(artifacts));
    }

    /// The artifacts of the chat as this window shows it, oldest first:
    /// each row's shown version (its arrows' choice), and the answer being
    /// written. Older messages not loaded into rows yet count too.
    pub fn artifacts(&self) -> Vec<ShownArtifact> {
        let messages = self.messages();
        let siblings: std::collections::HashSet<&str> = messages
            .iter()
            .flat_map(|m| {
                m.versions
                    .iter()
                    .filter(move |v| v.id != m.id)
                    .map(|v| v.id.as_str())
            })
            .collect();
        // Each answer the row shows, with the key its blocks go by: the
        // row's, or for a Compare Models answer each column's answer, in
        // the columns' order.
        let columns = |m: &ChatMessageDto, key: &str| -> Vec<(String, Vec<ArtifactDto>)> {
            compare_columns(m)
                .into_iter()
                .map(|c| {
                    let artifacts = answer_artifacts(m, &c.answer_id);
                    let key = if c.current {
                        key.to_string()
                    } else {
                        c.answer_id
                    };
                    (key, artifacts)
                })
                .collect()
        };
        let stored = |i: usize, key: String| -> Vec<(String, Vec<ArtifactDto>)> {
            let Some(m) = messages.get(i).filter(|m| m.role == "assistant") else {
                return vec![];
            };
            if m.comparison.len() > 1 {
                return columns(m, &key);
            }
            let shown = self
                .versions
                .get(&m.id)
                .copied()
                .filter(|ix| *ix < m.versions.len());
            let artifacts = match shown {
                Some(ix) => m.versions[ix].artifacts.clone(),
                None => m.artifacts.clone(),
            };
            vec![(key, artifacts)]
        };
        let older = (0..self.hidden).filter(|i| {
            messages
                .get(*i)
                .is_some_and(|m| !siblings.contains(m.id.as_str()))
        });
        let rows = older.map(Row::Stored).chain(self.rows.iter().copied());
        let mut out = vec![];
        for row in rows {
            let key = self.row_key(row);
            // A regenerate whose row still draws the answer it replaces:
            // that answer's pages, as the row shows them, until the new
            // one's words take its place.
            let replaced = match row {
                Row::Live => self
                    .live
                    .as_ref()
                    .and_then(|l| self.replaced_answer_shown(l)),
                _ => None,
            };
            let answers = match (row, replaced) {
                (Row::Stored(i), _) => stored(i, key),
                (Row::Live, Some(old)) if old.comparison.len() > 1 => columns(old, &key),
                (Row::Live, Some(old)) => vec![(key, old.artifacts.clone())],
                (Row::Live, None) => {
                    let Some(l) = &self.live else { continue };
                    // One answer of a stored comparison run again: its column
                    // shows the answer being written, the others stay as
                    // they are (as the row draws them).
                    let regenerated = l
                        .replaces
                        .as_deref()
                        .and_then(|id| messages.iter().find(|m| m.id == id))
                        .filter(|m| m.comparison.len() > 1 && self.companions.is_empty());
                    match regenerated {
                        Some(m) => compare_columns(m)
                            .into_iter()
                            .map(|c| {
                                if l.replaces.as_deref() == Some(c.answer_id.as_str()) {
                                    (l.message_id.clone(), l.artifacts.clone())
                                } else {
                                    let artifacts = answer_artifacts(m, &c.answer_id);
                                    (c.answer_id, artifacts)
                                }
                            })
                            .collect(),
                        // The answer being written, then a comparison's other
                        // answers in their columns' order.
                        None => std::iter::once((key.clone(), l.artifacts.clone()))
                            .chain(
                                self.companions
                                    .iter()
                                    .map(|c| (c.message_id.clone(), c.artifacts.clone())),
                            )
                            .collect(),
                    }
                }
                (Row::Pending | Row::Waiting, _) => continue,
            };
            for (key, artifacts) in answers {
                let key = self.artifact_key(&key);
                out.extend(
                    artifacts
                        .into_iter()
                        // A kind this build does not know is not drawn.
                        .filter(|a| a.kind != conduit_protocol::ArtifactKindDto::Unknown)
                        .map(|artifact| ShownArtifact {
                            key: key.clone(),
                            artifact,
                        }),
                );
            }
        }
        out
    }

    /// Tells the views that answer `message_id`, which this chat waited
    /// for, completed with `text`; nothing for an answer it did not wait
    /// for (a turn that ended elsewhere, replayed when the chat opens) or
    /// one that says nothing.
    fn tell_finished(&mut self, message_id: &str, text: String, cx: &mut Context<Self>) {
        if !self.expected.remove(message_id) || text.trim().is_empty() {
            return;
        }
        cx.emit(ChatStoreEvent::AnswerFinished {
            message_id: message_id.to_string(),
            text,
        });
    }

    /// The read asked for last has answered, an error included, or a copy
    /// was taken in its place: the answers that ended before it have their
    /// stored copy.
    fn read_answered(&mut self) {
        let answered = self.generation;
        self.ended_at.retain(|_, at| *at > answered);
    }

    /// Whether answer `message_id`, which finished with `finished`, can be
    /// read aloud from the stored copy (read aloud reads it there, by its
    /// id, as an answer or as a version of one, as a comparison's other
    /// answers are kept): `Ready` once that copy holds all of it; `Waiting`
    /// while an overlay of it still stands over a copy that may be behind,
    /// or the read asked for as it ended has not answered;
    /// `Gone` when the answer is no longer in the chat, or the overlay was
    /// let go with the copy still short of it (all of it can't be known).
    pub fn answer_readiness(&self, message_id: &str, finished: &str) -> AnswerReadiness {
        let overlay = self
            .live
            .as_ref()
            .is_some_and(|l| l.message_id == message_id)
            || self.companions.iter().any(|c| c.message_id == message_id);
        if overlay || self.ended_at.contains_key(message_id) {
            return AnswerReadiness::Waiting;
        }
        let stored = self.messages().iter().find_map(|m| {
            if m.id == message_id {
                return (!m.streaming).then_some(m.content.as_str());
            }
            m.versions
                .iter()
                .find(|v| v.id == message_id)
                .map(|v| v.content.as_str())
        });
        match stored {
            Some(text) if text.trim().len() >= finished.trim().len() => AnswerReadiness::Ready,
            None if self.loading => AnswerReadiness::Waiting,
            _ => AnswerReadiness::Gone,
        }
    }

    /// A daemon event (the window forwards every one; the store picks its
    /// own).
    pub fn on_event(&mut self, event: &Event, cx: &mut Context<Self>) {
        // A comparison's other answers: their own overlays, never `live`.
        if self.on_companion_event(event, cx) {
            return;
        }
        match event {
            Event::TurnStarted(e) if e.chat_id == self.chat_id => {
                // Asked for from this window at this moment: a send on its
                // way, one whose reply named it, or a regenerate or
                // Continue Response still waiting for its id.
                let asked = self.asked.remove(&e.message_id)
                    || self.awaiting
                    || self.live.as_ref().is_some_and(|l| l.awaiting_id);
                // A comparison's other answers are waited for only in the
                // window whose turn this is: one opened while it runs is
                // told of each answer's start again, finished ones too. Its
                // first is waited for as any answer is, unless it was over
                // before this window came.
                if self.awaiting || self.expected.contains(&e.message_id) {
                    self.expected.extend(e.companion_ids.iter().cloned());
                }
                if !e.over.contains(&e.message_id) {
                    self.expected.insert(e.message_id.clone());
                }
                let generation = self.generation;
                let live = self.live_for(&e.message_id);
                live.since = generation;
                live.heard = true;
                live.model = Some(e.model.clone());
                live.phase = LivePhase::Streaming;
                // Under the keys the answers now go by ([`Self::live_for`]
                // may have named a regenerate's placeholder).
                for id in std::iter::once(&e.message_id).chain(&e.companion_ids) {
                    let key = self.artifact_key(id);
                    if !asked {
                        self.artifacts_baseline.insert(key);
                    } else if !self.artifacts_told.contains_key(&key) {
                        self.start_artifacts(id, &[]);
                    }
                }
                let hints = self.compare_hint.clone();
                self.companions = e
                    .companion_ids
                    .iter()
                    .filter(|id| **id != e.message_id)
                    .enumerate()
                    .map(|(i, id)| LiveTurn {
                        model: hints.get(i + 1).cloned(),
                        since: generation,
                        ..LiveTurn::new(id.clone())
                    })
                    .collect();
                self.rebuild(cx);
            }
            Event::MessagesMerge(p) if p.chat_id == self.chat_id => {
                let ended = !p.running;
                if let Some(error) = &p.error {
                    cx.emit(ChatStoreEvent::Failed {
                        action: ChatAction::Merge,
                        error: error.clone(),
                        reason: Some(error.clone()),
                        args: Default::default(),
                    });
                }
                self.merge = Some(p.clone());
                self.stored_rev += 1;
                if ended {
                    self.fetch(cx);
                }
                cx.notify();
            }
            Event::TurnDelta(e) if e.chat_id == self.chat_id => {
                let live = self.live_for(&e.message_id);
                live.heard = true;
                if live.streaming() {
                    live.text = e.text.clone();
                }
                self.live_rev += 1;
                cx.notify();
            }
            Event::TurnBlocks(e) if e.chat_id == self.chat_id => {
                if let Some(tasks) = &e.tasks
                    && *tasks != self.tasks
                {
                    self.tasks = tasks.clone();
                }
                let blocks = known_blocks(&e.blocks);
                // The row draws the answer it replaces until these blocks
                // show something: [`Self::artifacts`] follows that too.
                let replaced = self.shows_replaced_answer();
                let live = self.live_for(&e.message_id);
                live.heard = true;
                live.blocks = blocks;
                let changed = live.artifacts != e.artifacts;
                if changed {
                    live.artifacts = e.artifacts.clone();
                }
                if changed || self.shows_replaced_answer() != replaced {
                    self.artifacts_rev += 1;
                }
                self.live_rev += 1;
                self.tell_artifacts(&e.message_id, &e.artifacts, cx);
                // The overlay is new or it changed size: rows are rebuilt
                // only when it first appears.
                if !self.rows.contains(&Row::Live) {
                    self.rebuild(cx);
                } else {
                    cx.notify();
                }
            }
            Event::TurnCompleted(e) if e.chat_id == self.chat_id => {
                let live = self.live_for(&e.message_id);
                live.heard = true;
                live.text = e.text.clone();
                live.phase = LivePhase::Completed;
                self.fetch(cx);
                self.ended_at.insert(e.message_id.clone(), self.generation);
                self.rebuild(cx);
                let text = e.text.clone();
                self.tell_finished(&e.message_id, text, cx);
            }
            Event::TurnFailed(e) if e.chat_id == self.chat_id => {
                self.expected.remove(&e.message_id);
                let live = self.live_for(&e.message_id);
                live.heard = true;
                if !e.partial_text.is_empty() {
                    live.text = e.partial_text.clone();
                }
                live.phase = LivePhase::Failed {
                    code: e.code.clone(),
                    detail: e.args.get("detail").cloned().filter(|d| !d.is_empty()),
                    kind: e.args.get("type").cloned().filter(|d| !d.is_empty()),
                };
                let error = live.error_block();
                self.fetch(cx);
                self.rebuild(cx);
                self.tell_failed(&e.message_id, error, cx);
            }
            // The server holds the question until another reply ends, and
            // the answer this overlay waited for is gone: the stored copy,
            // fetched now, shows the question waiting. A regenerate still
            // waiting for its answer's id is that turn (one runs per chat),
            // and a comparison's other answers are held with it.
            Event::TurnFinished(e) if e.chat_id == self.chat_id && e.held => {
                self.expected.remove(&e.message_id);
                self.held_answers.insert(e.message_id.clone());
                if self
                    .live
                    .as_ref()
                    .is_some_and(|live| live.message_id == e.message_id || live.awaiting_id)
                {
                    self.live = None;
                    self.companions.clear();
                }
                self.fetch(cx);
                self.rebuild(cx);
            }
            // Unscoped; a fallback for a lost `turn.completed`/`turn.failed`.
            // A queued hand-off (`queued`) ends the overlay as a finished
            // answer would: the stored row, fetched now, shows it queued.
            Event::TurnFinished(e) if e.chat_id == self.chat_id => {
                if !e.queued && self.companions_over() {
                    self.fetch(cx);
                }
                if let Some(live) = &mut self.live
                    && live.message_id == e.message_id
                    && live.streaming()
                {
                    live.phase = if e.ok {
                        LivePhase::Completed
                    } else {
                        LivePhase::Failed {
                            code: e.code.clone().unwrap_or_default(),
                            detail: None,
                            kind: None,
                        }
                    };
                    let error = live.error_block();
                    let text = live.text.clone();
                    self.fetch(cx);
                    self.rebuild(cx);
                    self.tell_failed(&e.message_id, error, cx);
                    if e.ok && !e.queued {
                        self.ended_at.insert(e.message_id.clone(), self.generation);
                        self.tell_finished(&e.message_id, text, cx);
                    } else if !e.queued {
                        self.expected.remove(&e.message_id);
                    }
                }
            }
            Event::ChatsChanged(e)
                if e.chat_id.is_none() || e.chat_id.as_deref() == Some(&self.chat_id) =>
            {
                self.fetch(cx);
            }
            Event::QueueChanged(queue) => self.set_queue(queue.clone(), cx),
            Event::ComposerInsertText(e) if e.chat_id == self.chat_id => {
                cx.emit(ChatStoreEvent::InsertText {
                    text: e.text.clone(),
                })
            }
            Event::ChatPromptsChanged(state) if state.chat_id == self.chat_id => {
                self.prompt_round += 1;
                self.set_prompt(state.clone(), cx);
            }
            Event::McpAppsEvent(event) => cx.emit(ChatStoreEvent::McpApp(event.clone())),
            Event::HermesWorkChanged(_) => self.hermes.update(cx, |h, cx| h.on_event(event, cx)),
            _ => {}
        }
    }

    /// Routes a `turn.*` event for one of a comparison's other answers to
    /// its overlay. True when it was one.
    fn on_companion_event(&mut self, event: &Event, cx: &mut Context<Self>) -> bool {
        // It waits in the outbox, still expected here; the turn's own end
        // fetches the copy showing it.
        if let Event::TurnFinished(e) = event
            && (e.queued && e.chat_id == self.chat_id)
            && self.companions.iter().any(|c| c.message_id == e.message_id)
        {
            self.companions.retain(|c| c.message_id != e.message_id);
            self.rebuild(cx);
            return true;
        }
        let (chat, id) = match event {
            Event::TurnDelta(e) => (&e.chat_id, &e.message_id),
            Event::TurnBlocks(e) => (&e.chat_id, &e.message_id),
            Event::TurnCompleted(e) => (&e.chat_id, &e.message_id),
            Event::TurnFailed(e) => (&e.chat_id, &e.message_id),
            _ => return false,
        };
        if *chat != self.chat_id {
            return false;
        }
        let Some(c) = self.companions.iter_mut().find(|c| &c.message_id == id) else {
            return false;
        };
        match event {
            Event::TurnDelta(e) if c.streaming() => c.text = e.text.clone(),
            Event::TurnBlocks(e) => {
                c.blocks = known_blocks(&e.blocks);
                if c.artifacts != e.artifacts {
                    c.artifacts = e.artifacts.clone();
                    self.artifacts_rev += 1;
                }
                // Each column's pages open the side pane as the first's do.
                self.tell_artifacts(&e.message_id, &e.artifacts, cx);
            }
            Event::TurnCompleted(e) => {
                c.text = e.text.clone();
                c.phase = LivePhase::Completed;
                self.fetch(cx);
                self.ended_at.insert(e.message_id.clone(), self.generation);
                // Each answer of a comparison is told as it completes, as
                // Open WebUI acts on each reply it finishes.
                let text = e.text.clone();
                self.tell_finished(&e.message_id, text, cx);
            }
            Event::TurnFailed(e) => {
                self.expected.remove(&e.message_id);
                if !e.partial_text.is_empty() {
                    c.text = e.partial_text.clone();
                }
                c.phase = LivePhase::Failed {
                    code: e.code.clone(),
                    detail: e.args.get("detail").cloned().filter(|d| !d.is_empty()),
                    kind: e.args.get("type").cloned().filter(|d| !d.is_empty()),
                };
                let error = c.error_block();
                self.fetch(cx);
                self.tell_failed(&e.message_id, error, cx);
            }
            _ => {}
        }
        self.live_rev += 1;
        cx.notify();
        true
    }

    /// The overlay for `message_id`, made if it is a new turn. A regenerate
    /// still waiting for its answer's id takes the first one named: the
    /// daemon runs one turn per chat, so it is that answer (its events can
    /// come before `turns.regenerate` replies).
    fn live_for(&mut self, message_id: &str) -> &mut LiveTurn {
        // A continuation already knows its answer's id: another turn's is
        // another row.
        if let Some(live) = &mut self.live
            && live.awaiting_id
            && live.continued.is_none()
            && live.message_id != message_id
        {
            let old = std::mem::replace(&mut live.message_id, message_id.to_string());
            live.awaiting_id = false;
            // A new id never holds the old text.
            live.stale_text = None;
            self.keep_row_key(message_id, &old);
            return self.live.as_mut().expect("just checked");
        }
        let fresh = self
            .live
            .as_ref()
            .is_none_or(|l| l.message_id != message_id);
        if fresh {
            // A regenerate's reply can arrive after its first events: keep
            // what it replaces when the ids agree later (`expect_answer`).
            let mut live = LiveTurn::new(message_id);
            // An answer that goes on where it stopped (a prompt answered, a
            // queued answer sent) starts from what it already says.
            if let Some(at) = self
                .messages()
                .iter()
                .position(|m| m.id == message_id && m.role == "assistant")
            {
                let stored = &self.messages()[at];
                live.text = stored.content.clone();
                live.blocks = known_blocks(&stored.blocks);
                live.artifacts = stored.artifacts.clone();
                // Its row keeps the pager it has: going on makes no new
                // version (Continue Response, in a window that didn't ask).
                live.continued = Some(
                    self.item_as_stored(Row::Stored(at))
                        .and_then(|item| item.version),
                );
            }
            live.since = self.generation;
            self.live = Some(live);
        }
        self.live.as_mut().expect("just set")
    }

    /// An answer is on its way under `message_id` (a send, edit or
    /// regenerate was accepted); `replaces` is the answer it takes over.
    fn expect_answer(&mut self, message_id: &str, replaces: Option<String>) {
        // Its turn already ended held, before this reply came.
        if self.held_answers.contains(message_id) {
            return;
        }
        self.expected.insert(message_id.to_string());
        let live = self.live_for(message_id);
        if replaces.as_deref() != Some(message_id) {
            live.replaces = replaces.or(live.replaces.take());
        }
        // Its start not heard yet: when it is, its every page is news.
        if !live.heard {
            self.asked.insert(message_id.to_string());
        }
    }

    /// `new` (a regenerate's answer) keeps the row key of `old`, the answer
    /// it replaces.
    fn keep_row_key(&mut self, new: &str, old: &str) {
        if new == old {
            return;
        }
        let key = self
            .row_keys
            .get(old)
            .cloned()
            .unwrap_or_else(|| old.to_string());
        self.row_keys.insert(new.to_string(), key.clone());
        self.newest_for_key.insert(key, new.to_string());
    }

    /// A new daemon session or lost events: subscribe again (the daemon
    /// replays a running turn) and refetch.
    pub fn on_reconnected(&mut self, cx: &mut Context<Self>) {
        // A catch-up is heard, not asked for: pages written while away are
        // not news.
        self.artifacts_baseline
            .extend(self.artifacts_told.keys().cloned());
        // If the turn still runs, its start is replayed and says so.
        self.companions_over();
        self.resubscribe(cx);
        self.on_gap(cx);
        self.hermes.update(cx, |h, cx| h.on_reconnected(cx));
    }

    /// Events were lost: what they told is read again.
    pub fn on_gap(&mut self, cx: &mut Context<Self>) {
        self.fetch(cx);
        self.refresh_queue(cx);
    }

    /// `route.remap`: the chat is now `to`.
    pub fn remap(&mut self, from: &str, to: &str, cx: &mut Context<Self>) {
        if self.chat_id != from || from == to {
            return;
        }
        self.chat_id = to.to_string();
        ActedAnswers::remapped(cx.entity_id(), to, cx);
        self.queue.chat_id = self.chat_id.clone();
        self.hermes.update(cx, |h, cx| h.remap(to, cx));
        self.resubscribe(cx);
        self.fetch(cx);
        self.refresh_queue(cx);
        cx.notify();
    }

    // ── Rows ────────────────────────────────────────────────────────────

    /// Recomputes which rows show, in order.
    fn rebuild(&mut self, cx: &mut Context<Self>) {
        let messages = self.messages();
        let pending_shown = self.pending.as_ref().filter(|p| {
            p.message_id
                .as_ref()
                .is_none_or(|id| !messages.iter().any(|m| &m.id == id))
        });
        // An edit in flight hides the question it replaces and what follows.
        let cut = pending_shown
            .and_then(|p| p.replaces.as_ref())
            .and_then(|id| messages.iter().position(|m| &m.id == id))
            .unwrap_or(messages.len());
        let hidden = cut.saturating_sub(self.window);
        let mut rows = Vec::with_capacity(cut - hidden + 2);
        // The overlay takes the place of the stored row with its own id (the
        // empty placeholder the server made), else of the answer a
        // regenerate replaces, else goes at the end.
        let live_at = self.live.as_ref().and_then(|live| {
            messages
                .iter()
                .position(|m| m.id == live.message_id)
                .or_else(|| {
                    live.replaces
                        .as_deref()
                        .and_then(|old| messages.iter().position(|m| m.id == old))
                })
        });
        // Never a row of its own: an answer another message carries as one
        // of its versions (a sibling branch, which a copy saved mid-regenerate
        // can list beside the new answer), or one a regenerate here replaced
        // once the stored copy has the new answer. Not the message itself: a
        // regenerate that keeps the answer's id (Hermes, Direct) lists what
        // it said before under that same id.
        let versions: std::collections::HashSet<&str> = messages
            .iter()
            .flat_map(|m| {
                m.versions
                    .iter()
                    .filter(move |v| v.id != m.id)
                    .map(|v| v.id.as_str())
            })
            .collect();
        let present: std::collections::HashSet<&str> =
            messages.iter().map(|m| m.id.as_str()).collect();
        let replaced = |id: &str| {
            let key = self.row_keys.get(id).map_or(id, String::as_str);
            self.newest_for_key
                .get(key)
                .is_some_and(|newest| newest != id && present.contains(newest.as_str()))
        };
        let mut live_placed = false;
        // A message the server wrote (Open WebUI's sub-agent report, timer,
        // message) is drawn at the top of its reply, as its web client draws
        // it; with no reply of its own in the transcript, in its own place.
        let mut carried = Vec::new();
        // The window's first message may answer one the server wrote just
        // above it, out of view: its rows still go on that answer.
        let mut carry: Option<usize> = hidden.checked_sub(1).filter(|&above| {
            hidden < cut
                && !messages[above].server_rows.is_empty()
                && messages[hidden].role == "assistant"
                && messages[hidden].parent_id.as_deref() == Some(messages[above].id.as_str())
        });
        for (i, m) in messages.iter().enumerate().take(cut).skip(hidden) {
            let row = if live_at == Some(i) {
                live_placed = true;
                Some(Row::Live)
            } else if let Some(live) = &self.live
                && (live.message_id == m.id || live.replaces.as_deref() == Some(&m.id))
            {
                None
            } else if m.role == "assistant" && (versions.contains(m.id.as_str()) || replaced(&m.id))
            {
                None
            } else {
                Some(Row::Stored(i))
            };
            if let Some(from) = carry.take() {
                match row {
                    Some(row) => carried.push((row, from)),
                    // Its reply has no row of its own: it is drawn itself,
                    // when it is in the window.
                    None if from >= hidden => rows.push(Row::Stored(from)),
                    None => {}
                }
            }
            let Some(row) = row else { continue };
            // Only onto the server's reply: a user's own message under it
            // stays theirs, and it stays in its own place.
            if !m.server_rows.is_empty()
                && i + 1 < cut
                && messages[i + 1].role == "assistant"
                && messages[i + 1].parent_id.as_deref() == Some(m.id.as_str())
            {
                carry = Some(i);
                continue;
            }
            rows.push(row);
        }
        if let Some(from) = carry {
            rows.push(Row::Stored(from));
        }
        if pending_shown.is_some() {
            rows.push(Row::Pending);
        }
        if self.live.is_some() && !live_placed {
            // A reply the stored copy does not have yet: which message it
            // answers is not known (a turn's events name no parent), so a
            // message the server wrote keeps its own place until it is.
            rows.push(Row::Live);
        }
        if self.waits() {
            rows.push(Row::Waiting);
        }
        self.rows = rows;
        self.carried = carried;
        self.hidden = hidden;
        self.stored_rev += 1;
        self.live_rev += 1;
        self.tell_queued(cx);
        cx.notify();
    }

    /// Queued answer `id`'s Retry came back: whatever the new attempt
    /// reaches is heard anew, a failure as soon as the next read shows one,
    /// while the copy read until now still shows the failure that Retry
    /// answered.
    fn retried(&mut self, id: &str, cx: &mut Context<Self>) {
        self.retried_at.insert(id.to_string(), self.generation);
        let chat_id = self.chat_id.clone();
        cx.default_global::<ToldQueued>()
            .0
            .retain(|(chat, answer, _)| !(*chat == chat_id && answer == id));
    }

    /// Tells the views each queued answer shown in a state not told yet
    /// ([`ToldQueued`]).
    fn tell_queued(&mut self, cx: &mut Context<Self>) {
        let shown: Vec<(String, QueuedState)> = {
            let messages = self.messages();
            self.rows
                .iter()
                .filter_map(|row| match row {
                    Row::Stored(i) => messages
                        .get(*i)
                        .filter(|m| m.role == "assistant")
                        .and_then(|m| Some((m.id.clone(), QueuedState::of(m.queued.as_ref()?)))),
                    _ => None,
                })
                .collect()
        };
        for (id, state) in shown {
            let before_retry = self
                .retried_at
                .get(&id)
                .is_some_and(|at| self.shown_read <= *at);
            let failed = |state: &QueuedState| matches!(state, QueuedState::Failed { .. });
            if failed(&state) && before_retry {
                continue;
            }
            let told = &mut cx.default_global::<ToldQueued>().0;
            if told.insert((self.chat_id.clone(), id.clone(), state)) {
                // A state after a failure lets the next one be heard: a
                // request that failed waits offline while the connection is
                // down, and is sent again, with no Retry, once it is back.
                if !failed(&state) {
                    told.retain(|(chat, answer, told)| {
                        !(*chat == self.chat_id && *answer == id && failed(told))
                    });
                }
                cx.emit(ChatStoreEvent::Queued { state });
            }
        }
    }

    /// `(stored, live)` change counters: the transcript remeasures every
    /// row when the first moves, and only the live one when the second
    /// does.
    pub fn revisions(&self) -> (u64, u64) {
        (self.stored_rev, self.live_rev)
    }

    /// What [`Self::artifacts`] depends on: it reads the same while these
    /// do.
    pub fn artifacts_revision(&self) -> (u64, u64) {
        (self.stored_rev, self.artifacts_rev)
    }

    /// The one form of an answer's key, which every artifact list entry
    /// ([`ShownArtifact::key`]), completion
    /// ([`ChatStoreEvent::ArtifactCompleted`]), count and side pane
    /// lookup uses: the key of the row showing `id` (a regenerate's new
    /// answer, under either id, goes by the row it took over), else `id`
    /// itself (a comparison's other column). A key a row draws your message
    /// under (`user-` and the message) keeps its prefix.
    pub fn artifact_key(&self, id: &str) -> String {
        if let Some(message) = id.strip_prefix("user-") {
            return format!("user-{}", self.artifact_key(message));
        }
        self.row_for_key(id)
            .map_or_else(|| id.to_string(), |row| self.row_key(row))
    }

    pub fn rows(&self) -> &[Row] {
        &self.rows
    }

    /// Stored messages older than the shown window.
    pub fn hidden(&self) -> usize {
        self.hidden
    }

    /// Whether older messages remain either locally hidden or on the server.
    pub fn has_older(&self) -> bool {
        self.hidden > 0 || self.remote_has_older
    }

    /// Whether a remote `chats.loadOlder` page request is currently in flight.
    pub fn loading_older(&self) -> bool {
        self.loading_older
    }

    /// Shows another page of older messages. Reveals locally hidden messages
    /// immediately; once exhausted, requests the next older page remotely via
    /// `chats.loadOlder`. Returns how many rows came in synchronously.
    pub fn load_older(&mut self, cx: &mut Context<Self>) -> usize {
        if self.hidden > 0 {
            let before = self.rows.len();
            self.window += PAGE;
            self.rebuild(cx);
            return self.rows.len() - before;
        }
        if !self.remote_has_older || self.loading_older {
            return 0;
        }
        self.loading_older = true;
        let generation = self.generation;
        let call = self.rpc.call::<methods::ChatsLoadOlder>(&ChatRef {
            id: self.chat_id.clone(),
        });
        cx.notify();
        self._older_fetch = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| s.loaded_older(generation, result, cx));
            },
        ));
        0
    }

    fn loaded_older(
        &mut self,
        generation: u64,
        result: Result<conduit_protocol::ChatOlderResult, RpcError>,
        cx: &mut Context<Self>,
    ) {
        self.loading_older = false;
        if generation != self.generation {
            cx.notify();
            return;
        }
        match result {
            Ok(page) => {
                self.remote_has_older = page.has_older;
                if let Some(detail) = &mut self.detail {
                    detail.has_older = page.has_older;
                    if page.reset {
                        detail.messages = page.messages;
                        self.window = detail.messages.len().max(PAGE);
                    } else if !page.messages.is_empty() {
                        // The reply's rows in its own order (a page is older
                        // rows, a terminal answer is the whole window), with
                        // what only this window holds where it showed it:
                        // before the first reply row that followed it.
                        let held = std::mem::take(&mut detail.messages);
                        let rows = page.messages;
                        let page_len = rows.len();
                        let named: std::collections::HashMap<String, usize> = rows
                            .iter()
                            .enumerate()
                            .map(|(index, m)| (m.id.clone(), index))
                            .collect();
                        let held_named = held.iter().filter(|m| named.contains_key(&m.id)).count();
                        let mut slots: std::collections::HashMap<usize, Vec<ChatMessageDto>> =
                            std::collections::HashMap::new();
                        let mut tail: Vec<ChatMessageDto> = Vec::new();
                        for (index, message) in held.iter().enumerate() {
                            if named.contains_key(&message.id) {
                                continue;
                            }
                            match held
                                .iter()
                                .skip(index + 1)
                                .find_map(|next| named.get(&next.id).copied())
                            {
                                Some(slot) => slots.entry(slot).or_default().push(message.clone()),
                                None => tail.push(message.clone()),
                            }
                        }
                        // Rows the reply brings that this window did not hold.
                        let mut merged: Vec<ChatMessageDto> =
                            Vec::with_capacity(page_len + held.len());
                        for (index, message) in rows.into_iter().enumerate() {
                            if let Some(extra) = slots.remove(&index) {
                                merged.extend(extra);
                            }
                            merged.push(message);
                        }
                        merged.append(&mut tail);
                        self.window += page_len.saturating_sub(held_named);
                        detail.messages = merged;
                    }
                }
                self.rebuild(cx);
            }
            Err(e) => {
                log::warn!("chats.loadOlder: {e}");
                cx.emit(ChatStoreEvent::Failed {
                    action: ChatAction::Load,
                    error: e.to_string(),
                    reason: None,
                    args: Default::default(),
                });
                cx.notify();
            }
        }
    }

    /// The row showing `key` (its row key or its message's id), if one
    /// does.
    pub fn row_for_key(&self, key: &str) -> Option<Row> {
        self.rows
            .iter()
            .copied()
            .find(|r| self.row_key(*r) == key || self.message_key(*r) == key)
    }

    /// The key a row keeps across frames: its message's id, or for a
    /// regenerate's answer the key of the answer it replaced (the row is
    /// the same row from the regenerate to the stored copy).
    pub fn row_key(&self, row: Row) -> String {
        let id = self.message_key(row);
        self.row_keys.get(&id).cloned().unwrap_or(id)
    }

    /// The id of the message a row shows (`pending`, `waiting` for those).
    fn message_key(&self, row: Row) -> String {
        match row {
            Row::Stored(i) => self.messages()[i].id.clone(),
            Row::Pending => "pending".into(),
            Row::Waiting => "waiting".into(),
            Row::Live => self
                .live
                .as_ref()
                .map(|l| l.message_id.clone())
                .unwrap_or_default(),
        }
    }

    /// The row's view model.
    pub fn item(&self, row: Row) -> Option<RowItem> {
        let mut item = self.item_as_stored(row)?;
        item.editing = item.role == Role::Assistant
            && item.stored
            && self.editing_answer.as_deref() == Some(item.key.as_str());
        item.server_rows = self.server_rows(row);
        item.group = self.answer_group(row);
        item.group_hovered = self.answer_hovered(&item.key);
        item.turn_running = self.in_running_turn(row);
        item.server_written = item.role == Role::User
            && matches!(row, Row::Stored(i) if self.messages().get(i).is_some_and(|m| m.server_written.is_some()));
        Some(item)
    }

    /// The rows of the message the server wrote that `row` draws: its own
    /// (shown in place of its bubble), or those of the message it replies
    /// to.
    fn server_rows(&self, row: Row) -> Vec<ServerWrittenRowDto> {
        let shown = match row {
            Row::Stored(i) => self.messages().get(i),
            _ => None,
        };
        // A user's message: only its own (the server's, unanswered).
        if let Some(m) = shown.filter(|m| m.role == "user") {
            return m.server_rows.clone();
        }
        // An answer: those of the message it replies to, when it carries them.
        self.carried
            .iter()
            .find(|(carrier, _)| *carrier == row)
            .and_then(|(_, from)| self.messages().get(*from))
            .map(|m| m.server_rows.clone())
            .unwrap_or_default()
    }

    /// The stored answer a regenerate's row still draws while `l`, the
    /// answer taking its place, has nothing to show yet (no blocks, or only
    /// an empty text): what the row and [`Self::artifacts`] both go by.
    fn replaced_answer_shown(&self, l: &LiveTurn) -> Option<&ChatMessageDto> {
        if !l.streaming() || shows_anything(&l.blocks) {
            return None;
        }
        let id = l.replaces.as_deref().unwrap_or(&l.message_id);
        self.messages()
            .iter()
            .find(|m| m.id == id && m.role == "assistant" && !m.blocks.is_empty())
    }

    /// Whether the live row draws the answer a regenerate replaces.
    fn shows_replaced_answer(&self) -> bool {
        self.live
            .as_ref()
            .is_some_and(|l| self.replaced_answer_shown(l).is_some())
    }

    fn item_as_stored(&self, row: Row) -> Option<RowItem> {
        let last_answer = self.last_answer_row() == Some(row);
        match row {
            Row::Stored(i) => {
                let m = self.messages().get(i)?;
                let assistant = m.role == "assistant";
                // The version this window shows: the message itself, or (a
                // switch on its way, or a chat that cannot branch) another.
                let shown_ix = self
                    .versions
                    .get(&m.id)
                    .copied()
                    .filter(|ix| *ix < m.versions.len());
                let shown = shown_ix.map(|ix| &m.versions[ix]);
                let shown_id = shown.map_or(m.id.as_str(), |v| v.id.as_str());
                let compared = assistant && m.comparison.len() > 1;
                let version = if compared {
                    None
                } else if m.sibling_ids.len() > 1
                    && let Some(at) = m.sibling_ids.iter().position(|id| id == shown_id)
                {
                    Some((at + 1, m.sibling_ids.len()))
                } else if !m.versions.is_empty() {
                    let at = shown_ix.unwrap_or(m.versions.len());
                    Some((at + 1, m.versions.len() + 1))
                } else {
                    None
                };
                let (text, blocks, sources, (model, model_name), usage, stored_merged) = match shown
                {
                    Some(v) => (
                        v.content.clone(),
                        if assistant {
                            known_blocks(&v.blocks)
                        } else {
                            vec![]
                        },
                        v.sources.clone(),
                        // A version with a model of its own goes by its own
                        // name; one without, by the message's.
                        match &v.model {
                            Some(own) => (Some(own.clone()), v.model_name.clone()),
                            None => (
                                m.model.clone(),
                                v.model_name.clone().or(m.model_name.clone()),
                            ),
                        },
                        v.usage.clone(),
                        v.merged.clone(),
                    ),
                    None => (
                        m.content.clone(),
                        if assistant {
                            known_blocks(&m.blocks)
                        } else {
                            vec![]
                        },
                        m.sources.clone(),
                        (m.model.clone(), m.model_name.clone()),
                        m.usage.clone(),
                        m.merged.clone(),
                    ),
                };
                let merge = self.merge.as_ref().filter(|p| p.target_id == shown_id);
                let merged = match merge {
                    Some(p) if p.running || stored_merged.is_none() => {
                        (!p.text.is_empty()).then(|| p.text.clone())
                    }
                    _ => stored_merged.filter(|t| !t.trim().is_empty()),
                };
                let columns = if compared { compare_columns(m) } else { vec![] };
                // An older version's rating is not stored: no thumb.
                let current = shown.is_none();
                Some(RowItem {
                    key: m.id.clone(),
                    role: if assistant {
                        Role::Assistant
                    } else {
                        Role::User
                    },
                    text,
                    blocks,
                    files: m.files.clone(),
                    sources: if assistant { sources } else { vec![] },
                    model,
                    model_name: model_name.filter(|_| assistant),
                    timestamp_ms: Some(m.timestamp_ms),
                    streaming: m.streaming,
                    rating: current
                        .then(|| self.ratings.get(&m.id).copied().unwrap_or(m.rating))
                        .flatten(),
                    version,
                    stored: true,
                    last_answer,
                    continuable: assistant && shown.is_none() && i + 1 == self.messages().len(),
                    stale: false,
                    usage: usage.filter(|_| assistant),
                    merged,
                    merging: merge.is_some_and(|p| p.running),
                    retry_without_effort: current && m.retry_without_effort,
                    columns,
                    mergeable: m.mergeable_ids.clone(),
                    siblings: m.sibling_ids.clone(),
                    queued: if assistant { m.queued.clone() } else { None },
                    held: !assistant && m.held,
                    editing: false,
                    // A summary belongs to its own message, not to another
                    // version shown in its place.
                    context_summary: m.context_summary.clone().filter(|_| shown.is_none()),
                    code_runs: if assistant {
                        self.code_run_revs.get(shown_id).copied().unwrap_or(0)
                    } else {
                        0
                    },
                    // Set by [`Self::item`].
                    server_rows: vec![],
                    group: AnswerGroup::Alone,
                    group_hovered: false,
                    turn_running: false,
                    server_written: false,
                })
            }
            Row::Pending => {
                let p = self.pending.as_ref()?;
                Some(RowItem {
                    key: "pending".into(),
                    role: Role::User,
                    text: p.text.clone(),
                    blocks: vec![],
                    files: p.files.clone(),
                    sources: vec![],
                    model: None,
                    timestamp_ms: None,
                    streaming: false,
                    rating: None,
                    version: None,
                    stored: false,
                    last_answer: false,
                    stale: false,
                    ..Default::default()
                })
            }
            Row::Waiting => Some(RowItem {
                key: "waiting".into(),
                role: Role::Assistant,
                text: String::new(),
                blocks: vec![],
                files: vec![],
                sources: vec![],
                model: self.model_hint.clone(),
                timestamp_ms: None,
                streaming: true,
                rating: None,
                version: None,
                stored: false,
                last_answer,
                stale: false,
                ..Default::default()
            }),
            Row::Live => {
                let l = self.live.as_ref()?;
                // A regenerate: the answer will be the newest of one more
                // version than the one it replaces had, so the pager keeps
                // its place in the action row from the start.
                let version = match l.continued {
                    Some(kept) => kept,
                    None => l
                        .replaces
                        .as_deref()
                        .or(l.stale_text.is_some().then_some(l.message_id.as_str()))
                        .and_then(|id| self.messages().iter().find(|m| m.id == id))
                        .map(|m| (m.versions.len() + 2, m.versions.len() + 2)),
                };
                // A regenerate with nothing new to show yet: the answer it
                // replaces, dimmed (rather than a "waiting" line for a
                // moment).
                if let Some(old) = self.replaced_answer_shown(l) {
                    return Some(RowItem {
                        key: l.message_id.clone(),
                        role: Role::Assistant,
                        text: old.content.clone(),
                        blocks: known_blocks(&old.blocks)
                            .into_iter()
                            .filter(|b| b.kind != MessageBlockKind::FollowUps)
                            .collect(),
                        files: vec![],
                        sources: vec![],
                        model: l.model.clone().or_else(|| old.model.clone()),
                        timestamp_ms: None,
                        streaming: true,
                        rating: None,
                        version,
                        stored: false,
                        last_answer,
                        stale: true,
                        // A comparison's other answers stay in their columns.
                        columns: if old.comparison.len() > 1 {
                            compare_columns(old)
                        } else {
                            vec![]
                        },
                        ..Default::default()
                    });
                }
                let blocks = l.display_blocks();
                let sources = blocks
                    .iter()
                    .find(|b| b.kind == MessageBlockKind::Sources)
                    .and_then(|b| b.sources.clone())
                    .unwrap_or_default();
                // A comparison: the first model's answer and the others'
                // overlays, side by side.
                // One answer of a stored comparison run again: its column
                // shows the new words, the others stay as they are.
                let regenerated = l
                    .replaces
                    .as_deref()
                    .and_then(|id| self.messages().iter().find(|m| m.id == id))
                    .filter(|m| m.comparison.len() > 1);
                let columns = if let (true, Some(m)) = (self.companions.is_empty(), regenerated) {
                    compare_columns(m)
                        .into_iter()
                        .map(|c| {
                            if l.replaces.as_deref() == Some(c.answer_id.as_str()) {
                                CompareColumn {
                                    answer_id: l.message_id.clone(),
                                    text: l.text.clone(),
                                    blocks: blocks.clone(),
                                    streaming: l.streaming(),
                                    current: true,
                                    ..c
                                }
                            } else {
                                c
                            }
                        })
                        .collect()
                } else if self.companions.is_empty() {
                    vec![]
                } else {
                    let model = l.model.clone().or_else(|| self.model_hint.clone());
                    std::iter::once(CompareColumn {
                        answer_id: l.message_id.clone(),
                        model,
                        text: l.text.clone(),
                        blocks: blocks.clone(),
                        streaming: l.streaming(),
                        current: true,
                        ..Default::default()
                    })
                    .chain(self.companions.iter().map(|c| CompareColumn {
                        answer_id: c.message_id.clone(),
                        model: c.model.clone(),
                        text: c.text.clone(),
                        blocks: c.display_blocks(),
                        streaming: c.streaming(),
                        current: false,
                        ..Default::default()
                    }))
                    .collect()
                };
                Some(RowItem {
                    key: l.message_id.clone(),
                    role: Role::Assistant,
                    text: l.text.clone(),
                    blocks,
                    files: vec![],
                    sources,
                    model: l.model.clone().or_else(|| self.model_hint.clone()),
                    timestamp_ms: None,
                    streaming: l.streaming() || self.companions.iter().any(LiveTurn::streaming),
                    rating: self.ratings.get(&l.message_id).copied().flatten(),
                    version,
                    stored: false,
                    last_answer,
                    stale: false,
                    columns,
                    ..Default::default()
                })
            }
        }
    }

    fn last_answer_row(&self) -> Option<Row> {
        self.rows.iter().rev().copied().find(|row| match row {
            Row::Live | Row::Waiting => true,
            // A message sent and not answered yet: no answer is the last
            // (its suggestions go at once).
            Row::Pending => true,
            Row::Stored(i) => self
                .messages()
                .get(*i)
                .is_some_and(|m| m.role == "assistant"),
        })
    }

    // ── State ───────────────────────────────────────────────────────────

    /// An answer is being written, or one is on its way (Stop shows
    /// instead of Send, unless [`Self::answer_waits`]).
    pub fn is_streaming(&self) -> bool {
        self.writes() || self.messages().last().is_some_and(|m| m.streaming)
    }

    /// A turn followed here is on its way or being written.
    fn writes(&self) -> bool {
        self.awaiting
            || self.live.as_ref().is_some_and(LiveTurn::streaming)
            || self.companions.iter().any(LiveTurn::streaming)
    }

    /// The waiting row shows: a turn is on its way and its overlay has not
    /// started streaming yet.
    fn waits(&self) -> bool {
        self.awaiting && !self.live.as_ref().is_some_and(LiveTurn::streaming)
    }

    /// `turns.send` or `turns.edit` came back: the waiting row gives way to
    /// the turn's overlay (or to nothing, if it was refused). A Stop
    /// pressed while it was on its way goes out now.
    fn answered(&mut self, accepted: bool, cx: &mut Context<Self>) {
        self.awaiting = false;
        if std::mem::take(&mut self.stop_requested) && accepted {
            self.stop(cx);
        }
    }

    /// Another user's chat, reached through a folder shared with this
    /// account: it can be read but not answered, branched or rated.
    pub fn read_only(&self) -> bool {
        self.detail
            .as_ref()
            .is_some_and(|d| d.read_only || d.summary.read_only)
    }

    /// Edit, regenerate and rate apply: a stored chat of this account with
    /// nothing streaming (and not a Hermes session another Hermes app owns).
    pub fn can_branch(&self) -> bool {
        !self.temporary && !self.read_only() && !self.hermes_read_only() && !self.is_streaming()
    }

    /// A Hermes session's chat: its session, and whether this app may
    /// continue it.
    pub fn hermes(&self) -> Option<&conduit_protocol::HermesChatDto> {
        self.detail.as_ref().and_then(|d| d.hermes.as_ref())
    }

    /// A shared chat opened from its link (`chats.openShared`): its link,
    /// and whether Clone Chat is offered.
    pub fn shared_link(&self) -> Option<&conduit_protocol::SharedLinkChatDto> {
        self.detail.as_ref().and_then(|d| d.shared_link.as_ref())
    }

    /// A Hermes session another Hermes app owns: read here, continued in a
    /// session of this app's (the read-only notice).
    pub fn hermes_read_only(&self) -> bool {
        self.hermes().is_some_and(|h| h.read_only)
    }

    /// Whether the answer `key` names who wrote it over its text (see
    /// [`speakers_named`]), each answer going by the model it shows (its
    /// shown version's, the live answer's own). Worked out once per change
    /// of the stored rows or of the live answer's model, not per row drawn.
    pub fn names_speaker(&self, key: &str) -> bool {
        let live = self
            .live
            .as_ref()
            .map(|l| (l.message_id.clone(), l.model.clone()));
        let mut cache = self.speakers.borrow_mut();
        let fresh = cache
            .as_ref()
            .is_some_and(|c| c.rev == self.stored_rev && c.live == live);
        if !fresh {
            *cache = Some(SpeakerCache {
                rev: self.stored_rev,
                named: self.named_speakers(),
                live,
            });
        }
        cache.as_ref().is_some_and(|c| c.named.contains(key))
    }

    /// Which answers name their speaker, by id: one pass over the chat.
    fn named_speakers(&self) -> HashSet<String> {
        #[cfg(test)]
        self.speaker_scans.set(self.speaker_scans.get() + 1);
        let live = self.live.as_ref();
        let mut answers: Vec<(&str, Option<&str>)> = self
            .messages()
            .iter()
            .filter(|m| m.role == "assistant" && !m.hidden)
            .map(|m| {
                // The live answer stands in for the one it rewrites, under
                // its own id (the row drawing it asks by that id).
                if let Some(l) = live.filter(|l| {
                    l.message_id == m.id || l.replaces.as_deref() == Some(m.id.as_str())
                }) {
                    return (
                        l.message_id.as_str(),
                        l.model.as_deref().or(m.model.as_deref()),
                    );
                }
                let shown = self
                    .versions
                    .get(&m.id)
                    .and_then(|ix| m.versions.get(*ix))
                    .and_then(|v| v.model.as_deref());
                (m.id.as_str(), shown.or(m.model.as_deref()))
            })
            .collect();
        if let Some(l) = live
            && !answers
                .iter()
                .any(|(id, _)| *id == l.message_id || l.replaces.as_deref() == Some(*id))
        {
            answers.push((l.message_id.as_str(), l.model.as_deref()));
        }
        let models: Vec<Option<&str>> = answers.iter().map(|(_, m)| *m).collect();
        answers
            .iter()
            .zip(speakers_named(&models))
            .filter(|(_, named)| *named)
            .map(|((id, _), _)| id.to_string())
            .collect()
    }

    /// How many times the speaker labels were worked out (tests).
    #[cfg(test)]
    pub fn speaker_scans(&self) -> usize {
        self.speaker_scans.get()
    }

    /// The newest stored answer's id: the part that owns its row, whose
    /// words the daemon joins with every part's (Chat › Read Aloud).
    pub fn last_answer_id(&self) -> Option<String> {
        self.newest_answer().map(|(id, _)| id)
    }

    /// The newest answer's text (the live one while it streams).
    pub fn last_reply(&self) -> Option<String> {
        if let Some(live) = &self.live
            && !live.text.is_empty()
        {
            // The live words, or the answer they go on in, whole.
            return Some(match self.answer_group(Row::Live) {
                AnswerGroup::Owner { text, .. } => text,
                _ => live.text.clone(),
            });
        }
        // An answer of several messages, whole.
        if let Some((_, AnswerGroup::Owner { text, .. })) = self.newest_answer()
            && !text.is_empty()
        {
            return Some(text);
        }
        self.messages()
            .iter()
            .rev()
            .find(|m| m.role == "assistant" && !m.content.trim().is_empty())
            .map(|m| m.content.clone())
    }

    /// What the chat offers, as the daemon says (nothing until it is
    /// loaded).
    pub fn abilities(&self) -> ChatAbilities {
        self.detail
            .as_ref()
            .map(|d| d.abilities.clone())
            .unwrap_or_default()
    }

    /// The text of answer (or question) `id`: a message, or one of its
    /// versions.
    pub fn version_text(&self, id: &str) -> Option<String> {
        self.messages().iter().find_map(|m| {
            if m.id == id {
                return Some(m.content.clone());
            }
            m.versions
                .iter()
                .find(|v| v.id == id)
                .map(|v| v.content.clone())
        })
    }

    /// Makes `message_id` the chat's current answer on the server (the
    /// branch through it), in place of `alternative_to` when that is what
    /// the window shows. The stored copy the daemon answers with replaces
    /// the transcript. The task says whether it went through.
    pub fn set_current(
        &mut self,
        message_id: &str,
        alternative_to: Option<&str>,
        cx: &mut Context<Self>,
    ) -> Task<bool> {
        let asked = self.chat_id.clone();
        let call = self.rpc.call::<methods::ChatsSetCurrent>(&ChatCurrent {
            chat_id: self.chat_id.clone(),
            message_id: message_id.to_string(),
            alternative_to: alternative_to.map(str::to_string),
        });
        self.switching = true;
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            this.update(cx, |s, cx| {
                s.switching = false;
                // Saved under a new id meanwhile (Save Chat): its own fetch
                // shows it, never this answer's copy of the old id.
                if s.chat_id != asked {
                    return result.is_ok();
                }
                // A fetch already on its way would put the old branch back.
                // One refused changes nothing: that fetch still counts.
                if result.is_ok() {
                    s.generation += 1;
                    s.read_answered();
                }
                let ok = match result {
                    Ok(result) => {
                        if let Some(chat) = result.chat {
                            s.detail = Some(chat);
                        }
                        true
                    }
                    Err(e) => {
                        s.failed(ChatAction::Branch, &e, cx);
                        false
                    }
                };
                s.versions.clear();
                s.rebuild(cx);
                // A version chosen meanwhile: the switch to it goes out now.
                if let Some(target) = s.queued_version.take()
                    && let Some(m) = s
                        .messages()
                        .iter()
                        .find(|m| m.sibling_ids.contains(&target))
                        .map(|m| m.id.clone())
                    && m != target
                {
                    s.choose_version(&m, &target, cx);
                }
                ok
            })
            .unwrap_or(false)
        })
    }

    /// Shows version `target` of `message_id` (by its id): on the server
    /// when the chat can branch (the version shows at once, and the stored
    /// copy follows), else in this window only.
    pub fn choose_version(&mut self, message_id: &str, target: &str, cx: &mut Context<Self>) {
        let Some(m) = self.messages().iter().find(|m| m.id == message_id) else {
            return;
        };
        let local = m.versions.iter().position(|v| v.id == target);
        if target != message_id && local.is_none() {
            return;
        }
        let branch = self.abilities().branch && !self.is_streaming();
        if branch && self.switching {
            self.queued_version = Some(target.to_string());
        }
        match local {
            Some(ix) => self.show_version(message_id, ix, cx),
            None => {
                self.versions.remove(message_id);
                self.stored_rev += 1;
                cx.notify();
                cx.emit(ChatStoreEvent::VersionShown);
            }
        }
        if branch && !self.switching && target != message_id {
            self.set_current(target, Some(message_id), cx).detach();
        }
    }

    /// The version shown of `m`, by id.
    fn shown_version_id(&self, m: &ChatMessageDto) -> String {
        self.versions
            .get(&m.id)
            .and_then(|ix| m.versions.get(*ix))
            .map_or(m.id.clone(), |v| v.id.clone())
    }

    /// Shows `index` of `message_id`'s versions (`versions.len()` is the
    /// message's own content).
    pub fn show_version(&mut self, message_id: &str, index: usize, cx: &mut Context<Self>) {
        self.versions.insert(message_id.to_string(), index);
        self.stored_rev += 1;
        cx.notify();
        cx.emit(ChatStoreEvent::VersionShown);
    }

    /// Steps the shown version by `delta`, within bounds: in the server's
    /// order, switching the chat's branch when it can branch. Says where it
    /// landed, when it moved.
    pub fn step_version(
        &mut self,
        message_id: &str,
        delta: isize,
        cx: &mut Context<Self>,
    ) -> Option<VersionStep> {
        let m = self.messages().iter().find(|m| m.id == message_id)?;
        if m.sibling_ids.len() > 1 {
            let shown = self.shown_version_id(m);
            let at = m.sibling_ids.iter().position(|id| *id == shown)?;
            let total = m.sibling_ids.len();
            let next = (at as isize + delta).clamp(0, total as isize - 1) as usize;
            if next == at {
                return None;
            }
            let target = m.sibling_ids[next].clone();
            let branch = self.abilities().branch && !self.is_streaming();
            self.choose_version(message_id, &target, cx);
            return Some(VersionStep {
                index: next + 1,
                total,
                branch,
            });
        }
        let total = m.versions.len();
        let shown = self
            .versions
            .get(message_id)
            .copied()
            .unwrap_or(total)
            .min(total);
        let next = (shown as isize + delta).clamp(0, total as isize) as usize;
        if next == shown {
            return None;
        }
        self.show_version(message_id, next, cx);
        Some(VersionStep {
            index: next + 1,
            total: total + 1,
            branch: false,
        })
    }

    // ── Actions ─────────────────────────────────────────────────────────

    /// A branch switch (`chats.setCurrent`) is on its way.
    pub fn is_switching(&self) -> bool {
        self.switching
    }

    pub(crate) fn failed(&mut self, action: ChatAction, e: &RpcError, cx: &mut Context<Self>) {
        log::warn!("{action:?} failed: {e}");
        cx.emit(ChatStoreEvent::Failed {
            action,
            error: e.to_string(),
            reason: e.args.get("reason").cloned(),
            args: e.args.clone(),
        });
    }

    /// Sends a message in this chat. The message shows at once; the task
    /// resolves with the daemon's answer (the composer restores its text
    /// on an error).
    pub fn send(
        &mut self,
        mut turn: SendTurn,
        pending: PendingMessage,
        cx: &mut Context<Self>,
    ) -> Task<Result<SendTurnAccepted, RpcError>> {
        turn.chat_id = Some(self.chat_id.clone());
        self.pending = Some(pending.clone());
        self.awaiting = true;
        self.rebuild(cx);
        let call = self.rpc.call::<methods::TurnsSend>(&turn);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| match &result {
                Ok(accepted) => {
                    s.pending = Some(PendingMessage {
                        message_id: Some(accepted.user_message_id.clone()),
                        ..pending
                    });
                    s.expect_answer(&accepted.assistant_message_id, None);
                    s.answered(true, cx);
                    s.rebuild(cx);
                }
                Err(e) => {
                    s.pending = None;
                    s.answered(false, cx);
                    // A refusal that names a file is the composer's to say,
                    // on that file's chip; the sender says it otherwise.
                    if !e.args.contains_key("fileId") {
                        s.failed(ChatAction::Send, e, cx);
                    }
                    s.rebuild(cx);
                }
            });
            result
        })
    }

    /// `turns.stop`. Before the daemon has taken the turn there is nothing
    /// to stop yet: it goes out once it has ([`Self::answered`]).
    pub fn stop(&mut self, cx: &mut Context<Self>) {
        // A regenerate's placeholder streams at once, before the daemon has
        // taken the turn: its Stop waits for that too.
        // A continuation's Stop goes out at once: the daemon drops one still
        // preparing, before its request goes out.
        let regenerate_pending = self
            .live
            .as_ref()
            .is_some_and(|l| l.awaiting_id && l.continued.is_none());
        if self.waits() || regenerate_pending {
            self.stop_requested = true;
            return;
        }
        let call = self.rpc.call::<methods::TurnsStop>(&StopTurn {
            chat_id: self.chat_id.clone(),
            message_id: None,
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if let Err(e) = call.await {
                let _ = this.update(cx, |s, cx| s.failed(ChatAction::Stop, &e, cx));
            }
        })
        .detach();
    }

    /// Stop This Response: one answer of a comparison (`answer_id`), the
    /// others running on. Its words so far stay; the daemon's events end it.
    pub fn stop_answer(&mut self, answer_id: &str, cx: &mut Context<Self>) {
        let call = self.rpc.call::<methods::TurnsStop>(&StopTurn {
            chat_id: self.chat_id.clone(),
            message_id: Some(answer_id.to_string()),
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if let Err(e) = call.await {
                let _ = this.update(cx, |s, cx| s.failed(ChatAction::StopAnswer, &e, cx));
            }
        })
        .detach();
    }

    /// Where a regenerate or an edit reads the composer's switches from.
    pub fn set_switches(&mut self, switches: ReadSwitches) {
        self.switches = Some(switches);
    }

    /// The composer's switches and tools as a regenerate or an edit would
    /// take them now.
    pub(crate) fn switches(&self, cx: &App) -> Option<TurnSwitches> {
        self.switches.as_ref().and_then(|read| read(cx))
    }

    /// Regenerate on one answer of a Compare Models row (`message` is the
    /// row's own answer): the chat goes on from it first (as Continue from
    /// Here does), then it runs again in its own column, with its column's
    /// model. Nothing runs if the chat did not move to it, or another chat
    /// is shown by then.
    pub fn regenerate_column(&mut self, answer_id: &str, message: &str, cx: &mut Context<Self>) {
        if answer_id == message {
            self.regenerate(answer_id, None, cx);
            return;
        }
        if !self.can_branch() {
            return;
        }
        let asked = self.chat_id.clone();
        let moved = self.set_current(answer_id, Some(message), cx);
        let id = answer_id.to_string();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if moved.await {
                let _ = this.update(cx, |s, cx| {
                    if s.chat_id == asked {
                        s.regenerate(&id, None, cx);
                    }
                });
            }
        })
        .detach();
    }

    /// Runs `message_id` (an answer) again, optionally with `model`.
    pub fn regenerate(&mut self, message_id: &str, model: Option<String>, cx: &mut Context<Self>) {
        self.regenerate_with(message_id, model, false, cx);
    }

    /// Runs `message_id` again: with `model` (Regenerate With), and, with
    /// `without_effort`, after setting the reasoning effort the chat and the
    /// picker sent back to automatic (Retry Without Reasoning Effort).
    pub fn regenerate_with(
        &mut self,
        message_id: &str,
        model: Option<String>,
        without_effort: bool,
        cx: &mut Context<Self>,
    ) {
        if !self.can_branch() {
            return;
        }
        let switches = self.switches(cx);
        cx.default_global::<ToldFailures>()
            .run_again(&self.chat_id, message_id);
        let call = self.rpc.call::<methods::TurnsRegenerate>(&RegenerateTurn {
            chat_id: self.chat_id.clone(),
            message_id: message_id.to_string(),
            model,
            without_reasoning_effort: without_effort,
            web_search: switches.as_ref().map(|s| s.web_search),
            image_generation: switches.as_ref().map(|s| s.image_generation),
            code_interpreter: switches.as_ref().map(|s| s.code_interpreter),
            tool_ids: switches.map(|s| s.tool_ids),
        });
        // Shown as an answer on its way straight away, over the old one.
        let old = message_id.to_string();
        let stale_text = self
            .messages()
            .iter()
            .find(|m| m.id == old)
            .map(|m| m.content.clone());
        self.live = Some(LiveTurn {
            replaces: Some(old.clone()),
            stale_text,
            awaiting_id: true,
            ..LiveTurn::new(old.clone())
        });
        // A new answer, even under the old id: its first page is news.
        self.start_artifacts(&old, &[]);
        self.versions.remove(&old);
        self.rebuild(cx);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| match result {
                Ok(accepted) => {
                    // The placeholder made above stands for the new answer
                    // (unless its first event named it already).
                    if let Some(live) = &mut s.live
                        && live.message_id == old
                    {
                        live.awaiting_id = false;
                        if accepted.assistant_message_id != old {
                            live.message_id = accepted.assistant_message_id.clone();
                            // A new id never holds the old text.
                            live.stale_text = None;
                        }
                    }
                    s.keep_row_key(&accepted.assistant_message_id, &old);
                    s.expect_answer(&accepted.assistant_message_id, Some(old));
                    s.rebuild(cx);
                    // A Stop pressed while it was on its way goes out now.
                    if std::mem::take(&mut s.stop_requested) {
                        s.stop(cx);
                    }
                }
                Err(e) => {
                    s.stop_requested = false;
                    if s.live.as_ref().is_some_and(|l| l.message_id == old) {
                        s.live = None;
                    }
                    s.failed(ChatAction::Regenerate, &e, cx);
                    s.rebuild(cx);
                }
            });
        })
        .detach();
    }

    /// Continue Response: the model keeps writing `message_id`, the chat's
    /// last answer, in that same message (`turns.continue`). The answer
    /// stays on screen with its words while the request goes out, and
    /// streams on under its own id.
    pub fn continue_response(&mut self, message_id: &str, cx: &mut Context<Self>) {
        if !self.can_branch() {
            return;
        }
        let Some(answer) = self.messages().iter().find(|m| m.id == message_id).cloned() else {
            return;
        };
        cx.default_global::<ToldFailures>()
            .run_again(&self.chat_id, message_id);
        let call = self.rpc.call::<methods::TurnsContinue>(&ContinueTurn {
            chat_id: self.chat_id.clone(),
            message_id: message_id.to_string(),
        });
        let id = message_id.to_string();
        let kept = self
            .rows
            .iter()
            .find(|row| matches!(row, Row::Stored(i) if self.messages().get(*i).is_some_and(|m| m.id == id)))
            .copied()
            .and_then(|row| self.item(row))
            .and_then(|item| item.version);
        // It goes on from the pages it has: only a new one is news, and
        // they stay on screen meanwhile.
        self.start_artifacts(&id, &answer.artifacts);
        self.live = Some(LiveTurn {
            continued: Some(kept),
            text: answer.content.clone(),
            blocks: answer.blocks.clone(),
            artifacts: answer.artifacts.clone(),
            model: answer.model.clone(),
            replaces: Some(id.clone()),
            // The stored copy keeps these words until the longer answer
            // is synced.
            stale_text: Some(answer.content),
            awaiting_id: true,
            ..LiveTurn::new(id.clone())
        });
        self.rebuild(cx);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| match result {
                Ok(accepted) => {
                    // A reply that comes after the turn has ended (or the
                    // answer settled) starts nothing again.
                    let running = s
                        .live
                        .as_ref()
                        .is_some_and(|l| l.message_id == id && l.streaming());
                    if let Some(live) = &mut s.live
                        && live.message_id == id
                    {
                        live.awaiting_id = false;
                    }
                    if running {
                        s.expect_answer(&accepted.assistant_message_id, Some(id));
                    }
                    s.rebuild(cx);
                    // A Stop pressed while it was on its way goes out now.
                    if std::mem::take(&mut s.stop_requested) {
                        s.stop(cx);
                    }
                }
                Err(e) => {
                    s.stop_requested = false;
                    if s.live.as_ref().is_some_and(|l| l.message_id == id) {
                        s.live = None;
                    }
                    // Stopped before it went out: nothing to tell.
                    if e.args.get("reason").map(String::as_str) != Some("stopped") {
                        s.failed(ChatAction::Continue, &e, cx);
                    }
                    s.rebuild(cx);
                }
            });
        })
        .detach();
    }

    /// Replaces the question `message_id` with `text` and answers it (a new
    /// branch on the server).
    pub fn edit(&mut self, message_id: &str, text: String, cx: &mut Context<Self>) {
        if !self.can_branch() || text.trim().is_empty() {
            return;
        }
        let switches = self.switches(cx);
        let call = self.rpc.call::<methods::TurnsEdit>(&EditTurn {
            chat_id: self.chat_id.clone(),
            message_id: message_id.to_string(),
            text: text.clone(),
            model: None,
            web_search: switches.as_ref().map(|s| s.web_search),
            image_generation: switches.as_ref().map(|s| s.image_generation),
            code_interpreter: switches.as_ref().map(|s| s.code_interpreter),
            tool_ids: switches.map(|s| s.tool_ids),
        });
        let edited = message_id.to_string();
        let pending = PendingMessage {
            replaces: Some(message_id.to_string()),
            ..PendingMessage::new(text)
        };
        self.pending = Some(pending.clone());
        self.awaiting = true;
        self.rebuild(cx);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                match result {
                    Ok(accepted) => {
                        s.end_question_edit(&edited, cx);
                        s.pending = Some(PendingMessage {
                            message_id: Some(accepted.user_message_id.clone()),
                            ..pending
                        });
                        s.expect_answer(&accepted.assistant_message_id, None);
                        s.answered(true, cx);
                    }
                    Err(e) => {
                        s.pending = None;
                        s.answered(false, cx);
                        s.failed(ChatAction::Edit, &e, cx);
                    }
                }
                s.rebuild(cx);
            });
        })
        .detach();
    }

    /// The answer edited in place now, by its row's key.
    pub fn editing_answer(&self) -> Option<&str> {
        self.editing_answer.as_deref()
    }

    /// Answer `target`'s words as stored (`messages.answerText`), for Save
    /// as Note; none where the daemon keeps no such copy, or its words are
    /// split around tool calls.
    pub fn stored_answer_text(&self, target: &str, cx: &mut Context<Self>) -> Task<Option<String>> {
        let call = self.rpc.call::<methods::MessagesAnswerText>(&AnswerRef {
            chat_id: self.chat_id.clone(),
            message_id: target.to_string(),
        });
        cx.background_spawn(async move { call.await.ok().and_then(|r| r.text) })
    }

    /// Edit on the answer in row `key`, showing version `target`: its words
    /// as stored are read (`messages.answerText`, never the blocks' display
    /// markdown, which escapes and links them), then the field opens with
    /// them. Words split around tool calls are edited on the web.
    pub fn open_answer_edit(&mut self, key: &str, target: &str, cx: &mut Context<Self>) {
        if !self.can_branch() || !self.abilities().branch {
            return;
        }
        let call = self.rpc.call::<methods::MessagesAnswerText>(&AnswerRef {
            chat_id: self.chat_id.clone(),
            message_id: target.to_string(),
        });
        let (asked, key, target) = (self.chat_id.clone(), key.to_string(), target.to_string());
        self.answer_edit_round += 1;
        let round = self.answer_edit_round;
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                // Another answer was opened, asked for or closed since: its
                // field and words are not taken over by this late read.
                if s.chat_id != asked || s.answer_edit_round != round {
                    return;
                }
                match result {
                    Ok(AnswerText { text: Some(text) }) => {
                        s.begin_answer_edit(&key, &target, text, cx)
                    }
                    Ok(AnswerText { text: None }) => cx.emit(ChatStoreEvent::Failed {
                        action: ChatAction::Branch,
                        error: "the answer's words are split around tool calls".into(),
                        reason: Some("unavailable".into()),
                        args: Default::default(),
                    }),
                    Err(e) => s.failed(ChatAction::Branch, &e, cx),
                }
            });
        })
        .detach();
    }

    /// Opens answer `key` for editing in place, saving to `target`, whose
    /// words as stored are `stored`; another one being edited closes.
    pub fn begin_answer_edit(
        &mut self,
        key: &str,
        target: &str,
        stored: String,
        cx: &mut Context<Self>,
    ) {
        if self.can_branch() && self.abilities().branch {
            self.answer_edit_round += 1;
            self.editing_answer = Some(key.to_string());
            self.answer_target = Some(target.to_string());
            self.answer_draft = Some(stored.clone());
            self.answer_original = Some(stored);
            self.hold_edits(cx);
            self.rebuild(cx);
        }
    }

    /// Closes the answer being edited, keeping it as it was.
    pub fn end_answer_edit(&mut self, cx: &mut Context<Self>) {
        self.answer_edit_round += 1;
        self.answer_draft = None;
        self.answer_target = None;
        self.answer_original = None;
        if self.editing_answer.take().is_some() {
            self.hold_edits(cx);
            self.rebuild(cx);
        }
    }

    /// Whether a message other than `key` is being edited: one message is
    /// edited at a time. Not an edit left on a branch no longer shown (the
    /// chat is read and none of its messages is that one), which does not
    /// keep the messages shown now from being edited.
    pub fn edits_another_question(&self, key: &str) -> bool {
        self.question_edit.as_ref().is_some_and(|(held, _)| {
            let left_behind =
                self.detail.is_some() && !self.messages().iter().any(|m| m.id == *held);
            held != key && !left_behind
        })
    }

    /// The message being edited in place, and what its field holds.
    pub fn question_edit(&self) -> Option<(&str, &str)> {
        self.question_edit
            .as_ref()
            .map(|(key, text)| (key.as_str(), text.as_str()))
    }

    /// Message `key`'s field holds `text`.
    pub fn set_question_edit(&mut self, key: &str, text: String, cx: &mut Context<Self>) {
        // Another message's edit (left on a branch no longer shown, or it
        // would have kept this one from opening) keeps its words aside.
        if let Some((held, words)) = self.question_edit.take()
            && held != key
        {
            self.parked_questions.insert(held, words);
        }
        self.parked_questions.remove(key);
        self.question_edit = Some((key.to_string(), text));
        self.hold_edits(cx);
    }

    /// What was typed in message `key`'s edit and kept: the edit open now,
    /// or one set aside while its message was not shown.
    pub fn kept_question_edit(&self, key: &str) -> Option<&str> {
        match &self.question_edit {
            Some((held, words)) if held == key => Some(words),
            _ => self.parked_questions.get(key).map(String::as_str),
        }
    }

    /// Message `key` is no longer edited (sent, or cancelled).
    pub fn end_question_edit(&mut self, key: &str, cx: &mut Context<Self>) {
        let parked = self.parked_questions.remove(key).is_some();
        let open = self.question_edit.as_ref().is_some_and(|(k, _)| k == key);
        if open {
            self.question_edit = None;
        }
        if open || parked {
            self.hold_edits(cx);
        }
    }

    /// Keeps this chat's open edits for when it is opened again: a chat's
    /// store is made anew each time it is shown.
    fn hold_edits(&self, cx: &mut App) {
        let held = Edits {
            answer: self.editing_answer.clone(),
            answer_target: self.answer_target.clone(),
            answer_original: self.answer_original.clone(),
            answer_draft: self.answer_draft.clone(),
            question: self.question_edit.clone(),
            parked_questions: self.parked_questions.clone(),
        };
        let all = cx.default_global::<HeldEdits>();
        // Made under an account no longer in charge: nothing of it is kept.
        if all.epoch != self.held_epoch {
            return;
        }
        if held == Edits::default() {
            all.edits.remove(&self.chat_id);
        } else {
            all.edits.insert(self.chat_id.clone(), held);
        }
    }

    /// What the answer's field holds now, if it was typed in.
    pub fn answer_draft(&self) -> Option<&str> {
        self.answer_draft.as_deref()
    }

    /// The answer's field changed to `text`.
    pub fn set_answer_draft(&mut self, text: String, cx: &mut Context<Self>) {
        if self.editing_answer.is_some() {
            self.answer_draft = Some(text);
            self.hold_edits(cx);
        }
    }

    /// Save (or, `as_copy`, Save as Copy) pressed on the answer field
    /// holding `text`: saved to the answer whose words filled the field. A
    /// text left as stored just closes the field (stored words compared with
    /// stored words). Not while a save is still out: the words stored are
    /// then of before that save, so the field and its words stay until it
    /// lands and Save can tell what changed.
    pub fn save_answer_field(&mut self, text: &str, as_copy: bool, cx: &mut Context<Self>) {
        if self.saving_answer {
            return;
        }
        let Some(target) = self
            .answer_target
            .clone()
            .or_else(|| self.editing_answer.clone())
        else {
            return;
        };
        // Blank lines around the words go; the first line's indentation
        // stays (an indented code block stays one).
        let text = without_blank_edges(text);
        let stored = self.answer_original.as_deref().map(without_blank_edges);
        if text.is_empty() || (Some(text) == stored && !as_copy) {
            self.end_answer_edit(cx);
        } else {
            self.edit_answer(&target, text.to_string(), as_copy, cx);
        }
    }

    /// Save, or (`as_copy`) Save as Copy, on answer `answer_id` edited to
    /// `text` (`messages.editAnswer`): the chat the daemon answers with
    /// shows, with the copy as the version shown.
    pub fn edit_answer(
        &mut self,
        answer_id: &str,
        text: String,
        as_copy: bool,
        cx: &mut Context<Self>,
    ) {
        // The field and its text stay open until the save lands: a chat
        // busy answering, or a refused save, loses nothing.
        if self.saving_answer || !self.can_branch() || text.trim().is_empty() {
            return;
        }
        let saved_text = text.clone();
        let call = self.rpc.call::<methods::MessagesEditAnswer>(&EditAnswer {
            chat_id: self.chat_id.clone(),
            message_id: answer_id.to_string(),
            text,
            as_copy,
        });
        self.saving_answer = true;
        // The field this save closes: the one it was made from, with the
        // words it sent. Another answer opened meanwhile, or words typed
        // since, stay.
        let editing = self.editing_answer.clone();
        self.answer_draft = Some(saved_text);
        let saved = (editing, self.answer_draft.clone());
        let asked = self.chat_id.clone();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await.map(|r| r.chat);
            let _ = this.update(cx, |s, cx| {
                s.saving_answer = false;
                let unchanged = (s.editing_answer.clone(), s.answer_draft.clone()) == saved;
                // Only a transcript taken in moves the field: a save that
                // landed with no chat to show (another account in charge,
                // or the chat saved under a new id) leaves it as it is.
                if s.adopt_result(&asked, result, cx) != Adoption::Adopted {
                    return;
                }
                if unchanged {
                    s.end_answer_edit(cx);
                } else {
                    // Words typed since stay open on what now holds the
                    // saved words: the answer, or the copy in its place.
                    if s.editing_answer == saved.0 {
                        s.answer_original = saved.1.clone();
                        // Kept for when the chat is opened again, which
                        // compares the field with these words.
                        s.hold_edits(cx);
                    }
                    if as_copy {
                        s.follow_copy(saved.0.as_deref(), cx);
                    }
                }
            });
        })
        .detach();
    }

    /// Generate Message Pair (`messages.addPair`): `text` as a message after
    /// the last one, with an empty answer from `model`, which then opens for
    /// editing. Resolves true once the daemon took it.
    pub fn add_message_pair(
        &mut self,
        text: String,
        model: String,
        cx: &mut Context<Self>,
    ) -> Task<bool> {
        if self.adding_pair
            || !self.can_branch()
            || !self.abilities().branch
            || text.trim().is_empty()
        {
            return Task::ready(false);
        }
        let call = self.rpc.call::<methods::MessagesAddPair>(&AddMessagePair {
            chat_id: self.chat_id.clone(),
            text,
            model,
        });
        self.adding_pair = true;
        let asked = self.chat_id.clone();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            this.update(cx, |s, cx| {
                s.adding_pair = false;
                let chat = result
                    .as_ref()
                    .map(|r| r.chat.clone())
                    .map_err(Clone::clone);
                let adoption = s.adopt_result(&asked, chat, cx);
                // The new answer opens for editing only once the transcript
                // shows it, and only while no answer is being edited: one
                // open before, or opened meanwhile, keeps its field and its
                // words. Its words as stored are none yet.
                if adoption == Adoption::Adopted
                    && s.editing_answer.is_none()
                    && let Ok(added) = &result
                {
                    s.begin_answer_edit(&added.answer_id, &added.answer_id, String::new(), cx);
                }
                // Taken by the daemon, shown or not: its words are not
                // given back to the composer.
                adoption != Adoption::Refused
            })
            .unwrap_or(false)
        })
    }

    /// The edit of answer `old` moves to the copy of it shown now (another
    /// answer to the same question listing it as a version).
    fn follow_copy(&mut self, old: Option<&str>, cx: &mut Context<Self>) {
        let Some(old) = old.filter(|old| self.editing_answer.as_deref() == Some(*old)) else {
            return;
        };
        let copy = self
            .messages()
            .iter()
            .find(|m| m.id != old && m.sibling_ids.iter().any(|id| id == old))
            .map(|m| m.id.clone());
        if let Some(copy) = copy {
            self.editing_answer = Some(copy.clone());
            self.answer_target = Some(copy);
            self.hold_edits(cx);
            self.rebuild(cx);
        }
    }

    fn adopt_result(
        &mut self,
        asked: &str,
        result: Result<Option<ChatDetail>, RpcError>,
        cx: &mut Context<Self>,
    ) -> Adoption {
        // Saved under a new id meanwhile: its own fetch shows it.
        if self.chat_id != asked {
            return if result.is_ok() {
                Adoption::Accepted
            } else {
                Adoption::Refused
            };
        }
        // A fetch already on its way would show the chat before the change.
        // One refused changes nothing: that fetch still counts.
        if result.is_ok() {
            self.generation += 1;
            self.read_answered();
        }
        let adoption = match result {
            Ok(Some(chat)) => {
                self.detail = Some(chat);
                Adoption::Adopted
            }
            Ok(None) => Adoption::Accepted,
            Err(e) => {
                self.failed(ChatAction::Branch, &e, cx);
                Adoption::Refused
            }
        };
        self.versions.clear();
        self.rebuild(cx);
        adoption
    }

    /// Compact (`chats.compact`): the server summarizes the chat's older
    /// messages with `model_id` (else the last answer's). The chat is read
    /// again once it has; what it came to is the caller's to say. None when
    /// the chat offers no Compact, or one is already on its way.
    pub fn compact(
        &mut self,
        model_id: Option<String>,
        cx: &mut Context<Self>,
    ) -> Option<Task<Result<ChatCompacted, RpcError>>> {
        if self.compacting || !self.abilities().compact {
            return None;
        }
        // The daemon waits up to ten minutes for the server's summary.
        let call = self.rpc.call_with_timeout::<methods::ChatsCompact>(
            &CompactChat {
                chat_id: self.chat_id.clone(),
                model_id,
            },
            std::time::Duration::from_secs(11 * 60),
        );
        self.compacting = true;
        cx.notify();
        let asked = self.chat_id.clone();
        Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    s.compacting = false;
                    // Sends go on while the server writes the summary, so
                    // the copy Compact answers with can be older than the
                    // one shown: the chat is read again instead.
                    if let Ok(r) = &result
                        && r.compacted
                        && s.chat_id == asked
                    {
                        s.fetch(cx);
                    }
                    cx.notify();
                });
                result
            }),
        )
    }

    /// Rates an answer: shown at once, taken back if the daemon refuses.
    /// `details` (the rating sheet's score, reason and comment) replace
    /// what was said with the thumb before.
    pub fn rate(
        &mut self,
        message_id: &str,
        rating: i64,
        details: Option<RatingDetailsDto>,
        cx: &mut Context<Self>,
    ) {
        if self.temporary {
            return;
        }
        let (rpc, params) = (
            self.rpc.clone(),
            RateTurn {
                chat_id: self.chat_id.clone(),
                message_id: message_id.to_string(),
                rating,
                details,
            },
        );
        let call = rpc.call::<methods::TurnsRate>(&params);
        let send = async move {
            match call.await {
                Ok(r) if r.rated => Ok(()),
                Ok(_) => Err(conduit_daemon::protocol::error(
                    "rating.refused",
                    "the server did not take the rating",
                )),
                Err(e) => Err(e),
            }
        };
        self.show_rating(message_id, Some(rating), send, cx);
    }

    /// Takes an answer's rating off (its evaluation too): shown at once,
    /// put back if the daemon refuses.
    pub fn unrate(&mut self, message_id: &str, cx: &mut Context<Self>) {
        if self.temporary {
            return;
        }
        let (rpc, params) = (
            self.rpc.clone(),
            AnswerRef {
                chat_id: self.chat_id.clone(),
                message_id: message_id.to_string(),
            },
        );
        let call = rpc.call::<methods::TurnsUnrate>(&params);
        self.show_rating(message_id, None, async move { call.await.map(|_| ()) }, cx);
    }

    /// Shows `rating` on `message_id` while `send`, already sent, saves it.
    /// The daemon runs one chat's rating changes in the order they arrive,
    /// so nothing waits here: leaving the chat or another account taking
    /// charge never holds a change back. A refusal shows the stored copy
    /// again, read afresh, unless a newer change of the same answer
    /// replaced it.
    fn show_rating(
        &mut self,
        message_id: &str,
        rating: Option<i64>,
        send: impl std::future::Future<Output = Result<(), RpcError>> + 'static,
        cx: &mut Context<Self>,
    ) {
        use futures::FutureExt as _;
        self.rating_round += 1;
        let round = self.rating_round;
        self.ratings.insert(message_id.to_string(), rating);
        self.stored_rev += 1;
        cx.notify();
        let id = message_id.to_string();
        let (done, saved) = futures::channel::oneshot::channel::<()>();
        self.rating_saves
            .insert(message_id.to_string(), (round, saved.shared()));
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = send.await;
            let _ = this.update(cx, |s, cx| {
                // Still this answer's newest change: a later one of its own
                // (not another answer's) supersedes it.
                let newest = s.rating_saves.get(&id).is_some_and(|(r, _)| *r == round);
                if newest {
                    s.rating_saves.remove(&id);
                }
                if let Err(e) = result {
                    if newest {
                        s.ratings.remove(&id);
                        s.fetch(cx);
                    }
                    s.stored_rev += 1;
                    s.failed(ChatAction::Rate, &e, cx);
                    cx.notify();
                }
            });
            let _ = done.send(());
        })
        .detach();
    }

    /// The save of `message_id`'s rating still on its way, if one is: what
    /// a read of the server waits for, so it never shows less than it.
    pub fn rating_save(&self, message_id: &str) -> Option<RatingSave> {
        self.rating_saves.get(message_id).map(|(_, s)| s.clone())
    }

    /// An answer's rating as the server holds it now (the rating sheet
    /// opens on it).
    pub fn feedback(
        &self,
        message_id: &str,
    ) -> impl std::future::Future<Output = Result<TurnFeedback, RpcError>> + 'static + use<> {
        self.rpc.call::<methods::TurnsFeedback>(&AnswerRef {
            chat_id: self.chat_id.clone(),
            message_id: message_id.to_string(),
        })
    }

    /// The thumb shown on `message_id`: one given here and not yet stored,
    /// else the stored copy's.
    pub fn rating_of(&self, message_id: &str) -> Option<i64> {
        match self.ratings.get(message_id) {
            Some(shown) => *shown,
            None => self
                .messages()
                .iter()
                .find(|m| m.id == message_id)
                .and_then(|m| m.rating),
        }
    }
}

impl ChatStore {
    /// How many messages deleting `ids` removes (the answers to a question
    /// go with it), for the confirmation; nothing is deleted.
    pub fn delete_count(&self, ids: Vec<String>, cx: &App) -> Task<Result<i64, RpcError>> {
        let call = self.rpc.call::<methods::MessagesDelete>(&DeleteMessages {
            chat_id: self.chat_id.clone(),
            message_ids: ids,
            dry_run: true,
        });
        cx.background_spawn(async move { call.await.map(|r| r.count) })
    }

    /// Deletes `ids` (with the answers to them); the stored copy the
    /// daemon answers with replaces the transcript.
    pub fn delete_messages(&mut self, ids: Vec<String>, cx: &mut Context<Self>) {
        let asked = self.chat_id.clone();
        let call = self.rpc.call::<methods::MessagesDelete>(&DeleteMessages {
            chat_id: self.chat_id.clone(),
            message_ids: ids,
            dry_run: false,
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                match result {
                    // Saved under a new id meanwhile: its own fetch shows it.
                    Ok(_) if s.chat_id != asked => {}
                    Ok(done) => {
                        s.generation += 1;
                        s.read_answered();
                        if let Some(chat) = done.chat {
                            s.detail = Some(chat);
                        }
                        // A finished answer's overlay whose message went
                        // with the deletion goes too (no fetch would find
                        // it to clear it).
                        if let Some(live) = &s.live
                            && live.phase != LivePhase::Streaming
                            && !s.messages().iter().any(|m| {
                                m.id == live.message_id
                                    || m.versions.iter().any(|v| v.id == live.message_id)
                            })
                        {
                            s.live = None;
                        }
                    }
                    Err(e) => s.failed(ChatAction::Delete, &e, cx),
                }
                s.rebuild(cx);
            });
        })
        .detach();
    }

    /// Fork Chat: a new chat from the start of this one to `message_id`.
    pub fn fork(&mut self, message_id: &str, cx: &mut Context<Self>) -> Task<Option<ChatForked>> {
        let call = self.rpc.call::<methods::ChatsFork>(&ForkChat {
            chat_id: self.chat_id.clone(),
            message_id: message_id.to_string(),
        });
        cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| match call.await {
                Ok(forked) => Some(forked),
                Err(e) => {
                    let _ = this.update(cx, |s, cx| s.failed(ChatAction::Fork, &e, cx));
                    None
                }
            },
        )
    }

    /// Merge Responses: `sources` (two or more answers of the comparison in
    /// `message_id`) merged into one, saved on `target`. The text arrives as
    /// `messages.merge`.
    pub fn merge(
        &mut self,
        message_id: &str,
        target: &str,
        sources: Vec<String>,
        cx: &mut Context<Self>,
    ) {
        let call = self.rpc.call::<methods::TurnsMerge>(&MergeTurn {
            chat_id: self.chat_id.clone(),
            message_id: message_id.to_string(),
            target_id: target.to_string(),
            source_ids: sources,
            stop: false,
        });
        // Shown as running at once; the first `messages.merge` follows.
        self.merge = Some(MergeProgress {
            chat_id: self.chat_id.clone(),
            message_id: message_id.to_string(),
            target_id: target.to_string(),
            text: String::new(),
            running: true,
            error: None,
        });
        self.stored_rev += 1;
        cx.notify();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if let Err(e) = call.await {
                let _ = this.update(cx, |s, cx| {
                    s.merge = None;
                    s.stored_rev += 1;
                    s.failed(ChatAction::Merge, &e, cx);
                    cx.notify();
                });
            }
        })
        .detach();
    }

    /// A merge is running in this chat.
    pub fn merging(&self) -> bool {
        self.merge.as_ref().is_some_and(|m| m.running)
    }

    /// Stops the merge running in this chat (what arrived is kept).
    pub fn stop_merge(&mut self, cx: &mut Context<Self>) {
        let Some(merge) = self.merge.clone() else {
            return;
        };
        let call = self.rpc.call::<methods::TurnsMerge>(&MergeTurn {
            chat_id: self.chat_id.clone(),
            message_id: merge.message_id,
            target_id: merge.target_id,
            source_ids: vec![],
            stop: true,
        });
        cx.background_spawn(async move {
            if let Err(e) = call.await {
                log::warn!("turns.merge (stop): {e}");
            }
        })
        .detach();
    }

    /// Save Chat: this temporary chat becomes a stored one. The daemon
    /// answers with its new id (and `route.remap` moves the windows to it).
    pub fn save_temporary(&mut self, cx: &mut Context<Self>) -> Task<Option<ChatForked>> {
        let call = self.rpc.call::<methods::ChatsSaveTemporary>(&ChatRef {
            id: self.chat_id.clone(),
        });
        cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| match call.await {
                Ok(saved) => {
                    let _ = this.update(cx, |s, cx| {
                        s.temporary = false;
                        let from = s.chat_id.clone();
                        s.remap(&from, &saved.chat_id, cx);
                    });
                    Some(saved)
                }
                Err(e) => {
                    let _ = this.update(cx, |s, cx| s.failed(ChatAction::Save, &e, cx));
                    None
                }
            },
        )
    }
}

/// Whether the stored transcript has `message_id`'s answer: the message
/// with content, an error or blocks and no longer streaming (and not still
/// the `stale` text a same-id regenerate replaces), a version of another
/// message with content, or the answer queued (its request waits to go
/// out, which the stored row shows).
pub fn stored_has_answer(
    messages: &[ChatMessageDto],
    message_id: &str,
    stale: Option<&str>,
) -> bool {
    messages.iter().any(|m| {
        (m.id == message_id && m.queued.is_some())
            || (m.id == message_id
                && !m.streaming
                && stale.is_none_or(|old| old != m.content)
                && (!m.content.trim().is_empty() || m.error_code.is_some() || !m.blocks.is_empty()))
            || m.versions
                .iter()
                .any(|v| v.id == message_id && !v.content.trim().is_empty())
    })
}

/// Whether the stored `message_id` shows its answer queued: its request
/// waits to go out, and nothing streams it.
pub fn stored_queued(messages: &[ChatMessageDto], message_id: &str) -> bool {
    messages
        .iter()
        .any(|m| m.id == message_id && m.queued.is_some())
}

/// Whether the stored `message_id` is a strict beginning of the answer
/// `live` (the copy the server saved mid-stream, not the finished one).
pub fn stored_behind(messages: &[ChatMessageDto], message_id: &str, live: &str) -> bool {
    let live = live.trim_end();
    messages.iter().any(|m| {
        let stored = m.content.trim_end();
        m.id == message_id && stored.len() < live.len() && live.starts_with(stored)
    })
}

/// The merged response the stored copy has on answer `id` (a message or
/// one of its versions).
pub fn stored_merged(messages: &[ChatMessageDto], id: &str) -> Option<String> {
    messages.iter().find_map(|m| {
        if m.id == id {
            return m.merged.clone();
        }
        m.versions
            .iter()
            .find(|v| v.id == id)
            .and_then(|v| v.merged.clone())
    })
}

/// A stored Compare Models answer's columns: in the column of the answer
/// the chat goes on from, that answer; in each other, the model's newest
/// answer, from the message's versions. Each pages its answers oldest
/// first.
pub fn compare_columns(m: &ChatMessageDto) -> Vec<CompareColumn> {
    m.comparison
        .iter()
        .filter_map(|slot| {
            // Oldest first: the slot lists the answer the message shows last,
            // and the server's order (its siblings) is the order they came.
            let mut answers = slot.answer_ids.clone();
            answers.sort_by_key(|id| {
                m.sibling_ids
                    .iter()
                    .position(|s| s == id)
                    .unwrap_or(usize::MAX)
            });
            let at = answers
                .iter()
                .position(|id| *id == m.id)
                .or_else(|| answers.len().checked_sub(1))?;
            let id = &answers[at];
            let version = (at + 1, answers.len());
            if *id == m.id {
                return Some(CompareColumn {
                    answer_id: m.id.clone(),
                    model: m.model.clone().or(slot.model.clone()),
                    text: m.content.clone(),
                    blocks: known_blocks(&m.blocks),
                    streaming: m.streaming,
                    current: true,
                    versions: answers.clone(),
                    version,
                });
            }
            let v = m.versions.iter().find(|v| &v.id == id)?;
            Some(CompareColumn {
                answer_id: v.id.clone(),
                model: v.model.clone().or(slot.model.clone()),
                text: v.content.clone(),
                blocks: known_blocks(&v.blocks),
                streaming: v.streaming,
                current: false,
                versions: answers.clone(),
                version,
            })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::collections::BTreeMap;

    use conduit_protocol::{
        ChatMessageVersionDto, ChatResult, ChatSummary, ChatsChanged, RatedResult, StoppedResult,
        TurnBlocks, TurnCompleted, TurnDelta, TurnFailed, TurnFinished, TurnStarted,
    };
    use futures::FutureExt as _;
    use gpui_kit::{Entity, TestAppContext};
    use serde_json::json;

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    /// A version of a comparison answer, in column `slot`.
    fn column_version(id: &str, slot: i64, model: &str) -> ChatMessageVersionDto {
        ChatMessageVersionDto {
            artifacts: vec![],
            id: id.into(),
            content: format!("{id} text"),
            timestamp_ms: 1,
            model: Some(model.into()),
            model_name: None,
            sources: vec![],
            usage: None,
            blocks: vec![],
            slot: Some(slot),
            merged: None,
            streaming: false,
            error_code: None,
        }
    }

    /// A three-model answer as the daemon sends it: each column's answers
    /// with the one the message shows last (the core's order), and the
    /// message's siblings in the server's order. The chat goes on from an
    /// older answer of the first column, which that column shows (marked
    /// as the one the chat goes on from) and pages from, oldest first.
    #[test]
    fn every_column_shows_its_own_answer_and_versions() {
        let slot = |index: i64, ids: &[&str], model: &str| conduit_protocol::ComparisonSlotDto {
            index,
            answer_ids: ids.iter().map(|id| id.to_string()).collect(),
            model: Some(model.into()),
        };
        let mut m = message("a0", "assistant", "a0 text");
        m.comparison = vec![
            slot(0, &["a1", "a0"], "m"),
            slot(1, &["b0"], "n"),
            slot(2, &["c0", "c1"], "o"),
        ];
        m.sibling_ids = ["a0", "b0", "c0", "a1", "c1"]
            .iter()
            .map(|id| id.to_string())
            .collect();
        m.versions = vec![
            column_version("a1", 0, "m"),
            column_version("b0", 1, "n"),
            column_version("c0", 2, "o"),
            column_version("c1", 2, "o"),
        ];

        let columns = compare_columns(&m);

        let shown: Vec<(&str, bool, usize, usize)> = columns
            .iter()
            .map(|c| (c.answer_id.as_str(), c.current, c.version.0, c.version.1))
            .collect();
        assert_eq!(
            shown,
            [("a0", true, 1, 2), ("b0", false, 1, 1), ("c1", false, 2, 2)]
        );
        assert_eq!(columns[2].text, "c1 text");
        assert_eq!(columns[0].versions, ["a0", "a1"]);
    }

    pub(super) fn message(id: &str, role: &str, content: &str) -> ChatMessageDto {
        ChatMessageDto {
            context_summary: None,
            artifacts: vec![],
            sibling_ids: vec![],
            parent_id: None,
            slot: None,
            merged: None,
            answer: None,
            question_actions: None,
            retry_without_effort: false,
            comparison: vec![],
            mergeable_ids: vec![],
            id: id.into(),
            role: role.into(),
            content: content.into(),
            timestamp_ms: 1,
            model: (role == "assistant").then(|| "m".into()),
            model_name: None,
            streaming: false,
            error_code: None,
            versions: vec![],
            sources: vec![],
            usage: None,
            rating: None,
            files: vec![],
            blocks: if role == "assistant" && !content.is_empty() {
                vec![text_block(content)]
            } else {
                vec![]
            },
            queued: None,
            held: false,
            server_rows: vec![],
            answer_parts: None,
            server_written: None,
            hidden: false,
        }
    }

    fn text_block(md: &str) -> MessageBlockDto {
        MessageBlockDto {
            markdown: Some(md.into()),
            ..empty_block(MessageBlockKind::Text)
        }
    }

    pub(super) fn chat(id: &str, messages: Vec<ChatMessageDto>) -> ChatResult {
        ChatResult {
            chat: Some(ChatDetail {
                shared_link: None,
                has_older: false,
                hermes: None,
                abilities: Default::default(),
                temporary: false,
                share_id: None,
                read_only: false,
                summary: ChatSummary {
                    unread: false,
                    on_device: false,
                    answering: false,
                    awaiting_approval: false,
                    read_only: false,
                    id: id.into(),
                    title: "A chat".into(),
                    updated_at_ms: 1,
                    pinned: false,
                    archived: false,
                    folder_id: None,
                    model: None,
                    tags: vec![],
                    shared: false,
                    menu: Default::default(),
                },
                messages,
                system_prompt: None,
                tasks: vec![],
            }),
        }
    }

    fn blocks(chat: &str, message: &str, blocks: Vec<MessageBlockDto>) -> Event {
        Event::TurnBlocks(TurnBlocks {
            artifacts: vec![],
            chat_id: chat.into(),
            message_id: message.into(),
            blocks,
            tasks: None,
            change: None,
        })
    }

    pub(super) type Subscribed = Rc<RefCell<Vec<Option<String>>>>;

    pub(super) fn open(
        daemon: &FakeDaemon,
        id: &str,
        cx: &mut TestAppContext,
    ) -> (Entity<ChatStore>, Subscribed) {
        let seen: Subscribed = Rc::default();
        let subscribe: Subscribe = {
            let seen = seen.clone();
            Rc::new(move |id, _| seen.borrow_mut().push(id.map(String::from)))
        };
        let rpc = daemon.rpc();
        let id = id.to_string();
        let store = cx.new(|cx| ChatStore::new(rpc, subscribe, id, cx));
        cx.run_until_parked();
        (store, seen)
    }

    #[gpui_kit::test]
    fn a_queue_that_failed_to_load_is_asked_again_on_reconnect(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::QueueGet>(Err(conduit_daemon::protocol::error(
            "rpc.daemonUnavailable",
            "busy",
        )));
        daemon.returns::<methods::QueueGet>(
            serde_json::from_value(serde_json::json!({
                "chatId": "c1",
                "drafts": [{"id": "q1", "text": "Waiting turn"}]
            }))
            .unwrap(),
        );
        let (store, _) = open(&daemon, "c1", cx);
        assert!(store.read_with(cx, |s, _| s.queue.drafts.is_empty()));
        store.update(cx, |s, cx| s.on_reconnected(cx));
        cx.run_until_parked();
        let texts = store.read_with(cx, |s, _| {
            s.queue
                .drafts
                .iter()
                .map(|d| d.text.clone())
                .collect::<Vec<_>>()
        });
        assert_eq!(texts, vec!["Waiting turn".to_string()]);
    }

    /// A sub-agent's report the server wrote under `a1`, and its rows.
    fn report_under_a1() -> (ChatMessageDto, Vec<ServerWrittenRowDto>) {
        let rows = vec![ServerWrittenRowDto {
            kind: conduit_protocol::ServerWrittenKind::Subagent,
            outcome: Some(conduit_protocol::SubAgentOutcome::Finished),
            title: "Count markers".into(),
            duration: "12.3s".into(),
            body: "There are 12 markers.".into(),
            exit_code: None,
            chat_id: None,
        }];
        let report = ChatMessageDto {
            parent_id: Some("a1".into()),
            server_rows: rows.clone(),
            ..message("s1", "user", "[ASYNC SUBAGENT COMPLETE - deleg_1]")
        };
        (report, rows)
    }

    fn reply_to(id: &str, parent: &str, text: &str) -> ChatMessageDto {
        ChatMessageDto {
            parent_id: Some(parent.into()),
            streaming: text.is_empty(),
            ..message(id, "assistant", text)
        }
    }

    /// A message Open WebUI's server wrote is drawn once: in its own place
    /// while its reply's words arrive before the stored copy has the reply,
    /// then at the top of the reply, from the reload that brings the reply's
    /// placeholder to the reply as stored; and in its own place again once
    /// the reply is deleted.
    #[gpui_kit::test]
    fn a_message_the_server_wrote_is_drawn_once_in_its_reply_or_in_its_place(
        cx: &mut TestAppContext,
    ) {
        let (report, rows) = report_under_a1();
        let before = vec![
            message("q1", "user", "Count the markers in the background."),
            ChatMessageDto {
                parent_id: Some("q1".into()),
                ..message("a1", "assistant", "Started a sub-agent.")
            },
            report,
        ];
        let with_reply = |reply: ChatMessageDto| {
            let mut messages = before.clone();
            messages.push(reply);
            chat("c1", messages)
        };
        let carried = |s: &ChatStore, row: Row| s.item(row).unwrap().server_rows;
        let daemon = FakeDaemon::new();
        daemon.once::<methods::ChatsGet>(Ok(chat("c1", before.clone())));
        let (store, _) = open(&daemon, "c1", cx);
        // No reply yet: its rows in place of its bubble.
        assert_eq!(keys(&store, cx), vec!["q1", "a1", "s1"]);
        store.read_with(cx, |s, _| {
            let item = s.item(Row::Stored(2)).unwrap();
            assert_eq!((item.role, item.server_rows), (Role::User, rows.clone()));
            assert!(carried(s, Row::Stored(1)).is_empty());
        });

        // The reply's first words, before the stored copy has it: which
        // message it answers is not known yet, so the report keeps its own
        // place, and the overlay draws none of its rows.
        store.update(cx, |s, cx| {
            s.on_event(&blocks("c1", "a2", vec![text_block("Twelve")]), cx)
        });
        assert_eq!(keys(&store, cx), vec!["q1", "a1", "s1", "a2"]);
        store.read_with(cx, |s, _| {
            assert_eq!(carried(s, Row::Stored(2)), rows);
            assert!(carried(s, Row::Live).is_empty());
        });

        // `chat:reload` with the reply's placeholder: the overlay takes its
        // place, still carrying the rows.
        daemon.once::<methods::ChatsGet>(Ok(with_reply(reply_to("a2", "s1", ""))));
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::ChatsChanged(ChatsChanged {
                    chat_id: Some("c1".into()),
                }),
                cx,
            )
        });
        cx.run_until_parked();
        assert_eq!(keys(&store, cx), vec!["q1", "a1", "a2"]);
        store.read_with(cx, |s, _| {
            assert_eq!(s.rows()[2], Row::Live);
            assert_eq!(carried(s, Row::Live), rows);
        });

        // The reply as stored, the overlay gone.
        let stored = with_reply(reply_to("a2", "s1", "Twelve markers."));
        daemon.once::<methods::ChatsGet>(Ok(stored.clone()));
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnCompleted(TurnCompleted {
                    chat_id: "c1".into(),
                    message_id: "a2".into(),
                    text: "Twelve markers.".into(),
                    reasoning: None,
                    usage: None,
                }),
                cx,
            );
        });
        cx.run_until_parked();
        daemon.returns::<methods::ChatsGet>(stored);
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::ChatsChanged(ChatsChanged {
                    chat_id: Some("c1".into()),
                }),
                cx,
            )
        });
        cx.run_until_parked();
        assert_eq!(keys(&store, cx), vec!["q1", "a1", "a2"]);
        store.read_with(cx, |s, _| {
            assert!(s.live.is_none());
            assert_eq!(s.rows()[2], Row::Stored(3));
            assert_eq!(carried(s, Row::Stored(3)), rows);
        });

        // The reply deleted: the message in its own place again.
        daemon.returns::<methods::ChatsGet>(chat("c1", before.clone()));
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::ChatsChanged(ChatsChanged {
                    chat_id: Some("c1".into()),
                }),
                cx,
            )
        });
        cx.run_until_parked();
        assert_eq!(keys(&store, cx), vec!["q1", "a1", "s1"]);
        store.read_with(cx, |s, _| assert_eq!(carried(s, Row::Stored(2)), rows));
    }

    /// The first reply in the window answers a message the server wrote
    /// just above it, among those not loaded into the window: it still
    /// draws its rows, and the older messages stay out of view.
    #[gpui_kit::test]
    fn the_first_reply_in_the_window_draws_the_rows_of_a_report_above_it(cx: &mut TestAppContext) {
        let (report, rows) = report_under_a1();
        let mut messages = vec![
            message("q1", "user", "Count the markers in the background."),
            ChatMessageDto {
                parent_id: Some("q1".into()),
                ..message("a1", "assistant", "Started a sub-agent.")
            },
            report,
            reply_to("r1", "s1", "Twelve markers."),
        ];
        for i in 0..(PAGE - 1) {
            let (id, parent) = (format!("m{i}"), messages.last().unwrap().id.clone());
            let role = if i % 2 == 0 { "user" } else { "assistant" };
            messages.push(ChatMessageDto {
                parent_id: Some(parent),
                ..message(&id, role, "More.")
            });
        }
        assert_eq!(messages.len(), PAGE + 3);
        let daemon = FakeDaemon::new();
        daemon.once::<methods::ChatsGet>(Ok(chat("c1", messages)));
        let (store, _) = open(&daemon, "c1", cx);
        store.read_with(cx, |s, _| {
            assert_eq!(s.rows().len(), PAGE);
            assert_eq!(s.rows()[0], Row::Stored(3));
            assert_eq!(s.item(Row::Stored(3)).unwrap().server_rows, rows);
        });
    }

    /// A message the server wrote with no reply, then the user's own next
    /// message under it: the server's rows stay in their own place, and the
    /// user's message is drawn as theirs (its words and actions), with or
    /// without its answer.
    #[gpui_kit::test]
    fn a_users_message_under_a_message_the_server_wrote_stays_theirs(cx: &mut TestAppContext) {
        let (report, rows) = report_under_a1();
        let mut messages = vec![
            message("q1", "user", "Count the markers in the background."),
            ChatMessageDto {
                parent_id: Some("q1".into()),
                ..message("a1", "assistant", "Started a sub-agent.")
            },
            report,
            ChatMessageDto {
                parent_id: Some("s1".into()),
                ..message("u2", "user", "And the tide logs?")
            },
        ];
        let daemon = FakeDaemon::new();
        daemon.once::<methods::ChatsGet>(Ok(chat("c1", messages.clone())));
        let (store, _) = open(&daemon, "c1", cx);
        let shown = |store: &Entity<ChatStore>, cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| {
                s.rows()
                    .iter()
                    .map(|row| {
                        let item = s.item(*row).unwrap();
                        (item.key, item.server_rows.is_empty())
                    })
                    .collect::<Vec<_>>()
            })
        };
        let row = |key: &str, plain: bool| (key.to_string(), plain);
        assert_eq!(
            shown(&store, cx),
            vec![
                row("q1", true),
                row("a1", true),
                row("s1", false),
                row("u2", true)
            ]
        );
        store.read_with(cx, |s, _| {
            assert_eq!(s.item(Row::Stored(2)).unwrap().server_rows, rows)
        });

        messages.push(reply_to("a3", "u2", "Nine entries."));
        daemon.returns::<methods::ChatsGet>(chat("c1", messages));
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        assert_eq!(
            shown(&store, cx),
            vec![
                row("q1", true),
                row("a1", true),
                row("s1", false),
                row("u2", true),
                row("a3", true),
            ]
        );
    }

    /// The reply regenerated: the new answer's overlay, in the old one's
    /// place, carries the rows; then the new answer, stored with the old
    /// one as its other version.
    #[gpui_kit::test]
    fn a_regenerated_reply_keeps_the_rows_of_the_message_it_answers(cx: &mut TestAppContext) {
        let (report, rows) = report_under_a1();
        let mut messages = vec![
            message("q1", "user", "Count the markers in the background."),
            ChatMessageDto {
                parent_id: Some("q1".into()),
                ..message("a1", "assistant", "Started a sub-agent.")
            },
            report,
            reply_to("a2", "s1", "Twelve markers."),
        ];
        let daemon = FakeDaemon::new();
        daemon.once::<methods::ChatsGet>(Ok(chat("c1", messages.clone())));
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            s.live = Some(LiveTurn {
                replaces: Some("a2".into()),
                ..LiveTurn::new("a2b")
            });
            s.rebuild(cx);
        });
        assert_eq!(keys(&store, cx), vec!["q1", "a1", "a2b"]);
        store.read_with(cx, |s, _| {
            assert_eq!(s.item(Row::Live).unwrap().server_rows, rows)
        });

        let mut regenerated = reply_to("a2b", "s1", "Twelve, counted again.");
        regenerated.versions = vec![
            serde_json::from_value(json!({
                "id": "a2", "content": "Twelve markers.", "timestampMs": 1
            }))
            .unwrap(),
        ];
        messages[3] = regenerated;
        daemon.returns::<methods::ChatsGet>(chat("c1", messages));
        store.update(cx, |s, cx| {
            s.live = None;
            s.fetch(cx);
        });
        cx.run_until_parked();
        assert_eq!(keys(&store, cx), vec!["q1", "a1", "a2b"]);
        store.read_with(cx, |s, _| {
            assert_eq!(s.item(Row::Stored(3)).unwrap().server_rows, rows)
        });
    }

    fn keys(store: &Entity<ChatStore>, cx: &mut TestAppContext) -> Vec<String> {
        store.read_with(cx, |s, _| {
            s.rows().iter().map(|r| s.row_key(*r)).collect::<Vec<_>>()
        })
    }

    fn prompt(id: &str) -> ChatPromptDto {
        serde_json::from_value(json!({
            "id": id, "chatId": "c1", "kind": "confirmation", "title": "Proceed?",
        }))
        .unwrap()
    }

    /// Compact: asked once with the chosen model while it runs. The chat
    /// read after it shows the summary's label on its message, and only
    /// there, and keeps a message answered while the summary was written.
    #[gpui_kit::test]
    fn compact_is_asked_once_and_the_chat_read_after_it_shows_the_label(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let mut detail = chat("c1", vec![message("q1", "user", "Plan the trip.")]);
        detail.chat.as_mut().unwrap().abilities.compact = true;
        daemon.returns::<methods::ChatsGet>(detail.clone());
        let mut after = detail.chat.clone().unwrap();
        let mut answer = message("a1", "assistant", "Leave at dawn.");
        answer.context_summary = Some("The crew sails at dawn.".into());
        after.messages.push(answer);
        daemon.returns::<methods::ChatsCompact>(ChatCompacted {
            compacted: true,
            skipped: None,
            chat: Some(after.clone()),
        });
        let (store, _) = open(&daemon, "c1", cx);
        let held = daemon.hold::<methods::ChatsCompact>();
        let task = store.update(cx, |s, cx| {
            let first = s.compact(Some("harbour-model".into()), cx);
            assert!(s.compact(None, cx).is_none(), "a second Compact went out");
            first.unwrap()
        });
        cx.run_until_parked();
        // A message sent meanwhile is answered, and shown.
        let mut later = detail.clone();
        let mut newer = after;
        newer
            .messages
            .push(message("q2", "user", "Pack the charts."));
        newer
            .messages
            .push(message("a2", "assistant", "Charts packed."));
        later.chat = Some(newer);
        daemon.returns::<methods::ChatsGet>(later);
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        held.release();
        let result = cx.foreground_executor().block_test(task);
        assert!(result.unwrap().compacted);
        cx.run_until_parked();
        let calls = daemon.calls::<methods::ChatsCompact>();
        assert_eq!(calls.len(), 1);
        assert_eq!(calls[0]["modelId"], "harbour-model");
        store.read_with(cx, |s, _| {
            assert!(!s.compacting);
            assert_eq!(s.rows().len(), 4, "the answered message went");
            let labels: Vec<Option<String>> = (0..4)
                .map(|i| s.item(Row::Stored(i)).unwrap().context_summary)
                .collect();
            assert_eq!(
                labels,
                [None, Some("The crew sails at dawn.".into()), None, None]
            );
        });
    }

    #[gpui_kit::test]
    fn a_prompt_fetched_before_it_was_answered_never_comes_back(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![]));
        daemon.returns::<methods::ChatPromptsGet>(ChatPromptState {
            chat_id: "c1".into(),
            prompt: Some(prompt("p1")),
        });
        let (store, _) = open(&daemon, "c1", cx);
        store.read_with(cx, |s, _| assert!(s.prompt.is_some()));
        // A fetch on its way while the prompt is answered elsewhere.
        let held = daemon.hold::<methods::ChatPromptsGet>();
        store.update(cx, |s, cx| {
            s.refresh_prompt(cx);
            s.on_event(
                &Event::ChatPromptsChanged(ChatPromptState {
                    chat_id: "c1".into(),
                    prompt: None,
                }),
                cx,
            );
        });
        cx.run_until_parked();
        held.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.prompt.is_none(), "the answered card came back")
        });
    }

    /// A Hermes chat whose history may have changed on the gateway and
    /// could not be read again (`reason: staleNotRead`) shows none of what
    /// it showed before; any other failed read keeps it.
    #[gpui_kit::test]
    fn a_stale_chat_that_could_not_be_read_shows_nothing_of_before(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![message("m1", "user", "Draft the harbour notice")],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        let shown = |store: &Entity<ChatStore>, cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| s.messages().len())
        };
        assert_eq!(shown(&store, cx), 1);

        daemon.on::<methods::ChatsGet>(|_| {
            Err(conduit_daemon::RpcError::new(
                conduit_protocol::ErrorCode::ConnectionFailed,
            ))
        });
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        assert_eq!(shown(&store, cx), 1);

        daemon.on::<methods::ChatsGet>(|_| {
            let mut e =
                conduit_daemon::RpcError::new(conduit_protocol::ErrorCode::ConnectionFailed);
            e.args.insert("reason".into(), "staleNotRead".into());
            Err(e)
        });
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        assert_eq!(shown(&store, cx), 0);
    }

    #[gpui_kit::test]
    fn a_fetch_never_leaves_an_answer_busy(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![]));
        daemon.returns::<methods::ChatPromptsGet>(ChatPromptState {
            chat_id: "c1".into(),
            prompt: Some(prompt("p1")),
        });
        daemon.on::<methods::ChatPromptsDecide>(|_| {
            Err(conduit_daemon::protocol::error("rpc.timeout", "slow"))
        });
        let (store, _) = open(&daemon, "c1", cx);
        let held = daemon.hold::<methods::ChatPromptsDecide>();
        store.update(cx, |s, cx| {
            s.decide_prompt(true, cx);
            // The chat is read again while the decision is on its way.
            s.refresh_prompt(cx);
        });
        cx.run_until_parked();
        held.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(!s.prompt_busy, "the card stayed busy");
            assert!(s.prompt_failed);
        });
    }

    #[gpui_kit::test]
    fn opening_subscribes_to_the_chat_and_loads_it(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
            ],
        ));
        let (store, seen) = open(&daemon, "c1", cx);
        assert_eq!(*seen.borrow(), vec![Some("c1".to_string())]);
        assert_eq!(
            daemon.calls::<methods::ChatsGet>(),
            vec![json!({"id": "c1"})]
        );
        assert_eq!(keys(&store, cx), vec!["u1", "a1"]);
        store.read_with(cx, |s, _| {
            let item = s.item(s.rows()[1]).unwrap();
            assert_eq!(item.role, Role::Assistant);
            assert!(item.last_answer && item.stored);
            assert_eq!(s.title(), Some("A chat"));
        });
    }

    /// A chat the account may branch: its own stored Open WebUI chat.
    fn branchable(id: &str, messages: Vec<ChatMessageDto>) -> ChatResult {
        let mut result = chat(id, messages);
        if let Some(detail) = result.chat.as_mut() {
            detail.abilities.branch = true;
        }
        result
    }

    #[gpui_kit::test]
    fn edit_opens_the_answer_and_save_sends_it_then_shows_the_chat_answered(
        cx: &mut TestAppContext,
    ) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(branchable(
            "c1",
            vec![
                message("u1", "user", "When does the kiln cool?"),
                message("a1", "assistant", "By noon."),
            ],
        ));
        daemon.returns::<methods::MessagesEditAnswer>(branchable(
            "c1",
            vec![
                message("u1", "user", "When does the kiln cool?"),
                message("a1", "assistant", "By evening."),
            ],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        let editing = |store: &Entity<ChatStore>, cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| s.item(s.rows()[1]).unwrap().editing)
        };

        store.update(cx, |s, cx| {
            s.begin_answer_edit("a1", "a1", String::new(), cx)
        });
        assert!(editing(&store, cx), "Edit did not open the answer");
        store.update(cx, |s, cx| {
            s.edit_answer("a1", "By evening.".into(), true, cx)
        });
        cx.run_until_parked();
        assert!(!editing(&store, cx), "the field stayed open after Save");

        assert_eq!(
            daemon.calls::<methods::MessagesEditAnswer>(),
            vec![json!({
                "chatId": "c1",
                "messageId": "a1",
                "text": "By evening.",
                "asCopy": true,
            })]
        );
        store.read_with(cx, |s, _| {
            assert_eq!(s.item(s.rows()[1]).unwrap().text, "By evening.");
        });
    }

    #[gpui_kit::test]
    fn a_save_that_fails_or_cannot_go_keeps_the_answer_open_for_editing(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(branchable(
            "c1",
            vec![
                message("u1", "user", "When does the kiln cool?"),
                message("a1", "assistant", "By noon."),
            ],
        ));
        daemon.once::<methods::MessagesEditAnswer>(Err(conduit_daemon::protocol::error(
            "rpc.daemonUnavailable",
            "away",
        )));
        let (store, _) = open(&daemon, "c1", cx);
        let editing = |store: &Entity<ChatStore>, cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| s.editing_answer().map(str::to_string))
        };
        store.update(cx, |s, cx| {
            s.begin_answer_edit("a1", "a1", String::new(), cx)
        });

        store.update(cx, |s, cx| {
            s.edit_answer("a1", "By evening.".into(), false, cx)
        });
        cx.run_until_parked();
        assert_eq!(
            editing(&store, cx).as_deref(),
            Some("a1"),
            "a failed Save closed the field"
        );

        // A turn started meanwhile: the save cannot go, and nothing is lost.
        store.update(cx, |s, cx| {
            s.awaiting = true;
            s.edit_answer("a1", "By evening.".into(), false, cx)
        });
        cx.run_until_parked();
        assert_eq!(
            editing(&store, cx).as_deref(),
            Some("a1"),
            "a refused Save closed the field"
        );
        assert_eq!(daemon.calls::<methods::MessagesEditAnswer>().len(), 1);
    }

    #[gpui_kit::test]
    fn a_save_closes_only_the_field_it_saved_as_it_was(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let chat = branchable(
            "c1",
            vec![
                message("u1", "user", "When does the kiln cool?"),
                message("a1", "assistant", "By noon."),
                message("u2", "user", "And the glaze kiln?"),
                message("a2", "assistant", "By evening."),
            ],
        );
        daemon.returns::<methods::ChatsGet>(chat.clone());
        daemon.returns::<methods::MessagesEditAnswer>(chat);
        let (store, _) = open(&daemon, "c1", cx);
        let editing = |store: &Entity<ChatStore>, cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| s.editing_answer().map(str::to_string))
        };

        // Another answer opened while the save is on its way stays open.
        let held = daemon.hold::<methods::MessagesEditAnswer>();
        store.update(cx, |s, cx| {
            s.begin_answer_edit("a1", "a1", String::new(), cx);
            s.edit_answer("a1", "At one.".into(), false, cx);
            s.begin_answer_edit("a2", "a2", String::new(), cx);
        });
        held.release();
        cx.run_until_parked();
        assert_eq!(
            editing(&store, cx).as_deref(),
            Some("a2"),
            "another answer's field closed"
        );

        // Words typed after Save stay too.
        let held = daemon.hold::<methods::MessagesEditAnswer>();
        store.update(cx, |s, cx| {
            s.edit_answer("a2", "At six.".into(), false, cx);
            s.set_answer_draft("At six, or seven.".into(), cx);
        });
        held.release();
        cx.run_until_parked();
        assert_eq!(
            editing(&store, cx).as_deref(),
            Some("a2"),
            "words typed after Save went"
        );
        assert_eq!(
            store
                .read_with(cx, |s, _| s.answer_draft().map(str::to_string))
                .as_deref(),
            Some("At six, or seven.")
        );
    }

    #[gpui_kit::test]
    fn open_edits_come_back_when_the_chat_is_opened_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(branchable(
            "c1",
            vec![
                message("u1", "user", "When does the kiln cool?"),
                message("a1", "assistant", "By noon."),
            ],
        ));
        let (first, _) = open(&daemon, "c1", cx);
        first.update(cx, |s, cx| {
            s.begin_answer_edit("a1", "a1", String::new(), cx);
            s.set_answer_draft("By one.".into(), cx);
            s.set_question_edit("u1", "When does kiln B cool?".into(), cx);
        });
        drop(first);

        let (again, _) = open(&daemon, "c1", cx);
        again.read_with(cx, |s, _| {
            assert_eq!(s.editing_answer(), Some("a1"));
            assert_eq!(s.answer_draft(), Some("By one."));
            assert_eq!(s.question_edit(), Some(("u1", "When does kiln B cool?")));
        });

        // Another account: nothing carries over.
        cx.update(forget_held_edits);
        let (other, _) = open(&daemon, "c1", cx);
        other.read_with(cx, |s, _| {
            assert!(s.editing_answer().is_none() && s.question_edit().is_none());
        });
    }

    #[gpui_kit::test]
    fn words_typed_while_a_copy_is_saved_go_on_in_the_copy(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(branchable(
            "c1",
            vec![
                message("u1", "user", "When does the kiln cool?"),
                message("a1", "assistant", "By noon."),
            ],
        ));
        let mut copy = message("a1-copy", "assistant", "At one.");
        copy.sibling_ids = vec!["a1".into(), "a1-copy".into()];
        daemon.returns::<methods::MessagesEditAnswer>(branchable(
            "c1",
            vec![message("u1", "user", "When does the kiln cool?"), copy],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        let held = daemon.hold::<methods::MessagesEditAnswer>();
        store.update(cx, |s, cx| {
            s.begin_answer_edit("a1", "a1", String::new(), cx);
            s.edit_answer("a1", "At one.".into(), true, cx);
            s.set_answer_draft("At one, or two.".into(), cx);
        });
        held.release();
        cx.run_until_parked();

        store.read_with(cx, |s, _| {
            assert_eq!(s.editing_answer(), Some("a1-copy"));
            assert_eq!(s.answer_draft(), Some("At one, or two."));
        });
    }

    #[gpui_kit::test]
    fn a_message_pair_does_not_take_over_an_edit_opened_meanwhile(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(branchable(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
            ],
        ));
        // The reply's chat is taken in, as the daemon's is: only then would
        // the new answer open for editing.
        daemon.returns::<methods::MessagesAddPair>(conduit_protocol::MessagePairAdded {
            question_id: "u2".into(),
            answer_id: "a2".into(),
            chat: branchable(
                "c1",
                vec![
                    message("u1", "user", "hi"),
                    message("a1", "assistant", "hello"),
                    message("u2", "user", "And?"),
                    message("a2", "assistant", ""),
                ],
            )
            .chat,
        });
        let held = daemon.hold::<methods::MessagesAddPair>();
        let (store, _) = open(&daemon, "c1", cx);
        store
            .update(cx, |s, cx| {
                s.add_message_pair("And?".into(), "m".into(), cx)
            })
            .detach();
        store.update(cx, |s, cx| {
            s.begin_answer_edit("a1", "a1", String::new(), cx);
            s.set_answer_draft("hello there".into(), cx);
        });
        held.release();
        cx.run_until_parked();

        store.read_with(cx, |s, _| {
            assert_eq!(s.editing_answer(), Some("a1"));
            assert_eq!(s.answer_draft(), Some("hello there"));
        });

        // Nor one open before the pair was asked for, its words untouched.
        store
            .update(cx, |s, cx| {
                s.add_message_pair("And then?".into(), "m".into(), cx)
            })
            .detach();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.editing_answer(), Some("a1"));
            assert_eq!(s.answer_draft(), Some("hello there"));
        });
    }

    /// Save pressed again with the text put back as shown, while the first
    /// save is still out: the field and its words stay (the answer shown is
    /// of before that save), so the correction can be saved once it lands.
    #[gpui_kit::test]
    fn save_with_the_text_put_back_waits_for_the_save_still_out(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(branchable(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
            ],
        ));
        daemon.returns::<methods::MessagesEditAnswer>(branchable(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello there"),
            ],
        ));
        let held = daemon.hold::<methods::MessagesEditAnswer>();
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            s.begin_answer_edit("a1", "a1", "hello".into(), cx);
            s.set_answer_draft("hello there".into(), cx);
            s.save_answer_field("hello there", false, cx);
        });
        cx.run_until_parked();
        // Put back as shown, and Save again before the first lands.
        store.update(cx, |s, cx| {
            s.set_answer_draft("hello".into(), cx);
            s.save_answer_field("hello", false, cx);
        });
        store.read_with(cx, |s, _| {
            assert_eq!(s.editing_answer(), Some("a1"));
            assert_eq!(s.answer_draft(), Some("hello"));
        });
        held.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(
                s.editing_answer(),
                Some("a1"),
                "the correction is still to save"
            );
            assert_eq!(s.answer_draft(), Some("hello"));
        });
        assert_eq!(daemon.calls::<methods::MessagesEditAnswer>().len(), 1);
    }

    #[gpui_kit::test]
    fn a_message_edit_stays_until_its_send_is_taken(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(branchable(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
            ],
        ));
        daemon.once::<methods::TurnsEdit>(Err(conduit_daemon::protocol::error(
            "rpc.daemonUnavailable",
            "away",
        )));
        daemon.returns::<methods::TurnsEdit>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u2".into(),
            assistant_message_id: "a2".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        let send = |store: &Entity<ChatStore>, cx: &mut TestAppContext| {
            store.update(cx, |s, cx| {
                s.set_question_edit("u1", "hi again".into(), cx);
                s.edit("u1", "hi again".into(), cx);
            });
            cx.run_until_parked();
            store.read_with(cx, |s, _| {
                s.question_edit()
                    .map(|(k, t)| (k.to_string(), t.to_string()))
            })
        };

        assert_eq!(
            send(&store, cx),
            Some(("u1".into(), "hi again".into())),
            "a refused edit lost its words"
        );
        assert_eq!(send(&store, cx), None, "a taken edit stayed open");
    }

    /// Edit opens with the answer's words as stored, not the blocks'
    /// display markdown (an escaped dollar, a citation linked), and Save
    /// with them untouched writes nothing.
    /// An answer's words read late, after another answer was opened and
    /// typed in, open nothing: the newer edit keeps its field and words.
    #[gpui_kit::test]
    fn a_late_read_of_an_answer_does_not_take_over_a_newer_edit(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(branchable(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
                message("u2", "user", "and?"),
                message("a2", "assistant", "more"),
            ],
        ));
        daemon.on::<methods::MessagesAnswerText>(|params| Ok(json!({"text": params["messageId"]})));
        let held = daemon.hold_one::<methods::MessagesAnswerText>(0);
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| s.open_answer_edit("a1", "a1", cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.open_answer_edit("a2", "a2", cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.set_answer_draft("more, typed".into(), cx));
        drop(held);
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.editing_answer(), Some("a2"));
            assert_eq!(s.answer_draft(), Some("more, typed"));
        });
    }

    /// A save that lands after more was typed leaves the field open on the
    /// words saved; opened again, the chat still compares the field with
    /// those, so putting the first words back is a change to save.
    #[gpui_kit::test]
    fn a_reopened_edit_compares_with_the_words_last_saved(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(branchable(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
            ],
        ));
        daemon.returns::<methods::MessagesAnswerText>(conduit_protocol::AnswerText {
            text: Some("hello".into()),
        });
        daemon.returns::<methods::MessagesEditAnswer>(branchable(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello there"),
            ],
        ));
        let held = daemon.hold::<methods::MessagesEditAnswer>();
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| s.open_answer_edit("a1", "a1", cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.set_answer_draft("hello there".into(), cx);
            s.save_answer_field("hello there", false, cx);
        });
        cx.run_until_parked();
        // More is typed while the save is out.
        store.update(cx, |s, cx| s.set_answer_draft("hello again".into(), cx));
        held.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert_eq!(s.editing_answer(), Some("a1")));
        drop(store);

        let (again, _) = open(&daemon, "c1", cx);
        again.update(cx, |s, cx| {
            s.set_answer_draft("hello".into(), cx);
            s.save_answer_field("hello", false, cx);
        });
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::MessagesEditAnswer>().len(),
            2,
            "the first words put back are a change from the saved ones"
        );
    }

    /// Save keeps the first line's indentation (an answer that opens with
    /// an indented code block keeps it), dropping only blank lines around.
    #[gpui_kit::test]
    fn a_saved_answer_keeps_its_first_lines_indentation(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(branchable(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "    let x = 1;"),
            ],
        ));
        daemon.returns::<methods::MessagesAnswerText>(conduit_protocol::AnswerText {
            text: Some("    let x = 1;".into()),
        });
        daemon.returns::<methods::MessagesEditAnswer>(branchable(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "    let x = 2;"),
            ],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| s.open_answer_edit("a1", "a1", cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.save_answer_field("\n    let x = 2;\n\n", false, cx)
        });
        cx.run_until_parked();
        let saved = daemon.calls::<methods::MessagesEditAnswer>();
        assert_eq!(saved.len(), 1);
        assert_eq!(saved[0]["text"], "    let x = 2;");
    }

    /// One message is edited at a time, among those shown: an edit left on
    /// a branch no longer shown does not keep the others from being edited.
    #[gpui_kit::test]
    fn an_edit_left_on_another_branch_does_not_block_the_messages_shown(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(branchable(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
                message("u2", "user", "and?"),
            ],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| s.set_question_edit("u1", "hi there".into(), cx));
        store.read_with(cx, |s, _| {
            assert!(s.edits_another_question("u2"));
            assert!(!s.edits_another_question("u1"));
        });
        store.update(cx, |s, cx| s.set_question_edit("u9", "gone".into(), cx));
        store.read_with(cx, |s, _| assert!(!s.edits_another_question("u2")));
        // Its words are kept aside while a message shown is edited, and
        // come back when Edit opens it again; ending an edit drops its own.
        store.update(cx, |s, cx| {
            s.set_question_edit("u2", "and then?".into(), cx)
        });
        store.read_with(cx, |s, _| {
            assert_eq!(s.kept_question_edit("u9"), Some("gone"));
            assert_eq!(s.kept_question_edit("u2"), Some("and then?"));
        });
        store.update(cx, |s, cx| s.end_question_edit("u2", cx));
        drop(store);
        let (again, _) = open(&daemon, "c1", cx);
        again.read_with(cx, |s, _| {
            assert_eq!(
                s.kept_question_edit("u9"),
                Some("gone"),
                "kept with the chat"
            );
            assert_eq!(s.kept_question_edit("u2"), None);
        });
    }

    #[gpui_kit::test]
    fn edit_opens_with_the_stored_words_and_saves_nothing_untouched(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let mut answer = message("a1", "assistant", "");
        answer.blocks = vec![text_block(r"It costs \$5, see [1](conduit-cite:1).")];
        daemon.returns::<methods::ChatsGet>(branchable(
            "c1",
            vec![message("u1", "user", "How much?"), answer],
        ));
        const STORED: &str = "It costs $5, see [1]. Keep <b>this</b>.";
        daemon.returns::<methods::MessagesAnswerText>(conduit_protocol::AnswerText {
            text: Some(STORED.into()),
        });
        let (store, _) = open(&daemon, "c1", cx);

        store.update(cx, |s, cx| s.open_answer_edit("a1", "a1", cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.editing_answer(), Some("a1"));
            assert_eq!(s.answer_draft(), Some(STORED));
        });
        assert_eq!(
            daemon.calls::<methods::MessagesAnswerText>(),
            vec![json!({"chatId": "c1", "messageId": "a1"})]
        );

        store.update(cx, |s, cx| s.save_answer_field(STORED, false, cx));
        cx.run_until_parked();
        assert!(daemon.calls::<methods::MessagesEditAnswer>().is_empty());
        store.read_with(cx, |s, _| assert!(s.editing_answer().is_none()));
    }

    /// Save goes to the version whose words filled the field, whichever
    /// version the row shows by then.
    #[gpui_kit::test]
    fn save_goes_to_the_version_the_field_was_opened_on(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let chat = branchable(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
            ],
        );
        daemon.returns::<methods::ChatsGet>(chat.clone());
        daemon.returns::<methods::MessagesEditAnswer>(chat);
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            s.begin_answer_edit("a1", "a1-older", "hello once".into(), cx);
            s.save_answer_field("hello twice", false, cx);
        });
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::MessagesEditAnswer>()[0]["messageId"],
            "a1-older"
        );
    }

    /// A save that landed with no chat to show (another account in charge)
    /// leaves the field as it is.
    #[gpui_kit::test]
    fn a_save_answered_with_no_chat_moves_no_field(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(branchable(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
            ],
        ));
        daemon.returns::<methods::MessagesEditAnswer>(ChatResult { chat: None });
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            s.begin_answer_edit("a1", "a1", "hello".into(), cx);
            s.save_answer_field("hello there", false, cx);
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert_eq!(s.editing_answer(), Some("a1")));
    }

    /// A store made under the last account writes no edit back once another
    /// is in charge.
    #[gpui_kit::test]
    fn no_edit_is_held_for_the_last_account_after_a_switch(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(branchable(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
            ],
        ));
        let (old, _) = open(&daemon, "c1", cx);
        old.update(cx, |s, cx| {
            s.begin_answer_edit("a1", "a1", "hello".into(), cx)
        });
        cx.update(forget_held_edits);
        old.update(cx, |s, cx| {
            s.set_answer_draft("hello from before".into(), cx)
        });

        let (new, _) = open(&daemon, "c1", cx);
        new.read_with(cx, |s, _| {
            assert!(s.editing_answer().is_none() && s.answer_draft().is_none());
        });
    }

    #[gpui_kit::test]
    fn a_second_message_pair_waits_for_the_first(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(branchable(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
            ],
        ));
        let held = daemon.hold::<methods::MessagesAddPair>();
        let (store, _) = open(&daemon, "c1", cx);

        for _ in 0..2 {
            store
                .update(cx, |s, cx| {
                    s.add_message_pair("Glaze or bisque first?".into(), "m".into(), cx)
                })
                .detach();
        }
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::MessagesAddPair>().len(), 1);
        held.release();
    }

    #[gpui_kit::test]
    fn an_answer_is_edited_only_where_the_chat_branches(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
            ],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            s.begin_answer_edit("a1", "a1", String::new(), cx)
        });
        store.read_with(cx, |s, _| {
            assert!(!s.item(s.rows()[1]).unwrap().editing);
        });
    }

    #[gpui_kit::test]
    fn a_message_pair_opens_its_empty_answer_for_editing(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(branchable(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
            ],
        ));
        let mut after = branchable(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
                message("u2", "user", "Glaze or bisque first?"),
                message("a2", "assistant", ""),
            ],
        );
        daemon.returns::<methods::MessagesAddPair>(conduit_protocol::MessagePairAdded {
            question_id: "u2".into(),
            answer_id: "a2".into(),
            chat: after.chat.take(),
        });
        let (store, _) = open(&daemon, "c1", cx);

        let added = store.update(cx, |s, cx| {
            s.add_message_pair("Glaze or bisque first?".into(), "m".into(), cx)
        });
        cx.run_until_parked();

        assert!(added.now_or_never().unwrap_or(false));
        assert_eq!(
            daemon.calls::<methods::MessagesAddPair>(),
            vec![json!({"chatId": "c1", "text": "Glaze or bisque first?", "model": "m"})]
        );
        store.read_with(cx, |s, _| {
            assert_eq!(s.editing_answer(), Some("a2"));
            assert!(s.item(s.rows()[3]).unwrap().editing);
        });
    }

    #[gpui_kit::test]
    fn a_chat_shared_by_another_user_is_read_only(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let mut shared = chat(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
            ],
        );
        if let Some(detail) = shared.chat.as_mut() {
            detail.read_only = true;
            detail.summary.read_only = true;
        }
        daemon.returns::<methods::ChatsGet>(shared);
        let (store, _) = open(&daemon, "c1", cx);
        store.read_with(cx, |s, _| {
            assert!(s.read_only());
            // No edit, regenerate or rating on a stored chat that isn't ours.
            assert!(!s.can_branch());
        });

        // The account's own chat branches as before.
        let own = FakeDaemon::new();
        own.returns::<methods::ChatsGet>(chat("c2", vec![message("u1", "user", "hi")]));
        let (store, _) = open(&own, "c2", cx);
        store.read_with(cx, |s, _| {
            assert!(!s.read_only());
            assert!(s.can_branch());
        });
    }

    #[gpui_kit::test]
    fn each_blocks_snapshot_replaces_the_overlay_and_skips_unknown_kinds(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![message("u1", "user", "hi"), message("a1", "assistant", "")],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            s.on_event(
                &blocks(
                    "c1",
                    "a1",
                    vec![text_block("Hel"), empty_block(MessageBlockKind::Unknown)],
                ),
                cx,
            );
            // Another chat's turn paints nothing here.
            s.on_event(&blocks("other", "x", vec![text_block("no")]), cx);
        });
        // The overlay takes the empty placeholder's place.
        assert_eq!(keys(&store, cx), vec!["u1", "a1"]);
        store.update(cx, |s, cx| {
            s.on_event(&blocks("c1", "a1", vec![text_block("Hello there")]), cx);
        });
        store.read_with(cx, |s, _| {
            assert_eq!(s.rows()[1], Row::Live);
            let item = s.item(Row::Live).unwrap();
            assert_eq!(item.blocks, vec![text_block("Hello there")]);
            assert!(item.streaming);
            assert!(s.is_streaming());
        });
    }

    #[gpui_kit::test]
    fn a_finished_overlay_settles_once_the_stored_copy_has_the_answer(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::ChatsGet>(Ok(chat("c1", vec![])));
        let (store, _) = open(&daemon, "c1", cx);
        let accepted = SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a1".into(),
        };
        store.update(cx, |s, cx| {
            s.started(PendingMessage::new("hi"), &accepted, false, cx)
        });
        assert_eq!(keys(&store, cx), vec!["pending", "a1"]);

        // Finished, but the stored copy is still the empty placeholder.
        daemon.once::<methods::ChatsGet>(Ok(chat(
            "c1",
            vec![message("u1", "user", "hi"), message("a1", "assistant", "")],
        )));
        store.update(cx, |s, cx| {
            s.on_event(&blocks("c1", "a1", vec![text_block("Hello")]), cx);
            s.on_event(
                &Event::TurnCompleted(TurnCompleted {
                    chat_id: "c1".into(),
                    message_id: "a1".into(),
                    text: "Hello".into(),
                    reasoning: None,
                    usage: None,
                }),
                cx,
            );
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.pending.is_none(), "the stored copy has the question");
            assert_eq!(s.rows(), &[Row::Stored(0), Row::Live]);
            assert!(!s.is_streaming());
        });

        // `chats.changed` after the sync: the stored answer takes over.
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "Hello"),
            ],
        ));
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::ChatsChanged(ChatsChanged {
                    chat_id: Some("c1".into()),
                }),
                cx,
            )
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.live.is_none());
            assert_eq!(s.rows(), &[Row::Stored(0), Row::Stored(1)]);
            assert_eq!(s.last_reply().as_deref(), Some("Hello"));
        });
        // Another chat's change does not refetch.
        let before = daemon.calls::<methods::ChatsGet>().len();
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::ChatsChanged(ChatsChanged {
                    chat_id: Some("c2".into()),
                }),
                cx,
            )
        });
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsGet>().len(), before);
    }

    #[gpui_kit::test]
    fn a_finished_answer_stays_whole_while_the_stored_copy_is_behind(cx: &mut TestAppContext) {
        let full = "The orbital speed is $v = \\sqrt{GM/r}$ for a circular orbit.\n\n$$T = 2\\pi$$";
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "math"),
                message("a1", "assistant", ""),
            ],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        let shown = |store: &Entity<ChatStore>, cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| {
                let row = *s.rows().last().unwrap();
                s.item(row).unwrap().blocks[0].markdown.clone().unwrap()
            })
        };
        store.update(cx, |s, cx| {
            s.on_event(&blocks("c1", "a1", vec![text_block(full)]), cx);
        });
        // The turn ends while the server still has the copy it saved
        // mid-stream: only the answer's opening words.
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "math"),
                ChatMessageDto {
                    blocks: vec![text_block("The orbital speed is $v = \\sqrt{GM/r}$")],
                    ..message("a1", "assistant", "The orbital speed is $v = \\sqrt{GM/r}$")
                },
            ],
        ));
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnCompleted(TurnCompleted {
                    chat_id: "c1".into(),
                    message_id: "a1".into(),
                    text: full.into(),
                    reasoning: None,
                    usage: None,
                }),
                cx,
            );
        });
        cx.run_until_parked();
        // No frame shows less than the answer: the overlay stays, finished.
        assert_eq!(shown(&store, cx), full);
        store.read_with(cx, |s, _| {
            assert_eq!(s.rows().last(), Some(&Row::Live));
            assert!(!s.item(Row::Live).unwrap().streaming);
        });
        let before = daemon.calls::<methods::ChatsGet>().len();

        // A moment later the stored copy has caught up and takes over.
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "math"),
                ChatMessageDto {
                    blocks: vec![text_block(full)],
                    ..message("a1", "assistant", full)
                },
            ],
        ));
        cx.executor().advance_clock(BEHIND_RETRY);
        cx.run_until_parked();
        assert!(
            daemon.calls::<methods::ChatsGet>().len() > before,
            "it asked again"
        );
        store.read_with(cx, |s, _| {
            assert!(s.live.is_none());
            assert_eq!(s.rows(), &[Row::Stored(0), Row::Stored(1)]);
        });
        assert_eq!(shown(&store, cx), full);
    }

    #[gpui_kit::test]
    fn a_stored_copy_that_stays_behind_wins_after_a_few_tries(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "Hel"),
            ],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            s.on_event(&blocks("c1", "a1", vec![text_block("Hello there")]), cx);
            s.on_event(
                &Event::TurnCompleted(TurnCompleted {
                    chat_id: "c1".into(),
                    message_id: "a1".into(),
                    text: "Hello there".into(),
                    reasoning: None,
                    usage: None,
                }),
                cx,
            );
        });
        for _ in 0..=BEHIND_TRIES {
            cx.executor().advance_clock(BEHIND_RETRY);
            cx.run_until_parked();
        }
        store.read_with(cx, |s, _| assert!(s.live.is_none(), "the stored copy won"));
    }

    #[gpui_kit::test]
    fn a_failed_turn_keeps_its_partial_answer_with_the_error(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "hi")]));
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnStarted(TurnStarted {
                    over: vec![],
                    companion_ids: vec![],
                    chat_id: "c1".into(),
                    message_id: "a1".into(),
                    model: "m".into(),
                }),
                cx,
            );
            s.on_event(
                &Event::TurnDelta(TurnDelta {
                    chat_id: "c1".into(),
                    message_id: "a1".into(),
                    text: "Partial".into(),
                    reasoning: None,
                    append: None,
                }),
                cx,
            );
            s.on_event(&blocks("c1", "a1", vec![text_block("Partial")]), cx);
            s.on_event(
                &Event::TurnFailed(TurnFailed {
                    chat_id: "c1".into(),
                    message_id: "a1".into(),
                    code: "server.error".into(),
                    args: BTreeMap::from([("detail".into(), "Model is overloaded".into())]),
                    partial_text: "Partial".into(),
                }),
                cx,
            );
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            // The stored copy has no answer: the overlay stays.
            assert_eq!(s.rows(), &[Row::Stored(0), Row::Live]);
            let item = s.item(Row::Live).unwrap();
            assert!(!item.streaming);
            let kinds: Vec<_> = item.blocks.iter().map(|b| b.kind).collect();
            assert_eq!(kinds, vec![MessageBlockKind::Text, MessageBlockKind::Error]);
            assert_eq!(item.blocks[1].error.as_deref(), Some("Model is overloaded"));
            assert_eq!(s.last_reply().as_deref(), Some("Partial"));
        });
    }

    /// The `AnswerFailed` errors `store` tells, as they come.
    fn told_failures(
        store: &Entity<ChatStore>,
        cx: &mut TestAppContext,
    ) -> Rc<RefCell<Vec<String>>> {
        let told: Rc<RefCell<Vec<String>>> = Rc::default();
        cx.update(|cx| {
            let told = told.clone();
            cx.subscribe(store, move |_, e: &ChatStoreEvent, _| {
                if let ChatStoreEvent::AnswerFailed { error } = e {
                    assert_eq!(error.kind, MessageBlockKind::Error);
                    told.borrow_mut()
                        .push(error.error.clone().unwrap_or_default());
                }
            })
            .detach();
        });
        told
    }

    fn page(content: &str) -> ArtifactDto {
        ArtifactDto {
            kind: conduit_protocol::ArtifactKindDto::Html,
            content: content.into(),
        }
    }

    fn with_artifacts(event: Event, artifacts: Vec<ArtifactDto>) -> Event {
        match event {
            Event::TurnBlocks(mut b) => {
                b.artifacts = artifacts;
                Event::TurnBlocks(b)
            }
            other => other,
        }
    }

    /// The side pane opens by itself once per artifact an answer completes
    /// while this window listens: an answer sent from here from its first,
    /// one heard of otherwise (a chat opened again mid-answer, a reconnect's
    /// replay) only from what it had then; never twice for one artifact.
    #[gpui_kit::test]
    fn each_artifact_an_answer_completes_is_told_once(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "hi")]));
        daemon.returns::<methods::TurnsSend>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u2".into(),
            assistant_message_id: "a2".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        let told: Rc<RefCell<Vec<String>>> = Rc::default();
        {
            let told = told.clone();
            cx.update(|cx| {
                cx.subscribe(&store, move |_, e: &ChatStoreEvent, _| {
                    if let ChatStoreEvent::ArtifactCompleted { message_id, .. } = e {
                        told.borrow_mut().push(message_id.clone());
                    }
                })
                .detach()
            });
        }
        let frame = |id: &str, n: usize| {
            let pages = (0..n).map(|i| page(&format!("<p>{i}</p>"))).collect();
            with_artifacts(blocks("c1", id, vec![text_block("Tide")]), pages)
        };
        // Heard mid-answer, two pages already written: nothing to tell
        // until a third completes.
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a1", &[]), cx);
            s.on_event(&frame("a1", 2), cx);
            s.on_event(&frame("a1", 2), cx);
        });
        assert!(told.borrow().is_empty(), "{:?}", told.borrow());
        store.update(cx, |s, cx| {
            s.on_event(&frame("a1", 3), cx);
            s.on_event(&frame("a1", 3), cx);
            // The replay a reconnect sends again: nothing new.
            s.on_event(&turn_started("a1", &[]), cx);
            s.on_event(&frame("a1", 3), cx);
        });
        assert_eq!(*told.borrow(), ["a1"]);
        // An answer sent from here: its very first page is news.
        store.update(cx, |s, cx| {
            let turn = TurnOptions::default().into_turn("again".into(), None, false);
            s.send(turn, PendingMessage::new("again"), cx).detach();
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a2", &[]), cx);
            s.on_event(&frame("a2", 1), cx);
            s.on_event(&frame("a2", 1), cx);
        });
        assert_eq!(*told.borrow(), ["a1", "a2"]);
    }

    /// What an answer has when this window hears it again is never news:
    /// a reconnect's catch-up, and a start heard again (a replay, before or
    /// after its first pages), of an answer sent from here or elsewhere,
    /// each take the pages it then has as the baseline; a later page is
    /// told as before.
    #[gpui_kit::test]
    fn an_answer_heard_again_starts_from_the_pages_it_has(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "hi")]));
        daemon.returns::<methods::TurnsSend>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u2".into(),
            assistant_message_id: "a2".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        let told: Rc<RefCell<Vec<String>>> = Rc::default();
        {
            let told = told.clone();
            cx.update(|cx| {
                cx.subscribe(&store, move |_, e: &ChatStoreEvent, _| {
                    if let ChatStoreEvent::ArtifactCompleted { message_id, .. } = e {
                        told.borrow_mut().push(message_id.clone());
                    }
                })
                .detach()
            });
        }
        let frame = |id: &str, n: usize| {
            let pages = (0..n).map(|i| page(&format!("<p>{i}</p>"))).collect();
            with_artifacts(blocks("c1", id, vec![text_block("Tide")]), pages)
        };
        // Heard starting elsewhere, then again (a replay) before its first
        // snapshot: the two pages that snapshot holds are not news.
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a1", &[]), cx);
            s.on_event(&turn_started("a1", &[]), cx);
            s.on_event(&frame("a1", 2), cx);
        });
        assert!(told.borrow().is_empty(), "{:?}", told.borrow());
        store.update(cx, |s, cx| s.on_event(&frame("a1", 3), cx));
        assert_eq!(*told.borrow(), ["a1"]);
        // Its start replayed after its pages: the replay's snapshot is the
        // baseline, though it holds one more.
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a1", &[]), cx);
            s.on_event(&frame("a1", 4), cx);
        });
        assert_eq!(*told.borrow(), ["a1"], "a replayed start's page was told");
        store.update(cx, |s, cx| s.on_event(&frame("a1", 5), cx));
        assert_eq!(*told.borrow(), ["a1", "a1"]);
        store.update(cx, |s, cx| s.on_event(&completed_turn("a1"), cx));
        cx.run_until_parked();

        // Sent from here: its first page is news. A page gained while the
        // window was disconnected comes with the catch-up, and is not.
        store.update(cx, |s, cx| {
            let turn = TurnOptions::default().into_turn("again".into(), None, false);
            s.send(turn, PendingMessage::new("again"), cx).detach();
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a2", &[]), cx);
            s.on_event(&frame("a2", 1), cx);
        });
        assert_eq!(*told.borrow(), ["a1", "a1", "a2"]);
        // Its start replayed (no reconnect): the replay's page is not news.
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a2", &[]), cx);
            s.on_event(&frame("a2", 2), cx);
        });
        assert_eq!(
            *told.borrow(),
            ["a1", "a1", "a2"],
            "a replayed start's page was told"
        );
        store.update(cx, |s, cx| s.on_reconnected(cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.on_event(&frame("a2", 3), cx));
        assert_eq!(
            *told.borrow(),
            ["a1", "a1", "a2"],
            "the catch-up's page was told"
        );
        store.update(cx, |s, cx| s.on_event(&frame("a2", 4), cx));
        assert_eq!(*told.borrow(), ["a1", "a1", "a2", "a2"]);
    }

    fn svg(content: &str) -> ArtifactDto {
        ArtifactDto {
            kind: conduit_protocol::ArtifactKindDto::Svg,
            content: content.into(),
        }
    }

    /// What "an artifact completed" means, case by case: an HTML page where
    /// an SVG picture stood is new though the count stays one; more CSS
    /// joining a page is not; a regenerate under the same id starts again;
    /// Continue Response goes on from the pages it has (and keeps them on
    /// screen meanwhile); a comparison's other answers count too, each
    /// told under the key its pages go by.
    #[gpui_kit::test]
    fn each_new_page_is_told_by_place_and_kind(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let with_page = || {
            let mut answer = message("a1", "assistant", "first");
            answer.artifacts = vec![page("<p>kept</p>")];
            chat("c1", vec![message("u1", "user", "hi"), answer])
        };
        type Told = Rc<RefCell<Vec<(String, String)>>>;
        let listen = |store: &Entity<ChatStore>, cx: &mut TestAppContext| -> Told {
            let told: Told = Rc::default();
            let into = told.clone();
            cx.update(|cx| {
                cx.subscribe(store, move |_, e: &ChatStoreEvent, _| {
                    if let ChatStoreEvent::ArtifactCompleted { message_id, key } = e {
                        into.borrow_mut().push((message_id.clone(), key.clone()));
                    }
                })
                .detach()
            });
            told
        };
        let frame = |id: &str, artifacts: Vec<ArtifactDto>| {
            with_artifacts(blocks("c1", id, vec![text_block("Tide")]), artifacts)
        };
        let ids = |told: &Told| {
            told.borrow()
                .iter()
                .map(|(id, _)| id.clone())
                .collect::<Vec<_>>()
        };

        // Heard mid-way with a picture: not news. Its first page is, though
        // the count is still one; a page growing CSS is not.
        daemon.returns::<methods::ChatsGet>(with_page());
        let (store, _) = open(&daemon, "c1", cx);
        let told = listen(&store, cx);
        store.update(cx, |s, cx| {
            s.on_event(&frame("a9", vec![svg("<svg/>")]), cx);
            s.on_event(&frame("a9", vec![page("<p>p</p>")]), cx);
            s.on_event(&frame("a9", vec![page("<style>p{}</style><p>p</p>")]), cx);
        });
        assert_eq!(ids(&told), ["a9"]);

        // Continue Response, in a chat with nothing else running: the
        // request goes out and the answer goes on from the page it has,
        // which stays listed; that page is not news, a new one is.
        daemon.returns::<methods::ChatsGet>(with_page());
        let (store, _) = open(&daemon, "c1", cx);
        let told = listen(&store, cx);
        daemon.returns::<methods::TurnsContinue>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a1".into(),
        });
        store.update(cx, |s, cx| s.continue_response("a1", cx));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::TurnsContinue>().len(), 1);
        store.read_with(cx, |s, _| {
            assert!(s.live.as_ref().is_some_and(|l| l.message_id == "a1"));
            assert!(
                s.artifacts()
                    .iter()
                    .any(|a| a.artifact.content == "<p>kept</p>"),
                "the page left the list while the answer went on"
            );
        });
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a1", &[]), cx);
            s.on_event(&frame("a1", vec![page("<p>kept</p>")]), cx);
        });
        assert!(ids(&told).is_empty(), "the page it already had was told");
        store.update(cx, |s, cx| {
            s.on_event(
                &frame("a1", vec![page("<p>kept</p>"), page("<p>more</p>")]),
                cx,
            );
            s.on_event(&completed_turn("a1"), cx);
        });
        assert_eq!(ids(&told), ["a1"]);
        cx.run_until_parked();

        // A regenerate under the same id (Direct, Hermes): its first page is
        // news, though the answer had one before.
        daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a1".into(),
        });
        store.update(cx, |s, cx| s.regenerate("a1", None, cx));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::TurnsRegenerate>().len(), 1);
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a1", &["b1"]), cx);
            s.on_event(&frame("a1", vec![]), cx);
            s.on_event(&frame("a1", vec![page("<p>again</p>")]), cx);
        });
        assert_eq!(ids(&told), ["a1", "a1"]);

        // The comparison's other answer: listed after the first, in its
        // column's order, and told under its own key.
        store.update(cx, |s, cx| {
            s.on_event(&frame("b1", vec![page("<p>column b</p>")]), cx);
        });
        assert_eq!(
            told.borrow().last().unwrap(),
            &("b1".to_string(), "b1".to_string())
        );
        let listed = store.read_with(cx, |s, _| {
            s.artifacts()
                .into_iter()
                .map(|a| (a.key, a.artifact.content))
                .collect::<Vec<_>>()
        });
        assert_eq!(
            listed[listed.len() - 2..],
            [
                ("a1".to_string(), "<p>again</p>".to_string()),
                ("b1".to_string(), "<p>column b</p>".to_string()),
            ]
        );
    }

    fn completed_turn(id: &str) -> Event {
        Event::TurnCompleted(TurnCompleted {
            chat_id: "c1".into(),
            message_id: id.into(),
            text: "Tide".into(),
            reasoning: None,
            usage: None,
        })
    }

    /// A regenerate's answer under a new id goes by the row it took over:
    /// Preview on its blocks finds the pages listed under that row's key,
    /// and its first page is told under it, even when the answer's events
    /// come before `turns.regenerate` replies.
    #[gpui_kit::test]
    fn a_regenerated_answer_goes_by_its_rows_key(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "first"),
            ],
        ));
        daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a2".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        let told: Rc<RefCell<Vec<(String, String)>>> = Rc::default();
        {
            let told = told.clone();
            cx.update(|cx| {
                cx.subscribe(&store, move |_, e: &ChatStoreEvent, _| {
                    if let ChatStoreEvent::ArtifactCompleted { message_id, key } = e {
                        told.borrow_mut().push((message_id.clone(), key.clone()));
                    }
                })
                .detach()
            });
        }
        store.update(cx, |s, cx| {
            s.regenerate("a1", None, cx);
            s.on_event(&turn_started("a2", &[]), cx);
            s.on_event(
                &with_artifacts(
                    blocks("c1", "a2", vec![text_block("Tide")]),
                    vec![page("<p>new</p>")],
                ),
                cx,
            );
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.artifact_key("a2"), "a1");
            assert_eq!(s.artifacts().last().map(|a| a.key.as_str()), Some("a1"));
        });
        assert_eq!(*told.borrow(), [("a2".to_string(), "a1".to_string())]);
    }

    /// A stored Compare Models answer lists each column's pages, in the
    /// columns' order, under the key each column's blocks go by.
    #[gpui_kit::test]
    fn a_comparison_lists_every_columns_pages(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let slot = |index: i64, ids: &[&str]| conduit_protocol::ComparisonSlotDto {
            index,
            answer_ids: ids.iter().map(|id| id.to_string()).collect(),
            model: Some("m".into()),
        };
        let mut answer = message("a1", "assistant", "first column");
        answer.artifacts = vec![page("<p>column a</p>")];
        answer.versions = vec![ChatMessageVersionDto {
            artifacts: vec![page("<p>column b</p>")],
            ..column_version("b1", 1, "m2")
        }];
        answer.comparison = vec![slot(0, &["a1"]), slot(1, &["b1"])];
        answer.sibling_ids = vec!["a1".into(), "b1".into()];
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "hi"), answer]));
        let (store, _) = open(&daemon, "c1", cx);
        let listed = store.read_with(cx, |s, _| {
            s.artifacts()
                .into_iter()
                .map(|a| (a.key, a.artifact.content))
                .collect::<Vec<_>>()
        });
        assert_eq!(
            listed,
            [
                ("a1".to_string(), "<p>column a</p>".to_string()),
                ("b1".to_string(), "<p>column b</p>".to_string()),
            ]
        );

        // Column b run again (made the chat's current answer first, as
        // Regenerate on a column does): column a's page stays listed
        // meanwhile, and the new answer's page takes column b's place.
        let mut current = message("b1", "assistant", "second column");
        current.artifacts = vec![page("<p>column b</p>")];
        current.versions = vec![ChatMessageVersionDto {
            artifacts: vec![page("<p>column a</p>")],
            ..column_version("a1", 0, "m")
        }];
        current.comparison = vec![slot(0, &["a1"]), slot(1, &["b1"])];
        current.sibling_ids = vec!["a1".into(), "b1".into()];
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "hi"), current]));
        let (store, _) = open(&daemon, "c1", cx);
        let told: Rc<RefCell<Vec<(String, String)>>> = Rc::default();
        {
            let told = told.clone();
            cx.update(|cx| {
                cx.subscribe(&store, move |_, e: &ChatStoreEvent, _| {
                    if let ChatStoreEvent::ArtifactCompleted { message_id, key } = e {
                        told.borrow_mut().push((message_id.clone(), key.clone()));
                    }
                })
                .detach()
            });
        }
        daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "b2".into(),
        });
        store.update(cx, |s, cx| s.regenerate("b1", None, cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("b2", &[]), cx);
            s.on_event(
                &with_artifacts(
                    blocks("c1", "b2", vec![text_block("Again")]),
                    vec![page("<p>column b again</p>")],
                ),
                cx,
            );
        });
        let listed = store.read_with(cx, |s, _| {
            s.artifacts()
                .into_iter()
                .map(|a| (a.key, a.artifact.content))
                .collect::<Vec<_>>()
        });
        // The new answer goes by the row's key, as its completion does.
        assert_eq!(
            listed,
            [
                ("a1".to_string(), "<p>column a</p>".to_string()),
                ("b1".to_string(), "<p>column b again</p>".to_string()),
            ]
        );
        assert_eq!(
            told.borrow().last().map(|(_, key)| key.as_str()),
            Some("b1")
        );
    }

    /// Words streaming into an answer leave its artifacts as they were: the
    /// list is read again only when they change.
    #[gpui_kit::test]
    fn words_alone_leave_the_artifacts_as_read(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "hi")]));
        let (store, _) = open(&daemon, "c1", cx);
        let one = || {
            with_artifacts(
                blocks("c1", "a1", vec![text_block("Tide")]),
                vec![page("<p>p</p>")],
            )
        };
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a1", &[]), cx);
            s.on_event(&one(), cx);
        });
        let before = store.read_with(cx, |s, _| s.artifacts_revision());
        store.update(cx, |s, cx| {
            s.on_event(
                &with_artifacts(
                    blocks("c1", "a1", vec![text_block("Tide turns")]),
                    vec![page("<p>p</p>")],
                ),
                cx,
            )
        });
        assert_eq!(store.read_with(cx, |s, _| s.artifacts_revision()), before);
        store.update(cx, |s, cx| {
            s.on_event(
                &with_artifacts(
                    blocks("c1", "a1", vec![text_block("Tide turns")]),
                    vec![page("<p>p</p>"), page("<p>q</p>")],
                ),
                cx,
            )
        });
        assert_ne!(store.read_with(cx, |s, _| s.artifacts_revision()), before);
    }

    /// The artifacts the side pane steps through: each answer's shown
    /// version, in the chat's order, then the answer being written.
    #[gpui_kit::test]
    fn the_artifacts_follow_the_versions_shown_and_the_live_answer(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let mut first = message("a1", "assistant", "first");
        first.artifacts = vec![page("<p>first</p>")];
        first.versions = vec![ChatMessageVersionDto {
            artifacts: vec![page("<p>older</p>"), page("<p>older 2</p>")],
            slot: None,
            ..column_version("a0", 0, "m")
        }];
        let mut plain = message("a2", "assistant", "no page");
        plain.artifacts = vec![];
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "hi"),
                first,
                message("u2", "user", "more"),
                plain,
                message("u3", "user", "and"),
            ],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        let contents = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| {
                s.artifacts()
                    .into_iter()
                    .map(|a| (a.key, a.artifact.content))
                    .collect::<Vec<_>>()
            })
        };
        assert_eq!(
            contents(cx),
            [("a1".to_string(), "<p>first</p>".to_string())]
        );
        // The row's arrows show its older version: the pane follows.
        store.update(cx, |s, cx| s.show_version("a1", 0, cx));
        assert_eq!(
            contents(cx),
            [
                ("a1".to_string(), "<p>older</p>".to_string()),
                ("a1".to_string(), "<p>older 2</p>".to_string()),
            ]
        );
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a3", &[]), cx);
            s.on_event(
                &with_artifacts(
                    blocks("c1", "a3", vec![text_block("New")]),
                    vec![page("<p>new</p>")],
                ),
                cx,
            );
        });
        assert_eq!(contents(cx).last().unwrap().1, "<p>new</p>");
        assert_eq!(contents(cx).len(), 3);
    }

    fn turn_started(id: &str, companions: &[&str]) -> Event {
        Event::TurnStarted(TurnStarted {
            over: vec![],
            companion_ids: companions.iter().map(|c| c.to_string()).collect(),
            chat_id: "c1".into(),
            message_id: id.into(),
            model: "m".into(),
        })
    }

    fn turn_failed(id: &str, detail: &str) -> Event {
        Event::TurnFailed(TurnFailed {
            chat_id: "c1".into(),
            message_id: id.into(),
            code: "server.error".into(),
            args: BTreeMap::from([("detail".into(), detail.into())]),
            partial_text: String::new(),
        })
    }

    mod answer_group;
    mod comparison_ends;
    mod queue_read;
    mod queued_comparison;
    mod told_failures;

    /// What Auto-Copy Response copies and Auto-Playback Response reads: an
    /// answer this chat waited for, told once as its turn completes, with
    /// the turn's own final text (the stored copy can still be behind).
    /// Never a turn that ended elsewhere and is replayed as the chat opens,
    /// a failure, or a second telling of the same answer.
    #[gpui_kit::test]
    fn an_answer_waited_for_is_told_finished_with_its_final_text(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u0", "user", "earlier"),
                message("a0", "assistant", "An older answer"),
                message("u1", "user", "hi"),
            ],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        let told: Rc<RefCell<Vec<(String, String)>>> = Rc::default();
        {
            let told = told.clone();
            cx.update(|cx| {
                cx.subscribe(&store, move |_, e: &ChatStoreEvent, _| {
                    if let ChatStoreEvent::AnswerFinished { message_id, text } = e {
                        told.borrow_mut().push((message_id.clone(), text.clone()));
                    }
                })
                .detach()
            });
        }
        let completed = |id: &str, text: &str| {
            Event::TurnCompleted(TurnCompleted {
                chat_id: "c1".into(),
                message_id: id.into(),
                text: text.into(),
                reasoning: None,
                usage: None,
            })
        };
        // A turn that ended before the chat opened, replayed: not this
        // chat's answer to act on.
        store.update(cx, |s, cx| {
            s.on_event(&blocks("c1", "a9", vec![text_block("Elsewhere")]), cx);
            s.on_event(&completed("a9", "Elsewhere"), cx);
        });
        cx.run_until_parked();
        assert!(told.borrow().is_empty(), "{:?}", told.borrow());
        // Its own answer: told once as it completes, with the final text.
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a1", &[]), cx);
            s.on_event(&blocks("c1", "a1", vec![text_block("Tide")]), cx);
            s.on_event(&completed("a1", "Tide at six"), cx);
            s.on_event(&completed("a1", "Tide at six"), cx);
        });
        cx.run_until_parked();
        assert_eq!(
            *told.borrow(),
            [("a1".to_string(), "Tide at six".to_string())]
        );
        // A failure is not a finished answer.
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a2", &[]), cx);
            s.on_event(&turn_failed("a2", "Synthetic model failure"), cx);
        });
        cx.run_until_parked();
        assert_eq!(told.borrow().len(), 1);
        // An answer resumed under its id is a run of its own, told again
        // with its new words.
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a1", &[]), cx);
            s.on_event(&completed("a1", "Tide at six, then calm"), cx);
        });
        cx.run_until_parked();
        assert_eq!(
            told.borrow().last().cloned(),
            Some(("a1".to_string(), "Tide at six, then calm".to_string()))
        );
        // A comparison this window sent: each answer is told as it
        // completes, the second too when the first failed.
        store.update(cx, |s, cx| {
            s.awaiting = true;
            s.on_event(&turn_started("a3", &["b3"]), cx);
            s.on_event(&turn_failed("a3", "Synthetic model failure"), cx);
            s.on_event(&completed("b3", "From the second model"), cx);
        });
        cx.run_until_parked();
        assert_eq!(
            told.borrow().last().cloned(),
            Some(("b3".to_string(), "From the second model".to_string()))
        );
        assert_eq!(told.borrow().len(), 3);
    }

    /// A chat opened while a comparison runs is told of each answer's
    /// start again, and of the answers that completed before it opened:
    /// those are not answers it waited for.
    #[gpui_kit::test]
    fn a_comparison_caught_up_on_tells_no_answer_finished(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "hi")]));
        let (store, _) = open(&daemon, "c1", cx);
        let told: Rc<RefCell<Vec<String>>> = Rc::default();
        {
            let told = told.clone();
            cx.update(|cx| {
                cx.subscribe(&store, move |_, e: &ChatStoreEvent, _| {
                    if let ChatStoreEvent::AnswerFinished { message_id, .. } = e {
                        told.borrow_mut().push(message_id.clone());
                    }
                })
                .detach()
            });
        }
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a1", &["b1"]), cx);
            s.on_event(
                &Event::TurnCompleted(TurnCompleted {
                    chat_id: "c1".into(),
                    message_id: "b1".into(),
                    text: "Finished before this window opened".into(),
                    reasoning: None,
                    usage: None,
                }),
                cx,
            );
        });
        cx.run_until_parked();
        assert!(told.borrow().is_empty(), "{:?}", told.borrow());
    }

    #[gpui_kit::test]
    fn finished_falls_back_when_completed_was_missed(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "hi")]));
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            s.on_event(&blocks("c1", "a1", vec![text_block("Done")]), cx);
            s.on_event(
                &Event::TurnFinished(TurnFinished {
                    chat_id: "c1".into(),
                    message_id: "a1".into(),
                    ok: true,
                    code: None,
                    queued: false,
                    held: false,
                }),
                cx,
            );
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.live.as_ref().unwrap().phase, LivePhase::Completed);
        });
    }

    #[gpui_kit::test]
    fn a_remap_moves_the_store_resubscribes_and_refetches(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat("x", vec![message("u1", "user", "hi")]));
        let (store, seen) = open(&daemon, "local:1", cx);
        store.update(cx, |s, cx| {
            s.remap("other", "y", cx);
            s.remap("local:1", "c42", cx);
        });
        cx.run_until_parked();
        assert_eq!(
            *seen.borrow(),
            vec![Some("local:1".to_string()), Some("c42".to_string())]
        );
        assert_eq!(
            daemon.calls::<methods::ChatsGet>(),
            vec![json!({"id": "local:1"}), json!({"id": "c42"})]
        );
        store.update(cx, |s, cx| {
            // Events now come under the new id.
            s.on_event(&blocks("c42", "a1", vec![text_block("ok")]), cx);
        });
        store.read_with(cx, |s, _| {
            assert_eq!(s.chat_id(), "c42");
            assert!(s.live.is_some());
        });
    }

    #[gpui_kit::test]
    fn a_reconnect_resubscribes_so_the_daemon_replays_the_turn(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let mut streaming = message("a1", "assistant", "Hal");
        streaming.streaming = true;
        daemon
            .returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "hi"), streaming]));
        let (store, seen) = open(&daemon, "c1", cx);
        // Opened mid-answer: the stored copy says it is streaming.
        assert!(store.read_with(cx, |s, _| s.is_streaming()));
        store.update(cx, |s, cx| s.on_reconnected(cx));
        cx.run_until_parked();
        assert_eq!(seen.borrow().len(), 2);
        assert_eq!(daemon.calls::<methods::ChatsGet>().len(), 2);
        // The replayed snapshot (`turn.delta` + `turn.blocks`) takes the
        // stored row's place.
        store.update(cx, |s, cx| {
            s.on_event(&blocks("c1", "a1", vec![text_block("Hallo, Welt")]), cx);
        });
        store.read_with(cx, |s, _| {
            assert_eq!(s.rows(), &[Row::Stored(0), Row::Live]);
            assert_eq!(
                s.item(Row::Live).unwrap().blocks,
                vec![text_block("Hallo, Welt")]
            );
        });
    }

    #[gpui_kit::test]
    fn send_shows_the_message_at_once_and_drops_it_on_refusal(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![]));
        daemon.once::<methods::TurnsSend>(Err(conduit_daemon::protocol::error(
            "server.error",
            "nope",
        )));
        let (store, _) = open(&daemon, "c1", cx);
        let events: Rc<RefCell<Vec<ChatStoreEvent>>> = Rc::default();
        cx.update(|cx| {
            let events = events.clone();
            cx.subscribe(&store, move |_, e: &ChatStoreEvent, _| {
                events.borrow_mut().push(e.clone())
            })
            .detach();
        });
        let task = store.update(cx, |s, cx| {
            let turn = TurnOptions::default().into_turn("hi".into(), None, false);
            let task = s.send(turn, PendingMessage::new("hi"), cx);
            // The question and, under it, the answer's waiting line; Stop
            // shows from the same frame.
            assert_eq!(s.rows(), &[Row::Pending, Row::Waiting]);
            assert!(s.is_streaming());
            let waiting = s.item(Row::Waiting).unwrap();
            assert!(waiting.streaming && waiting.last_answer && waiting.blocks.is_empty());
            task
        });
        cx.run_until_parked();
        assert!(matches!(task.now_or_never(), Some(Err(_))));
        assert_eq!(
            daemon.calls::<methods::TurnsSend>()[0]["chatId"],
            json!("c1")
        );
        store.read_with(cx, |s, _| {
            assert!(s.rows().is_empty());
            assert!(!s.is_streaming());
        });
        assert!(matches!(
            events.borrow()[0],
            ChatStoreEvent::Failed {
                action: ChatAction::Send,
                ..
            }
        ));

        daemon.returns::<methods::TurnsSend>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u9".into(),
            assistant_message_id: "a9".into(),
        });
        store.update(cx, |s, cx| {
            let turn = TurnOptions::default().into_turn("again".into(), None, false);
            s.send(turn, PendingMessage::new("again"), cx).detach();
        });
        cx.run_until_parked();
        // The turn's own overlay takes the waiting row's place.
        assert_eq!(keys(&store, cx), vec!["pending", "a9"]);
        assert!(store.read_with(cx, |s, _| s.is_streaming()));
    }

    #[gpui_kit::test]
    fn a_stop_pressed_before_the_turn_starts_goes_out_once_it_has(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![]));
        daemon.returns::<methods::TurnsStop>(StoppedResult { stopped: true });
        daemon.returns::<methods::TurnsSend>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u9".into(),
            assistant_message_id: "a9".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            let turn = TurnOptions::default().into_turn("hi".into(), None, false);
            s.send(turn, PendingMessage::new("hi"), cx).detach();
            // Stop, while `turns.send` is still on its way: nothing to stop
            // yet on the daemon.
            s.stop(cx);
        });
        assert!(daemon.calls::<methods::TurnsStop>().is_empty());
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::TurnsStop>(),
            vec![json!({"chatId": "c1"})]
        );
    }

    #[gpui_kit::test]
    fn a_stop_pressed_while_a_regenerate_starts_goes_out_once_it_has(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "q"),
                message("a1", "assistant", "old"),
            ],
        ));
        daemon.returns::<methods::TurnsStop>(StoppedResult { stopped: true });
        daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a2".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, _| s.set_switches(sample_switches()));
        let held = daemon.hold::<methods::TurnsRegenerate>();
        store.update(cx, |s, cx| {
            s.regenerate("a1", None, cx);
            assert!(s.is_streaming());
            s.stop(cx);
        });
        cx.run_until_parked();
        assert!(
            daemon.calls::<methods::TurnsStop>().is_empty(),
            "nothing to stop before the daemon takes the regenerate"
        );
        held.release();
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::TurnsStop>(),
            vec![json!({"chatId": "c1"})]
        );
        // It went with the composer's switches and tools, as a send does.
        assert_eq!(
            daemon.calls::<methods::TurnsRegenerate>(),
            vec![json!({
                "chatId": "c1",
                "messageId": "a1",
                "withoutReasoningEffort": false,
                "webSearch": true,
                "imageGeneration": false,
                "codeInterpreter": false,
                "toolIds": ["sample-tool"],
            })]
        );
    }

    /// A composer with web search and one tool on.
    fn sample_switches() -> ReadSwitches {
        Rc::new(|_| {
            Some(TurnSwitches {
                web_search: true,
                tool_ids: vec!["sample-tool".into()],
                ..TurnSwitches::default()
            })
        })
    }

    #[gpui_kit::test]
    fn an_edit_hides_the_old_branch_until_the_new_one_is_stored(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "first"),
                message("a1", "assistant", "one"),
                message("u2", "user", "second"),
                message("a2", "assistant", "two"),
            ],
        ));
        daemon.returns::<methods::TurnsEdit>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u3".into(),
            assistant_message_id: "a3".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, _| s.set_switches(sample_switches()));
        store.update(cx, |s, cx| s.edit("u2", "second, better".into(), cx));
        assert_eq!(keys(&store, cx), vec!["u1", "a1", "pending", "waiting"]);
        cx.run_until_parked();
        assert_eq!(keys(&store, cx), vec!["u1", "a1", "pending", "a3"]);
        // It goes with the composer's switches and tools, as a send does.
        assert_eq!(
            daemon.calls::<methods::TurnsEdit>(),
            vec![json!({
                "chatId": "c1",
                "messageId": "u2",
                "text": "second, better",
                "webSearch": true,
                "imageGeneration": false,
                "codeInterpreter": false,
                "toolIds": ["sample-tool"],
            })]
        );
    }

    /// Continue Response: the answer keeps its row and its words, not
    /// dimmed and with no new version, and goes on under its own id.
    #[gpui_kit::test]
    fn a_continued_answer_keeps_its_row_and_words_while_it_goes_on(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "How long should the glaze dry?"),
                ChatMessageDto {
                    blocks: vec![text_block("A day.")],
                    ..message("a1", "assistant", "A day.")
                },
            ],
        ));
        daemon.returns::<methods::TurnsContinue>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: String::new(),
            assistant_message_id: "a1".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| s.continue_response("a1", cx));
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::TurnsContinue>(),
            vec![json!({"chatId": "c1", "messageId": "a1"})]
        );
        assert_eq!(keys(&store, cx), vec!["u1", "a1"]);
        store.read_with(cx, |s, _| {
            let item = s.item(Row::Live).unwrap();
            assert!(item.streaming && !item.stale);
            assert_eq!(item.blocks, vec![text_block("A day.")]);
            assert_eq!(item.version, None, "no new version is made");
        });
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a1", &[]), cx);
            s.on_event(
                &blocks("c1", "a1", vec![text_block("A day. Then fire it.")]),
                cx,
            );
        });
        assert_eq!(keys(&store, cx), vec!["u1", "a1"]);
        store.read_with(cx, |s, _| {
            let item = s.item(Row::Live).unwrap();
            assert_eq!(item.blocks, vec![text_block("A day. Then fire it.")]);
        });
    }

    /// Continue Response is offered as the daemon carries it out: on the
    /// stored current answer that ends the chat. Not on a version shown
    /// while its switch is on its way, nor under a question with no reply;
    /// again once the chosen sibling is the stored current answer.
    #[gpui_kit::test]
    fn continue_response_is_offered_on_the_stored_answer_that_ends_the_chat(
        cx: &mut TestAppContext,
    ) {
        let version = |id: &str, text: &str| ChatMessageVersionDto {
            artifacts: vec![],
            slot: None,
            merged: None,
            streaming: false,
            error_code: None,
            id: id.into(),
            content: text.into(),
            timestamp_ms: 1,
            model: Some("m".into()),
            model_name: None,
            sources: vec![],
            usage: None,
            blocks: vec![text_block(text)],
        };
        let continuable = |store: &Entity<ChatStore>, id: &str, cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| {
                let row = s
                    .rows
                    .iter()
                    .copied()
                    .find(|r| matches!(r, Row::Stored(i) if s.messages()[*i].id == id))
                    .unwrap();
                s.item(row).unwrap().continuable
            })
        };
        let daemon = FakeDaemon::new();
        let mut answer = message("a1", "assistant", "A day.");
        answer.sibling_ids = vec!["a0".into(), "a1".into()];
        answer.versions = vec![version("a0", "Overnight.")];
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![message("u1", "user", "How long?"), answer],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        assert!(continuable(&store, "a1", cx));
        // The earlier sibling shown before `chats.setCurrent` has answered.
        store.update(cx, |s, cx| s.show_version("a1", 0, cx));
        assert!(!continuable(&store, "a1", cx));

        // The chosen sibling, now the stored current answer.
        let daemon = FakeDaemon::new();
        let mut chosen = message("a0", "assistant", "Overnight.");
        chosen.sibling_ids = vec!["a0".into(), "a1".into()];
        chosen.versions = vec![version("a1", "A day.")];
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![message("u1", "user", "How long?"), chosen],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        assert!(continuable(&store, "a0", cx));

        // A question with no reply ends the chat.
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "How long?"),
                message("a1", "assistant", "A day."),
                message("u2", "user", "And then?"),
            ],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        assert!(!continuable(&store, "a1", cx));
    }

    /// Another window's turn starting while this one's continuation is on
    /// its way takes a row of its own: the continued answer stays shown.
    #[gpui_kit::test]
    fn another_turn_leaves_a_pending_continuations_answer_shown(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "How long should the glaze dry?"),
                ChatMessageDto {
                    blocks: vec![text_block("A day.")],
                    ..message("a1", "assistant", "A day.")
                },
            ],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            s.continue_response("a1", cx);
            s.on_event(&turn_started("a9", &[]), cx);
            s.on_event(&blocks("c1", "a9", vec![text_block("Brush it on.")]), cx);
        });
        assert_eq!(keys(&store, cx), vec!["u1", "a1", "a9"]);
    }

    /// A continuation that ends with nothing added (stopped at once, or a
    /// model with nothing more to say) still settles into the stored row,
    /// with its actions back.
    #[gpui_kit::test]
    fn a_continuation_that_adds_nothing_settles_into_the_stored_row(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let answer = ChatMessageDto {
            blocks: vec![text_block("A day.")],
            ..message("a1", "assistant", "A day.")
        };
        let stored = chat(
            "c1",
            vec![message("u1", "user", "How long?"), answer.clone()],
        );
        daemon.returns::<methods::ChatsGet>(stored.clone());
        daemon.returns::<methods::TurnsContinue>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: String::new(),
            assistant_message_id: "a1".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| s.continue_response("a1", cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a1", &[]), cx);
            s.on_event(
                &Event::TurnCompleted(TurnCompleted {
                    chat_id: "c1".into(),
                    message_id: "a1".into(),
                    text: "A day.".into(),
                    reasoning: None,
                    usage: None,
                }),
                cx,
            );
        });
        cx.run_until_parked();
        daemon.returns::<methods::ChatsGet>(stored);
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.live.is_none(), "the finished continuation settled");
            let row = *s.rows().last().unwrap();
            let item = s.item(row).unwrap();
            assert_eq!(item.key, "a1");
            assert!(item.stored && !item.streaming, "its actions are back");
        });
    }

    /// A Stop while `turns.continue` is still on its way goes out at once:
    /// the daemon drops a continuation still preparing, so its request
    /// never goes out.
    #[gpui_kit::test]
    fn a_stop_while_a_continuation_prepares_goes_out_at_once(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "How long?"),
                ChatMessageDto {
                    blocks: vec![text_block("A day.")],
                    ..message("a1", "assistant", "A day.")
                },
            ],
        ));
        daemon.returns::<methods::TurnsContinue>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: String::new(),
            assistant_message_id: "a1".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        let _reply = daemon.hold::<methods::TurnsContinue>();
        store.update(cx, |s, cx| s.continue_response("a1", cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.stop(cx));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::TurnsStop>().len(), 1);
    }

    /// A window that didn't ask for the continuation keeps the answer's
    /// version pager while it streams there too.
    #[gpui_kit::test]
    fn another_window_keeps_a_continued_answers_pager(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let mut answer = ChatMessageDto {
            blocks: vec![text_block("A day.")],
            ..message("a1", "assistant", "A day.")
        };
        answer.versions = vec![ChatMessageVersionDto {
            artifacts: vec![],
            slot: None,
            merged: None,
            streaming: false,
            error_code: None,
            id: "a0".into(),
            content: "Overnight.".into(),
            timestamp_ms: 1,
            model: Some("m".into()),
            model_name: None,
            sources: vec![],
            usage: None,
            blocks: vec![text_block("Overnight.")],
        }];
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![message("u1", "user", "How long?"), answer],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a1", &[]), cx);
            s.on_event(
                &blocks("c1", "a1", vec![text_block("A day. Then fire it.")]),
                cx,
            );
        });
        store.read_with(cx, |s, _| {
            let item = s.item(Row::Live).unwrap();
            assert_eq!(item.version, Some((2, 2)));
        });
    }

    /// `turns.continue`'s reply can come after the turn has ended and the
    /// stored copy has settled: it starts nothing again.
    #[gpui_kit::test]
    fn a_late_continue_reply_leaves_a_finished_answer_finished(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let answer = ChatMessageDto {
            blocks: vec![text_block("A day.")],
            ..message("a1", "assistant", "A day.")
        };
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![message("u1", "user", "How long?"), answer.clone()],
        ));
        daemon.returns::<methods::TurnsContinue>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: String::new(),
            assistant_message_id: "a1".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        let reply = daemon.hold::<methods::TurnsContinue>();
        store.update(cx, |s, cx| s.continue_response("a1", cx));
        cx.run_until_parked();
        let longer = ChatMessageDto {
            blocks: vec![text_block("A day. Then fire it.")],
            ..message("a1", "assistant", "A day. Then fire it.")
        };
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![message("u1", "user", "How long?"), longer],
        ));
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a1", &[]), cx);
            s.on_event(
                &Event::TurnCompleted(TurnCompleted {
                    chat_id: "c1".into(),
                    message_id: "a1".into(),
                    text: "A day. Then fire it.".into(),
                    reasoning: None,
                    usage: None,
                }),
                cx,
            );
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.live.is_none()));
        reply.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.live.is_none(), "the late reply started nothing");
            assert!(!s.is_streaming());
        });
    }

    #[gpui_kit::test]
    fn a_regenerate_dims_the_old_answer_until_the_new_one_starts(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "q"),
                ChatMessageDto {
                    blocks: vec![text_block("old")],
                    ..message("a1", "assistant", "old")
                },
            ],
        ));
        daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a2".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| s.regenerate("a1", None, cx));
        cx.run_until_parked();
        // The old answer, marked stale, streaming; the pager it will have
        // (this answer and the one before) is known already.
        store.read_with(cx, |s, _| {
            let item = s.item(Row::Live).unwrap();
            assert!(item.stale && item.streaming);
            assert_eq!(item.blocks, vec![text_block("old")]);
            assert_eq!(item.version, Some((2, 2)));
        });
        // A first snapshot with nothing in it yet (an empty text) leaves the
        // old answer showing: its height is kept until there are words.
        store.update(cx, |s, cx| {
            s.on_event(&blocks("c1", "a2", vec![text_block("  ")]), cx);
        });
        store.read_with(cx, |s, _| {
            let item = s.item(Row::Live).unwrap();
            assert!(item.stale, "an empty snapshot is not the new answer yet");
            assert_eq!(item.blocks, vec![text_block("old")]);
        });
        // The first words of the new answer take its place.
        store.update(cx, |s, cx| {
            s.on_event(&blocks("c1", "a2", vec![text_block("new")]), cx);
        });
        store.read_with(cx, |s, _| {
            let item = s.item(Row::Live).unwrap();
            assert!(!item.stale);
            assert_eq!(item.blocks, vec![text_block("new")]);
            assert_eq!(item.version, Some((2, 2)), "the pager keeps its place");
        });
    }

    /// The pane lists what the rows show: while a regenerate's row still
    /// draws the answer it replaces, that answer's page stays listed; the
    /// new answer's pages take its place once the row draws the new one.
    #[gpui_kit::test]
    fn a_regenerate_keeps_the_old_pages_listed_while_the_row_shows_them(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "q"),
                ChatMessageDto {
                    blocks: vec![text_block("old")],
                    artifacts: vec![page("<p>old</p>")],
                    ..message("a1", "assistant", "old")
                },
            ],
        ));
        daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a2".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        let listed = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| {
                s.artifacts()
                    .into_iter()
                    .map(|a| (a.key, a.artifact.content))
                    .collect::<Vec<_>>()
            })
        };
        let old = vec![("a1".to_string(), "<p>old</p>".to_string())];
        store.update(cx, |s, cx| s.regenerate("a1", None, cx));
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| s.item(Row::Live).unwrap().stale));
        assert_eq!(listed(cx), old);
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a2", &[]), cx);
            s.on_event(&blocks("c1", "a2", vec![text_block("  ")]), cx);
        });
        assert_eq!(listed(cx), old, "the row still shows the old answer");
        store.update(cx, |s, cx| {
            s.on_event(
                &with_artifacts(
                    blocks("c1", "a2", vec![text_block("new")]),
                    vec![page("<p>new</p>")],
                ),
                cx,
            );
        });
        assert_eq!(listed(cx), [("a1".to_string(), "<p>new</p>".to_string())]);
    }

    #[test]
    fn only_what_draws_in_the_body_counts_as_the_answer_started() {
        let text = |md: &str| MessageBlockDto {
            markdown: Some(md.into()),
            ..empty_block(MessageBlockKind::Text)
        };
        assert!(!shows_anything(&[]));
        assert!(!shows_anything(&[text(" \n")]));
        assert!(shows_anything(&[text("Here")]));
        // Drawn under the answer, or nothing yet to say.
        assert!(!shows_anything(&[
            empty_block(MessageBlockKind::Sources),
            empty_block(MessageBlockKind::FollowUps),
            empty_block(MessageBlockKind::Status),
            empty_block(MessageBlockKind::Files),
            MessageBlockDto {
                files: Some(vec![ChatFileDto {
                    id: None,
                    name: "tides.html".into(),
                    image: false,
                    content_type: None,
                    data_url: None,
                    library_kind: None,
                    terminal: Some(conduit_protocol::ChatFileTerminalDto {
                        server_id: "box".into(),
                        path: "/srv/tides.html".into(),
                        page: None,
                    }),
                }]),
                ..empty_block(MessageBlockKind::Files)
            },
            text(""),
        ]));
        let status = MessageBlockDto {
            summary: Some("Searching the web".into()),
            ..empty_block(MessageBlockKind::Status)
        };
        assert!(shows_anything(&[status]));
        assert!(shows_anything(&[empty_block(MessageBlockKind::Reasoning)]));
    }

    #[gpui_kit::test]
    fn an_answer_row_carries_the_name_its_model_went_by(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        // A Hermes answer after a confirmed model switch: an agent id no
        // model on offer has, and the name the answer kept.
        let mut answer = message("a2", "assistant", "Basil and thyme.");
        answer.model = Some("hermes:agent:desktop:7f3a9c".into());
        answer.model_name = Some("Demo Model Large".into());
        let version = |id: &str, model: Option<&str>, name: Option<&str>| ChatMessageVersionDto {
            artifacts: vec![],
            slot: None,
            merged: None,
            streaming: false,
            error_code: None,
            id: id.into(),
            content: "Rosemary.".into(),
            timestamp_ms: 1,
            model: model.map(Into::into),
            model_name: name.map(Into::into),
            sources: vec![],
            usage: None,
            blocks: vec![text_block("Rosemary.")],
        };
        answer.versions = vec![
            version("a0", Some("demo-model"), Some("Demo Model")),
            version("a1", None, None),
        ];
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "q"), answer]));
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            let named = |s: &ChatStore| {
                let item = s.item(Row::Stored(1)).unwrap();
                (item.model, item.model_name)
            };
            assert_eq!(
                named(s),
                (
                    Some("hermes:agent:desktop:7f3a9c".into()),
                    Some("Demo Model Large".into())
                )
            );
            // A version with a model of its own goes by its own name...
            s.show_version("a2", 0, cx);
            assert_eq!(
                named(s),
                (Some("demo-model".into()), Some("Demo Model".into()))
            );
            // ...and one without, by the message's.
            s.show_version("a2", 1, cx);
            assert_eq!(
                named(s),
                (
                    Some("hermes:agent:desktop:7f3a9c".into()),
                    Some("Demo Model Large".into())
                )
            );
            // A question has no model name to show.
            assert_eq!(s.item(Row::Stored(0)).unwrap().model_name, None);
        });
    }

    /// An answer goes by the model it shows: one whose arrows show a
    /// version another model wrote is compared as that model, for itself
    /// and for its neighbours. And the labels are worked out once per
    /// change of the rows, not once per row drawn.
    #[gpui_kit::test]
    fn speaker_labels_follow_the_shown_versions_and_are_worked_out_once(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let by = |id: &str, model: &str| ChatMessageDto {
            model: Some(model.into()),
            ..message(id, "assistant", "An answer.")
        };
        let mut first = by("a1", "pebble");
        first.versions = vec![ChatMessageVersionDto {
            slot: None,
            ..column_version("a0", 0, "granite")
        }];
        let mut messages = vec![message("u1", "user", "hi"), first];
        for i in 2..40 {
            messages.push(message(&format!("u{i}"), "user", "more"));
            messages.push(by(&format!("a{i}"), "granite"));
        }
        daemon.returns::<methods::ChatsGet>(chat("c1", messages));
        let (store, _) = open(&daemon, "c1", cx);
        let named = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| {
                (1..40)
                    .filter(|i| s.names_speaker(&format!("a{i}")))
                    .collect::<Vec<_>>()
            })
        };
        // As stored: Pebble, then Granite.
        assert_eq!(named(cx), vec![1, 2]);
        let scans = store.read_with(cx, |s, _| s.speaker_scans());
        assert_eq!(named(cx), vec![1, 2]);
        assert_eq!(
            store.read_with(cx, |s, _| s.speaker_scans()),
            scans,
            "worked out again with nothing changed"
        );
        // Its arrows show Granite's version: one model answers.
        store.update(cx, |s, cx| s.show_version("a1", 0, cx));
        assert_eq!(named(cx), Vec::<usize>::new());
    }

    /// A regenerate written by another model under a new id is labelled
    /// by that id while it streams (its row asks by its own id).
    #[gpui_kit::test]
    fn a_regenerate_under_a_new_id_by_another_model_is_labelled_as_it_streams(
        cx: &mut TestAppContext,
    ) {
        let daemon = FakeDaemon::new();
        let by = |id: &str, model: &str| ChatMessageDto {
            model: Some(model.into()),
            ..message(id, "assistant", "An answer.")
        };
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u0", "user", "hi"),
                by("a0", "pebble"),
                message("u1", "user", "more"),
                by("a1", "pebble"),
            ],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            s.live = Some(LiveTurn {
                replaces: Some("a1".into()),
                model: Some("granite".into()),
                ..LiveTurn::new("a2")
            });
            s.rebuild(cx);
        });
        store.read_with(cx, |s, _| {
            assert!(s.names_speaker("a2"), "the regenerate is not labelled");
            assert!(s.names_speaker("a0"));
        });
    }

    #[test]
    fn answers_name_their_model_only_once_a_second_model_has_answered() {
        // One model: no answer is named (the header says which).
        assert_eq!(
            speakers_named(&[Some("a"), Some("a"), None]),
            vec![false; 3]
        );
        assert!(speakers_named(&[]).is_empty());
        // Two: the first, and each change of model, so the two never read
        // as one speaker; an unknown model is neither named nor a change.
        assert_eq!(
            speakers_named(&[Some("a"), Some("a"), Some("b"), None, Some("b"), Some("a")]),
            vec![true, false, true, false, false, true]
        );
    }

    #[gpui_kit::test]
    fn sending_ends_the_last_answer_so_its_suggestions_go_at_once(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "q"),
                message("a1", "assistant", "answer"),
            ],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        store.read_with(cx, |s, _| {
            assert!(s.item(Row::Stored(1)).unwrap().last_answer);
        });
        store.update(cx, |s, cx| {
            let turn = TurnOptions::default().into_turn("next".into(), None, false);
            s.send(turn, PendingMessage::new("next"), cx).detach();
        });
        store.read_with(cx, |s, _| {
            assert!(s.rows().contains(&Row::Pending));
            assert!(!s.item(Row::Stored(1)).unwrap().last_answer);
        });
    }

    #[gpui_kit::test]
    fn regenerate_takes_over_the_old_answer_until_it_settles(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "q"),
                message("a1", "assistant", "old"),
            ],
        ));
        daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a2".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| s.regenerate("a1", None, cx));
        store.read_with(cx, |s, _| {
            assert_eq!(s.rows(), &[Row::Stored(0), Row::Live]);
            assert!(s.is_streaming() && !s.can_branch());
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.on_event(&blocks("c1", "a2", vec![text_block("new")]), cx);
            // A second regenerate while streaming is refused.
            s.regenerate("a1", None, cx);
        });
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::TurnsRegenerate>().len(), 1);
        // The new answer keeps the old one's row key: one row throughout.
        assert_eq!(keys(&store, cx), vec!["u1", "a1"]);

        // Stored: the new answer carries the old one as a version.
        let mut answer = message("a2", "assistant", "new");
        answer.versions = vec![ChatMessageVersionDto {
            artifacts: vec![],
            slot: None,
            merged: None,
            streaming: false,
            error_code: None,
            id: "a1".into(),
            content: "old".into(),
            timestamp_ms: 1,
            model: Some("m".into()),
            model_name: None,
            sources: vec![],
            usage: None,
            blocks: vec![text_block("old")],
        }];
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "q"), answer]));
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnCompleted(TurnCompleted {
                    chat_id: "c1".into(),
                    message_id: "a2".into(),
                    text: "new".into(),
                    reasoning: None,
                    usage: None,
                }),
                cx,
            )
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            assert!(s.live.is_none());
            let item = s.item(s.rows()[1]).unwrap();
            assert_eq!(item.version, Some((2, 2)));
            assert_eq!(item.text, "new");
            let step = s.step_version("a2", -1, cx);
            assert_eq!(
                step,
                Some(VersionStep {
                    index: 1,
                    total: 2,
                    branch: false
                })
            );
            let item = s.item(s.rows()[1]).unwrap();
            assert_eq!(item.version, Some((1, 2)));
            assert_eq!(item.blocks, vec![text_block("old")]);
            // No thumb on an older version.
            assert_eq!(item.rating, None);
            assert_eq!(s.step_version("a2", -1, cx), None, "already the first");
            assert_eq!(s.item(s.rows()[1]).unwrap().version, Some((1, 2)));
        });
        assert_eq!(keys(&store, cx), vec!["u1", "a1"], "settled, the same row");
    }

    /// A regenerate whose first events come before `turns.regenerate`
    /// replies, then a copy saved mid-regenerate that lists the old answer
    /// on its own (ahead of the question): the transcript keeps one row for
    /// the answer, in its place, from the first event to the stored copy.
    #[gpui_kit::test]
    fn a_regenerate_stays_one_row_in_place_whatever_order_things_arrive(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let old = ChatMessageDto {
            blocks: vec![text_block("old")],
            ..message("a1", "assistant", "old")
        };
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![message("u1", "user", "q"), old.clone()],
        ));
        daemon.returns::<methods::TurnsRegenerate>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u1".into(),
            assistant_message_id: "a2".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        let seen = std::rc::Rc::new(RefCell::new(vec![]));
        let _watch = cx.update({
            let seen = seen.clone();
            |cx| {
                cx.observe(&store, move |s, cx| {
                    let s = s.read(cx);
                    let keys: Vec<String> = s.rows().iter().map(|r| s.row_key(*r)).collect();
                    seen.borrow_mut().push(keys);
                })
            }
        });
        store.update(cx, |s, cx| {
            s.regenerate("a1", None, cx);
            // The turn's first events, before the reply is read.
            s.on_event(
                &Event::TurnStarted(TurnStarted {
                    over: vec![],
                    companion_ids: vec![],
                    chat_id: "c1".into(),
                    message_id: "a2".into(),
                    model: "m".into(),
                }),
                cx,
            );
            s.on_event(&blocks("c1", "a2", vec![text_block("new")]), cx);
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            let live = s.live.as_ref().unwrap();
            assert_eq!(live.message_id, "a2");
            assert_eq!(live.replaces.as_deref(), Some("a1"));
            assert_eq!(s.item(Row::Live).unwrap().key, "a2", "actions use the id");
        });
        // Done; the copy saved mid-regenerate has the old answer on its own
        // ahead of the question, emptied, and the new one carrying it.
        let mut new = ChatMessageDto {
            blocks: vec![text_block("new")],
            ..message("a2", "assistant", "new")
        };
        new.versions = vec![ChatMessageVersionDto {
            artifacts: vec![],
            slot: None,
            merged: None,
            streaming: false,
            error_code: None,
            id: "a1".into(),
            content: "old".into(),
            timestamp_ms: 1,
            model: Some("m".into()),
            model_name: None,
            sources: vec![],
            usage: None,
            blocks: vec![text_block("old")],
        }];
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("a1", "assistant", ""),
                message("u1", "user", "q"),
                new.clone(),
            ],
        ));
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnCompleted(TurnCompleted {
                    chat_id: "c1".into(),
                    message_id: "a2".into(),
                    text: "new".into(),
                    reasoning: None,
                    usage: None,
                }),
                cx,
            )
        });
        cx.run_until_parked();
        // Then the copy as it settles: the old answer gone from the list.
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "q"), new]));
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.live.is_none()));
        let seen = seen.borrow();
        assert!(seen.len() > 3, "{seen:?}");
        for keys in seen.iter() {
            assert_eq!(keys, &vec!["u1".to_string(), "a1".to_string()], "{seen:?}");
        }
    }

    #[gpui_kit::test]
    fn a_rating_shows_at_once_and_rolls_back_when_refused(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::ChatsGet>(Ok(chat(
            "c1",
            vec![message("u1", "user", "q"), message("a1", "assistant", "a")],
        )));
        // The chat as the server holds it once the first thumb is saved.
        let mut rated = message("a1", "assistant", "a");
        rated.rating = Some(1);
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "q"), rated]));
        daemon.once::<methods::TurnsRate>(Ok(RatedResult { rated: true }));
        daemon.once::<methods::TurnsRate>(Err(conduit_daemon::protocol::error(
            "transport.disconnected",
            "dropped",
        )));
        let (store, _) = open(&daemon, "c1", cx);
        let rating = |store: &Entity<ChatStore>, cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| s.item(Row::Stored(1)).unwrap().rating)
        };
        store.update(cx, |s, cx| s.rate("a1", 1, None, cx));
        assert_eq!(rating(&store, cx), Some(1));
        cx.run_until_parked();
        assert_eq!(rating(&store, cx), Some(1));
        store.update(cx, |s, cx| s.rate("a1", -1, None, cx));
        assert_eq!(rating(&store, cx), Some(-1), "optimistic");
        cx.run_until_parked();
        assert_eq!(rating(&store, cx), Some(1), "rolled back to the last one");
        assert_eq!(
            daemon.calls::<methods::TurnsRate>()[1],
            json!({"chatId": "c1", "messageId": "a1", "rating": -1})
        );
    }

    /// A refused thumb goes back even when another answer was rated while
    /// it was on its way: each answer's save is its own.
    #[gpui_kit::test]
    fn a_refused_thumb_goes_back_whatever_was_rated_meanwhile(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "q"),
                message("a1", "assistant", "a"),
                message("u2", "user", "q2"),
                message("a2", "assistant", "b"),
            ],
        ));
        let held = daemon.hold::<methods::TurnsRate>();
        daemon.once::<methods::TurnsRate>(Err(conduit_daemon::protocol::error(
            "server.error",
            "refused",
        )));
        daemon.once::<methods::TurnsRate>(Ok(RatedResult { rated: true }));
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            s.rate("a1", 1, None, cx);
            s.rate("a2", -1, None, cx);
        });
        cx.run_until_parked();
        held.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.rating_of("a1"), None, "the refused thumb stayed");
            assert_eq!(s.rating_of("a2"), Some(-1));
        });
    }

    /// Remove Rating shows the answer unrated at once; refused, the thumb
    /// comes back. Taken off, the stored copy's thumb no longer shows.
    #[gpui_kit::test]
    fn a_removed_rating_goes_at_once_and_comes_back_when_refused(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let mut rated = message("a1", "assistant", "a");
        rated.rating = Some(1);
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "q"), rated]));
        daemon.once::<methods::TurnsUnrate>(Err(conduit_daemon::protocol::error(
            "server.error",
            "refused",
        )));
        daemon.once::<methods::TurnsUnrate>(Ok(RatedResult { rated: false }));
        let (store, _) = open(&daemon, "c1", cx);
        let rating = |store: &Entity<ChatStore>, cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| s.item(Row::Stored(1)).unwrap().rating)
        };
        assert_eq!(rating(&store, cx), Some(1));
        store.update(cx, |s, cx| s.unrate("a1", cx));
        assert_eq!(rating(&store, cx), None, "optimistic");
        cx.run_until_parked();
        assert_eq!(rating(&store, cx), Some(1), "put back");
        store.update(cx, |s, cx| s.unrate("a1", cx));
        cx.run_until_parked();
        assert_eq!(rating(&store, cx), None);
        assert_eq!(store.read_with(cx, |s, _| s.rating_of("a1")), None);
        assert_eq!(
            daemon.calls::<methods::TurnsUnrate>()[1],
            json!({"chatId": "c1", "messageId": "a1"})
        );
    }

    /// Every rating change of one answer is sent at once, in the order it
    /// was made (the daemon runs them in that order), and the answer shows
    /// the last one: a removal after a thumb, a thumb after a removal.
    #[gpui_kit::test]
    fn rating_changes_go_out_in_the_order_made(cx: &mut TestAppContext) {
        for remove_first in [false, true] {
            let daemon = FakeDaemon::new();
            let mut answer = message("a1", "assistant", "a");
            answer.rating = remove_first.then_some(1);
            daemon
                .returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "q"), answer]));
            let held_rate = daemon.hold::<methods::TurnsRate>();
            let held_unrate = daemon.hold::<methods::TurnsUnrate>();
            daemon.returns::<methods::TurnsRate>(RatedResult { rated: true });
            daemon.returns::<methods::TurnsUnrate>(RatedResult { rated: false });
            let (store, _) = open(&daemon, "c1", cx);
            store.update(cx, |s, cx| {
                if remove_first {
                    s.unrate("a1", cx);
                    s.rate("a1", -1, None, cx);
                } else {
                    s.rate("a1", 1, None, cx);
                    s.unrate("a1", cx);
                }
            });
            let sent: Vec<_> = daemon
                .log()
                .into_iter()
                .filter(|m| m.starts_with("turns."))
                .collect();
            let expected = if remove_first {
                ["turns.unrate", "turns.rate"]
            } else {
                ["turns.rate", "turns.unrate"]
            };
            assert_eq!(sent, expected, "remove_first: {remove_first}");
            held_rate.release();
            held_unrate.release();
            cx.run_until_parked();
            let last = if remove_first { Some(-1) } else { None };
            assert_eq!(store.read_with(cx, |s, _| s.rating_of("a1")), last);
        }
    }

    /// Two refused changes of one answer show the stored copy, never the
    /// other refused one.
    #[gpui_kit::test]
    fn two_refused_ratings_show_the_stored_one(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![message("u1", "user", "q"), message("a1", "assistant", "a")],
        ));
        let refused = || Err(conduit_daemon::protocol::error("server.error", "refused"));
        daemon.once::<methods::TurnsRate>(refused());
        daemon.once::<methods::TurnsRate>(refused());
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            s.rate("a1", 1, None, cx);
            s.rate("a1", -1, None, cx);
        });
        cx.run_until_parked();
        assert_eq!(store.read_with(cx, |s, _| s.rating_of("a1")), None);
    }

    /// Regenerating one answer of a comparison keeps the other answers in
    /// their columns, before its first words and as they come.
    #[gpui_kit::test]
    fn a_regenerating_column_keeps_the_others_shown(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let mut answer = message("a0", "assistant", "a0 text");
        answer.blocks = vec![MessageBlockDto {
            markdown: Some("a0 text".into()),
            ..empty_block(MessageBlockKind::Text)
        }];
        answer.comparison = vec![
            conduit_protocol::ComparisonSlotDto {
                index: 0,
                answer_ids: vec!["a0".into()],
                model: Some("m".into()),
            },
            conduit_protocol::ComparisonSlotDto {
                index: 1,
                answer_ids: vec!["b0".into()],
                model: Some("n".into()),
            },
        ];
        answer.sibling_ids = vec!["a0".into(), "b0".into()];
        answer.versions = vec![column_version("b0", 1, "n")];
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "q"), answer]));
        let _held = daemon.hold::<methods::TurnsRegenerate>();
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| s.regenerate("a0", None, cx));
        let shown = |store: &Entity<ChatStore>, cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| {
                s.item(Row::Live)
                    .map(|i| {
                        i.columns
                            .iter()
                            .map(|c| c.answer_id.clone())
                            .collect::<Vec<_>>()
                    })
                    .unwrap_or_default()
            })
        };
        let before = shown(&store, cx);
        assert!(
            before.contains(&"b0".to_string()),
            "before its words: {before:?}"
        );
        store.update(cx, |s, cx| {
            s.on_event(&turn_started("a0", &[]), cx);
            s.on_event(
                &Event::TurnDelta(TurnDelta {
                    chat_id: "c1".into(),
                    message_id: "a0".into(),
                    text: "New words".into(),
                    reasoning: None,
                    append: None,
                }),
                cx,
            );
            // Its first visible block: the row is the new answer now, no
            // longer the old one waiting to be replaced.
            s.on_event(
                &Event::TurnBlocks(TurnBlocks {
                    artifacts: vec![],
                    chat_id: "c1".into(),
                    message_id: "a0".into(),
                    blocks: vec![MessageBlockDto {
                        markdown: Some("New words".into()),
                        ..empty_block(MessageBlockKind::Text)
                    }],
                    tasks: None,
                    change: None,
                }),
                cx,
            );
        });
        let during = shown(&store, cx);
        assert!(
            during.contains(&"b0".to_string()),
            "as it streams: {during:?}"
        );
        let regenerated = store.read_with(cx, |s, _| {
            s.item(Row::Live).and_then(|i| {
                i.columns.iter().find(|c| c.answer_id == "a0").map(|c| {
                    c.blocks
                        .iter()
                        .filter_map(|b| b.markdown.clone())
                        .collect::<Vec<_>>()
                })
            })
        });
        assert_eq!(regenerated, Some(vec!["New words".to_string()]));
    }

    /// A change made while an earlier one of the same answer is still on
    /// its way is sent at once (the daemon runs one chat's changes in the
    /// order they arrive): opening another chat, which releases this store,
    /// or another account taking charge never loses it.
    #[gpui_kit::test]
    fn a_change_made_behind_another_is_never_lost(cx: &mut TestAppContext) {
        for switch_account in [false, true] {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::ChatsGet>(chat(
                "c1",
                vec![message("u1", "user", "q"), message("a1", "assistant", "a")],
            ));
            let held = daemon.hold::<methods::TurnsRate>();
            daemon.returns::<methods::TurnsRate>(RatedResult { rated: true });
            daemon.returns::<methods::TurnsUnrate>(RatedResult { rated: false });
            let (store, _) = open(&daemon, "c1", cx);
            store.update(cx, |s, cx| {
                s.rate("a1", 1, None, cx);
                s.unrate("a1", cx);
            });
            // Another chat opened: this one's store goes.
            drop(store);
            if switch_account {
                cx.update(forget_held_edits);
            }
            cx.run_until_parked();
            held.release();
            cx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::TurnsUnrate>(),
                vec![json!({"chatId": "c1", "messageId": "a1"})],
                "switch_account: {switch_account}"
            );
        }
    }

    /// A refused change shows what the stored copy holds, read again: a
    /// rating another window saved meanwhile, never this window's older one.
    #[gpui_kit::test]
    fn a_refused_change_shows_the_rating_the_chat_now_has(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::ChatsGet>(Ok(chat(
            "c1",
            vec![message("u1", "user", "q"), message("a1", "assistant", "a")],
        )));
        let mut elsewhere = message("a1", "assistant", "a");
        elsewhere.rating = Some(-1);
        daemon
            .returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "q"), elsewhere]));
        daemon.once::<methods::TurnsRate>(Ok(RatedResult { rated: true }));
        daemon.once::<methods::TurnsUnrate>(Err(conduit_daemon::protocol::error(
            "server.error",
            "refused",
        )));
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| s.rate("a1", 1, None, cx));
        cx.run_until_parked();
        // Another window changed it; this one fetched that.
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.unrate("a1", cx));
        cx.run_until_parked();
        assert_eq!(store.read_with(cx, |s, _| s.rating_of("a1")), Some(-1));
    }

    /// Stop This Response names its one answer; Stop names none.
    #[gpui_kit::test]
    fn stop_this_response_names_its_answer(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat("c1", vec![message("u1", "user", "q")]));
        daemon.returns::<methods::TurnsStop>(StoppedResult { stopped: true });
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| s.stop_answer("b1", cx));
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::TurnsStop>(),
            [json!({"chatId": "c1", "messageId": "b1"})]
        );
    }

    #[gpui_kit::test]
    fn older_messages_load_a_page_at_a_time(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let messages: Vec<_> = (0..250)
            .map(|i| {
                if i % 2 == 0 {
                    message(&format!("m{i}"), "user", "q")
                } else {
                    message(&format!("m{i}"), "assistant", "a")
                }
            })
            .collect();
        daemon.returns::<methods::ChatsGet>(chat("c1", messages));
        let (store, _) = open(&daemon, "c1", cx);
        store.read_with(cx, |s, _| {
            assert_eq!(s.rows().len(), PAGE);
            assert_eq!(s.hidden(), 150);
            assert_eq!(s.row_key(s.rows()[0]), "m150");
        });
        assert_eq!(store.update(cx, |s, cx| s.load_older(cx)), PAGE);
        assert_eq!(store.update(cx, |s, cx| s.load_older(cx)), 50);
        assert_eq!(store.update(cx, |s, cx| s.load_older(cx)), 0);
        store.read_with(cx, |s, _| assert_eq!(s.row_key(s.rows()[0]), "m0"));
    }

    #[gpui_kit::test]
    fn remote_load_older_fetches_and_prepends_hermes_pages(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let mut initial = chat(
            "local:hermes_s1",
            vec![
                message("m3", "user", "Latest question"),
                message("m4", "assistant", "Latest answer"),
            ],
        );
        initial.chat.as_mut().unwrap().has_older = true;
        daemon.returns::<methods::ChatsGet>(initial);
        daemon.once::<methods::ChatsLoadOlder>(Ok(conduit_protocol::ChatOlderResult {
            messages: vec![
                message("m1", "user", "Earlier question"),
                message("m2", "assistant", "Earlier answer"),
                // Duplicate id from shifted offset is ignored cleanly.
                message("m3", "user", "Latest question"),
            ],
            has_older: true,
            reset: false,
        }));
        daemon.once::<methods::ChatsLoadOlder>(Ok(conduit_protocol::ChatOlderResult {
            messages: vec![message("m0", "user", "Oldest question")],
            has_older: false,
            reset: false,
        }));

        let (store, _) = open(&daemon, "local:hermes_s1", cx);
        store.read_with(cx, |s, _| {
            assert!(s.has_older());
            assert_eq!(s.hidden(), 0);
            assert_eq!(s.rows().len(), 2);
            assert_eq!(s.row_key(s.rows()[0]), "m3");
        });

        store.update(cx, |s, cx| {
            s.load_older(cx);
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.has_older());
            assert!(!s.loading_older());
            assert_eq!(s.rows().len(), 4);
            assert_eq!(s.row_key(s.rows()[0]), "m1");
            assert_eq!(s.row_key(s.rows()[2]), "m3");
        });

        store.update(cx, |s, cx| {
            s.load_older(cx);
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(!s.has_older());
            assert_eq!(s.rows().len(), 5);
            assert_eq!(s.row_key(s.rows()[0]), "m0");
        });
        assert_eq!(
            daemon.calls::<methods::ChatsLoadOlder>(),
            vec![
                json!({"id": "local:hermes_s1"}),
                json!({"id": "local:hermes_s1"}),
            ]
        );
    }

    // A row only this window holds (a prompt kept off a declined model
    // switch, or its note) stays where the window showed it when a terminal
    // reply brings every row of the chat back.
    #[gpui_kit::test]
    fn remote_terminal_page_keeps_local_rows_in_place(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let mut initial = chat(
            "local:hermes_s1",
            vec![
                message("m3", "user", "Latest question"),
                message("kept", "assistant", "Kept on this model"),
                message("m4", "assistant", "Latest answer"),
            ],
        );
        initial.chat.as_mut().unwrap().has_older = true;
        daemon.returns::<methods::ChatsGet>(initial);
        daemon.once::<methods::ChatsLoadOlder>(Ok(conduit_protocol::ChatOlderResult {
            messages: vec![
                message("m2", "user", "Earlier question"),
                message("m3", "user", "Latest question"),
                message("m4", "assistant", "Latest answer"),
            ],
            has_older: false,
            reset: false,
        }));

        let (store, _) = open(&daemon, "local:hermes_s1", cx);
        store.update(cx, |s, cx| {
            s.load_older(cx);
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(!s.has_older());
            assert_eq!(s.rows().len(), 4);
            assert_eq!(s.row_key(s.rows()[0]), "m2");
            assert_eq!(s.row_key(s.rows()[1]), "m3");
            assert_eq!(s.row_key(s.rows()[2]), "kept");
            assert_eq!(s.row_key(s.rows()[3]), "m4");
        });
    }

    #[gpui_kit::test]
    fn stop_names_the_chat_and_a_deleted_chat_says_so(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(ChatResult { chat: None });
        daemon.returns::<methods::TurnsStop>(StoppedResult { stopped: true });
        let (store, _) = open(&daemon, "gone", cx);
        assert!(store.read_with(cx, |s, _| s.missing));
        store.update(cx, |s, cx| s.stop(cx));
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::TurnsStop>(),
            vec![json!({"chatId": "gone"})]
        );
    }

    #[gpui_kit::test]
    fn an_answer_that_lists_its_earlier_text_under_its_own_id_still_shows(cx: &mut TestAppContext) {
        // A Hermes Retry keeps the answer's id; the failed text it replaced
        // is a version under that same id.
        let daemon = FakeDaemon::new();
        let mut answer = message("a1", "assistant", "This time it went through.");
        answer.versions = vec![ChatMessageVersionDto {
            artifacts: vec![],
            slot: None,
            merged: None,
            streaming: false,
            error_code: Some("rateLimit".into()),
            id: "a1".into(),
            content: String::new(),
            timestamp_ms: 1,
            model: Some("m".into()),
            model_name: None,
            sources: vec![],
            usage: None,
            blocks: vec![],
        }];
        daemon.returns::<methods::ChatsGet>(chat(
            "local:hermes_s1",
            vec![message("u1", "user", "Book the ferry"), answer],
        ));
        let (store, _) = open(&daemon, "local:hermes_s1", cx);
        assert_eq!(keys(&store, cx), vec!["u1", "a1"]);
        store.read_with(cx, |s, _| {
            let item = s.item(s.rows()[1]).unwrap();
            assert_eq!(item.text, "This time it went through.");
        });
    }

    #[test]
    fn an_answer_counts_as_stored_once_it_has_content_or_is_a_version() {
        let mut streaming = message("a1", "assistant", "partial");
        streaming.streaming = true;
        assert!(!stored_has_answer(&[streaming], "a1", None));
        assert!(!stored_has_answer(
            &[message("a1", "assistant", "")],
            "a1",
            None
        ));
        assert!(stored_has_answer(
            &[message("a1", "assistant", "x")],
            "a1",
            None
        ));
        let mut failed = message("a1", "assistant", "");
        failed.error_code = Some("server.error".into());
        assert!(stored_has_answer(&[failed], "a1", None));
        let mut newer = message("a2", "assistant", "new");
        newer.versions = vec![ChatMessageVersionDto {
            artifacts: vec![],
            slot: None,
            merged: None,
            streaming: false,
            error_code: None,
            id: "a1".into(),
            content: "old".into(),
            timestamp_ms: 1,
            model: None,
            model_name: None,
            sources: vec![],
            usage: None,
            blocks: vec![],
        }];
        assert!(stored_has_answer(&[newer], "a1", None));
        // A same-id regenerate: the old text is not the answer yet.
        let old = message("a1", "assistant", "old");
        assert!(!stored_has_answer(
            std::slice::from_ref(&old),
            "a1",
            Some("old")
        ));
        assert!(stored_has_answer(&[old], "a1", Some("older")));
        // Queued: still a placeholder, but the stored row shows the wait.
        let mut queued = message("a1", "assistant", "");
        queued.streaming = true;
        queued.queued = Some(QueuedCompletionDto {
            offline: true,
            ..Default::default()
        });
        assert!(stored_has_answer(&[queued], "a1", None));
    }

    /// `c1` with `a1`, the answer to "hi", queued in `queued`'s state.
    fn queued_in(queued: QueuedCompletionDto) -> ChatResult {
        let mut answer = message("a1", "assistant", "");
        answer.queued = Some(queued);
        chat("c1", vec![message("u1", "user", "hi"), answer])
    }

    /// Two stores show one chat (the main window and Quick Ask) and their
    /// reads end in any order: an older read that arrives late says nothing
    /// heard before again, and the newer state isn't said twice either.
    #[gpui_kit::test]
    fn a_late_older_read_repeats_no_queue_notice(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let offline = QueuedCompletionDto {
            offline: true,
            ..Default::default()
        };
        let told: Rc<RefCell<Vec<QueuedState>>> = Rc::default();
        // A store for `c1`, heard from before its first read.
        let open_heard = |cx: &mut TestAppContext| {
            let subscribe: Subscribe = Rc::new(|_, _| {});
            let rpc = daemon.rpc();
            let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
            let told = told.clone();
            cx.update(|cx| {
                cx.subscribe(&store, move |_, e: &ChatStoreEvent, _| {
                    if let ChatStoreEvent::Queued { state } = e {
                        told.borrow_mut().push(*state);
                    }
                })
                .detach()
            });
            cx.run_until_parked();
            store
        };
        daemon.returns::<methods::ChatsGet>(queued_in(offline.clone()));
        let main = open_heard(cx);
        daemon.returns::<methods::ChatsGet>(queued_in(QueuedCompletionDto::default()));
        let quick = open_heard(cx);
        assert_eq!(*told.borrow(), [QueuedState::Offline, QueuedState::Pending]);
        // The main window's read from before the connection came back.
        daemon.returns::<methods::ChatsGet>(queued_in(offline));
        main.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        daemon.returns::<methods::ChatsGet>(queued_in(QueuedCompletionDto::default()));
        quick.update(cx, |s, cx| s.fetch(cx));
        main.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        assert_eq!(
            *told.borrow(),
            [QueuedState::Offline, QueuedState::Pending],
            "an older read said a state again"
        );
    }

    /// Retry asks again: a queued answer that fails once more after it is
    /// heard failing again, though that state was heard before.
    #[gpui_kit::test]
    fn after_retry_a_queued_answer_failing_again_is_heard(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let failed = QueuedCompletionDto {
            failed: true,
            ..Default::default()
        };
        daemon.returns::<methods::TurnsRetryQueued>(conduit_protocol::RetryQueuedResult {
            effort_cleared: true,
        });
        daemon.returns::<methods::ChatsGet>(queued_in(failed.clone()));
        let subscribe: Subscribe = Rc::new(|_, _| {});
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
        let told: Rc<RefCell<Vec<QueuedState>>> = Rc::default();
        let heard = told.clone();
        cx.update(|cx| {
            cx.subscribe(&store, move |_, e: &ChatStoreEvent, _| {
                if let ChatStoreEvent::Queued { state } = e {
                    heard.borrow_mut().push(*state);
                }
            })
            .detach()
        });
        cx.run_until_parked();
        daemon.returns::<methods::ChatsGet>(queued_in(QueuedCompletionDto::default()));
        store.update(cx, |s, cx| s.retry_queued("a1", false, cx));
        cx.run_until_parked();
        daemon.returns::<methods::ChatsGet>(queued_in(failed));
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        assert_eq!(
            *told.borrow(),
            [
                QueuedState::Failed {
                    settings_unread: false
                },
                QueuedState::Pending,
                QueuedState::Failed {
                    settings_unread: false
                }
            ]
        );
    }

    /// `c1` open in a store whose queued notices are kept, heard from before
    /// its first read.
    fn queued_store(
        daemon: &FakeDaemon,
        cx: &mut TestAppContext,
    ) -> (Entity<ChatStore>, Rc<RefCell<Vec<QueuedState>>>) {
        let subscribe: Subscribe = Rc::new(|_, _| {});
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
        let told: Rc<RefCell<Vec<QueuedState>>> = Rc::default();
        let heard = told.clone();
        cx.update(|cx| {
            cx.subscribe(&store, move |_, e: &ChatStoreEvent, _| {
                if let ChatStoreEvent::Queued { state } = e {
                    heard.borrow_mut().push(*state);
                }
            })
            .detach()
        });
        cx.run_until_parked();
        (store, told)
    }

    fn failed() -> QueuedCompletionDto {
        QueuedCompletionDto {
            failed: true,
            ..Default::default()
        }
    }

    /// A read made while a Retry is on its way still shows the old failure:
    /// it isn't said again, and the retry's own failure is still heard.
    #[gpui_kit::test]
    fn a_read_during_retry_neither_repeats_the_old_failure_nor_hides_the_next(
        cx: &mut TestAppContext,
    ) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::TurnsRetryQueued>(conduit_protocol::RetryQueuedResult {
            effort_cleared: true,
        });
        daemon.returns::<methods::ChatsGet>(queued_in(failed()));
        let (store, told) = queued_store(&daemon, cx);
        // Read while the retry is still out: the old failure.
        let retry = daemon.hold::<methods::TurnsRetryQueued>();
        store.update(cx, |s, cx| s.retry_queued("a1", false, cx));
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        daemon.returns::<methods::ChatsGet>(queued_in(QueuedCompletionDto::default()));
        retry.release();
        cx.run_until_parked();
        daemon.returns::<methods::ChatsGet>(queued_in(failed()));
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        assert_eq!(
            *told.borrow(),
            [
                QueuedState::Failed {
                    settings_unread: false
                },
                QueuedState::Pending,
                QueuedState::Failed {
                    settings_unread: false
                }
            ],
            "the old failure said again during the retry, or the next one silent"
        );
    }

    /// A retry refused at once: the first read after it already shows a
    /// failure again, which is heard. Drawn again before that read lands,
    /// the old copy's failure says nothing.
    #[gpui_kit::test]
    fn a_retry_that_fails_again_at_once_is_heard(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::TurnsRetryQueued>(conduit_protocol::RetryQueuedResult {
            effort_cleared: true,
        });
        daemon.returns::<methods::ChatsGet>(queued_in(failed()));
        let (store, told) = queued_store(&daemon, cx);
        let reread = daemon.hold::<methods::ChatsGet>();
        store.update(cx, |s, cx| s.retry_queued("a1", false, cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.rebuild(cx));
        cx.run_until_parked();
        assert_eq!(
            *told.borrow(),
            [QueuedState::Failed {
                settings_unread: false
            }],
            "the old copy's failure said again before the retry's read"
        );
        reread.release();
        cx.run_until_parked();
        assert_eq!(
            *told.borrow(),
            [
                QueuedState::Failed {
                    settings_unread: false
                },
                QueuedState::Failed {
                    settings_unread: false
                }
            ],
            "the retry's failure went unheard"
        );
    }

    /// The stored copy with `a9`, the answer to "again", queued: its
    /// request waits for the server.
    fn queued_answer() -> ChatResult {
        let mut answer = message("a9", "assistant", "");
        answer.queued = Some(QueuedCompletionDto {
            offline: true,
            ..Default::default()
        });
        chat(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
                message("u9", "user", "again"),
                answer,
            ],
        )
    }

    #[gpui_kit::test]
    fn a_send_the_daemon_queued_gives_way_to_the_queued_row(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
            ],
        ));
        // The server is away: the daemon queues the answer before its turn
        // starts, answers `turns.send` and sends no turn events for it.
        daemon.returns::<methods::TurnsSend>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u9".into(),
            assistant_message_id: "a9".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            let turn = TurnOptions::default().into_turn("again".into(), None, false);
            s.send(turn, PendingMessage::new("again"), cx).detach();
        });
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| s.is_streaming()));

        // ... and tells the windows the chat changed, where it shows queued.
        daemon.returns::<methods::ChatsGet>(queued_answer());
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::ChatsChanged(ChatsChanged {
                    chat_id: Some("c1".into()),
                }),
                cx,
            );
        });
        cx.run_until_parked();
        assert_eq!(keys(&store, cx), vec!["u1", "a1", "u9", "a9"]);
        store.read_with(cx, |s, _| {
            assert!(s.live.is_none());
            assert!(!s.is_streaming());
            let answer = s.item(*s.rows().last().unwrap()).unwrap();
            assert!(answer.stored);
            assert!(answer.queued.as_ref().is_some_and(|q| q.offline));
        });
    }

    #[gpui_kit::test]
    fn a_new_chat_the_daemon_queued_shows_its_answer_queued(cx: &mut TestAppContext) {
        // As the chat pane starts a new chat: the store is made and told
        // what was sent before its first copy arrives, which already shows
        // the answer queued.
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(queued_answer());
        let accepted = SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u9".into(),
            assistant_message_id: "a9".into(),
        };
        let rpc = daemon.rpc();
        let store = cx.new(|cx| ChatStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
        store.update(cx, |s, cx| {
            s.started(PendingMessage::new("again"), &accepted, false, cx)
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.live.is_none());
            assert!(!s.is_streaming());
            let answer = s.item(*s.rows().last().unwrap()).unwrap();
            assert!(answer.queued.is_some());
        });
    }

    #[gpui_kit::test]
    fn behind_a_queued_answer_a_new_message_is_queued(cx: &mut TestAppContext) {
        // The answer waits in the outbox and nothing streams here; the
        // daemon still offers the queue for it (its core writes that
        // answer, and a turn sent beside it would be refused as busy).
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(queued_answer());
        let (store, _) = open(&daemon, "c1", cx);
        cx.run_until_parked();
        let offered = |offer: bool, cx: &mut TestAppContext| {
            store.update(cx, |s, cx| {
                let mut queue = empty_queue("c1".into());
                queue.offer = offer;
                s.on_event(&Event::QueueChanged(queue), cx);
            });
            cx.run_until_parked();
            store.read_with(cx, |s, _| s.queue_offered())
        };
        store.read_with(cx, |s, _| {
            assert!(s.answer_queued());
            assert!(!s.is_streaming());
        });
        assert!(offered(true, cx), "queued behind it, as on the phone");
        // Without the daemon's offer (its request failed for good, say),
        // Send sends.
        assert!(!offered(false, cx));
    }

    /// An answer in the outbox still counts as one being written, but there is
    /// nothing to stop until the daemon says it goes out (`queue.stop`),
    /// whether or not the answer shows as queued yet.
    #[gpui_kit::test]
    fn an_answer_waits_until_the_daemon_can_stop_it(cx: &mut TestAppContext) {
        let waits = |stored: ChatResult, told: Option<bool>, cx: &mut TestAppContext| {
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::ChatsGet>(stored);
            let (store, _) = open(&daemon, "c1", cx);
            cx.run_until_parked();
            store.update(cx, |s, cx| {
                let mut queue = empty_queue("c1".into());
                if let Some(stop) = told {
                    (queue.offer, queue.answering, queue.stop) = (true, true, stop);
                }
                s.on_event(&Event::QueueChanged(queue), cx);
            });
            cx.run_until_parked();
            store.read_with(cx, |s, _| {
                assert!(s.is_streaming());
                s.answer_waits()
            })
        };
        let answer = |queued: bool| {
            let mut answer = message("a1", "assistant", "");
            answer.streaming = true;
            answer.queued = queued.then(QueuedCompletionDto::default);
            chat("c1", vec![message("u1", "user", "hi"), answer])
        };
        assert!(waits(answer(true), Some(false), cx), "in the outbox");
        assert!(
            waits(answer(true), None, cx),
            "in the outbox, after a restart"
        );
        assert!(!waits(answer(true), Some(true), cx), "going out");
        assert!(!waits(answer(false), Some(true), cx), "being written");
        assert!(
            !waits(answer(false), None, cx),
            "left streaming by a crash: nothing else ends it"
        );
        assert!(
            waits(answer(false), Some(false), cx),
            "not shown queued, but nothing to stop: another person's"
        );
    }

    #[gpui_kit::test]
    fn an_answer_streaming_keeps_its_overlay_over_a_queued_copy(cx: &mut TestAppContext) {
        // A queued answer that went out streams as a turn of its own; a
        // copy fetched just before it went still shows it queued.
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(queued_answer());
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnStarted(TurnStarted {
                    chat_id: "c1".into(),
                    message_id: "a9".into(),
                    model: "m".into(),
                    over: vec![],
                    companion_ids: vec![],
                }),
                cx,
            );
            s.fetch(cx);
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.live.as_ref().is_some_and(LiveTurn::streaming));
            assert!(s.is_streaming());
        });

        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
                message("u9", "user", "again"),
                message("a9", "assistant", "tern"),
            ],
        ));
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnCompleted(TurnCompleted {
                    chat_id: "c1".into(),
                    message_id: "a9".into(),
                    text: "tern".into(),
                    reasoning: None,
                    usage: None,
                }),
                cx,
            );
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.live.is_none());
            assert!(!s.is_streaming());
        });
    }

    /// The chat once the server holds `u9` behind a reply still running:
    /// its empty answer `a9` is gone from the stored copy.
    fn held_question() -> ChatResult {
        let mut question = message("u9", "user", "And the pantry?");
        question.held = true;
        chat(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
                question,
            ],
        )
    }

    fn held(message_id: &str) -> Event {
        Event::TurnFinished(TurnFinished {
            chat_id: "c1".into(),
            message_id: message_id.into(),
            ok: true,
            code: None,
            queued: false,
            held: true,
        })
    }

    #[gpui_kit::test]
    fn a_held_send_whose_reply_comes_after_its_finish_shows_no_answer(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
            ],
        ));
        daemon.returns::<methods::TurnsSend>(SendTurnAccepted {
            chat_id: "c1".into(),
            user_message_id: "u9".into(),
            assistant_message_id: "a9".into(),
        });
        let (store, _) = open(&daemon, "c1", cx);
        daemon.returns::<methods::ChatsGet>(held_question());
        let reply = daemon.hold::<methods::TurnsSend>();
        store.update(cx, |s, cx| {
            let turn = TurnOptions::default().into_turn("And the pantry?".into(), None, false);
            s.send(turn, PendingMessage::new("And the pantry?"), cx)
                .detach();
            // The daemon ends the turn held before `turns.send` answers.
            s.on_event(&held("a9"), cx);
        });
        // The copy showing the question held is in before the reply.
        cx.run_until_parked();
        reply.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.live.is_none());
            assert!(!s.is_streaming());
            assert!(s.question_held());
        });
        assert_eq!(keys(&store, cx), vec!["u1", "a1", "u9"]);
    }

    #[gpui_kit::test]
    fn behind_a_held_question_a_new_message_is_queued(cx: &mut TestAppContext) {
        // Nothing streams here, in this window or another one showing the
        // chat; the daemon offers the queue, as the phone queues.
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(held_question());
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            let mut queue = empty_queue("c1".into());
            queue.offer = true;
            s.on_event(&Event::QueueChanged(queue), cx);
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(!s.is_streaming());
            assert!(s.queue_offered());
        });
    }

    #[gpui_kit::test]
    fn a_held_comparison_stops_streaming_in_every_column(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
            ],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        daemon.returns::<methods::ChatsGet>(held_question());
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnStarted(TurnStarted {
                    chat_id: "c1".into(),
                    message_id: "a9".into(),
                    model: "m".into(),
                    over: vec![],
                    companion_ids: vec!["a9".into(), "b9".into()],
                }),
                cx,
            );
            assert_eq!(s.companions.len(), 1);
            s.on_event(&held("a9"), cx);
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.live.is_none());
            assert!(s.companions.is_empty());
            assert!(!s.is_streaming());
        });
    }

    #[gpui_kit::test]
    fn a_held_finish_missed_while_away_ends_the_overlay(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(chat(
            "c1",
            vec![
                message("u1", "user", "hi"),
                message("a1", "assistant", "hello"),
                message("u9", "user", "And the pantry?"),
            ],
        ));
        let (store, _) = open(&daemon, "c1", cx);
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnStarted(TurnStarted {
                    chat_id: "c1".into(),
                    message_id: "a9".into(),
                    model: "m".into(),
                    over: vec![],
                    companion_ids: vec![],
                }),
                cx,
            );
        });
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| s.is_streaming()));

        // The connection drops before `turn.finished` comes; the copy
        // fetched after the reconnect shows the question held.
        daemon.returns::<methods::ChatsGet>(held_question());
        store.update(cx, |s, cx| s.on_reconnected(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.live.is_none());
            assert!(!s.is_streaming());
        });
        assert_eq!(keys(&store, cx), vec!["u1", "a1", "u9"]);
    }

    #[gpui_kit::test]
    fn a_copy_asked_for_before_a_turn_started_leaves_its_overlay(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ChatsGet>(held_question());
        let (store, _) = open(&daemon, "c1", cx);
        // A copy asked for now, while the question is still held.
        let reply = daemon.hold::<methods::ChatsGet>();
        store.update(cx, |s, cx| s.fetch(cx));
        cx.run_until_parked();
        // The held question is answered, and the next turn starts before
        // that copy comes back.
        store.update(cx, |s, cx| {
            s.on_event(
                &Event::TurnStarted(TurnStarted {
                    chat_id: "c1".into(),
                    message_id: "a10".into(),
                    model: "m".into(),
                    over: vec![],
                    companion_ids: vec!["a10".into(), "b10".into()],
                }),
                cx,
            );
        });
        reply.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.is_streaming());
            assert_eq!(s.live.as_ref().map(|l| l.message_id.as_str()), Some("a10"));
            assert_eq!(s.companions.len(), 1);
            assert!(!s.held_answers.contains("a10"));
        });
    }

    /// The core's shared cases (`transcript/version_pager.json`, the core's
    /// `assistantVersionPagerIndices` and `…Position`) against the `n / N`
    /// a stored answer's row carries ([`RowItem::version`]). A Compare
    /// Models answer's columns come from the daemon (`comparison`, which
    /// carries each column's answers): the cases whose versions span
    /// columns are its, not this rule's, and are left out by name.
    #[gpui_kit::test]
    fn the_core_shared_version_pager_cases(cx: &mut TestAppContext) {
        use crate::shared_cases::{cases, same, verdict};

        const THE_DAEMONS: &[&str] = &[
            "Open WebUI Compare Models: the answer's own column",
            "Open WebUI Compare Models: another column's latest answer on screen",
            "Open WebUI Compare Models: a column of one answer has no pager",
        ];
        let mut results = vec![];
        let mut left_out = vec![];
        for case in cases("transcript/version_pager.json") {
            let f = case.take(&["message", "activeVersionIndex", "expected"]);
            let m = f["message"].as_object().unwrap();
            let column = m.get("modelIdx").and_then(|v| v.as_i64()).unwrap_or(0);
            let versions = m["versions"].as_array().unwrap();
            if versions
                .iter()
                .any(|v| v.get("modelIdx").and_then(|v| v.as_i64()).unwrap_or(0) != column)
            {
                left_out.push(case.name.clone());
                continue;
            }
            let answer = ChatMessageDto {
                parent_id: Some("q1".into()),
                versions: versions
                    .iter()
                    .map(|v| {
                        serde_json::from_value(serde_json::json!({
                            "id": v["id"], "content": "Older words.", "timestampMs": 1,
                        }))
                        .unwrap()
                    })
                    .collect(),
                ..message(m["id"].as_str().unwrap(), "assistant", "Newest words.")
            };
            let daemon = FakeDaemon::new();
            daemon.returns::<methods::ChatsGet>(chat(
                "c1",
                vec![message("q1", "user", "A question."), answer],
            ));
            let (store, _) = open(&daemon, "c1", cx);
            let active = f["activeVersionIndex"].as_i64().unwrap();
            if active >= 0 {
                store.update(cx, |s, cx| {
                    s.show_version(m["id"].as_str().unwrap(), active as usize, cx)
                });
            }
            let got = store.read_with(cx, |s, _| s.item(Row::Stored(1)).unwrap().version);
            let indices = f["expected"]["indices"].as_array().unwrap().len();
            let position = f["expected"]["position"].as_i64().unwrap();
            // The pager shows with two answers or more, at position + 1.
            let want = (indices >= 2).then(|| (position as usize + 1, indices));
            results.push((case.name.clone(), same(got, want)));
        }
        assert_eq!(
            left_out, THE_DAEMONS,
            "the cases left to the daemon's comparison"
        );
        verdict("transcript/version_pager.json", results, &[]);
    }
}
