//! What the composer offers and holds, apart from its text.
//!
//! * **Models:** `models.list` (refetched on `models.changed`) and
//!   `models.select`, which the daemon keeps per account. `@` picks a model
//!   for the next message only ([`ComposerStore::mention`]).
//! * **Features:** `composer.options` says which switches the server and
//!   model allow (web search, image generation, the code interpreter, tools
//!   and filters); switches it does not offer are turned off. Quick pills
//!   ([`ComposerPrefs::quick_pills`]) put chosen ones one click away.
//! * **Triggers:** [`trigger_at`] finds the `/`, `@`, `#` or `$` word being
//!   typed at the caret. `/` lists saved prompts (`prompts.list`, then
//!   `prompts.render` with its fill-in fields); `@` models, and the server's
//!   users and channels (`mentions.search`); `#` notes, knowledge bases and
//!   their files (`context.search`); `$` Open WebUI skills
//!   (`skills.search`). Each search goes a moment after typing stops.
//! * **Attachments:** each file uploads through the daemon's `/upload` as
//!   soon as it is added, with its own progress; Send waits until all are
//!   done ([`ComposerStore::uploading`]). HEIC, RAW and BMP pictures are
//!   turned into JPEG first, as mobile does, and a failed upload is tried
//!   again by the core's rules (or, when the server may hold it already, by
//!   the user). Files already on the server come from `files.list`; a web
//!   page's text or a YouTube transcript from `context.fetchUrl`.
//! * **Drafts:** what is typed is kept per chat (`drafts.get` /
//!   `drafts.save`) a moment after typing stops, and at once when another
//!   chat opens.
//!
//! [`ComposerStore::take_turn`] collects the turn's options and clears what
//! applies to one message only (the `@` model, `#` context, attachments).

use std::collections::BTreeSet;
use std::future::Future;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::rc::Rc;
use std::sync::Arc;
use std::time::Duration;

use conduit_daemon::RpcError;
use conduit_daemon::protocol::{RpcErrorExt as _, codes};
use conduit_protocol::{
    AppSettingsDto, ChatFileDto, ComposerMentionDto, ComposerOptions, ComposerSearch,
    ContextAttachmentDto, ContextSuggestion, DraftRef, DraftSave, FetchUrl, FetchedUrl,
    KnowledgeSummary, LibreChatComposer, LibreChatComposerTarget, MentionList, ModelList,
    ModelSummary, NoParams, PromptSummary, RenderPrompt, RenderedPrompt, SelectModel, ServerFile,
    ServerFileList, SkillSummary, UploadedFile, methods,
};
use conduit_protocol::{AttachmentRouteDto, DirectAttachmentLimitsDto, HeldFileIds};
use gpui_kit::{
    AppContext as _, AsyncApp, Context, EventEmitter, Image, ImageFormat, Task, WeakEntity,
};

use super::chat::{ReadSwitches, TurnOptions, TurnSwitches};
use super::rpc::Rpc;

/// Characters past which a paste goes as a file in a Hermes chat (Hermes
/// Desktop's `LARGE_PASTE_ATTACHMENT_THRESHOLD`).
pub const HERMES_LARGE_PASTE_CHARS: usize = 3_000;

/// Hermes' cap on one file, as the daemon holds it for the gateway.
pub const HERMES_MAX_FILE_BYTES: usize = 16 * 1024 * 1024;

/// Whether a paste of `pasted` goes as a text file in a Hermes chat
/// ([`ComposerStore::paste_to_hermes`]): past [`HERMES_LARGE_PASTE_CHARS`]
/// characters and within [`HERMES_MAX_FILE_BYTES`], with a message. Not to
/// a running turn (`streaming`: Steer, Send Next and Redirect take text),
/// nor when a command would be sent: `field`, what the field holds and
/// keeps when the paste goes as a file, or `after`, what it would hold
/// with the paste as text.
pub fn hermes_pastes_as_file(streaming: bool, field: &str, after: &str, pasted: &str) -> bool {
    let command = |s: &str| s.trim_start().starts_with('/');
    !streaming
        && pasted.chars().nth(HERMES_LARGE_PASTE_CHARS).is_some()
        && pasted.len() <= HERMES_MAX_FILE_BYTES
        && !command(field)
        && !command(after)
}

/// Whether pasted `text` becomes a file (Paste Large Text as File, the
/// Open WebUI account's Interface setting): longer than the web client's
/// limit, and only when the next message is known to go to Open WebUI
/// (`to_open_webui`, [`ComposerStore::sends_to_open_webui`]), whose files
/// the composer's one uploader sends. Into an empty field too: a message
/// that is only files is sent, as Open WebUI's composer sends it. Never
/// past [`MAX_ATTACHMENT_BYTES`], which no upload takes.
pub fn pastes_as_file(
    text: &str,
    settings: &conduit_protocol::InterfaceSettingsDto,
    to_open_webui: bool,
) -> bool {
    settings.available
        && settings.large_text_as_file
        && to_open_webui
        && text.len() as u64 <= MAX_ATTACHMENT_BYTES
        && text.chars().count() as i64 > settings.pasted_text_character_limit
}

/// The largest file the composer uploads (as Open with Conduit does).
pub const MAX_ATTACHMENT_BYTES: u64 = 256 * 1024 * 1024;

/// Bytes sent so far and the total, reported while a file uploads.
pub type Progress = Arc<dyn Fn(u64, u64) + Send + Sync>;

/// Where a file's bytes go ([`UploadRequest::to`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum UploadTo {
    /// The signed-in Open WebUI server (`/upload`).
    OpenWebUi,
    /// The Hermes gateway in use (`/hermes-files`): held by the daemon on
    /// this computer until the message goes, never sent to Open WebUI.
    HermesGateway,
    /// This computer (`/direct-files`): held by the daemon for a Direct (or
    /// Apple) model and carried by that model's own request to its provider
    /// (which may be remote); never uploaded to an account's server.
    Device,
}

/// Where a file held on this computer goes ([`UploadTo::Device`]): the model
/// the message goes to, the open chat (none for a new one), and the
/// message's other files as `(name, size, image)`, so the daemon checks the
/// core's per-message limits.
#[derive(Clone, Debug, PartialEq)]
pub struct DirectTarget {
    pub model: String,
    pub chat: Option<String>,
    pub tray: Vec<(String, u64, bool)>,
}

/// How many times `files.releaseHeld` is tried for the same files while
/// their daemon session lives.
const RELEASE_TRIES: u32 = 10;

/// One file for `/upload`, or `/hermes-files` ([`Self::to`]).
pub struct UploadRequest {
    pub name: String,
    pub content_type: Option<String>,
    pub bytes: Vec<u8>,
    pub progress: Progress,
    /// Which try this is (1 for the first), for the core's retry rules.
    pub attempt: u32,
    /// A channel's attachment: filed under the channel on the server, so
    /// its members may read it.
    pub channel_id: Option<String>,
    pub to: UploadTo,
    /// A gateway file's hold key and this try's number
    /// ([`UploadTo::HermesGateway`]): the daemon keeps one copy per key,
    /// the newest try's, so no copy is left that the composer cannot name.
    /// The same for a file held on this computer ([`UploadTo::Device`]).
    pub hold: Option<(String, u32)>,
    /// For [`UploadTo::Device`]: where the file goes.
    pub direct: Option<DirectTarget>,
}

/// What a failed upload says about trying again: the daemon answers with
/// the core's verdict (`classifyUploadFailure`) and its wait.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Retry {
    /// No connection was made: tried again after [`UploadError::wait`],
    /// without spending a try.
    Offline,
    /// The server answered and refused, or something else failed: tried
    /// again after the wait, a few times.
    Retryable,
    /// The server may hold the file already, or the tries are used up: only
    /// the user tries again (Try Again).
    Manual,
}

#[derive(Clone, Debug, PartialEq)]
pub struct UploadError {
    pub message: String,
    pub retry: Retry,
    pub wait: Duration,
    /// The core's reason a file was refused (`args.reason`), with its
    /// limit, for a sentence that says what to do.
    pub reason: Option<String>,
    pub limit: Option<u64>,
}

impl UploadError {
    /// A failure with nothing to retry automatically.
    pub fn manual(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
            retry: Retry::Manual,
            wait: Duration::ZERO,
            reason: None,
            limit: None,
        }
    }

    /// The daemon's answer to a refused `/upload`: its error's `retry` and
    /// `retryAfterMs` args.
    pub fn from_rpc(e: &RpcError) -> Self {
        let retry = match e.args.get("retry").map(String::as_str) {
            Some("offline") => Retry::Offline,
            Some("retryable") => Retry::Retryable,
            _ => Retry::Manual,
        };
        let wait = e
            .args
            .get("retryAfterMs")
            .and_then(|ms| ms.parse::<u64>().ok())
            .map(Duration::from_millis)
            .unwrap_or(Duration::from_secs(5));
        Self {
            message: e.to_string(),
            retry,
            wait,
            reason: e.args.get("reason").cloned(),
            limit: e.args.get("limit").and_then(|l| l.parse().ok()),
        }
    }
}

pub type UploadFuture = Pin<Box<dyn Future<Output = Result<UploadedFile, UploadError>> + Send>>;

/// Turns a picture into JPEG bytes (macOS ImageIO in the app, a fake in
/// tests): HEIC, RAW and BMP go up as JPEG, as from mobile.
pub type Converter = Arc<dyn Fn(&Path) -> Result<Vec<u8>, String> + Send + Sync>;

/// The Chats settings the composer follows: core's `AppSettings`, as
/// Settings › Chat changes them ([`ComposerPrefs::from_settings`]; the
/// chat pane and Quick Ask follow `stores.app_settings`).
#[derive(Clone, Debug, PartialEq)]
pub struct ComposerPrefs {
    /// `sendOnEnter`: Enter sends and Shift+Enter breaks the line; off, Enter
    /// breaks the line and ⌘↩ sends. ⌘↩ always sends.
    ///
    /// Mobile's default is off, for its software keyboard; on a Mac the
    /// keyboard is always a hardware one, so the daemon's host default turns
    /// it on until the user turns it off (core `AppSettingsHostDefaults`).
    pub send_on_enter: bool,
    /// `quickPills`: the ids chosen in Settings. The daemon says which of
    /// them this model can turn on ([`ComposerOptions::quick_pills`], by the
    /// core's rules); the composer draws those. None by default.
    pub quick_pills: Vec<String>,
    /// `showComposerNotesButton`: the + menu offers Save as Note.
    pub show_notes_button: bool,
    /// `temporaryChatByDefault`: a new chat starts temporary.
    pub temporary_by_default: bool,
    /// `showModelNameInComposer`: the empty message box names the selected
    /// model ("Ask Kestrel 8B"). Off by default, as on mobile.
    pub show_model_name: bool,
}

impl Default for ComposerPrefs {
    fn default() -> Self {
        Self {
            send_on_enter: true,
            quick_pills: vec![],
            show_notes_button: true,
            temporary_by_default: false,
            show_model_name: false,
        }
    }
}

impl ComposerPrefs {
    /// The composer's share of the daemon's app settings.
    pub fn from_settings(settings: &AppSettingsDto) -> Self {
        Self {
            send_on_enter: settings.send_on_enter,
            quick_pills: settings.quick_pills.clone(),
            show_notes_button: settings.show_composer_notes_button,
            temporary_by_default: settings.temporary_chat_by_default,
            show_model_name: settings.show_model_name_in_composer,
        }
    }
}

/// Which draft the composer holds: a stored chat's, or a new chat's (in a
/// folder, or none).
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct DraftKey {
    pub chat_id: Option<String>,
    pub folder_id: Option<String>,
}

/// Uploads a file through the daemon (the app passes the HTTP client's
/// `/upload`; tests a fake).
pub type Uploader = Arc<dyn Fn(UploadRequest) -> UploadFuture + Send + Sync>;

#[derive(Clone, Debug, PartialEq)]
pub enum UploadState {
    Reading,
    /// Being turned into a JPEG first.
    Converting,
    Uploading {
        sent: u64,
        total: u64,
    },
    /// Failed, and tried again after a wait.
    Waiting,
    Done {
        file_id: String,
    },
    /// Failed. `retry`: the user may try again (Try Again).
    Failed {
        error: String,
        retry: bool,
    },
}

/// The draft a new chat's settings were set in, its round, and which
/// assignment they were in it ([`ComposerStore::params_owner`]): every save
/// is its own owner, even two in one round. `folder`: the new chat's folder
/// (a temporary one keeps no draft key), so another folder's new chat
/// never takes them.
#[derive(Clone, Debug, PartialEq)]
pub struct ParamsOwner {
    draft: Option<DraftKey>,
    folder: Option<String>,
    round: u64,
    rev: u64,
}

/// What one message uses up ([`ComposerStore::one_shot`]).
#[derive(Clone, Debug, Default)]
pub struct OneShot {
    /// The account scope and the draft it was taken from: it is given back
    /// only to the same ones ([`ComposerStore::give_back`]).
    scope: u64,
    draft: u64,
    pub attachments: Vec<Attachment>,
    pub knowledge: Vec<KnowledgeSummary>,
    pub context: Vec<ContextAttachmentDto>,
    pub mention: Option<ModelSummary>,
    /// The message's `@`/`$` mentions, so its text comes back with them
    /// ([`OneShot::with_mentions`]).
    pub mentions: Vec<ComposerMentionDto>,
    /// Compare Models' other models.
    pub compare_with: Vec<ModelSummary>,
    /// The draft's recordings the message took with it (a dictation hold):
    /// kept if it is refused.
    pub recordings: Option<u64>,
}

impl OneShot {
    /// The same, with the recordings the message took.
    pub fn with_recordings(mut self, recordings: Option<u64>) -> Self {
        self.recordings = recordings;
        self
    }

    /// The same, with the mentions the message carried.
    pub fn with_mentions(mut self, mentions: Vec<ComposerMentionDto>) -> Self {
        self.mentions = mentions;
        self
    }

    /// Two unsent messages for one draft kept as one, so neither one's words
    /// are lost: `first`'s words, a blank line, then `later`'s, with both
    /// messages' mentions and files (`later`'s knowledge, context and models
    /// unless it chose none). `first` from another account or draft scope is
    /// dropped, as [`ComposerStore::give_back`] would drop it.
    pub fn merge(
        first_text: &str,
        first: OneShot,
        later_text: &str,
        later: OneShot,
    ) -> (String, OneShot) {
        if first.scope != later.scope {
            return (later_text.to_string(), later);
        }
        let (text, mentions) = if later_text.trim().is_empty() {
            (first_text.to_string(), first.mentions)
        } else if first_text.trim().is_empty() {
            (later_text.to_string(), later.mentions)
        } else {
            let head = format!("{first_text}\n\n");
            let shift = head.encode_utf16().count() as i64;
            let mut mentions = first.mentions;
            mentions.extend(later.mentions.into_iter().map(|mut m| {
                m.start += shift;
                m.end += shift;
                m
            }));
            (format!("{head}{later_text}"), mentions)
        };
        let mut attachments = first.attachments;
        attachments.retain(|a| !later.attachments.iter().any(|b| b.local_id == a.local_id));
        attachments.extend(later.attachments);
        let merged = OneShot {
            scope: later.scope,
            draft: later.draft,
            attachments,
            knowledge: if later.knowledge.is_empty() {
                first.knowledge
            } else {
                later.knowledge
            },
            context: if later.context.is_empty() {
                first.context
            } else {
                later.context
            },
            mention: later.mention.or(first.mention),
            mentions,
            compare_with: if later.compare_with.is_empty() {
                first.compare_with
            } else {
                later.compare_with
            },
            recordings: later.recordings.or(first.recordings),
        };
        (text, merged)
    }
}

#[derive(Clone)]
pub struct Attachment {
    /// This window's id for it (the server's comes with `Done`).
    pub local_id: u64,
    pub name: String,
    pub size: u64,
    pub content_type: Option<String>,
    /// A thumbnail, for images.
    pub image: Option<Arc<Image>>,
    pub state: UploadState,
    /// What is uploaded, kept until it is done, to try again.
    bytes: Option<Arc<Vec<u8>>>,
    /// The try now running or next (1 for the first).
    attempt: u32,
    /// Already on the server (picked from its files): never uploaded.
    pub server_file: bool,
    /// Where its bytes go, fixed when it was accepted (or, accepted while
    /// that was unknown, once it is known): they go there or nowhere. A
    /// file for the Hermes gateway never goes to Open WebUI, whatever the
    /// message goes to later.
    to: Option<UploadTo>,
    /// For a gateway file: the gateway round its held id is from, its hold
    /// key, and the number of its last try ([`UploadRequest::hold`]).
    held_round: u64,
    hold_key: String,
    hold_try: u32,
    /// Why it is left out of the next message, when it is
    /// ([`Self::refusal`]).
    refused: Option<Refusal>,
    /// An Open WebUI file left out of a message to another backend
    /// ([`Refusal::OpenWebUiOnly`]): attached again as it was once the next
    /// message goes to Open WebUI again.
    kept_file_id: Option<String>,
    /// The files its last hold on this computer was judged beside, with
    /// their sizes then ([`ComposerStore::direct_target`]): a refusal for the
    /// message's limits that comes back after one of them was refused,
    /// removed or resized (its picture converted) is judged again.
    judged_with: Vec<(u64, u64)>,
    /// A file held on this computer: the model and chat it was held for
    /// ([`DirectTarget`]), the only message the daemon sends it with.
    held_for: Option<HeldFor>,
    /// The model it was added for (the `@` one, or the chat's once its list
    /// has answered): it goes nowhere else on its own, only by Try Again.
    added_for: Option<String>,
    /// Refused for the message's limits (too many, or too large together):
    /// tried again when another file is removed.
    over_limit: bool,
}

/// The model, the chat (none for a new one) and the daemon session a file
/// held on this computer goes with: another of any is another holding.
type HeldFor = (String, Option<String>, u64);

/// Why an attachment is left out of the next message ([`Attachment::refusal`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
    /// The next message's model takes no file from here now: the core
    /// refuses it ([`Files::Refused`]), it is a LibreChat model, whose files
    /// this app cannot send yet ([`Files::LibreChat`]), or the file was
    /// added for another model.
    NotYetForModel,
    /// Uploaded to Open WebUI for an Open WebUI model; the next message goes
    /// elsewhere, and its file never rides along.
    OpenWebUiOnly,
}

impl std::fmt::Debug for Attachment {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Attachment")
            .field("local_id", &self.local_id)
            .field("name", &self.name)
            .field("state", &self.state)
            .finish()
    }
}

impl Attachment {
    /// An attachment already uploaded as `file_id` (view tests).
    #[cfg(test)]
    pub fn uploaded_for_test(local_id: u64, name: &str, file_id: &str) -> Self {
        Self {
            local_id,
            name: name.into(),
            size: 3,
            content_type: None,
            image: None,
            state: UploadState::Done {
                file_id: file_id.into(),
            },
            bytes: None,
            attempt: 1,
            server_file: false,
            to: Some(UploadTo::OpenWebUi),
            held_round: 0,
            hold_key: String::new(),
            hold_try: 0,
            refused: None,
            kept_file_id: None,
            judged_with: Vec::new(),
            held_for: None,
            added_for: None,
            over_limit: false,
        }
    }

    /// An attachment held on this computer as `file_id` (view tests).
    #[cfg(test)]
    pub fn held_for_test(local_id: u64, name: &str, file_id: &str) -> Self {
        Self {
            to: Some(UploadTo::Device),
            ..Self::uploaded_for_test(local_id, name, file_id)
        }
    }

    /// Read, and held until the open chat's models say where its message
    /// goes ([`Files::Unknown`]).
    fn held(&self) -> bool {
        self.state == UploadState::Reading && self.bytes.is_some()
    }

    /// Read and waiting for the core to say where the next message's files
    /// go: the chip says it waits.
    pub fn waiting(&self) -> bool {
        self.held()
    }

    /// Held on this computer for a Direct (or Apple) model, ready to go with
    /// the message: the chip says it stays on this Mac.
    pub fn on_device(&self) -> bool {
        self.to == Some(UploadTo::Device) && matches!(self.state, UploadState::Done { .. })
    }

    /// The id the daemon holds this file under, for one held on this
    /// computer or for the Hermes gateway: let go when the message will not
    /// take it.
    fn held_id(&self) -> Option<String> {
        match (&self.to, &self.state) {
            (Some(UploadTo::Device | UploadTo::HermesGateway), UploadState::Done { file_id }) => {
                Some(file_id.clone())
            }
            _ => None,
        }
    }

    /// Still being read, converted or uploaded, or waiting to be tried again.
    fn in_flight(&self) -> bool {
        matches!(
            self.state,
            UploadState::Reading
                | UploadState::Converting
                | UploadState::Uploading { .. }
                | UploadState::Waiting
        )
    }

    /// 0–1 while uploading.
    pub fn progress(&self) -> Option<f32> {
        match self.state {
            UploadState::Reading => Some(0.),
            UploadState::Uploading { sent, total } if total > 0 => {
                Some((sent as f32 / total as f32).min(1.))
            }
            UploadState::Uploading { .. } | UploadState::Converting | UploadState::Waiting => {
                Some(0.)
            }
            _ => None,
        }
    }

    pub fn failed(&self) -> bool {
        matches!(self.state, UploadState::Failed { .. })
    }

    /// The user may try this one again.
    pub fn can_retry(&self) -> bool {
        matches!(self.state, UploadState::Failed { retry: true, .. })
    }

    /// Why it is left out of the next message, when that is the reason it
    /// failed.
    pub fn refusal(&self) -> Option<Refusal> {
        self.refused.filter(|_| self.failed())
    }
}

/// Where the next message's files go. Open WebUI (`/upload`) must never
/// see a Hermes agent's files: those go to the gateway in use, where it
/// takes them (`/hermes-files`), or nowhere.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Files {
    /// Uploaded to Open WebUI.
    Take,
    /// The message goes to a Hermes agent whose gateway takes files: held
    /// for it on this computer.
    Gateway,
    /// The message goes to a Hermes agent whose connection takes no files
    /// (the API server, an older gateway): files are refused.
    Hermes,
    /// Not known yet: the core's verdict for the next message has not come
    /// (the open chat's own models, a pick, an `@` model or whether its Hermes
    /// connection takes files, still out or failed). Files are read and held,
    /// and Send waits.
    Unknown,
    /// Held on this computer and carried by the model's own request: the
    /// core's verdict `device` (a Direct or Apple model).
    Device,
    /// The core's verdict `libreChat`: its files go to LibreChat, which this
    /// app cannot do yet. Refused, and never uploaded to Open WebUI.
    LibreChat,
    /// The core's verdict `refused`: the message itself would be refused
    /// ([`AttachmentRouteDto::send_refusal`]), so it takes no file.
    Refused,
}

/// The selected model's verdict read, and the `@` model's
/// ([`ComposerStore::verdict_read`]).
const VERDICT_SELECTED: usize = 0;
const VERDICT_MENTION: usize = 1;

/// A key no other attachment of this app run has ([`UploadRequest::hold`]).
fn next_hold_key() -> String {
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
    let n = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    format!("{}-{n}", std::process::id())
}

/// What the Hermes gateway said about taking files ([`ComposerStore::hermes_files`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum GatewayFiles {
    Asking,
    Takes,
    Refuses,
    /// The read failed: asked again after a wait, files held meanwhile.
    Failed,
}

/// The wait before asking a gateway again whether it takes files, times
/// the failures in a row (up to six).
const HERMES_FILES_RETRY: Duration = Duration::from_secs(2);

/// A Hermes agent's model id: the prefix the core reserves for them
/// (`kHermesModelIdPrefix`), which a server's model may not claim.
fn is_hermes_agent(model: &ModelSummary) -> bool {
    model.id.starts_with("hermes:agent:")
}

#[derive(Clone, Debug, PartialEq)]
pub enum ComposerEvent {
    /// A file could not be added or uploaded (`id`: its chip, if it has
    /// one).
    AttachmentFailed { id: Option<u64>, name: String },
    /// A file attached for another model (or held for another destination)
    /// stays out of the next message, which goes elsewhere now: Try Again
    /// attaches it for where it goes.
    LeftOutForAnotherModel { id: u64, name: String },
    /// Where the next message's files go could not be read: they wait,
    /// and it is asked again.
    VerdictUnavailable,
    /// Files were offered in a Hermes chat whose connection takes none (an
    /// API server, an older gateway).
    HermesFilesRefused,
    /// Files were offered for a Hermes agent in a chat that is not a Hermes
    /// chat of its own: stored on its server, with its files.
    HermesFilesOnlyInHermesChats,
    /// Files were offered for a message the core says would be refused
    /// ([`Files::Refused`]).
    FilesRefusedForMessage,
    /// A file for a Direct (or Apple) model was refused by the core's limits
    /// (its reason, `DirectAttachmentRefusal`, with the limit it met).
    DirectFileRefused {
        id: u64,
        name: String,
        reason: String,
        limit: Option<u64>,
    },
    /// Files were offered for a LibreChat model, whose files this app cannot
    /// send yet ([`Files::LibreChat`]).
    LibreChatFilesRefused,
    /// A file's chip left the composer (removed, sent, tried again, or its
    /// draft gone): what was said about it goes too.
    FileGone { id: u64 },
    /// `models.setControl` was refused: the pick was put back.
    ControlNotSaved(String),
    /// `models.select` was refused.
    ModelNotSelected(String),
    /// Another chat's draft is now the composer's: what it showed goes.
    DraftSwitched,
    /// The draft for [`DraftKey`] was read: the composer shows it.
    DraftLoaded { key: DraftKey, text: String },
    /// The draft read ended, however it ended (read, failed, another chat
    /// or account): what waited for it goes on. After [`Self::DraftLoaded`]
    /// when it was read.
    DraftReadEnded,
}

/// One of LibreChat's composer switches.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LibreChatTool {
    WebSearch,
    CodeInterpreter,
    FileSearch,
    /// One of the user's MCP servers; one that `needs_connection` is
    /// connected in LibreChat's web app first.
    Mcp {
        name: String,
        needs_connection: bool,
    },
}

/// A chat (none for a new one), a model and a new chat's folder.
type OptionsKey = (Option<String>, Option<String>, Option<String>);

pub struct ComposerStore {
    rpc: Rpc,
    uploader: Option<Uploader>,
    converter: Option<Converter>,
    pub prefs: ComposerPrefs,
    pub models: Option<ModelList>,
    /// Keeps no draft, yet sends ordinary saved chats (Quick Ask): not a
    /// temporary chat, so its list offers coding agents.
    pub saves_without_draft: bool,
    /// The chat a composer that keeps no draft follows once its first
    /// message made one ([`Self::follow_chat`]).
    followed_chat: Option<String>,
    /// The query the list shown answered ([`Self::models`]): the chat it
    /// is for. A turn goes only once the open chat's own list answered.
    models_for: Option<conduit_protocol::ModelListQuery>,
    /// The query whose list read failed last, with none shown for it: Send
    /// asks for it again ([`Self::ask_list_again`]).
    list_failed: Option<conduit_protocol::ModelListQuery>,
    /// The chat, model and new chat's folder the options shown answered
    /// ([`Self::options_key`]): Regenerate and the other agent-chat rules
    /// follow the options of the chat and model on screen, and a folder's
    /// fixed machine its own new chat, never another's.
    options_for: Option<OptionsKey>,
    /// The core's verdict on an `@` model's files ([`Self::route`]), and for
    /// which chat, model and folder: the options are the shown model's, so
    /// a model named for one message is asked of its own.
    mention_route: Option<(
        OptionsKey,
        Option<AttachmentRouteDto>,
        Option<DirectAttachmentLimitsDto>,
    )>,
    _mention_route: Option<Task<()>>,
    /// The selected model's options are being asked again: its verdict is
    /// not known until they answer.
    route_pending: bool,
    /// Failed reads of a verdict in a row, and the wait before the next:
    /// the selected model's ([`VERDICT_SELECTED`]) and the `@` model's
    /// ([`VERDICT_MENTION`]), each its own.
    verdict_failures: [u32; 2],
    _verdict_retry: [Option<Task<()>>; 2],
    /// Whether the Hermes gateway takes files, and what it was asked for:
    /// the gateway round and the Hermes model the message goes to. Any
    /// other key, or no answer yet, is unknown ([`Self::hermes_files`]).
    hermes_files_for: Option<(u64, Option<String>)>,
    hermes_files_answer: GatewayFiles,
    _hermes_files: Option<Task<()>>,
    /// Failed reads in a row, for the wait before asking again.
    hermes_files_failures: u32,
    /// Bumped when the daemon may no longer hold what it held (a reconnect,
    /// another Hermes connection): a gateway upload begun before answers
    /// with an id that is no longer good.
    gateway_round: u64,
    pub options: ComposerOptions,
    /// LibreChat's tools for the model, when it is a LibreChat one
    /// (`librechat.composer`): chosen in `tool_ids`, as Open WebUI's are.
    pub librechat: LibreChatComposer,
    pub prompts: Option<Vec<PromptSummary>>,
    /// `prompts` are a Hermes chat's `/` commands (the agent's skills, as
    /// on a phone), inserted as typed rather than rendered.
    pub prompts_hermes: bool,
    /// The Hermes connection a Hermes chat's commands were read from (the
    /// daemon's name for it): another one reads its own.
    prompts_connection: Option<String>,
    /// A Hermes chat's `/` rows as the catalog names them: whether each is
    /// a skill, and what the window does for it (`hermes.catalog`).
    pub hermes_commands: Vec<conduit_protocol::HermesCommandDto>,
    /// The last read of them failed: they are read again when `/` is typed,
    /// not on every change.
    pub hermes_commands_failed: bool,
    /// Bumped when another Hermes connection comes into use: a catalog
    /// asked of the one before is not this one's, whenever it answers.
    hermes_catalog_round: u64,
    /// `@` in a Desktop Gateway chat: the gateway's paths and references,
    /// with the chat and word they answer (`hermes.completePath`).
    path_results: Option<(String, Vec<conduit_protocol::HermesCompletionDto>)>,
    /// A Hermes command's words: the gateway's completions, with the chat
    /// and text they answer (`hermes.completeSlash`).
    arg_results: Option<(String, conduit_protocol::HermesCompletions)>,
    /// When the Desktop Gateway's agent asks before acting, as shown
    /// (`hermes.approvalMode.get`); unavailable where it cannot be set.
    pub approval_mode: Option<conduit_protocol::HermesApprovalModeDto>,
    /// The mode the gateway last confirmed: a refused change goes back to it.
    approval_confirmed: Option<conduit_protocol::HermesApprovalModeDto>,
    /// Bumped by each change: only the latest one's answer is shown.
    approval_change: u64,
    /// The change [`Self::approval_confirmed`] answered.
    approval_confirmed_change: u64,
    /// The latest change was refused: an earlier one confirmed after it is
    /// the mode the gateway kept, and is shown.
    approval_refused: bool,
    /// Changes of the mode still out. No read starts meanwhile: its answer
    /// could be of before the change, and come after the change's own.
    approval_sets_out: std::rc::Rc<std::cell::Cell<u32>>,
    _approval: Option<Task<()>>,
    /// `@`: the server's users and channels for the query typed.
    pub mention_results: MentionList,
    /// A channel's composer: `@` lists the channel's members (and models,
    /// as tokens), and attachments are filed under the channel.
    pub channel: Option<String>,
    /// `#`: notes, knowledge bases and files for the query typed.
    pub context_results: Vec<ContextSuggestion>,
    /// `$`: skills for the query typed.
    pub skill_results: Vec<SkillSummary>,
    /// The query each list answers, once it has answered.
    searched: [Option<String>; 5],
    pub attachments: Vec<Attachment>,
    /// Files still being read or uploaded when their draft was taken
    /// ([`Self::take_draft`]): their upload lands here, and they go back
    /// with the draft ([`Self::put_draft`]), as they are by then.
    parked: Vec<Attachment>,
    pub web_search: bool,
    pub image_generation: bool,
    pub code_interpreter: bool,
    pub tool_ids: BTreeSet<String>,
    /// The model's toggle filters that are on.
    pub filter_ids: BTreeSet<String>,
    /// The user turned a filter on or off: a new model's defaults no longer
    /// replace the choice.
    filters_touched: bool,
    /// `@`: the model for the next message only.
    pub mention: Option<ModelSummary>,
    /// Compare Models: the other models to answer the next message, beside
    /// the one it goes to, in the order they were chosen.
    pub compare_with: Vec<ModelSummary>,
    /// `#`: knowledge bases for the next message.
    pub knowledge: Vec<KnowledgeSummary>,
    /// `#` notes and knowledge files, and web pages: context for the next
    /// message.
    pub context: Vec<ContextAttachmentDto>,
    /// A new chat's own settings (Chat Settings on a new chat): its first
    /// message takes them. Dropped once another chat, or another folder's
    /// new chat, opens, as mobile drops its pending settings.
    pub draft_params: serde_json::Value,
    /// Whose [`Self::draft_params`] they are: the draft (and its round)
    /// they were set in. A send forgets only settings it still owns.
    params_owner: Option<ParamsOwner>,
    /// Bumped whenever the settings change: a reply asked before then
    /// never puts older ones back.
    params_rev: u64,
    /// The model a new chat in a folder starts on: the folder's default
    /// (`folders.draftModel`), until the user picks another.
    pub draft_model: Option<String>,
    _draft_model: Option<Task<()>>,
    /// The folder's model is still being looked up ([`Files::Unknown`]).
    draft_model_out: bool,
    /// The picker's extras for the selected model: reasoning effort (an
    /// Ollama model's thinking level) and Hermes' Fast tier.
    pub model_options: Option<conduit_protocol::ModelOptionsDto>,
    _model_options: Option<Task<()>>,
    /// The selected model's own controls (a coding agent's reasoning
    /// effort or service tier: `models.controls`), drawn as rows under the
    /// picker's list.
    pub model_controls: Option<conduit_protocol::ModelControlList>,
    _model_controls: Option<Task<()>>,
    /// The draft the composer holds, and what was last kept of it.
    draft: Option<DraftKey>,
    /// A new chat's folder, kept apart from [`Self::draft`]: a temporary
    /// new chat keeps no draft, and its first send still goes to the
    /// folder, with the folder's model, prompt and knowledge.
    new_chat_folder: Option<String>,
    draft_saved: String,
    /// What the stored draft holds is not known: its read failed. This
    /// composer then writes no draft at all (not while open, not on
    /// leaving): the stored draft stays as it was, and a chat opened again
    /// reads it afresh.
    draft_unknown: bool,
    /// The draft read still on its way (its number), until it lands or
    /// fails: the composer takes no input and sends nothing until then.
    /// The read is this composer's, not a chat id's: it lands on the chat
    /// shown, under whatever id that chat has by then.
    draft_reading: Option<u64>,
    _draft_read: Option<Task<()>>,
    draft_reads: u64,
    next_id: u64,
    /// Bumped by [`Self::reset`]: answers to an older account are dropped.
    scope: u64,
    /// Bumped whenever the draft starts over ([`Self::start_over`], or
    /// another account): a failed send's message is not given back to it.
    draft_round: u64,
    /// The composition a fresh request started, while its content is on its
    /// way ([`Self::await_content`]): Send waits for it. Never saved.
    awaiting: Option<CompositionTicket>,
    _models: Option<Task<()>>,
    /// The newest `models.select`: its own request, which nothing but a
    /// newer pick replaces (a list, a pin, the chat's id moving).
    _select: Option<Task<()>>,
    /// Numbers each request answered with the chat's list (`models.list`,
    /// `models.select`, `models.setPinned`), in the order they were sent.
    list_seq: u64,
    /// The daemon session answers come from ([`Self::reconnected`]).
    session: u64,
    /// The list shown, ordered: the daemon session it came from, the
    /// revision of the chat's pick it was put together with
    /// ([`ModelList::revision`]), then its request's number. An answer for
    /// the chat is shown only when it is ordered after it.
    shown_order: (u64, i64, u64),
    /// The newest pick still out (its request's number), and the chat it is
    /// for, following its id when it moves: its answer is that chat's,
    /// whatever id it has now.
    selecting: Option<(u64, conduit_protocol::ModelListQuery)>,
    _options: Option<Task<()>>,
    _searches: [Option<Task<()>>; 5],
    _draft: Option<Task<()>>,
}

/// Which composition an async result belongs to: the account scope and
/// the draft round when it started ([`ComposerStore::ticket`]). A result
/// that lands after either moved on (another account, another draft or
/// chat, a fresh composition: [`ComposerStore::start_over`]) writes nothing
/// into, and navigates nothing away from, the composition shown then
/// ([`ComposerStore::holds`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CompositionTicket {
    scope: u64,
    round: u64,
}

/// Which list a search fills.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Search {
    Mentions = 0,
    Context = 1,
    Skills = 2,
    HermesPaths = 3,
    HermesArgs = 4,
}

impl EventEmitter<ComposerEvent> for ComposerStore {}

/// One change of the approval mode still out: counted from when it is sent
/// until it is answered, or dropped unanswered.
struct ApprovalSetOut(std::rc::Rc<std::cell::Cell<u32>>);

impl ApprovalSetOut {
    fn begin(count: &std::rc::Rc<std::cell::Cell<u32>>) -> Self {
        count.set(count.get() + 1);
        Self(count.clone())
    }
}

impl Drop for ApprovalSetOut {
    fn drop(&mut self) {
        self.0.set(self.0.get().saturating_sub(1));
    }
}

impl ComposerStore {
    pub fn new(rpc: Rpc, uploader: Option<Uploader>) -> Self {
        Self {
            rpc,
            uploader,
            converter: default_converter(),
            prefs: ComposerPrefs::default(),
            models: None,
            saves_without_draft: false,
            followed_chat: None,
            models_for: None,
            list_failed: None,
            options_for: None,
            mention_route: None,
            _mention_route: None,
            gateway_round: 0,
            hermes_files_for: None,
            hermes_files_answer: GatewayFiles::Asking,
            _hermes_files: None,
            hermes_files_failures: 0,
            options: ComposerOptions::default(),
            librechat: LibreChatComposer::default(),
            prompts: None,
            prompts_hermes: false,
            prompts_connection: None,
            hermes_commands: vec![],
            hermes_commands_failed: false,
            hermes_catalog_round: 0,
            path_results: None,
            arg_results: None,
            approval_mode: None,
            approval_confirmed: None,
            approval_change: 0,
            approval_confirmed_change: 0,
            approval_refused: false,
            approval_sets_out: Default::default(),
            _approval: None,
            mention_results: MentionList::default(),
            channel: None,
            context_results: vec![],
            skill_results: vec![],
            searched: [None, None, None, None, None],
            attachments: vec![],
            parked: vec![],
            web_search: false,
            image_generation: false,
            code_interpreter: false,
            tool_ids: BTreeSet::new(),
            filter_ids: BTreeSet::new(),
            filters_touched: false,
            mention: None,
            compare_with: vec![],
            knowledge: vec![],
            context: vec![],
            draft_params: serde_json::Value::Null,
            params_owner: None,
            params_rev: 0,
            draft_model: None,
            _draft_model: None,
            draft_model_out: false,
            model_options: None,
            _model_options: None,
            model_controls: None,
            _model_controls: None,
            draft: None,
            new_chat_folder: None,
            draft_saved: String::new(),
            draft_unknown: false,
            draft_reading: None,
            _draft_read: None,
            draft_reads: 0,
            next_id: 0,
            scope: 0,
            draft_round: 0,
            awaiting: None,
            _models: None,
            _select: None,
            list_seq: 0,
            session: 0,
            shown_order: (0, 0, 0),
            selecting: None,
            _options: None,
            route_pending: false,
            verdict_failures: [0, 0],
            _verdict_retry: [None, None],
            _searches: [None, None, None, None, None],
            _draft: None,
        }
    }

    /// A channel's composer: `@` offers the channel's members and the
    /// models (as mentions), + attaches files and pictures, and nothing
    /// else a chat's composer offers applies.
    pub fn for_channel(mut self, channel_id: impl Into<String>) -> Self {
        self.channel = Some(channel_id.into());
        self.options = serde_json::from_value(serde_json::json!({
            "mentions": true,
            "attachments": {"files": true, "images": true},
        }))
        .unwrap_or_default();
        self
    }

    /// The daemon, for a panel that asks it directly (MCP Content).
    pub fn rpc(&self) -> Rpc {
        self.rpc.clone()
    }

    /// Replaces how pictures are turned into JPEG (tests).
    pub fn with_converter(mut self, converter: Option<Converter>) -> Self {
        self.converter = converter;
        self
    }

    pub fn set_prefs(&mut self, prefs: ComposerPrefs, cx: &mut Context<Self>) {
        if self.prefs == prefs {
            return;
        }
        // The daemon resolves the chosen pills against the model
        // (`composer.options`), so new choices are asked for again.
        let pills_moved = self.prefs.quick_pills != prefs.quick_pills;
        self.prefs = prefs;
        if pills_moved && self.models.is_some() {
            self.refresh_options(cx);
        }
        cx.notify();
    }

    // ── Models and options ──────────────────────────────────────────────

    /// The model new turns use: the account's selection, else the first
    /// model offered, which is what the daemon runs a turn with when none
    /// is selected (right after sign-in nothing is, until the first send).
    /// The composer shows that model rather than "Choose a model".
    pub fn selected_model(&self) -> Option<&ModelSummary> {
        let list = self.models.as_ref()?;
        // A new chat in a folder starts on the folder's model.
        if let Some(model) = self
            .draft_model
            .as_deref()
            .and_then(|id| find_model(list, id))
        {
            return Some(model);
        }
        // The daemon's selection for this chat (its own pick, kept there).
        list.selected_id
            .as_deref()
            .and_then(|id| find_model(list, id))
            .or_else(|| list.models.first())
    }

    /// Whether a turn would name a model: the `@` one, or the model the
    /// open chat's own list shows. Until that list answered (still out, or
    /// failed), or when it shows none, the composer does not send: a turn
    /// naming none would go to the account's selection of the moment.
    /// A channel's message names no model.
    pub fn can_name_model(&self) -> bool {
        self.channel.is_some()
            || (self.list_answered() && (self.mention.is_some() || self.selected_model().is_some()))
    }

    /// Whether the list shown is the open chat's own, from this daemon
    /// session: what every new turn waits for.
    pub fn list_answered(&self) -> bool {
        self.models_for.as_ref() == Some(&self.list_query())
    }

    /// Send, or a follow-up, while the open chat's list read has failed:
    /// asks for it again. One still on its way is waited for.
    pub fn ask_list_again(&mut self, cx: &mut Context<Self>) {
        if self.channel.is_none()
            && !self.list_answered()
            && self.list_failed.as_ref() == Some(&self.list_query())
        {
            self.refresh_models(cx);
        }
    }

    /// Whether the options shown are the answer for the chat and model on
    /// screen. Until they are (still out, or failed), what depends on them
    /// is unknown.
    pub fn options_answered(&self) -> bool {
        self.options_for.as_ref() == Some(&self.options_key())
    }

    /// What the options answer for: the chat (none for a new one), the model
    /// on screen, and a new chat's folder, which may fix its machine.
    fn options_key(&self) -> OptionsKey {
        let chat = self.chat_id();
        let folder = chat
            .is_none()
            .then(|| self.new_chat_folder.clone())
            .flatten();
        (chat, self.selected_model().map(|m| m.id.clone()), folder)
    }

    /// The options shown, once answered for the chat and model on screen (a
    /// channel's are its own): what the model offers is acted on only on
    /// its own answer, never another chat's, model's or daemon session's.
    pub fn answered_options(&self) -> Option<&ComposerOptions> {
        (self.channel.is_some() || self.options_answered()).then_some(&self.options)
    }

    /// Whether a voice call can start with the model shown: its options
    /// answered and offer one.
    pub fn call_ready(&self) -> bool {
        self.selected_model().is_some() && self.answered_options().is_some_and(|o| o.voice_call)
    }

    /// The selected model's reasoning effort and Fast tier, once answered
    /// for it.
    pub fn answered_model_options(&self) -> Option<&conduit_protocol::ModelOptionsDto> {
        let selected = self.selected_model().map(|m| m.id.as_str());
        self.model_options
            .as_ref()
            .filter(|o| selected.is_some() && o.model_id.as_deref() == selected)
    }

    /// The selected model's controls, once answered for it.
    pub fn answered_controls(&self) -> Option<&conduit_protocol::ModelControlList> {
        let selected = self.selected_model().map(|m| m.id.as_str());
        self.model_controls
            .as_ref()
            .filter(|c| selected.is_some() && c.model_id.as_deref() == selected)
    }

    /// Whether the open chat is one a coding agent answers: from the options
    /// for the chat and model on screen; until they answered (still out, or
    /// failed), it counts as one, so nothing that only another kind of chat
    /// allows (Regenerate, Edit, Compare) is offered on another chat's or
    /// another model's word.
    pub fn agent_chat(&self) -> bool {
        !self.options_answered() || self.options.agent_chat
    }

    /// The next list request's number, in the order they are sent.
    fn next_list_seq(&mut self) -> u64 {
        self.list_seq += 1;
        self.list_seq
    }

    /// Whether an answer for `query`, ordered `(session, revision, number)`,
    /// is newer than the list shown. One asked on an earlier daemon session
    /// is not: its picks and revisions are gone. Of this session's, the
    /// first answer for the chat shown, else one with a newer pick, or the
    /// same pick and asked later (a list shown from an earlier session is
    /// older than any of them). Older answers (a pick's answer put together
    /// before a list that came later, a list asked before the pick was
    /// made) are dropped.
    fn newer_answer(
        &self,
        query: &conduit_protocol::ModelListQuery,
        order: (u64, i64, u64),
    ) -> bool {
        order.0 == self.session
            && (self.models_for.as_ref() != Some(query) || order > self.shown_order)
    }

    /// The model the next message goes to: the `@` one, else the selected.
    pub fn next_model(&self) -> Option<&ModelSummary> {
        self.mention.as_ref().or_else(|| self.selected_model())
    }

    /// A new daemon session (a restart or a reconnect): its picks and their
    /// revisions start again, so the order of answers starts again too, and
    /// the new daemon may have lost the chat's pick. Everything the last
    /// session said about models goes ([`Self::forget_models`]), and every
    /// answer it still owes is dropped when it lands; the open chat, its
    /// draft and attachments stay, and the chat is listed again. A channel's
    /// options are its own, not a model's.
    pub fn reconnected(&mut self, cx: &mut Context<Self>) {
        self.session += 1;
        if self.channel.is_some() {
            return;
        }
        self.hold_gateway_files_again();
        self.forget_models();
        cx.notify();
        self.refresh_models(cx);
        // An `@` model's verdict asked of the last session is dropped when it
        // lands: asked again. Files held on this computer are held again
        // once the verdicts are in (their session is the last one).
        self.mention_route = None;
        self._mention_route = None;
        self.ask_mention_route(cx);
        self.verdict_failures = [0, 0];
        self._verdict_retry = [None, None];
    }

    /// Drops the list, the options, the model's effort and controls, and
    /// what is still asked for them: nothing a daemon session or account
    /// said before stays to be shown or acted on until it is answered again.
    fn forget_models(&mut self) {
        self.forget_approval_mode();
        self.models = None;
        self.models_for = None;
        self.list_failed = None;
        self._models = None;
        self.selecting = None;
        self._select = None;
        self.options = ComposerOptions::default();
        self.options_for = None;
        self.hermes_files_for = None;
        self._hermes_files = None;
        self._options = None;
        self.librechat = LibreChatComposer::default();
        self.model_options = None;
        self._model_options = None;
        self.model_controls = None;
        self._model_controls = None;
    }

    /// `models.list`, then `composer.options` (which depends on it).
    /// It replaces a list still on its way.
    pub fn refresh_models(&mut self, cx: &mut Context<Self>) {
        // A read is out again: Send waits for it rather than asking anew.
        self.list_failed = None;
        let query = self.list_query();
        let call = self.rpc.call::<methods::ModelsList>(&query);
        let scope = self.scope;
        let session = self.session;
        let seq = self.next_list_seq();
        self._models = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| match result {
                    // Another account's, another daemon session's, or another
                    // chat's: not this one's.
                    _ if s.scope != scope || s.session != session || s.list_query() != query => {}
                    // Older than the list shown.
                    Ok(list) if !s.newer_answer(&query, (session, list.revision, seq)) => {}
                    Ok(list) => {
                        s.set_models(list, query, seq, cx);
                        s.refresh_options(cx);
                    }
                    Err(e) => {
                        log::warn!("models.list: {e}");
                        s.list_failed = Some(query);
                        // With no list for the chat nothing can be sent: say
                        // so (Send or the picker asks again). A dropped
                        // connection asks again itself once it is back.
                        if !s.list_answered() && !e.is(codes::DISCONNECTED) {
                            cx.emit(ComposerEvent::ModelNotSelected(e.to_string()));
                        }
                    }
                });
            }),
        );
    }

    /// The open chat (None for a new or temporary chat): a reasoning pick
    /// is saved on it. A composer that keeps no draft (Quick Ask) has the
    /// chat it follows ([`Self::follow_chat`]).
    fn chat_id(&self) -> Option<String> {
        match &self.draft {
            Some(key) => key.chat_id.clone(),
            None => self.followed_chat.clone(),
        }
    }

    /// A composer that keeps no draft (Quick Ask) follows `chat_id`, the
    /// chat its first message made (None: a new one again): its lists,
    /// options and next turns are that chat's, never New Chat's.
    pub fn follow_chat(&mut self, chat_id: Option<String>, cx: &mut Context<Self>) {
        if self.followed_chat == chat_id {
            return;
        }
        self.followed_chat = chat_id;
        if self.channel.is_none() {
            self.refresh_models(cx);
        }
    }

    /// What `models.list` lists for: the open chat, or a new one (a chat
    /// that keeps no draft is a temporary one, where no coding agent
    /// answers).
    fn list_query(&self) -> conduit_protocol::ModelListQuery {
        conduit_protocol::ModelListQuery {
            chat_id: self.chat_id(),
            temporary: self.draft.is_none() && !self.saves_without_draft,
        }
    }

    /// Switch: the chat's saved agent [`Self::chat_agent`] for the next
    /// turns. A one-message model (`@`) goes, as choosing a model in the
    /// picker drops it, so the next message goes to the agent.
    pub fn switch_to_chat_agent(&mut self, id: &str, cx: &mut Context<Self>) {
        // The offer is the open chat's, asked again at the click.
        if self.chat_agent().is_none_or(|(agent, _)| agent != id) {
            return;
        }
        self.set_mention(None, cx);
        // A coding agent answers alone (the list may not offer it, so
        // `select_model` cannot tell).
        self.compare_with.clear();
        self.select_model(id, cx);
    }

    /// The coding agent the open chat was saved with, by id and as the
    /// picker names it, while another model is selected: the composer
    /// offers Switch to it. The daemon never selects it on its own.
    pub fn chat_agent(&self) -> Option<(String, String)> {
        // Only the open chat's own list offers it: never another chat's,
        // while the open one's is still out (or failed).
        if !self.list_answered() {
            return None;
        }
        let list = self.models.as_ref()?;
        // The daemon names it only while the chat's own pick is not it.
        let id = list.chat_agent.clone()?;
        let name = list
            .agent_names
            .get(&id)
            .cloned()
            .or_else(|| find_model(list, &id).map(|m| m.name.clone()))
            .unwrap_or_else(|| id.clone());
        Some((id, name))
    }

    /// `models.controls` for the selected model: none for a model without.
    pub fn refresh_model_controls(&mut self, cx: &mut Context<Self>) {
        let Some(model_id) = self.selected_model().map(|m| m.id.clone()) else {
            self.model_controls = None;
            return;
        };
        let call =
            self.rpc
                .call::<methods::ModelsControls>(&conduit_protocol::ModelControlsQuery {
                    model_id: Some(model_id.clone()),
                    chat_id: self.chat_id(),
                });
        let session = self.session;
        self._model_controls = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| match result {
                    _ if s.session != session => {}
                    Ok(list) if list.model_id.as_deref() == Some(model_id.as_str()) => {
                        s.model_controls = Some(list);
                        cx.notify();
                    }
                    Ok(_) => {}
                    Err(e) => log::info!("models.controls: {e}"),
                });
            },
        ));
    }

    /// Picks `value` for the selected model's control `key`, as its own
    /// settings on the server keep it; shown at once, and put back if the
    /// server refuses it.
    pub fn set_model_control(&mut self, key: &str, value: &str, cx: &mut Context<Self>) {
        let Some(model_id) = self.selected_model().map(|m| m.id.clone()) else {
            return;
        };
        let before = self.model_controls.clone();
        if let Some(list) = &mut self.model_controls
            && let Some(control) = list.controls.iter_mut().find(|c| c.key == key)
        {
            control.value = Some(value.to_string());
        }
        cx.notify();
        let call = self
            .rpc
            .call::<methods::ModelsSetControl>(&conduit_protocol::SetModelControl {
                model_id: Some(model_id),
                chat_id: self.chat_id(),
                key: key.to_string(),
                value: Some(value.to_string()),
            });
        let session = self.session;
        self._model_controls = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    // The last daemon session's word, after a new one began.
                    if s.session != session {
                        return;
                    }
                    match result {
                        Ok(list) => s.model_controls = Some(list),
                        Err(e) => {
                            log::warn!("models.setControl: {e}");
                            s.model_controls = before;
                            cx.emit(ComposerEvent::ControlNotSaved(e.to_string()));
                        }
                    }
                    cx.notify();
                });
            },
        ));
    }

    /// `models.options` for the selected model.
    pub fn refresh_model_options(&mut self, cx: &mut Context<Self>) {
        let Some(model_id) = self.selected_model().map(|m| m.id.clone()) else {
            self.model_options = None;
            return;
        };
        let call = self
            .rpc
            .call::<methods::ModelsOptions>(&conduit_protocol::ModelOptionsQuery {
                model_id: Some(model_id.clone()),
                chat_id: self.chat_id(),
            });
        let session = self.session;
        self._model_options = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| match result {
                    _ if s.session != session => {}
                    Ok(options) if options.model_id.as_deref() == Some(model_id.as_str()) => {
                        s.model_options = Some(options);
                        cx.notify();
                    }
                    Ok(_) => {}
                    Err(e) => log::info!("models.options: {e}"),
                });
            },
        ));
    }

    /// The picker's reasoning effort: `automatic`, a preset or a typed one.
    /// For a new chat it lands in its settings (as mobile's pending ones).
    pub fn set_reasoning_effort(&mut self, effort: &str, cx: &mut Context<Self>) {
        let Some(model_id) = self.selected_model().map(|m| m.id.clone()) else {
            return;
        };
        let chat_id = self.chat_id();
        let new_chat = chat_id.is_none();
        let (scope, session, round, asked) =
            (self.scope, self.session, self.draft_round, model_id.clone());
        let rev = self.params_rev;
        let call = self.rpc.call::<methods::ModelsSetReasoningEffort>(
            &conduit_protocol::SetReasoningEffort {
                model_id,
                chat_id,
                draft: if self.draft_params.is_null() {
                    serde_json::json!({})
                } else {
                    self.draft_params.clone()
                },
                effort: effort.to_string(),
            },
        );
        self._model_options = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    // Another draft, account or model since: not its answer.
                    if !s.still_asking(scope, session, round, &asked) {
                        return;
                    }
                    match result {
                        Ok(options) => {
                            // Settings saved since it was asked stay.
                            if new_chat
                                && s.params_rev == rev
                                && let Some(draft) = options.draft.clone()
                            {
                                s.set_params(draft);
                            }
                            s.model_options = Some(options);
                            cx.notify();
                        }
                        Err(e) => {
                            log::warn!("models.setReasoningEffort: {e}");
                            cx.emit(ComposerEvent::ModelNotSelected(e.to_string()));
                        }
                    }
                });
            },
        ));
    }

    /// Hermes' Fast tier, on or off.
    pub fn set_fast_tier(&mut self, on: bool, cx: &mut Context<Self>) {
        let model_id = self.selected_model().map(|m| m.id.clone());
        let (scope, session, round) = (self.scope, self.session, self.draft_round);
        let asked = model_id.clone().unwrap_or_default();
        let call = self
            .rpc
            .call::<methods::ModelsSetFastTier>(&conduit_protocol::SetFastTier { model_id, on });
        self._model_options = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    if !s.still_asking(scope, session, round, &asked) {
                        return;
                    }
                    match result {
                        Ok(options) => {
                            s.model_options = Some(options);
                            cx.notify();
                        }
                        Err(e) => {
                            log::warn!("models.setFastTier: {e}");
                            cx.emit(ComposerEvent::ModelNotSelected(e.to_string()));
                        }
                    }
                });
            },
        ));
    }

    /// Whether an answer asked in `scope`, daemon `session` and draft
    /// `round` for `model_id` is still this composer's: same account, same
    /// daemon session, same draft, same model.
    fn still_asking(&self, scope: u64, session: u64, round: u64, model_id: &str) -> bool {
        self.scope == scope
            && self.session == session
            && self.draft_round == round
            && self.selected_model().is_some_and(|m| m.id == model_id)
    }

    /// Pins or unpins a model in the account's settings.
    pub fn set_pinned(&mut self, id: &str, pinned: bool, cx: &mut Context<Self>) {
        // Shown at once; the daemon's answer replaces it.
        if let Some(list) = &mut self.models
            && let Some(m) = list.models.iter_mut().find(|m| m.id == id)
        {
            m.pinned = pinned;
        }
        cx.notify();
        let call = self
            .rpc
            .call::<methods::ModelsSetPinned>(&conduit_protocol::SetModelPinned {
                id: id.to_string(),
                pinned,
                chat_id: self.chat_id(),
            });
        let call = futures::FutureExt::shared(call);
        // The sidebar lists the pinned models, and a pin publishes no
        // `models.changed`: it reads them again once the pin is answered,
        // whatever list this composer asks for meanwhile (which drops the
        // task below).
        let pinned = call.clone();
        cx.spawn(async move |_, cx: &mut AsyncApp| {
            let _ = pinned.await;
            cx.update(|cx| {
                if let Some(list) = cx
                    .try_global::<crate::AppState>()
                    .map(|a| a.stores.chat_list.clone())
                {
                    list.update(cx, |c, cx| c.refresh_pinned_models(cx));
                }
            });
        })
        .detach();
        let query = self.list_query();
        let session = self.session;
        let seq = self.next_list_seq();
        self._models = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| match result {
                    // The pin answers with the chat's list: shown while that
                    // chat is (when newer than the list shown), read again
                    // otherwise. A temporary chat's is read again too: the
                    // pin's answer is New Chat's.
                    Ok(list) if s.list_query() == query && !query.temporary => {
                        if s.newer_answer(&query, (session, list.revision, seq)) {
                            s.set_models(list, query, seq, cx);
                            // It can show a pick whose own answer it
                            // overtook, which then never asks for options.
                            if !s.options_answered() {
                                s.refresh_options(cx);
                            }
                        }
                    }
                    Ok(_) => s.refresh_models(cx),
                    Err(e) => {
                        log::warn!("models.setPinned: {e}");
                        s.refresh_models(cx);
                    }
                });
            }),
        );
    }

    fn set_models(
        &mut self,
        mut list: ModelList,
        query: conduit_protocol::ModelListQuery,
        seq: u64,
        cx: &mut Context<Self>,
    ) {
        self.shown_order = (self.session, list.revision, seq);
        // A temporary chat offers no coding agent (none can answer there),
        // whichever answer the list came with (a pick's answer is for a
        // chat that is not temporary): a selected agent is then hidden, and
        // the next turn names the model shown.
        if query.temporary {
            list.agents.clear();
        }
        // An `@` model that is no longer offered is dropped.
        if let Some(m) = &self.mention
            && find_model(&list, &m.id).is_none()
        {
            self.mention = None;
        }
        self.models = Some(list);
        self.models_for = Some(query);
        self.list_failed = None;
        self.follow_model_options(cx);
        self.release_held(cx);
        cx.notify();
    }

    /// Asks for the picker's extras again when the selected model is not
    /// the one they are for.
    fn follow_model_options(&mut self, cx: &mut Context<Self>) {
        let selected = self.selected_model().map(|m| m.id.clone());
        let shown = self.model_options.as_ref().and_then(|o| o.model_id.clone());
        if selected != shown {
            self.refresh_model_options(cx);
        }
        let controls = self
            .model_controls
            .as_ref()
            .and_then(|c| c.model_id.clone());
        if selected != controls {
            self.refresh_model_controls(cx);
        }
    }

    /// `models.select`: the daemon keeps it with the account.
    pub fn select_model(&mut self, id: &str, cx: &mut Context<Self>) {
        // A pick wins over a folder's default, including one still being
        // looked up.
        self.draft_model = None;
        self._draft_model = None;
        self.draft_model_out = false;
        // A coding agent answers alone: a comparison prepared before goes.
        if self
            .models
            .as_ref()
            .and_then(|list| find_model(list, id))
            .is_some_and(|m| m.agent.is_some())
        {
            self.compare_with.clear();
        }
        // Shown at once; the daemon's answer replaces it.
        if let Some(list) = &mut self.models {
            list.selected_id = Some(id.to_string());
        }
        // The daemon keeps the pick for this chat; its answer is the chat's
        // list, shown while that chat is (the composer keeps nothing).
        let scope = self.scope;
        cx.notify();
        // A temporary chat's pick is its own, never New Chat's.
        let call = self.rpc.call::<methods::ModelsSelect>(&SelectModel {
            id: id.to_string(),
            chat_id: self.chat_id(),
            temporary: self.list_query().temporary,
        });
        // Its answer is the chat's, under whatever id it has by then, and is
        // shown when it is ordered after the list shown then (its pick is
        // newer, or as new and asked later).
        let session = self.session;
        let seq = self.next_list_seq();
        self.selecting = Some((seq, self.list_query()));
        // Until the core answers for the pick, its files wait (Send takes
        // none); then they go where it says.
        self.release_held(cx);
        self._select = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    if s.scope != scope || s.selecting.as_ref().is_none_or(|(n, _)| *n != seq) {
                        return;
                    }
                    let Some((_, query)) = s.selecting.take() else {
                        return;
                    };
                    if s.list_query() == query {
                        match result {
                            Ok(list) => {
                                if s.newer_answer(&query, (session, list.revision, seq)) {
                                    s.set_models(list, query, seq, cx);
                                    s.refresh_options(cx);
                                }
                            }
                            Err(e) => {
                                cx.emit(ComposerEvent::ModelNotSelected(e.to_string()));
                                // The list shown still names the refused
                                // pick, so it is no longer this chat's
                                // answer: files (and Send) wait for it to
                                // be read again, and a read that fails is
                                // asked again as any failed one is.
                                s.models_for = None;
                                s.refresh_models(cx);
                            }
                        }
                    }
                    s.release_held(cx);
                });
            }),
        );
    }

    /// `composer.options` (and `librechat.composer` for the model);
    /// switches they no longer offer go off.
    pub fn refresh_options(&mut self, cx: &mut Context<Self>) {
        // A channel's options are its own (`for_channel`), not a model's.
        if self.channel.is_some() {
            return;
        }
        // The options are the shown model's: the next turn goes to it.
        let answers = self.options_key();
        self.route_pending = true;
        let (chat, model_id, folder) = answers.clone();
        let call =
            self.rpc
                .call::<methods::ComposerOptions>(&conduit_protocol::ComposerOptionsQuery {
                    chat_id: chat.clone(),
                    model_id: model_id.clone(),
                    folder_id: folder,
                });
        let scope = self.scope;
        let session = self.session;
        let librechat = self
            .rpc
            .call::<methods::LibrechatComposer>(&LibreChatComposerTarget { model_id });
        self._options = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let (options, librechat) = futures::join!(call, librechat);
                let _ = this.update(cx, |s, cx| {
                    // Another account's answers, another chat's, or
                    // another model's (picked away from while they were
                    // out), or the last daemon session's, never fill
                    // this one's nor clear anything.
                    if s.scope != scope || s.session != session || s.options_key() != answers {
                        return;
                    }
                    match options {
                        Ok(options) => {
                            s.route_pending = false;
                            let placed = options.attachment_route.is_some();
                            // A daemon without LibreChat answers as none.
                            s.librechat = librechat.unwrap_or_default();
                            s.options_for = Some(answers);
                            s.set_options(options, cx);
                            s.release_held(cx);
                            s.verdict_read(VERDICT_SELECTED, placed, cx);
                        }
                        Err(e) => {
                            // The last verdict stays stale: files wait for
                            // the next read, never go where it said.
                            log::warn!("composer.options: {e}");
                            s.verdict_read(VERDICT_SELECTED, false, cx);
                        }
                    }
                });
            }),
        );
    }

    /// LibreChat's switches for the model: `(tool id, which)`.
    pub fn librechat_tools(&self) -> Vec<(String, LibreChatTool)> {
        let lc = &self.librechat;
        let mut tools = Vec::new();
        if let Some(id) = &lc.web_search_tool_id {
            tools.push((id.clone(), LibreChatTool::WebSearch));
        }
        if let Some(id) = &lc.code_interpreter_tool_id {
            tools.push((id.clone(), LibreChatTool::CodeInterpreter));
        }
        if let Some(id) = &lc.file_search_tool_id {
            tools.push((id.clone(), LibreChatTool::FileSearch));
        }
        for server in &lc.mcp_servers {
            tools.push((
                server.tool_id.clone(),
                LibreChatTool::Mcp {
                    name: server.name.clone(),
                    needs_connection: server.needs_connection,
                },
            ));
        }
        tools
    }

    fn set_options(&mut self, options: ComposerOptions, cx: &mut Context<Self>) {
        self.web_search &= options.web_search;
        self.image_generation &= options.image_generation;
        // A choice made stays visible to be turned off, with why it will not
        // run ([`Self::code_interpreter_block`]), as mobile's pill does; it
        // goes only where no Open WebUI turn will take it.
        if !options.code_interpreter && options.code_interpreter_block.is_none() {
            self.code_interpreter = false;
        }
        let librechat = self.librechat_tools();
        let offered: BTreeSet<&str> = options
            .tools
            .iter()
            .chain(&options.mcp_tools)
            .map(|t| t.id.as_str())
            .chain(librechat.iter().map(|(id, _)| id.as_str()))
            .collect();
        self.tool_ids.retain(|id| offered.contains(id.as_str()));
        // Filters start from the model's own defaults, until the user picks.
        let filters: BTreeSet<&str> = options.filters.iter().map(|f| f.id.as_str()).collect();
        if self.filters_touched {
            self.filter_ids.retain(|id| filters.contains(id.as_str()));
        } else {
            self.filter_ids = options
                .filter_defaults
                .iter()
                .filter(|id| filters.contains(id.as_str()))
                .cloned()
                .collect();
        }
        let paths = options.hermes_paths;
        self.options = options;
        if !paths {
            self.forget_approval_mode();
        } else if self.approval_mode.is_none() && self._approval.is_none() {
            self.load_approval_mode(cx);
        }
        cx.notify();
    }

    fn forget_approval_mode(&mut self) {
        self.approval_mode = None;
        self.approval_confirmed = None;
        self.approval_change += 1;
        self.approval_refused = false;
        self._approval = None;
    }

    fn forget_hermes_completions(&mut self) {
        self.path_results = None;
        self.arg_results = None;
        for slot in [Search::HermesPaths, Search::HermesArgs] {
            self.searched[slot as usize] = None;
            self._searches[slot as usize] = None;
        }
    }

    /// Another Hermes connection is in use (or Hermes was turned off or
    /// on): its commands, completions and approval mode are read anew.
    pub fn hermes_connection_changed(&mut self, cx: &mut Context<Self>) {
        self.hold_gateway_files_again();
        // Verdicts read of the last connection are not this one's: asked again.
        self.mention_route = None;
        self._mention_route = None;
        self.ask_mention_route(cx);
        self.refresh_options(cx);
        self.release_held(cx);
        self.forget_hermes_completions();
        self.forget_approval_mode();
        self.hermes_commands_failed = false;
        self.hermes_catalog_round += 1;
        if self.prompts_hermes {
            self.prompts = None;
            self.hermes_commands.clear();
        }
        if self.options.hermes_paths {
            self.load_approval_mode(cx);
        }
        cx.notify();
    }

    /// What a Hermes completion answers: the chat and the text typed.
    fn hermes_key(&self, text: &str) -> String {
        format!("{}\u{1f}{text}", self.chat_id().unwrap_or_default())
    }

    /// The gateway's paths for the `@` word `word` in this chat, once they
    /// have answered for it.
    pub fn hermes_paths(&self, word: &str) -> &[conduit_protocol::HermesCompletionDto] {
        let key = self.hermes_key(word);
        match &self.path_results {
            Some((answered, items)) if *answered == key => items,
            _ => &[],
        }
    }

    /// The gateway's completions for the command words `text` in this chat,
    /// once they have answered for it.
    pub fn hermes_args(&self, text: &str) -> Option<&conduit_protocol::HermesCompletions> {
        let key = self.hermes_key(text);
        self.arg_results
            .as_ref()
            .filter(|(answered, _)| *answered == key)
            .map(|(_, list)| list)
    }

    // ── Hermes: commands, completions, approval mode ───────────────────

    /// The Hermes command `text` starts with (by its name or an alias),
    /// and the words after it.
    pub fn hermes_command<'a>(
        &self,
        text: &'a str,
    ) -> Option<(&conduit_protocol::HermesCommandDto, &'a str)> {
        // Commands read for a Hermes chat are no other chat's.
        if !self.prompts_hermes || !self.is_hermes_for_certain() {
            return None;
        }
        hermes_command_in(&self.hermes_commands, text)
    }

    /// `hermes.completePath` for the `@` word typed (as typed: paths are
    /// case-sensitive).
    pub fn search_hermes_paths(&mut self, word: &str, cx: &mut Context<Self>) {
        let params = conduit_protocol::HermesCompleteRequest {
            chat_id: self.chat_id(),
            text: word.to_string(),
        };
        let key = self.hermes_key(word);
        self.search::<methods::HermesCompletePath>(
            Search::HermesPaths,
            &key,
            params,
            cx,
            |s, list| {
                let asked = s.searched[Search::HermesPaths as usize]
                    .clone()
                    .unwrap_or_default();
                s.path_results = Some((asked, list.items));
            },
        );
    }

    /// `hermes.completeSlash` for a command's words: `text` is the message
    /// so far.
    pub fn complete_hermes_args(&mut self, text: &str, cx: &mut Context<Self>) {
        let params = conduit_protocol::HermesCompleteRequest {
            chat_id: self.chat_id(),
            text: text.to_string(),
        };
        let key = self.hermes_key(text);
        self.search::<methods::HermesCompleteSlash>(
            Search::HermesArgs,
            &key,
            params,
            cx,
            |s, list| {
                let asked = s.searched[Search::HermesArgs as usize]
                    .clone()
                    .unwrap_or_default();
                s.arg_results = Some((asked, list));
            },
        );
    }

    /// Reads the gateway's approval mode again (the model menu opens): the
    /// mode is the gateway's, and another window, or Hermes itself, may have
    /// changed it since this composer read it.
    pub fn refresh_approval_mode(&mut self, cx: &mut Context<Self>) {
        if self.options.hermes_paths
            && self._approval.is_none()
            && self.approval_sets_out.get() == 0
        {
            self.load_approval_mode(cx);
        }
    }

    /// `hermes.approvalMode.get`: when a Desktop Gateway composer first
    /// shows, and each time its model menu opens.
    fn load_approval_mode(&mut self, cx: &mut Context<Self>) {
        let call = self.rpc.call::<methods::HermesApprovalModeGet>(&NoParams);
        let scope = self.scope;
        let change = self.approval_change;
        self._approval = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    if s.scope != scope || s.approval_change != change {
                        return;
                    }
                    // Done: a failed read is asked again with the next options.
                    s._approval = None;
                    match result {
                        Ok(mode) => {
                            s.approval_confirmed = Some(mode.clone());
                            s.approval_confirmed_change = change;
                            s.approval_mode = Some(mode);
                        }
                        Err(e) => log::info!("hermes.approvalMode.get: {e}"),
                    }
                    cx.notify();
                });
            }),
        );
    }

    /// Sets when the agent asks before acting, on `connection` (the Hermes
    /// connection in use). Shown at once; put back if the gateway refuses.
    pub fn set_approval_mode(
        &mut self,
        mode: &str,
        connection: Option<String>,
        cx: &mut Context<Self>,
    ) -> Task<Result<(), RpcError>> {
        self.approval_change += 1;
        let change = self.approval_change;
        self.approval_refused = false;
        // A read still out would answer for the mode before this change.
        self._approval = None;
        if let Some(current) = &mut self.approval_mode {
            current.mode = Some(mode.to_string());
        }
        cx.notify();
        let call = self.rpc.call::<methods::HermesApprovalModeSet>(
            &conduit_protocol::HermesApprovalModeSet {
                mode: mode.to_string(),
                connection,
            },
        );
        let scope = self.scope;
        let out = ApprovalSetOut::begin(&self.approval_sets_out);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            // Counted until it is answered, or dropped unanswered.
            let _out = out;
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                if s.scope != scope {
                    return;
                }
                // Answers may come out of order: an older one never
                // replaces a newer confirmation.
                let confirmed = match &result {
                    Ok(kept) if change >= s.approval_confirmed_change => {
                        s.approval_confirmed = Some(kept.clone());
                        s.approval_confirmed_change = change;
                        true
                    }
                    _ => false,
                };
                // A later change shows its own answer; refused already,
                // it left the gateway with this one.
                if s.approval_change != change {
                    if confirmed && s.approval_refused {
                        s.approval_mode = s.approval_confirmed.clone();
                        cx.notify();
                    }
                    return;
                }
                match &result {
                    Ok(kept) => s.approval_mode = Some(kept.clone()),
                    Err(_) => {
                        s.approval_refused = true;
                        s.approval_mode = s.approval_confirmed.clone();
                    }
                }
                cx.notify();
            });
            result.map(|_| ())
        })
    }

    pub fn toggle_web_search(&mut self, cx: &mut Context<Self>) {
        self.web_search = self.options.web_search && !self.web_search;
        cx.notify();
    }

    pub fn toggle_image_generation(&mut self, cx: &mut Context<Self>) {
        self.image_generation = self.options.image_generation && !self.image_generation;
        cx.notify();
    }

    pub fn toggle_tool(&mut self, id: &str, cx: &mut Context<Self>) {
        if !self.tool_ids.remove(id) {
            self.tool_ids.insert(id.to_string());
        }
        cx.notify();
    }

    pub fn toggle_filter(&mut self, id: &str, cx: &mut Context<Self>) {
        if !self.filter_ids.remove(id) {
            self.filter_ids.insert(id.to_string());
        }
        self.filters_touched = true;
        cx.notify();
    }

    /// The code interpreter, on or off. Turning it on needs the server's
    /// offer; turning it off always works.
    pub fn toggle_code_interpreter(&mut self, cx: &mut Context<Self>) {
        self.code_interpreter = !self.code_interpreter
            && self.options.code_interpreter
            && self.options.code_interpreter_block.is_none();
        cx.notify();
    }

    /// Why the chosen code interpreter will not run for this model (the
    /// core's `CodeInterpreterBlock` name), when it will not.
    pub fn code_interpreter_block(&self) -> Option<&str> {
        self.options.code_interpreter_block.as_deref()
    }

    pub fn set_mention(&mut self, model: Option<ModelSummary>, cx: &mut Context<Self>) {
        self.mention = model;
        self.ask_mention_route(cx);
        self.release_held(cx);
        cx.notify();
    }

    /// A verdict read answered (`placed`: with where the files go) or not,
    /// for the selected model or the `@` one ([`VERDICT_SELECTED`],
    /// [`VERDICT_MENTION`]): each keeps its own failures and retry, so one
    /// answering never cancels the other's. Unread, the files wait and the
    /// person is told once; it is asked again after a wait that grows with
    /// each failure in a row.
    fn verdict_read(&mut self, which: usize, placed: bool, cx: &mut Context<Self>) {
        if placed {
            self.verdict_failures[which] = 0;
            self._verdict_retry[which] = None;
            return;
        }
        if self.verdict_failures.iter().all(|n| *n == 0) && !self.attachments.is_empty() {
            cx.emit(ComposerEvent::VerdictUnavailable);
        }
        self.verdict_failures[which] = (self.verdict_failures[which] + 1).min(6);
        let wait = HERMES_FILES_RETRY * self.verdict_failures[which];
        let (scope, session) = (self.scope, self.session);
        self._verdict_retry[which] = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                cx.background_executor().timer(wait).await;
                let _ = this.update(cx, |s, cx| {
                    if s.scope != scope || s.session != session {
                        return;
                    }
                    if which == VERDICT_MENTION {
                        s.mention_route = None;
                        s._mention_route = None;
                        s.ask_mention_route(cx);
                    } else {
                        s.refresh_options(cx);
                    }
                });
            },
        ));
    }

    /// Where a file held on this computer goes when the message is sent:
    /// the name of the Direct connection of the model it was held for, or
    /// `None` with `true` for Apple's on-device model. None when it is not
    /// held here.
    pub fn held_destination(&self, a: &Attachment) -> Option<(Option<String>, bool)> {
        if !a.on_device() {
            return None;
        }
        let (model_id, _, _) = a.held_for.as_ref()?;
        let model = self
            .models
            .as_ref()?
            .models
            .iter()
            .chain(self.mention.iter())
            .find(|m| &m.id == model_id)?;
        if is_apple_on_device(model) {
            return Some((None, true));
        }
        Some((
            model
                .connection
                .clone()
                .or_else(|| Some(model.name.clone())),
            false,
        ))
    }

    /// The model the person means the next message for: the `@` one, else
    /// the chat's once its own list has answered (before that the list shown
    /// may be the last chat's). None when not known.
    fn intended_model(&self) -> Option<String> {
        if let Some(m) = &self.mention {
            return Some(m.id.clone());
        }
        self.list_answered()
            .then(|| self.selected_model().map(|m| m.id.clone()))
            .flatten()
    }

    /// The model and chat the next message goes to, for a file held on this
    /// computer.
    fn held_for_now(&self) -> Option<HeldFor> {
        Some((self.next_model()?.id.clone(), self.chat_id(), self.session))
    }

    /// Where file `id` is held on this computer: the next message's model
    /// and chat, beside the message's other files there, so the daemon
    /// checks the core's limits for the whole message.
    fn direct_target(&self, id: u64) -> DirectTarget {
        let (model, chat, _) = self.held_for_now().unwrap_or_default();
        let tray = self
            .tray_before(id)
            .map(|a| {
                let image = a
                    .content_type
                    .as_deref()
                    .is_some_and(|t| t.starts_with("image/"));
                (a.name.clone(), a.size, image)
            })
            .collect();
        DirectTarget { model, chat, tray }
    }

    /// What the verdict for an `@` model answers for: the chat, that model
    /// and a new chat's folder.
    fn mention_key(&self) -> Option<OptionsKey> {
        let model = self.mention.as_ref()?;
        let (chat, _, folder) = self.options_key();
        Some((chat, Some(model.id.clone()), folder))
    }

    /// Asks the core where an `@` model's files go (`composer.options` for
    /// that model): until it answers, they wait.
    fn ask_mention_route(&mut self, cx: &mut Context<Self>) {
        let Some(key) = self.mention_key() else {
            self.mention_route = None;
            self._mention_route = None;
            return;
        };
        if self
            .mention_route
            .as_ref()
            .is_some_and(|(k, _, _)| *k == key)
        {
            return;
        }
        let (chat, model_id, folder) = key.clone();
        let call =
            self.rpc
                .call::<methods::ComposerOptions>(&conduit_protocol::ComposerOptionsQuery {
                    chat_id: chat,
                    model_id,
                    folder_id: folder,
                });
        let (scope, session, round) = (self.scope, self.session, self.gateway_round);
        self._mention_route = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let options = call.await;
                let _ = this.update(cx, |s, cx| {
                    // Another account, daemon session or Hermes connection, or
                    // another `@` model: not this message's verdict.
                    if s.scope != scope
                        || s.session != session
                        || s.gateway_round != round
                        || s.mention_key() != Some(key.clone())
                    {
                        return;
                    }
                    match options {
                        Ok(o) => {
                            let placed = o.attachment_route.is_some();
                            s.mention_route = Some((key, o.attachment_route, o.direct_limits));
                            s.release_held(cx);
                            s.verdict_read(VERDICT_MENTION, placed, cx);
                        }
                        Err(e) => {
                            log::warn!("composer.options for the @ model: {e}");
                            s.verdict_read(VERDICT_MENTION, false, cx);
                        }
                    }
                });
            },
        ));
    }

    /// The core's verdict on where the next message's files go, once it has
    /// answered for that message's model (an `@` one's own, else the shown
    /// model's options); None until then, and while the chat's own models,
    /// a pick or a folder's model are still out.
    pub fn route(&self) -> Option<&AttachmentRouteDto> {
        if self.mention.is_some() {
            let key = self.mention_key()?;
            return match &self.mention_route {
                Some((k, route, _)) if *k == key => route.as_ref(),
                _ => None,
            };
        }
        // Asked again (another Hermes connection, a reconnect): the last
        // answer is not this one's until the new one lands.
        if !self.models_settled() || self.route_pending {
            return None;
        }
        self.answered_options()?.attachment_route.as_ref()
    }

    /// Every file added before `id` and not refused, held or still on its
    /// way (read or converted, not placed yet, included): files added
    /// together are counted in order, whichever is read first, and the last
    /// over the limits is the one refused.
    fn tray_before(&self, id: u64) -> impl Iterator<Item = &Attachment> {
        self.attachments.iter().filter(move |a| {
            a.local_id < id && matches!(a.to, None | Some(UploadTo::Device)) && !a.failed()
        })
    }

    /// Whether a file in the tray `judged` was judged beside has been
    /// refused, removed or resized since.
    fn tray_changed(&self, judged: &[(u64, u64)]) -> bool {
        judged.iter().any(|(id, size)| {
            !self
                .attachments
                .iter()
                .any(|a| a.local_id == *id && a.size == *size && !a.failed())
        })
    }

    /// What one message to the next message's model may carry, when the
    /// core keeps its files on this computer ([`Files::Device`]).
    pub fn direct_limits(&self) -> Option<&DirectAttachmentLimitsDto> {
        if self.mention.is_some() {
            let key = self.mention_key()?;
            return match &self.mention_route {
                Some((k, _, limits)) if *k == key => limits.as_ref(),
                _ => None,
            };
        }
        if self.route_pending {
            return None;
        }
        self.answered_options()?.direct_limits.as_ref()
    }

    // ── Prompts and knowledge ───────────────────────────────────────────

    /// Whether the composer writes to Hermes: a Hermes session's chat, or
    /// the Hermes model chosen for a new one.
    pub fn is_hermes(&self) -> bool {
        self.chat_id()
            .is_some_and(|id| id.starts_with("local:hermes_"))
            || self
                .selected_model()
                .is_some_and(|m| m.id.starts_with("hermes:"))
    }

    /// [`Self::is_hermes`], going by the model only once the open chat's own
    /// list has answered: until then the model named is the last chat's.
    fn is_hermes_for_certain(&self) -> bool {
        self.chat_id()
            .is_some_and(|id| id.starts_with("local:hermes_"))
            || (self.list_answered()
                && self
                    .selected_model()
                    .is_some_and(|m| m.id.starts_with("hermes:")))
    }

    /// The agent's skills were read again (Reload Skills) on
    /// `hermes_connection`, the one in use: a Hermes chat's `/` list is read
    /// again now, so a menu that is open shows them.
    pub fn reload_hermes_prompts(
        &mut self,
        hermes_connection: Option<String>,
        cx: &mut Context<Self>,
    ) {
        if !self.prompts_hermes {
            return;
        }
        self.prompts = None;
        if self.is_hermes() {
            self.load_prompts(hermes_connection, cx);
        }
    }

    /// What `/` lists, once (and again after `reset`, or when the chat
    /// moves between Hermes and the rest): saved prompts (`prompts.list`),
    /// or in a Hermes chat the agent's commands (`hermes.catalog`), as
    /// mobile's composer sources its `/` overlay.
    pub fn load_prompts(&mut self, hermes_connection: Option<String>, cx: &mut Context<Self>) {
        let hermes = self.is_hermes();
        if self.prompts.is_some()
            && self.prompts_hermes == hermes
            && (!hermes || self.prompts_connection == hermes_connection)
        {
            return;
        }
        self.prompts = Some(vec![]);
        self.prompts_hermes = hermes;
        self.prompts_connection = hermes.then(|| hermes_connection.clone()).flatten();
        let scope = self.scope;
        if hermes {
            let call = self.rpc.call::<methods::HermesCatalog>(&NoParams);
            let round = self.hermes_catalog_round;
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    // Another account's, the chat left Hermes since,
                    // another connection's commands were asked for since,
                    // or another connection came into use since.
                    if s.scope != scope
                        || !s.prompts_hermes
                        || s.prompts_connection != hermes_connection
                        || s.hermes_catalog_round != round
                    {
                        return;
                    }
                    match result {
                        Ok(catalog) => {
                            s.prompts = Some(hermes_prompts(&catalog));
                            s.hermes_commands = catalog.commands;
                            s.hermes_commands_failed = false;
                        }
                        Err(e) => {
                            log::info!("hermes.catalog: {e}");
                            s.prompts = None;
                            s.hermes_commands.clear();
                            s.hermes_commands_failed = true;
                        }
                    }
                    cx.notify();
                });
            })
            .detach();
            return;
        }
        let call = self.rpc.call::<methods::PromptsList>(&NoParams);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                // Another account's list never fills this one's, nor a
                // Hermes chat's (moved there since).
                if s.scope != scope || s.prompts_hermes {
                    return;
                }
                match result {
                    Ok(list) => s.prompts = Some(list.prompts),
                    Err(e) => {
                        log::info!("prompts.list: {e}");
                        s.prompts = None;
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// `prompts.render`: the text, or the fields to ask for.
    /// The account scope: [`Self::reset`] moves it on.
    pub fn scope(&self) -> u64 {
        self.scope
    }

    pub fn render_prompt(
        &self,
        request: RenderPrompt,
        cx: &mut Context<Self>,
    ) -> Task<Result<RenderedPrompt, RpcError>> {
        let call = self.rpc.call::<methods::PromptsRender>(&request);
        cx.background_spawn(call)
    }

    /// `mentions.search` for what follows an `@`.
    pub fn search_mentions(&mut self, query: &str, cx: &mut Context<Self>) {
        if !self.options.mentions {
            return;
        }
        // In a channel: its members and the channels to link.
        if let Some(channel_id) = self.channel.clone() {
            let params = conduit_protocol::ChannelMentionQuery {
                channel_id,
                query: query.to_string(),
            };
            self.search::<methods::ChannelsMentions>(
                Search::Mentions,
                query,
                params,
                cx,
                |s, list| s.mention_results = list,
            );
            return;
        }
        self.search::<methods::MentionsSearch>(
            Search::Mentions,
            query,
            search(query),
            cx,
            |s, list| s.mention_results = list,
        );
    }

    /// `context.search` for what follows a `#`.
    pub fn search_context(&mut self, query: &str, cx: &mut Context<Self>) {
        self.search::<methods::ContextSearch>(
            Search::Context,
            query,
            search(query),
            cx,
            |s, list| s.context_results = list.items,
        );
    }

    /// `skills.search` for what follows a `$`.
    pub fn search_skills(&mut self, query: &str, cx: &mut Context<Self>) {
        self.search::<methods::SkillsSearch>(
            Search::Skills,
            query,
            search(query),
            cx,
            |s, list| s.skill_results = list.items,
        );
    }

    /// Asks `M` 150 ms after `query` last changed, and keeps its answer.
    /// Replacing the task drops a search still waiting: only the query
    /// typed last is asked, once its pause is over. A failed one empties
    /// its list and may be asked again; an older account's answer is
    /// dropped.
    fn search<M>(
        &mut self,
        kind: Search,
        query: &str,
        params: M::Params,
        cx: &mut Context<Self>,
        keep: fn(&mut Self, M::Result),
    ) where
        M: conduit_protocol::RpcMethod,
        M::Params: 'static,
        M::Result: Default + Send + 'static,
    {
        let slot = kind as usize;
        if self.searched[slot].as_deref() == Some(query) {
            return;
        }
        self.searched[slot] = Some(query.to_string());
        let rpc = self.rpc.clone();
        let scope = self.scope;
        self._searches[slot] = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                cx.background_executor()
                    .timer(Duration::from_millis(150))
                    .await;
                let result = rpc.call::<M>(&params).await;
                let _ = this.update(cx, |s, cx| {
                    if s.scope != scope {
                        return;
                    }
                    match result {
                        Ok(r) => keep(s, r),
                        Err(e) => {
                            log::info!("composer search: {e}");
                            keep(s, M::Result::default());
                            // The same query may be asked again.
                            s.searched[slot] = None;
                        }
                    }
                    cx.notify();
                });
            },
        ));
    }

    /// `files.list`: the account's files on the server, for the picker.
    pub fn server_files(
        &self,
        query: &str,
        cx: &mut Context<Self>,
    ) -> Task<Result<ServerFileList, RpcError>> {
        let call = self.rpc.call::<methods::FilesList>(&search(query));
        cx.background_spawn(call)
    }

    /// `context.fetchUrl`: a web page's text or a YouTube transcript.
    pub fn fetch_url(
        &self,
        url: &str,
        cx: &mut Context<Self>,
    ) -> Task<Result<FetchedUrl, RpcError>> {
        let call = self.rpc.call::<methods::ContextFetchUrl>(&FetchUrl {
            url: url.to_string(),
        });
        cx.background_spawn(call)
    }

    pub fn add_context(&mut self, item: ContextAttachmentDto, cx: &mut Context<Self>) {
        let same = |c: &ContextAttachmentDto| {
            c.kind == item.kind
                && match (&c.file_id, &item.file_id) {
                    (Some(a), Some(b)) => a == b,
                    _ => c.id == item.id || (c.url.is_some() && c.url == item.url),
                }
        };
        if !self.context.iter().any(same) {
            self.context.push(item);
        }
        cx.notify();
    }

    pub fn remove_context(&mut self, id: &str, cx: &mut Context<Self>) {
        self.context.retain(|c| c.id != id);
        cx.notify();
    }

    pub fn add_knowledge(&mut self, item: KnowledgeSummary, cx: &mut Context<Self>) {
        if !self.knowledge.iter().any(|k| k.id == item.id) {
            self.knowledge.push(item);
        }
        cx.notify();
    }

    pub fn remove_knowledge(&mut self, id: &str, cx: &mut Context<Self>) {
        self.knowledge.retain(|k| k.id != id);
        cx.notify();
    }

    // ── Attachments ─────────────────────────────────────────────────────

    /// Whether the next message's files may be uploaded: not to a Hermes
    /// session's chat or agent (chosen for the chat or with `@`), and not
    /// before the open chat's own models say which it is (the models shown
    /// until then are the last chat's).
    pub fn files(&self) -> Files {
        if self.channel.is_some() {
            return Files::Take;
        }
        if !self.goes_to_hermes() {
            // The core says where the files go (`attachmentRouteForChat`);
            // the composer keeps no rule of its own, and waits until it has.
            return match self.route().map(|r| r.destination.as_str()) {
                Some("openWebUi") => Files::Take,
                Some("device") => Files::Device,
                Some("libreChat") => Files::LibreChat,
                Some("refused") => Files::Refused,
                Some("hermes") => Files::Gateway,
                _ => Files::Unknown,
            };
        }
        // A chat other than a Hermes session's is stored on its server,
        // its messages' files with it: a Hermes agent's files stay out.
        if self.stored_on_server() {
            return Files::Hermes;
        }
        self.hermes_files()
    }

    /// Whether the open chat's own models have answered, with no pick or
    /// folder model still out: until then the models shown may be the last
    /// chat's.
    pub(crate) fn models_settled(&self) -> bool {
        self.list_answered() && self.selecting.is_none() && !self.draft_model_out
    }

    /// Whether the next message is known to go to Hermes: a Hermes session's
    /// chat, an `@` Hermes agent, or a Hermes agent the chat's own models
    /// chose.
    fn goes_to_hermes(&self) -> bool {
        self.channel.is_none()
            && (self.mention.as_ref().is_some_and(is_hermes_agent)
                || self
                    .chat_id()
                    .is_some_and(|id| id.starts_with("local:hermes_"))
                || (self.models_settled() && self.next_model().is_some_and(is_hermes_agent)))
    }

    /// An open chat that is not a Hermes session's: its server keeps it.
    fn stored_on_server(&self) -> bool {
        self.chat_id()
            .is_some_and(|id| !id.starts_with("local:hermes_"))
    }

    /// A Hermes agent's files: to its gateway where it said it takes them
    /// for this gateway round and this Hermes model, refused where it said
    /// it does not, and held while that is not known (asked, failed and to
    /// be asked again, or asked for another round or model).
    fn hermes_files(&self) -> Files {
        if self.hermes_files_for.is_none() || self.hermes_files_for != self.hermes_files_key() {
            return Files::Unknown;
        }
        match self.hermes_files_answer {
            GatewayFiles::Takes => Files::Gateway,
            GatewayFiles::Refuses => Files::Hermes,
            GatewayFiles::Asking | GatewayFiles::Failed => Files::Unknown,
        }
    }

    /// The Hermes model the next message goes to, when it goes to Hermes as
    /// far as is known now: a Hermes session's chat (its model, if the list
    /// said it), an `@` Hermes agent, or a Hermes agent chosen for the chat.
    fn hermes_target(&self) -> Option<Option<String>> {
        if self.channel.is_some() {
            return None;
        }
        if let Some(m) = self.mention.as_ref().filter(|m| is_hermes_agent(m)) {
            return Some(Some(m.id.clone()));
        }
        // The chat's own model only: before its list answers, the one shown
        // may be the last chat's.
        if !self.models_settled() {
            return None;
        }
        if self
            .chat_id()
            .is_some_and(|id| id.starts_with("local:hermes_"))
        {
            return Some(self.selected_model().map(|m| m.id.clone()));
        }
        self.next_model()
            .filter(|m| is_hermes_agent(m))
            .map(|m| Some(m.id.clone()))
    }

    fn hermes_files_key(&self) -> Option<(u64, Option<String>)> {
        self.hermes_target().map(|t| (self.gateway_round, t))
    }

    /// Asks whether the gateway takes files when the next message goes to
    /// Hermes and its answer is not for this round and model: as the
    /// options of that Hermes model, which wait for the gateway. A failed
    /// read is asked again after a wait.
    fn ask_hermes_files(&mut self, cx: &mut Context<Self>) {
        let Some(key) = self.hermes_files_key() else {
            return;
        };
        if self.hermes_files_for.as_ref() == Some(&key) {
            return;
        }
        self.hermes_files_for = Some(key.clone());
        self.hermes_files_answer = GatewayFiles::Asking;
        let call =
            self.rpc
                .call::<methods::ComposerOptions>(&conduit_protocol::ComposerOptionsQuery {
                    chat_id: self.chat_id(),
                    model_id: key.1.clone(),
                    folder_id: None,
                });
        let (scope, session) = (self.scope, self.session);
        self._hermes_files = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let answer = call.await;
                let wait = this.update(cx, |s, cx| {
                    if s.scope != scope
                        || s.session != session
                        || s.hermes_files_for != Some(key.clone())
                    {
                        return None;
                    }
                    let wait = match answer {
                        Ok(options) => {
                            match options.hermes_files {
                                Some(takes) => {
                                    s.hermes_files_failures = 0;
                                    s.hermes_files_answer = if takes {
                                        GatewayFiles::Takes
                                    } else {
                                        GatewayFiles::Refuses
                                    };
                                    None
                                }
                                // The gateway could not say: asked again.
                                None => {
                                    s.hermes_files_failures += 1;
                                    s.hermes_files_answer = GatewayFiles::Failed;
                                    Some(HERMES_FILES_RETRY * s.hermes_files_failures.min(6))
                                }
                            }
                        }
                        Err(e) => {
                            log::warn!("whether the gateway takes files: {e}");
                            s.hermes_files_failures += 1;
                            s.hermes_files_answer = GatewayFiles::Failed;
                            Some(HERMES_FILES_RETRY * s.hermes_files_failures.min(6))
                        }
                    };
                    s.release_held(cx);
                    cx.notify();
                    wait
                });
                let Ok(Some(wait)) = wait else {
                    return;
                };
                cx.background_executor().timer(wait).await;
                let _ = this.update(cx, |s, cx| {
                    if s.hermes_files_for == Some(key)
                        && s.hermes_files_answer == GatewayFiles::Failed
                    {
                        s.hermes_files_for = None;
                        s.release_held(cx);
                    }
                });
            },
        ));
    }

    /// False, with [`ComposerEvent::HermesFilesRefused`], when the next
    /// message goes to Hermes. Files whose destination is not known yet
    /// are taken and held ([`Self::upload`]).
    fn admit_files(&mut self, cx: &mut Context<Self>) -> bool {
        match self.refusal_for(self.files()) {
            None => true,
            Some(refusal) => {
                cx.emit(refusal);
                false
            }
        }
    }

    /// Whether files are taken for the next message (uploaded, held for
    /// the gateway, or held until where it goes is known); the + menu
    /// offers them only then.
    pub fn takes_files(&self) -> bool {
        self.refusal_for(self.files()).is_none()
    }

    /// The notice for files refused where the next message goes, or None
    /// where they are taken.
    fn refusal_for(&self, files: Files) -> Option<ComposerEvent> {
        match files {
            Files::Take | Files::Gateway | Files::Device | Files::Unknown => None,
            Files::Hermes => Some(self.hermes_refusal()),
            Files::Refused => Some(ComposerEvent::FilesRefusedForMessage),
            Files::LibreChat => Some(ComposerEvent::LibreChatFilesRefused),
        }
    }

    /// Why a Hermes agent's files are refused here ([`Files::Hermes`]).
    fn hermes_refusal(&self) -> ComposerEvent {
        if self.stored_on_server() {
            ComposerEvent::HermesFilesOnlyInHermesChats
        } else {
            ComposerEvent::HermesFilesRefused
        }
    }

    /// The daemon holds a Hermes chat's files only while it runs, for the
    /// connection they were held for: after a reconnect or on another
    /// connection, those it held are held again from the bytes kept here
    /// ([`Self::release_held`]), shown or parked.
    /// A gateway upload still running or waiting to be tried again is
    /// held again too: its answer would name a file the daemon may not
    /// hold.
    fn hold_gateway_files_again(&mut self) {
        self.gateway_round += 1;
        for a in self.attachments.iter_mut().chain(self.parked.iter_mut()) {
            if a.to == Some(UploadTo::HermesGateway)
                && a.bytes.is_some()
                && matches!(
                    a.state,
                    UploadState::Done { .. } | UploadState::Uploading { .. } | UploadState::Waiting
                )
            {
                a.attempt = 1;
                a.state = UploadState::Reading;
            }
        }
    }

    /// The files held for the open chat's models go on (or are refused)
    /// once the models say where the message goes. Only the files shown:
    /// a parked one is another chat's, decided when its draft is back.
    fn release_held(&mut self, cx: &mut Context<Self>) {
        self.ask_hermes_files(cx);
        let files = self.files();
        if files == Files::Unknown {
            return;
        }
        // Files the gateway holds go with a message to Hermes only: one to
        // another model leaves them out, to be held again with Try Again.
        if files != Files::Gateway {
            let mut left = vec![];
            for a in &mut self.attachments {
                if a.to == Some(UploadTo::HermesGateway)
                    && matches!(a.state, UploadState::Done { .. })
                    && a.bytes.is_some()
                {
                    a.state = UploadState::Failed {
                        error: "added for Hermes: goes only to its gateway".into(),
                        retry: true,
                    };
                    left.push((a.local_id, a.name.clone()));
                }
            }
            for (id, name) in left {
                cx.emit(ComposerEvent::LeftOutForAnotherModel { id, name });
            }
        }
        // Files on Open WebUI go with a message to Open WebUI only: one to
        // another backend leaves them out, shown as such (Send waits for
        // their removal), and they are attached again as they were once the
        // message goes to Open WebUI again. Nothing more is uploaded.
        for a in &mut self.attachments {
            if files == Files::Take {
                if a.refused == Some(Refusal::OpenWebUiOnly)
                    && let Some(file_id) = a.kept_file_id.take()
                {
                    a.refused = None;
                    a.state = UploadState::Done { file_id };
                }
            } else if a.to == Some(UploadTo::OpenWebUi)
                && let UploadState::Done { file_id } = &a.state
            {
                a.kept_file_id = Some(file_id.clone());
                a.refused = Some(Refusal::OpenWebUiOnly);
                a.state = UploadState::Failed {
                    error: "on Open WebUI: goes only to an Open WebUI model".into(),
                    retry: false,
                };
            }
        }
        // Files held on this computer go with the message to the model and
        // chat they were held for: held again for another of those, left
        // out (Try Again sends them where the message goes) for anything
        // else. The daemon lets go of the copy it held either way.
        let target = (files == Files::Device)
            .then(|| self.held_for_now())
            .flatten();
        let mut let_go = vec![];
        let mut left = vec![];
        for a in &mut self.attachments {
            if a.to != Some(UploadTo::Device) {
                continue;
            }
            let Some(file_id) = a.held_id() else {
                continue;
            };
            if target.is_some() && a.held_for == target {
                continue;
            }
            let_go.push(file_id);
            a.held_for = None;
            if target.is_some() && a.bytes.is_some() {
                a.attempt = 1;
                a.state = UploadState::Reading;
            } else {
                a.refused = Some(Refusal::NotYetForModel);
                a.state = UploadState::Failed {
                    error: "held for another model".into(),
                    retry: a.bytes.is_some(),
                };
                left.push((a.local_id, a.name.clone()));
            }
        }
        self.release_held_ids(let_go, cx);
        for (id, name) in left {
            cx.emit(ComposerEvent::LeftOutForAnotherModel { id, name });
        }
        let held: Vec<_> = self
            .attachments
            .iter()
            .filter(|a| a.held())
            .filter_map(|a| Some((a.local_id, a.bytes.clone()?)))
            .collect();
        for (id, bytes) in held {
            self.upload(id, bytes, cx);
        }
        // A file restored, left out or held again shows so, whatever called.
        cx.notify();
    }

    /// Adds files by path: each is read (a HEIC, RAW or BMP picture turned
    /// into a JPEG) and uploaded on its own.
    pub fn add_paths(&mut self, paths: &[PathBuf], cx: &mut Context<Self>) {
        if paths.is_empty() || !self.admit_files(cx) {
            return;
        }
        for path in paths {
            let size = std::fs::metadata(path).map(|m| m.len()).unwrap_or(0);
            self.add_file(path, size, path.is_dir(), cx);
        }
        cx.notify();
    }

    /// [`Self::add_paths`] for files already looked at off the UI thread
    /// (Open With's plan: each a file, with its size), so nothing here
    /// waits on the disk, a network share's included. Their bytes are read
    /// and checked in the background, as every file's are.
    pub fn add_checked_files(&mut self, files: &[(PathBuf, u64)], cx: &mut Context<Self>) {
        if files.is_empty() || !self.admit_files(cx) {
            return;
        }
        for (path, size) in files {
            self.add_file(path, *size, false, cx);
        }
        cx.notify();
    }

    fn add_file(&mut self, path: &Path, size: u64, is_dir: bool, cx: &mut Context<Self>) {
        let mut name = path
            .file_name()
            .map(|n| n.to_string_lossy().to_string())
            .unwrap_or_else(|| "file".into());
        let convert = self.converts(&name) && self.converter.is_some();
        if convert {
            name = jpeg_name(&name);
        }
        let id = self.push(name.clone(), size, content_type_for(&name));
        if is_dir {
            self.fail(id, "a folder cannot be attached".into(), false, cx);
            return;
        }
        if size > MAX_ATTACHMENT_BYTES {
            self.fail(id, "larger than 256 MB".into(), false, cx);
            return;
        }
        let path = path.to_path_buf();
        let converter = self.converter.clone().filter(|_| convert);
        if converter.is_some()
            && let Some(a) = self.get(id)
        {
            a.state = UploadState::Converting;
        }
        let read = cx.background_executor().spawn(async move {
            match converter {
                Some(convert) => convert(&path),
                None => std::fs::read(&path).map_err(|e| e.to_string()),
            }
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let bytes = read.await;
            let _ = this.update(cx, |s, cx| match bytes {
                Ok(bytes) => s.upload(id, Arc::new(bytes), cx),
                Err(e) => s.fail(id, e, false, cx),
            });
        })
        .detach();
    }

    /// A picture the server would not read as it is (HEIC, RAW, BMP): sent
    /// as a JPEG, by the daemon's list.
    pub fn converts(&self, name: &str) -> bool {
        let ext = format!(".{}", extension(name));
        self.options.image_conversions.contains(&ext)
    }

    /// Adds an image from the clipboard.
    pub fn add_image(&mut self, image: &Image, cx: &mut Context<Self>) {
        if !self.admit_files(cx) {
            return;
        }
        let ext = extension_for(image.format);
        let name = format!("Pasted image.{ext}");
        let bytes = image.bytes.clone();
        if bytes.len() as u64 > MAX_ATTACHMENT_BYTES {
            let id = self.push(name, bytes.len() as u64, None);
            self.fail(id, "larger than 256 MB".into(), false, cx);
            return;
        }
        let id = self.push(
            name,
            bytes.len() as u64,
            Some(mime_for(image.format).into()),
        );
        self.upload(id, Arc::new(bytes), cx);
    }

    /// A paste of `text` into a field holding `field`, which would then
    /// hold `after`: attached as a text file called `name` when the next
    /// message goes to a Hermes gateway that takes files and
    /// [`hermes_pastes_as_file`] says so (answering true), else left to the
    /// field to take as text.
    pub fn paste_to_hermes(
        &mut self,
        text: &str,
        (field, after): (&str, &str),
        streaming: bool,
        name: String,
        cx: &mut Context<Self>,
    ) -> bool {
        if self.files() != Files::Gateway || !hermes_pastes_as_file(streaming, field, after, text) {
            return false;
        }
        let bytes = text.as_bytes().to_vec();
        let id = self.push(name, bytes.len() as u64, Some("text/plain".into()));
        self.upload(id, Arc::new(bytes), cx);
        cx.notify();
        true
    }

    /// Whether a long paste may become an Open WebUI file: files are taken
    /// for the next message ([`Self::files`]: not Hermes, and the open
    /// chat's own models have answered), and its model reads them (not a
    /// Direct or Apple model, `direct:`, whose turn takes no Open WebUI
    /// text file).
    pub fn sends_to_open_webui(&self) -> bool {
        self.files() == Files::Take
            && (self.channel.is_some()
                || self
                    .next_model()
                    .is_some_and(|m| !m.id.starts_with("direct:")))
    }

    /// A paste of `text`: attached as a file called `name` when
    /// [`pastes_as_file`] says so (answering true), else left to the field
    /// to take as text.
    pub fn paste_text(
        &mut self,
        text: &str,
        settings: &conduit_protocol::InterfaceSettingsDto,
        name: String,
        cx: &mut Context<Self>,
    ) -> bool {
        if !pastes_as_file(text, settings, self.sends_to_open_webui()) {
            return false;
        }
        self.add_text_file(name, text.to_string(), cx);
        true
    }

    /// Attaches `text` as a plain text file called `name` (a long paste,
    /// with Paste Large Text as File).
    pub fn add_text_file(&mut self, name: String, text: String, cx: &mut Context<Self>) {
        let bytes = text.into_bytes();
        let id = self.push(name, bytes.len() as u64, Some("text/plain".into()));
        self.upload(id, Arc::new(bytes), cx);
    }

    /// A file already on the server: attached as it is.
    pub fn add_server_file(&mut self, file: &ServerFile, cx: &mut Context<Self>) {
        // An Open WebUI file goes with a message to Open WebUI only.
        if !self.admit_files(cx) {
            return;
        }
        if self.files() == Files::Gateway {
            cx.emit(ComposerEvent::AttachmentFailed {
                id: None,
                name: file.name.clone(),
            });
            return;
        }
        let already = self
            .attachments
            .iter()
            .any(|a| matches!(&a.state, UploadState::Done { file_id } if *file_id == file.id));
        if already {
            return;
        }
        let content_type = file
            .content_type
            .clone()
            .or_else(|| content_type_for(&file.name));
        let id = self.push(
            file.name.clone(),
            file.size.unwrap_or(0).max(0) as u64,
            content_type,
        );
        if let Some(a) = self.get(id) {
            a.server_file = true;
            // On Open WebUI already, wherever the next message turns out to
            // go: left out of one to another backend ([`Self::release_held`]).
            a.to = Some(UploadTo::OpenWebUi);
            a.state = UploadState::Done {
                file_id: file.id.clone(),
            };
        }
        cx.notify();
    }

    fn push(&mut self, name: String, size: u64, content_type: Option<String>) -> u64 {
        // Accepted for where the next message goes now: the read or the
        // conversion that follows cannot send it anywhere else.
        // A message known to go to Hermes takes the file for the gateway
        // even before the gateway says it takes files: it goes there or
        // nowhere.
        let to = match self.files() {
            Files::Gateway => Some(UploadTo::HermesGateway),
            Files::Take => Some(UploadTo::OpenWebUi),
            Files::Device => Some(UploadTo::Device),
            Files::Unknown if self.goes_to_hermes() => Some(UploadTo::HermesGateway),
            Files::Hermes | Files::Unknown | Files::Refused | Files::LibreChat => None,
        };
        let added_for = self.intended_model();
        self.next_id += 1;
        let id = self.next_id;
        self.attachments.push(Attachment {
            local_id: id,
            name,
            size,
            content_type,
            image: None,
            state: UploadState::Reading,
            bytes: None,
            attempt: 1,
            server_file: false,
            to,
            held_round: 0,
            hold_key: next_hold_key(),
            hold_try: 0,
            refused: None,
            kept_file_id: None,
            judged_with: Vec::new(),
            held_for: None,
            added_for,
            over_limit: false,
        });
        id
    }

    /// The attachment `id`, shown or parked with a draft taken.
    fn get(&mut self, id: u64) -> Option<&mut Attachment> {
        match self.attachments.iter().position(|a| a.local_id == id) {
            Some(at) => self.attachments.get_mut(at),
            None => self.parked.iter_mut().find(|a| a.local_id == id),
        }
    }

    fn fail(&mut self, id: u64, error: String, retry: bool, cx: &mut Context<Self>) {
        if let Some(a) = self.get(id) {
            log::warn!("attachment {}: {error}", a.name);
            let name = a.name.clone();
            if !retry {
                a.bytes = None;
            }
            a.state = UploadState::Failed { error, retry };
            cx.emit(ComposerEvent::AttachmentFailed { id: Some(id), name });
        }
        cx.notify();
    }

    fn upload(&mut self, id: u64, bytes: Arc<Vec<u8>>, cx: &mut Context<Self>) {
        let Some(uploader) = self.uploader.clone() else {
            self.fail(id, "the daemon is not running".into(), false, cx);
            return;
        };
        // A parked file is another chat's: held until its draft is back.
        let shown = self.attachments.iter().any(|a| a.local_id == id);
        let files = if shown { self.files() } else { Files::Unknown };
        let accepted = self.get(id).and_then(|a| a.to);
        let refusal = self.hermes_refusal();
        let elsewhere = self.refusal_for(files);
        // Bytes go where they were accepted for, or nowhere.
        let to = match (files, accepted) {
            (Files::Gateway, None | Some(UploadTo::HermesGateway)) => Some(UploadTo::HermesGateway),
            (Files::Take, None | Some(UploadTo::OpenWebUi)) => Some(UploadTo::OpenWebUi),
            (Files::Device, None | Some(UploadTo::Device)) => Some(UploadTo::Device),
            _ => None,
        };
        // Added for another model than the message goes to now (an `@` gone
        // or changed, a pick that did not hold): its bytes never leave this
        // computer on their own; kept, and left out until Try Again sends
        // them where the message goes. Held again here for another Direct
        // model, nothing leaves until a Send.
        let intended = self.intended_model();
        if matches!(to, Some(UploadTo::OpenWebUi | UploadTo::HermesGateway))
            && let Some(a) = self.get(id)
            && a.added_for.is_some()
            && a.added_for != intended
        {
            a.bytes = Some(bytes);
            a.refused = Some(Refusal::NotYetForModel);
            a.state = UploadState::Failed {
                error: "added for another model".into(),
                retry: true,
            };
            let (a_id, name) = (a.local_id, a.name.clone());
            cx.emit(ComposerEvent::LeftOutForAnotherModel { id: a_id, name });
            cx.notify();
            return;
        }
        let Some(to) = to else {
            let Some(a) = self.get(id) else {
                return;
            };
            a.bytes = Some(bytes);
            match files {
                Files::Unknown => a.state = UploadState::Reading,
                // Kept for Try Again once the message goes elsewhere, or
                // the connection takes files.
                Files::Hermes => {
                    a.state = UploadState::Failed {
                        error: "this Hermes connection takes no files".into(),
                        retry: true,
                    };
                    cx.emit(refusal);
                }
                // A message the core refuses, or a LibreChat model's: never
                // to Open WebUI. Kept for Try Again once it goes elsewhere.
                Files::Refused | Files::LibreChat => {
                    a.state = UploadState::Failed {
                        error: "this model's files cannot be sent yet".into(),
                        retry: true,
                    };
                    a.refused = Some(Refusal::NotYetForModel);
                    if let Some(refusal) = elsewhere {
                        cx.emit(refusal);
                    }
                }
                // Accepted for another destination: kept for Try Again.
                _ => {
                    a.state = UploadState::Failed {
                        error: "accepted for another destination".into(),
                        retry: true,
                    };
                    let (a_id, name) = (a.local_id, a.name.clone());
                    cx.emit(ComposerEvent::LeftOutForAnotherModel { id: a_id, name });
                }
            }
            if files == Files::Unknown && shown {
                self.ask_hermes_files(cx);
            }
            cx.notify();
            return;
        };
        // The bytes read, not the size first seen: a file that grew since
        // is held to the same limit.
        if bytes.len() as u64 > MAX_ATTACHMENT_BYTES {
            self.fail(id, "larger than 256 MB".into(), false, cx);
            return;
        }
        let round = self.gateway_round;
        let Some(a) = self.get(id) else {
            return; // removed while reading
        };
        let total = bytes.len() as u64;
        // A picture converted is sent, and counted, at its new size.
        let resized = a.size != total;
        a.size = total;
        a.refused = None;
        a.state = UploadState::Uploading { sent: 0, total };
        if a.image.is_none()
            && let Some(format) = a.content_type.as_deref().and_then(format_for_mime)
        {
            a.image = Some(Arc::new(Image::from_bytes(format, bytes.to_vec())));
        }
        a.bytes = Some(bytes.clone());
        a.to = Some(to);
        let attempt = a.attempt;
        let direct = (to == UploadTo::Device).then(|| self.direct_target(id));
        let judged: Vec<(u64, u64)> = if direct.is_some() {
            self.tray_before(id).map(|a| (a.local_id, a.size)).collect()
        } else {
            Vec::new()
        };
        let session = self.session;
        let Some(a) = self.get(id) else {
            return;
        };
        a.judged_with = judged;
        a.held_for = direct
            .as_ref()
            .map(|d| (d.model.clone(), d.chat.clone(), session));
        let hold = matches!(to, UploadTo::HermesGateway | UploadTo::Device).then(|| {
            a.hold_try += 1;
            (a.hold_key.clone(), a.hold_try)
        });
        let request_name = a.name.clone();
        let content_type = a.content_type.clone();
        let (tx, mut rx) = futures::channel::mpsc::unbounded::<(u64, u64)>();
        let progress: Progress = Arc::new(move |sent, total| {
            let _ = tx.unbounded_send((sent, total));
        });
        let future = uploader(UploadRequest {
            name: request_name,
            content_type,
            bytes: bytes.to_vec(),
            progress,
            attempt,
            channel_id: self.channel.clone().filter(|_| to == UploadTo::OpenWebUi),
            to,
            hold,
            direct,
        });
        // Progress, as it comes.
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            use futures::StreamExt as _;
            while let Some((sent, total)) = rx.next().await {
                let alive = this.update(cx, |s, cx| {
                    // A gateway upload begun before a reconnect or a
                    // connection change: another upload of it is shown.
                    if to == UploadTo::HermesGateway && round != s.gateway_round {
                        return;
                    }
                    if let Some(a) = s.get(id)
                        && matches!(a.state, UploadState::Uploading { .. })
                    {
                        a.state = UploadState::Uploading { sent, total };
                        cx.notify();
                    }
                });
                if alive.is_err() {
                    break;
                }
            }
        })
        .detach();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = future.await;
            let _ = this.update(cx, |s, cx| {
                // Begun before a reconnect or a connection change: the file
                // is being held again ([`Self::hold_gateway_files_again`]).
                if to == UploadTo::HermesGateway && round != s.gateway_round {
                    return;
                }
                match result {
                    Ok(file) => s.uploaded(id, to, file.id, round, cx),
                    Err(e) => s.upload_failed(id, e, cx),
                }
            });
        })
        .detach();
        // Counted at another size beside the files after it: those refused
        // for the message's limits are judged again.
        if resized {
            self.make_room(cx);
        }
        cx.notify();
    }

    /// An upload answered: done when the next message still goes where it
    /// was sent, else left out with Try Again (a parked file is decided
    /// when its draft is back).
    fn uploaded(
        &mut self,
        id: u64,
        to: UploadTo,
        file_id: String,
        round: u64,
        cx: &mut Context<Self>,
    ) {
        let shown = self.attachments.iter().any(|a| a.local_id == id);
        let files = if shown { self.files() } else { Files::Unknown };
        let now = self.held_for_now();
        let fits = match files {
            Files::Unknown => true,
            Files::Gateway => to == UploadTo::HermesGateway,
            Files::Take => to == UploadTo::OpenWebUi,
            Files::Device => to == UploadTo::Device,
            Files::Hermes | Files::Refused | Files::LibreChat => false,
        };
        let Some(a) = self.get(id) else {
            // Removed while it was being held: what the daemon holds for it
            // goes too.
            if matches!(to, UploadTo::Device | UploadTo::HermesGateway) {
                self.release_held_ids(vec![file_id], cx);
            }
            return;
        };
        // Held for a model, chat or daemon session the message no longer
        // has (it moved while this was being held): let go, and held again
        // for where it goes now.
        if fits
            && files == Files::Device
            && to == UploadTo::Device
            && matches!(a.state, UploadState::Uploading { .. })
            && a.held_for != now
            && let Some(bytes) = a.bytes.clone()
        {
            a.attempt = 1;
            a.held_for = None;
            a.state = UploadState::Reading;
            self.release_held_ids(vec![file_id], cx);
            self.upload(id, bytes, cx);
            return;
        }
        let Some(a) = self.get(id) else {
            return;
        };
        if !matches!(a.state, UploadState::Uploading { .. }) {
            return;
        }
        if to == UploadTo::HermesGateway {
            a.held_round = round;
        }
        if fits {
            // A Hermes file's bytes stay on this computer, to be held
            // again if the message leaves Hermes and comes back.
            if to == UploadTo::OpenWebUi {
                a.bytes = None;
            }
            a.state = UploadState::Done { file_id };
        } else if to == UploadTo::Device {
            // Held on this computer for a model the message no longer goes
            // to: let go, and kept here for Try Again.
            a.refused = Some(Refusal::NotYetForModel);
            a.state = UploadState::Failed {
                error: "held for another model".into(),
                retry: a.bytes.is_some(),
            };
            let (a_id, name) = (a.local_id, a.name.clone());
            self.release_held_ids(vec![file_id], cx);
            cx.emit(ComposerEvent::LeftOutForAnotherModel { id: a_id, name });
        } else if to == UploadTo::OpenWebUi {
            // On Open WebUI now, while the message goes elsewhere: left out,
            // and attached again once it goes to Open WebUI
            // ([`Self::release_held`]). Nothing more is uploaded.
            a.bytes = None;
            a.kept_file_id = Some(file_id);
            a.refused = Some(Refusal::OpenWebUiOnly);
            a.state = UploadState::Failed {
                error: "on Open WebUI: goes only to an Open WebUI model".into(),
                retry: false,
            };
        } else {
            a.state = UploadState::Failed {
                error: "accepted for another destination".into(),
                retry: a.bytes.is_some(),
            };
            let (a_id, name) = (a.local_id, a.name.clone());
            cx.emit(ComposerEvent::LeftOutForAnotherModel { id: a_id, name });
        }
        cx.notify();
    }

    /// An upload failed: tried again after the core's wait when it may be
    /// (no connection, or a refusal with tries left), else left for the
    /// user to retry.
    fn upload_failed(&mut self, id: u64, e: UploadError, cx: &mut Context<Self>) {
        let Some(a) = self.get(id) else {
            return;
        };
        let bytes = a.bytes.clone();
        match (e.retry, bytes) {
            (Retry::Offline | Retry::Retryable, Some(bytes)) => {
                if e.retry == Retry::Retryable {
                    a.attempt += 1;
                }
                a.state = UploadState::Waiting;
                // The wait is this round's and this try's: a reconnect or a
                // connection change holds the file again on its own.
                let (attempt, gateway) = (a.attempt, a.to == Some(UploadTo::HermesGateway));
                let round = self.gateway_round;
                let Some(a) = self.get(id) else {
                    return;
                };
                log::info!(
                    "attachment {}: {}; again in {:?}",
                    a.name,
                    e.message,
                    e.wait
                );
                cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                    cx.background_executor().timer(e.wait).await;
                    let _ = this.update(cx, |s, cx| {
                        // Still waiting (not removed, not retried by hand),
                        // on the wait this timer was set for.
                        let current = !gateway || s.gateway_round == round;
                        if current
                            && s.get(id).is_some_and(|a| {
                                a.state == UploadState::Waiting && a.attempt == attempt
                            })
                        {
                            s.upload(id, bytes, cx);
                        }
                    });
                })
                .detach();
                cx.notify();
            }
            // The core's limits refused it: the sentence says why and what
            // to do; kept for Try Again once the message changes.
            (_, bytes) if e.reason.is_some() => {
                let over_limit = matches!(
                    e.reason.as_deref(),
                    Some("tooManyDocuments" | "pdfsTooLarge" | "tooManyImages" | "imagesTooLarge")
                );
                // Judged beside a file refused, removed or resized since: the
                // tray it was refused for is gone, so it is judged again.
                if over_limit
                    && let Some(bytes) = bytes.clone()
                    && let Some(judged) = self.get(id).map(|a| a.judged_with.clone())
                    && self.tray_changed(&judged)
                {
                    if let Some(a) = self.get(id) {
                        a.attempt = 1;
                    }
                    self.upload(id, bytes, cx);
                    return;
                }
                let Some(a) = self.get(id) else {
                    return;
                };
                log::warn!("attachment {}: {}", a.name, e.message);
                let name = a.name.clone();
                // Not a failure: the model does not take it (the chip says
                // so, the notice says what to do).
                a.refused = Some(Refusal::NotYetForModel);
                a.over_limit = over_limit;
                let frees = !a.over_limit;
                a.state = UploadState::Failed {
                    error: e.message,
                    retry: bytes.is_some(),
                };
                cx.emit(ComposerEvent::DirectFileRefused {
                    id,
                    name,
                    reason: e.reason.unwrap_or_default(),
                    limit: e.limit,
                });
                // Refused for what it is, it no longer counts beside the others.
                if frees {
                    self.make_room(cx);
                }
                cx.notify();
            }
            (_, bytes) => self.fail(id, e.message, bytes.is_some(), cx),
        }
    }

    /// Try Again on a failed upload: from the first try.
    pub fn retry_attachment(&mut self, local_id: u64, cx: &mut Context<Self>) {
        let Some(a) = self.get(local_id) else {
            return;
        };
        let Some(bytes) = a.bytes.clone().filter(|_| a.can_retry()) else {
            return;
        };
        a.attempt = 1;
        // What was said about it no longer holds.
        cx.emit(ComposerEvent::FileGone { id: local_id });
        // Only a file for the Hermes gateway keeps its destination: one for
        // Open WebUI goes where the next message goes now.
        if matches!(a.to, Some(UploadTo::OpenWebUi | UploadTo::Device)) {
            a.to = None;
        }
        // Try Again sends it where the message goes now: bound to the model
        // meant at the click, so a verdict still out sends it there or
        // nowhere, never where another model's message goes. With no model
        // known yet it keeps the binding it had.
        let intended = self.intended_model();
        let Some(a) = self.get(local_id) else {
            return;
        };
        if intended.is_some() {
            a.added_for = intended;
        }
        self.upload(local_id, bytes, cx);
    }

    pub fn remove_attachment(&mut self, local_id: u64, cx: &mut Context<Self>) {
        // A file the daemon holds for this message is let go at once.
        let held: Vec<String> = self
            .attachments
            .iter()
            .filter(|a| a.local_id == local_id)
            .filter_map(Attachment::held_id)
            .collect();
        self.attachments.retain(|a| a.local_id != local_id);
        cx.emit(ComposerEvent::FileGone { id: local_id });
        self.release_held_ids(held, cx);
        self.make_room(cx);
        cx.notify();
    }

    /// Room made (a file removed or refused): a file refused for the
    /// message's limits is tried again on its own, as its notice said
    /// ("Remove one to add another"), but only for the model it was added
    /// for and where it was going. Never Try Again: that is the person's,
    /// and only it sends a file somewhere else ([`Self::upload`]).
    fn make_room(&mut self, cx: &mut Context<Self>) {
        let intended = self.intended_model();
        let waiting: Vec<(u64, Arc<Vec<u8>>)> = self
            .attachments
            .iter()
            .filter(|a| a.over_limit && a.can_retry())
            .filter(|a| a.added_for.is_none() || a.added_for == intended)
            .filter_map(|a| Some((a.local_id, a.bytes.clone()?)))
            .collect();
        for (id, bytes) in waiting {
            if let Some(a) = self.get(id) {
                a.over_limit = false;
                a.attempt = 1;
            }
            self.upload(id, bytes, cx);
        }
    }

    /// `files.releaseHeld`: the daemon lets go of files it holds for a
    /// message that will not take them (Remove, a model change).
    fn release_held_ids(&self, ids: Vec<String>, cx: &mut Context<Self>) {
        self.release_held_try(ids, 1, cx);
    }

    /// One try of `files.releaseHeld`. One that fails is tried again, with a
    /// growing wait, while the daemon session that holds the files lives
    /// (a new one holds none of them), up to [`RELEASE_TRIES`].
    fn release_held_try(&self, ids: Vec<String>, try_: u32, cx: &mut Context<Self>) {
        if ids.is_empty() {
            return;
        }
        let call = self
            .rpc
            .call::<methods::FilesReleaseHeld>(&HeldFileIds { ids: ids.clone() });
        let session = self.session;
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let Err(e) = call.await else {
                return;
            };
            log::warn!("files.releaseHeld (try {try_}): {e}");
            if try_ >= RELEASE_TRIES {
                return;
            }
            let wait = HERMES_FILES_RETRY * try_.min(6);
            cx.background_executor().timer(wait).await;
            let _ = this.update(cx, |s, cx| {
                if s.session == session {
                    s.release_held_try(ids, try_ + 1, cx);
                }
            });
        })
        .detach();
    }

    /// Some file is still being read or uploaded, or where the next message
    /// goes is not known yet (the core's verdict still out, a pick on its
    /// way): Send waits rather than carry a file somewhere the core has not
    /// said it goes.
    pub fn uploading(&self) -> bool {
        let placing = self.files() == Files::Unknown;
        self.attachments.iter().any(|a| {
            matches!(
                a.state,
                UploadState::Reading
                    | UploadState::Converting
                    | UploadState::Uploading { .. }
                    | UploadState::Waiting
            ) || (placing && matches!(a.state, UploadState::Done { .. }))
        })
    }

    /// A file shown failed (refused, left out, or not uploaded): Send and
    /// Queue wait until it is removed or tried again, so no message goes
    /// without a file the person still sees attached.
    pub fn send_blocked(&self) -> bool {
        self.attachments.iter().any(Attachment::failed)
    }

    /// Something to send besides text.
    pub fn has_attachments(&self) -> bool {
        self.attachments
            .iter()
            .any(|a| matches!(a.state, UploadState::Done { .. }))
            || !self.context.is_empty()
    }

    /// The uploaded files, as the sent message shows them until it is
    /// stored.
    pub fn pending_files(&self) -> Vec<ChatFileDto> {
        self.attachments
            .iter()
            .filter_map(|a| match &a.state {
                UploadState::Done { file_id } => Some(ChatFileDto {
                    id: Some(file_id.clone()),
                    name: a.name.clone(),
                    image: a.image.is_some(),
                    content_type: a.content_type.clone(),
                    data_url: None,
                }),
                _ => None,
            })
            .collect()
    }

    fn file_ids(&self) -> Vec<String> {
        self.attachments
            .iter()
            .filter_map(|a| match &a.state {
                UploadState::Done { file_id } => Some(file_id.clone()),
                _ => None,
            })
            .collect()
    }

    /// Reads `composer`'s switches for a chat store's regenerate and edit
    /// (none once it is gone): every view that pairs a chat with a composer
    /// installs it.
    pub fn switches_reader(composer: WeakEntity<ComposerStore>) -> ReadSwitches {
        Rc::new(move |cx| composer.upgrade().map(|c| c.read(cx).switches()))
    }

    /// The switches and tools the composer shows, which a regenerate or an
    /// edit takes as the next turn would.
    pub fn switches(&self) -> TurnSwitches {
        TurnSwitches {
            web_search: self.web_search,
            image_generation: self.image_generation,
            code_interpreter: self.code_interpreter,
            tool_ids: self.tool_ids.iter().cloned().collect(),
        }
    }

    /// The options the next turn would take, with `mentions` from the text,
    /// leaving the composer as it is.
    pub fn turn_options(&self, mentions: Vec<ComposerMentionDto>) -> TurnOptions {
        // A new chat's own: its folder and settings.
        let new_chat = self.draft.as_ref().is_none_or(|k| k.chat_id.is_none());
        TurnOptions {
            model: self
                .mention
                .as_ref()
                .map(|m| m.id.clone())
                .or_else(|| self.offered_draft_model())
                // Every turn names the model this chat shows (its own agent
                // included): never the account's selection of the moment,
                // which another chat's pick can change before this chat's
                // list catches up.
                .or_else(|| self.selected_model().map(|m| m.id.clone())),
            folder_id: new_chat.then(|| self.new_chat_folder.clone()).flatten(),
            chat_params: (new_chat && has_params(&self.draft_params))
                .then(|| self.draft_params.clone()),
            tool_ids: self.tool_ids.iter().cloned().collect(),
            filter_ids: self.filter_ids.iter().cloned().collect(),
            knowledge: self.knowledge.clone(),
            context: self.context.clone(),
            mentions,
            web_search: self.web_search,
            image_generation: self.image_generation,
            code_interpreter: self.code_interpreter,
            file_ids: self.file_ids(),
            // Never beside a coding agent, which answers alone.
            compare_models: self.compare_models(),
        }
    }

    /// Compare Models: the models the next message goes to, the one it goes
    /// to first, each once; none unless at least two answer. Never beside a
    /// coding agent, which answers alone.
    fn compare_models(&self) -> Vec<String> {
        let Some(first) = self.next_model() else {
            return vec![];
        };
        if first.agent.is_some() || self.compare_with.iter().any(|m| m.agent.is_some()) {
            return vec![];
        }
        let mut ids = vec![first.id.clone()];
        for m in &self.compare_with {
            if !ids.contains(&m.id) {
                ids.push(m.id.clone());
            }
        }
        if ids.len() < 2 { vec![] } else { ids }
    }

    /// Compare Models: the next message is also answered by `model`, side by
    /// side with the others chosen; chosen again, it no longer is.
    pub fn toggle_compare_with(&mut self, model: ModelSummary, cx: &mut Context<Self>) {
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

    /// The folder's model for a new chat, when this account is offered it
    /// (as [`Self::selected_model`] shows it); otherwise the turn goes to
    /// the model the composer shows.
    fn offered_draft_model(&self) -> Option<String> {
        let id = self.draft_model.as_ref()?;
        self.models
            .as_ref()?
            .models
            .iter()
            .any(|m| &m.id == id)
            .then(|| id.clone())
    }

    /// Settings sent with a new chat that was made after the user moved on
    /// ([`Self::new_chat_sent`] is for the chat that opens): they went with
    /// it, so the next new chat does not take them too.
    pub fn forget_sent_params(&mut self, sent: Option<&ParamsOwner>, cx: &mut Context<Self>) {
        // Only the settings that send carried, still owned by its draft:
        // never another draft's, even with the same values.
        if sent.is_some() && sent == self.params_owner.as_ref() {
            self.set_params(serde_json::Value::Null);
            cx.notify();
        }
    }

    /// Who owns the settings now: what a send takes with it, so its late
    /// answer forgets only those ([`Self::forget_sent_params`]).
    pub fn params_owner(&self) -> Option<ParamsOwner> {
        self.params_owner.clone()
    }

    /// The settings now, owned by this draft and round.
    fn set_params(&mut self, params: serde_json::Value) {
        self.params_rev += 1;
        self.params_owner = (!params.is_null()).then(|| ParamsOwner {
            draft: self.draft.clone(),
            folder: self.new_chat_folder.clone(),
            round: self.draft_round,
            rev: self.params_rev,
        });
        self.draft_params = params;
    }

    /// The draft open now and its round: what a Chat Settings sheet on a
    /// new chat saves to ([`Self::set_draft_params_for`]).
    pub fn draft_mark(&self) -> (Option<DraftKey>, u64) {
        (self.draft.clone(), self.draft_round)
    }

    /// [`Self::set_draft_params`], only while `mark`'s draft is still the
    /// one open (a first send since made its chat, or another chat opened:
    /// the settings belong to no draft here). False when refused.
    pub fn set_draft_params_for(
        &mut self,
        mark: &(Option<DraftKey>, u64),
        params: serde_json::Value,
        cx: &mut Context<Self>,
    ) -> bool {
        if self.draft_mark() != *mark {
            return false;
        }
        self.set_draft_params(params, cx);
        true
    }

    /// Keeps a new chat's settings for its first message.
    pub fn set_draft_params(&mut self, params: serde_json::Value, cx: &mut Context<Self>) {
        self.set_params(params);
        cx.notify();
    }

    /// A new chat was made with what this composer held for it.
    pub fn new_chat_sent(&mut self, cx: &mut Context<Self>) {
        // The new chat's draft is done with: a sheet still open on it (a
        // temporary chat keeps no draft key to tell it by) saves nowhere.
        self.draft_round += 1;
        self.set_params(serde_json::Value::Null);
        self.new_chat_folder = None;
        self.draft_model = None;
        self._draft_model = None;
        self.draft_model_out = false;
        cx.notify();
    }

    /// The folder's default model for a new chat in `folder_id`.
    fn resolve_draft_model(&mut self, folder_id: String, cx: &mut Context<Self>) {
        let call = self
            .rpc
            .call::<methods::FoldersDraftModel>(&conduit_protocol::FolderRef {
                folder_id: folder_id.clone(),
            });
        self.draft_model_out = true;
        self._draft_model = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    s.draft_model_out = false;
                    let still = s.draft.as_ref().is_none_or(|k| k.chat_id.is_none())
                        && s.new_chat_folder.as_deref() == Some(folder_id.as_str());
                    if still {
                        match result {
                            Ok(found) => {
                                s.draft_model = found.model_ids.first().cloned();
                                s.refresh_options(cx);
                                s.follow_model_options(cx);
                            }
                            Err(e) => log::info!("folders.draftModel: {e}"),
                        }
                    }
                    s.release_held(cx);
                    cx.notify();
                });
            },
        ));
    }

    /// Clears what applies to one message: the `@` model, `#` context,
    /// attachments.
    pub fn clear_message(&mut self, cx: &mut Context<Self>) {
        self.mention = None;
        self.compare_with.clear();
        self.knowledge.clear();
        self.context.clear();
        let gone = std::mem::take(&mut self.attachments);
        self.files_gone(&gone, cx);
        cx.notify();
    }

    /// Chips that left the composer: what was said about each goes too.
    fn files_gone(&self, gone: &[Attachment], cx: &mut Context<Self>) {
        for a in gone {
            cx.emit(ComposerEvent::FileGone { id: a.local_id });
        }
    }

    /// The options for the next turn, with `mentions` from the text. Clears
    /// what applies to one message. None, taking nothing, while a file is
    /// shown failed ([`Self::send_blocked`]), or a file is attached and the
    /// core has not said where the message's files go: every send goes
    /// through here, so none goes without a file the person still sees
    /// attached, nor with one the core has not placed.
    pub fn take_turn(
        &mut self,
        mentions: Vec<ComposerMentionDto>,
        cx: &mut Context<Self>,
    ) -> Option<TurnOptions> {
        // A file not ready yet (still read, converted, held or waiting to
        // be placed) keeps the message and its file, whoever sends.
        if self.send_blocked() || self.uploading() {
            return None;
        }
        let options = self.turn_options(mentions);
        self.clear_message(cx);
        Some(options)
    }

    /// A file held on this computer for the message as it stands now, as
    /// an upload would leave it.
    #[cfg(test)]
    pub fn hold_for_test(&mut self, local_id: u64, name: &str, file_id: &str) {
        let mut a = Attachment::held_for_test(local_id, name, file_id);
        a.held_for = self.held_for_now();
        a.bytes = Some(Arc::new(b"Synthetic notes".to_vec()));
        self.attachments.push(a);
    }

    /// A chat's `local:` id became the server's: its draft follows, with
    /// nothing re-read.
    /// A first send made a new chat: what the composer holds (`text`, typed
    /// while the send waited) becomes that chat's draft. A save still
    /// pending goes under the new key, and one already made under the New
    /// Chat key is taken back from there.
    pub fn adopt_draft(&mut self, key: DraftKey, text: &str, cx: &mut Context<Self>) {
        let Some(old) = self.draft.take() else {
            return;
        };
        self._draft = None;
        self._draft_read = None;
        self.end_draft_read(cx);
        // The New Chat draft, unknown, is left as it is; the new chat's is
        // known (it has none), so what was typed meanwhile is kept there.
        if !self.draft_saved.is_empty() && !self.draft_unknown {
            self.save_now(&old, "");
        }
        if !text.is_empty() {
            self.save_now(&key, text);
        }
        self.draft_saved = text.to_string();
        self.draft_unknown = false;
        self.draft = Some(key);
    }

    /// A chat's id moved (`route.remap`, open or not): the draft shown
    /// follows it, and its list is read again under the new id (the daemon
    /// moved the chat's pick with it).
    pub fn rekey_chat(&mut self, from: &str, to: &str, cx: &mut Context<Self>) {
        // A followed chat (Quick Ask's) moves the same way.
        if self.draft.is_none() && self.followed_chat.as_deref() == Some(from) {
            self.followed_chat = Some(to.to_string());
            self.follow_moved_queries(from, to);
            if self.channel.is_none() {
                self.refresh_models(cx);
                self.ask_mention_route(cx);
                self.release_held(cx);
            }
            return;
        }
        let Some(draft) = &self.draft else {
            return;
        };
        if draft.chat_id.as_deref() != Some(from) {
            return;
        }
        self.draft = Some(DraftKey {
            chat_id: Some(to.to_string()),
            folder_id: draft.folder_id.clone(),
        });
        self.follow_moved_queries(from, to);
        if self.channel.is_none() {
            self.refresh_models(cx);
            // The `@` model's verdict is the chat's: asked again under its
            // new id, and files held for the old id held again.
            self.ask_mention_route(cx);
            self.release_held(cx);
        }
    }

    /// The list shown and a pick still out are the chat's: under its new
    /// id, answers keep their order against them.
    fn follow_moved_queries(&mut self, from: &str, to: &str) {
        for query in self
            .models_for
            .iter_mut()
            .chain(self.selecting.iter_mut().map(|(_, q)| q))
        {
            if query.chat_id.as_deref() == Some(from) {
                query.chat_id = Some(to.to_string());
            }
        }
    }

    // ── Drafts ──────────────────────────────────────────────────────────

    /// The draft this composer holds now.
    pub fn draft_key(&self) -> Option<&DraftKey> {
        self.draft.as_ref()
    }

    /// Which composition of the draft this is: it moves on whenever the
    /// draft starts over ([`Self::start_over`], another draft or account).
    pub fn draft_round(&self) -> u64 {
        self.draft_round
    }

    /// This composition's ticket, for an async result to carry.
    pub fn ticket(&self) -> CompositionTicket {
        CompositionTicket {
            scope: self.scope,
            round: self.draft_round,
        }
    }

    /// Whether `ticket`'s composition is still the one shown.
    pub fn holds(&self, ticket: CompositionTicket) -> bool {
        self.ticket() == ticket
    }

    /// Whether the draft is still being read ([`ComposerEvent::DraftLoaded`]
    /// follows): until then the field's emptiness says nothing about it.
    pub fn draft_reading(&self) -> bool {
        self.draft_reading.is_some()
    }

    /// The draft read in flight, if any, ends: said once
    /// ([`ComposerEvent::DraftReadEnded`]), on every path that ends it.
    fn end_draft_read(&mut self, cx: &mut Context<Self>) {
        if self.draft_reading.take().is_some() {
            cx.emit(ComposerEvent::DraftReadEnded);
            cx.notify();
        }
    }

    /// Another chat opened: `text` (what the composer held) is kept for the
    /// chat it held it for, and the new chat's draft is read (it arrives as
    /// [`ComposerEvent::DraftLoaded`]). `None`: a chat that keeps none (a
    /// temporary one).
    pub fn switch_draft(&mut self, key: Option<DraftKey>, text: &str, cx: &mut Context<Self>) {
        let folder = key
            .as_ref()
            .filter(|k| k.chat_id.is_none())
            .and_then(|k| k.folder_id.clone());
        self.switch_to(key, folder, text, cx);
    }

    /// A new chat opened in `folder` (or none): one that keeps a draft, or
    /// a `temporary` one, which keeps none but still starts in the folder.
    pub fn switch_new_chat(
        &mut self,
        folder: Option<String>,
        temporary: bool,
        text: &str,
        cx: &mut Context<Self>,
    ) {
        let key = (!temporary).then(|| DraftKey {
            chat_id: None,
            folder_id: folder.clone(),
        });
        self.switch_to(key, folder, text, cx);
    }

    /// [`Self::switch_draft`] with the new chat's folder (None for an
    /// opened chat).
    fn switch_to(
        &mut self,
        key: Option<DraftKey>,
        folder: Option<String>,
        text: &str,
        cx: &mut Context<Self>,
    ) {
        if self.draft == key && self.new_chat_folder == folder {
            return;
        }
        // Left while its read is on its way, or unknown: nothing is
        // written, and the stored draft stays as it was (what was typed
        // then is not kept).
        if let Some(old) = self.draft.take()
            && self.draft_reading.is_none()
            && text != self.draft_saved
            && !self.draft_unknown
        {
            self.save_now(&old, text);
        }
        self._draft = None;
        self._draft_read = None;
        self.end_draft_read(cx);
        self.draft_saved = String::new();
        self.draft_unknown = false;
        self.draft = key.clone();
        self.new_chat_folder = folder.clone();
        // Another chat's draft: a send still on its way from the last one
        // gives nothing back to this one.
        self.draft_round += 1;
        self.forget_hermes_completions();
        // A folder's model belongs to its new chat alone; an opened chat
        // drops a new chat's settings (mobile drops its pending ones).
        self.draft_model = None;
        self._draft_model = None;
        self.draft_model_out = false;
        // Another folder's new chat: settings saved on this one stay
        // behind (a temporary switch in the same folder keeps them).
        let opened = key.as_ref().is_some_and(|k| k.chat_id.is_some());
        let elsewhere = self
            .params_owner
            .as_ref()
            .is_some_and(|o| o.folder != folder);
        if opened || elsewhere {
            self.set_params(serde_json::Value::Null);
        }
        if !opened && let Some(folder) = folder {
            self.resolve_draft_model(folder, cx);
        }
        cx.emit(ComposerEvent::DraftSwitched);
        // The chat's coding agents, whether it is one's (Regenerate and
        // Edit follow it) and the agent it was saved with are the new
        // chat's. Asked even while the first list is on its way: that one
        // was for the chat before.
        if self.channel.is_none() {
            self.refresh_models(cx);
        }
        let Some(key) = key else {
            return;
        };
        let call = self.rpc.call::<methods::DraftsGet>(&DraftRef {
            chat_id: key.chat_id.clone(),
            folder_id: key.folder_id.clone(),
        });
        let ticket = self.ticket();
        self.draft_reads += 1;
        let read = self.draft_reads;
        self.draft_reading = Some(read);
        cx.notify();
        self._draft_read = Some(cx.spawn(
            async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let draft = call.await;
                let _ = this.update(cx, |s, cx| {
                    // This composer's read, still the one on its way: it
                    // lands on the chat shown, whatever its id is now.
                    if s.draft_reading != Some(read) {
                        return;
                    }
                    match (s.draft.clone(), draft) {
                        (Some(key), Ok(d)) if s.holds(ticket) => {
                            s.draft_unknown = false;
                            s.draft_saved = d.text.clone();
                            cx.emit(ComposerEvent::DraftLoaded { key, text: d.text });
                        }
                        // Never settled on absence: not an empty draft.
                        (_, Err(e)) => {
                            log::warn!("drafts.get: {e}");
                            s.draft_unknown = true;
                        }
                        // Read for a composition started over since (shared
                        // text started fresh): it lands nowhere, and the
                        // stored draft, never shown, is never written over.
                        _ => s.draft_unknown = true,
                    }
                    s.end_draft_read(cx);
                });
            },
        ));
    }

    /// The text changed: kept 400 ms after it last did.
    pub fn draft_changed(&mut self, text: &str, cx: &mut Context<Self>) {
        let Some(key) = self.draft.clone() else {
            return;
        };
        // The field takes no input while the draft is read: nothing it
        // holds then is written.
        if self.draft_reading.is_some() {
            self._draft = None;
            return;
        }
        if text == self.draft_saved {
            self._draft = None;
            return;
        }
        let text = text.to_string();
        // Not known, nothing is written over the stored draft.
        if self.draft_unknown {
            self._draft = None;
            return;
        }
        self._draft = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                cx.background_executor()
                    .timer(Duration::from_millis(400))
                    .await;
                let _ = this.update(cx, |s, _| {
                    if s.draft.as_ref() == Some(&key) && !s.draft_unknown {
                        s.save_now(&key, &text);
                        s.draft_saved = text;
                    }
                });
            }),
        );
    }

    /// The message went out: its draft goes at once.
    pub fn clear_draft(&mut self, cx: &mut Context<Self>) {
        self._draft = None;
        self._draft_read = None;
        self.end_draft_read(cx);
        // Unknown, the stored draft is left as it is: never cleared unseen.
        if let Some(key) = self.draft.clone()
            && !self.draft_saved.is_empty()
            && !self.draft_unknown
        {
            self.save_now(&key, "");
        }
        self.draft_saved = String::new();
    }

    fn save_now(&self, key: &DraftKey, text: &str) {
        let call = self.rpc.call::<methods::DraftsSave>(&DraftSave {
            chat_id: key.chat_id.clone(),
            folder_id: key.folder_id.clone(),
            text: text.to_string(),
        });
        // A call goes out when it is made; its answer is not needed (a lost
        // save costs one draft, never a message).
        drop(call);
    }

    /// Takes attachments another window's composer hands over (Quick Ask's
    /// Open in Conduit), under this window's ids.
    pub fn adopt_attachments(&mut self, attachments: Vec<Attachment>, cx: &mut Context<Self>) {
        for mut a in attachments {
            self.next_id += 1;
            a.local_id = self.next_id;
            // Held under another composer's rounds: held again here (under
            // the same hold key, so the daemon keeps one copy).
            if a.to == Some(UploadTo::HermesGateway)
                && a.bytes.is_some()
                && matches!(a.state, UploadState::Done { .. })
            {
                a.attempt = 1;
                a.state = UploadState::Reading;
            }
            self.attachments.push(a);
        }
        // Where this window's next message goes decides them.
        self.release_held(cx);
        cx.notify();
    }

    /// The uploaded attachments, taken out of this composer.
    pub fn take_uploaded(&mut self, cx: &mut Context<Self>) -> Vec<Attachment> {
        let (done, rest) = std::mem::take(&mut self.attachments)
            .into_iter()
            .partition(|a| matches!(a.state, UploadState::Done { .. }));
        self.attachments = rest;
        self.files_gone(&done, cx);
        cx.notify();
        done
    }

    /// What [`Self::take_turn`] is about to use up for one message: the
    /// uploaded attachments, the chosen knowledge and context, and the `@`
    /// model.
    pub fn one_shot(&self) -> OneShot {
        OneShot {
            scope: self.scope,
            draft: self.draft_round,
            attachments: self
                .attachments
                .iter()
                .filter(|a| matches!(a.state, UploadState::Done { .. }))
                .cloned()
                .collect(),
            knowledge: self.knowledge.clone(),
            context: self.context.clone(),
            mention: self.mention.clone(),
            mentions: vec![],
            compare_with: self.compare_with.clone(),
            recordings: None,
        }
    }

    /// What a send that uses only its text (a steer, Save as Note) gives
    /// back ([`Self::give_back`]): nothing but the text, to the same account
    /// and draft.
    pub fn text_only(&self) -> OneShot {
        OneShot {
            scope: self.scope,
            draft: self.draft_round,
            ..OneShot::default()
        }
    }

    /// Puts back what a message that was not sent used up: its attachments
    /// before any added since, its knowledge, context and model unless
    /// chosen anew.
    /// Only to the account and draft it was taken from: after another
    /// account or a new draft it is dropped (false).
    pub fn give_back(&mut self, used: OneShot, cx: &mut Context<Self>) -> bool {
        if used.scope != self.scope || used.draft != self.draft_round {
            return false;
        }
        let mut attachments = used.attachments;
        attachments.retain(|a| !self.attachments.iter().any(|b| b.local_id == a.local_id));
        // A gateway file held before a reconnect or a connection change, while
        // its draft was away: the daemon may no longer hold it.
        for a in &mut attachments {
            if a.to == Some(UploadTo::HermesGateway)
                && a.held_round != self.gateway_round
                && a.bytes.is_some()
                && matches!(a.state, UploadState::Done { .. })
            {
                a.attempt = 1;
                a.state = UploadState::Reading;
            }
        }
        attachments.append(&mut self.attachments);
        self.attachments = attachments;
        if self.knowledge.is_empty() {
            self.knowledge = used.knowledge;
        }
        if self.context.is_empty() {
            self.context = used.context;
        }
        if self.mention.is_none() {
            self.mention = used.mention;
        }
        if self.compare_with.is_empty() {
            self.compare_with = used.compare_with;
        }
        self.release_held(cx);
        cx.notify();
        true
    }

    /// A send given back because the daemon's count, at send, refused the
    /// file it names (`args.fileId`): that file is marked as an upload the
    /// limits refused, with its sentence, so the next Send carries the
    /// others. False when no file here is that one.
    pub fn refused_at_send(&mut self, e: &RpcError, cx: &mut Context<Self>) -> bool {
        let Some(held) = e.args.get("fileId") else {
            return false;
        };
        let Some(id) = self
            .attachments
            .iter()
            .find(|a| a.held_id().as_ref() == Some(held))
            .map(|a| a.local_id)
        else {
            return false;
        };
        let mut refusal = UploadError::from_rpc(e);
        if refusal.reason.is_none() {
            return false;
        }
        // Its Try Again holds it anew.
        self.release_held_ids(vec![held.clone()], cx);
        refusal.retry = Retry::Manual;
        self.upload_failed(id, refusal, cx);
        true
    }

    /// Another draft is shown in the same composer (a channel's thread
    /// composer, another thread): what one message would use is taken with
    /// it, to come back with [`Self::put_draft`], and a send still on its
    /// way gives nothing back to the next draft.
    /// Every file goes with it, those still reading, uploading or waiting
    /// too: their uploads land in [`Self::parked`] meanwhile.
    pub fn take_draft(&mut self, cx: &mut Context<Self>) -> OneShot {
        let mut used = self.one_shot();
        let all = std::mem::take(&mut self.attachments);
        self.files_gone(&all, cx);
        self.parked
            .extend(all.iter().filter(|a| a.in_flight()).cloned());
        used.attachments = all;
        self.start_over(cx);
        used
    }

    /// Puts back what [`Self::take_draft`] (or a send that failed) took from
    /// a draft shown again, under the same account only.
    pub fn put_draft(&mut self, mut used: OneShot, cx: &mut Context<Self>) -> bool {
        if used.scope != self.scope {
            return false;
        }
        // Parked files come back as they are now (uploaded since, or failed).
        for a in &mut used.attachments {
            if let Some(at) = self.parked.iter().position(|p| p.local_id == a.local_id) {
                *a = self.parked.remove(at);
            }
        }
        used.draft = self.draft_round;
        let given = self.give_back(used, cx);
        self.release_held(cx);
        given
    }

    /// A new draft: what one message would use goes (attachments,
    /// knowledge, context, the `@` model), and a send still on its way gives
    /// nothing back to it.
    pub fn start_over(&mut self, cx: &mut Context<Self>) {
        self.draft_round += 1;
        self.discard_message(cx);
    }

    /// [`Self::clear_message`] for a message that goes unsent: the daemon
    /// lets go of the files it held for it. Every way the tray is emptied
    /// without a send comes here; a send takes its files with
    /// [`Self::clear_message`] alone.
    pub fn discard_message(&mut self, cx: &mut Context<Self>) {
        self.let_go_held(cx);
        self.clear_message(cx);
    }

    /// The daemon lets go of the files it holds for this draft: they leave
    /// it unsent.
    fn let_go_held(&mut self, cx: &mut Context<Self>) {
        let held = self
            .attachments
            .iter()
            .filter_map(Attachment::held_id)
            .collect();
        self.release_held_ids(held, cx);
    }

    /// A fresh request came in, its content on its way. The composition is
    /// the request's from now: a request after it takes the newer ticket,
    /// and a send still out from the last one gives nothing back to it.
    /// What is shown stays, and can be edited, until the content lands and
    /// replaces it, or the request is dropped ([`Self::stop_awaiting`]);
    /// Send waits meanwhile ([`Self::awaiting_content`]).
    pub fn await_content(&mut self, cx: &mut Context<Self>) -> CompositionTicket {
        self.draft_round += 1;
        let ticket = self.ticket();
        self.awaiting = Some(ticket);
        cx.notify();
        ticket
    }

    /// Whether this composition waits for a fresh request's content (none
    /// once another draft or account is in).
    pub fn awaiting_content(&self) -> bool {
        self.awaiting == Some(self.ticket())
    }

    /// The request that took `ticket` is done with: its content landed, or
    /// it was dropped.
    pub fn stop_awaiting(&mut self, ticket: CompositionTicket, cx: &mut Context<Self>) {
        if self.awaiting == Some(ticket) {
            self.awaiting = None;
            cx.notify();
        }
    }

    /// Another account: start over. Answers to what the last account
    /// asked are dropped when they arrive.
    pub fn reset(&mut self, cx: &mut Context<Self>) {
        // Another account: every file held for this one goes, the other
        // drafts' parked ones too.
        let parked = self.parked.iter().filter_map(Attachment::held_id).collect();
        self.release_held_ids(parked, cx);
        // A verdict read for the last account is not this one's.
        self.mention_route = None;
        self._mention_route = None;
        self.route_pending = false;
        self.verdict_failures = [0, 0];
        self._verdict_retry = [None, None];
        self.scope += 1;
        self.followed_chat = None;
        self.forget_models();
        self.draft_round += 1;
        self.parked.clear();
        self._searches = [None, None, None, None, None];
        self.prompts = None;
        self.hermes_commands.clear();
        self.forget_hermes_completions();
        self.forget_approval_mode();
        self.hermes_commands_failed = false;
        self.mention_results = MentionList::default();
        self.context_results.clear();
        self.skill_results.clear();
        self.searched = [None, None, None, None, None];
        self.let_go_held(cx);
        let gone = std::mem::take(&mut self.attachments);
        self.files_gone(&gone, cx);
        self.mention = None;
        self.compare_with.clear();
        self.knowledge.clear();
        self.context.clear();
        self.tool_ids.clear();
        self.filter_ids.clear();
        self.filters_touched = false;
        self.web_search = false;
        self.image_generation = false;
        self.code_interpreter = false;
        self.draft = None;
        self.new_chat_folder = None;
        self.draft_saved = String::new();
        self.draft_unknown = false;
        self._draft = None;
        self._draft_read = None;
        self.end_draft_read(cx);
        self.set_params(serde_json::Value::Null);
        self.draft_model = None;
        self._draft_model = None;
        self.draft_model_out = false;
        self.refresh_models(cx);
        // The last account's text, panel and prompt leave the field.
        cx.emit(ComposerEvent::DraftSwitched);
    }
}

/// Whether `params` holds any setting.
fn has_params(params: &serde_json::Value) -> bool {
    params.as_object().is_some_and(|o| !o.is_empty())
}

fn search(query: &str) -> ComposerSearch {
    ComposerSearch {
        query: query.to_string(),
    }
}

/// `photo.heic` → `photo.jpg`.
fn jpeg_name(name: &str) -> String {
    let stem = Path::new(name)
        .file_stem()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "image".into());
    format!("{stem}.jpg")
}

#[cfg(target_os = "macos")]
fn default_converter() -> Option<Converter> {
    Some(Arc::new(|path: &Path| {
        crate::shell::macos::jpeg_from_image(path, 0.9)
    }))
}

#[cfg(not(target_os = "macos"))]
fn default_converter() -> Option<Converter> {
    None
}

// ── Triggers ───────────────────────────────────────────────────────────────

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TriggerKind {
    /// `/prompt`
    Prompt,
    /// `@model`
    Model,
    /// `#knowledge`: notes, knowledge bases and their files.
    Knowledge,
    /// `$skill`: an Open WebUI skill.
    Skill,
    /// A Hermes command's words (`/queue li`): the gateway's completions.
    /// Never found by [`trigger_at`]; the composer opens it for a command
    /// that takes options.
    HermesArgs,
}

/// A `/`, `@`, `#` or `$` word being typed at the caret.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Trigger {
    pub kind: TriggerKind,
    /// Byte offset of the sigil, so choosing replaces just the word.
    pub start: usize,
    /// What follows the sigil, lower-cased.
    pub query: String,
}

/// The trigger word that ends at `cursor` (a byte offset into `text`).
///
/// Only at the start of a word, and only up to the caret: `src/main.rs` or
/// `1/2` in a sentence is not a request for the prompt menu, and neither is
/// an email address.
pub fn trigger_at(text: &str, cursor: usize) -> Option<Trigger> {
    let mut cursor = cursor.min(text.len());
    while !text.is_char_boundary(cursor) {
        cursor -= 1;
    }
    let before = &text[..cursor];
    let start = before
        .char_indices()
        .rev()
        .find(|(_, c)| c.is_whitespace())
        .map(|(i, c)| i + c.len_utf8())
        .unwrap_or(0);
    let word = &before[start..];
    let mut chars = word.chars();
    let kind = match chars.next()? {
        '/' => TriggerKind::Prompt,
        '@' => TriggerKind::Model,
        '#' => TriggerKind::Knowledge,
        '$' => TriggerKind::Skill,
        _ => return None,
    };
    let rest = chars.as_str();
    let sigil = word.chars().next()?;
    if rest.contains(sigil) {
        return None;
    }
    // `$5` is a price, not a skill.
    if kind == TriggerKind::Skill && rest.starts_with(|c: char| c.is_ascii_digit()) {
        return None;
    }
    Some(Trigger {
        kind,
        start,
        query: rest.to_lowercase(),
    })
}

// ── Mentions ───────────────────────────────────────────────────────────────

/// What an inline mention in the field stands for, kept in its token's id:
/// `U:<user id>`, `C:<channel id>` or `S:<skill id>`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum MentionTarget {
    User(String),
    Channel(String),
    Skill(String),
    /// A model asked in a channel (`<@M:id|Name>`), which answers there.
    Model(String),
}

impl MentionTarget {
    pub fn token_id(&self) -> String {
        match self {
            Self::User(id) => format!("U:{id}"),
            Self::Channel(id) => format!("C:{id}"),
            Self::Skill(id) => format!("S:{id}"),
            Self::Model(id) => format!("M:{id}"),
        }
    }

    pub fn from_token_id(token: &str) -> Option<Self> {
        let (kind, id) = token.split_once(':')?;
        match kind {
            "U" => Some(Self::User(id.to_string())),
            "C" => Some(Self::Channel(id.to_string())),
            "S" => Some(Self::Skill(id.to_string())),
            "M" => Some(Self::Model(id.to_string())),
            _ => None,
        }
    }

    /// The sigil the field shows before its name.
    pub fn sigil(&self) -> char {
        match self {
            Self::Skill(_) => '$',
            _ => '@',
        }
    }
}

/// The mentions in `text` (`(byte range, token id, label)` from the field's
/// inline tokens) as the daemon takes them: UTF-16 offsets, as the core's
/// tracker counts.
pub fn mentions_in(
    text: &str,
    tokens: impl IntoIterator<Item = (std::ops::Range<usize>, String, String)>,
) -> Vec<ComposerMentionDto> {
    tokens
        .into_iter()
        .filter_map(|(range, id, label)| {
            let target = MentionTarget::from_token_id(&id)?;
            if range.end > text.len()
                || !text.is_char_boundary(range.start)
                || !text.is_char_boundary(range.end)
            {
                return None;
            }
            let start = text[..range.start].encode_utf16().count() as i64;
            let end = start + text[range.clone()].encode_utf16().count() as i64;
            let (id_type, kind, id) = match target {
                MentionTarget::User(id) => ("U", conduit_protocol::MentionKind::Entity, id),
                MentionTarget::Channel(id) => ("C", conduit_protocol::MentionKind::Entity, id),
                MentionTarget::Skill(id) => ("M", conduit_protocol::MentionKind::Skill, id),
                MentionTarget::Model(id) => ("M", conduit_protocol::MentionKind::Entity, id),
            };
            Some(ComposerMentionDto {
                start,
                end,
                id,
                label,
                id_type: id_type.into(),
                kind,
            })
        })
        .collect()
}

/// The most of a model's name the empty message box shows, in characters
/// as a reader counts them (mobile's `kChatComposerPlaceholderMaxNameLength`).
pub const PLACEHOLDER_NAME_MAX: usize = 24;

/// `name` as the empty message box names the model (mobile's
/// `chatComposerPlaceholder`): its runs of white space as one space, and a
/// name past [`PLACEHOLDER_NAME_MAX`] characters cut to one less and an
/// ellipsis. None for a name with nothing to show.
pub fn placeholder_model_name(name: &str) -> Option<String> {
    use unicode_segmentation::UnicodeSegmentation as _;
    let name = name.split_whitespace().collect::<Vec<_>>().join(" ");
    if name.is_empty() {
        return None;
    }
    let graphemes: Vec<&str> = name.graphemes(true).collect();
    if graphemes.len() <= PLACEHOLDER_NAME_MAX {
        return Some(name);
    }
    let kept = graphemes[..PLACEHOLDER_NAME_MAX - 1].concat();
    Some(format!("{}\u{2026}", kept.trim_end()))
}

/// What Regenerate With offers under an answer, by id and name: the models
/// of `list`, less the Hermes agents. An answer that offers it is not a
/// Hermes chat's, and a regenerate runs on its chat's own server, which knows
/// no Hermes model (the daemon refuses one there).
pub fn regenerate_with_models(list: &ModelList) -> Vec<(String, String)> {
    list.models
        .iter()
        .filter(|m| !is_hermes_agent(m))
        .map(|m| (m.id.clone(), m.name.clone()))
        .collect()
}

/// The model `id` among the account's models, then the coding agents.
pub fn find_model<'a>(list: &'a ModelList, id: &str) -> Option<&'a ModelSummary> {
    list.models.iter().chain(&list.agents).find(|m| m.id == id)
}

/// An answer's model, `id`, as its header names it: as the picker names it
/// (a coding agent as "Codex · gpt-5.1", even once its terminal no longer
/// offers it); else by the name the answer kept when it was written
/// (`fallback`, a Hermes answer's agent id after a confirmed model switch,
/// as the phone's header falls back to it); else as it is.
pub fn answer_model_name(list: Option<&ModelList>, id: &str, fallback: Option<&str>) -> String {
    list.and_then(|list| {
        find_model(list, id)
            .map(|m| m.name.clone())
            .or_else(|| list.agent_names.get(id).cloned())
    })
    .or_else(|| {
        fallback
            .map(str::trim)
            .filter(|f| !f.is_empty())
            .map(str::to_string)
    })
    .unwrap_or_else(|| id.to_string())
}

/// How a model is named on screen: with its direct connection, when it
/// comes from one.
pub fn model_label(model: &ModelSummary) -> String {
    match &model.connection {
        // Apple On-Device's connection is named as the model is.
        Some(c) if c != &model.name => format!("{} \u{b7} {c}", model.name),
        _ => model.name.clone(),
    }
}

/// Where a coding agent runs, as its picker row says under its name: its
/// terminal, else `agent/model`. None for a model that is no agent.
pub fn agent_place(model: &ModelSummary) -> Option<String> {
    let agent = model.agent.as_ref()?;
    Some(
        agent
            .terminal_name
            .clone()
            .unwrap_or_else(|| format!("{}/{}", agent.agent, agent.model)),
    )
}

/// Where a picker row's model runs: a coding agent's terminal, or the device
/// that offers it through Tether (`Studio Mac · Lab`).
pub fn model_place(model: &ModelSummary) -> Option<String> {
    agent_place(model).or_else(|| model.device.clone())
}

/// What VoiceOver calls a picker row: its name on screen, and for a coding
/// agent or a device's model where it runs, so two of one model in
/// different places are told apart.
pub fn picker_row_name(model: &ModelSummary) -> String {
    match model_place(model) {
        Some(place) => format!("{} \u{b7} {place}", model_label(model)),
        None => model_label(model),
    }
}

/// Whether `model` is Apple's on-device model: a Direct model the daemon's
/// Apple adapter lists (`apple_on_device` among its capabilities).
pub fn is_apple_on_device(model: &ModelSummary) -> bool {
    model.connection.is_some() && model.capabilities.iter().any(|c| c == "apple_on_device")
}

/// One row of the model picker's list.
// A picker holds a few dozen rows for as long as it is open: boxing every
// model to shrink the heading would buy nothing.
#[allow(clippy::large_enum_variant)]
#[derive(Clone, Debug, PartialEq)]
pub enum PickerRow {
    /// A group's title under More Models (an agent section).
    Heading(String),
    Model(ModelSummary),
}

/// Whether the picker has models past its featured ones (the coding agents
/// among them).
pub fn has_more_models(list: &ModelList) -> bool {
    !list.featured_ids.is_empty()
        && (list.more_sections.iter().any(|s| !s.ids.is_empty())
            || list
                .agents
                .iter()
                .any(|a| !list.featured_ids.contains(&a.id)))
}

/// The picker's rows, as mobile's sheet lays them out (the daemon says
/// which are featured): with a `query`, every match, pinned first; without,
/// the featured models (the pinned ones, or the first few, the default and
/// the selected), and with `more` the rest, each titled group under its
/// heading. A daemon that sent no layout gets every model. The selected
/// terminal's coding agents come last, under `agents_heading`, as mobile's
/// sheet lists them (one pinned or selected leads with the featured ones).
pub fn picker_rows(
    list: &ModelList,
    query: &str,
    more: bool,
    agents_heading: &str,
) -> Vec<PickerRow> {
    let by_id = |id: &str| find_model(list, id).cloned();
    let agents_section = |rows: &mut Vec<PickerRow>, agents: Vec<ModelSummary>| {
        if !agents.is_empty() {
            rows.push(PickerRow::Heading(agents_heading.to_string()));
            rows.extend(agents.into_iter().map(PickerRow::Model));
        }
    };
    if !query.trim().is_empty() || list.featured_ids.is_empty() {
        let matched = |models: &[ModelSummary]| -> Vec<ModelSummary> {
            let mut found: Vec<ModelSummary> = if query.trim().is_empty() {
                models.to_vec()
            } else {
                match_models(query.trim(), models, usize::MAX)
                    .into_iter()
                    .cloned()
                    .collect()
            };
            found.sort_by_key(|m| !m.pinned);
            found
        };
        let mut rows: Vec<PickerRow> = matched(&list.models)
            .into_iter()
            .map(PickerRow::Model)
            .collect();
        agents_section(&mut rows, matched(&list.agents));
        return rows;
    }
    let mut rows: Vec<PickerRow> = list
        .featured_ids
        .iter()
        .filter_map(|id| by_id(id))
        .map(PickerRow::Model)
        .collect();
    if more {
        for section in &list.more_sections {
            let models: Vec<_> = section.ids.iter().filter_map(|id| by_id(id)).collect();
            if models.is_empty() {
                continue;
            }
            if !section.label.is_empty() {
                rows.push(PickerRow::Heading(section.label.clone()));
            }
            rows.extend(models.into_iter().map(PickerRow::Model));
        }
        let agents = list
            .agents
            .iter()
            .filter(|a| !list.featured_ids.contains(&a.id))
            .cloned()
            .collect();
        agents_section(&mut rows, agents);
    }
    rows
}

/// Models whose name or id matches `query`: those that start with it first.
pub fn match_models<'a>(
    query: &str,
    models: &'a [ModelSummary],
    limit: usize,
) -> Vec<&'a ModelSummary> {
    let query = query.to_lowercase();
    let (mut starts, mut contains) = (vec![], vec![]);
    for m in models {
        let (name, id) = (m.name.to_lowercase(), m.id.to_lowercase());
        if name.starts_with(&query) || id.starts_with(&query) {
            starts.push(m);
        } else if name.contains(&query) || id.contains(&query) {
            contains.push(m);
        }
    }
    starts.extend(contains);
    starts.truncate(limit);
    starts
}

/// A Hermes catalog's `/` commands as the menu lists prompts: `/name`,
/// titled by what it does (its name when Hermes says nothing).
pub fn hermes_prompts(catalog: &conduit_protocol::HermesCatalog) -> Vec<PromptSummary> {
    catalog
        .commands
        .iter()
        .map(|c| {
            let description = c
                .description
                .as_deref()
                .map(str::trim)
                .filter(|d| !d.is_empty())
                .map(String::from);
            PromptSummary {
                command: format!("/{}", c.name),
                title: description.clone().unwrap_or_else(|| c.name.clone()),
                description,
                uses_clipboard: false,
            }
        })
        .collect()
}

/// The command of `commands` that `text` starts with (`/name` or an alias,
/// any case), and the words after it, trimmed.
pub fn hermes_command_in<'c, 't>(
    commands: &'c [conduit_protocol::HermesCommandDto],
    text: &'t str,
) -> Option<(&'c conduit_protocol::HermesCommandDto, &'t str)> {
    let rest = text.trim_start().strip_prefix('/')?;
    let end = rest.find(char::is_whitespace).unwrap_or(rest.len());
    let word = rest[..end].to_lowercase();
    if word.is_empty() {
        return None;
    }
    let command = commands.iter().find(|c| {
        c.name.to_lowercase() == word || c.aliases.iter().any(|a| a.to_lowercase() == word)
    })?;
    Some((command, rest[end..].trim()))
}

/// `text` up to `utf16` (a UTF-16 offset, as the gateway counts), then
/// `insert`: a `hermes.completeSlash` item put in place. Past the end, the
/// item follows the text.
pub fn replace_from_utf16(text: &str, utf16: usize, insert: &str) -> String {
    let mut units = 0;
    let mut at = text.len();
    for (i, c) in text.char_indices() {
        if units >= utf16 {
            at = i;
            break;
        }
        units += c.len_utf16();
    }
    format!("{}{insert}", &text[..at])
}

/// Prompts whose command starts with `query`, then those whose title
/// contains it.
pub fn match_prompts<'a>(
    query: &str,
    prompts: &'a [PromptSummary],
    limit: usize,
) -> Vec<&'a PromptSummary> {
    let query = query.to_lowercase();
    let (mut by_command, mut by_title) = (vec![], vec![]);
    for p in prompts {
        let command = p.command.trim_start_matches('/').to_lowercase();
        if command.starts_with(&query) {
            by_command.push(p);
        } else if p.title.to_lowercase().contains(&query) {
            by_title.push(p);
        }
    }
    by_command.extend(by_title);
    by_command.truncate(limit);
    by_command
}

// ── File types ─────────────────────────────────────────────────────────────

fn extension(name: &str) -> String {
    Path::new(name)
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or_default()
        .to_ascii_lowercase()
}

/// A content type from the file name, for the upload and the thumbnail.
pub fn content_type_for(name: &str) -> Option<String> {
    let mime = match extension(name).as_str() {
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "bmp" => "image/bmp",
        "heic" => "image/heic",
        "heif" => "image/heif",
        "tif" | "tiff" => "image/tiff",
        "svg" => "image/svg+xml",
        "pdf" => "application/pdf",
        "txt" | "log" => "text/plain",
        "md" | "markdown" => "text/markdown",
        "csv" => "text/csv",
        "json" => "application/json",
        "html" | "htm" => "text/html",
        "docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "pptx" => "application/vnd.openxmlformats-officedocument.presentationml.presentation",
        _ => return None,
    };
    Some(mime.into())
}

fn format_for_mime(mime: &str) -> Option<ImageFormat> {
    Some(match mime {
        "image/png" => ImageFormat::Png,
        "image/jpeg" => ImageFormat::Jpeg,
        "image/gif" => ImageFormat::Gif,
        "image/webp" => ImageFormat::Webp,
        "image/bmp" => ImageFormat::Bmp,
        "image/tiff" => ImageFormat::Tiff,
        "image/svg+xml" => ImageFormat::Svg,
        _ => return None,
    })
}

fn mime_for(format: ImageFormat) -> &'static str {
    match format {
        ImageFormat::Png => "image/png",
        ImageFormat::Jpeg => "image/jpeg",
        ImageFormat::Gif => "image/gif",
        ImageFormat::Webp => "image/webp",
        ImageFormat::Bmp => "image/bmp",
        ImageFormat::Tiff => "image/tiff",
        ImageFormat::Svg => "image/svg+xml",
        _ => "application/octet-stream",
    }
}

fn extension_for(format: ImageFormat) -> &'static str {
    match format {
        ImageFormat::Png => "png",
        ImageFormat::Jpeg => "jpg",
        ImageFormat::Gif => "gif",
        ImageFormat::Webp => "webp",
        ImageFormat::Bmp => "bmp",
        ImageFormat::Tiff => "tiff",
        ImageFormat::Svg => "svg",
        _ => "img",
    }
}

#[cfg(test)]
mod tests {
    fn summary(id: &str, pinned: bool) -> ModelSummary {
        ModelSummary {
            id: id.into(),
            name: id.into(),
            description: None,
            pinned,
            capabilities: vec![],
            connection: None,
            logo: None,
            agent: None,
            device: None,
        }
    }

    fn laid_out() -> ModelList {
        ModelList {
            models: vec![
                summary("a", true),
                summary("b", false),
                summary("c", false),
                summary("agent", false),
            ],
            selected_id: Some("a".into()),
            featured_ids: vec!["a".into()],
            more_sections: vec![
                conduit_protocol::ModelSection {
                    label: String::new(),
                    ids: vec!["b".into(), "c".into()],
                },
                conduit_protocol::ModelSection {
                    label: "Agents".into(),
                    ids: vec!["agent".into()],
                },
            ],
            can_pin: true,
            default_id: None,
            agents: vec![],
            agent_names: Default::default(),
            chat_agent: None,
            revision: 0,
        }
    }

    fn coding_agent(id: &str) -> ModelSummary {
        ModelSummary {
            agent: Some(conduit_protocol::TerminalAgentDto {
                terminal_id: "bench".into(),
                terminal_name: Some("Bench".into()),
                agent: "codex".into(),
                agent_name: "Codex".into(),
                model: id.into(),
            }),
            ..summary(id, false)
        }
    }

    /// A model the chat was saved with and the server hid since comes in
    /// `models` but in no section: the composer resolves it to show and
    /// send, and the picker lists it only for a search.
    #[test]
    fn a_hidden_saved_model_resolves_but_is_no_picker_row() {
        let mut list = laid_out();
        list.models.push(summary("hidden", false));
        list.selected_id = Some("hidden".into());
        assert_eq!(
            find_model(&list, "hidden").map(|m| m.id.as_str()),
            Some("hidden")
        );
        let rows = picker_rows(&list, "", true, "Agents");
        assert!(
            !rows
                .iter()
                .any(|r| matches!(r, PickerRow::Model(m) if m.id == "hidden")),
            "{rows:?}"
        );
    }

    #[test]
    fn an_answer_falls_back_to_the_name_it_kept_for_a_model_not_on_offer() {
        let mut list = laid_out();
        list.models[1].name = "Basil 7B".into();
        // On offer: as the picker names it, whatever the answer kept.
        assert_eq!(
            answer_model_name(Some(&list), "b", Some("Older Name")),
            "Basil 7B"
        );
        // Not on offer (a Hermes agent id after a confirmed switch): the
        // name the answer kept.
        let agent_id = "hermes:agent:desktop:7f3a9c";
        assert_eq!(
            answer_model_name(Some(&list), agent_id, Some(" Demo Model Large ")),
            "Demo Model Large"
        );
        assert_eq!(
            answer_model_name(None, agent_id, Some("Demo Model Large")),
            "Demo Model Large"
        );
        // Nothing kept: the id as it is.
        assert_eq!(
            answer_model_name(Some(&list), agent_id, Some("  ")),
            agent_id
        );
        assert_eq!(answer_model_name(Some(&list), agent_id, None), agent_id);
    }

    #[test]
    fn the_message_box_names_a_model_in_at_most_24_characters() {
        assert_eq!(placeholder_model_name("  "), None);
        assert_eq!(
            placeholder_model_name(" Kestrel\n  8B ").as_deref(),
            Some("Kestrel 8B")
        );
        let exact = "a".repeat(24);
        assert_eq!(
            placeholder_model_name(&exact).as_deref(),
            Some(exact.as_str())
        );
        // Cut to 23 and an ellipsis, with no space before it.
        assert_eq!(
            placeholder_model_name("Harbour Pilot Assistant Long Edition").as_deref(),
            Some("Harbour Pilot Assistant\u{2026}")
        );
        // A flag is one character, as a reader counts it.
        let flags = "\u{1F1F3}\u{1F1F4}".repeat(30);
        let shown = placeholder_model_name(&flags).unwrap();
        assert_eq!(shown.chars().filter(|c| *c == '\u{2026}').count(), 1);
        assert_eq!(shown.chars().count(), 23 * 2 + 1);
    }

    #[test]
    fn coding_agents_follow_more_models_under_their_heading() {
        let mut list = laid_out();
        list.agents = vec![coding_agent("gpt-5.1"), coding_agent("gpt-5.1-mini")];
        // A selected agent leads with the featured ones, and only once.
        list.featured_ids.push("gpt-5.1".into());
        list.selected_id = Some("gpt-5.1".into());
        assert_eq!(
            ids(&picker_rows(&list, "", false, "Coding Agents")),
            ["a", "gpt-5.1"]
        );
        assert_eq!(
            ids(&picker_rows(&list, "", true, "Coding Agents")),
            [
                "a",
                "gpt-5.1",
                "b",
                "c",
                "# Agents",
                "agent",
                "# Coding Agents",
                "gpt-5.1-mini"
            ]
        );
        // A search finds them under their heading too.
        assert_eq!(
            ids(&picker_rows(&list, "mini", false, "Coding Agents")),
            ["# Coding Agents", "gpt-5.1-mini"]
        );
        assert_eq!(
            find_model(&list, "gpt-5.1").map(|m| m.id.as_str()),
            Some("gpt-5.1")
        );
        // Only agents past the featured ones: More Models still has some.
        list.more_sections.clear();
        assert!(has_more_models(&list));
        list.agents.truncate(1);
        assert!(!has_more_models(&list));
    }

    fn ids(rows: &[PickerRow]) -> Vec<String> {
        rows.iter()
            .map(|r| match r {
                PickerRow::Heading(h) => format!("# {h}"),
                PickerRow::Model(m) => m.id.clone(),
            })
            .collect()
    }

    #[test]
    fn the_picker_shows_the_featured_models_then_more_under_their_headings() {
        let list = laid_out();
        assert!(has_more_models(&list));
        assert_eq!(ids(&picker_rows(&list, "", false, "Coding Agents")), ["a"]);
        assert_eq!(
            ids(&picker_rows(&list, "", true, "Coding Agents")),
            ["a", "b", "c", "# Agents", "agent"]
        );
    }

    #[test]
    fn a_search_finds_every_model_pinned_first() {
        let mut list = laid_out();
        list.models[2].pinned = true;
        assert_eq!(ids(&picker_rows(&list, "c", false, "Coding Agents")), ["c"]);
        assert_eq!(ids(&picker_rows(&list, " ", false, "Coding Agents")), ["a"]);
        list.featured_ids.clear();
        assert!(!has_more_models(&list));
        assert_eq!(
            ids(&picker_rows(&list, "", false, "Coding Agents")),
            ["a", "c", "b", "agent"]
        );
    }

    use std::sync::Mutex;

    use conduit_protocol::{ContextSuggestions, ToolSummary, UploadedFile};
    use gpui_kit::{Entity, TestAppContext};
    use serde_json::json;

    use super::*;

    #[test]
    fn a_long_paste_becomes_a_file_only_with_the_switch_and_past_the_limit() {
        let on = conduit_protocol::InterfaceSettingsDto {
            available: true,
            large_text_as_file: true,
            ..Default::default()
        };
        let long = "a".repeat(1001);
        assert!(pastes_as_file(&long, &on, true));
        assert!(!pastes_as_file(&"a".repeat(1000), &on, true));
        // Not known to go to Open WebUI: the paste stays text.
        assert!(!pastes_as_file(&long, &on, false));
        let off = conduit_protocol::InterfaceSettingsDto {
            large_text_as_file: false,
            ..on.clone()
        };
        assert!(!pastes_as_file(&long, &off, true));
        let no_account = conduit_protocol::InterfaceSettingsDto {
            available: false,
            ..on
        };
        assert!(!pastes_as_file(&long, &no_account, true));
    }

    /// A paste larger than any file the composer sends stays text: as a
    /// file it could only fail, and its words would be gone.
    #[test]
    fn a_paste_too_large_for_a_file_stays_text() {
        let on = conduit_protocol::InterfaceSettingsDto {
            available: true,
            large_text_as_file: true,
            ..Default::default()
        };
        let huge = "a".repeat(MAX_ATTACHMENT_BYTES as usize + 1);
        assert!(!pastes_as_file(&huge, &on, true));
        let large = "a".repeat(HERMES_MAX_FILE_BYTES + 1);
        assert!(!hermes_pastes_as_file(false, "", &large, &large));
    }
    use crate::stores::rpc::fake::{FakeDaemon, Hold};
    use conduit_protocol::Draft;

    fn t(kind: TriggerKind, start: usize, query: &str) -> Option<Trigger> {
        Some(Trigger {
            kind,
            start,
            query: query.into(),
        })
    }

    #[test]
    fn triggers_start_a_word_and_end_at_the_caret() {
        let end = |s: &str| trigger_at(s, s.len());
        assert_eq!(end("/"), t(TriggerKind::Prompt, 0, ""));
        assert_eq!(end("/Sum"), t(TriggerKind::Prompt, 0, "sum"));
        assert_eq!(end("please /sum"), t(TriggerKind::Prompt, 7, "sum"));
        assert_eq!(end("line one\n@gpt"), t(TriggerKind::Model, 9, "gpt"));
        assert_eq!(end("#docs"), t(TriggerKind::Knowledge, 0, "docs"));
        // Not at the start of a word.
        assert_eq!(end("src/main.rs"), None);
        assert_eq!(end("1/2"), None);
        assert_eq!(end("me@example.org"), None);
        assert_eq!(end("issue#4"), None);
        // A finished word, or a path, is not a trigger.
        assert_eq!(end("/summarize "), None);
        assert_eq!(end("/usr/bin"), None);
        assert_eq!(end("plain text"), None);
        // Up to the caret, not the end of the text.
        assert_eq!(
            trigger_at("/sum and more", 4),
            t(TriggerKind::Prompt, 0, "sum")
        );
        // Non-ASCII before the caret.
        assert_eq!(end("ça /tr"), t(TriggerKind::Prompt, 4, "tr"));
        assert_eq!(trigger_at("é", 1), None);
    }

    /// Regenerate With under an answer of an Open WebUI chat offers the
    /// chat's server models, never the Hermes gateway or its models.
    #[test]
    fn regenerate_with_offers_no_hermes_model() {
        let list = ModelList {
            models: vec![
                model("fake-model", "Fake Model"),
                model("hermes:agent:default", "Local Gateway"),
                model("hermes:agent:desktop:abc", "demo-model"),
                model("fake-model-b", "Fake Model B"),
            ],
            ..Default::default()
        };
        assert_eq!(
            regenerate_with_models(&list),
            vec![
                ("fake-model".to_string(), "Fake Model".to_string()),
                ("fake-model-b".to_string(), "Fake Model B".to_string()),
            ]
        );
    }

    fn model(id: &str, name: &str) -> ModelSummary {
        ModelSummary {
            id: id.into(),
            name: name.into(),
            description: None,
            pinned: false,
            capabilities: vec![],
            connection: None,
            logo: None,
            agent: None,
            device: None,
        }
    }

    fn prompt(command: &str, title: &str) -> PromptSummary {
        PromptSummary {
            command: command.into(),
            title: title.into(),
            description: None,
            uses_clipboard: false,
        }
    }

    #[test]
    fn matches_put_prefixes_first() {
        let models = vec![
            model("a/mini", "Big mini"),
            model("mini-2", "Mini 2"),
            model("x", "Other"),
        ];
        let names: Vec<_> = match_models("mini", &models, 8)
            .iter()
            .map(|m| m.id.as_str())
            .collect();
        assert_eq!(names, vec!["mini-2", "a/mini"]);
        assert_eq!(match_models("", &models, 2).len(), 2);
        let mut direct = model("d", "Llama");
        direct.connection = Some("Local".into());
        assert_eq!(model_label(&direct), "Llama \u{b7} Local");
        assert!(!is_apple_on_device(&direct));
        // Apple's model and its connection share a name: said once.
        let mut apple = model(
            "direct:apple-on-device:system-language-model",
            "Apple On-Device",
        );
        apple.connection = Some("Apple On-Device".into());
        apple.capabilities = vec!["apple_on_device".into(), "structured_outputs".into()];
        assert_eq!(model_label(&apple), "Apple On-Device");
        assert!(is_apple_on_device(&apple));
        // A server's model cannot claim to be Apple's: it has no connection.
        apple.connection = None;
        assert!(!is_apple_on_device(&apple));
        // A coding agent's row is called by where it runs too: its
        // terminal, else agent/model.
        assert_eq!(picker_row_name(&direct), "Llama \u{b7} Local");
        let mut agent = model("agent:t1:codex:gpt-5", "gpt-5");
        agent.agent = Some(conduit_protocol::TerminalAgentDto {
            terminal_id: "t1".into(),
            terminal_name: Some("Greenhouse".into()),
            agent: "codex".into(),
            agent_name: "Codex".into(),
            model: "gpt-5".into(),
        });
        assert_eq!(picker_row_name(&agent), "gpt-5 \u{b7} Greenhouse");
        agent.agent.as_mut().unwrap().terminal_name = None;
        assert_eq!(picker_row_name(&agent), "gpt-5 \u{b7} codex/gpt-5");
        // So is a model one of the user's devices offers: its device.
        let mut device = model("qwen3:8b", "qwen3:8b");
        device.device = Some("Studio Mac \u{b7} Garage lab".into());
        assert_eq!(
            model_place(&device).as_deref(),
            Some("Studio Mac \u{b7} Garage lab")
        );
        assert_eq!(
            picker_row_name(&device),
            "qwen3:8b \u{b7} Studio Mac \u{b7} Garage lab"
        );

        let prompts = vec![
            prompt("/translate", "Summarize in French"),
            prompt("/summarize", "Summary"),
        ];
        let commands: Vec<_> = match_prompts("sum", &prompts, 8)
            .iter()
            .map(|p| p.command.as_str())
            .collect();
        assert_eq!(commands, vec!["/summarize", "/translate"]);
    }

    /// Reports progress halfway, then answers from `outcome`.
    fn uploader(outcome: Arc<Mutex<Vec<Result<UploadedFile, UploadError>>>>) -> Uploader {
        Arc::new(move |req: UploadRequest| {
            let total = req.bytes.len() as u64;
            (req.progress)(total / 2, total);
            let answer = outcome.lock().unwrap().remove(0);
            Box::pin(async move { answer })
        })
    }

    /// Answers each file by its name, whichever is read first.
    fn uploader_by_name(
        outcome: Vec<(&'static str, Result<UploadedFile, UploadError>)>,
    ) -> Uploader {
        let outcome = Arc::new(Mutex::new(outcome));
        Arc::new(move |req: UploadRequest| {
            let mut outcome = outcome.lock().unwrap();
            let at = outcome.iter().position(|(n, _)| *n == req.name).unwrap();
            let answer = outcome.remove(at).1;
            Box::pin(async move { answer })
        })
    }

    fn uploaded(id: &str) -> Result<UploadedFile, UploadError> {
        Ok(UploadedFile {
            id: id.into(),
            name: "x".into(),
            size: 1,
            content_type: None,
        })
    }

    fn store(
        daemon: &FakeDaemon,
        outcome: Arc<Mutex<Vec<Result<UploadedFile, UploadError>>>>,
        cx: &mut TestAppContext,
    ) -> Entity<ComposerStore> {
        let rpc = daemon.rpc();
        cx.new(|_| ComposerStore::new(rpc, Some(uploader(outcome))))
    }

    /// Files a plan already looked at off the UI thread (Open With's, on a
    /// network share maybe) go in as the plan found them, with no look at
    /// the disk here: one gone since goes in at the plan's size, and its
    /// read, in the background, fails.
    #[gpui_kit::test]
    fn checked_files_go_in_without_a_look_at_the_disk(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let store = store(&daemon, Arc::new(Mutex::new(vec![])), cx);
        // A file in a folder that is not there.
        let temp = crate::temp_dir_for_test();
        let gone = temp.path().join("gone").join("Packing list.txt");
        store.update(cx, |s, cx| s.add_checked_files(&[(gone, 12)], cx));
        store.read_with(cx, |s, _| {
            assert_eq!(s.attachments.len(), 1);
            assert_eq!(s.attachments[0].size, 12, "its size was looked up again");
            assert!(matches!(s.attachments[0].state, UploadState::Reading));
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(matches!(s.attachments[0].state, UploadState::Failed { .. }));
        });
    }

    /// Paste Large Text as File uploads to Open WebUI: a long paste goes
    /// up only for a message known to go there. Never in a Hermes session's
    /// chat, before the open chat's own model list has answered, or with a
    /// Direct (or Apple) model or a Hermes agent named for the message.
    #[gpui_kit::test]
    fn a_long_paste_uploads_only_for_a_message_known_to_go_to_open_webui(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::ComposerOptions>(verdicts(None));
        let asked = Arc::new(Mutex::new(Vec::<String>::new()));
        let uploader: Uploader = {
            let asked = asked.clone();
            Arc::new(move |req: UploadRequest| {
                asked.lock().unwrap().push(req.name.clone());
                Box::pin(async { uploaded("f1") })
            })
        };
        let model = |id: &str, name: &str| conduit_protocol::ModelSummary {
            id: id.into(),
            name: name.into(),
            description: None,
            pinned: false,
            capabilities: vec![],
            connection: None,
            logo: None,
            agent: None,
            device: None,
        };
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(uploader)));
        let on = conduit_protocol::InterfaceSettingsDto {
            available: true,
            large_text_as_file: true,
            ..Default::default()
        };
        let long = "a".repeat(1500);
        let paste = |store: &Entity<ComposerStore>, cx: &mut TestAppContext| {
            let taken = store.update(cx, |s, cx| {
                s.paste_text(&long, &on, "Pasted text.txt".into(), cx)
            });
            cx.run_until_parked();
            taken
        };
        let open = |id: &str, store: &Entity<ComposerStore>, cx: &mut TestAppContext| {
            store.update(cx, |s, cx| {
                s.switch_draft(
                    Some(DraftKey {
                        chat_id: Some(id.into()),
                        folder_id: None,
                    }),
                    "",
                    cx,
                )
            });
            cx.run_until_parked();
        };
        // A Hermes session's chat.
        open("local:hermes_s1", &store, cx);
        assert!(!paste(&store, cx));
        // An Open WebUI chat whose own list has not answered yet.
        let listing = daemon.hold::<methods::ModelsList>();
        daemon.returns::<methods::ModelsList>(conduit_protocol::ModelList {
            models: vec![model("k", "Kestrel")],
            selected_id: Some("k".into()),
            ..Default::default()
        });
        open("c1", &store, cx);
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        assert!(
            !paste(&store, cx),
            "pasted before the chat's models answered"
        );
        listing.release();
        cx.run_until_parked();
        // A Direct (or Apple) model, or a Hermes agent, named for the message.
        for named in [
            model("direct:p1:gpt-test", "Direct"),
            model("direct:apple-on-device:system-language-model", "Apple"),
            model("hermes:agent:local", "Hermes"),
        ] {
            store.update(cx, |s, cx| s.set_mention(Some(named), cx));
            assert!(!paste(&store, cx));
        }
        assert!(
            asked.lock().unwrap().is_empty(),
            "{:?}",
            asked.lock().unwrap()
        );
        store.read_with(cx, |s, _| assert!(s.attachments.is_empty()));
        // The chat's own Open WebUI model: the paste is a file.
        store.update(cx, |s, cx| s.set_mention(None, cx));
        assert!(paste(&store, cx));
        assert_eq!(*asked.lock().unwrap(), ["Pasted text.txt"]);
    }

    #[gpui_kit::test]
    fn attachments_upload_on_their_own_and_send_waits_for_them(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let rpc = daemon.rpc();
        let uploader = uploader_by_name(vec![
            ("notes.md", uploaded("f1")),
            (
                "big.pdf",
                Err(UploadError::manual("too big for the server")),
            ),
        ]);
        let store = cx.new(|_| ComposerStore::new(rpc, Some(uploader)));
        models_answered(&daemon, &store, cx);
        let temp = crate::temp_dir_for_test();
        let dir = temp.path().to_path_buf();
        std::fs::create_dir_all(&dir).unwrap();
        let (a, b) = (dir.join("notes.md"), dir.join("big.pdf"));
        std::fs::write(&a, b"# Notes").unwrap();
        std::fs::write(&b, b"%PDF-1.7").unwrap();
        store.update(cx, |s, cx| {
            s.add_paths(&[a.clone(), b.clone()], cx);
            assert!(s.uploading());
            assert_eq!(s.attachments.len(), 2);
            assert_eq!(
                s.attachments[0].content_type.as_deref(),
                Some("text/markdown")
            );
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            assert!(!s.uploading());
            assert_eq!(
                s.attachments[0].state,
                UploadState::Done {
                    file_id: "f1".into()
                }
            );
            assert!(matches!(s.attachments[1].state, UploadState::Failed { .. }));
            assert_eq!(s.pending_files().len(), 1);
            // The failed one is removed by the user; the turn takes the rest.
            let failed = s.attachments[1].local_id;
            s.remove_attachment(failed, cx);
            let turn = s.take_turn(vec![], cx).unwrap();
            assert_eq!(turn.file_ids, vec!["f1".to_string()]);
            assert!(s.attachments.is_empty());
        });
    }

    /// Another thread shown while a file still uploads, and one whose
    /// upload failed: both are parked with their thread's draft, the upload
    /// lands there, and both come back with the draft (the failed one still
    /// offering Try Again).
    #[gpui_kit::test]
    fn a_draft_taken_mid_upload_keeps_its_files(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let (tx, rx) = futures::channel::oneshot::channel::<Result<UploadedFile, UploadError>>();
        let pending = Arc::new(Mutex::new(Some(rx)));
        let upload: Uploader = Arc::new(move |req: UploadRequest| {
            if req.name.starts_with("Pasted") && pending.lock().unwrap().is_some() {
                let rx = pending.lock().unwrap().take().unwrap();
                return Box::pin(async move { rx.await.unwrap() });
            }
            Box::pin(async move { Err(UploadError::manual("refused")) })
        });
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(upload)).with_converter(None));
        models_answered(&daemon, &store, cx);
        let png = Image::from_bytes(ImageFormat::Png, b"\x89PNG".to_vec());
        store.update(cx, |s, cx| s.add_image(&png, cx));
        let temp = crate::temp_dir_for_test();
        let dir = temp.path().to_path_buf();
        std::fs::create_dir_all(&dir).unwrap();
        let notes = dir.join("notes.md");
        std::fs::write(&notes, b"# Notes").unwrap();
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(matches!(
                s.attachments[0].state,
                UploadState::Uploading { .. }
            ));
            assert!(s.attachments[1].can_retry());
        });
        let parked = store.update(cx, |s, cx| s.take_draft(cx));
        store.read_with(cx, |s, _| assert!(s.attachments.is_empty()));
        tx.send(uploaded("f9")).unwrap();
        cx.run_until_parked();
        store.update(cx, |s, cx| assert!(s.put_draft(parked, cx)));
        store.read_with(cx, |s, _| {
            assert_eq!(s.attachments.len(), 2, "a file went with the thread switch");
            assert_eq!(
                s.attachments[0].state,
                UploadState::Done {
                    file_id: "f9".into()
                },
                "the parked file's upload did not land in its draft"
            );
            assert!(s.attachments[1].can_retry());
        });
    }

    #[gpui_kit::test]
    fn a_pasted_image_uploads_with_a_thumbnail(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let outcome = Arc::new(Mutex::new(vec![uploaded("img")]));
        let store = store(&daemon, outcome, cx);
        models_answered(&daemon, &store, cx);
        let png = Image::from_bytes(ImageFormat::Png, b"\x89PNG\r\n\x1a\nxxxx".to_vec());
        store.update(cx, |s, cx| s.add_image(&png, cx));
        store.read_with(cx, |s, _| {
            let a = &s.attachments[0];
            assert_eq!(a.name, "Pasted image.png");
            assert!(a.image.is_some());
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.has_attachments() && !s.uploading()));
    }

    /// An uploader that counts what it is asked to send.
    fn counting_uploader(asked: Arc<Mutex<Vec<String>>>) -> Uploader {
        Arc::new(move |req: UploadRequest| {
            asked.lock().unwrap().push(req.name.clone());
            Box::pin(async move { uploaded("f1") })
        })
    }

    /// A file in a folder of the test's own, kept until the test ends.
    fn a_file(name: &str) -> PathBuf {
        let path = crate::temp_dir_kept_for_test().join(name);
        std::fs::write(&path, b"Low tide at 06:12").unwrap();
        path
    }

    /// Every way a file reaches the composer (the + panel and a drop, Open
    /// With, a pasted image) is refused in a Hermes chat whose connection
    /// takes no files, once per gesture and with nothing left in the
    /// composer: its uploads would go to Open WebUI.
    #[gpui_kit::test]
    fn a_hermes_chat_uploads_no_file(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        models_by_chat(
            &daemon,
            &[("local:hermes_tides", &["hermes:agent:default"])],
        );
        hermes_files_options(&daemon, false);
        let asked: Arc<Mutex<Vec<String>>> = Arc::default();
        let rpc = daemon.rpc();
        let store = cx.new(|_| {
            ComposerStore::new(rpc, Some(counting_uploader(asked.clone()))).with_converter(None)
        });
        let seen: Arc<Mutex<Vec<ComposerEvent>>> = Arc::default();
        let log = seen.clone();
        cx.update(|cx| {
            cx.subscribe(&store, move |_, e: &ComposerEvent, _| {
                log.lock().unwrap().push(e.clone())
            })
            .detach()
        });
        store.update(cx, |s, cx| {
            s.follow_chat(Some("local:hermes_tides".into()), cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        let chart = a_file("Harbour chart.txt");
        let png = Image::from_bytes(ImageFormat::Png, b"\x89PNG\r\n\x1a\nxxxx".to_vec());
        store.update(cx, |s, cx| {
            s.add_paths(&[tides.clone(), chart.clone()], cx);
            s.add_checked_files(&[(tides.clone(), 17)], cx);
            s.add_image(&png, cx);
        });
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), Vec::<String>::new());
        store.read_with(cx, |s, _| assert!(s.attachments.is_empty()));
        let refused = seen
            .lock()
            .unwrap()
            .iter()
            .filter(|e| **e == ComposerEvent::HermesFilesRefused)
            .count();
        assert_eq!(refused, 3, "one notice for each gesture");
    }

    /// The open chat's models answered with an ordinary model, so its
    /// files go up ([`Files::Take`]).
    fn models_answered(
        daemon: &FakeDaemon,
        store: &Entity<ComposerStore>,
        cx: &mut TestAppContext,
    ) {
        models_by_chat(daemon, &[("", &["kestrel"])]);
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
    }

    /// `models.list` answering each chat with its own models: `selected`
    /// first, then the others.
    fn models_by_chat(
        daemon: &FakeDaemon,
        lists: &'static [(&'static str, &'static [&'static str])],
    ) {
        // The core's verdicts, unless the test gives its own options.
        daemon.on_unless_set::<methods::ComposerOptions>(verdicts(None));
        daemon.on::<methods::ModelsList>(move |params| {
            let chat = params.get("chatId").and_then(|c| c.as_str()).unwrap_or("");
            let ids = lists
                .iter()
                .find(|(c, _)| *c == chat)
                .map(|(_, ids)| *ids)
                .unwrap_or(&[]);
            let models: Vec<_> = ids.iter().map(|id| json!({"id": id, "name": id})).collect();
            Ok(json!({"models": models, "selectedId": ids.first()}))
        });
    }

    /// Refusals of a Hermes agent's files, for either reason.
    fn refused(seen: &Mutex<Vec<ComposerEvent>>) -> usize {
        seen.lock()
            .unwrap()
            .iter()
            .filter(|e| {
                matches!(
                    e,
                    ComposerEvent::HermesFilesRefused | ComposerEvent::HermesFilesOnlyInHermesChats
                )
            })
            .count()
    }

    fn events(
        store: &Entity<ComposerStore>,
        cx: &mut TestAppContext,
    ) -> Arc<Mutex<Vec<ComposerEvent>>> {
        let seen: Arc<Mutex<Vec<ComposerEvent>>> = Arc::default();
        let log = seen.clone();
        cx.update(|cx| {
            cx.subscribe(store, move |_, e: &ComposerEvent, _| {
                log.lock().unwrap().push(e.clone())
            })
            .detach()
        });
        seen
    }

    /// Opened from a Hermes chat, an ordinary chat neither refuses a file
    /// nor uploads it while its own models are still out (the models shown
    /// are the last chat's): the file waits, and goes once they answer. A
    /// server's own model whose id starts `hermes:` is no Hermes agent.
    #[gpui_kit::test]
    fn files_wait_for_the_open_chats_own_models(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        // A connection that takes no files.
        hermes_files_options(&daemon, false);
        daemon.returns::<methods::DraftsGet>(Draft::default());
        models_by_chat(
            &daemon,
            &[
                ("c1", &["hermes:agent:default"]),
                ("c2", &["hermes:latest"]),
            ],
        );
        let asked: Arc<Mutex<Vec<String>>> = Arc::default();
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(counting_uploader(asked.clone()))));
        let seen = events(&store, cx);
        store.update(cx, |s, cx| {
            s.switch_draft(Some(key(Some("c1"))), "", cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        assert_eq!(refused(&seen), 1, "c1 sends to a Hermes agent");
        store.read_with(cx, |s, _| assert!(s.attachments.is_empty()));

        let held = daemon.hold::<methods::ModelsList>();
        store.update(cx, |s, cx| {
            s.switch_draft(Some(key(Some("c2"))), "", cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        assert_eq!(refused(&seen), 1, "c2 is not known to be Hermes");
        assert_eq!(*asked.lock().unwrap(), Vec::<String>::new());
        store.read_with(cx, |s, _| {
            assert_eq!(s.attachments.len(), 1);
            assert!(s.uploading(), "Send waits for it");
        });

        drop(held);
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), vec!["Tide table.txt".to_string()]);
        assert_eq!(refused(&seen), 1);
    }

    /// Quick Ask opening with a Hermes agent selected: a file dropped or
    /// pasted before the models answer is held, then refused once they
    /// name the agent, and never uploaded.
    #[gpui_kit::test]
    fn a_file_added_while_hermes_models_load_is_never_uploaded(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        // A connection that takes no files.
        hermes_files_options(&daemon, false);
        models_by_chat(&daemon, &[("", &["hermes:agent:default"])]);
        let asked: Arc<Mutex<Vec<String>>> = Arc::default();
        let rpc = daemon.rpc();
        let store = cx.new(|_| {
            ComposerStore::new(rpc, Some(counting_uploader(asked.clone()))).with_converter(None)
        });
        let seen = events(&store, cx);
        let held = daemon.hold::<methods::ModelsList>();
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        let png = Image::from_bytes(ImageFormat::Png, b"\x89PNG\r\n\x1a\nxxxx".to_vec());
        store.update(cx, |s, cx| {
            s.add_paths(std::slice::from_ref(&tides), cx);
            s.add_image(&png, cx);
        });
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), Vec::<String>::new());
        store.read_with(cx, |s, _| assert_eq!(s.attachments.len(), 2));

        drop(held);
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), Vec::<String>::new());
        assert!(refused(&seen) >= 1);
        let ids = store.read_with(cx, |s, _| {
            assert!(s.attachments.iter().all(Attachment::can_retry));
            s.attachments.iter().map(|a| a.local_id).collect::<Vec<_>>()
        });

        // After a reconnect the models are asked again: Try Again before
        // they answer holds the files, and they answer Hermes again.
        let held = daemon.hold::<methods::ModelsList>();
        store.update(cx, |s, cx| {
            s.reconnected(cx);
            for id in &ids {
                s.retry_attachment(*id, cx);
            }
        });
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), Vec::<String>::new());
        drop(held);
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), Vec::<String>::new());
        store.read_with(cx, |s, _| {
            assert!(s.attachments.iter().all(Attachment::failed));
        });
    }

    /// A file waiting for the models when an `@` Hermes agent is chosen is
    /// not uploaded, nor when the models answer, nor on Try Again while the
    /// agent stays chosen; without it, Try Again uploads it.
    #[gpui_kit::test]
    fn a_file_waiting_as_a_hermes_agent_is_mentioned_is_not_uploaded(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        // A connection that takes no files.
        hermes_files_options(&daemon, false);
        models_by_chat(&daemon, &[("", &["kestrel", "hermes:agent:default"])]);
        let asked: Arc<Mutex<Vec<String>>> = Arc::default();
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(counting_uploader(asked.clone()))));
        let held = daemon.hold::<methods::ModelsList>();
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.set_mention(Some(summary("hermes:agent:default", false)), cx)
        });
        drop(held);
        cx.run_until_parked();
        let id = store.read_with(cx, |s, _| {
            assert!(s.attachments[0].failed());
            s.attachments[0].local_id
        });
        store.update(cx, |s, cx| s.retry_attachment(id, cx));
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), Vec::<String>::new());
        store.update(cx, |s, cx| {
            s.set_mention(None, cx);
            s.retry_attachment(id, cx);
        });
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), vec!["Tide table.txt".to_string()]);
    }

    /// A daemon whose list names Kestrel (revision 1), with a Hermes agent
    /// beside it; a pick of the agent answers it selected (revision 2).
    fn kestrel_and_hermes(daemon: &FakeDaemon) {
        daemon.on_unless_set::<methods::ComposerOptions>(verdicts(None));
        let models = vec![
            model("kestrel", "Kestrel"),
            model("hermes:agent:default", "Hermes"),
        ];
        daemon.returns::<methods::ModelsList>(ModelList {
            models: models.clone(),
            selected_id: Some("kestrel".into()),
            revision: 1,
            ..Default::default()
        });
        daemon.returns::<methods::ModelsSelect>(ModelList {
            models,
            selected_id: Some("hermes:agent:default".into()),
            revision: 2,
            ..Default::default()
        });
    }

    /// A store with c1's models answered, then c2 opened with its models
    /// and a pick of the Hermes agent both still out (the pick shown at once
    /// in the list kept from c1), and a file added.
    fn pick_hermes_while_models_load(
        daemon: &FakeDaemon,
        asked: &Arc<Mutex<Vec<String>>>,
        cx: &mut TestAppContext,
    ) -> (Entity<ComposerStore>, Hold, Hold) {
        daemon.returns::<methods::DraftsGet>(Draft::default());
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(counting_uploader(asked.clone()))));
        store.update(cx, |s, cx| {
            s.switch_draft(Some(key(Some("c1"))), "", cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        let list = daemon.hold::<methods::ModelsList>();
        let pick = daemon.hold::<methods::ModelsSelect>();
        store.update(cx, |s, cx| {
            s.switch_draft(Some(key(Some("c2"))), "", cx);
            s.refresh_models(cx);
            s.select_model("hermes:agent:default", cx);
        });
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        (store, list, pick)
    }

    /// A pick of a Hermes agent still out holds a file, though the chat's
    /// models answer meanwhile naming the model it replaces; the pick lands
    /// and the file is refused, never uploaded.
    #[gpui_kit::test]
    fn a_file_waits_for_a_pick_still_out(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        // A connection that takes no files.
        hermes_files_options(&daemon, false);
        kestrel_and_hermes(&daemon);
        let asked: Arc<Mutex<Vec<String>>> = Arc::default();
        let (store, list, pick) = pick_hermes_while_models_load(&daemon, &asked, cx);
        let seen = events(&store, cx);
        drop(list);
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), Vec::<String>::new());
        assert_eq!(refused(&seen), 0, "the pick is not answered yet");
        drop(pick);
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), Vec::<String>::new());
        assert_eq!(refused(&seen), 1);
        store.read_with(cx, |s, _| assert!(s.attachments[0].failed()));
    }

    /// A pick of a Hermes agent that is refused leaves the chat's model:
    /// the file held meanwhile waits for the models to be read again (the
    /// list shown still names the refused pick), then goes up.
    #[gpui_kit::test]
    fn a_file_held_for_a_refused_pick_goes_up(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        kestrel_and_hermes(&daemon);
        daemon.once::<methods::ModelsSelect>(Err(conduit_daemon::protocol::error(
            "rpc.notFound",
            "no such agent",
        )));
        let asked: Arc<Mutex<Vec<String>>> = Arc::default();
        let (store, list, pick) = pick_hermes_while_models_load(&daemon, &asked, cx);
        let seen = events(&store, cx);
        drop(list);
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), Vec::<String>::new());
        let read_again = daemon.hold::<methods::ModelsList>();
        drop(pick);
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), Vec::<String>::new());
        assert_eq!(refused(&seen), 0, "refused on the pick the daemon refused");
        store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Unknown));
        drop(read_again);
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), vec!["Tide table.txt".to_string()]);
    }

    /// A refused pick whose models cannot be read again leaves nothing
    /// stuck: the read is asked again (as Send does), and the file goes.
    #[gpui_kit::test]
    fn a_file_held_for_a_refused_pick_goes_up_once_the_models_are_read(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        kestrel_and_hermes(&daemon);
        daemon.once::<methods::ModelsSelect>(Err(conduit_daemon::protocol::error(
            "rpc.notFound",
            "no such agent",
        )));
        let asked: Arc<Mutex<Vec<String>>> = Arc::default();
        let (store, list, pick) = pick_hermes_while_models_load(&daemon, &asked, cx);
        drop(list);
        cx.run_until_parked();
        daemon.once::<methods::ModelsList>(Err(conduit_daemon::protocol::error(
            "server.error",
            "down",
        )));
        drop(pick);
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), Vec::<String>::new());
        store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Unknown));
        store.update(cx, |s, cx| s.ask_list_again(cx));
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), vec!["Tide table.txt".to_string()]);
    }

    /// A new chat in a folder whose model (a Hermes agent) is still being
    /// looked up holds a file, then refuses it once the folder's model is in.
    #[gpui_kit::test]
    fn a_file_waits_for_a_folders_model(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        // A connection that takes no files.
        hermes_files_options(&daemon, false);
        kestrel_and_hermes(&daemon);
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.returns::<methods::FoldersDraftModel>(
            serde_json::from_value(json!({"folderId": "f", "modelIds": ["hermes:agent:default"]}))
                .unwrap(),
        );
        let asked: Arc<Mutex<Vec<String>>> = Arc::default();
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(counting_uploader(asked.clone()))));
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        let lookup = daemon.hold::<methods::FoldersDraftModel>();
        let folder = DraftKey {
            chat_id: None,
            folder_id: Some("f".into()),
        };
        store.update(cx, |s, cx| s.switch_draft(Some(folder), "", cx));
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), Vec::<String>::new());
        drop(lookup);
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), Vec::<String>::new());
        store.read_with(cx, |s, _| assert!(s.attachments[0].failed()));
    }

    /// A chat saved with a coding agent, opened while another model is
    /// selected: its list is asked even while the first list is on its way,
    /// the agent is offered (by the name the picker gives it) and never
    /// selected for the user, and Switch picks it for that chat. The
    /// composer's options are asked for the model it shows.
    #[gpui_kit::test]
    fn a_chat_saved_with_an_agent_offers_switch_to_it(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let agent = "agent:north:codex:gpt-test";
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("k", "Kestrel")],
            selected_id: Some("k".into()),
            agent_names: [(agent.to_string(), "Codex · gpt-test".to_string())].into(),
            chat_agent: Some(agent.into()),
            ..Default::default()
        });
        daemon.returns::<methods::ModelsSelect>(ModelList {
            models: vec![model("k", "Kestrel")],
            selected_id: Some(agent.into()),
            agents: vec![model(agent, "Codex · gpt-test")],
            ..Default::default()
        });
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        daemon.returns::<methods::DraftsGet>(Draft::default());
        let store = store(&daemon, Arc::default(), cx);
        // The first list has not answered when the chat opens.
        let first = daemon.hold::<methods::ModelsList>();
        store.update(cx, |s, cx| s.refresh_models(cx));
        store.update(cx, |s, cx| {
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("chat-7".into()),
                    folder_id: None,
                }),
                "",
                cx,
            )
        });
        first.release();
        cx.run_until_parked();
        let lists = daemon.calls::<methods::ModelsList>();
        assert!(
            lists.iter().any(|q| q["chatId"] == "chat-7"),
            "the opened chat was not listed: {lists:?}"
        );
        store.read_with(cx, |s, _| {
            assert_eq!(s.selected_model().map(|m| m.id.as_str()), Some("k"));
            assert_eq!(
                s.chat_agent(),
                Some((agent.to_string(), "Codex · gpt-test".to_string()))
            );
        });
        let options = daemon
            .calls::<methods::ComposerOptions>()
            .pop()
            .expect("options");
        assert_eq!(options["modelId"], "k");
        assert!(daemon.calls::<methods::ModelsSelect>().is_empty());
        // A one-message model and a comparison are set; then Switch, to an
        // agent this list does not offer.
        store.update(cx, |s, cx| {
            s.set_mention(Some(model("k", "Kestrel")), cx);
            s.toggle_compare_with(model("b", "B"), cx);
        });
        store.update(cx, |s, cx| s.switch_to_chat_agent(agent, cx));
        store.read_with(cx, |s, _| {
            assert!(s.compare_with.is_empty(), "the comparison outlived Switch");
        });
        cx.run_until_parked();
        let picks = daemon.calls::<methods::ModelsSelect>();
        assert_eq!(picks.len(), 1);
        assert_eq!(picks[0]["id"], agent);
        assert_eq!(picks[0]["chatId"], "chat-7");
        store.read_with(cx, |s, _| {
            assert_eq!(s.chat_agent(), None);
            assert!(s.mention.is_none(), "the one-message model outlived Switch");
            assert_eq!(
                s.selected_model().map(|m| m.id.as_str()),
                Some(agent),
                "Switch did not select the chat's agent"
            );
        });
    }

    /// A temporary chat picks a regular model: the pick's answer lists the
    /// terminal's agents (it is for a chat that is not temporary), but the
    /// composer offers none, so no agent can be picked or run there.
    #[gpui_kit::test]
    fn a_temporary_chat_offers_no_agent_after_a_pick(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let agent = "agent:north:codex:gpt-test";
        let with_agents = |selected: &str| ModelList {
            models: vec![model("k", "Kestrel")],
            selected_id: Some(selected.into()),
            agents: vec![model(agent, "Codex · gpt-test")],
            ..Default::default()
        };
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("k", "Kestrel")],
            selected_id: Some("k".into()),
            ..Default::default()
        });
        daemon.returns::<methods::ModelsSelect>(with_agents("k"));
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.select_model("k", cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            let list = s.models.as_ref().expect("a list");
            assert!(list.agents.is_empty(), "a temporary chat offered an agent");
            assert!(find_model(list, agent).is_none());
        });
        // The pick says it is a temporary chat's: never New Chat's.
        assert_eq!(
            daemon.calls::<methods::ModelsSelect>()[0]["temporary"],
            true
        );
        // A pin answers with New Chat's list (it carries no temporary): the
        // temporary chat's list is read again, never replaced by it.
        daemon.returns::<methods::ModelsSetPinned>(ModelList {
            models: vec![model("k", "Kestrel"), model("n", "Nuthatch")],
            selected_id: Some("n".into()),
            ..Default::default()
        });
        let lists = daemon.calls::<methods::ModelsList>().len();
        store.update(cx, |s, cx| s.set_pinned("k", true, cx));
        cx.run_until_parked();
        let asked = daemon.calls::<methods::ModelsList>();
        assert_eq!(
            asked.len(),
            lists + 1,
            "the temporary list was not read again"
        );
        assert_eq!(asked.last().expect("a list")["temporary"], true);
        store.read_with(cx, |s, _| {
            assert_eq!(
                s.selected_model().map(|m| m.id.as_str()),
                Some("k"),
                "New Chat's pick replaced the temporary chat's"
            );
        });
    }

    /// A chat shows the selection the daemon keeps for it: its agent, which
    /// the daemon lists beside what its terminal lists now (nothing here),
    /// by the name the picker gives it; and every turn names it.
    #[gpui_kit::test]
    fn a_chats_agent_shows_though_its_terminal_lists_none(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let agent = "agent:north:codex:gpt-test";
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("k", "Kestrel")],
            agents: vec![model(agent, "Codex · gpt-test")],
            selected_id: Some(agent.into()),
            agent_names: [(agent.to_string(), "Codex · gpt-test".to_string())].into(),
            ..Default::default()
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("chat-7".into()),
                    folder_id: None,
                }),
                "",
                cx,
            )
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            let shown = s.selected_model().expect("a model shown");
            assert_eq!(
                (shown.id.as_str(), shown.name.as_str()),
                (agent, "Codex · gpt-test")
            );
            assert_eq!(s.turn_options(vec![]).model.as_deref(), Some(agent));
        });
    }

    /// Each chat shows its own selection, as the daemon answers for it:
    /// chat-7's agent there, and chat-8's regular model in chat-8.
    #[gpui_kit::test]
    fn each_chat_shows_its_own_selection(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let agent = "agent:north:codex:gpt-test";
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.on::<methods::ModelsList>(move |q| {
            let chat_7 = q["chatId"] == "chat-7";
            let selected = if chat_7 { agent } else { "k" };
            // The daemon lists a chat's agent beside the models.
            let agents = if chat_7 {
                serde_json::json!([{"id": agent, "name": "Codex", "pinned": false, "capabilities": []}])
            } else {
                serde_json::json!([])
            };
            Ok(serde_json::json!({
                "models": [{"id": "k", "name": "Kestrel", "pinned": false, "capabilities": []}],
                "selectedId": selected,
                "agents": agents,
            }))
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("chat-7".into()),
                    folder_id: None,
                }),
                "",
                cx,
            )
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.turn_options(vec![]).model.as_deref(), Some(agent));
        });
        store.update(cx, |s, cx| {
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("chat-8".into()),
                    folder_id: None,
                }),
                "",
                cx,
            )
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.selected_model().map(|m| m.id.as_str()), Some("k"));
            assert_eq!(s.turn_options(vec![]).model.as_deref(), Some("k"));
        });
    }

    /// A pick the daemon refuses is not installed: the chat keeps what it
    /// had, and no turn names the refused agent.
    #[gpui_kit::test]
    fn a_refused_pick_leaves_the_chat_as_it_was(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let agent = "agent:north:codex:gpt-test";
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("k", "Kestrel")],
            selected_id: Some("k".into()),
            agents: vec![model(agent, "Codex · gpt-test")],
            ..Default::default()
        });
        daemon.once::<methods::ModelsSelect>(Err(conduit_daemon::protocol::error(
            "rpc.notFound",
            "the terminal does not offer it here",
        )));
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("chat-7".into()),
                    folder_id: None,
                }),
                "",
                cx,
            )
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| s.select_model(agent, cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.selected_model().map(|m| m.id.as_str()), Some("k"));
            assert_ne!(s.turn_options(vec![]).model.as_deref(), Some(agent));
        });
    }

    /// A pick still out when the chat's id moves (`route.remap`): the chat
    /// is listed again under its new id, where the daemon moved the pick,
    /// and it shows and sends its agent.
    #[gpui_kit::test]
    fn a_remapped_chat_keeps_its_agent(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let agent = "agent:north:codex:gpt-test";
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.on::<methods::ModelsList>(move |q| {
            let selected = if q["chatId"] == "chat-9" { agent } else { "k" };
            Ok(serde_json::json!({
                "models": [{"id": "k", "name": "Kestrel", "pinned": false, "capabilities": []}],
                "selectedId": selected,
                "agents": [{"id": agent, "name": "Codex · gpt-test", "pinned": false, "capabilities": []}],
            }))
        });
        daemon.returns::<methods::ModelsSelect>(ModelList {
            models: vec![model("k", "Kestrel")],
            agents: vec![model(agent, "Codex · gpt-test")],
            selected_id: Some(agent.into()),
            ..Default::default()
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("local-1".into()),
                    folder_id: None,
                }),
                "",
                cx,
            )
        });
        cx.run_until_parked();
        let held = daemon.hold::<methods::ModelsSelect>();
        store.update(cx, |s, cx| s.select_model(agent, cx));
        store.update(cx, |s, cx| s.rekey_chat("local-1", "chat-9", cx));
        cx.run_until_parked();
        held.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.selected_model().map(|m| m.id.as_str()), Some(agent));
            assert_eq!(s.turn_options(vec![]).model.as_deref(), Some(agent));
        });
    }

    /// A chat saved with a coding agent, with no pick of its own, offers
    /// Switch to it and shows the regular model the daemon answers with.
    #[gpui_kit::test]
    fn a_saved_agent_is_offered_though_picked_elsewhere(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let agent = "agent:north:codex:gpt-test";
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("k", "Kestrel")],
            selected_id: Some("k".into()),
            agent_names: [(agent.to_string(), "Codex · gpt-test".to_string())].into(),
            chat_agent: Some(agent.into()),
            ..Default::default()
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("chat-agent".into()),
                    folder_id: None,
                }),
                "",
                cx,
            )
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.selected_model().map(|m| m.id.as_str()), Some("k"));
            assert_eq!(
                s.chat_agent(),
                Some((agent.to_string(), "Codex · gpt-test".to_string()))
            );
        });
        // A pin answers with this chat's list: the offer stays.
        daemon.returns::<methods::ModelsSetPinned>(ModelList {
            models: vec![model("k", "Kestrel")],
            selected_id: Some("k".into()),
            chat_agent: Some(agent.into()),
            ..Default::default()
        });
        store.update(cx, |s, cx| s.set_pinned("k", true, cx));
        cx.run_until_parked();
        let pins = daemon.calls::<methods::ModelsSetPinned>();
        assert_eq!(pins[0]["chatId"], "chat-agent");
        store.read_with(cx, |s, _| assert!(s.chat_agent().is_some()));
    }

    /// Chat B shows Kestrel; another composer picks a coding agent (the
    /// account's selection) before B's list is read again: B's turn still
    /// names Kestrel, the model it shows, never the account's selection.
    #[gpui_kit::test]
    fn every_send_names_the_model_shown(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("k", "Kestrel")],
            selected_id: Some("k".into()),
            ..Default::default()
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("chat-b".into()),
                    folder_id: None,
                }),
                "",
                cx,
            )
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.turn_options(vec![]).model.as_deref(), Some("k"));
        });
    }

    /// The composer sends only once the open chat's own list answered with
    /// a model to name: not while it is out, not after it failed (until a
    /// later read answers), and not when it names none.
    #[gpui_kit::test]
    fn no_send_without_a_model_shown(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        daemon.returns::<methods::DraftsGet>(Draft::default());
        let first = store(&daemon, Arc::default(), cx);
        let held = daemon.hold::<methods::ModelsList>();
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("k", "Kestrel")],
            selected_id: Some("k".into()),
            ..Default::default()
        });
        first.update(cx, |s, cx| {
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("chat-b".into()),
                    folder_id: None,
                }),
                "",
                cx,
            )
        });
        cx.run_until_parked();
        first.read_with(cx, |s, _| {
            assert!(!s.can_name_model(), "sent while its list was out")
        });
        drop(held);
        // A first read that fails: still no send; a later one that answers.
        let daemon2 = FakeDaemon::new();
        daemon2.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        daemon2.returns::<methods::DraftsGet>(Draft::default());
        daemon2.once::<methods::ModelsList>(Err(conduit_daemon::protocol::error(
            "rpc.serverError",
            "the models could not be read",
        )));
        daemon2.returns::<methods::ModelsList>(ModelList {
            models: vec![model("k", "Kestrel")],
            selected_id: Some("k".into()),
            ..Default::default()
        });
        let store2 = store(&daemon2, Arc::default(), cx);
        store2.update(cx, |s, cx| {
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("chat-b".into()),
                    folder_id: None,
                }),
                "",
                cx,
            )
        });
        cx.run_until_parked();
        store2.read_with(cx, |s, _| {
            assert!(!s.can_name_model(), "sent after its list failed")
        });
        store2.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        store2.read_with(cx, |s, _| assert!(s.can_name_model()));
        // A list that names no model.
        daemon2.returns::<methods::ModelsList>(ModelList::default());
        store2.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        store2.read_with(cx, |s, _| assert!(!s.can_name_model()));
    }

    /// A pick in chat A whose answer is held while the models are read again
    /// (the daemon says they changed before it answers): the read shows
    /// what the daemon keeps for A, and A shows and sends its agent. A pin
    /// answered before the next pick's answer shows that pick, and its
    /// model's options are asked for.
    #[gpui_kit::test]
    fn a_pick_shows_through_a_read_before_its_answer(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let agent = "agent:north:codex:gpt-test";
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        daemon.returns::<methods::DraftsGet>(Draft::default());
        let list = |selected: &str| ModelList {
            models: vec![model("k", "Kestrel")],
            selected_id: Some(selected.into()),
            agents: vec![model(agent, "Codex · gpt-test")],
            ..Default::default()
        };
        daemon.once::<methods::ModelsList>(Ok(list("k")));
        daemon.returns::<methods::ModelsList>(list(agent));
        daemon.returns::<methods::ModelsSelect>(list(agent));
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("chat-a".into()),
                    folder_id: None,
                }),
                "",
                cx,
            )
        });
        cx.run_until_parked();
        let held = daemon.hold::<methods::ModelsSelect>();
        store.update(cx, |s, cx| s.select_model(agent, cx));
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        held.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.selected_model().map(|m| m.id.as_str()), Some(agent));
            assert_eq!(s.turn_options(vec![]).model.as_deref(), Some(agent));
        });
        daemon.returns::<methods::ModelsSetPinned>(list("k"));
        let held = daemon.hold::<methods::ModelsSelect>();
        store.update(cx, |s, cx| s.select_model("k", cx));
        store.update(cx, |s, cx| s.set_pinned("k", true, cx));
        cx.run_until_parked();
        held.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.selected_model().map(|m| m.id.as_str()), Some("k"));
            assert!(
                s.options_answered(),
                "the pinned answer's model has no options"
            );
        });
    }

    /// From a regular chat to an agent chat whose options are still out: it
    /// counts as an agent chat (no Regenerate) until its own options answer,
    /// never on the regular chat's word.
    #[gpui_kit::test]
    fn agent_chat_rules_wait_for_the_chats_own_options(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("k", "Kestrel")],
            selected_id: Some("k".into()),
            ..Default::default()
        });
        daemon.once::<methods::ComposerOptions>(Ok(ComposerOptions::default()));
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions {
            agent_chat: true,
            ..Default::default()
        }));
        let store = store(&daemon, Arc::default(), cx);
        let chat = |id: &str| {
            Some(DraftKey {
                chat_id: Some(id.into()),
                folder_id: None,
            })
        };
        store.update(cx, |s, cx| s.switch_draft(chat("plain-chat"), "", cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(!s.agent_chat()));
        let held = daemon.hold::<methods::ComposerOptions>();
        store.update(cx, |s, cx| s.switch_draft(chat("agent-chat"), "", cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.agent_chat(), "Regenerate offered before its options")
        });
        held.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.agent_chat()));
    }

    /// What a coding agent is, is the daemon's word (`ModelSummary.agent`,
    /// from the core's one parser): a server model whose id only looks like
    /// an agent's is listed, picked and named by the next turn as a regular
    /// model.
    #[gpui_kit::test]
    fn a_server_model_named_like_an_agent_is_a_regular_model(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let research = ModelList {
            models: vec![model("agent:research", "Research")],
            selected_id: Some("agent:research".into()),
            ..Default::default()
        };
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        daemon.returns::<methods::ModelsList>(research.clone());
        daemon.returns::<methods::ModelsSelect>(research);
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("plain-chat".into()),
                    folder_id: None,
                }),
                "",
                cx,
            )
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| s.select_model("agent:research", cx));
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ModelsSelect>()[0]["id"],
            "agent:research"
        );
        store.read_with(cx, |s, _| {
            assert_eq!(
                s.selected_model().map(|m| m.id.as_str()),
                Some("agent:research")
            );
            assert_eq!(
                s.next_model().map(|m| m.id.as_str()),
                Some("agent:research")
            );
            assert!(s.can_name_model());
            assert!(
                !s.agent_chat(),
                "a regular model's chat taken for an agent's"
            );
        });
    }

    /// A new daemon session (a restart, in a setup with no saved account, so
    /// the account in charge never changes): its picks start again at
    /// revision 0, and the chat's fresh list and its options are shown,
    /// never refused against the last session's revision. Until the new
    /// session answers, nothing the last one said is used (its pick, the
    /// model's options, effort and controls, a call), while the draft and
    /// its files stay; the same model's new answers replace the old ones.
    #[gpui_kit::test]
    fn a_new_daemon_session_starts_the_answer_order_afresh(cx: &mut TestAppContext) {
        use std::sync::atomic::{AtomicBool, Ordering};
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.once::<methods::ModelsList>(Ok(ModelList {
            models: vec![model("a", "Alder"), model("b", "Birch")],
            selected_id: Some("a".into()),
            revision: 3,
            ..Default::default()
        }));
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("a", "Alder")],
            selected_id: Some("a".into()),
            ..Default::default()
        });
        // The same model on both sessions; what it offers changed.
        let fresh = Arc::new(AtomicBool::new(false));
        let now = move |f: &Arc<AtomicBool>| f.load(Ordering::SeqCst);
        let f = fresh.clone();
        daemon.on::<methods::ComposerOptions>(move |_| {
            Ok(json!({"voiceCall": true, "webSearch": now(&f)}))
        });
        let f = fresh.clone();
        daemon.on::<methods::ModelsOptions>(move |_| {
            Ok(json!({"modelId": "a", "fastTier": now(&f)}))
        });
        let f = fresh.clone();
        daemon.on::<methods::ModelsControls>(move |_| {
            let key = if now(&f) { "effort" } else { "tier" };
            Ok(json!({"modelId": "a", "controls": [
                {"key": key, "label": key, "options": [{"value": "low", "label": "Low"}]}
            ]}))
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("plain-chat".into()),
                    folder_id: None,
                }),
                "",
                cx,
            )
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.adopt_attachments(
                vec![Attachment::uploaded_for_test(0, "plan.pdf", "file-plan")],
                cx,
            )
        });
        store.read_with(cx, |s, _| {
            assert!(s.call_ready());
            assert_eq!(
                s.answered_model_options().and_then(|o| o.fast_tier),
                Some(false)
            );
        });
        // Until the new session lists the chat, its pick may be gone.
        fresh.store(true, Ordering::SeqCst);
        let listing = daemon.hold::<methods::ModelsList>();
        store.update(cx, |s, cx| s.reconnected(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(!s.can_name_model(), "the last session's pick was named");
            assert!(!s.options_answered(), "the last session's options held");
            assert!(!s.call_ready(), "a call on the last session's word");
            assert!(s.model_options.is_none(), "the last session's effort held");
            assert!(
                s.model_controls.is_none(),
                "the last session's controls held"
            );
            assert_eq!(s.attachments.len(), 1, "the draft's file went");
        });
        listing.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.can_name_model());
            assert!(s.call_ready());
            assert_eq!(s.selected_model().map(|m| m.id.as_str()), Some("a"));
            assert!(s.options.web_search, "the last session's options stayed");
            assert_eq!(
                s.answered_model_options().and_then(|o| o.fast_tier),
                Some(true)
            );
            let keys: Vec<&str> = s
                .answered_controls()
                .map(|c| c.controls.iter().map(|c| c.key.as_str()).collect())
                .unwrap_or_default();
            assert_eq!(keys, vec!["effort"], "the last session's controls stayed");
        });
    }

    /// An answer asked on the last daemon session that lands after a new
    /// one began (a pick's, which a refresh does not replace) is dropped,
    /// whatever its revision.
    #[gpui_kit::test]
    fn an_answer_from_the_last_daemon_session_is_dropped(cx: &mut TestAppContext) {
        use std::sync::atomic::{AtomicBool, Ordering};
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        daemon.once::<methods::ModelsList>(Ok(ModelList {
            models: vec![model("a", "Alder"), model("b", "Birch")],
            selected_id: Some("a".into()),
            ..Default::default()
        }));
        // The new session's list: the same model.
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("a", "Alder")],
            selected_id: Some("a".into()),
            ..Default::default()
        });
        // The pick asked on the last session, answered after the new began.
        daemon.returns::<methods::ModelsSelect>(ModelList {
            models: vec![model("a", "Alder"), model("b", "Birch")],
            selected_id: Some("b".into()),
            revision: 5,
            ..Default::default()
        });
        // The model's options, as each session answers them.
        let fresh = Arc::new(AtomicBool::new(false));
        let f = fresh.clone();
        daemon.on::<methods::ModelsOptions>(move |_| {
            Ok(json!({"modelId": "a", "fastTier": f.load(Ordering::SeqCst)}))
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("plain-chat".into()),
                    folder_id: None,
                }),
                "",
                cx,
            )
        });
        cx.run_until_parked();
        let late_options = daemon.hold_one::<methods::ModelsOptions>(0);
        store.update(cx, |s, cx| s.refresh_model_options(cx));
        let late = daemon.hold::<methods::ModelsSelect>();
        store.update(cx, |s, cx| s.select_model("b", cx));
        cx.run_until_parked();
        fresh.store(true, Ordering::SeqCst);
        store.update(cx, |s, cx| s.reconnected(cx));
        cx.run_until_parked();
        late.release();
        late_options.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(
                s.selected_model().map(|m| m.id.as_str()),
                Some("a"),
                "the last session's answer replaced the new one's"
            );
            assert_eq!(
                s.model_options.as_ref().and_then(|o| o.fast_tier),
                Some(true),
                "the last session's options replaced the new one's"
            );
        });
    }

    /// An options answer for a model no longer on screen (picked away from
    /// while the answer was out) is dropped: it never turns off a switch
    /// the model shown keeps.
    #[gpui_kit::test]
    fn a_late_options_answer_for_another_model_changes_nothing(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("a", "Alder"), model("b", "Birch")],
            selected_id: Some("a".into()),
            ..Default::default()
        });
        daemon.returns::<methods::ModelsSelect>(ModelList {
            models: vec![model("a", "Alder"), model("b", "Birch")],
            selected_id: Some("b".into()),
            revision: 1,
            ..Default::default()
        });
        // Alder offers no web search; Birch does.
        daemon.on::<methods::ComposerOptions>(|q| {
            Ok(serde_json::json!({"webSearch": q["modelId"] == "b"}))
        });
        let store = store(&daemon, Arc::default(), cx);
        let alders = daemon.hold::<methods::ComposerOptions>();
        store.update(cx, |s, cx| {
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("plain-chat".into()),
                    folder_id: None,
                }),
                "",
                cx,
            )
        });
        cx.run_until_parked();
        let pick = daemon.hold::<methods::ModelsSelect>();
        store.update(cx, |s, cx| {
            s.select_model("b", cx);
            s.web_search = true;
        });
        cx.run_until_parked();
        alders.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(
                s.web_search,
                "Alder's options turned off Birch's web search"
            )
        });
        pick.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.web_search));
    }

    /// A pick's answer that lands after a newer list for the chat (asked
    /// after the pick, answered with the same pick revision) never puts its
    /// older catalog back: the newer list stays, and the next turn names
    /// what it shows.
    #[gpui_kit::test]
    fn a_late_pick_answer_never_replaces_a_newer_list(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        // The first list, before any pick.
        daemon.once::<methods::ModelsList>(Ok(ModelList {
            models: vec![model("a", "Alder"), model("b", "Birch")],
            selected_id: Some("b".into()),
            ..Default::default()
        }));
        // A refresh asked after the pick, once the pick is made: the server
        // no longer offers Alder.
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("b", "Birch")],
            selected_id: Some("b".into()),
            revision: 1,
            ..Default::default()
        });
        // The pick's own answer, put together before the server dropped it.
        daemon.returns::<methods::ModelsSelect>(ModelList {
            models: vec![model("a", "Alder"), model("b", "Birch")],
            selected_id: Some("a".into()),
            revision: 1,
            ..Default::default()
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("plain-chat".into()),
                    folder_id: None,
                }),
                "",
                cx,
            )
        });
        cx.run_until_parked();
        let held = daemon.hold::<methods::ModelsSelect>();
        store.update(cx, |s, cx| s.select_model("a", cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        held.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            let shown: Vec<&str> = s
                .models
                .as_ref()
                .map(|l| l.models.iter().map(|m| m.id.as_str()).collect())
                .unwrap_or_default();
            assert_eq!(shown, vec!["b"], "the older catalog came back");
            assert_eq!(s.next_model().map(|m| m.id.as_str()), Some("b"));
        });
    }

    /// A pick out while the chat's id moves, and a list for the new id that
    /// answers first with the model before the pick: the pick's own answer
    /// is the chat's, so the agent is shown and is what the next turn names.
    #[gpui_kit::test]
    fn a_pick_out_across_a_remap_is_the_chats_once_it_answers(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let agent = "agent:north:codex:gpt-test";
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("k", "Kestrel")],
            agents: vec![model(agent, "Codex · gpt-test")],
            selected_id: Some("k".into()),
            ..Default::default()
        });
        daemon.returns::<methods::ModelsSelect>(ModelList {
            models: vec![model("k", "Kestrel")],
            agents: vec![model(agent, "Codex · gpt-test")],
            selected_id: Some(agent.into()),
            revision: 1,
            ..Default::default()
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("local-1".into()),
                    folder_id: None,
                }),
                "",
                cx,
            )
        });
        cx.run_until_parked();
        let held = daemon.hold::<methods::ModelsSelect>();
        store.update(cx, |s, cx| s.select_model(agent, cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.rekey_chat("local-1", "chat-9", cx));
        cx.run_until_parked();
        let lists = daemon.calls::<methods::ModelsList>();
        assert_eq!(lists.last().expect("a list")["chatId"], "chat-9");
        held.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.selected_model().map(|m| m.id.as_str()), Some(agent));
            assert_eq!(s.next_model().map(|m| m.id.as_str()), Some(agent));
        });
    }

    /// Chat A's saved-agent offer while chat B's list is still out: B shows
    /// none, and Switch asks nothing for B on A's word.
    #[gpui_kit::test]
    fn a_chats_switch_offer_is_never_shown_in_another(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let agent = "agent:north:codex:gpt-test";
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("k", "Kestrel")],
            selected_id: Some("k".into()),
            chat_agent: Some(agent.into()),
            ..Default::default()
        });
        let store = store(&daemon, Arc::default(), cx);
        let chat = |id: &str| {
            Some(DraftKey {
                chat_id: Some(id.into()),
                folder_id: None,
            })
        };
        store.update(cx, |s, cx| s.switch_draft(chat("chat-a"), "", cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.chat_agent().map(|(id, _)| id), Some(agent.to_string()))
        });
        let held = daemon.hold::<methods::ModelsList>();
        store.update(cx, |s, cx| s.switch_draft(chat("chat-b"), "", cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.chat_agent(), None, "chat A's Switch offered in chat B")
        });
        store.update(cx, |s, cx| s.switch_to_chat_agent(agent, cx));
        cx.run_until_parked();
        assert!(
            daemon.calls::<methods::ModelsSelect>().is_empty(),
            "Switch picked chat A's agent for chat B"
        );
        held.release();
        cx.run_until_parked();
    }

    /// A coding agent picked in a regular chat while its options are out:
    /// the regular model's options never stand for the agent's (no
    /// Regenerate on their word); its own answer restores what it allows.
    #[gpui_kit::test]
    fn an_agent_picked_with_its_options_out_follows_no_other_models_rules(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let agent = "agent:north:codex:gpt-test";
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("k", "Kestrel")],
            selected_id: Some("k".into()),
            agents: vec![coding_agent(agent)],
            ..Default::default()
        });
        daemon.returns::<methods::ModelsSelect>(ModelList {
            models: vec![model("k", "Kestrel")],
            selected_id: Some(agent.into()),
            agents: vec![coding_agent(agent)],
            ..Default::default()
        });
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("plain-chat".into()),
                    folder_id: None,
                }),
                "",
                cx,
            )
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(!s.agent_chat()));
        let held = daemon.hold::<methods::ComposerOptions>();
        store.update(cx, |s, cx| {
            // A comparison prepared with the regular model goes with it: a
            // coding agent answers alone.
            s.toggle_compare_with(model("b", "B"), cx);
            s.select_model(agent, cx);
            assert!(
                s.compare_with.is_empty(),
                "the comparison outlived the agent"
            );
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.selected_model().map(|m| m.id.as_str()), Some(agent));
            assert!(
                s.agent_chat(),
                "the regular model's options stood for the agent's"
            );
        });
        held.release();
        cx.run_until_parked();
        // None is sent beside an agent, whatever is prepared.
        store.update(cx, |s, cx| {
            s.toggle_compare_with(model("b", "B"), cx);
            assert!(s.take_turn(vec![], cx).unwrap().compare_models.is_empty());
        });
    }

    /// Quick Ask keeps no draft but sends ordinary chats: its list is for a
    /// chat that is not temporary, so its coding agents are offered.
    #[gpui_kit::test]
    fn quick_asks_list_is_not_a_temporary_chats(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ModelsList>(ModelList::default());
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.saves_without_draft = true;
            s.refresh_models(cx)
        });
        cx.run_until_parked();
        let lists = daemon.calls::<methods::ModelsList>();
        assert_eq!(lists.last().expect("a list")["temporary"], false);
    }

    /// Right after sign-in the daemon has selected nothing yet and runs the
    /// first turn with the first model offered: the composer names that
    /// model instead of asking to choose one.
    #[gpui_kit::test]
    fn with_nothing_selected_the_first_model_is_the_one_in_use(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("k", "Kestrel"), model("b", "B")],
            selected_id: None,
            ..Default::default()
        });
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.selected_model().map(|m| m.id.as_str()), Some("k"));
        });
        // A selection the list no longer has falls back the same way.
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("b", "B")],
            selected_id: Some("gone".into()),
            ..Default::default()
        });
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.selected_model().map(|m| m.id.as_str()), Some("b"));
        });
    }

    /// A new chat in a folder: the folder's model, the user's pick and the
    /// settings a reasoning pick gives it belong to that draft alone.
    #[gpui_kit::test]
    fn answers_for_a_draft_never_land_on_a_later_choice(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let list = |selected: &str| ModelList {
            models: vec![model("a", "A"), model("b", "B")],
            selected_id: Some(selected.into()),
            ..Default::default()
        };
        daemon.returns::<methods::ModelsList>(list("a"));
        daemon.returns::<methods::ModelsSelect>(list("a"));
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        daemon.returns::<methods::FoldersDraftModel>(
            serde_json::from_value(serde_json::json!({"folderId": "f", "modelIds": ["b"]}))
                .unwrap(),
        );
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        // The folder's model is still being looked up when A is picked.
        let lookup = daemon.hold::<methods::FoldersDraftModel>();
        let folder = DraftKey {
            chat_id: None,
            folder_id: Some("f".into()),
        };
        store.update(cx, |s, cx| {
            s.switch_draft(Some(folder.clone()), "", cx);
            s.select_model("a", cx);
        });
        drop(lookup);
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(
                s.draft_model, None,
                "the folder's model came back over the pick"
            );
            // The model shown, never the folder's.
            assert_eq!(s.turn_options(vec![]).model.as_deref(), Some("a"));
        });
        // A folder model this account is not offered is not sent either.
        store.update(cx, |s, _| s.draft_model = Some("gone".into()));
        store.read_with(cx, |s, _| {
            assert_eq!(s.selected_model().map(|m| m.id.as_str()), Some("a"));
            assert_eq!(s.turn_options(vec![]).model.as_deref(), Some("a"));
        });
        // A reasoning pick answered after another chat opened.
        daemon.returns::<methods::ModelsSetReasoningEffort>(conduit_protocol::ModelOptionsDto {
            model_id: Some("a".into()),
            draft: Some(serde_json::json!({"reasoning_effort": "high"})),
            ..Default::default()
        });
        let pick = daemon.hold::<methods::ModelsSetReasoningEffort>();
        store.update(cx, |s, cx| {
            s.set_reasoning_effort("high", cx);
            s.switch_draft(
                Some(DraftKey {
                    chat_id: Some("c1".into()),
                    folder_id: None,
                }),
                "",
                cx,
            );
        });
        drop(pick);
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(
                s.draft_params.is_null(),
                "the new chat's settings came back"
            );
        });
    }

    /// Chat Settings saved on one folder's new chat are that chat's: another
    /// folder's new chat starts without them, and a temporary switch in the
    /// same folder keeps them.
    #[gpui_kit::test]
    fn a_new_chats_settings_stay_with_its_folder(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let store = store(&daemon, Arc::default(), cx);
        let saved = serde_json::json!({"temperature": 0.3});
        let new_chat = |folder: &str| DraftKey {
            chat_id: None,
            folder_id: Some(folder.into()),
        };
        store.update(cx, |s, cx| {
            s.switch_draft(Some(new_chat("trips")), "", cx);
            s.set_draft_params(saved.clone(), cx);
            s.switch_new_chat(Some("trips".into()), true, "", cx);
        });
        store.read_with(cx, |s, _| {
            assert_eq!(
                s.turn_options(vec![]).chat_params,
                Some(saved.clone()),
                "a temporary switch in the same folder dropped them"
            );
        });
        store.update(cx, |s, cx| {
            s.switch_draft(Some(new_chat("recipes")), "", cx)
        });
        store.read_with(cx, |s, _| {
            let options = s.turn_options(vec![]);
            assert_eq!(options.folder_id.as_deref(), Some("recipes"));
            assert_eq!(
                options.chat_params, None,
                "Trips' settings went with the other folder's first message"
            );
        });
    }

    #[gpui_kit::test]
    fn a_late_first_send_forgets_only_the_settings_it_carried(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let store = store(&daemon, Arc::default(), cx);
        let saved = serde_json::json!({"temperature": 0.4});
        store.update(cx, |s, cx| {
            s.set_draft_params(serde_json::json!({"temperature": 0.3}), cx);
            let sent = s.params_owner();
            // Saved again in the same draft while that send is out.
            s.set_draft_params(saved.clone(), cx);
            s.forget_sent_params(sent.as_ref(), cx);
            assert_eq!(
                s.draft_params, saved,
                "the later save went with the first send"
            );
        });
    }

    #[gpui_kit::test]
    fn a_late_reasoning_reply_keeps_settings_saved_since(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("a", "A")],
            selected_id: Some("a".into()),
            ..Default::default()
        });
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        daemon.returns::<methods::ModelsSetReasoningEffort>(conduit_protocol::ModelOptionsDto {
            model_id: Some("a".into()),
            draft: Some(serde_json::json!({"reasoning_effort": "high"})),
            ..Default::default()
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        let pick = daemon.hold::<methods::ModelsSetReasoningEffort>();
        let saved = serde_json::json!({"temperature": 0.2});
        store.update(cx, |s, cx| {
            s.set_reasoning_effort("high", cx);
            // Chat Settings saved while the pick is on its way.
            s.set_draft_params(saved.clone(), cx);
        });
        drop(pick);
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(
                s.draft_params, saved,
                "the pick's reply put older settings back"
            );
        });
    }

    #[gpui_kit::test]
    fn a_comparison_is_one_messages_and_never_a_temporary_chats(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("a", "A"), model("b", "B")],
            selected_id: Some("a".into()),
            ..Default::default()
        });
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.toggle_compare_with(model("b", "B"), cx);
            let used = s.one_shot();
            let turn = s.take_turn(vec![], cx).unwrap();
            assert_eq!(turn.compare_models, ["a", "b"]);
            // A temporary chat sends one model.
            assert!(
                turn.clone()
                    .into_turn("Hi".into(), None, true)
                    .compare_models
                    .is_empty()
            );
            assert!(s.compare_with.is_empty());
            // Not sent: given back with the rest.
            assert!(s.give_back(used, cx));
            assert_eq!(
                s.compare_with
                    .iter()
                    .map(|m| m.id.as_str())
                    .collect::<Vec<_>>(),
                ["b"]
            );
            // A new draft starts without it.
            s.start_over(cx);
            assert!(s.compare_with.is_empty());
        });
    }

    /// Compare Models takes any number of models: each one chosen answers
    /// beside the one the message goes to, in the order chosen, and one
    /// chosen again no longer does.
    #[gpui_kit::test]
    fn a_comparison_goes_to_every_model_chosen(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![
                model("a", "A"),
                model("b", "B"),
                model("c", "C"),
                model("d", "D"),
            ],
            selected_id: Some("a".into()),
            ..Default::default()
        });
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.toggle_compare_with(model("c", "C"), cx);
            s.toggle_compare_with(model("b", "B"), cx);
            s.toggle_compare_with(model("d", "D"), cx);
            s.toggle_compare_with(model("d", "D"), cx);
            assert_eq!(
                s.take_turn(vec![], cx).unwrap().compare_models,
                ["a", "c", "b"]
            );
        });
    }

    /// The model the message goes to, chosen to compare with as well, is
    /// asked once; with nothing else chosen there is no comparison.
    #[gpui_kit::test]
    fn the_first_model_is_compared_once(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("a", "A"), model("b", "B")],
            selected_id: Some("a".into()),
            ..Default::default()
        });
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.toggle_compare_with(model("a", "A"), cx);
            assert!(s.take_turn(vec![], cx).unwrap().compare_models.is_empty());
            s.toggle_compare_with(model("a", "A"), cx);
            s.toggle_compare_with(model("b", "B"), cx);
            s.remove_compare_with("b", cx);
            assert!(s.take_turn(vec![], cx).unwrap().compare_models.is_empty());
        });
    }

    #[gpui_kit::test]
    fn new_quick_pill_choices_ask_for_the_options_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("a", "A")],
            selected_id: Some("a".into()),
            ..Default::default()
        });
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions::default()));
        let store = store(&daemon, Arc::default(), cx);
        // Before the models are read, nothing is asked: they ask for the
        // options themselves.
        store.update(cx, |s, cx| {
            s.set_prefs(
                ComposerPrefs {
                    quick_pills: vec!["web".into()],
                    ..ComposerPrefs::default()
                },
                cx,
            )
        });
        cx.run_until_parked();
        assert!(daemon.calls::<methods::ComposerOptions>().is_empty());
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        let asked = daemon.calls::<methods::ComposerOptions>().len();
        assert!(asked >= 1);
        // Another setting leaves the options alone; new pills ask again.
        store.update(cx, |s, cx| {
            let prefs = ComposerPrefs {
                send_on_enter: false,
                ..s.prefs.clone()
            };
            s.set_prefs(prefs, cx)
        });
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ComposerOptions>().len(), asked);
        store.update(cx, |s, cx| {
            let prefs = ComposerPrefs {
                quick_pills: vec!["image".into()],
                ..s.prefs.clone()
            };
            s.set_prefs(prefs, cx)
        });
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ComposerOptions>().len(), asked + 1);
    }

    #[gpui_kit::test]
    fn one_message_choices_clear_and_switches_follow_the_options(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ModelsList>(ModelList {
            models: vec![model("a", "A"), model("b", "B")],
            selected_id: Some("a".into()),
            ..Default::default()
        });
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions {
            web_search: true,
            image_generation: false,
            tools: vec![ToolSummary {
                id: "calc".into(),
                name: "Calculator".into(),
                description: None,
                device: false,
            }],
            ..Default::default()
        }));
        daemon.returns::<methods::ModelsSelect>(ModelList {
            models: vec![model("a", "A"), model("b", "B")],
            selected_id: Some("b".into()),
            ..Default::default()
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            assert_eq!(s.selected_model().map(|m| m.id.as_str()), Some("a"));
            s.toggle_web_search(cx);
            s.toggle_image_generation(cx);
            s.toggle_tool("calc", cx);
            s.set_mention(Some(model("b", "B")), cx);
            s.add_knowledge(
                KnowledgeSummary {
                    id: "k".into(),
                    name: "Docs".into(),
                    description: None,
                },
                cx,
            );
            assert_eq!(s.next_model().map(|m| m.id.as_str()), Some("b"));
            let turn = s.take_turn(vec![], cx).unwrap();
            assert_eq!(turn.model.as_deref(), Some("b"));
            assert!(turn.web_search && !turn.image_generation);
            assert_eq!(turn.tool_ids, vec!["calc".to_string()]);
            assert_eq!(turn.knowledge.len(), 1);
            // The `@` model and `#` knowledge were for that message only:
            // the next turn names the model shown.
            let again = s.take_turn(vec![], cx).unwrap();
            assert_eq!(again.model.as_deref(), Some("a"));
            assert!(again.knowledge.is_empty() && again.web_search);
            s.select_model("b", cx);
        });
        cx.run_until_parked();
        // This composer keeps no draft: a temporary chat's pick.
        assert_eq!(
            daemon.calls::<methods::ModelsSelect>(),
            vec![json!({"id": "b", "temporary": true})]
        );
        store.read_with(cx, |s, _| {
            assert_eq!(s.selected_model().map(|m| m.id.as_str()), Some("b"))
        });
    }

    /// A Hermes chat's `/` list is the connection in use now's: another
    /// connection reads its own, and the last one's answer never fills it.
    #[gpui_kit::test]
    fn another_hermes_connection_reads_its_own_commands(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DraftsGet>(Draft::default());
        let n = Arc::new(Mutex::new(0usize));
        let count = n.clone();
        daemon.on::<methods::HermesCatalog>(move |_| {
            let mut n = count.lock().unwrap();
            *n += 1;
            let name = if *n == 1 { "prune-roses" } else { "sow-beans" };
            Ok(json!({"commands": [{"name": name}]}))
        });
        let first = daemon.hold_one::<methods::HermesCatalog>(0);
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.switch_draft(Some(key(Some("local:hermes_s1"))), "", cx)
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.load_prompts(Some("0a1b2c3d:1".into()), cx);
            s.load_prompts(Some("0a1b2c3d:2".into()), cx);
        });
        cx.run_until_parked();
        drop(first);
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesCatalog>().len(), 2);
        store.read_with(cx, |s, _| {
            let commands: Vec<&str> = s
                .prompts
                .iter()
                .flatten()
                .map(|p| p.command.as_str())
                .collect();
            assert_eq!(
                commands,
                vec!["/sow-beans"],
                "the last connection's commands are shown"
            );
        });
    }

    #[gpui_kit::test]
    fn an_old_accounts_answers_never_fill_the_new_ones(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::PromptsList>(
            serde_json::from_value(json!({
                "prompts": [{"command": "/old-account", "title": "A"}]
            }))
            .unwrap(),
        );
        let held = daemon.hold::<methods::PromptsList>();
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.code_interpreter = true;
            s.load_prompts(None, cx);
            s.reset(cx);
        });
        held.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(
                s.prompts.as_ref().is_none_or(|p| p.is_empty()),
                "{:?}",
                s.prompts
            );
            assert!(!s.code_interpreter);
        });
    }

    #[gpui_kit::test]
    fn a_search_is_asked_once_typing_pauses(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::ContextSearch>(ContextSuggestions::default());
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            for q in ["c", "ca", "cat"] {
                s.search_context(q, cx);
            }
        });
        cx.executor().advance_clock(Duration::from_millis(200));
        cx.run_until_parked();
        let calls = daemon.calls::<methods::ContextSearch>();
        assert_eq!(calls.len(), 1, "{calls:?}");
        assert_eq!(calls[0]["query"], "cat");
    }

    #[test]
    fn a_price_is_not_a_skill_and_mentions_go_out_in_utf16() {
        let end = |s: &str| trigger_at(s, s.len());
        assert_eq!(end("$pla"), t(TriggerKind::Skill, 0, "pla"));
        assert_eq!(end("costs $5"), None);
        assert_eq!(end("$"), t(TriggerKind::Skill, 0, ""));
        // `ç` is two bytes and one UTF-16 unit: the core counts units.
        let text = "ça @Riley ok";
        let mentions = mentions_in(text, [(4..10, "U:u-1".to_string(), "Riley".to_string())]);
        assert_eq!(mentions.len(), 1);
        assert_eq!((mentions[0].start, mentions[0].end), (3, 9));
        assert_eq!(mentions[0].id_type, "U");
        let skill = mentions_in(
            "$Plain",
            [(0..6, "S:plain".to_string(), "Plain".to_string())],
        );
        assert_eq!(skill[0].kind, conduit_protocol::MentionKind::Skill);
        // A token id that is not a mention, or a range off the text, is left out.
        assert!(mentions_in("hi", [(0..2, "other".to_string(), "x".to_string())]).is_empty());
        assert!(mentions_in("hi", [(0..9, "U:u".to_string(), "x".to_string())]).is_empty());
        assert_eq!(
            MentionTarget::from_token_id("C:ch-1"),
            Some(MentionTarget::Channel("ch-1".into()))
        );
    }

    fn filter(id: &str) -> ToolSummary {
        ToolSummary {
            id: id.into(),
            name: id.to_uppercase(),
            description: None,
            device: false,
        }
    }

    #[gpui_kit::test]
    fn filters_start_from_the_models_defaults_until_one_is_picked(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.set_options(
                ComposerOptions {
                    filters: vec![filter("tidy"), filter("short")],
                    filter_defaults: vec!["tidy".into()],
                    ..Default::default()
                },
                cx,
            );
            assert_eq!(s.filter_ids.iter().collect::<Vec<_>>(), ["tidy"]);
            // Another model, another default, until the user picks.
            s.set_options(
                ComposerOptions {
                    filters: vec![filter("tidy"), filter("short")],
                    filter_defaults: vec!["short".into()],
                    ..Default::default()
                },
                cx,
            );
            assert_eq!(s.filter_ids.iter().collect::<Vec<_>>(), ["short"]);
            s.toggle_filter("tidy", cx);
            s.set_options(
                ComposerOptions {
                    filters: vec![filter("tidy")],
                    filter_defaults: vec![],
                    ..Default::default()
                },
                cx,
            );
            // Picked ones stay while offered; the rest go.
            assert_eq!(s.filter_ids.iter().collect::<Vec<_>>(), ["tidy"]);
            assert_eq!(
                s.take_turn(vec![], cx).unwrap().filter_ids,
                vec!["tidy".to_string()]
            );
            // The interpreter: on only where offered, off always.
            s.toggle_code_interpreter(cx);
            assert!(!s.code_interpreter);
            s.set_options(
                ComposerOptions {
                    code_interpreter: true,
                    ..Default::default()
                },
                cx,
            );
            s.toggle_code_interpreter(cx);
            assert!(s.code_interpreter);
            // It stays chosen, with why, where it will not run.
            s.set_options(
                ComposerOptions {
                    code_interpreter: false,
                    code_interpreter_block: Some("unsupportedEngine".into()),
                    ..Default::default()
                },
                cx,
            );
            assert!(s.code_interpreter);
            assert_eq!(s.code_interpreter_block(), Some("unsupportedEngine"));
            s.toggle_code_interpreter(cx);
            assert!(!s.code_interpreter);
        });
    }

    fn key(chat: Option<&str>) -> DraftKey {
        DraftKey {
            chat_id: chat.map(String::from),
            folder_id: None,
        }
    }

    #[gpui_kit::test]
    fn a_draft_is_read_for_its_chat_and_kept_when_typing_stops(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DraftsGet>(Draft {
            text: "kept".into(),
            stored: true,
        });
        daemon.returns::<methods::DraftsSave>(Draft::default());
        let store = store(&daemon, Arc::default(), cx);
        let seen: Arc<Mutex<Vec<ComposerEvent>>> = Arc::default();
        let log = seen.clone();
        cx.update(|cx| {
            cx.subscribe(&store, move |_, e: &ComposerEvent, _| {
                log.lock().unwrap().push(e.clone())
            })
            .detach()
        });
        store.update(cx, |s, cx| s.switch_draft(Some(key(Some("a"))), "", cx));
        cx.run_until_parked();
        // Read, then the read ended.
        assert_eq!(
            seen.lock()
                .unwrap()
                .iter()
                .rev()
                .take(2)
                .cloned()
                .collect::<Vec<_>>(),
            vec![
                ComposerEvent::DraftReadEnded,
                ComposerEvent::DraftLoaded {
                    key: key(Some("a")),
                    text: "kept".into()
                },
            ]
        );
        // Typed: kept 400 ms after the last change, once.
        store.update(cx, |s, cx| {
            s.draft_changed("ne", cx);
            s.draft_changed("new", cx);
        });
        cx.executor().advance_clock(Duration::from_millis(500));
        cx.run_until_parked();
        let saves = daemon.calls::<methods::DraftsSave>();
        assert_eq!(saves, vec![json!({"chatId": "a", "text": "new"})]);
        // Another chat: what was typed since is kept for the chat it was
        // typed in, at once.
        store.update(cx, |s, cx| {
            s.draft_changed("newer", cx);
            s.switch_draft(Some(key(None)), "newer", cx);
        });
        let saves = daemon.calls::<methods::DraftsSave>();
        assert_eq!(saves.last(), Some(&json!({"chatId": "a", "text": "newer"})));
        cx.run_until_parked();
        // Sent: its draft goes.
        store.update(cx, |s, cx| s.clear_draft(cx));
        assert_eq!(
            daemon.calls::<methods::DraftsSave>().last(),
            Some(&json!({"text": ""}))
        );
        // A temporary chat keeps none: nothing is read or saved.
        let before = daemon.calls::<methods::DraftsGet>().len();
        store.update(cx, |s, cx| {
            s.switch_draft(None, "", cx);
            s.draft_changed("private", cx);
        });
        cx.executor().advance_clock(Duration::from_millis(500));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::DraftsGet>().len(), before);
    }

    #[gpui_kit::test]
    fn a_refused_upload_is_tried_again_and_an_uncertain_one_waits_for_the_user(
        cx: &mut TestAppContext,
    ) {
        let daemon = FakeDaemon::new();
        let attempts: Arc<Mutex<Vec<u32>>> = Arc::default();
        let outcome = Arc::new(Mutex::new(vec![
            Err(UploadError {
                message: "busy".into(),
                retry: Retry::Retryable,
                wait: Duration::from_secs(5),
                reason: None,
                limit: None,
            }),
            uploaded("f1"),
            Err(UploadError::manual("the server may have it")),
            uploaded("f2"),
        ]));
        let seen = attempts.clone();
        let upload: Uploader = Arc::new(move |req: UploadRequest| {
            seen.lock().unwrap().push(req.attempt);
            let answer = outcome.lock().unwrap().remove(0);
            Box::pin(async move { answer })
        });
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(upload)).with_converter(None));
        models_answered(&daemon, &store, cx);
        let png = Image::from_bytes(ImageFormat::Png, b"\x89PNG".to_vec());
        store.update(cx, |s, cx| s.add_image(&png, cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.attachments[0].state, UploadState::Waiting);
            assert!(s.uploading(), "Send waits while it waits");
        });
        cx.executor().advance_clock(Duration::from_secs(6));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(
                s.attachments[0].state,
                UploadState::Done {
                    file_id: "f1".into()
                }
            )
        });
        assert_eq!(*attempts.lock().unwrap(), vec![1, 2]);
        // The server may hold it already: only Try Again sends it again.
        store.update(cx, |s, cx| s.add_image(&png, cx));
        cx.run_until_parked();
        let id = store.read_with(cx, |s, _| {
            let a = &s.attachments[1];
            assert!(a.can_retry());
            a.local_id
        });
        store.update(cx, |s, cx| s.retry_attachment(id, cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(
                s.attachments[1].state,
                UploadState::Done {
                    file_id: "f2".into()
                }
            )
        });
        assert_eq!(*attempts.lock().unwrap(), vec![1, 2, 1, 1]);
    }

    #[gpui_kit::test]
    fn a_heic_goes_up_as_a_jpeg_and_a_server_file_as_it_is(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        type Sent = Vec<(String, Option<String>, Vec<u8>)>;
        let sent: Arc<Mutex<Sent>> = Arc::default();
        let log = sent.clone();
        let upload: Uploader = Arc::new(move |req: UploadRequest| {
            log.lock().unwrap().push((
                req.name.clone(),
                req.content_type.clone(),
                req.bytes.clone(),
            ));
            Box::pin(async move { uploaded("img") })
        });
        let convert: Converter = Arc::new(|_: &Path| Ok(b"JPEG".to_vec()));
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(upload)).with_converter(Some(convert)));
        models_answered(&daemon, &store, cx);
        let temp = crate::temp_dir_for_test();
        let dir = temp.path().to_path_buf();
        std::fs::create_dir_all(&dir).unwrap();
        let heic = dir.join("Garden.HEIC");
        std::fs::write(&heic, b"heic bytes").unwrap();
        store.update(cx, |s, cx| {
            s.set_options(
                ComposerOptions {
                    image_conversions: vec![".heic".into(), ".bmp".into()],
                    attachment_route: Some(AttachmentRouteDto {
                        destination: "openWebUi".into(),
                        refusal: None,
                        send_refusal: None,
                    }),
                    ..Default::default()
                },
                cx,
            );
            s.add_paths(std::slice::from_ref(&heic), cx);
            assert_eq!(s.attachments[0].name, "Garden.jpg");
            assert_eq!(s.attachments[0].state, UploadState::Converting);
        });
        cx.run_until_parked();
        assert_eq!(
            *sent.lock().unwrap(),
            vec![(
                "Garden.jpg".to_string(),
                Some("image/jpeg".to_string()),
                b"JPEG".to_vec()
            )]
        );
        store.update(cx, |s, cx| {
            s.add_server_file(
                &ServerFile {
                    id: "f9".into(),
                    name: "budget.csv".into(),
                    size: Some(2048),
                    content_type: None,
                    updated_at_ms: None,
                },
                cx,
            );
            // Twice is once.
            s.add_server_file(
                &ServerFile {
                    id: "f9".into(),
                    name: "budget.csv".into(),
                    size: None,
                    content_type: None,
                    updated_at_ms: None,
                },
                cx,
            );
            assert_eq!(s.attachments.len(), 2);
            assert!(s.attachments[1].server_file);
            assert_eq!(
                s.take_turn(vec![], cx).unwrap().file_ids,
                vec!["img".to_string(), "f9".to_string()]
            );
        });
        assert_eq!(
            sent.lock().unwrap().len(),
            1,
            "a server file is not uploaded"
        );
    }

    fn hermes(name: &str, aliases: &[&str]) -> conduit_protocol::HermesCommandDto {
        conduit_protocol::HermesCommandDto {
            name: name.into(),
            description: None,
            skill: false,
            action: None,
            argument_mode: None,
            aliases: aliases.iter().map(|a| a.to_string()).collect(),
        }
    }

    /// A message starting with a Hermes command is that command (by its
    /// name or an alias, any case), with its words trimmed.
    #[test]
    fn a_hermes_command_is_found_by_its_name_or_an_alias() {
        let commands = vec![hermes("bg", &["background"]), hermes("status", &[])];
        let found = |text: &str| {
            hermes_command_in(&commands, text).map(|(c, arg)| (c.name.clone(), arg.to_string()))
        };
        assert_eq!(
            found("/bg  tidy the notes "),
            Some(("bg".into(), "tidy the notes".into()))
        );
        assert_eq!(
            found("/Background list beaches"),
            Some(("bg".into(), "list beaches".into()))
        );
        assert_eq!(found("  /status"), Some(("status".into(), String::new())));
        assert_eq!(
            found("/statusbar"),
            None,
            "a word that only starts like one"
        );
        assert_eq!(found("bg tidy"), None, "no slash");
        assert_eq!(found("/"), None);
        assert_eq!(found("please /bg"), None, "not at the start");
    }

    /// A completion goes in at the gateway's UTF-16 offset.
    #[test]
    fn a_completion_goes_in_at_its_utf16_offset() {
        assert_eq!(replace_from_utf16("/queue li", 7, "list"), "/queue list");
        // "é" is one UTF-16 unit and two bytes; "😀" two units, four bytes.
        assert_eq!(replace_from_utf16("/q é😀 x", 7, "y"), "/q é😀 y");
        assert_eq!(replace_from_utf16("/q", 9, " rm"), "/q rm");
    }

    /// The `/` rows of a Hermes chat keep what the catalog says of them, and
    /// a message is read against them once they are in.
    #[gpui_kit::test]
    fn a_hermes_chats_commands_say_what_the_window_does(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.on::<methods::HermesCatalog>(|_| {
            Ok(json!({"commands": [
                {"name": "btw", "action": "btw", "argumentMode": "text"},
                {"name": "packing-list", "skill": true},
            ]}))
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.switch_draft(Some(key(Some("local:hermes_s1"))), "", cx);
            s.prompts_hermes = true;
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| s.load_prompts(Some("0a1b2c3d:1".into()), cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            let (command, arg) = s.hermes_command("/btw Which day?").expect("a command");
            assert_eq!(command.action.as_deref(), Some("btw"));
            assert_eq!(arg, "Which day?");
            assert!(
                s.hermes_command("/packing-list")
                    .is_some_and(|(c, _)| c.skill)
            );
        });
    }

    /// A Desktop Gateway composer reads the approval mode once; a change
    /// shows at once and goes back if the gateway refuses it.
    #[gpui_kit::test]
    fn the_approval_mode_is_read_once_and_a_refused_change_goes_back(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::HermesApprovalModeGet>(conduit_protocol::HermesApprovalModeDto {
            available: true,
            mode: Some("smart".into()),
        });
        daemon.once::<methods::HermesApprovalModeSet>(Err(RpcError::new(
            conduit_protocol::ErrorCode::InvalidParams,
        )));
        let store = store(&daemon, Arc::default(), cx);
        let hermes = ComposerOptions {
            steer: true,
            hermes_paths: true,
            ..Default::default()
        };
        store.update(cx, |s, cx| {
            s.set_options(hermes.clone(), cx);
            s.set_options(hermes.clone(), cx);
        });
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesApprovalModeGet>().len(), 1);
        let mode = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| {
                s.approval_mode.as_ref().and_then(|m| m.mode.clone())
            })
        };
        assert_eq!(mode(cx).as_deref(), Some("smart"));
        let task = store.update(cx, |s, cx| {
            s.set_approval_mode("off", Some("0a1b2c3d:1".into()), cx)
        });
        assert_eq!(mode(cx).as_deref(), Some("off"), "shown at once");
        cx.run_until_parked();
        assert!(cx.foreground_executor().block_test(task).is_err());
        assert_eq!(
            mode(cx).as_deref(),
            Some("smart"),
            "refused: back as it was"
        );
        assert_eq!(
            daemon.calls::<methods::HermesApprovalModeSet>(),
            vec![json!({"mode": "off", "connection": "0a1b2c3d:1"})]
        );
        // Another model's composer has no approval mode.
        store.update(cx, |s, cx| s.set_options(ComposerOptions::default(), cx));
        assert!(mode(cx).is_none());
    }

    fn hermes_options() -> ComposerOptions {
        ComposerOptions {
            steer: true,
            hermes_paths: true,
            ..Default::default()
        }
    }

    /// A failed read of the approval mode is asked again with the next
    /// options, and a reconnect reads it anew.
    #[gpui_kit::test]
    fn the_approval_mode_is_read_again_after_a_failure_or_a_reconnect(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::HermesApprovalModeGet>(Err(RpcError::new(
            conduit_protocol::ErrorCode::InvalidParams,
        )));
        daemon.returns::<methods::HermesApprovalModeGet>(conduit_protocol::HermesApprovalModeDto {
            available: true,
            mode: Some("manual".into()),
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| s.set_options(hermes_options(), cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.set_options(hermes_options(), cx));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesApprovalModeGet>().len(), 2);
        let mode = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| {
                s.approval_mode.as_ref().and_then(|m| m.mode.clone())
            })
        };
        assert_eq!(mode(cx).as_deref(), Some("manual"));
        store.update(cx, |s, cx| s.reconnected(cx));
        assert!(mode(cx).is_none(), "the last daemon session's mode goes");
        store.update(cx, |s, cx| s.set_options(hermes_options(), cx));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesApprovalModeGet>().len(), 3);
    }

    /// Two changes answered out of order: the latest one shows, and a
    /// refusal goes back to the mode the gateway confirmed.
    #[gpui_kit::test]
    fn only_the_latest_approval_change_shows(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::HermesApprovalModeGet>(conduit_protocol::HermesApprovalModeDto {
            available: true,
            mode: Some("smart".into()),
        });
        daemon.on::<methods::HermesApprovalModeSet>(|params| {
            Ok(json!({"available": true, "mode": params["mode"]}))
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| s.set_options(hermes_options(), cx));
        cx.run_until_parked();
        let first = daemon.hold_one::<methods::HermesApprovalModeSet>(0);
        let off = store.update(cx, |s, cx| s.set_approval_mode("off", None, cx));
        let manual = store.update(cx, |s, cx| s.set_approval_mode("manual", None, cx));
        cx.run_until_parked();
        assert!(cx.foreground_executor().block_test(manual).is_ok());
        drop(first);
        cx.run_until_parked();
        assert!(cx.foreground_executor().block_test(off).is_ok());
        let mode = store.read_with(cx, |s, _| {
            s.approval_mode.as_ref().and_then(|m| m.mode.clone())
        });
        assert_eq!(
            mode.as_deref(),
            Some("manual"),
            "the earlier answer came last"
        );
    }

    /// The later of two changes is refused before the earlier one is
    /// confirmed: the mode shown is the one the gateway kept.
    #[gpui_kit::test]
    fn a_refused_approval_change_shows_an_earlier_one_confirmed_after_it(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::HermesApprovalModeGet>(conduit_protocol::HermesApprovalModeDto {
            available: true,
            mode: Some("smart".into()),
        });
        daemon.on::<methods::HermesApprovalModeSet>(|params| {
            if params["mode"] == "manual" {
                return Err(RpcError::new(conduit_protocol::ErrorCode::InvalidParams));
            }
            Ok(json!({"available": true, "mode": params["mode"]}))
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| s.set_options(hermes_options(), cx));
        cx.run_until_parked();
        let mode = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| {
                s.approval_mode.as_ref().and_then(|m| m.mode.clone())
            })
        };
        let first = daemon.hold_one::<methods::HermesApprovalModeSet>(0);
        let off = store.update(cx, |s, cx| s.set_approval_mode("off", None, cx));
        let manual = store.update(cx, |s, cx| s.set_approval_mode("manual", None, cx));
        cx.run_until_parked();
        assert!(cx.foreground_executor().block_test(manual).is_err());
        assert_eq!(mode(cx).as_deref(), Some("smart"), "the last confirmed");
        drop(first);
        cx.run_until_parked();
        assert!(cx.foreground_executor().block_test(off).is_ok());
        assert_eq!(mode(cx).as_deref(), Some("off"), "the gateway kept Off");
    }

    /// A new Hermes chat's commands are not another chat's while that
    /// chat's own models are still out (the model named is the last chat's).
    #[gpui_kit::test]
    fn hermes_commands_wait_for_the_open_chats_own_models(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.on::<methods::HermesCatalog>(|_| {
            Ok(json!({"commands": [{"name": "new", "action": "newChat"}]}))
        });
        daemon.on::<methods::ModelsList>(|_| {
            Ok(json!({"models": [{"id": "hermes:agent", "name": "Hermes"}],
                      "selectedId": "hermes:agent"}))
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.switch_draft(Some(key(None)), "", cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| s.load_prompts(None, cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.hermes_command("/new ").is_some()));
        let held = daemon.hold::<methods::ModelsList>();
        store.update(cx, |s, cx| {
            s.switch_draft(Some(key(Some("c2"))), "", cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(!s.list_answered(), "c2's own models are still out");
            assert!(s.hermes_command("/new ").is_none());
        });
        drop(held);
    }

    /// While a change of the mode is out, the menu's read waits: its answer
    /// could be of before the change and come after the change's own.
    #[gpui_kit::test]
    fn the_approval_mode_is_not_read_while_a_change_is_out(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::HermesApprovalModeGet>(conduit_protocol::HermesApprovalModeDto {
            available: true,
            mode: Some("smart".into()),
        });
        daemon.on::<methods::HermesApprovalModeSet>(|params| {
            Ok(json!({"available": true, "mode": params["mode"]}))
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| s.set_options(hermes_options(), cx));
        cx.run_until_parked();
        let held = daemon.hold::<methods::HermesApprovalModeSet>();
        let off = store.update(cx, |s, cx| s.set_approval_mode("off", None, cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.refresh_approval_mode(cx));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesApprovalModeGet>().len(), 1);
        drop(held);
        cx.run_until_parked();
        assert!(cx.foreground_executor().block_test(off).is_ok());
        let mode = store.read_with(cx, |s, _| {
            s.approval_mode.as_ref().and_then(|m| m.mode.clone())
        });
        assert_eq!(mode.as_deref(), Some("off"));
        // Answered: the menu reads again.
        store.update(cx, |s, cx| s.refresh_approval_mode(cx));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesApprovalModeGet>().len(), 2);
    }

    /// A catalog asked of the connection in use before a switch is not the
    /// new one's, whenever it answers: the commands are read anew.
    #[gpui_kit::test]
    fn a_catalog_answered_after_a_connection_switch_is_dropped(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.on::<methods::HermesCatalog>(|_| {
            Ok(json!({"commands": [{"name": "new", "action": "newChat"}]}))
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.switch_draft(Some(key(Some("local:hermes_s1"))), "", cx);
            s.set_options(hermes_options(), cx);
        });
        cx.run_until_parked();
        let held = daemon.hold::<methods::HermesCatalog>();
        store.update(cx, |s, cx| s.load_prompts(Some("gateway".into()), cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.hermes_connection_changed(cx));
        drop(held);
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.hermes_command("/new ").is_none(), "the last gateway's");
        });
        // Asked again, even of a connection by the same name.
        store.update(cx, |s, cx| s.load_prompts(Some("gateway".into()), cx));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesCatalog>().len(), 2);
        store.read_with(cx, |s, _| assert!(s.hermes_command("/new ").is_some()));
    }

    /// A Hermes chat's commands are no other chat's, and its completions
    /// are asked again in another chat.
    #[gpui_kit::test]
    fn hermes_commands_and_completions_belong_to_their_chat(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DraftsGet>(Draft::default());
        daemon.on::<methods::HermesCatalog>(|_| {
            Ok(json!({"commands": [{"name": "new", "action": "newChat"}]}))
        });
        daemon.on::<methods::HermesCompletePath>(|params| {
            Ok(json!({"items": [{"text": format!("@file:{}", params["chatId"].as_str().unwrap_or("")), "display": "x"}]}))
        });
        let store = store(&daemon, Arc::default(), cx);
        store.update(cx, |s, cx| {
            s.switch_draft(Some(key(Some("local:hermes_s1"))), "", cx);
            s.set_options(hermes_options(), cx);
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| s.load_prompts(None, cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.search_hermes_paths("@", cx));
        cx.executor().advance_clock(Duration::from_millis(200));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.hermes_command("/new ").is_some());
            assert_eq!(s.hermes_paths("@")[0].text, "@file:local:hermes_s1");
        });
        store.update(cx, |s, cx| s.switch_draft(Some(key(Some("c2"))), "", cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.hermes_command("/new ").is_none(), "not a Hermes chat");
            assert!(s.hermes_paths("@").is_empty());
        });
        store.update(cx, |s, cx| {
            s.switch_draft(Some(key(Some("local:hermes_s2"))), "", cx);
            s.search_hermes_paths("@", cx);
        });
        cx.executor().advance_clock(Duration::from_millis(200));
        cx.run_until_parked();
        assert_eq!(daemon.calls::<methods::HermesCompletePath>().len(), 2);
        store.read_with(cx, |s, _| {
            assert_eq!(s.hermes_paths("@")[0].text, "@file:local:hermes_s2");
        });
    }

    // ── A Hermes chat's files go to its gateway ─────────────────────────

    /// Records where each file was sent, and answers as the daemon would:
    /// a held id from `/hermes-files`, a file id from `/upload`.
    fn routed_uploader(asked: Arc<Mutex<Vec<(String, UploadTo)>>>) -> Uploader {
        Arc::new(move |req: UploadRequest| {
            asked.lock().unwrap().push((req.name.clone(), req.to));
            if let Some(target) = req.direct.clone() {
                DIRECT_TARGETS.with(|t| t.lock().unwrap().push(target));
            }
            let id = match req.to {
                UploadTo::HermesGateway => format!("hermes-local:held-{}", req.name),
                UploadTo::OpenWebUi => format!("owui-{}", req.name),
                UploadTo::Device => format!("direct-local:held-{}", req.name),
            };
            Box::pin(async move { uploaded(&id) })
        })
    }

    thread_local! {
        /// Where each file held on this computer was held for, on this test's
        /// thread ([`routed_uploader`]).
        static DIRECT_TARGETS: Arc<Mutex<Vec<DirectTarget>>> = Arc::default();
    }

    /// The targets of the files `store`'s uploader holds on this computer
    /// from now.
    fn direct_targets(_store: &Entity<ComposerStore>) -> Arc<Mutex<Vec<DirectTarget>>> {
        DIRECT_TARGETS.with(|t| {
            t.lock().unwrap().clear();
            t.clone()
        })
    }

    fn sent_to(asked: &Mutex<Vec<(String, UploadTo)>>, to: UploadTo) -> Vec<String> {
        asked
            .lock()
            .unwrap()
            .iter()
            .filter(|(_, t)| *t == to)
            .map(|(n, _)| n.clone())
            .collect()
    }

    /// `composer.options` saying whether the Hermes connection takes files,
    /// with the core's verdicts ([`core_verdicts`]).
    fn hermes_files_options(daemon: &FakeDaemon, takes: bool) {
        core_verdicts(daemon, takes);
    }

    fn hermes_chat(
        daemon: &FakeDaemon,
        asked: Arc<Mutex<Vec<(String, UploadTo)>>>,
        cx: &mut TestAppContext,
    ) -> Entity<ComposerStore> {
        models_by_chat(daemon, &[("local:hermes_tides", &["hermes:agent:default"])]);
        let rpc = daemon.rpc();
        let store =
            cx.new(|_| ComposerStore::new(rpc, Some(routed_uploader(asked))).with_converter(None));
        store.update(cx, |s, cx| {
            s.follow_chat(Some("local:hermes_tides".into()), cx);
            s.refresh_models(cx);
        });
        store
    }

    /// Every way a file reaches a Hermes chat (the + panel and a drop, Open
    /// With, a pasted image, a long paste) sends it to the gateway, which
    /// takes files: none to Open WebUI, no refusal, and the message names
    /// what the gateway holds.
    #[gpui_kit::test]
    fn a_hermes_chat_sends_its_files_to_its_gateway(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        hermes_files_options(&daemon, true);
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let store = hermes_chat(&daemon, asked.clone(), cx);
        let seen = events(&store, cx);
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Gateway));
        let tides = a_file("Tide table.txt");
        let chart = a_file("Harbour chart.txt");
        let png = Image::from_bytes(ImageFormat::Png, b"\x89PNG\r\n\x1a\nxxxx".to_vec());
        let long = "Buoy 7 reads calm. ".repeat(200);
        store.update(cx, |s, cx| {
            s.add_paths(&[tides.clone(), chart.clone()], cx);
            s.add_checked_files(&[(tides.clone(), 17)], cx);
            s.add_image(&png, cx);
            assert!(s.paste_to_hermes(&long, ("", &long), false, "Pasted text.txt".into(), cx));
        });
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
        let mut gateway = sent_to(&asked, UploadTo::HermesGateway);
        gateway.sort();
        assert_eq!(
            gateway,
            [
                "Harbour chart.txt",
                "Pasted image.png",
                "Pasted text.txt",
                "Tide table.txt",
                "Tide table.txt"
            ]
        );
        assert_eq!(refused(&seen), 0);
        store.update(cx, |s, cx| {
            let paste = s.attachments.iter().find(|a| a.name == "Pasted text.txt");
            assert_eq!(paste.map(|a| a.size), Some(long.len() as u64));
            let turn = s.take_turn(vec![], cx).unwrap();
            assert_eq!(turn.file_ids.len(), 5);
            assert!(
                turn.file_ids
                    .iter()
                    .all(|id| id.starts_with("hermes-local:held-"))
            );
        });
    }

    /// Until the chat's options say whether its gateway takes files, a file
    /// is read and held: neither refused nor sent anywhere. Then it goes to
    /// the gateway.
    #[gpui_kit::test]
    fn a_hermes_chats_files_wait_for_its_gateways_answer(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        hermes_files_options(&daemon, true);
        let held = daemon.hold::<methods::ComposerOptions>();
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let store = hermes_chat(&daemon, asked.clone(), cx);
        let seen = events(&store, cx);
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Unknown));
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        assert!(asked.lock().unwrap().is_empty());
        store.read_with(cx, |s, _| {
            assert_eq!(s.attachments.len(), 1);
            assert!(s.uploading(), "Send waits for it");
        });
        drop(held);
        cx.run_until_parked();
        assert_eq!(
            *asked.lock().unwrap(),
            [("Tide table.txt".to_string(), UploadTo::HermesGateway)]
        );
        assert_eq!(refused(&seen), 0);
    }

    /// An older gateway, or a connection that takes no files, keeps the
    /// refusal and its notice.
    #[gpui_kit::test]
    fn a_gateway_that_takes_no_files_keeps_the_refusal(cx: &mut TestAppContext) {
        {
            let daemon = FakeDaemon::new();
            hermes_files_options(&daemon, false);
            let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
            let store = hermes_chat(&daemon, asked.clone(), cx);
            let seen = events(&store, cx);
            cx.run_until_parked();
            store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Hermes));
            let tides = a_file("Tide table.txt");
            let long = "Buoy 7 reads calm. ".repeat(200);
            store.update(cx, |s, cx| {
                s.add_paths(std::slice::from_ref(&tides), cx);
                assert!(
                    !s.paste_to_hermes(&long, ("", &long), false, "Pasted text.txt".into(), cx),
                    "a paste stays text"
                );
            });
            cx.run_until_parked();
            assert!(asked.lock().unwrap().is_empty());
            assert_eq!(refused(&seen), 1);
            store.read_with(cx, |s, _| assert!(s.attachments.is_empty()));
        }
    }

    /// A file sent to the gateway for an `@` Hermes agent goes with a
    /// message to Hermes only. Once the message goes elsewhere it is left
    /// out (Try Again does not send it to Open WebUI either), and with the
    /// agent chosen again Try Again holds it at the gateway again.
    #[gpui_kit::test]
    fn a_file_taken_for_the_gateway_never_goes_to_open_webui(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        models_by_chat(&daemon, &[("", &["kestrel", "hermes:agent:default"])]);
        hermes_files_options(&daemon, true);
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(routed_uploader(asked.clone()))));
        let seen = events(&store, cx);
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        let agent = store.read_with(cx, |s, _| {
            s.models
                .as_ref()
                .unwrap()
                .models
                .iter()
                .find(|m| m.id == "hermes:agent:default")
                .cloned()
        });
        store.update(cx, |s, cx| s.set_mention(agent.clone(), cx));
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway), ["Tide table.txt"]);

        store.update(cx, |s, cx| s.set_mention(None, cx));
        cx.run_until_parked();
        let id = store.read_with(cx, |s, _| {
            assert!(s.attachments[0].can_retry());
            s.attachments[0].local_id
        });
        assert!(
            seen.lock()
                .unwrap()
                .contains(&ComposerEvent::LeftOutForAnotherModel {
                    id: 1,
                    name: "Tide table.txt".into()
                })
        );
        store.update(cx, |s, cx| s.retry_attachment(id, cx));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
        store.read_with(cx, |s, _| {
            assert!(s.file_ids().is_empty(), "a message to kestrel names none");
            assert!(s.attachments[0].can_retry());
        });

        store.update(cx, |s, cx| {
            s.set_mention(agent.clone(), cx);
            s.retry_attachment(id, cx);
        });
        cx.run_until_parked();
        assert_eq!(
            sent_to(&asked, UploadTo::HermesGateway),
            ["Tide table.txt", "Tide table.txt"]
        );
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
        store.read_with(cx, |s, _| {
            assert_eq!(s.file_ids(), ["hermes-local:held-Tide table.txt"]);
        });
    }

    /// The daemon holds a Hermes chat's files in memory: after a reconnect
    /// (perhaps a new daemon) or on another Hermes connection, a file it held
    /// is held again from the bytes kept here, without a Try Again, once
    /// the chat's options say the gateway takes files.
    #[gpui_kit::test]
    fn gateway_files_are_held_again_after_a_reconnect(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        hermes_files_options(&daemon, true);
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let store = hermes_chat(&daemon, asked.clone(), cx);
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway).len(), 1);

        let held = daemon.hold::<methods::ComposerOptions>();
        store.update(cx, |s, cx| s.reconnected(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.uploading(), "Send waits for the file to be held again");
            assert!(s.file_ids().is_empty());
        });
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway).len(), 1);
        drop(held);
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway).len(), 2);

        store.update(cx, |s, cx| s.hermes_connection_changed(cx));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway).len(), 3);
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
        store.read_with(cx, |s, _| {
            assert!(!s.uploading());
            assert_eq!(s.file_ids(), ["hermes-local:held-Tide table.txt"]);
        });
    }

    /// An Open WebUI chat whose message goes to an `@` Hermes agent, on a
    /// gateway that takes files, with a store whose uploads `upload` answers.
    fn mentioned_agent(
        daemon: &FakeDaemon,
        upload: Uploader,
        converter: Option<Converter>,
        cx: &mut TestAppContext,
    ) -> (Entity<ComposerStore>, Option<ModelSummary>) {
        models_by_chat(daemon, &[("", &["kestrel", "hermes:agent:default"])]);
        daemon.on::<methods::ComposerOptions>(verdicts_with(ComposerOptions {
            hermes_files: Some(true),
            image_conversions: vec![".heic".into()],
            ..ComposerOptions::default()
        }));
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(upload)).with_converter(converter));
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        let agent = store.read_with(cx, |s, _| {
            s.models
                .as_ref()
                .unwrap()
                .models
                .iter()
                .find(|m| m.id == "hermes:agent:default")
                .cloned()
        });
        store.update(cx, |s, cx| s.set_mention(agent.clone(), cx));
        (store, agent)
    }

    /// A gateway upload's hold key and try ([`UploadRequest::hold`]).
    type HoldTry = (String, u32);

    /// Uploads waiting for the test to answer them.
    type Gates =
        Arc<Mutex<Vec<futures::channel::oneshot::Sender<Result<UploadedFile, UploadError>>>>>;

    /// Answers each upload only once the test lets it, recording where each
    /// was sent.
    fn gated_uploader(asked: Arc<Mutex<Vec<(String, UploadTo)>>>, gates: Gates) -> Uploader {
        Arc::new(move |req: UploadRequest| {
            asked.lock().unwrap().push((req.name.clone(), req.to));
            if let Some(target) = req.direct.clone() {
                DIRECT_TARGETS.with(|t| t.lock().unwrap().push(target));
            }
            let (tx, rx) = futures::channel::oneshot::channel();
            gates.lock().unwrap().push(tx);
            Box::pin(async move {
                rx.await
                    .unwrap_or_else(|_| Err(UploadError::manual("dropped")))
            })
        })
    }

    /// A file accepted for the gateway goes there or nowhere, whichever step
    /// it is at when the `@` agent is removed: still being read, or being
    /// turned into a JPEG.
    #[gpui_kit::test]
    fn a_file_accepted_for_the_gateway_is_not_uploaded_once_the_read_ends(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let convert: Converter = Arc::new(|_| Ok(b"\xff\xd8\xffjpeg".to_vec()));
        let (store, agent) =
            mentioned_agent(&daemon, routed_uploader(asked.clone()), Some(convert), cx);
        let tides = a_file("Tide table.txt");
        let photo = a_file("Harbour.heic");
        store.update(cx, |s, cx| {
            s.add_paths(&[tides.clone(), photo.clone()], cx);
            assert!(matches!(s.attachments[1].state, UploadState::Converting));
            // Before either read ends.
            s.set_mention(None, cx);
        });
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
        assert_eq!(
            sent_to(&asked, UploadTo::HermesGateway),
            Vec::<String>::new()
        );
        store.update(cx, |s, cx| {
            assert!(s.attachments.iter().all(Attachment::can_retry));
            assert!(s.file_ids().is_empty());
            let ids: Vec<_> = s.attachments.iter().map(|a| a.local_id).collect();
            for id in &ids {
                s.retry_attachment(*id, cx);
            }
        });
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
        store.update(cx, |s, cx| {
            s.set_mention(agent.clone(), cx);
            let ids: Vec<_> = s.attachments.iter().map(|a| a.local_id).collect();
            for id in &ids {
                s.retry_attachment(*id, cx);
            }
        });
        cx.run_until_parked();
        let mut gateway = sent_to(&asked, UploadTo::HermesGateway);
        gateway.sort();
        assert_eq!(gateway, ["Harbour.jpg", "Tide table.txt"]);
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
    }

    /// A gateway upload that ends after the `@` agent was removed is left
    /// out with Try Again, not sent with the next message.
    #[gpui_kit::test]
    fn a_gateway_upload_ending_after_the_agent_left_is_not_sent(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let gates: Arc<Mutex<Vec<_>>> = Arc::default();
        let (store, _) = mentioned_agent(
            &daemon,
            gated_uploader(asked.clone(), gates.clone()),
            None,
            cx,
        );
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway), ["Tide table.txt"]);
        store.update(cx, |s, cx| s.set_mention(None, cx));
        let gate = gates.lock().unwrap().remove(0);
        let _ = gate.send(uploaded("hermes-local:held-late"));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.attachments[0].can_retry());
            assert!(s.file_ids().is_empty(), "Send names no held file");
        });
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
    }

    /// A gateway upload waiting to be tried again when the `@` agent is
    /// removed is not tried again at Open WebUI.
    #[gpui_kit::test]
    fn a_gateway_upload_waiting_to_retry_does_not_go_to_open_webui(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let log = asked.clone();
        let upload: Uploader = Arc::new(move |req: UploadRequest| {
            log.lock().unwrap().push((req.name.clone(), req.to));
            Box::pin(async move {
                Err(UploadError {
                    message: "no connection".into(),
                    retry: Retry::Offline,
                    wait: Duration::from_secs(5),
                    reason: None,
                    limit: None,
                })
            })
        });
        let (store, _) = mentioned_agent(&daemon, upload, None, cx);
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.attachments[0].state, UploadState::Waiting)
        });
        store.update(cx, |s, cx| s.set_mention(None, cx));
        cx.executor().advance_clock(Duration::from_secs(6));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway), ["Tide table.txt"]);
        store.read_with(cx, |s, _| assert!(s.attachments[0].can_retry()));
    }

    /// A file held for the gateway while a pick of another model is still
    /// out: Send waits until the pick says where the message goes, rather
    /// than name the new model with a held file.
    #[gpui_kit::test]
    fn send_waits_for_a_pick_with_a_held_file(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        hermes_files_options(&daemon, true);
        daemon.returns::<methods::DraftsGet>(Draft::default());
        let models = vec![
            model("kestrel", "Kestrel"),
            model("hermes:agent:default", "Hermes"),
        ];
        daemon.returns::<methods::ModelsList>(ModelList {
            models: models.clone(),
            selected_id: Some("hermes:agent:default".into()),
            revision: 1,
            ..Default::default()
        });
        daemon.returns::<methods::ModelsSelect>(ModelList {
            models,
            selected_id: Some("kestrel".into()),
            revision: 2,
            ..Default::default()
        });
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let rpc = daemon.rpc();
        let store = cx.new(|_| {
            ComposerStore::new(rpc, Some(routed_uploader(asked.clone()))).with_converter(None)
        });
        store.update(cx, |s, cx| {
            s.switch_draft(Some(key(None)), "", cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway), ["Tide table.txt"]);
        let pick = daemon.hold::<methods::ModelsSelect>();
        store.update(cx, |s, cx| s.select_model("kestrel", cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.uploading(), "Send waits for the pick"));
        drop(pick);
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(!s.uploading());
            assert!(s.file_ids().is_empty(), "the message to kestrel names none");
        });
    }

    /// A retry scheduled by a gateway upload that failed before the
    /// connection changed does not start the next connection's retry early.
    #[gpui_kit::test]
    fn a_retry_from_before_a_connection_change_waits_its_own_turn(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        hermes_files_options(&daemon, true);
        models_by_chat(
            &daemon,
            &[("local:hermes_tides", &["hermes:agent:default"])],
        );
        let tries = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let count = tries.clone();
        let upload: Uploader = Arc::new(move |_: UploadRequest| {
            count.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Box::pin(async move {
                Err(UploadError {
                    message: "no connection".into(),
                    retry: Retry::Offline,
                    wait: Duration::from_secs(10),
                    reason: None,
                    limit: None,
                })
            })
        });
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(upload)).with_converter(None));
        store.update(cx, |s, cx| {
            s.follow_chat(Some("local:hermes_tides".into()), cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        let tried = || tries.load(std::sync::atomic::Ordering::SeqCst);
        assert_eq!(tried(), 1);
        cx.executor().advance_clock(Duration::from_secs(5));
        store.update(cx, |s, cx| s.hermes_connection_changed(cx));
        cx.run_until_parked();
        assert_eq!(tried(), 2, "held again for the new connection");
        // The first connection's retry comes due: the second's has not.
        cx.executor().advance_clock(Duration::from_secs(5));
        cx.run_until_parked();
        assert_eq!(tried(), 2);
        cx.executor().advance_clock(Duration::from_secs(5));
        cx.run_until_parked();
        assert_eq!(tried(), 3);
    }

    /// A file accepted for a Hermes chat's gateway, parked with that chat's
    /// draft while an Open WebUI chat is shown, is not uploaded there: not
    /// when its read ends meanwhile, nor when the draft comes back into it.
    #[gpui_kit::test]
    fn a_parked_gateway_file_is_not_uploaded_to_open_webui(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        hermes_files_options(&daemon, true);
        models_by_chat(
            &daemon,
            &[
                ("local:hermes_tides", &["hermes:agent:default"]),
                ("c2", &["kestrel"]),
            ],
        );
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let rpc = daemon.rpc();
        let store = cx.new(|_| {
            ComposerStore::new(rpc, Some(routed_uploader(asked.clone()))).with_converter(None)
        });
        store.update(cx, |s, cx| {
            s.follow_chat(Some("local:hermes_tides".into()), cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        let parked = store.update(cx, |s, cx| {
            s.add_paths(std::slice::from_ref(&tides), cx);
            let parked = s.take_draft(cx);
            s.follow_chat(Some("c2".into()), cx);
            s.refresh_models(cx);
            parked
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Take));
        assert!(asked.lock().unwrap().is_empty());
        store.update(cx, |s, cx| assert!(s.put_draft(parked, cx)));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
        store.read_with(cx, |s, _| {
            assert!(s.file_ids().is_empty());
            assert!(s.attachments[0].can_retry());
        });
    }

    /// A gateway upload still running when another Hermes connection comes
    /// into use names a file the next connection never held: its answer is
    /// dropped, and the file is held again.
    #[gpui_kit::test]
    fn a_gateway_upload_running_across_a_connection_change_is_held_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        hermes_files_options(&daemon, true);
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let gates: Arc<Mutex<Vec<_>>> = Arc::default();
        models_by_chat(
            &daemon,
            &[("local:hermes_tides", &["hermes:agent:default"])],
        );
        let rpc = daemon.rpc();
        let upload = gated_uploader(asked.clone(), gates.clone());
        let store = cx.new(|_| ComposerStore::new(rpc, Some(upload)).with_converter(None));
        store.update(cx, |s, cx| {
            s.follow_chat(Some("local:hermes_tides".into()), cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.hermes_connection_changed(cx));
        cx.run_until_parked();
        let first = gates.lock().unwrap().remove(0);
        let _ = first.send(uploaded("hermes-local:held-old"));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(
                !s.file_ids().contains(&"hermes-local:held-old".to_string()),
                "the last connection's id is not sent"
            );
        });
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway).len(), 2);
        let second = gates.lock().unwrap().remove(0);
        let _ = second.send(uploaded("hermes-local:held-new"));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.file_ids(), ["hermes-local:held-new"]);
        });
    }

    /// Another model's options do not wait for the gateway, so they may
    /// say "no files" before it has answered: an `@` Hermes agent asks again,
    /// and a file waits for that answer instead of being refused.
    #[gpui_kit::test]
    fn an_agent_mentioned_asks_again_whether_its_gateway_takes_files(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        models_by_chat(&daemon, &[("", &["kestrel", "hermes:agent:default"])]);
        hermes_files_options(&daemon, true);
        daemon.once::<methods::ComposerOptions>(Ok(ComposerOptions::default()));
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(routed_uploader(asked.clone()))));
        let seen = events(&store, cx);
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert_ne!(s.options.hermes_files, Some(true)));
        let agent = store.read_with(cx, |s, _| {
            s.models
                .as_ref()
                .unwrap()
                .models
                .iter()
                .find(|m| m.id == "hermes:agent:default")
                .cloned()
        });
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| {
            s.set_mention(agent, cx);
            assert_eq!(s.files(), Files::Unknown);
            s.add_paths(std::slice::from_ref(&tides), cx);
        });
        cx.run_until_parked();
        assert_eq!(refused(&seen), 0);
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway), ["Tide table.txt"]);
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
    }

    /// `composer.options` saying the gateway takes files only for `agent`
    /// (the daemon waits for the gateway for a Hermes model alone).
    fn hermes_files_for_agent(daemon: &FakeDaemon, agent: &'static str) {
        daemon.on::<methods::ComposerOptions>(move |params| {
            let takes = params.get("modelId").and_then(|m| m.as_str()) == Some(agent);
            Ok(serde_json::to_value(ComposerOptions {
                hermes_files: Some(takes),
                ..ComposerOptions::default()
            })
            .unwrap())
        });
    }

    fn agent_of(store: &Entity<ComposerStore>, cx: &mut TestAppContext) -> Option<ModelSummary> {
        store.read_with(cx, |s, _| {
            s.models
                .as_ref()
                .unwrap()
                .models
                .iter()
                .find(|m| m.id == "hermes:agent:default")
                .cloned()
        })
    }

    /// An `@` Hermes agent is asked about by its own model, whose options
    /// wait for the gateway: another model's answer, which does not wait,
    /// never decides it.
    #[gpui_kit::test]
    fn an_agent_mentioned_is_asked_about_by_its_own_model(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        models_by_chat(&daemon, &[("", &["kestrel", "hermes:agent:default"])]);
        hermes_files_for_agent(&daemon, "hermes:agent:default");
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(routed_uploader(asked.clone()))));
        let seen = events(&store, cx);
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        let agent = agent_of(&store, cx);
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| {
            s.set_mention(agent, cx);
            s.add_paths(std::slice::from_ref(&tides), cx);
        });
        cx.run_until_parked();
        assert_eq!(refused(&seen), 0);
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway), ["Tide table.txt"]);
    }

    /// Another Hermes connection is asked anew: what the last one said
    /// (it took no files) does not decide for this one (it does).
    #[gpui_kit::test]
    fn another_connection_is_asked_whether_it_takes_files(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let takes = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let flag = takes.clone();
        daemon.on::<methods::ComposerOptions>(move |_| {
            Ok(serde_json::to_value(ComposerOptions {
                hermes_files: Some(flag.load(std::sync::atomic::Ordering::SeqCst)),
                ..ComposerOptions::default()
            })
            .unwrap())
        });
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let store = hermes_chat(&daemon, asked.clone(), cx);
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Hermes));
        takes.store(true, std::sync::atomic::Ordering::SeqCst);
        store.update(cx, |s, cx| s.hermes_connection_changed(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Gateway));
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway), ["Tide table.txt"]);
    }

    /// A failed read of whether the gateway takes files says nothing: a
    /// file waits, no "takes no files" notice is shown, and it is asked
    /// again until it answers.
    #[gpui_kit::test]
    fn a_failed_read_holds_files_and_asks_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let failing = Arc::new(std::sync::atomic::AtomicBool::new(true));
        let flag = failing.clone();
        daemon.on::<methods::ComposerOptions>(move |_| {
            if flag.load(std::sync::atomic::Ordering::SeqCst) {
                return Err(conduit_daemon::protocol::error(codes::DISCONNECTED, "gone"));
            }
            Ok(serde_json::to_value(ComposerOptions {
                hermes_files: Some(true),
                ..ComposerOptions::default()
            })
            .unwrap())
        });
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let store = hermes_chat(&daemon, asked.clone(), cx);
        let seen = events(&store, cx);
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| {
            assert_eq!(s.files(), Files::Unknown);
            s.add_paths(std::slice::from_ref(&tides), cx);
        });
        cx.run_until_parked();
        assert_eq!(refused(&seen), 0);
        assert!(asked.lock().unwrap().is_empty());
        store.read_with(cx, |s, _| assert!(s.uploading(), "Send waits for it"));
        failing.store(false, std::sync::atomic::Ordering::SeqCst);
        cx.executor().advance_clock(Duration::from_secs(30));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway), ["Tide table.txt"]);
        assert_eq!(refused(&seen), 0);
    }

    /// A file added after an `@` Hermes agent was chosen, while the gateway
    /// is still being asked, is the gateway's: with the agent removed it is
    /// left out, not uploaded to Open WebUI.
    #[gpui_kit::test]
    fn a_file_added_for_an_agent_still_asked_about_never_goes_to_open_webui(
        cx: &mut TestAppContext,
    ) {
        let daemon = FakeDaemon::new();
        models_by_chat(&daemon, &[("", &["kestrel", "hermes:agent:default"])]);
        hermes_files_options(&daemon, true);
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(routed_uploader(asked.clone()))));
        let held = daemon.hold::<methods::ComposerOptions>();
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        let agent = agent_of(&store, cx);
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| {
            s.set_mention(agent, cx);
            assert_eq!(s.files(), Files::Unknown);
            s.add_paths(std::slice::from_ref(&tides), cx);
        });
        cx.run_until_parked();
        store.update(cx, |s, cx| s.set_mention(None, cx));
        cx.run_until_parked();
        drop(held);
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
        store.read_with(cx, |s, _| {
            assert!(s.file_ids().is_empty());
            assert!(s.attachments[0].can_retry());
        });
    }

    /// A gateway file done while its draft was away is held again when the
    /// draft comes back after a reconnect: the daemon may no longer hold it.
    #[gpui_kit::test]
    fn a_gateway_file_back_from_a_parked_draft_is_held_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        hermes_files_options(&daemon, true);
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let store = hermes_chat(&daemon, asked.clone(), cx);
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway).len(), 1);
        let parked = store.update(cx, |s, cx| s.take_draft(cx));
        store.update(cx, |s, cx| s.reconnected(cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| assert!(s.put_draft(parked, cx)));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway).len(), 2);
        store.read_with(cx, |s, _| assert_eq!(s.file_ids().len(), 1));
    }

    /// A gateway file held again after a reconnect goes under the same hold
    /// key with a later try, so the daemon keeps only the newest copy.
    #[gpui_kit::test]
    fn holding_a_gateway_file_again_lets_the_old_copy_go(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        hermes_files_options(&daemon, true);
        models_by_chat(
            &daemon,
            &[("local:hermes_tides", &["hermes:agent:default"])],
        );
        let replaced: Arc<Mutex<Vec<Option<HoldTry>>>> = Arc::default();
        let log = replaced.clone();
        let count = Arc::new(std::sync::atomic::AtomicU32::new(0));
        let upload: Uploader = Arc::new(move |req: UploadRequest| {
            log.lock().unwrap().push(req.hold.clone());
            let n = count.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Box::pin(async move { uploaded(&format!("hermes-local:held-{n}")) })
        });
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(upload)).with_converter(None));
        store.update(cx, |s, cx| {
            s.follow_chat(Some("local:hermes_tides".into()), cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.reconnected(cx));
        cx.run_until_parked();
        let tries = replaced.lock().unwrap().clone();
        let (first, second) = (tries[0].clone().unwrap(), tries[1].clone().unwrap());
        assert_eq!(first.0, second.0, "one key for the file");
        assert_eq!((first.1, second.1), (1, 2));
    }

    /// A gateway file held again whose first replacement fails still names
    /// the copy it replaces when it is tried again: the daemon is left
    /// holding one copy, not two.
    #[gpui_kit::test]
    fn a_failed_replacement_still_lets_the_old_copy_go(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        hermes_files_options(&daemon, true);
        models_by_chat(
            &daemon,
            &[("local:hermes_tides", &["hermes:agent:default"])],
        );
        // What the daemon holds, as /hermes-files keeps it: one copy per
        // hold key, the newest try's; a file without a key is its own.
        let held: Arc<Mutex<std::collections::BTreeMap<String, (u32, String)>>> = Arc::default();
        let fail_next = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let (daemon_held, failing) = (held.clone(), fail_next.clone());
        let count = Arc::new(std::sync::atomic::AtomicU32::new(0));
        let upload: Uploader = Arc::new(move |req: UploadRequest| {
            if failing.swap(false, std::sync::atomic::Ordering::SeqCst) {
                return Box::pin(async move { Err(UploadError::manual("no connection")) });
            }
            let id = format!(
                "hermes-local:held-{}",
                count.fetch_add(1, std::sync::atomic::Ordering::SeqCst)
            );
            let (key, try_) = req.hold.clone().unwrap_or((id.clone(), 0));
            let mut held = daemon_held.lock().unwrap();
            if held.get(&key).is_none_or(|(t, _)| *t < try_) {
                held.insert(key, (try_, id.clone()));
            }
            Box::pin(async move { uploaded(&id) })
        });
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(upload)).with_converter(None));
        store.update(cx, |s, cx| {
            s.follow_chat(Some("local:hermes_tides".into()), cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        fail_next.store(true, std::sync::atomic::Ordering::SeqCst);
        store.update(cx, |s, cx| s.hermes_connection_changed(cx));
        cx.run_until_parked();
        let id = store.read_with(cx, |s, _| {
            assert!(s.attachments[0].can_retry());
            s.attachments[0].local_id
        });
        store.update(cx, |s, cx| s.retry_attachment(id, cx));
        cx.run_until_parked();
        assert_eq!(held.lock().unwrap().len(), 1, "one copy held");
        store.read_with(cx, |s, _| {
            let held = held.lock().unwrap();
            assert_eq!(s.file_ids(), [held.values().next().unwrap().1.clone()]);
        });
    }

    /// A new Hermes chat whose own models are still out is not asked about
    /// with the model the last chat selected: a file waits for this chat's
    /// models, and the gateway is asked for its own.
    #[gpui_kit::test]
    fn a_new_hermes_chats_files_wait_for_its_own_model(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        models_by_chat(
            &daemon,
            &[
                ("local:hermes_old", &["hermes:agent:old"]),
                ("local:hermes_new", &["hermes:agent:default"]),
            ],
        );
        hermes_files_for_agent(&daemon, "hermes:agent:default");
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let rpc = daemon.rpc();
        let store = cx.new(|_| {
            ComposerStore::new(rpc, Some(routed_uploader(asked.clone()))).with_converter(None)
        });
        let seen = events(&store, cx);
        store.update(cx, |s, cx| {
            s.follow_chat(Some("local:hermes_old".into()), cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        let held = daemon.hold::<methods::ModelsList>();
        store.update(cx, |s, cx| {
            s.follow_chat(Some("local:hermes_new".into()), cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| {
            assert_eq!(
                s.selected_model().map(|m| m.id.clone()).as_deref(),
                Some("hermes:agent:old"),
                "the last chat's model is still shown"
            );
            assert_eq!(s.files(), Files::Unknown);
            s.add_paths(std::slice::from_ref(&tides), cx);
        });
        cx.run_until_parked();
        assert_eq!(refused(&seen), 0);
        drop(held);
        cx.run_until_parked();
        assert_eq!(refused(&seen), 0);
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway), ["Tide table.txt"]);
    }

    /// An `@` Hermes agent in a chat its server stores: the server keeps
    /// the chat's messages and their files, so a file for the agent is
    /// refused, never held for the gateway nor uploaded.
    #[gpui_kit::test]
    fn an_agent_in_a_chat_stored_on_a_server_takes_no_file(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DraftsGet>(Draft::default());
        hermes_files_options(&daemon, true);
        models_by_chat(&daemon, &[("c1", &["kestrel", "hermes:agent:default"])]);
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(routed_uploader(asked.clone()))));
        let seen = events(&store, cx);
        store.update(cx, |s, cx| {
            s.switch_draft(Some(key(Some("c1"))), "", cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        let agent = agent_of(&store, cx);
        let png = Image::from_bytes(ImageFormat::Png, b"\x89PNG\r\n\x1a\nxxxx".to_vec());
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| {
            s.set_mention(agent, cx);
            s.add_paths(std::slice::from_ref(&tides), cx);
            s.add_image(&png, cx);
        });
        cx.run_until_parked();
        assert!(asked.lock().unwrap().is_empty());
        assert_eq!(refused(&seen), 2);
        let only_hermes_chats = seen
            .lock()
            .unwrap()
            .iter()
            .filter(|e| **e == ComposerEvent::HermesFilesOnlyInHermesChats)
            .count();
        assert_eq!(only_hermes_chats, 2, "the notice says why");
        store.read_with(cx, |s, _| assert!(s.attachments.is_empty()));
    }

    /// A gateway that could not say whether it takes files is asked again:
    /// the file waits, with no refusal, and goes once it says yes.
    #[gpui_kit::test]
    fn a_gateway_that_could_not_say_is_asked_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let known = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let flag = known.clone();
        daemon.on::<methods::ComposerOptions>(move |_| {
            Ok(serde_json::to_value(ComposerOptions {
                hermes_files: flag
                    .load(std::sync::atomic::Ordering::SeqCst)
                    .then_some(true),
                ..ComposerOptions::default()
            })
            .unwrap())
        });
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let store = hermes_chat(&daemon, asked.clone(), cx);
        let seen = events(&store, cx);
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| {
            assert_eq!(s.files(), Files::Unknown);
            s.add_paths(std::slice::from_ref(&tides), cx);
        });
        cx.run_until_parked();
        assert!(asked.lock().unwrap().is_empty());
        known.store(true, std::sync::atomic::Ordering::SeqCst);
        cx.executor().advance_clock(Duration::from_secs(30));
        cx.run_until_parked();
        assert_eq!(refused(&seen), 0);
        assert_eq!(sent_to(&asked, UploadTo::HermesGateway), ["Tide table.txt"]);
    }

    /// Files Quick Ask held for the gateway, adopted by a window whose next
    /// message goes elsewhere, are left out with Try Again, not sent.
    #[gpui_kit::test]
    fn gateway_files_adopted_where_the_message_goes_elsewhere_are_left_out(
        cx: &mut TestAppContext,
    ) {
        let daemon = FakeDaemon::new();
        hermes_files_options(&daemon, true);
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let quick = hermes_chat(&daemon, asked.clone(), cx);
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        quick.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        let taken = quick.update(cx, |s, cx| s.take_uploaded(cx));
        assert_eq!(taken.len(), 1);
        let rpc = daemon.rpc();
        let main = cx.new(|_| ComposerStore::new(rpc, Some(routed_uploader(asked.clone()))));
        models_answered(&daemon, &main, cx);
        main.update(cx, |s, cx| s.adopt_attachments(taken, cx));
        cx.run_until_parked();
        main.read_with(cx, |s, _| {
            assert!(s.file_ids().is_empty(), "the message to kestrel names none");
            assert!(s.attachments[0].can_retry());
        });
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
    }

    /// A gateway upload that answers after a reconnect, when the file was
    /// held again meanwhile, goes under the same hold key with an earlier
    /// try: the daemon keeps the newer copy alone.
    #[gpui_kit::test]
    fn an_upload_answering_after_a_reconnect_leaves_one_copy(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        hermes_files_options(&daemon, true);
        models_by_chat(
            &daemon,
            &[("local:hermes_tides", &["hermes:agent:default"])],
        );
        let tries: Arc<Mutex<Vec<(String, u32)>>> = Arc::default();
        let gates: Gates = Arc::default();
        let (log, keep) = (tries.clone(), gates.clone());
        let upload: Uploader = Arc::new(move |req: UploadRequest| {
            log.lock().unwrap().push(req.hold.clone().unwrap());
            let (tx, rx) = futures::channel::oneshot::channel();
            keep.lock().unwrap().push(tx);
            Box::pin(async move {
                rx.await
                    .unwrap_or_else(|_| Err(UploadError::manual("dropped")))
            })
        });
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(upload)).with_converter(None));
        store.update(cx, |s, cx| {
            s.follow_chat(Some("local:hermes_tides".into()), cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.reconnected(cx));
        cx.run_until_parked();
        let tries = tries.lock().unwrap().clone();
        assert_eq!(tries.len(), 2);
        assert_eq!(tries[0].0, tries[1].0, "one hold key");
        assert!(tries[1].1 > tries[0].1, "the later try is newer");
    }

    /// Progress from a gateway upload begun before a connection change does
    /// not overwrite the progress of the upload that holds the file again.
    #[gpui_kit::test]
    fn progress_from_a_superseded_gateway_upload_is_not_shown(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        hermes_files_options(&daemon, true);
        models_by_chat(
            &daemon,
            &[("local:hermes_tides", &["hermes:agent:default"])],
        );
        let progress: Arc<Mutex<Vec<Progress>>> = Arc::default();
        let gates: Gates = Arc::default();
        let (log, keep) = (progress.clone(), gates.clone());
        let upload: Uploader = Arc::new(move |req: UploadRequest| {
            log.lock().unwrap().push(req.progress.clone());
            let (tx, rx) = futures::channel::oneshot::channel();
            keep.lock().unwrap().push(tx);
            Box::pin(async move {
                rx.await
                    .unwrap_or_else(|_| Err(UploadError::manual("dropped")))
            })
        });
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(upload)).with_converter(None));
        store.update(cx, |s, cx| {
            s.follow_chat(Some("local:hermes_tides".into()), cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.hermes_connection_changed(cx));
        cx.run_until_parked();
        assert_eq!(progress.lock().unwrap().len(), 2);
        let old = progress.lock().unwrap()[0].clone();
        old(7, 17);
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(
                s.attachments[0].state,
                UploadState::Uploading { sent: 0, total: 17 }
            );
        });
    }

    /// An Open WebUI file kept in the composer when a Hermes chat opens
    /// stays as it was uploaded: nothing is sent to the gateway for it, and
    /// it is left out of the message (shown so, Send waits), so no bytes go
    /// anywhere new and no turn names an Open WebUI id Hermes refuses.
    #[gpui_kit::test]
    fn an_open_webui_file_kept_into_a_hermes_chat_is_not_sent_to_the_gateway(
        cx: &mut TestAppContext,
    ) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DraftsGet>(Draft::default());
        hermes_files_options(&daemon, true);
        models_by_chat(
            &daemon,
            &[
                ("c1", &["kestrel"]),
                ("local:hermes_tides", &["hermes:agent:default"]),
            ],
        );
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(routed_uploader(asked.clone()))));
        store.update(cx, |s, cx| {
            s.switch_draft(Some(key(Some("c1"))), "", cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
        let tides = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&tides), cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.switch_draft(Some(key(Some("local:hermes_tides"))), "", cx);
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.files(), Files::Gateway);
            assert!(s.file_ids().is_empty());
            assert_eq!(s.attachments[0].refusal(), Some(Refusal::OpenWebUiOnly));
            assert!(s.send_blocked());
        });
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), ["Tide table.txt"]);
        assert_eq!(
            sent_to(&asked, UploadTo::HermesGateway),
            Vec::<String>::new()
        );
    }

    /// Past 3,000 characters, a paste goes as a file (Hermes Desktop's
    /// threshold, in characters, not bytes).
    #[test]
    fn a_paste_is_large_past_three_thousand_characters() {
        let as_file = |pasted: &str| hermes_pastes_as_file(false, "", pasted, pasted);
        assert!(!as_file(&"a".repeat(3_000)));
        assert!(as_file(&"a".repeat(3_001)));
        assert!(!as_file(&"é".repeat(3_000)), "bytes do not count");
    }

    /// A long paste goes as a file with a message only: never to a running
    /// turn, into a command being typed, or as a command pasted whole.
    #[test]
    fn a_long_paste_is_a_file_only_with_a_message() {
        let long = "a".repeat(3_001);
        // At the end of what the field holds.
        let at_end = |field: &str, pasted: &str| {
            hermes_pastes_as_file(false, field, &format!("{field}{pasted}"), pasted)
        };
        assert!(at_end("", &long));
        assert!(at_end("See the notes: ", &long));
        assert!(!at_end("", "short"));
        assert!(
            !hermes_pastes_as_file(true, "", &long, &long),
            "a running turn takes text"
        );
        assert!(!at_end("/btw ", &long), "a command's words");
        let command = format!("/btw {long}");
        assert!(!at_end("", &command), "a command pasted whole");
        assert!(!at_end("  ", &format!("  {command}")));
    }

    /// Outside Hermes a long paste stays text here (Open WebUI's own rule
    /// is the account's Interface setting).
    #[gpui_kit::test]
    fn a_long_paste_outside_hermes_stays_text(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        hermes_files_options(&daemon, true);
        let asked: Arc<Mutex<Vec<(String, UploadTo)>>> = Arc::default();
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(routed_uploader(asked.clone()))));
        models_answered(&daemon, &store, cx);
        let long = "Buoy 7 reads calm. ".repeat(200);
        store.update(cx, |s, cx| {
            assert!(!s.paste_to_hermes(&long, ("", &long), false, "Pasted text.txt".into(), cx))
        });
        cx.run_until_parked();
        assert!(asked.lock().unwrap().is_empty());
        store.read_with(cx, |s, _| assert!(s.attachments.is_empty()));
    }

    // ── Files go only to the backend their message goes to ──────────────

    /// Each upload asked for, with where it would go.
    type UploadLog = Arc<Mutex<Vec<(String, UploadTo)>>>;

    /// A store whose `models.list` answers `chat` with `ids` (the first
    /// selected), the Hermes connection taking files or not, and every
    /// upload logged with where it would go: `UploadTo::OpenWebUi` is the
    /// daemon's `/upload`, `UploadTo::HermesGateway` its `/hermes-files`.
    fn routed_store(
        lists: &'static [(&'static str, &'static [&'static str])],
        hermes_takes: bool,
        cx: &mut TestAppContext,
    ) -> (FakeDaemon, Entity<ComposerStore>, UploadLog) {
        let daemon = FakeDaemon::new();
        core_verdicts(&daemon, hermes_takes);
        daemon.returns::<methods::DraftsGet>(Draft::default());
        models_by_chat(&daemon, lists);
        let asked: UploadLog = Arc::default();
        let rpc = daemon.rpc();
        let store = cx.new(|_| {
            ComposerStore::new(rpc, Some(routed_uploader(asked.clone()))).with_converter(None)
        });
        (daemon, store, asked)
    }

    fn open_chat(store: &Entity<ComposerStore>, chat: &str, cx: &mut TestAppContext) {
        store.update(cx, |s, cx| {
            s.switch_draft(Some(key(Some(chat))), "", cx);
            s.refresh_models(cx);
        });
        cx.run_until_parked();
    }

    const DIRECT: &str = "direct:p1:gpt-test";
    const APPLE: &str = "direct:apple-on-device:system-language-model";
    const LIBRECHAT: &str = "librechat:lc-river:gpt-test";

    /// The core's verdict on where each test model's files go, as the
    /// daemon's `composer.options` gives it: listed, never worked out here,
    /// for the composer only draws what the core says.
    const VERDICTS: &[(&str, &str)] = &[
        ("kestrel", "openWebUi"),
        ("directory-bot", "openWebUi"),
        (DIRECT, "device"),
        (APPLE, "device"),
        (LIBRECHAT, "libreChat"),
        ("hermes:agent:default", "hermes"),
    ];

    /// `composer.options` answering with [`verdict_for`] the model asked
    /// about, the limits for a `device` one, and whether the Hermes
    /// connection takes files.
    fn core_verdicts(daemon: &FakeDaemon, hermes_takes: bool) {
        daemon.on::<methods::ComposerOptions>(verdicts(Some(hermes_takes)));
    }

    /// The core's verdict for a test model: [`VERDICTS`]' entry, else a
    /// Hermes agent's own, else an Open WebUI model's.
    fn verdict_for(model: Option<&str>) -> Option<&'static str> {
        let model = model?;
        Some(
            VERDICTS
                .iter()
                .find(|(id, _)| *id == model)
                .map(|(_, d)| *d)
                .unwrap_or(if model.starts_with("hermes:agent:") {
                    "hermes"
                } else {
                    "openWebUi"
                }),
        )
    }

    fn verdicts(
        hermes_files: Option<bool>,
    ) -> impl Fn(&serde_json::Value) -> Result<serde_json::Value, RpcError> + Send + Sync + 'static
    {
        verdicts_with(ComposerOptions {
            hermes_files,
            ..ComposerOptions::default()
        })
    }

    /// `base`, with the core's verdict for the model asked about.
    fn verdicts_with(
        base: ComposerOptions,
    ) -> impl Fn(&serde_json::Value) -> Result<serde_json::Value, RpcError> + Send + Sync + 'static
    {
        move |params| {
            let verdict = verdict_for(params.get("modelId").and_then(|m| m.as_str()));
            let options = ComposerOptions {
                attachment_route: verdict.map(|d| AttachmentRouteDto {
                    destination: d.into(),
                    refusal: None,
                    send_refusal: None,
                }),
                direct_limits: (verdict == Some("device")).then(|| DirectAttachmentLimitsDto {
                    images: true,
                    pdf: false,
                    max_images: 4,
                    max_documents: 4,
                    max_document_bytes: 8 << 20,
                    max_pdf_bytes_total: 32 << 20,
                    max_image_bytes_total: 20 << 20,
                    document_extensions: vec!["txt".into(), "docx".into()],
                }),
                ..base.clone()
            };
            Ok(serde_json::to_value(options).unwrap())
        }
    }

    /// Where the next message's files go is the core's verdict for the
    /// model it goes to, drawn as given: Open WebUI's own models upload
    /// there; a Hermes agent's go to its gateway or are refused; a Direct or
    /// Apple model's are held on this computer; a LibreChat model's are
    /// refused for now (never uploaded to Open WebUI); unknown until the
    /// chat's own models and the verdict answer.
    #[gpui_kit::test]
    fn files_go_where_the_next_message_goes(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[
            ("c-owui", &["kestrel", DIRECT, LIBRECHAT]),
            ("c-named-like-direct", &["directory-bot"]),
            ("c-direct", &[DIRECT]),
            ("c-apple", &[APPLE]),
            ("c-librechat", &[LIBRECHAT]),
            ("c-agent", &["hermes:agent:default"]),
            ("local:hermes_tides", &["hermes:agent:default"]),
        ];
        for (takes, chat, want) in [
            (true, "c-owui", Files::Take),
            (true, "c-named-like-direct", Files::Take),
            (true, "c-direct", Files::Device),
            (true, "c-apple", Files::Device),
            (true, "c-librechat", Files::LibreChat),
            (true, "c-agent", Files::Hermes),
            (true, "local:hermes_tides", Files::Gateway),
            (false, "local:hermes_tides", Files::Hermes),
        ] {
            let (_daemon, store, _) = routed_store(LISTS, takes, cx);
            open_chat(&store, chat, cx);
            store.read_with(cx, |s, _| assert_eq!(s.files(), want, "{chat}"));
        }
        // Not known while the chat's own models are out; an `@` model for
        // the message is known once the core says where its files go.
        let (daemon, store, _) = routed_store(LISTS, true, cx);
        let held = daemon.hold::<methods::ModelsList>();
        open_chat(&store, "c-owui", cx);
        store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Unknown));
        for (named, want) in [(DIRECT, Files::Device), (LIBRECHAT, Files::LibreChat)] {
            store.update(cx, |s, cx| s.set_mention(Some(model(named, named)), cx));
            store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Unknown, "@{named}"));
            cx.run_until_parked();
            store.read_with(cx, |s, _| assert_eq!(s.files(), want, "@{named}"));
        }
        drop(held);
        store.update(cx, |s, cx| s.set_mention(None, cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Take));
    }

    /// Every way a file reaches the composer (the + panel and a drop, Open
    /// With, a pasted image, a long paste, a file from the server) is
    /// refused for a LibreChat model, once per gesture, with nothing left in
    /// the composer and nothing sent to the daemon's `/upload` (or
    /// anywhere).
    #[gpui_kit::test]
    fn a_librechat_models_files_never_go_up(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-librechat", &[LIBRECHAT])];
        let on = conduit_protocol::InterfaceSettingsDto {
            available: true,
            large_text_as_file: true,
            ..Default::default()
        };
        let long = "a".repeat(1500);
        let (_daemon, store, asked) = routed_store(LISTS, true, cx);
        let seen = events(&store, cx);
        open_chat(&store, "c-librechat", cx);
        let notes = a_file("Tide table.txt");
        let png = Image::from_bytes(ImageFormat::Png, b"\x89PNG\r\n\x1a\nxxxx".to_vec());
        let pasted = store.update(cx, |s, cx| {
            s.add_paths(std::slice::from_ref(&notes), cx);
            s.add_checked_files(&[(notes.clone(), 17)], cx);
            s.add_image(&png, cx);
            s.add_server_file(
                &ServerFile {
                    id: "f9".into(),
                    name: "budget.csv".into(),
                    size: Some(2048),
                    content_type: None,
                    updated_at_ms: None,
                },
                cx,
            );
            s.paste_text(&long, &on, "Pasted text.txt".into(), cx)
        });
        cx.run_until_parked();
        assert!(!pasted, "a long paste became a file");
        assert_eq!(*asked.lock().unwrap(), vec![], "uploaded");
        store.read_with(cx, |s, _| {
            assert!(s.attachments.is_empty());
            assert!(!s.takes_files(), "the + menu offers files");
        });
        let refused = seen
            .lock()
            .unwrap()
            .iter()
            .filter(|e| **e == ComposerEvent::LibreChatFilesRefused)
            .count();
        assert_eq!(refused, 4, "one notice for each gesture");
    }

    /// A Direct or Apple model's files are held on this computer, for that
    /// model and chat, and shown so; none goes to Open WebUI.
    #[gpui_kit::test]
    fn a_direct_or_apple_models_files_stay_on_this_computer(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT]), ("c-apple", &[APPLE])];
        for (chat, model) in [("c-direct", DIRECT), ("c-apple", APPLE)] {
            let (_daemon, store, asked) = routed_store(LISTS, true, cx);
            let targets = direct_targets(&store);
            open_chat(&store, chat, cx);
            let notes = a_file("Tide table.txt");
            let png = Image::from_bytes(ImageFormat::Png, b"\x89PNG\r\n\x1a\nxxxx".to_vec());
            store.update(cx, |s, cx| {
                s.add_paths(std::slice::from_ref(&notes), cx);
                s.add_image(&png, cx);
            });
            cx.run_until_parked();
            assert_eq!(
                sent_to(&asked, UploadTo::OpenWebUi),
                Vec::<String>::new(),
                "{chat}"
            );
            assert_eq!(sent_to(&asked, UploadTo::Device).len(), 2, "{chat}");
            store.read_with(cx, |s, _| {
                assert!(s.attachments.iter().all(Attachment::on_device), "{chat}");
                assert!(!s.uploading() && !s.send_blocked(), "{chat}: Send goes");
            });
            // Every file held here was held for this model and chat.
            let targets = targets.lock().unwrap();
            assert_eq!(targets.len(), 2, "{chat}: a file held with no target");
            for target in targets.iter() {
                assert_eq!(target.model, model, "{chat}");
                assert_eq!(target.chat.as_deref(), Some(chat));
            }
        }
    }

    /// Review (4877531605): a release that fails while the daemon session
    /// that holds the file lives is tried again until it goes through; one
    /// from a session since ended is not (the new one holds nothing).
    #[gpui_kit::test]
    fn a_failed_release_is_tried_again_while_its_session_lives(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
        for reconnect in [false, true] {
            let (daemon, store, _asked) = routed_store(LISTS, true, cx);
            open_chat(&store, "c-direct", cx);
            let notes = a_file("Tide table.txt");
            store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
            cx.run_until_parked();
            daemon.once::<methods::FilesReleaseHeld>(Err(conduit_daemon::protocol::error(
                "rpc.daemonUnavailable",
                "busy",
            )));
            let id = store.read_with(cx, |s, _| s.attachments[0].local_id);
            store.update(cx, |s, cx| s.remove_attachment(id, cx));
            cx.run_until_parked();
            assert_eq!(released(&daemon), ["direct-local:held-Tide table.txt"]);
            if reconnect {
                store.update(cx, |s, cx| s.reconnected(cx));
            }
            cx.executor().advance_clock(HERMES_FILES_RETRY);
            cx.run_until_parked();
            let tries = released(&daemon).len();
            assert_eq!(
                tries,
                if reconnect { 1 } else { 2 },
                "reconnect: {reconnect}"
            );
        }
    }

    /// The daemon lets go of a file it holds on this computer when it
    /// leaves the draft unsent: Remove, a new draft, another account.
    #[gpui_kit::test]
    fn a_file_held_on_this_computer_is_let_go_when_it_leaves_the_draft(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
        let released = |daemon: &FakeDaemon| -> Vec<serde_json::Value> {
            daemon
                .calls::<methods::FilesReleaseHeld>()
                .into_iter()
                .map(|c| c["ids"].clone())
                .collect()
        };
        type Leave = fn(&mut ComposerStore, u64, &mut Context<ComposerStore>);
        let leaves: [(&str, Leave); 3] = [
            ("Remove", |s, id, cx| s.remove_attachment(id, cx)),
            ("New Chat", |s, _, cx| s.start_over(cx)),
            ("another account", |s, _, cx| s.reset(cx)),
        ];
        for (how, leave) in leaves {
            let (daemon, store, _) = routed_store(LISTS, true, cx);
            open_chat(&store, "c-direct", cx);
            let notes = a_file("Tide table.txt");
            store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
            cx.run_until_parked();
            let id = store.read_with(cx, |s, _| {
                assert!(s.attachments[0].on_device(), "{how}");
                s.attachments[0].local_id
            });
            assert!(released(&daemon).is_empty(), "{how}");
            store.update(cx, |s, cx| leave(s, id, cx));
            cx.run_until_parked();
            assert_eq!(
                released(&daemon),
                vec![json!(["direct-local:held-Tide table.txt"])],
                "{how}"
            );
        }
    }

    /// A file held for one Direct model, with another Direct model named for
    /// the message: the daemon lets go of the first copy and holds it again
    /// for that model.
    #[gpui_kit::test]
    fn a_file_held_for_one_direct_model_is_held_again_for_another(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT, APPLE])];
        let (daemon, store, asked) = routed_store(LISTS, true, cx);
        let targets = direct_targets(&store);
        open_chat(&store, "c-direct", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.set_mention(Some(model(APPLE, "Apple")), cx));
        cx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::FilesReleaseHeld>()[0]["ids"],
            json!(["direct-local:held-Tide table.txt"])
        );
        assert_eq!(sent_to(&asked, UploadTo::Device).len(), 2);
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
        let models: Vec<String> = targets
            .lock()
            .unwrap()
            .iter()
            .map(|t| t.model.clone())
            .collect();
        assert_eq!(models, [DIRECT, APPLE]);
        store.read_with(cx, |s, _| assert!(s.attachments[0].on_device()));
    }

    /// The core's limits refusing a file: the notice carries its reason and
    /// limit for the sentence, and the file stays for Try Again.
    #[gpui_kit::test]
    fn a_file_the_core_refuses_says_why_and_stays_for_try_again(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
        let daemon = FakeDaemon::new();
        core_verdicts(&daemon, true);
        daemon.returns::<methods::DraftsGet>(Draft::default());
        models_by_chat(&daemon, LISTS);
        let refusing: Uploader = Arc::new(|_| {
            Box::pin(async {
                Err(UploadError {
                    message: "too many pictures".into(),
                    retry: Retry::Manual,
                    wait: Duration::ZERO,
                    reason: Some("tooManyImages".into()),
                    limit: Some(4),
                })
            })
        });
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(refusing)).with_converter(None));
        let seen = events(&store, cx);
        open_chat(&store, "c-direct", cx);
        let png = Image::from_bytes(ImageFormat::Png, b"\x89PNG\r\n\x1a\nxxxx".to_vec());
        store.update(cx, |s, cx| s.add_image(&png, cx));
        cx.run_until_parked();
        assert!(seen.lock().unwrap().iter().any(|e| matches!(
            e,
            ComposerEvent::DirectFileRefused { reason, limit: Some(4), .. }
                if reason == "tooManyImages"
        )));
        store.read_with(cx, |s, _| {
            assert!(s.attachments[0].can_retry());
            assert_eq!(s.attachments[0].refusal(), Some(Refusal::NotYetForModel));
            assert!(s.send_blocked());
        });
    }

    /// Review (4875553449, 4877531528): every way a chip leaves the
    /// composer, or is tried again, says which chip, so what was said about
    /// it goes too; two files of one name are two chips.
    #[gpui_kit::test]
    fn a_chip_that_leaves_or_is_tried_again_says_which(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
        let daemon = FakeDaemon::new();
        core_verdicts(&daemon, true);
        daemon.returns::<methods::DraftsGet>(Draft::default());
        models_by_chat(&daemon, LISTS);
        let refusing: Uploader = Arc::new(|_| {
            Box::pin(async {
                Err(UploadError {
                    message: "too large".into(),
                    retry: Retry::Manual,
                    wait: Duration::ZERO,
                    reason: Some("documentTooLarge".into()),
                    limit: None,
                })
            })
        });
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(refusing)).with_converter(None));
        let seen = events(&store, cx);
        open_chat(&store, "c-direct", cx);
        let one = a_file("scan.txt");
        let two = crate::temp_dir_kept_for_test().join("again");
        std::fs::create_dir_all(&two).unwrap();
        let two = two.join("scan.txt");
        std::fs::write(&two, b"Another scan").unwrap();
        store.update(cx, |s, cx| s.add_paths(&[one, two], cx));
        cx.run_until_parked();
        let refused: Vec<u64> = seen
            .lock()
            .unwrap()
            .iter()
            .filter_map(|e| match e {
                ComposerEvent::DirectFileRefused { id, .. } => Some(*id),
                _ => None,
            })
            .collect();
        assert_eq!(refused.len(), 2);
        assert_ne!(refused[0], refused[1], "two chips, one name");
        let gone = |seen: &Mutex<Vec<ComposerEvent>>| -> Vec<u64> {
            seen.lock()
                .unwrap()
                .iter()
                .filter_map(|e| match e {
                    ComposerEvent::FileGone { id } => Some(*id),
                    _ => None,
                })
                .collect()
        };
        let (first, second) = store.read_with(cx, |s, _| {
            (s.attachments[0].local_id, s.attachments[1].local_id)
        });
        store.update(cx, |s, cx| s.remove_attachment(first, cx));
        assert_eq!(gone(&seen), [first]);
        store.update(cx, |s, cx| s.retry_attachment(second, cx));
        assert_eq!(gone(&seen), [first, second], "tried again");
        cx.run_until_parked();
        store.update(cx, |s, cx| s.discard_message(cx));
        assert_eq!(gone(&seen), [first, second, second], "emptied unsent");
    }

    /// Review (4873525383): a file added for an `@` model whose verdict is
    /// still out goes nowhere, and when the `@` goes before the verdict
    /// comes, it is not sent where the message goes instead: kept, left
    /// out, for Try Again.
    #[gpui_kit::test]
    fn a_file_waiting_for_an_at_models_verdict_never_goes_elsewhere(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", DIRECT])];
        let (daemon, store, asked) = routed_store(LISTS, true, cx);
        let seen = events(&store, cx);
        open_chat(&store, "c-owui", cx);
        // The `@` model's verdict is held back.
        let verdict = daemon.hold::<methods::ComposerOptions>();
        store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.attachments[0].waiting()));
        store.update(cx, |s, cx| s.set_mention(None, cx));
        drop(verdict);
        cx.run_until_parked();
        assert_eq!(*asked.lock().unwrap(), vec![], "sent somewhere");
        store.read_with(cx, |s, _| {
            let a = &s.attachments[0];
            assert_eq!(a.refusal(), Some(Refusal::NotYetForModel));
            assert!(a.can_retry());
        });
        assert!(
            seen.lock()
                .unwrap()
                .contains(&ComposerEvent::LeftOutForAnotherModel {
                    id: 1,
                    name: "Tide table.txt".into()
                })
        );
        // Try Again: where the message goes now.
        let id = store.read_with(cx, |s, _| s.attachments[0].local_id);
        store.update(cx, |s, cx| s.retry_attachment(id, cx));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), vec!["Tide table.txt"]);
    }

    /// Review (4877531545): a verdict asked again that cannot be read
    /// leaves the last one stale: a file added meanwhile waits, sent
    /// nowhere, until a fresh one lands.
    #[gpui_kit::test]
    fn a_failed_verdict_read_never_brings_back_the_last_one(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel"])];
        let (daemon, store, asked) = routed_store(LISTS, true, cx);
        open_chat(&store, "c-owui", cx);
        daemon.once::<methods::ComposerOptions>(Err(conduit_daemon::protocol::error(
            "server.error",
            "down",
        )));
        store.update(cx, |s, cx| s.refresh_options(cx));
        cx.run_until_parked();
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        assert_eq!(
            sent_to(&asked, UploadTo::OpenWebUi),
            Vec::<String>::new(),
            "sent where the last verdict said"
        );
        store.read_with(cx, |s, _| assert!(s.attachments[0].waiting()));
        cx.executor().advance_clock(HERMES_FILES_RETRY);
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), vec!["Tide table.txt"]);
    }

    /// Review (4877531598): Try Again clicked while an `@` Direct model's
    /// verdict is out is bound to that model: with the `@` taken away before
    /// the verdict lands, the file is left out again, never sent to Open
    /// WebUI, where the message goes now.
    #[gpui_kit::test]
    fn try_again_is_bound_to_the_model_it_was_clicked_for(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", DIRECT])];
        let (daemon, store, asked) = routed_store(LISTS, true, cx);
        open_chat(&store, "c-owui", cx);
        // Left out: added for the `@` Direct model, then the `@` taken away.
        store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
        cx.run_until_parked();
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.set_mention(None, cx));
        cx.run_until_parked();
        let id = store.read_with(cx, |s, _| {
            let a = &s.attachments[0];
            assert_eq!(a.refusal(), Some(Refusal::NotYetForModel));
            assert!(a.can_retry());
            a.local_id
        });
        // The `@` again, its verdict held back; Try Again; the `@` away.
        let verdict = daemon.hold::<methods::ComposerOptions>();
        store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
        store.update(cx, |s, cx| s.retry_attachment(id, cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.attachments[0].waiting()));
        store.update(cx, |s, cx| s.set_mention(None, cx));
        drop(verdict);
        cx.run_until_parked();
        assert_eq!(
            sent_to(&asked, UploadTo::OpenWebUi),
            Vec::<String>::new(),
            "sent where another model's message goes"
        );
        store.read_with(cx, |s, _| {
            let a = &s.attachments[0];
            assert_eq!(a.refusal(), Some(Refusal::NotYetForModel));
            assert!(a.can_retry());
        });
        // Try Again for the model meant now: it goes there.
        store.update(cx, |s, cx| s.retry_attachment(id, cx));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), vec!["Tide table.txt"]);
    }

    /// Review (4873525345): a verdict that cannot be read says so once, and
    /// is asked again on its own; the file waits meanwhile, sent nowhere.
    #[gpui_kit::test]
    fn a_verdict_that_cannot_be_read_is_asked_again(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
        let (daemon, store, asked) = routed_store(LISTS, true, cx);
        let seen = events(&store, cx);
        // The chat's models held back while a file is added; then the first
        // read of the verdict fails.
        let loading = daemon.hold::<methods::ModelsList>();
        open_chat(&store, "c-direct", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        daemon.once::<methods::ComposerOptions>(Err(conduit_daemon::protocol::error(
            "server.error",
            "down",
        )));
        drop(loading);
        cx.run_until_parked();
        assert!(
            seen.lock()
                .unwrap()
                .contains(&ComposerEvent::VerdictUnavailable)
        );
        store.read_with(cx, |s, _| {
            assert_eq!(s.files(), Files::Unknown);
            assert!(s.attachments[0].waiting());
        });
        cx.executor().advance_clock(HERMES_FILES_RETRY);
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.files(), Files::Device);
            assert!(s.attachments[0].on_device());
        });
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
    }

    /// Review (4873525422): a send that does not come from Send (a suggested
    /// follow-up) takes nothing while a file is still on its way: the text
    /// and the file stay.
    #[gpui_kit::test]
    fn no_send_takes_the_message_while_a_file_is_on_its_way(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
        let (_daemon, store, _, _gates) = gated_routed_store(LISTS, cx);
        open_chat(&store, "c-direct", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            assert!(s.take_turn(vec![], cx).is_none(), "taken mid-upload");
            assert_eq!(s.attachments.len(), 1, "dropped");
        });
    }

    /// Review (4873525318, 4875467567): a file is checked beside every file
    /// added before it that is held or still on its way, not refused, so
    /// files added together are counted as one message, in order.
    #[gpui_kit::test]
    fn files_added_together_are_counted_in_order(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
        let (_daemon, store, _, _gates) = gated_routed_store(LISTS, cx);
        let targets = direct_targets(&store);
        open_chat(&store, "c-direct", cx);
        // Added together: neither held yet when the other is asked for.
        let one = a_file("Tide table.txt");
        let two = a_file("Moon phases.txt");
        store.update(cx, |s, cx| s.add_paths(&[one, two], cx));
        cx.run_until_parked();
        let mut trays: Vec<(usize, Vec<String>)> = targets
            .lock()
            .unwrap()
            .iter()
            .map(|t| (t.tray.len(), t.tray.iter().map(|f| f.0.clone()).collect()))
            .collect();
        trays.sort();
        // The first is checked alone; the second beside the first, so the
        // second is the one refused when they do not fit together.
        assert_eq!(
            trays,
            [(0, vec![]), (1, vec!["Tide table.txt".to_string()])]
        );
    }

    /// What a message's pictures may weigh together for the test's Direct
    /// model, as the core's limits say.
    const PICTURES_BUDGET: u64 = 20 * 1024 * 1024;

    /// A picture file of `size` bytes in the test's own folder.
    fn a_picture(name: &str, size: usize) -> PathBuf {
        let path = crate::temp_dir_kept_for_test().join(name);
        std::fs::write(&path, vec![0u8; size]).unwrap();
        path
    }

    type NamedGates = Arc<Mutex<Vec<(String, futures::channel::oneshot::Sender<()>)>>>;

    /// Holds each file as the daemon does, judged when it is asked: a
    /// `.zip` is not read; a picture is counted beside the tray's pictures
    /// against [`PICTURES_BUDGET`], a document beside its documents against
    /// four. Each answers once the test opens its gate.
    fn budget_uploader(gates: NamedGates) -> Uploader {
        Arc::new(move |req: UploadRequest| {
            let tray = req
                .direct
                .as_ref()
                .map(|t| t.tray.clone())
                .unwrap_or_default();
            let image = req
                .content_type
                .as_deref()
                .is_some_and(|t| t.starts_with("image/"));
            let refusal = if req.name.ends_with(".zip") {
                Some(("unsupportedDocument", None))
            } else if image {
                let others: u64 = tray.iter().filter(|f| f.2).map(|f| f.1).sum();
                (others + req.bytes.len() as u64 > PICTURES_BUDGET)
                    .then_some(("imagesTooLarge", Some(PICTURES_BUDGET)))
            } else {
                (tray.iter().filter(|f| !f.2).count() >= 4).then_some(("tooManyDocuments", Some(4)))
            };
            let id = format!("direct-local:held-{}", req.name);
            let (tx, rx) = futures::channel::oneshot::channel();
            gates.lock().unwrap().push((req.name.clone(), tx));
            Box::pin(async move {
                let _ = rx.await;
                match refusal {
                    Some((reason, limit)) => Err(UploadError {
                        message: reason.into(),
                        retry: Retry::Manual,
                        wait: Duration::ZERO,
                        reason: Some(reason.into()),
                        limit,
                    }),
                    None => uploaded(&id),
                }
            })
        })
    }

    /// Lets `name`'s upload answer, the oldest one waiting.
    fn open_gate(gates: &NamedGates, name: &str, cx: &mut TestAppContext) {
        let gate = {
            let mut gates = gates.lock().unwrap();
            let at = gates.iter().position(|(n, _)| n == name).expect(name);
            gates.remove(at).1
        };
        let _ = gate.send(());
        cx.run_until_parked();
    }

    /// Lets every upload answer, those it starts too.
    fn open_all_gates(gates: &NamedGates, cx: &mut TestAppContext) {
        loop {
            let waiting: Vec<_> = std::mem::take(&mut *gates.lock().unwrap());
            if waiting.is_empty() {
                return;
            }
            for (_, gate) in waiting {
                let _ = gate.send(());
            }
            cx.run_until_parked();
        }
    }

    /// A store whose uploads go through [`budget_uploader`], on a Direct
    /// chat.
    fn budget_store(cx: &mut TestAppContext) -> (FakeDaemon, Entity<ComposerStore>, NamedGates) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
        let daemon = FakeDaemon::new();
        core_verdicts(&daemon, true);
        daemon.returns::<methods::DraftsGet>(Draft::default());
        models_by_chat(&daemon, LISTS);
        let gates: NamedGates = Arc::default();
        let rpc = daemon.rpc();
        let uploader = budget_uploader(gates.clone());
        let store = cx.new(|_| ComposerStore::new(rpc, Some(uploader)).with_converter(None));
        open_chat(&store, "c-direct", cx);
        (daemon, store, gates)
    }

    /// A picture still being converted, first seen at `size`.
    fn converting(store: &Entity<ComposerStore>, size: u64, cx: &mut TestAppContext) -> u64 {
        store.update(cx, |s, _| {
            s.next_id += 1;
            let mut heron = Attachment::held_for_test(s.next_id, "Heron.heic", "");
            heron.to = None;
            heron.state = UploadState::Converting;
            heron.size = size;
            heron.content_type = Some("image/jpeg".into());
            s.attachments.push(heron);
            s.next_id
        })
    }

    fn done(store: &Entity<ComposerStore>, name: &str, cx: &mut TestAppContext) -> bool {
        store.read_with(cx, |s, _| {
            s.attachments
                .iter()
                .any(|a| a.name == name && matches!(a.state, UploadState::Done { .. }))
        })
    }

    /// Review (4877301619, 4877531582): a picture refused beside one still
    /// converting, counted at its first size, is judged again once the
    /// converted picture's own size is known, whichever lands first: the
    /// refusal or the converted picture.
    #[gpui_kit::test]
    fn a_picture_refused_beside_one_converting_is_judged_again_at_its_converted_size(
        cx: &mut TestAppContext,
    ) {
        const MIB: u64 = 1024 * 1024;
        for refusal_first in [true, false] {
            let (_daemon, store, gates) = budget_store(cx);
            let heic = converting(&store, 19 * MIB, cx);
            let egret = a_picture("Egret.png", 2 * 1024 * 1024);
            store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&egret), cx));
            cx.run_until_parked();
            if refusal_first {
                open_gate(&gates, "Egret.png", cx);
                store.read_with(cx, |s, _| assert!(s.attachments[1].failed()));
            }
            // The conversion lands: a 1 MB JPEG.
            store.update(cx, |s, cx| {
                s.upload(heic, Arc::new(vec![0; MIB as usize]), cx)
            });
            cx.run_until_parked();
            open_all_gates(&gates, cx);
            assert!(
                done(&store, "Heron.heic", cx),
                "refusal first: {refusal_first}"
            );
            assert!(
                done(&store, "Egret.png", cx),
                "still refused (refusal first: {refusal_first})"
            );
        }
    }

    /// Review (4877531565): a document refused for the message's count
    /// beside a file refused since (a `.zip` counted while still on its
    /// way) is judged again without it, whichever refusal lands first.
    #[gpui_kit::test]
    fn a_file_refused_beside_one_refused_since_is_judged_again(cx: &mut TestAppContext) {
        for zip_first in [true, false] {
            let (_daemon, store, gates) = budget_store(cx);
            let notes: Vec<PathBuf> = ["a.txt", "b.txt", "c.txt"]
                .iter()
                .map(|n| a_file(n))
                .collect();
            store.update(cx, |s, cx| s.add_paths(&notes, cx));
            cx.run_until_parked();
            open_all_gates(&gates, cx);
            let seeds = a_file("seeds.zip");
            let fourth = a_file("d.txt");
            store.update(cx, |s, cx| s.add_paths(&[seeds, fourth], cx));
            cx.run_until_parked();
            let order = if zip_first {
                ["seeds.zip", "d.txt"]
            } else {
                ["d.txt", "seeds.zip"]
            };
            for name in order {
                open_gate(&gates, name, cx);
            }
            open_all_gates(&gates, cx);
            assert!(
                done(&store, "d.txt", cx),
                "still refused (zip first: {zip_first})"
            );
            store.read_with(cx, |s, _| {
                let zip = s
                    .attachments
                    .iter()
                    .find(|a| a.name == "seeds.zip")
                    .unwrap();
                assert!(zip.failed());
            });
        }
    }

    /// Review (4875467567), Greptile's case: two pictures for a Direct
    /// model, each under the 20 MB a message's pictures may weigh, over it
    /// together, added together. Whichever upload answers first, the second
    /// is refused with its sentence and never shown ready; with its chip
    /// removed, Send carries the first.
    #[gpui_kit::test]
    fn two_pictures_over_the_budget_together_refuse_the_second_whichever_answers_first(
        cx: &mut TestAppContext,
    ) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
        for answers_first in ["Heron.png", "Egret.png"] {
            let daemon = FakeDaemon::new();
            core_verdicts(&daemon, true);
            daemon.returns::<methods::DraftsGet>(Draft::default());
            models_by_chat(&daemon, LISTS);
            let gates: NamedGates = Arc::default();
            let rpc = daemon.rpc();
            let uploader = budget_uploader(gates.clone());
            let store = cx.new(|_| ComposerStore::new(rpc, Some(uploader)).with_converter(None));
            let seen = events(&store, cx);
            open_chat(&store, "c-direct", cx);
            let heron = a_picture("Heron.png", 12 * 1024 * 1024);
            let egret = a_picture("Egret.png", 12 * 1024 * 1024);
            store.update(cx, |s, cx| s.add_paths(&[heron, egret], cx));
            cx.run_until_parked();
            let order = match answers_first {
                "Heron.png" => ["Heron.png", "Egret.png"],
                _ => ["Egret.png", "Heron.png"],
            };
            for name in order {
                let gate = {
                    let mut gates = gates.lock().unwrap();
                    let at = gates.iter().position(|(n, _)| n == name).expect(name);
                    gates.remove(at).1
                };
                let _ = gate.send(());
                cx.run_until_parked();
                store.read_with(cx, |s, _| {
                    assert!(
                        !matches!(s.attachments[1].state, UploadState::Done { .. }),
                        "the second shown ready ({answers_first} answered first)"
                    );
                });
            }
            store.read_with(cx, |s, _| {
                assert!(matches!(s.attachments[0].state, UploadState::Done { .. }));
                assert_eq!(s.attachments[1].refusal(), Some(Refusal::NotYetForModel));
            });
            assert!(
                seen.lock()
                    .unwrap()
                    .contains(&ComposerEvent::DirectFileRefused {
                        id: 2,
                        name: "Egret.png".into(),
                        reason: "imagesTooLarge".into(),
                        limit: Some(PICTURES_BUDGET),
                    }),
                "no sentence ({answers_first} answered first)"
            );
            let second = store.read_with(cx, |s, _| s.attachments[1].local_id);
            store.update(cx, |s, cx| {
                s.remove_attachment(second, cx);
                let turn = s.take_turn(vec![], cx).expect("Send waits");
                assert_eq!(turn.file_ids, ["direct-local:held-Heron.png".to_string()]);
            });
        }
    }

    /// Review (4875467567): a picture still being read or converted when
    /// one added after it is held counts beside it, so the later one is the
    /// one refused, whichever read ends first.
    #[gpui_kit::test]
    fn a_picture_still_converting_counts_beside_one_added_after_it(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
        let (_daemon, store, _, _gates) = gated_routed_store(LISTS, cx);
        let targets = direct_targets(&store);
        open_chat(&store, "c-direct", cx);
        store.update(cx, |s, _| {
            s.next_id += 1;
            let mut heron = Attachment::held_for_test(s.next_id, "Heron.heic", "");
            heron.to = None;
            heron.state = UploadState::Converting;
            heron.size = 12 * 1024 * 1024;
            heron.content_type = Some("image/heic".into());
            s.attachments.push(heron);
        });
        let egret = a_picture("Egret.png", 12 * 1024 * 1024);
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&egret), cx));
        cx.run_until_parked();
        let trays: Vec<_> = targets
            .lock()
            .unwrap()
            .iter()
            .map(|t| t.tray.clone())
            .collect();
        assert_eq!(
            trays,
            [vec![("Heron.heic".to_string(), 12 * 1024 * 1024, true)]]
        );
    }

    /// Review (4875467567): the daemon's own count at send refusing a file
    /// the composer let through (sizes counted another way, a picture sent
    /// inline): the message comes back with that file marked, with the
    /// daemon's reason and its sentence, and let go; the other stays ready.
    /// Never the same ready chips again.
    #[gpui_kit::test]
    fn a_file_the_daemon_refuses_at_send_comes_back_marked_with_its_reason(
        cx: &mut TestAppContext,
    ) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
        for (reason, limit) in [("imagesTooLarge", PICTURES_BUDGET), ("tooManyDocuments", 4)] {
            let (daemon, store, _asked) = routed_store(LISTS, true, cx);
            let seen = events(&store, cx);
            open_chat(&store, "c-direct", cx);
            let one = a_file("Tide table.txt");
            let two = a_file("Moon phases.txt");
            store.update(cx, |s, cx| s.add_paths(&[one, two], cx));
            cx.run_until_parked();
            let used = store.update(cx, |s, cx| {
                let used = s.one_shot();
                assert!(s.take_turn(vec![], cx).is_some(), "not sent");
                used
            });
            // `turns.send`'s answer, as the daemon gives it.
            let mut refusal =
                conduit_daemon::RpcError::new(conduit_protocol::ErrorCode::InvalidParams);
            refusal.args.insert("reason".into(), reason.into());
            refusal.args.insert("limit".into(), limit.to_string());
            refusal
                .args
                .insert("fileId".into(), "direct-local:held-Moon phases.txt".into());
            store.update(cx, |s, cx| {
                assert!(s.give_back(used, cx));
                assert!(s.refused_at_send(&refusal, cx), "{reason}: not marked");
            });
            cx.run_until_parked();
            store.read_with(cx, |s, _| {
                assert!(matches!(s.attachments[0].state, UploadState::Done { .. }));
                let moon = &s.attachments[1];
                assert_eq!(moon.refusal(), Some(Refusal::NotYetForModel), "{reason}");
                assert!(moon.can_retry());
                assert!(s.send_blocked());
            });
            assert!(released(&daemon).contains(&"direct-local:held-Moon phases.txt".to_string()));
            assert!(
                seen.lock()
                    .unwrap()
                    .contains(&ComposerEvent::DirectFileRefused {
                        id: 2,
                        name: "Moon phases.txt".into(),
                        reason: reason.into(),
                        limit: Some(limit),
                    }),
                "{reason}: no sentence"
            );
        }
    }

    /// Review (4873525472): a file refused for the message's limits is tried
    /// again on its own once another is removed, as its notice says.
    #[gpui_kit::test]
    fn a_file_over_the_limits_goes_once_another_is_removed(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
        let daemon = FakeDaemon::new();
        core_verdicts(&daemon, true);
        daemon.returns::<methods::DraftsGet>(Draft::default());
        models_by_chat(&daemon, LISTS);
        let tries: Arc<Mutex<u32>> = Arc::default();
        let counted = tries.clone();
        let uploader: Uploader = Arc::new(move |req: UploadRequest| {
            let refuse = req.name == "Moon phases.txt" && {
                let mut n = counted.lock().unwrap();
                *n += 1;
                *n == 1
            };
            let id = format!("direct-local:held-{}", req.name);
            Box::pin(async move {
                if refuse {
                    Err(UploadError {
                        message: "too many documents".into(),
                        retry: Retry::Manual,
                        wait: Duration::ZERO,
                        reason: Some("tooManyDocuments".into()),
                        limit: Some(1),
                    })
                } else {
                    uploaded(&id)
                }
            })
        });
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(uploader)).with_converter(None));
        open_chat(&store, "c-direct", cx);
        for name in ["Tide table.txt", "Moon phases.txt"] {
            let file = a_file(name);
            store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&file), cx));
            cx.run_until_parked();
        }
        let first = store.read_with(cx, |s, _| {
            assert!(s.attachments[1].failed());
            s.attachments[0].local_id
        });
        store.update(cx, |s, cx| s.remove_attachment(first, cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.attachments[0].on_device()));
        assert_eq!(*tries.lock().unwrap(), 2);
    }

    /// Review (4873525485): another Hermes connection asks the `@` model's
    /// verdict again; the one read of the last connection is not kept.
    #[gpui_kit::test]
    fn another_hermes_connection_asks_the_at_models_verdict_again(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", DIRECT])];
        let (daemon, store, _) = routed_store(LISTS, true, cx);
        open_chat(&store, "c-owui", cx);
        store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
        cx.run_until_parked();
        let asked_for = |daemon: &FakeDaemon| {
            daemon
                .calls::<methods::ComposerOptions>()
                .iter()
                .filter(|c| c["modelId"] == json!(DIRECT))
                .count()
        };
        let before = asked_for(&daemon);
        store.update(cx, |s, cx| s.hermes_connection_changed(cx));
        cx.run_until_parked();
        assert_eq!(asked_for(&daemon), before + 1);
        store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Device));
    }

    /// Review (4875467540 / 4875466506): a file refused for a Direct
    /// model's limits, with an Open WebUI model picked since, is not sent
    /// there when another file is removed: only Try Again sends it.
    #[gpui_kit::test]
    fn a_file_over_a_direct_models_limits_never_goes_up_on_its_own(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT, "kestrel"])];
        let daemon = FakeDaemon::new();
        core_verdicts(&daemon, true);
        daemon.returns::<methods::DraftsGet>(Draft::default());
        models_by_chat(&daemon, LISTS);
        selects_from(&daemon, LISTS[0].1);
        let asked: UploadLog = Arc::default();
        let log = asked.clone();
        let uploader: Uploader = Arc::new(move |req: UploadRequest| {
            log.lock().unwrap().push((req.name.clone(), req.to));
            let refuse = req.name == "Y.txt" && req.to == UploadTo::Device;
            let id = format!("held-{}", req.name);
            Box::pin(async move {
                if refuse {
                    Err(UploadError {
                        message: "too many documents".into(),
                        retry: Retry::Manual,
                        wait: Duration::ZERO,
                        reason: Some("tooManyDocuments".into()),
                        limit: Some(1),
                    })
                } else {
                    uploaded(&id)
                }
            })
        });
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(uploader)).with_converter(None));
        open_chat(&store, "c-direct", cx);
        for name in ["X.txt", "Y.txt"] {
            let file = a_file(name);
            store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&file), cx));
            cx.run_until_parked();
        }
        store.update(cx, |s, cx| s.select_model("kestrel", cx));
        cx.run_until_parked();
        let x = store.read_with(cx, |s, _| s.attachments[0].local_id);
        store.update(cx, |s, cx| s.remove_attachment(x, cx));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
        store.read_with(cx, |s, _| {
            let y = &s.attachments[0];
            assert_eq!(y.name, "Y.txt");
            assert!(y.can_retry(), "left out for Try Again");
        });
        // Try Again: the person sends it where the message goes now.
        let y = store.read_with(cx, |s, _| s.attachments[0].local_id);
        store.update(cx, |s, cx| s.retry_attachment(y, cx));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), vec!["Y.txt"]);
    }

    /// Review (4875467583): the `@` model's failed verdict read keeps its own
    /// retry when the selected model's read answers after it.
    #[gpui_kit::test]
    fn an_at_models_failed_verdict_is_asked_again_whatever_the_selected_one_does(
        cx: &mut TestAppContext,
    ) {
        const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", DIRECT])];
        let (daemon, store, _) = routed_store(LISTS, true, cx);
        open_chat(&store, "c-owui", cx);
        let failed_once: Arc<Mutex<bool>> = Arc::default();
        let failed = failed_once.clone();
        let answer = verdicts(Some(true));
        daemon.on::<methods::ComposerOptions>(move |params| {
            if params["modelId"] == json!(DIRECT) && !*failed.lock().unwrap() {
                *failed.lock().unwrap() = true;
                return Err(conduit_daemon::protocol::error("server.error", "down"));
            }
            answer(params)
        });
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| {
            s.add_paths(std::slice::from_ref(&notes), cx);
            // Both read: the `@` model's (fails), then the selected one's.
            s.set_mention(Some(model(DIRECT, "Direct")), cx);
            s.refresh_options(cx);
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Unknown));
        cx.executor().advance_clock(HERMES_FILES_RETRY);
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Device));
    }

    /// Review (4875553425): an `@` model's verdict read for one account is
    /// not used for the next: it is asked again.
    #[gpui_kit::test]
    fn an_at_models_verdict_is_asked_again_for_another_account(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("", &["kestrel", DIRECT])];
        let (daemon, store, _) = routed_store(LISTS, true, cx);
        store.update(cx, |s, cx| s.refresh_models(cx));
        cx.run_until_parked();
        let asked_for = |daemon: &FakeDaemon| {
            daemon
                .calls::<methods::ComposerOptions>()
                .iter()
                .filter(|c| c["modelId"] == json!(DIRECT))
                .count()
        };
        store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
        cx.run_until_parked();
        let first = asked_for(&daemon);
        store.update(cx, |s, cx| s.reset(cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
        cx.run_until_parked();
        assert_eq!(
            asked_for(&daemon),
            first + 1,
            "the last account's verdict was used"
        );
    }

    /// Review (4875607547): while the selected model's options are asked
    /// again, its last verdict is not used: a file waits, sent nowhere.
    #[gpui_kit::test]
    fn the_last_verdict_is_not_used_while_it_is_asked_again(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel"])];
        let (daemon, store, asked) = routed_store(LISTS, true, cx);
        open_chat(&store, "c-owui", cx);
        let held = daemon.hold::<methods::ComposerOptions>();
        store.update(cx, |s, cx| s.refresh_options(cx));
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert_eq!(s.files(), Files::Unknown));
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
        drop(held);
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), vec!["Tide table.txt"]);
    }

    /// Review (4873525451): a held file's chip says where it goes: the
    /// Direct connection it was held for, or Apple's on-device model, which
    /// keeps it on this Mac; its accessible label says the same.
    #[gpui_kit::test]
    fn a_held_files_chip_says_where_it_goes(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT]), ("c-apple", &[APPLE])];
        let l10n = crate::l10n::L10n::new("en");
        for (chat, want) in [
            (
                "c-direct",
                l10n.desktop_attachment_held_for("Routing probe"),
            ),
            ("c-apple", l10n.desktop_attachment_held_for_apple()),
        ] {
            let daemon = FakeDaemon::new();
            core_verdicts(&daemon, true);
            daemon.returns::<methods::DraftsGet>(Draft::default());
            daemon.on::<methods::ModelsList>(move |params| {
                let chat = params.get("chatId").and_then(|c| c.as_str()).unwrap_or("");
                let (id, capabilities) = if chat == "c-apple" {
                    (APPLE, json!(["apple_on_device"]))
                } else {
                    (DIRECT, json!([]))
                };
                Ok(json!({
                    "models": [{
                        "id": id,
                        "name": id,
                        "connection": "Routing probe",
                        "capabilities": capabilities,
                    }],
                    "selectedId": id,
                }))
            });
            let asked: UploadLog = Arc::default();
            let rpc = daemon.rpc();
            let store = cx.new(|_| {
                ComposerStore::new(rpc, Some(routed_uploader(asked.clone()))).with_converter(None)
            });
            let _ = LISTS;
            open_chat(&store, chat, cx);
            let notes = a_file("Tide table.txt");
            store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
            cx.run_until_parked();
            let goes = store.read_with(cx, |s, _| {
                let (name, apple) = s.held_destination(&s.attachments[0]).expect("held");
                crate::views::chat::composer::held_destination_text(&l10n, name.as_deref(), apple)
            });
            assert_eq!(goes, want, "{chat}");
            let label = crate::views::chat::composer::attachment_label(
                "Tide table.txt",
                &l10n.desktop_attachment_held_until_sent(),
                Some(&goes),
            );
            assert!(label.ends_with(&want), "{label}");
        }
    }

    /// [`routed_store`] whose uploads each wait for their gate.
    fn gated_routed_store(
        lists: &'static [(&'static str, &'static [&'static str])],
        cx: &mut TestAppContext,
    ) -> (FakeDaemon, Entity<ComposerStore>, UploadLog, Gates) {
        let daemon = FakeDaemon::new();
        core_verdicts(&daemon, true);
        daemon.returns::<methods::DraftsGet>(Draft::default());
        models_by_chat(&daemon, lists);
        let asked: UploadLog = Arc::default();
        let gates: Gates = Arc::default();
        let rpc = daemon.rpc();
        let uploader = gated_uploader(asked.clone(), gates.clone());
        let store = cx.new(|_| ComposerStore::new(rpc, Some(uploader)).with_converter(None));
        (daemon, store, asked, gates)
    }

    fn released(daemon: &FakeDaemon) -> Vec<String> {
        daemon
            .calls::<methods::FilesReleaseHeld>()
            .iter()
            .flat_map(|c| c["ids"].as_array().cloned().unwrap_or_default())
            .filter_map(|id| id.as_str().map(str::to_string))
            .collect()
    }

    /// An upload for one Direct model that lands after the message moved to
    /// another is judged against where it goes now: the copy is let go and
    /// the file held again for the new model, never kept for the old.
    #[gpui_kit::test]
    fn a_late_upload_for_another_direct_model_is_held_again_for_this_one(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT, APPLE])];
        let (daemon, store, asked, gates) = gated_routed_store(LISTS, cx);
        let targets = direct_targets(&store);
        open_chat(&store, "c-direct", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.set_mention(Some(model(APPLE, "Apple")), cx));
        cx.run_until_parked();
        let first = gates.lock().unwrap().remove(0);
        let _ = first.send(uploaded("direct-local:held-for-direct"));
        cx.run_until_parked();
        assert_eq!(released(&daemon), ["direct-local:held-for-direct"]);
        assert_eq!(sent_to(&asked, UploadTo::Device).len(), 2);
        let models: Vec<String> = targets
            .lock()
            .unwrap()
            .iter()
            .map(|t| t.model.clone())
            .collect();
        assert_eq!(models, [DIRECT, APPLE]);
    }

    /// A daemon that started again holds none of the files the last one
    /// held: each is held again from the composer's own copy.
    #[gpui_kit::test]
    fn files_held_on_this_computer_are_held_again_after_a_reconnect(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
        let (_daemon, store, asked) = routed_store(LISTS, true, cx);
        open_chat(&store, "c-direct", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::Device).len(), 1);
        store.update(cx, |s, cx| s.reconnected(cx));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::Device).len(), 2);
        store.read_with(cx, |s, _| assert!(s.attachments[0].on_device()));
    }

    /// A chat that takes its server id keeps its draft's files: the `@`
    /// model's verdict is asked again for the new id, and a file held for
    /// the old id is held again for the new one.
    #[gpui_kit::test]
    fn a_chat_moved_to_its_server_id_keeps_its_files_placed(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[
            ("local:tides", &["kestrel", DIRECT]),
            ("c-tides", &["kestrel", DIRECT]),
        ];
        let (daemon, store, asked) = routed_store(LISTS, true, cx);
        let targets = direct_targets(&store);
        open_chat(&store, "local:tides", cx);
        store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
        cx.run_until_parked();
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| s.rekey_chat("local:tides", "c-tides", cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.files(), Files::Device);
            assert!(s.attachments[0].on_device());
            assert!(!s.uploading(), "Send waits");
        });
        assert_eq!(released(&daemon), ["direct-local:held-Tide table.txt"]);
        assert_eq!(sent_to(&asked, UploadTo::Device).len(), 2);
        let chats: Vec<Option<String>> = targets
            .lock()
            .unwrap()
            .iter()
            .map(|t| t.chat.clone())
            .collect();
        assert_eq!(
            chats,
            [Some("local:tides".to_string()), Some("c-tides".to_string())]
        );
    }

    /// A file removed while it is being held: the copy the daemon ends up
    /// holding is let go once its upload answers.
    #[gpui_kit::test]
    fn a_file_removed_while_being_held_is_let_go_once_held(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT])];
        let (daemon, store, _, gates) = gated_routed_store(LISTS, cx);
        open_chat(&store, "c-direct", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        let id = store.read_with(cx, |s, _| s.attachments[0].local_id);
        store.update(cx, |s, cx| s.remove_attachment(id, cx));
        cx.run_until_parked();
        assert!(released(&daemon).is_empty());
        let gate = gates.lock().unwrap().remove(0);
        let _ = gate.send(uploaded("direct-local:held-gone"));
        cx.run_until_parked();
        assert_eq!(released(&daemon), ["direct-local:held-gone"]);
    }

    /// A file added before the chat's own models answer is held, and Send
    /// waits; once they name a Direct model it is held on this computer,
    /// never uploaded. Another model named for the message lets the daemon
    /// go of it and leaves it out; Try Again sends it where the message
    /// goes now.
    #[gpui_kit::test]
    fn a_file_held_while_models_load_stays_on_this_computer_for_a_direct_model(
        cx: &mut TestAppContext,
    ) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT, "kestrel"])];
        let (daemon, store, asked) = routed_store(LISTS, true, cx);
        let seen = events(&store, cx);
        let held = daemon.hold::<methods::ModelsList>();
        open_chat(&store, "c-direct", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.attachments.len(), 1);
            assert!(s.attachments[0].waiting(), "shown waiting for the model");
            assert!(s.uploading(), "Send waits while it is held");
        });
        drop(held);
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
        assert_eq!(sent_to(&asked, UploadTo::Device), vec!["Tide table.txt"]);
        store.read_with(cx, |s, _| assert!(s.attachments[0].on_device()));
        // `@` an Open WebUI model: let go on the daemon, and left out.
        store.update(cx, |s, cx| {
            s.set_mention(Some(model("kestrel", "Kestrel")), cx)
        });
        cx.run_until_parked();
        let released = daemon.calls::<methods::FilesReleaseHeld>();
        assert_eq!(released.len(), 1);
        assert_eq!(
            released[0]["ids"],
            json!(["direct-local:held-Tide table.txt"])
        );
        store.read_with(cx, |s, _| {
            let a = &s.attachments[0];
            assert_eq!(a.refusal(), Some(Refusal::NotYetForModel));
            assert!(a.can_retry());
            assert!(s.send_blocked());
        });
        // Said as what it is, never as a failure to attach.
        let about_files: Vec<_> = seen
            .lock()
            .unwrap()
            .iter()
            .filter(|e| {
                matches!(
                    e,
                    ComposerEvent::AttachmentFailed { .. }
                        | ComposerEvent::LeftOutForAnotherModel { .. }
                )
            })
            .cloned()
            .collect();
        assert_eq!(
            about_files,
            vec![ComposerEvent::LeftOutForAnotherModel {
                id: 1,
                name: "Tide table.txt".into()
            }]
        );
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), Vec::<String>::new());
        // Try Again: it goes where the message goes now.
        let id = store.read_with(cx, |s, _| s.attachments[0].local_id);
        store.update(cx, |s, cx| s.retry_attachment(id, cx));
        cx.run_until_parked();
        assert_eq!(sent_to(&asked, UploadTo::OpenWebUi), vec!["Tide table.txt"]);
    }

    /// A file uploaded to Open WebUI for an Open WebUI model never rides
    /// along to a Direct, LibreChat or Hermes model chosen after: it is left
    /// out, shown as such (Send waits until it is removed), nothing more is
    /// uploaded, and it is attached again as it was once the message goes
    /// to Open WebUI again. (It stays on the Open WebUI server it went to.)
    #[gpui_kit::test]
    fn an_open_webui_file_never_rides_along_to_another_backend(cx: &mut TestAppContext) {
        const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", DIRECT])];
        let (_daemon, store, asked) = routed_store(LISTS, true, cx);
        open_chat(&store, "c-owui", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        let on_server = vec!["owui-Tide table.txt".to_string()];
        store.read_with(cx, |s, _| assert_eq!(s.file_ids(), on_server));
        for named in [DIRECT, APPLE, LIBRECHAT, "hermes:agent:default"] {
            store.update(cx, |s, cx| s.set_mention(Some(model(named, named)), cx));
            cx.run_until_parked();
            store.read_with(cx, |s, _| {
                assert!(s.file_ids().is_empty(), "{named}: the file rode along");
                assert!(s.send_blocked(), "{named}: Send went without it");
                let a = &s.attachments[0];
                assert_eq!(a.refusal(), Some(Refusal::OpenWebUiOnly), "{named}");
                assert!(!a.can_retry(), "{named}: Try Again would upload it again");
            });
            store.update(cx, |s, cx| s.set_mention(None, cx));
            cx.run_until_parked();
            store.read_with(cx, |s, _| {
                assert_eq!(s.file_ids(), on_server, "{named}: not attached again");
                assert!(!s.send_blocked());
            });
        }
        assert_eq!(asked.lock().unwrap().len(), 1, "uploaded more than once");
    }

    /// An Open WebUI upload that answers after the message turned to a
    /// Direct model is left out too, and attached again as it was once the
    /// message goes to Open WebUI again.
    #[gpui_kit::test]
    fn an_open_webui_upload_answering_after_a_switch_is_left_out(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DraftsGet>(Draft::default());
        models_by_chat(&daemon, &[("c-owui", &["kestrel", DIRECT])]);
        let answer: Arc<Mutex<Option<futures::channel::oneshot::Receiver<()>>>> = Arc::default();
        let (go, wait) = futures::channel::oneshot::channel::<()>();
        *answer.lock().unwrap() = Some(wait);
        let uploader: Uploader = {
            let answer = answer.clone();
            Arc::new(move |_req: UploadRequest| {
                let wait = answer.lock().unwrap().take().unwrap();
                Box::pin(async move {
                    let _ = wait.await;
                    uploaded("owui-late")
                })
            })
        };
        let rpc = daemon.rpc();
        let store = cx.new(|_| ComposerStore::new(rpc, Some(uploader)).with_converter(None));
        open_chat(&store, "c-owui", cx);
        let notes = a_file("Tide table.txt");
        store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| assert!(s.uploading()));
        store.update(cx, |s, cx| s.set_mention(Some(model(DIRECT, "Direct")), cx));
        go.send(()).unwrap();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.attachments[0].refusal(), Some(Refusal::OpenWebUiOnly));
            assert!(s.send_blocked());
        });
        store.update(cx, |s, cx| s.set_mention(None, cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert_eq!(s.file_ids(), vec!["owui-late".to_string()])
        });
    }

    /// The pick's answer (`models.select`): the chat's list with the picked
    /// model selected.
    fn selects_from(daemon: &FakeDaemon, ids: &'static [&'static str]) {
        daemon.on::<methods::ModelsSelect>(move |params| {
            let models: Vec<_> = ids.iter().map(|id| json!({"id": id, "name": id})).collect();
            Ok(json!({"models": models, "selectedId": params.get("id")}))
        });
    }

    /// Review round 1 (4868353807): a file on Open WebUI picked away from
    /// (to a Direct, Apple or LibreChat model) is never carried there: while
    /// the pick is out it waits and no send takes it; once the core's verdict
    /// for the new model is in, it is left out.
    #[gpui_kit::test]
    fn an_open_webui_file_waits_while_another_model_is_picked_then_is_left_out(
        cx: &mut TestAppContext,
    ) {
        const LISTS: &[(&str, &[&str])] = &[("c-owui", &["kestrel", DIRECT, APPLE, LIBRECHAT])];
        for picked in [DIRECT, APPLE, LIBRECHAT] {
            let (daemon, store, asked) = routed_store(LISTS, true, cx);
            selects_from(&daemon, LISTS[0].1);
            open_chat(&store, "c-owui", cx);
            let notes = a_file("Tide table.txt");
            store.update(cx, |s, cx| s.add_paths(std::slice::from_ref(&notes), cx));
            cx.run_until_parked();
            let answer = daemon.hold::<methods::ModelsSelect>();
            store.update(cx, |s, cx| s.select_model(picked, cx));
            cx.run_until_parked();
            // While the pick is out the core has not placed the file: it
            // waits, and nothing is sent with it.
            store.update(cx, |s, cx| {
                assert_eq!(s.files(), Files::Unknown, "{picked}");
                assert!(s.uploading(), "{picked}: Send goes");
                assert!(s.take_turn(vec![], cx).is_none(), "{picked}: sent");
                assert_eq!(s.attachments.len(), 1, "{picked}: dropped");
            });
            drop(answer);
            cx.run_until_parked();
            store.read_with(cx, |s, _| {
                assert_eq!(s.attachments[0].refusal(), Some(Refusal::OpenWebUiOnly));
            });
            assert_eq!(asked.lock().unwrap().len(), 1, "{picked}");
        }
    }

    /// Review round 1 (4868353817): a file from the server, picked while
    /// the chat's models load, is the server's: left out once they name
    /// another backend's model, never sent there.
    #[gpui_kit::test]
    fn a_server_file_picked_while_models_load_is_left_out_for_another_backend(
        cx: &mut TestAppContext,
    ) {
        const LISTS: &[(&str, &[&str])] = &[("c-direct", &[DIRECT, "kestrel"])];
        let (daemon, store, asked) = routed_store(LISTS, true, cx);
        let loading = daemon.hold::<methods::ModelsList>();
        open_chat(&store, "c-direct", cx);
        store.update(cx, |s, cx| {
            s.add_server_file(
                &ServerFile {
                    id: "f9".into(),
                    name: "budget.csv".into(),
                    size: Some(2048),
                    content_type: None,
                    updated_at_ms: None,
                },
                cx,
            )
        });
        drop(loading);
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            assert_eq!(s.attachments[0].refusal(), Some(Refusal::OpenWebUiOnly));
            assert!(s.file_ids().is_empty());
            assert!(s.take_turn(vec![], cx).is_none());
        });
        assert!(asked.lock().unwrap().is_empty());
    }
}
