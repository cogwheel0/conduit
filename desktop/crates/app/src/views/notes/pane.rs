//! A note's pane: its title, the editor ([`NoteEditor`]), and what the
//! phone's note editor offers around it.
//!
//! * **Autosave.** An edit is saved after a pause (the phone's 800 ms), at
//!   once when the editor loses focus, before a page switch or an AI
//!   action, when the note is left, and before Conduit quits. The footer
//!   says Edited, Saving… or Saved, with the word and character counts.
//!   Saves go to the page shown, with the page as last loaded as the base
//!   of the phone's file-link merge (`notes.save` `baseOps`), so a
//!   recording attached meanwhile is kept.
//! * **Refusals.** A save the server refuses because the account may no
//!   longer edit the note, or because the page was removed elsewhere,
//!   keeps the text read-only in place with Save as My Own Note and
//!   Discard Changes, the phone's choices. So do words that were stored
//!   before the server could refuse them (`NoteDetail.unsentDraft`), each
//!   time the note is open. A note deleted elsewhere is not
//!   refused: the daemon keeps the text as a new note
//!   (`NoteDetail.recoveredFrom`), and the pane says so.
//! * **Read-only notes** (shared with the account to read) say who shared
//!   them and cannot be edited.
//! * **Pages** (Open WebUI 0.12.5): the toolbar's Pages menu shows another
//!   page; adding, renaming and moving pages is done on the web.
//! * **Attachments**: Attach File… (or a drop) uploads files and links
//!   them; a file the note links is a card in the text (Quick Look,
//!   Download, Transcribe for a recording, Remove); files an older server
//!   keeps in a list show under the text.
//! * **Recordings**: Record Audio records through dictation's voice engine; the
//!   daemon keeps the file until the server has it, then attaches it (the
//!   core's controller). Recordings not attached yet show with their
//!   state, Try Again and Remove.
//! * **Dictation** writes into the text at the caret (the dictation engine), each
//!   update replacing the run before, as the phone's.
//! * **AI**: Generate Title and Enhance Note ask the model selected for
//!   chats (`notes.generateTitle`, `notes.enhance`); an enhancement can be
//!   undone (⌘Z).
//! * **Find** (⌘F, ⌘G, ⇧⌘G) searches the note's text.

use std::rc::Rc;
use std::time::{Duration, Instant};

use conduit_components::ActiveConduitTheme as _;
use conduit_components::announce::{Priority, live_text};
use conduit_components::assets::{IconName, icon};
use conduit_components::strings::ActiveStrings as _;
use conduit_components::theme::ConduitTheme;
use conduit_components::views::kit::{
    Button, ClickHandler, IconButton, bare_input, field_frame, raised_fill,
};
use conduit_daemon::RpcError;
use conduit_protocol::{
    ErrorCode, NoteAi, NoteAttach, NoteDetach, NoteDetail, NoteFile, NoteOpen, NotePageDto,
    NoteRecordingAdd, NoteRecordingDto, NoteRecordingRef, NoteRecordingState, NoteRef, NoteSave,
    NoticeLevel, events, methods,
};
use gpui_kit::component::input::{Enter, InputEvent, InputState, Textarea, TextareaState};
use gpui_kit::component::native_menu::NativeMenu;
use gpui_kit::prelude::*;
use gpui_kit::{
    Action, AnyElement, App, AsyncApp, ClickEvent, Context, Entity, EventEmitter, ExternalPaths,
    FocusHandle, Focusable as _, FontWeight, Role, SharedString, Subscription, Task, WeakEntity,
    Window, div, px, relative,
};
use serde_json::Value;

use super::audio::{AudioSource, NoteAudio, PlayerWords};
use super::doc::{BlockKind, Doc, FileLink, Mark};
use super::editor::{CardLabels, EditorEvent, FileAction, NoteEditor};
use super::element::is_audio;
use super::recorder::{Phase as RecordPhase, Recorder, RecorderEvent};
use crate::actions::{FindInChat, FindNext, FindPrevious, StopGenerating};
use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::{SheetSpec, present_sheet};
use crate::stores::Stores;
use crate::stores::composer::DraftsRead;
use crate::stores::connection::ConnectionEvent;
use crate::stores::dictation::{DictationEvent, DictationStore, Phase as DictationPhase};
use crate::stores::files::{FileRef, OpenWith, stage_file};
use crate::stores::rpc::Rpc;
use crate::voice::InputOverride;

/// Builds a toolbar button's menu when it is clicked.
type MenuBuilder = Rc<dyn Fn(&mut Window, &mut App) -> NativeMenu>;

/// The note pane's key context (⌘N is New Note in it).
pub const NOTE_PANE_CONTEXT: &str = "NotePane";

/// How long after the last writing in a page a change made elsewhere is shown
/// in it.
const NOTE_REST: Duration = Duration::from_secs(30);
/// The pause after an edit before it is saved (the phone's).
const SAVE_DELAY: Duration = Duration::from_millis(800);
/// A failed save is tried again after this.
const RETRY_DELAY: Duration = Duration::from_secs(5);
/// A failed save tried again while Quit waits (well within its 3 s).
const QUIT_RETRY_DELAY: Duration = Duration::from_secs(1);

/// What a recording's transcript was asked for: the card it follows, on
/// the page shown then.
struct Transcription {
    block: Option<u64>,
    page: u64,
}
/// The longest a page change waits for a dictation's last words.
const RUN_END_WAIT: Duration = Duration::from_secs(3);
/// The text column's widest.
const COLUMN: f32 = 720.;

/// How much of its lower edge the status line takes, with its button.
pub const FOOTER: f32 = 40.;

/// The pane's commands from its toolbar menus (AI, More, Pages, Format).
#[derive(Clone, Debug, PartialEq, Action)]
#[action(namespace = conduit_notes, no_json)]
pub struct PaneCommand {
    pub note_id: String,
    pub command: Command,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Command {
    GenerateTitle,
    Enhance,
    ShowPage(String),
    Style(BlockKind),
    AttachFile,
    RecordAudio,
    Dictate,
}

#[derive(Clone, Debug, PartialEq)]
pub enum PaneEvent {
    /// Nothing is waiting to be saved now.
    Settled,
    /// The pane shows note `to` now, not `from`: the note was deleted
    /// elsewhere and its text kept as `to`, or the server created a note
    /// made here (a `local:` id) as `to`.
    Moved { from: String, to: String },
}

#[derive(Clone, Debug, PartialEq)]
pub enum Load {
    Loading,
    Ready,
    /// No such note (deleted elsewhere, with nothing unsaved here).
    Missing,
    /// Not on this device, and its server was not reached: nobody knows
    /// whether there is such a note.
    NotHere,
    Failed(String),
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SaveState {
    Saved,
    Edited,
    Saving,
    Failed,
}

/// Why the text cannot be saved where it was.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
    /// The account may no longer edit the note.
    ReadOnly,
    /// The page was removed elsewhere.
    PageMissing,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AiAction {
    Title,
    Enhance,
}

/// A dictation into the text: where its run starts (flat bytes) and how
/// long it is now.
struct DictationRun {
    anchor: usize,
    len: usize,
    started: bool,
    /// The editor's revision after the run's own last change: any other
    /// edit (typing while dictating) ends the run, so its next words never
    /// replace a range that has moved.
    revision: u64,
}

/// ⌘K's address field.
struct LinkPrompt {
    input: Entity<InputState>,
    current: Option<String>,
}

pub struct NotePane {
    stores: Stores,
    rpc: Rpc,
    id: String,
    pub detail: Option<NoteDetail>,
    pub load: Load,
    pub editor: Entity<NoteEditor>,
    pub title: Entity<TextareaState>,
    pub page_id: String,
    /// The page as last shown here from the store, or saved from here, with
    /// the files it gained since ([`with_files`]). Never a text that an
    /// answer brought and the editor doesn't show: conduitd keeps what is
    /// stored in its place now, and takes `saved_title` for the title shown.
    base_ops: Vec<Value>,
    /// What the server holds now, as far as this pane knows: the dirty
    /// check's baseline.
    saved_ops: Vec<Value>,
    saved_title: String,
    pub save: SaveState,
    pub refused: Option<Refusal>,
    /// The refused draft's choices were offered (Save as My Own Note, Show
    /// Draft): once per refusal.
    pub refusal_offered: bool,
    /// A deleted note's text was kept as this new note.
    pub recovered: bool,
    still: Still,
    format_bar_shown: bool,
    copy: ConflictCopy,
    pub recordings: Vec<NoteRecordingDto>,
    pub ai: Option<AiAction>,
    pub dictation: Entity<DictationStore>,
    /// What this note's messages about dictation and recordings are about
    /// ([`crate::stores::toasts::Toast::about`]): the note it was opened as,
    /// so opened again it takes back what was said of it, and no other's.
    microphone: String,
    run: Option<DictationRun>,
    pub recorder: Option<Entity<Recorder>>,
    /// What records instead of the microphone (a dev build's WAV; the E2E).
    pub record_input: Option<InputOverride>,
    /// Find in Note's field, while open.
    pub find: Option<Entity<InputState>>,
    link: Option<LinkPrompt>,
    focus: FocusHandle,
    focus_body: bool,
    leaving: bool,
    /// The account signed in when the note opened: the only one its text
    /// is saved under.
    opened_under: Option<String>,
    /// Who had it then ([`DraftsRead::person_of`]).
    person: u64,
    /// conduitd refused the text because another account is active now: it
    /// stays here, unsaved, and is saved once [`Self::opened_under`] is
    /// active again (never under the other account).
    held_for_account: bool,
    /// Counts page loads asked for: an answer for a page (a load, a
    /// refresh, an upload or a file taken out) applies only while no other
    /// page was asked for since.
    page_asked: u64,
    /// Another page is being read over the one shown: the shown one takes
    /// no typing and no refresh until the asked page's answer is in.
    page_loading: bool,
    saving_rev: Option<(u64, String)>,
    save_again: bool,
    waiters: Vec<futures::channel::oneshot::Sender<()>>,
    /// Quit waits on these: told once nothing is saving and no recording,
    /// dictation or recording hand-off is still on its way.
    quit_waiters: Vec<futures::channel::oneshot::Sender<()>>,
    /// A failed save waits to be tried again ([`Self::retry_after`]).
    retrying: bool,
    /// Recordings sent to conduitd (`notes.addRecording`) not answered yet.
    recordings_out: u32,
    /// Recordings held until their own account is active.
    recordings_held: Vec<recordings::Recording>,
    /// The account a recording was stored for while another was active: the
    /// waiting recordings shown are from before it.
    recordings_unread: Option<String>,
    /// The note was deleted here: nothing of it is kept any more.
    discarded: bool,
    /// Counts this pane's saves that landed: a refresh asked before one is
    /// older than what the server holds (a title saved meanwhile).
    saves_landed: u64,
    /// Counts refreshes asked for: only the newest one's answer is taken.
    refresh_asked: u64,
    /// Told when the dictation run ends (its last words are in): a page
    /// change waits for them.
    run_waiters: Vec<futures::channel::oneshot::Sender<()>>,
    last_own_save: Option<Instant>,
    /// When somebody last wrote in the text or the title shown.
    written_at: Option<Instant>,
    /// The note is read again once it has rested.
    awaiting_rest: bool,
    /// Saves wait (the E2E).
    hold: bool,
    /// The note's player: its recordings play in the note.
    pub audio: Entity<NoteAudio>,
    _debounce: Option<Task<()>>,
    _subscriptions: Vec<Subscription>,
}

mod conflict_copy;
mod find_bar;

use conflict_copy::ConflictCopy;

impl EventEmitter<PaneEvent> for NotePane {}

impl NotePane {
    pub fn new(
        stores: Stores,
        id: String,
        focus_body: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let l = cx.l10n().clone();
        let rpc = stores.connection.read(cx).rpc();
        let microphone = format!("note-microphone:{id}");
        let audio = cx.new(|_| NoteAudio::new());
        let editor = cx.new(|cx| {
            let mut e = NoteEditor::new(window, cx);
            e.set_audio(audio.clone(), cx);
            label_editor(&mut e, &l);
            e
        });
        let title = cx.new(|cx| {
            // It wraps, so a long title stays in the text's column; no line
            // break goes in (see the title's Enter and paste handlers).
            TextareaState::new(window, cx)
                .auto_grow(1, 6)
                .placeholder(l.desktop_note_title_placeholder())
        });
        let dictation = {
            let connection = stores.connection.clone();
            let about = microphone.clone();
            cx.new(|cx| {
                let mut d = DictationStore::for_connection(connection, cx);
                d.silence_about = Some(about);
                d.set_input(InputOverride::current());
                d
            })
        };
        let subscriptions = vec![
            cx.subscribe_in(&editor, window, |this, _, e: &EditorEvent, window, cx| {
                this.on_editor(e, window, cx)
            }),
            cx.subscribe_in(&title, window, |this, _, e: &InputEvent, _, cx| match e {
                InputEvent::Change => this.edited(cx),
                InputEvent::Blur => this.save_now(cx),
                _ => {}
            }),
            cx.subscribe_in(&dictation, window, |this, _, e: &DictationEvent, _, cx| {
                this.on_dictation(e, cx)
            }),
            cx.observe(&dictation, |_, _, cx| cx.notify()),
            // Another window or app is in front: what is unsaved goes, as when
            // the note is left.
            cx.observe_window_activation(window, |this, window, cx| {
                if !window.is_window_active() {
                    this.save_now(cx);
                }
            }),
            // A draft or a recording held for its account is saved once that
            // account is active again.
            cx.observe(&stores.accounts, |this: &mut Self, accounts, cx| {
                let active = accounts.read(cx).active().map(|a| a.id.clone());
                // Another account in charge: a recording started under the
                // last one stops (the one held-recording check).
                this.playable_changed(cx);
                if active.is_none() {
                    this.settle_for_quit(cx);
                    return;
                }
                if this.recordings_unread == active {
                    this.recordings_unread = None;
                    this.refresh_recordings(cx);
                }
                let draft = this.held_for_account && active == this.opened_under;
                if draft || this.recordings_held.iter().any(|r| r.account == active) {
                    this.held_for_account &= !draft;
                    this.save_now(cx);
                }
                this.settle_for_quit(cx);
            }),
            cx.observe(&audio, |_, _, cx| cx.notify()),
            cx.subscribe_in(&stores.connection, window, |this, _, e, window, cx| {
                if matches!(e, ConnectionEvent::Reachable) && this.load == Load::NotHere {
                    this.read_again(window, cx);
                }
                if let ConnectionEvent::Daemon(event) = e
                    && let conduit_protocol::Event::NotesChanged(changed) = event.as_ref()
                    && changed.note_id.as_ref().is_none_or(|n| *n == this.id)
                {
                    // Its recordings only when the change names this note.
                    if changed.note_id.is_some() {
                        this.refresh_recordings(cx);
                    }
                    this.changed_elsewhere(cx);
                }
            }),
        ];
        stores.connection.update(cx, |c, _| {
            c.subscribe("note-pane", &[events::NOTES_CHANGED], vec![])
        });
        let opened_under = stores.accounts.read(cx).active().map(|a| a.id.clone());
        let person = DraftsRead::person_of(opened_under.as_deref(), cx);
        let mut this = Self {
            stores,
            rpc,
            id,
            detail: None,
            load: Load::Loading,
            editor,
            title,
            page_id: "main".into(),
            base_ops: vec![],
            saved_ops: vec![],
            saved_title: String::new(),
            save: SaveState::Saved,
            refused: None,
            refusal_offered: false,
            recovered: false,
            still: Still::default(),
            format_bar_shown: false,
            copy: ConflictCopy::default(),
            recordings: vec![],
            ai: None,
            dictation,
            microphone,
            run: None,
            recorder: None,
            record_input: InputOverride::current(),
            find: None,
            link: None,
            focus: cx.focus_handle(),
            focus_body,
            leaving: false,
            opened_under,
            person,
            held_for_account: false,
            page_asked: 0,
            page_loading: false,
            saving_rev: None,
            save_again: false,
            waiters: vec![],
            quit_waiters: vec![],
            retrying: false,
            recordings_out: 0,
            recordings_held: vec![],
            recordings_unread: None,
            discarded: false,
            saves_landed: 0,
            refresh_asked: 0,
            run_waiters: vec![],
            last_own_save: None,
            written_at: None,
            awaiting_rest: false,
            hold: false,
            audio,
            _debounce: None,
            _subscriptions: subscriptions,
        };
        this.open_page(None, window, cx);
        this
    }

    pub fn note_id(&self) -> &str {
        &self.id
    }

    pub fn shows(&self, id: &str) -> bool {
        self.id == id
    }

    fn l(&self, cx: &App) -> L10n {
        cx.l10n().clone()
    }

    /// The note may be edited here: loaded, the account may edit it, and
    /// nothing was refused.
    pub fn editable(&self) -> bool {
        self.load == Load::Ready
            && !self.page_loading
            && self.refused.is_none()
            && self.detail.as_ref().is_some_and(|d| d.summary.can_edit)
            && self.ai != Some(AiAction::Enhance)
    }

    /// The keyboard goes into the note's text (Return beside it in the
    /// list column).
    pub fn focus_text(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let focus = self.editor.read(cx).focus.clone();
        window.focus(&focus, cx);
    }

    /// Whether the note was read and its text is shown.
    pub fn loaded(&self) -> bool {
        self.load == Load::Ready
    }

    /// The note's title as shown (its region's name for VoiceOver).
    pub fn shown_title(&self, cx: &App) -> String {
        self.resolved_title(cx)
    }

    fn resolved_title(&self, cx: &App) -> String {
        let typed = self.title.read(cx).value().trim().to_string();
        if typed.is_empty() {
            cx.l10n().untitled()
        } else {
            typed
        }
    }

    /// Whether the text or title differs from what was saved.
    pub fn dirty(&self, cx: &App) -> bool {
        self.load == Load::Ready
            && (self.editor.read(cx).ops() != self.saved_ops
                || self.resolved_title(cx) != self.saved_title)
    }

    /// Still saving, something to save (a failed save's retry too), a
    /// recording or dictation still to come in or on its way to conduitd, or
    /// a draft or recording held for its account.
    pub fn is_busy(&self) -> bool {
        self.saving_rev.is_some()
            || self._debounce.is_some()
            || self.recorder.is_some()
            || self.run.is_some()
            || self.recordings_out > 0
            || !self.recordings_held.is_empty()
            || self.held_for_account
    }

    /// The account the note was opened under is the active one (true when
    /// it opened with none known).
    pub fn account_active(&self, cx: &App) -> bool {
        let accounts = self.stores.accounts.read(cx);
        // An account change in flight: not this account yet (conduitd may
        // be on the next one before this window hears).
        if accounts.busy.is_some() {
            return false;
        }
        let Some(opened) = &self.opened_under else {
            return true;
        };
        accounts.active().map(|a| &a.id) == Some(opened)
    }

    /// The account the note was opened under is the active one (true when
    /// it opened with none known), even while an account change is in
    /// flight: the pane's own account may take it back.
    pub fn opened_under_active(&self, cx: &App) -> bool {
        let Some(opened) = &self.opened_under else {
            return true;
        };
        self.stores.accounts.read(cx).active().map(|a| &a.id) == Some(opened)
    }

    /// Who had the account as the note was opened has it still.
    pub fn is_the_same_persons(&self, cx: &App) -> bool {
        DraftsRead::person_of(self.opened_under.as_deref(), cx) == self.person
    }

    /// A refused text that only this pane holds.
    pub fn has_refused_draft(&self) -> bool {
        self.refused.is_some() && !self.draft_stored()
    }

    /// The refused text is stored here: opened again, the note offers it again.
    pub(super) fn draft_stored(&self) -> bool {
        self.detail.as_ref().is_some_and(|d| d.unsent_draft)
    }

    /// The title of a draft that could not be saved where it was.
    pub fn refused_draft(&self) -> Option<String> {
        self.has_refused_draft().then(|| {
            self.detail
                .as_ref()
                .map(|d| d.summary.title.clone())
                .unwrap_or_default()
        })
    }

    // ── Loading ─────────────────────────────────────────────────────────

    /// Asks again for the page that could not be read.
    fn read_again(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.set_load(Load::Loading, cx);
        let page = self.page_id.clone();
        self.open_page(Some(page), window, cx);
    }

    /// Reads page `page` (the main page when None) and shows it.
    fn open_page(&mut self, page: Option<String>, window: &mut Window, cx: &mut Context<Self>) {
        // The page shown takes no typing until the next one is in: its words
        // would be replaced by it.
        if self.load == Load::Ready {
            self.editor.update(cx, |e, cx| e.set_read_only(true, cx));
            self.page_loading = true;
        }
        self.page_asked += 1;
        let asked = self.page_asked;
        let call = self.rpc.call::<methods::NotesGet>(&NoteOpen {
            id: self.id.clone(),
            page_id: page,
            newest: false,
            account_id: None,
        });
        cx.spawn_in(window, async move |this, cx| {
            let result = call.await;
            let _ = this.update_in(cx, |this, window, cx| match result {
                // A later page was asked for: this answer is old.
                _ if this.page_asked != asked => {}
                Ok(found) => {
                    this.page_loading = false;
                    match found.note {
                        Some(detail) => this.show_detail(detail, true, window, cx),
                        None => {
                            this.set_load(Load::Missing, cx);
                            cx.notify();
                        }
                    }
                }
                Err(e) => {
                    this.page_loading = false;
                    log::warn!("notes.get: {e}");
                    let load = match e.code.as_str() {
                        "net.offline" => Load::NotHere,
                        _ => Load::Failed(e.to_string()),
                    };
                    this.set_load(load, cx);
                    cx.notify();
                }
            });
        })
        .detach();
    }

    /// Shows `detail` in the editor: the title, the page's text, whether
    /// it may be edited. `fresh`: a newly opened note or page (undo starts
    /// again).
    fn show_detail(
        &mut self,
        detail: NoteDetail,
        fresh: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let title = detail.summary.title.clone();
        self.title
            .update(cx, |t, cx| t.set_value(title.clone(), window, cx));
        let doc = Doc::from_ops(&detail.ops);
        let read_only = !detail.summary.can_edit;
        self.editor.update(cx, |e, cx| {
            e.set_doc(doc, true, cx);
            e.set_read_only(read_only, cx);
        });
        if self.page_id != detail.page_id {
            self.still.another_page();
        }
        self.page_id = detail.page_id.clone();
        self.written_at = None;
        self.base_ops = detail.ops.clone();
        self.saved_ops = self.editor.read(cx).ops();
        self.saved_title = if title.trim().is_empty() {
            cx.l10n().untitled()
        } else {
            title.trim().to_string()
        };
        self.recovered |= detail.recovered_from.is_some();
        self.follow_id(&detail.summary.id, cx);
        self.copy.named(&detail);
        self.set_stored_draft(&detail);
        self.detail = Some(detail);
        self.set_load(Load::Ready, cx);
        if fresh {
            self.refresh_recordings(cx);
            if self.focus_body && !read_only {
                self.focus_body = false;
                let focus = self.editor.read(cx).focus.clone();
                window.focus(&focus, cx);
            }
        }
        cx.notify();
    }

    /// `notes.changed` for this note (or all notes): the text is read again
    /// when nothing here is waiting to be saved; the recordings always. A
    /// page somebody just wrote in stays as it is until it has rested: written
    /// on in, its next save names what it shows, and conduitd keeps the other
    /// text in a conflict copy.
    fn changed_elsewhere(&mut self, cx: &mut Context<Self>) {
        // Nor is a change that comes while a save is out dropped.
        let saving = self.saving_rev.is_some().then_some(SAVE_DELAY);
        if let Some(rest) = self.rest_left(cx).or(saving)
            && !self.awaiting_rest
        {
            self.awaiting_rest = true;
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                cx.background_executor().timer(rest).await;
                let _ = this.update(cx, |this, cx| {
                    this.awaiting_rest = false;
                    this.changed_elsewhere(cx);
                });
            })
            .detach();
        }
        if self.load != Load::Ready
            || self.page_loading
            || self.saving_rev.is_some()
            || self.dirty(cx)
            || self.has_refused_draft()
            || self.ai.is_some()
            || self.run.is_some()
        {
            return;
        }
        // Just after this pane's own save, the change is most likely that
        // save's echo: looked at again once it has passed.
        if let Some(at) = self.last_own_save
            && let past = cx.background_executor().now().saturating_duration_since(at)
            && past < Duration::from_millis(1500)
        {
            let wait = Duration::from_millis(1600) - past;
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                cx.background_executor().timer(wait).await;
                let _ = this.update(cx, |this, cx| this.changed_elsewhere(cx));
            })
            .detach();
            return;
        }
        let call = self.rpc.call::<methods::NotesGet>(&NoteOpen {
            id: self.id.clone(),
            page_id: Some(self.page_id.clone()),
            newest: false,
            account_id: None,
        });
        let revision = self.editor.read(cx).revision();
        let asked = self.page_asked;
        let landed = self.saves_landed;
        self.refresh_asked += 1;
        let refresh = self.refresh_asked;
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                if this.page_asked != asked
                    || this.page_loading
                    || this.saves_landed != landed
                    || this.refresh_asked != refresh
                    || this.editor.read(cx).revision() != revision
                    || this.dirty(cx)
                {
                    return;
                }
                let rests = this.rest_left(cx).is_none();
                match result {
                    Ok(found) => match found.note {
                        // Words that the server refused are the ones shown: said at once.
                        Some(detail) if rests || detail.unsent_draft => {
                            this.adopt_quietly(detail, cx)
                        }
                        Some(detail) => this.take_files(detail, cx),
                        // Read again after the rest: written on in, its text
                        // is kept as a new note.
                        None if !rests => {}
                        None => {
                            // Deleted elsewhere, with nothing unsaved here.
                            this.set_load(Load::Missing, cx);
                            cx.notify();
                        }
                    },
                    Err(e) => {
                        log::warn!("notes.get (refresh): {e}");
                        // No longer one this account may read.
                        if e.code == conduit_protocol::ErrorCode::Unauthorized {
                            this.set_load(Load::Failed(e.to_string()), cx);
                            cx.notify();
                        }
                    }
                }
            });
        })
        .detach();
    }

    /// How long the page is still left alone, if somebody just wrote in it.
    fn rest_left(&self, cx: &App) -> Option<Duration> {
        let past = cx
            .background_executor()
            .now()
            .saturating_duration_since(self.written_at?);
        NOTE_REST.checked_sub(past).filter(|left| !left.is_zero())
    }

    /// Shows the files the stored page gained, as cards at the end, and leaves
    /// the text shown as it is. Nothing is unsaved here, and nothing is after.
    fn take_files(&mut self, detail: NoteDetail, cx: &mut Context<Self>) {
        // A line that shows already stays with its copy; a first one waits, as
        // the copy can hold the very text shown.
        if self.copy.shown() {
            self.copy.named(&detail);
            cx.notify();
        }
        let ids = |ops: &[Value]| -> Vec<String> {
            Doc::from_ops(ops)
                .blocks
                .iter()
                .filter_map(|b| b.file_link().map(|f| f.id))
                .collect()
        };
        let known = [ids(&self.base_ops), ids(&self.saved_ops)].concat();
        let gained: Vec<FileLink> = Doc::from_ops(&detail.ops)
            .blocks
            .iter()
            .filter_map(|b| b.file_link())
            .filter(|f| !known.contains(&f.id))
            .collect();
        if gained.is_empty() {
            return;
        }
        self.base_ops = with_files(&self.base_ops, &gained);
        if let Some(shown) = &mut self.detail {
            shown.files = detail.files;
        }
        self.editor.update(cx, |e, cx| e.append_cards(&gained, cx));
        self.saved_ops = self.editor.read(cx).ops();
        self.playable_changed(cx);
        cx.notify();
    }

    /// Takes in a stored copy that differs (another device's edit, a
    /// recording attached), keeping the caret where it can.
    fn adopt_quietly(&mut self, detail: NoteDetail, cx: &mut Context<Self>) {
        let doc = Doc::from_ops(&detail.ops);
        let same_text = doc.to_ops() == self.saved_ops;
        let title = detail.summary.title.trim().to_string();
        let same_title = title == self.saved_title || title.is_empty();
        let read_only = !detail.summary.can_edit;
        if !same_text {
            self.editor.update(cx, |e, cx| e.set_doc(doc, true, cx));
            self.saved_ops = self.editor.read(cx).ops();
            self.base_ops = detail.ops.clone();
        }
        if !same_title {
            self.saved_title = title.clone();
            if let Some(window) = cx.windows().first().copied() {
                let input = self.title.clone();
                let _ = window.update(cx, |_, window, cx| {
                    input.update(cx, |t, cx| t.set_value(title.clone(), window, cx))
                });
            }
        }
        self.editor
            .update(cx, |e, cx| e.set_read_only(read_only, cx));
        self.recovered |= detail.recovered_from.is_some();
        self.follow_id(&detail.summary.id, cx);
        self.copy.named(&detail);
        self.set_stored_draft(&detail);
        self.detail = Some(detail);
        self.playable_changed(cx);
        cx.notify();
    }

    /// Whether the words shown are ones the server doesn't take, as the right to
    /// edit went away once they were stored: what to do with them is offered.
    fn set_stored_draft(&mut self, detail: &NoteDetail) {
        self.refused = detail.unsent_draft.then_some(Refusal::ReadOnly);
        self.save = if detail.unsent_draft {
            SaveState::Failed
        } else {
            SaveState::Saved
        };
    }

    /// The daemon answers for a `local:` note the outbox has since created
    /// on the server with the server's id: the pane, and the sidebar's
    /// selection, go with it (later saves and refreshes, the toolbar's
    /// title and the note's menu all look the note up by its id).
    fn follow_id(&mut self, id: &str, cx: &mut Context<Self>) {
        if id.is_empty() || id == self.id {
            return;
        }
        let from = std::mem::replace(&mut self.id, id.to_string());
        cx.emit(PaneEvent::Moved {
            from,
            to: id.to_string(),
        });
    }

    // ── Saving ──────────────────────────────────────────────────────────

    fn on_editor(&mut self, e: &EditorEvent, window: &mut Window, cx: &mut Context<Self>) {
        match e {
            EditorEvent::Edited => {
                // A card removed (Remove, ⌫, undo or redo) takes its Play with it.
                self.playable_changed(cx);
                // Typed while dictating: the dictation ends, keeping the words
                // it put in, and its later words never land over the typing.
                if self
                    .run
                    .as_ref()
                    .is_some_and(|run| run.revision != self.editor.read(cx).revision())
                {
                    self.end_run();
                    if self.dictation.read(cx).is_active() {
                        self.dictation.update(cx, |d, cx| d.stop(cx));
                    }
                }
                self.edited(cx)
            }
            EditorEvent::Selected => cx.notify(),
            EditorEvent::Blurred => self.save_now(cx),
            EditorEvent::LinkRequested { current } => self.ask_link(current.clone(), window, cx),
            // The server holds a note's words.
            EditorEvent::OpenLink(url) => crate::views::channels::link::clicked(url, true, cx),
            EditorEvent::File(link, action) => self.file_action(link.clone(), *action, window, cx),
        }
    }

    pub fn pages(&self) -> &[NotePageDto] {
        self.detail.as_ref().map_or(&[], |d| d.pages.as_slice())
    }

    /// Shows page `page`, after saving the one shown. Without the right to
    /// edit nothing is saved: its unsent words are stored, and offered there.
    pub fn show_page(&mut self, page: String, window: &mut Window, cx: &mut Context<Self>) {
        if page == self.page_id || self.ai.is_some() {
            return;
        }
        if self.dictation.read(cx).is_active() {
            self.dictation.update(cx, |d, cx| d.stop(cx));
        }
        // A dictation's last words go on the page they were said on: the
        // page changes once they are in (3 s at most), and saved.
        let ended = self.run_ended();
        let timer = cx.background_executor().timer(RUN_END_WAIT);
        cx.spawn_in(window, async move |this, cx| {
            let _ = futures::future::select(ended, Box::pin(timer)).await;
            let Ok(flushed) = this.update(cx, |this, cx| {
                this.end_run();
                this.flush(cx)
            }) else {
                return;
            };
            flushed.await;
            let _ = this.update_in(cx, |this, window, cx| {
                // Refused words that only this window holds keep their page.
                if this.has_refused_draft() || this.dirty(cx) {
                    return;
                }
                this.open_page(Some(page), window, cx);
            });
        })
        .detach();
    }

    // ── AI ──────────────────────────────────────────────────────────────

    pub fn generate_title(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.ai.is_some() || !self.editable() {
            return;
        }
        let ops = self.editor.read(cx).ops();
        self.ai = Some(AiAction::Title);
        cx.notify();
        let call = self
            .rpc
            .call::<methods::NotesGenerateTitle>(&NoteAi { ops, model: None });
        cx.spawn_in(window, async move |this, cx| {
            let result = call.await;
            let _ = this.update_in(cx, |this, window, cx| {
                this.ai = None;
                let l = this.l(cx);
                match result {
                    Ok(t) => {
                        this.title
                            .update(cx, |input, cx| input.set_value(t.title, window, cx));
                        this.edited(cx);
                    }
                    Err(e) => {
                        let text = if is_reason(&e, "empty") {
                            l.no_content_to_generate_title()
                        } else {
                            l.failed_to_generate_title()
                        };
                        this.toast(NoticeLevel::Error, text, cx);
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    pub fn enhance(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.ai.is_some() || !self.editable() {
            return;
        }
        let ops = self.editor.read(cx).ops();
        self.ai = Some(AiAction::Enhance);
        self.editor.update(cx, |e, cx| e.set_read_only(true, cx));
        cx.notify();
        let call = self
            .rpc
            .call::<methods::NotesEnhance>(&NoteAi { ops, model: None });
        cx.spawn_in(window, async move |this, cx| {
            let result = call.await;
            let _ = this.update_in(cx, |this, _, cx| {
                this.ai = None;
                let can_edit = this.detail.as_ref().is_some_and(|d| d.summary.can_edit);
                this.editor.update(cx, |e, cx| {
                    e.set_read_only(!can_edit || this.refused.is_some() || this.page_loading, cx)
                });
                let l = this.l(cx);
                match result {
                    Ok(body) => {
                        // One step: ⌘Z takes the enhancement back.
                        let doc = Doc::from_ops(&body.ops);
                        this.editor.update(cx, |e, cx| e.set_doc(doc, false, cx));
                        this.toast(NoticeLevel::Info, l.desktop_note_enhanced(), cx);
                    }
                    Err(e) => {
                        let text = if is_reason(&e, "empty") {
                            l.no_content_to_enhance()
                        } else {
                            l.failed_to_enhance_note()
                        };
                        this.toast(NoticeLevel::Error, text, cx);
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// Whether another account than the note's is in charge: it is told nothing.
    pub(super) fn is_anothers_turn(&self, cx: &App) -> bool {
        let mine = &self.opened_under;
        mine.is_some() && self.stores.accounts.read(cx).is_another(mine)
    }

    /// Tells the account the note was opened under, not the next one.
    fn toast(&self, level: NoticeLevel, text: String, cx: &mut App) {
        if self.is_anothers_turn(cx) {
            return;
        }
        self.stores
            .toasts
            .update(cx, |t, cx| t.show(level, text, cx));
    }

    /// Holds autosave (the E2E deletes the note behind a waiting change);
    /// releasing it saves.
    pub fn hold_saves_for_tests(&mut self, hold: bool, cx: &mut Context<Self>) {
        self.hold = hold;
        if !hold {
            self.save_now(cx);
        }
    }

    // ── Find ────────────────────────────────────────────────────────────

    pub fn open_find(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let input = match &self.find {
            Some(input) => input.clone(),
            None => {
                let placeholder = cx.l10n().desktop_find_in_note();
                let input = cx.new(|cx| InputState::new(window, cx).placeholder(placeholder));
                let sub =
                    cx.subscribe_in(
                        &input,
                        window,
                        |this, input, e: &InputEvent, _, cx| match e {
                            InputEvent::Change => {
                                let query = input.read(cx).value().to_string();
                                this.editor.update(cx, |e, cx| e.find(&query, cx));
                            }
                            InputEvent::PressEnter { secondary, .. } => {
                                let forward = !secondary;
                                this.editor.update(cx, |e, cx| e.find_step(forward, cx));
                            }
                            _ => {}
                        },
                    );
                self._subscriptions.push(sub);
                // The editor's selection seeds it, as ⌘E would.
                let selected = self.editor.read(cx).selected_text();
                if !selected.is_empty() && !selected.contains('\n') {
                    input.update(cx, |i, cx| i.set_value(selected.clone(), window, cx));
                    self.editor.update(cx, |e, cx| e.find(&selected, cx));
                }
                self.find = Some(input.clone());
                input
            }
        };
        let focus = input.read(cx).focus_handle(cx);
        window.focus(&focus, cx);
        cx.notify();
    }

    /// Find in Note's query (the E2E types it).
    pub fn type_find(&mut self, query: &str, window: &mut Window, cx: &mut Context<Self>) {
        self.open_find(window, cx);
        if let Some(input) = &self.find {
            input.update(cx, |i, cx| i.set_value(query.to_string(), window, cx));
        }
        self.editor.update(cx, |e, cx| e.find(query, cx));
    }

    pub fn close_find(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.find = None;
        self.editor.update(cx, |e, cx| e.end_find(cx));
        let focus = self.editor.read(cx).focus.clone();
        window.focus(&focus, cx);
        cx.notify();
    }

    // ── Dictation ───────────────────────────────────────────────────────
}

/// `ops` with a card for each of `files` it has none of.
fn with_files(ops: &[Value], files: &[FileLink]) -> Vec<Value> {
    let held: Vec<String> = Doc::from_ops(ops)
        .blocks
        .iter()
        .filter_map(|b| b.file_link().map(|f| f.id))
        .collect();
    let mut ops = ops.to_vec();
    for file in files.iter().filter(|f| !held.contains(&f.id)) {
        let link = format!("/api/v1/files/{}/content", file.id);
        ops.push(serde_json::json!({ "insert": file.name, "attributes": { "link": link } }));
        ops.push(serde_json::json!({ "insert": "\n" }));
    }
    ops
}

/// The error a refusal of `reason` sends.
fn is_refusal(e: &RpcError, reason: &str) -> bool {
    is_reason(e, reason)
}

fn is_reason(e: &RpcError, reason: &str) -> bool {
    e.args.get("reason").is_some_and(|r| r == reason)
}

/// An address as a link holds it: one without a scheme is a web address.
pub fn normalize_url(url: String) -> String {
    let url = url.trim().to_string();
    if url.is_empty() || url.contains("://") || url.starts_with("mailto:") || url.starts_with('/') {
        url
    } else if url.contains('@') && !url.contains('/') {
        format!("mailto:{url}")
    } else {
        format!("https://{url}")
    }
}

/// What went wrong on this side of the daemon.
fn failed(e: impl ToString) -> RpcError {
    conduit_daemon::protocol::error(conduit_daemon::protocol::codes::INTERNAL, e.to_string())
}

/// Uploads `path` through the daemon's `/upload`.
async fn upload(
    http: Option<conduit_daemon::http::HttpClient>,
    path: &std::path::Path,
    name: &str,
    account: Option<String>,
) -> Result<NoteFile, RpcError> {
    let http = http.ok_or_else(|| failed("the daemon is not running"))?;
    let bytes = std::fs::read(path).map_err(failed)?;
    let size = bytes.len() as i64;
    let content_type = mime_for(name);
    let (tx, rx) = futures::channel::oneshot::channel();
    let request_name = name.to_string();
    conduit_daemon::runtime::shared().spawn(async move {
        let result = http
            .upload(
                &request_name,
                content_type,
                bytes.into(),
                None,
                1,
                account.as_deref(),
            )
            .await;
        let _ = tx.send(result);
    });
    let value = rx.await.map_err(failed)??;
    let id = value
        .get("id")
        .and_then(Value::as_str)
        .ok_or_else(|| failed("the upload named no file"))?
        .to_string();
    Ok(NoteFile {
        id,
        name: name.to_string(),
        size: Some(size),
        content_type: content_type.map(str::to_string),
    })
}

fn mime_for(name: &str) -> Option<&'static str> {
    let lower = name.to_lowercase();
    let ext = lower.rsplit('.').next()?;
    Some(match ext {
        "pdf" => "application/pdf",
        "txt" | "md" => "text/plain",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "wav" => "audio/wav",
        "m4a" => "audio/mp4",
        "mp3" => "audio/mpeg",
        "csv" => "text/csv",
        "json" => "application/json",
        "docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        _ => return None,
    })
}

/// The words the editor shows itself, in the language shown.
fn label_editor(e: &mut NoteEditor, l: &L10n) {
    e.set_placeholder(
        l.desktop_note_body_placeholder().into(),
        l.desktop_note_body().into(),
    );
    e.set_card_labels(CardLabels {
        play: l.video_play().into(),
        pause: l.voice_call_pause().into(),
        position: l.desktop_note_audio_position().into(),
        audio_failed: l.failed_to_load_audio().into(),
        audio_loading: l.desktop_loading().into(),
        quick_look: l.desktop_quick_look().into(),
        download: l.download().into(),
        transcribe: l.desktop_transcribe().into(),
        remove: l.desktop_remove_ellipsis().into(),
        more: l.more().into(),
        audio: l.audio_attachment().into(),
        file: l.attachment_label().into(),
    });
}

impl Render for NotePane {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let t = cx.conduit().clone();
        let l = self.l(cx);
        let r = t.roles;
        let body = match &self.load {
            Load::Loading => div()
                .flex_1()
                .flex()
                .items_center()
                .justify_center()
                .text_color(r.text_subtle)
                .child(l.loading_note())
                .child(live_text(
                    "note-loading",
                    Some(l.loading_note().into()),
                    Priority::Medium,
                ))
                .into_any_element(),
            Load::Missing => div()
                .id("note-missing")
                .flex_1()
                .flex()
                .flex_col()
                .items_center()
                .justify_center()
                .gap(px(8.))
                .child(icon(IconName::FileText, 32., r.text_faint))
                .child(
                    div()
                        .text_size(px(t.metrics.body + 4.))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(r.text)
                        .child(l.note_not_found()),
                )
                .child(
                    div()
                        .text_color(r.text_subtle)
                        .child(l.note_missing_message()),
                )
                .into_any_element(),
            Load::NotHere | Load::Failed(_) => {
                let said = match self.load {
                    Load::NotHere => l.note_not_on_device(),
                    _ => l.desktop_note_load_failed(),
                };
                let entity = cx.entity().downgrade();
                div()
                    .flex_1()
                    .flex()
                    .flex_col()
                    .items_center()
                    .justify_center()
                    .gap(px(10.))
                    .child(div().text_color(r.text).child(said))
                    .child(
                        Button::new("note-load-retry", l.desktop_try_again()).on_click(Rc::new(
                            move |_, window, cx| {
                                entity.update(cx, |p, cx| p.read_again(window, cx)).ok();
                            },
                        )),
                    )
                    .into_any_element()
            }
            Load::Ready => {
                let editable = self.editable();
                let title_size = t.metrics.body + 12.;
                self.editor.update(cx, |e, _| label_editor(e, &l));
                let hint = cx.l10n().desktop_note_title_placeholder();
                if *self.title.read(cx).presentation().placeholder() != hint {
                    self.title
                        .update(cx, |i, cx| i.set_placeholder(hint, window, cx));
                }
                let paste_into = self.title.downgrade();
                let pane = cx.weak_entity();
                let title_input = Textarea::new(&self.title)
                    // Pasted lines become one, in a single edit Undo takes
                    // back whole.
                    .on_paste(move |item, window, cx| {
                        let Some(text) = item.text().filter(|t| t.contains(['\n', '\r'])) else {
                            return false;
                        };
                        if !pane.upgrade().is_some_and(|p| p.read(cx).editable()) {
                            return true;
                        }
                        let one = text.replace("\r\n", " ").replace(['\n', '\r'], " ");
                        paste_into
                            .update(cx, |t, cx| t.replace(one, window, cx))
                            .is_ok()
                    })
                    .appearance(false)
                    .bordered(false)
                    .px_0()
                    // Kit's field sets a 20 pt line whatever the type's
                    // size, which cuts the large title's descenders: give
                    // it a line of its own size (it grows a line at a time).
                    .line_height(px((title_size * 1.3).round()))
                    .text_size(px(title_size))
                    .font_weight(FontWeight::BOLD)
                    .aria_label(l.desktop_note_title_placeholder())
                    .accessibility_id("note-title-field")
                    .disabled(!editable);
                let updated = self
                    .detail
                    .as_ref()
                    .map(|d| d.summary.updated_at_ms)
                    .unwrap_or_default();
                let (date, _) = crate::views::dates::stamp(updated, &chrono::Local::now(), &l);
                let column = div()
                    .w_full()
                    .max_w(px(COLUMN))
                    .flex()
                    .flex_col()
                    .px(px(32.))
                    .pt(px(18.))
                    .child(
                        div()
                            .text_size(px(t.metrics.small))
                            .text_color(r.text_faint)
                            .pb(px(4.))
                            .child(date),
                    )
                    .child(
                        div()
                            .id("note-title")
                            .debug_selector(|| "note-title".into())
                            // Not the page's click, which goes to the text.
                            .on_click(|_, _, cx| cx.stop_propagation())
                            .pb(px(10.))
                            // A wrapping field insets its text by its size's
                            // padding: undo it, so the title lines up with
                            // the date and the text.
                            .mx(-gpui_kit::component::Size::Medium.input_px())
                            // Return goes on into the text, as from a one-line
                            // field; Shift-Return types a space. Each is taken
                            // before the field can make it a line break, and
                            // the space is an edit Undo knows.
                            .capture_action(cx.listener(|this, e: &Enter, window, cx| {
                                cx.stop_propagation();
                                if e.shift {
                                    // Not while the note can't be edited
                                    // (`replace` ignores the field's own lock).
                                    if !this.editable() {
                                        return;
                                    }
                                    let title = this.title.clone();
                                    title.update(cx, |t, cx| t.replace(" ", window, cx));
                                } else {
                                    let focus = this.editor.read(cx).focus.clone();
                                    window.focus(&focus, cx);
                                }
                            }))
                            .child(title_input),
                    )
                    .child(self.editor.clone())
                    .children(self.waiting_recordings(&t, cx))
                    .children(self.listed_files(&t, cx))
                    // Both can lie over it at once, the window's banner above the note's.
                    .child(div().debug_selector(|| "note-end".into()).h(px(40.)
                        + self.still.room.get()
                        + crate::views::status::EndRoom::of(cx)));
                let scroll = self.editor.read(cx).scroll.clone();
                let editor_focus = self.editor.read(cx).focus.clone();
                let editor = self.editor.downgrade();
                div()
                    .flex_1()
                    .min_h_0()
                    .flex()
                    .flex_col()
                    .children(self.format_bar(&t, cx))
                    .children(self.find_bar(&t, window, cx))
                    .children(self.link_bar(&t, window, cx))
                    .children(self.banner(&t, false, cx))
                    .children(self.recording_strip(&t, cx))
                    .child(
                        self.over_text(
                            div()
                                .id("note-scroll")
                                .flex_1()
                                .min_h_0()
                                .overflow_y_scroll()
                                .track_scroll(&scroll)
                                .flex()
                                .flex_col()
                                .items_center()
                                // A click below the text puts the caret at its end.
                                .on_click(move |e: &ClickEvent, window, cx| {
                                    if !editor_focus.is_focused(window) {
                                        window.focus(&editor_focus, cx);
                                    }
                                    let at = e.position();
                                    editor
                                        .update(cx, |ed, cx| {
                                            let below = ed.layout.borrow().bounds.bottom();
                                            if at.y > below && !ed.is_read_only() {
                                                let end = ed.doc.end();
                                                ed.select_to(end, false, cx);
                                            }
                                        })
                                        .ok();
                                })
                                .child(column),
                            &t,
                            cx,
                        ),
                    )
                    .child(self.footer(&t, cx))
                    .into_any_element()
            }
        };
        let entity = cx.entity().downgrade();
        div()
            .id("note-pane")
            .key_context(NOTE_PANE_CONTEXT)
            .track_focus(&self.focus)
            .size_full()
            .flex()
            .flex_col()
            .bg(r.content)
            .on_action(cx.listener(|this, _: &FindInChat, window, cx| this.open_find(window, cx)))
            .on_action(cx.listener(|this, _: &FindNext, _, cx| {
                this.editor.update(cx, |e, cx| e.find_step(true, cx))
            }))
            .on_action(cx.listener(|this, _: &FindPrevious, _, cx| {
                this.editor.update(cx, |e, cx| e.find_step(false, cx))
            }))
            .on_action(
                cx.listener(|this, _: &crate::actions::Dictate, window, cx| {
                    this.toggle_dictation(window, cx)
                }),
            )
            .on_action(cx.listener(|this, a: &PaneCommand, window, cx| {
                if a.note_id == this.id {
                    this.run(a.command.clone(), window, cx)
                }
            }))
            .on_action(
                cx.listener(|this, _: &gpui_kit::component::input::Escape, window, cx| {
                    if this.link.is_some() {
                        this.cancel_link(window, cx);
                    } else if this.find.is_some() {
                        this.close_find(window, cx);
                    } else {
                        cx.propagate();
                    }
                }),
            )
            .on_drop(move |paths: &ExternalPaths, _, cx| {
                let paths = paths.paths().to_vec();
                entity.update(cx, |p, cx| p.attach_paths(paths, cx)).ok();
            })
            .child(body)
    }
}

mod bars;
use bars::Still;
mod files;
mod recordings;
mod saving;
mod strip;
#[cfg(test)]
pub(crate) mod tests;
mod toolbar;
