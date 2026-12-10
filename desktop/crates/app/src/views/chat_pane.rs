//! The main frame's chat side: the toolbar, the transcript and the composer
//! for whatever [`NavigationStore`](crate::stores::navigation::NavigationStore)
//! has selected (the sidebar and the palette set it).
//!
//! * **A stored chat** gets its own [`ChatStore`] (and transcript); opening
//!   another replaces both, and the store subscribes to the chat's event
//!   scope. Daemon events, reconnects and `route.remap` are forwarded to
//!   it.
//! * **A new chat** shows the greeting with the composer centred. Sending
//!   calls `turns.send` with no chat id; once the daemon answers, the
//!   chat's store is made (showing the message and the answer on its way)
//!   and `navigation.open(chatId)` selects it.
//! * **Approvals** (`ui.request` cards) dock above the composer.
//! * **Shortcuts:** focus the composer (⇧Esc), the model picker (⇧⌘M, and
//!   the palette's Choose model), stop generating (Esc), copy the last
//!   reply (⇧⌘C) and its last code block (⇧⌘;). They are registered on the
//!   app ([`register_actions`]) so they work wherever focus is in the main
//!   window.
//! * **Find in Chat** (⌘F): a find bar under the toolbar, as Safari's, with
//!   the match count, Find Previous and Next (⇧⌘G, ⌘G; ⇧↩ and ↩ in the
//!   field) and Done (Esc). The transcript finds and highlights; the bar
//!   stays open, searching again, when another chat opens.

use std::rc::Rc;
use std::sync::{Arc, Mutex};

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::theme::Metrics;
use conduit_components::views::kit::{Button, IconButton, bare_input};
use conduit_components::views::primitives::{GlassButton, GlassPair, PairItem, TitleBlock};
use conduit_components::views::shell::{MainHeader, header};
use conduit_protocol::{
    ChatView, ComposerMentionDto, Event, NoteSave, NoticeLevel, events, methods,
};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, ClipboardItem, Context, Entity, Focusable as _, Role, SharedString,
    Subscription, Window, div, px,
};

use crate::AppState;
use crate::actions::{
    ChooseModel, CopyLastCodeBlock, CopyLastResponse, FocusComposer, FocusModelPicker,
    StopGenerating, ToggleSidebar,
};
use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::chat::{
    AnswerReadiness, BusyMode, CHAT_EVENTS, ChatAction, ChatStore, ChatStoreEvent, PendingMessage,
    Subscribe,
};
use crate::stores::composer::{
    ComposerEvent, ComposerPrefs, ComposerStore, DraftKey, UploadError, UploadFuture,
    UploadRequest, UploadTo, Uploader,
};
use crate::stores::connection::{ConnectionEvent, ConnectionStore};
use crate::stores::layout::LayoutStore;
use crate::stores::navigation::Selection;
use crate::stores::router::RouterEvent;
use crate::views::approvals::ApprovalsView;
use crate::views::chat::composer::{ChatComposer, ChatComposerEvent};
use crate::views::chat::last_code_block;
use crate::views::chat::queue::{
    HermesQueueEditing, QueueEditing, hermes_queue_panel, queue_panel,
};
use crate::views::chat::rows::{RowHost, RowSink};
use crate::views::chat::transcript::Transcript;
use crate::views::main_window::SidebarReveal;

/// The open chat: its store and transcript.
pub struct OpenChat {
    pub store: Entity<ChatStore>,
    pub transcript: Entity<Transcript>,
    _subscriptions: Vec<Subscription>,
}

/// The new chat a request opened ([`ChatPane::new_chat_ticket`]): the
/// selection, still that chat, and the composer's draft in its account.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NewChatTicket {
    selection: crate::stores::navigation::Selection,
    composition: crate::stores::composer::CompositionTicket,
    /// The request set Send waiting for its content: only it ends the wait,
    /// never a plain request that shares its composition.
    awaits: bool,
}

/// What [`ChatPane::compose_new_chat`] writes into a new chat.
#[derive(Default)]
pub struct NewChatContent {
    /// The message box's text.
    pub text: Option<String>,
    /// Its request started a new composition as it came in
    /// ([`ChatPane::take_new_chat_ticket`]), and the content replaces what
    /// is shown, the text included (the phone's Send to Conduit, Send Link,
    /// Send Image and widget Clipboard reset it); else the text goes in and
    /// an unsent draft is kept, as New Chat keeps it.
    pub fresh: bool,
    /// Files a plan accepted off the UI thread, each with the size it found:
    /// uploaded as the composer's Attach Files uploads them, with no look at
    /// the disk here.
    pub paths: Vec<(std::path::PathBuf, u64)>,
    /// Pictures, attached as a paste attaches them.
    pub images: Vec<gpui_kit::Image>,
    /// A web page's text or a video's transcript.
    pub context: Vec<conduit_protocol::ContextAttachmentDto>,
    /// Attachments already uploaded (Quick Ask's Open in Conduit).
    pub carried: Vec<crate::stores::composer::Attachment>,
    /// The account scope the content was read under, when it is that
    /// scope's: written only while that same scope is in charge.
    pub owner: Option<crate::shell::deep_link::ReadUnder>,
}

pub struct ChatPane {
    stores: Stores,
    /// Auto-Playback: the answers waiting to be read, in order, and whether
    /// one is being started ([`Self::play_next`]).
    playback: AutoPlayback,
    layout: Entity<LayoutStore>,
    approvals: Entity<ApprovalsView>,
    /// Open WebUI's question or approval in the open chat.
    pub prompt_card: Entity<crate::views::chat::prompt::PromptCard>,
    /// The open chat's task checklist shows every task.
    tasks_open: bool,
    /// The side answers' scroll, and the newest it last showed: a new one
    /// is scrolled to (the newest sits nearest the composer).
    side_tasks_scroll: gpui_kit::ScrollHandle,
    side_tasks_newest: std::cell::RefCell<Option<String>>,
    pub composer_store: Entity<ComposerStore>,
    pub composer: Entity<ChatComposer>,
    pub chat: Option<OpenChat>,
    /// Whether [`Self::chat`] is on screen: one kept loaded behind another
    /// area's item, or in a hidden window, is not, and was read as it was
    /// left.
    chat_on_screen: bool,
    /// Whether the main window is on screen: not once it is hidden to the
    /// menu bar or closed ([`Self::window_closing`]), until it is back
    /// ([`Self::window_shown`]).
    window_shown: bool,
    /// The chat on screen as the daemon heard it ([`Self::report_shown`]).
    shown_report: crate::stores::chat_list::ShownReport,
    /// A new chat's first message is on its way.
    /// The composition a new chat's first message was sent from, while it
    /// is on its way: it holds back another send (and Chat Settings) only
    /// while that composition is the one shown.
    starting: Option<crate::stores::composer::CompositionTicket>,
    /// The active account the composer's attachments belong to.
    account: Option<String>,
    /// The read-only notice's Continue Here or Continue in a Copy is on its
    /// way: its buttons wait.
    hermes_continuing: bool,
    /// Clone Chat on a shared chat is on its way: one copy per press.
    cloning_shared: bool,
    /// A new chat's first send handing over to its transcript: when it
    /// began, and the greeting that fades out (see [`Handoff`]).
    handoff: Option<Handoff>,
    /// The handoff question showing now (its request) and what takes it
    /// away once another window answers it or it runs out of time.
    handoff_ask: Option<(String, crate::shell::sheet::SheetCloser)>,
    /// Handoff requests already settled (answered here or elsewhere, or out
    /// of time): a replay of one (another window subscribing, Quick Ask)
    /// never asks again.
    handoff_settled: std::collections::VecDeque<String>,
    /// Find in Chat's field, and whether its bar shows.
    find_input: Entity<InputState>,
    find_open: bool,
    /// The composer dock's focus scope (not a stop): "below the
    /// transcript", for Tab ([`Transcript::tab`]).
    dock_focus: gpui_kit::FocusHandle,
    /// Where the keyboard goes when the message box gives way while it has
    /// it: the main window's own focus ([`Self::set_home`]), else the dock.
    home: Option<gpui_kit::FocusHandle>,
    /// A command asked for the message box (New Chat, New Chat in Folder,
    /// Focus Message Field…) while the navigation showed this selection:
    /// honoured at the next draw, for the chat the pane has followed to by
    /// then, if it is still the one shown and its message box is drawn.
    keyboard_asked: Option<Selection>,
    /// The toolbar's title as last drawn (with its chat), and the one it
    /// is crossfading from (a chat named after its first answer).
    title_shown: Option<(String, String)>,
    /// The header's controls folded into More this frame (from this
    /// frame's width; More lists them).
    folded: Vec<HeaderItem>,
    title_change: Option<(String, std::time::Instant)>,
    /// A queued message being edited in place.
    queue_edit: Option<QueueEditing>,
    /// Edits of turns in Hermes chats' queues, by chat: one shown with its
    /// chat, kept while the pane shows another.
    hermes_queue_edits: std::collections::HashMap<String, HermesQueueEditing>,
    /// The first queued message of the session says the queue lives only
    /// while Conduit is open (once).
    queue_noted: bool,
    /// The temporary switch was moved by hand: the setting's default does
    /// not replace it.
    temporary_chosen: bool,
    /// The open new chat's temporary switch was moved by hand, so a later
    /// change to the default leaves it alone (until another chat opens).
    temporary_hand_chosen: bool,
    /// What the Chat and More menus offer for this chat: Chat Settings
    /// (Open WebUI chats with something to show or edit) and Tool Settings
    /// (the tools, filters and pipe with personal valves).
    pub settings_offer: SettingsOffer,
    /// Chat › Context & Usage… or Compact Chat was last offered (the menus
    /// refresh when it changes).
    context_offered: std::cell::Cell<bool>,
    /// A command kept in the draft until the chat's details are read
    /// (`/rollback`), with the window it was given in: run once they are,
    /// unless the draft changed meanwhile.
    held_command: Option<(String, gpui_kit::AnyWindowHandle)>,
    settings_key: Option<OfferKey>,
    _offer: Option<gpui_kit::Task<()>>,
    /// Whether the header offers Computer for the open chat, and what the
    /// answer was asked for (the chat, the setting, the selected terminal,
    /// a revision bumped by a reconnect).
    pub computer: Option<crate::views::terminal::chat::ComputerOffer>,
    computer_key: Option<(String, bool, Option<String>, u64)>,
    computer_revision: u64,
    _computer: Option<gpui_kit::Task<()>>,
    /// Live Updates: where its popover hangs from while open, since when
    /// the socket has been down, and the wait before its item shows.
    live_anchor: Option<gpui_kit::Point<gpui_kit::Pixels>>,
    live_down_since: Option<std::time::Instant>,
    _live_wait: Option<gpui_kit::Task<()>>,
    _subscriptions: Vec<Subscription>,
}

/// What [`ChatPane::settings_offer`] holds.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct SettingsOffer {
    pub chat_settings: bool,
    /// Offered with Settings › Chat › Advanced on, as on the phone.
    pub tool_targets: Vec<conduit_protocol::ValveTarget>,
}

/// What the offer depends on: asked again when it changes.
#[derive(Clone, Debug, PartialEq)]
struct OfferKey {
    /// The account (the composer's scope): another one asks again, even
    /// for the same chat and model ids.
    scope: u64,
    chat_id: Option<String>,
    model_id: Option<String>,
    tool_ids: Vec<String>,
    filter_ids: Vec<String>,
    advanced: bool,
    has_draft: bool,
}

/// A new chat's first send, as Messages hands over: the greeting fades out
/// (120 ms) while the message (with the answer's first line under it) rises
/// 10 pt into place and fades in (200 ms). Under Reduce Motion only the
/// fades stay.
pub struct Handoff {
    pub start: std::time::Instant,
    pub greeting: String,
    pub temporary: bool,
}

impl Handoff {
    /// The greeting's opacity, and the transcript's opacity and how far it
    /// still has to rise, `elapsed` into the hand-off.
    pub fn at(elapsed: std::time::Duration, reduce_motion: bool) -> (f32, f32, f32) {
        use conduit_components::motion::{HANDOFF_RISE, specs};
        let out = elapsed.as_secs_f32() / specs::HANDOFF_OUT.duration.as_secs_f32();
        let inn = elapsed.as_secs_f32() / specs::HANDOFF_IN.duration.as_secs_f32();
        let greeting = 1. - specs::HANDOFF_OUT.curve.sample(out);
        let shown = specs::HANDOFF_IN.curve.sample(inn);
        let rise = if reduce_motion {
            0.
        } else {
            HANDOFF_RISE * (1. - shown)
        };
        (greeting, shown, rise)
    }

    /// Over once both have finished.
    pub fn done(elapsed: std::time::Duration) -> bool {
        use conduit_components::motion::specs;
        elapsed >= specs::HANDOFF_IN.duration.max(specs::HANDOFF_OUT.duration)
    }
}

/// `/upload` through the daemon's HTTP client, on its tokio runtime;
/// `/hermes-files` for a file a message takes to the Hermes gateway, or
/// `/direct-files` for one a Direct model's own request carries
/// ([`UploadTo`]): neither ever goes to Open WebUI.
pub fn daemon_uploader() -> Uploader {
    Arc::new(|req: UploadRequest| -> UploadFuture {
        let (tx, rx) = futures::channel::oneshot::channel();
        let http = CURRENT_HTTP.lock().ok().and_then(|h| h.clone());
        Box::pin(async move {
            let Some(http) = http else {
                return Err(UploadError::manual("the daemon is not running"));
            };
            conduit_daemon::runtime::shared().spawn(async move {
                let progress = req.progress.clone();
                let progress: conduit_daemon::http::Progress =
                    Arc::new(move |sent, total| progress(sent, total));
                let body = bytes::Bytes::from(req.bytes);
                let sent = match req.to {
                    UploadTo::OpenWebUi => {
                        http.upload_to(
                            &req.name,
                            req.content_type.as_deref(),
                            body,
                            Some(progress),
                            req.attempt,
                            req.channel_id.as_deref(),
                        )
                        .await
                    }
                    UploadTo::HermesGateway => {
                        http.hermes_file(
                            &req.name,
                            req.content_type.as_deref(),
                            body,
                            Some(progress),
                            req.hold.as_ref().map(|(key, try_)| (key.as_str(), *try_)),
                        )
                        .await
                    }
                    UploadTo::Device => {
                        let Some(target) = req.direct.as_ref() else {
                            let _ = tx.send(Err(UploadError::manual("no model to hold it for")));
                            return;
                        };
                        http.direct_file(
                            &req.name,
                            req.content_type.as_deref(),
                            body,
                            Some(progress),
                            &target.model,
                            target.chat.as_deref(),
                            &target.tray,
                            req.hold.as_ref().map(|(key, try_)| (key.as_str(), *try_)),
                        )
                        .await
                    }
                };
                let result = sent.map_err(|e| UploadError::from_rpc(&e)).and_then(|v| {
                    serde_json::from_value::<conduit_protocol::UploadedFile>(v)
                        .map_err(|e| UploadError::manual(e.to_string()))
                });
                let _ = tx.send(result);
            });
            rx.await
                .unwrap_or_else(|_| Err(UploadError::manual("the upload was dropped")))
        })
    })
}

/// The daemon's HTTP client, as the connection store last published it
/// (uploads run off the UI thread and cannot read GPUI globals).
static CURRENT_HTTP: Mutex<Option<conduit_daemon::http::HttpClient>> = Mutex::new(None);

/// Publishes `connection`'s HTTP client for [`daemon_uploader`] now and on
/// every change. Each window with a composer keeps one, so uploads work
/// whichever window exists (Quick Ask with no main window, say).
pub fn follow_daemon_http(connection: &Entity<ConnectionStore>, cx: &mut App) -> Subscription {
    let publish = |connection: &Entity<ConnectionStore>, cx: &App| {
        let http = connection.read(cx).http().cloned();
        if let Ok(mut current) = CURRENT_HTTP.lock() {
            *current = http;
        }
    };
    publish(connection, cx);
    cx.observe(connection, move |connection, cx| publish(&connection, cx))
}

impl ChatPane {
    /// Whether its chat is on screen (not kept behind another area's item
    /// or in a hidden window): the side pane opens by itself only then.
    pub fn chat_on_screen(&self) -> bool {
        self.chat.is_some() && self.chat_on_screen
    }

    pub fn new(
        stores: Stores,
        layout: Entity<LayoutStore>,
        approvals: Entity<ApprovalsView>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Self {
        let rpc = stores.connection.read(cx).rpc();
        let composer_store = cx.new(|_| ComposerStore::new(rpc, Some(daemon_uploader())));
        // Settings › Chat's choices, before the composer first draws.
        let prefs = ComposerPrefs::from_settings(stores.app_settings.read(cx).settings());
        composer_store.update(cx, |c, cx| c.set_prefs(prefs, cx));
        // Dictation into the composer (the mic, ⇧⌘L, saved recordings).
        let dictation = {
            let connection = stores.connection.clone();
            cx.new(|cx| crate::stores::dictation::DictationStore::for_connection(connection, cx))
        };
        let composer = cx.new(|cx| {
            let mut c = ChatComposer::new(composer_store.clone(), window, cx);
            // The model and the temporary switch are in the toolbar here.
            c.inline_model = false;
            c.set_dictation(dictation.clone(), window, cx);
            c
        });
        let find_input = cx.new(|cx| InputState::new(window, cx));
        let subscriptions = vec![
            cx.subscribe_in(
                &find_input,
                window,
                |this, input: &Entity<InputState>, e: &InputEvent, window, cx| match e {
                    InputEvent::Change => {
                        let query = input.read(cx).value().to_string();
                        this.find_query(query, cx);
                    }
                    InputEvent::PressEnter { shift, .. } => this.find_step(!*shift, window, cx),
                    _ => {}
                },
            ),
            cx.observe(&stores.navigation, |this, _, cx| this.sync_selection(cx)),
            // However the main window comes back (Show, the palette, a link,
            // the Dock), it is made active, which a hidden window never is.
            cx.observe_window_activation(window, |this, window, cx| {
                if window.is_window_active() {
                    this.window_shown(cx);
                }
            }),
            // Minimized, hidden with the app (⌘H), on another Space or fully
            // covered, the window shows nothing, as the platform reports
            // (`NSWindow.occlusionState`); once it presents again, it is back.
            cx.observe_window_visibility(window, |this, visibility, _, cx| {
                if visibility.is_visible() {
                    this.window_shown(cx);
                } else {
                    this.window_closing(cx);
                }
            }),
            cx.observe(&stores.accounts, |this, accounts, cx| {
                // Another account: nothing the composer holds for one
                // message (files, knowledge, an `@` model) carries over.
                let active = accounts.read(cx).scope_key();
                if active != this.account {
                    // The chat shown is the last account's: it is not read,
                    // since the daemon now answers for the new one.
                    this.chat_on_screen = false;
                    crate::stores::chat::forget_held_edits(cx);
                    this.account = active;
                    // A first send of the last account's no longer holds
                    // this one's composer back.
                    this.starting = None;
                    this.composer_store.update(cx, |c, cx| c.reset(cx));
                    this.composer.update(cx, |c, cx| c.forget_account(cx));
                    // The new account's draft for what is shown.
                    this.sync_selection(cx);
                }
            }),
            // The Chat menu says Start or Stop Dictation.
            cx.observe(&dictation, {
                let mut was = false;
                move |_, store, cx| {
                    let now = store.read(cx).is_active();
                    if now != was {
                        was = now;
                        cx.defer(crate::menus::refresh_menus);
                    }
                }
            }),
            // A reading that starts, or goes on, while the composer
            // dictates ends the dictation as Stop does (what was said is
            // transcribed): the microphone would hear it. Dictating pauses
            // a reading in turn (`SpeechStore::yield_to_dictation`).
            cx.observe(&stores.speech, {
                let mut was_speaking = false;
                move |this, speech, cx| {
                    let speaking = speech.read(cx).is_speaking();
                    if speaking && !was_speaking {
                        let dictation = this.composer.read(cx).dictation.clone();
                        if let Some(d) = dictation.filter(|d| d.read(cx).is_listening()) {
                            d.update(cx, |d, cx| d.stop(cx));
                        }
                    }
                    was_speaking = speaking;
                    this.sync_speech(cx);
                    // A reading ended: the next answer waiting is read.
                    this.play_next(cx);
                }
            }),
            // The account's Interface settings: the transcript's look and
            // the column's width.
            cx.observe(&stores.interface, |this, _, cx| {
                if let Some(chat) = &this.chat {
                    chat.transcript.update(cx, |t, cx| t.interface_changed(cx));
                }
                // Auto-Playback turned off: nothing more waits to be read.
                this.play_next(cx);
                cx.notify();
            }),
            // Settings › Chat changes the composer as it changes.
            cx.observe(&stores.app_settings, |this, settings, cx| {
                this.adopt_prefs(cx);
                this.sync_settings_offer(cx);
                let prefs = settings.read(cx).settings().inline_message_actions.clone();
                if let Some(chat) = &this.chat {
                    chat.transcript
                        .update(cx, |t, cx| t.set_action_prefs(prefs, cx));
                }
                // The socket's health: Live Updates in the toolbar.
                cx.notify();
            }),
            cx.observe(&layout, |_, _, cx| cx.notify()),
            cx.observe(&approvals, |_, _, cx| cx.notify()),
            follow_daemon_http(&stores.connection, cx),
            cx.observe(&stores.connection, |this, _, cx| this.sync_offline(cx)),
            cx.subscribe(&stores.connection, |this, _, event, cx| {
                this.on_connection(event, cx)
            }),
            // Reload Skills: a Hermes chat's `/` lists the skills read again.
            cx.subscribe(
                &stores.hermes_admin,
                |this, admin, event: &crate::stores::hermes_admin::HermesAdminEvent, cx| {
                    match event {
                        crate::stores::hermes_admin::HermesAdminEvent::SkillsReloaded => {
                            let connection = admin.read(cx).connection();
                            this.composer_store
                                .update(cx, |c, cx| c.reload_hermes_prompts(connection, cx));
                        }
                        // Another gateway: its commands, completions and
                        // approval mode are its own.
                        crate::stores::hermes_admin::HermesAdminEvent::Switched { .. } => {
                            this.composer_store
                                .update(cx, |c, cx| c.hermes_connection_changed(cx));
                        }
                    }
                },
            ),
            cx.subscribe(&stores.router, |this, _, event: &RouterEvent, cx| {
                let RouterEvent::Remapped { from, to } = event;
                if let Some(chat) = &this.chat {
                    chat.store.update(cx, |s, cx| s.remap(from, to, cx));
                }
                this.report_shown(cx);
                // The composer's own state for that chat moves too, whether
                // or not it is the chat shown.
                this.composer_store
                    .update(cx, |c, cx| c.rekey_chat(from, to, cx));
            }),
            cx.subscribe_in(
                &composer,
                window,
                |this, _, event, window, cx| match event {
                    ChatComposerEvent::Submit { text, mentions } => {
                        this.send_text(text.clone(), mentions.clone(), window, cx)
                    }
                    ChatComposerEvent::Queue { text, mentions } => {
                        this.queue_text(text.clone(), mentions.clone(), window, cx)
                    }
                    ChatComposerEvent::Steer {
                        text,
                        mentions,
                        mode,
                    } => this.steer_text(text.clone(), mentions.clone(), *mode, window, cx),
                    ChatComposerEvent::Stop => this.stop(cx),
                    ChatComposerEvent::Temporary(on) => {
                        let on = *on;
                        // Said aloud, as the phone says it when it turns on
                        // (and the counterpart when it turns off): the
                        // switch's own state is all VoiceOver reads else.
                        let said = if on {
                            cx.l10n().temporary_chat_tooltip()
                        } else {
                            cx.l10n().desktop_announce_temporary_off()
                        };
                        conduit_components::announce::announce(
                            said,
                            conduit_components::announce::Priority::Medium,
                            cx,
                        );
                        this.temporary_chosen = true;
                        this.temporary_hand_chosen = true;
                        // The same new chat, in its folder, with the
                        // settings saved on it.
                        this.stores
                            .navigation
                            .update(cx, |n, cx| n.set_new_chat_temporary(on, cx));
                    }
                    ChatComposerEvent::PickerChanged => cx.notify(),
                    ChatComposerEvent::SaveAsNote(text) => {
                        this.save_as_note(text.clone(), window, cx)
                    }
                    ChatComposerEvent::MessagePair(text) => {
                        this.add_message_pair(text.clone(), window, cx)
                    }
                    ChatComposerEvent::EditLastMessage => {
                        if let Some(chat) = &this.chat {
                            chat.transcript
                                .update(cx, |t, cx| t.edit_last_message(window, cx));
                        }
                    }
                    // The composer runs Compare Models itself, from its +
                    // menu (`choose_compare_model`).
                    ChatComposerEvent::CompareModels => {}
                    ChatComposerEvent::StartCall => this.start_call(cx),
                },
            ),
            // The voice call: its strip or capsule, the composer's call
            // button, and the new chat a call started, once it has an id.
            cx.subscribe(
                &stores.call,
                |this, _, _: &crate::stores::call::CallChanged, cx| this.on_call_changed(cx),
            ),
            cx.observe(&stores.call, |_, _, cx| cx.notify()),
            // The title capsule shows the selected model; the menus follow
            // what the chat's settings offer.
            cx.observe(&composer_store, |this, _, cx| {
                this.sync_settings_offer(cx);
                this.sync_call_offer(cx);
                this.load_hermes_commands(cx);
                cx.notify()
            }),
            // Toasts dock above the composer.
            cx.observe(&stores.toasts, |_, _, cx| cx.notify()),
            cx.subscribe(&composer_store, |this, store, event, cx| {
                let l10n = cx.l10n().clone();
                // One notice per file, and per kind: the newest replaces the
                // last, and a file's goes with its chip.
                let about = super::chat::composer::composer_notice_about(store.entity_id(), event);
                if let ComposerEvent::FileGone { .. } = event {
                    this.stores
                        .toasts
                        .update(cx, |t, cx| t.dismiss_about(&about, cx));
                    return;
                }
                // The composer shows its drafts itself.
                let Some(text) = super::chat::composer::composer_notice(&l10n, event) else {
                    return;
                };
                this.stores.toasts.update(cx, |t, cx| {
                    t.show_about(NoticeLevel::Warning, about, text, cx)
                });
            }),
        ];
        let account = stores.accounts.read(cx).scope_key();
        let prompt_card = cx.new(|cx| crate::views::chat::prompt::PromptCard::new(window, cx));
        let mut this = Self {
            stores,
            playback: AutoPlayback::default(),
            layout,
            approvals,
            prompt_card,
            tasks_open: false,
            side_tasks_scroll: gpui_kit::ScrollHandle::new(),
            side_tasks_newest: std::cell::RefCell::new(None),
            composer_store,
            composer,
            chat: None,
            chat_on_screen: false,
            window_shown: true,
            shown_report: crate::stores::chat_list::ShownReport::new(ChatView::Main),
            starting: None,
            account,
            hermes_continuing: false,
            cloning_shared: false,
            handoff: None,
            handoff_ask: None,
            handoff_settled: Default::default(),
            find_input,
            find_open: false,
            dock_focus: cx.focus_handle(),
            home: None,
            keyboard_asked: None,
            title_shown: None,
            folded: vec![],
            title_change: None,
            queue_edit: None,
            hermes_queue_edits: Default::default(),
            queue_noted: false,
            temporary_chosen: false,
            temporary_hand_chosen: false,
            settings_offer: SettingsOffer::default(),
            context_offered: std::cell::Cell::new(false),
            held_command: None,
            settings_key: None,
            _offer: None,
            computer: None,
            computer_key: None,
            computer_revision: 0,
            _computer: None,
            live_anchor: None,
            live_down_since: None,
            _live_wait: None,
            _subscriptions: subscriptions,
        };
        // The composer follows the models on offer and the network.
        this.stores.connection.update(cx, |c, _| {
            c.subscribe(
                "composer",
                &[
                    events::MODELS_CHANGED,
                    events::SYNC_STATUS,
                    events::HANDOFF_REQUESTED,
                    events::HANDOFF_SETTLED,
                ],
                vec![],
            )
        });
        if this.stores.connection.read(cx).is_connected() {
            this.composer_store.update(cx, |c, cx| c.refresh_models(cx));
        }
        this.sync_selection(cx);
        this.sync_offline(cx);
        this
    }

    fn toast(&self, level: NoticeLevel, text: String, cx: &mut App) {
        self.stores
            .toasts
            .update(cx, |t, cx| t.show(level, text, cx));
    }

    /// Chat › Show Branches…, and the version list's Show All Branches…:
    /// the open chat's branches, as a sheet.
    pub fn show_branches(
        &mut self,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<Entity<crate::views::chat::branches::BranchesSheet>> {
        let chat = self.chat.as_ref()?;
        let store = chat.store.downgrade();
        let chat_id = chat.store.read(cx).chat_id().to_string();
        let tree = self.stores.chat_list.read(cx).tree(&chat_id, cx);
        let names: std::collections::HashMap<String, String> = self
            .composer_store
            .read(cx)
            .models
            .as_ref()
            .map(|m| {
                m.models
                    .iter()
                    .map(|m| (m.id.clone(), m.name.clone()))
                    .collect()
            })
            .unwrap_or_default();
        let title = cx.l10n().desktop_branches_title();
        crate::views::chat::sheets::open(
            window,
            crate::views::chat::branches::WIDTH,
            crate::views::chat::branches::HEIGHT,
            &title,
            cx,
            move |window, cx| {
                crate::views::chat::branches::BranchesSheet::new(store, tree, names, window, cx)
            },
        )
    }

    /// The server suggests carrying on in a new chat with another model
    /// (`chat:handoff`): asks, as the phone does, in a sheet on the main
    /// window; agreeing opens a new chat on that model with the suggested
    /// message in the field, unsent.
    fn ask_handoff(&mut self, request: conduit_protocol::HandoffRequest, cx: &mut Context<Self>) {
        // Each request is asked once: a replay of the one on screen, or of
        // one already settled, presents nothing and keeps the alert it has.
        if !self.handoff_new(&request.request_id) {
            return;
        }
        let Some(window) = cx
            .try_global::<crate::AppState>()
            .and_then(|s| s.main_window)
        else {
            return;
        };
        let rpc = self.stores.connection.read(cx).rpc();
        let pane = cx.entity().downgrade();
        let asked_id = request.request_id.clone();
        // The account it was asked in: another one never gets its chat.
        let scope = self.composer_store.read(cx).scope();
        let closer = window.update(cx, move |_, window, cx| {
            let l10n = cx.l10n().clone();
            let spec = crate::shell::sheet::SheetSpec::new(
                l10n.chat_handoff_prompt_title(&request.model_name),
                l10n.chat_handoff_prompt_message(&request.model_name),
                l10n.chat_handoff_start_new_chat(),
                l10n.chat_handoff_stay_here(),
            );
            let (asked, closer) = crate::shell::sheet::present_sheet_closable(window, spec, cx);
            let request_id = request.request_id.clone();
            let settled = closer.clone();
            window
                .spawn(cx, async move |cx| {
                    let accept = asked.await;
                    // Settled elsewhere: nothing to answer.
                    if settled.is_closed() {
                        return;
                    }
                    let call =
                        rpc.call::<methods::HandoffAnswer>(&conduit_protocol::HandoffAnswer {
                            request_id,
                            accept,
                        });
                    let Ok(answered) = call.await else {
                        return;
                    };
                    if !answered.open {
                        return;
                    }
                    let _ = cx.update(|window, cx| {
                        let _ = pane.update(cx, |p, cx| {
                            p.open_handoff_in(scope, answered.model_id, answered.prompt, window, cx)
                        });
                    });
                })
                .detach();
            closer
        });
        if let Ok(closer) = closer {
            self.handoff_ask = Some((asked_id, closer));
        }
    }

    /// Whether handoff request `id` is neither on screen nor settled.
    fn handoff_new(&self, id: &str) -> bool {
        self.handoff_ask
            .as_ref()
            .is_none_or(|(asked, _)| asked != id)
            && !self.handoff_settled.iter().any(|s| s == id)
    }

    /// [`Self::open_handoff`], only while the account it was asked in
    /// (`scope`, the composer's) is still the active one.
    pub fn open_handoff_in(
        &mut self,
        scope: u64,
        model: Option<String>,
        prompt: Option<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.composer_store.read(cx).scope() != scope {
            return;
        }
        self.open_handoff(model, prompt, window, cx);
    }

    /// A handoff the user agreed to: a new chat on `model`, `prompt` in the
    /// message field.
    pub fn open_handoff(
        &mut self,
        model: Option<String>,
        prompt: Option<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        // A chat that is kept, whatever "temporary by default" says: the
        // user chose it.
        self.temporary_chosen = true;
        self.stores
            .navigation
            .update(cx, |n, cx| n.new_chat(false, cx));
        // Once the composer is on the new chat (the switch, which empties
        // the field, follows this update): the suggested model is picked for
        // it (never for the chat open before), and the suggested message
        // goes in.
        let prompt = prompt.filter(|p| !p.is_empty());
        cx.spawn_in(window, async move |this, cx| {
            let _ = this.update_in(cx, |this, window, cx| {
                if let Some(model) = model {
                    this.composer_store
                        .update(cx, |c, cx| c.select_model(&model, cx));
                }
                if let Some(prompt) = prompt {
                    this.composer
                        .update(cx, |c, cx| c.give_text(&prompt, window, cx));
                }
                this.composer.update(cx, |c, cx| c.focus_input(window, cx));
            });
        })
        .detach();
    }

    /// The open chat's branches can be shown (its detail has loaded, with
    /// the branch rule): Chat › Show Branches… applies.
    pub fn branches(&self, cx: &App) -> bool {
        self.chat
            .as_ref()
            .is_some_and(|c| c.store.read(cx).abilities().branch)
    }

    /// A temporary chat with messages is open: Save Chat applies.
    /// The header's folded controls as More's entries, in fold order, each
    /// doing what its button did (labels as the buttons read them now).
    pub fn folded_menu_items(&self, cx: &App) -> Vec<(String, Box<dyn gpui_kit::Action>)> {
        let l10n = cx.l10n();
        self.folded
            .iter()
            .filter_map(|item| match item {
                HeaderItem::Computer => Some((
                    l10n.computer_title(),
                    Box::new(crate::actions::OpenComputer) as Box<dyn gpui_kit::Action>,
                )),
                HeaderItem::SidePane => {
                    let open = cx
                        .try_global::<crate::AppState>()
                        .is_some_and(|s| s.layout.read(cx).state.side_pane_open);
                    Some((
                        if open {
                            l10n.desktop_menu_hide_side_pane()
                        } else {
                            l10n.desktop_menu_show_side_pane()
                        },
                        Box::new(crate::actions::ToggleSidePane) as Box<dyn gpui_kit::Action>,
                    ))
                }
                _ => None,
            })
            .collect()
    }

    /// The chat's Computer, as its header button opens it.
    pub fn open_computer(&mut self, cx: &mut Context<Self>) {
        if let Some(offer) = self.computer.clone().filter(|c| c.available()) {
            crate::views::terminal::computer::open(
                self.stores.clone(),
                offer.chat_id.clone(),
                offer.status.clone(),
                cx,
            );
        }
    }

    /// What floats over the transcript's top, which its content clears: the
    /// header and, while Find is open, the Find bar under it. The one
    /// source for the transcript's top inset (and so for every reveal).
    fn apply_top_inset(&self, cx: &mut Context<Self>) {
        let header = header::height_for(&cx.conduit().metrics);
        let inset = transcript_top_inset(header, self.find_open);
        if let Some(chat) = &self.chat {
            chat.transcript
                .update(cx, |t, cx| t.set_top_inset(inset, cx));
        }
    }

    /// This new chat's temporary switch, as the composer's clock flips it:
    /// the choice is recorded (it outlasts "temporary by default") and the
    /// same new chat stays, in its folder, with its settings.
    pub fn toggle_temporary(&mut self, cx: &mut Context<Self>) {
        self.composer.update(cx, |c, cx| {
            c.temporary = !c.temporary;
            cx.emit(ChatComposerEvent::Temporary(c.temporary));
            cx.notify();
        });
    }

    pub fn can_save_temporary(&self, cx: &App) -> bool {
        self.chat.as_ref().is_some_and(|c| {
            let s = c.store.read(cx);
            (s.temporary || s.detail.as_ref().is_some_and(|d| d.temporary))
                && !s.messages().is_empty()
                && !s.is_streaming()
        })
    }

    /// Save Chat: the open temporary chat becomes a stored one, and stays
    /// open under its new id.
    pub fn save_temporary(&mut self, _: &mut Window, cx: &mut Context<Self>) {
        let Some(chat) = &self.chat else {
            return;
        };
        let task = chat.store.update(cx, |s, cx| s.save_temporary(cx));
        cx.spawn(async move |this, cx| {
            let Some(saved) = task.await else {
                return;
            };
            let _ = this.update(cx, |p, cx| {
                p.stores
                    .navigation
                    .update(cx, |n, cx| n.open(saved.chat_id.clone(), cx));
                p.stores.chat_list.update(cx, |c, cx| c.refresh(cx));
                let text = cx.l10n().desktop_chat_saved();
                p.toast(NoticeLevel::Success, text, cx);
                cx.notify();
            });
        })
        .detach();
    }

    /// Branch in New Chat made `chat_id`: it opens, and says so.
    pub fn open_forked(&mut self, chat_id: String, cx: &mut Context<Self>) {
        self.stores
            .navigation
            .update(cx, |n, cx| n.open(chat_id, cx));
        self.stores.chat_list.update(cx, |c, cx| c.refresh(cx));
        let text = cx.l10n().chat_branch_fork_opened();
        self.toast(NoticeLevel::Success, text, cx);
    }

    /// "Copied", after a copy action.
    pub fn notify_copied(&mut self, cx: &mut Context<Self>) {
        let text = cx.l10n().desktop_copied();
        self.toast(NoticeLevel::Info, text, cx);
    }

    fn subscribe_hook(&self) -> Subscribe {
        let connection = self.stores.connection.clone();
        Rc::new(move |chat_id: Option<&str>, cx: &mut App| {
            let scopes: Vec<String> = chat_id.into_iter().map(String::from).collect();
            connection.update(cx, |c, _| c.subscribe("chat", CHAT_EVENTS, scopes));
        })
    }

    /// What `/files` takes as the server: the active account's own id
    /// (its `connection.id`, the core's active server config), not the
    /// `server_id` it shares with other accounts on the same server, which
    /// the daemon refuses as "not the active server".
    fn server_id(&self, cx: &App) -> Option<String> {
        self.stores
            .accounts
            .read(cx)
            .active()
            .map(|a| a.connection.id.clone())
    }

    /// Follows the navigation store's selection.
    fn sync_selection(&mut self, cx: &mut Context<Self>) {
        // A request for the message box is for the arrival it was made for:
        // once the navigation shows something else, it goes.
        let shown = self.stores.navigation.read(cx).selection();
        if self
            .keyboard_asked
            .as_ref()
            .is_some_and(|asked| asked != shown)
        {
            self.keyboard_asked = None;
        }
        self.follow_selection(cx);
        self.report_shown(cx);
    }

    fn follow_selection(&mut self, cx: &mut Context<Self>) {
        let selection = self.stores.navigation.read(cx).selection().clone();
        // A Hermes session's chat opens in this pane as any chat does.
        let selection = match selection.chat_id() {
            Some(id) => Selection::Chat(id),
            None => selection,
        };
        match selection {
            Selection::Chat(id) => {
                self.temporary_hand_chosen = false;
                if let Some(chat) = &self.chat {
                    let current = chat.store.read(cx).chat_id().to_string();
                    let resolved = self.stores.router.read(cx).resolve(&current);
                    if current == id {
                        // Back from another area's item: shown again, and
                        // read as an opened chat is.
                        let back = !self.chat_on_screen && self.window_shown;
                        self.chat_on_screen = self.window_shown;
                        if back {
                            self.stores
                                .chat_list
                                .update(cx, |c, cx| c.mark_read(&id, cx));
                        }
                        return;
                    }
                    if resolved == id {
                        chat.store.update(cx, |s, cx| s.remap(&current, &id, cx));
                        self.composer_store
                            .update(cx, |c, cx| c.rekey_chat(&current, &id, cx));
                        self.chat_on_screen = self.window_shown;
                        return;
                    }
                }
                self.switch_draft(
                    Some(DraftKey {
                        chat_id: Some(id.clone()),
                        folder_id: None,
                    }),
                    cx,
                );
                self.open_chat(id, cx);
                self.sync_call_offer(cx);
            }
            // Another area's item: the main window shows its pane, and the
            // chat stays loaded for when it comes back.
            Selection::Area(_) => {
                self.leave_chat(cx);
                return;
            }
            Selection::New { temporary } => {
                // A new chat starts temporary when the setting says so,
                // unless the switch was just moved by hand.
                let chosen = std::mem::take(&mut self.temporary_chosen);
                self.temporary_hand_chosen = chosen;
                let temporary = if chosen {
                    temporary
                } else {
                    temporary || self.composer_store.read(cx).prefs.temporary_by_default
                };
                // A temporary chat keeps no draft, but starts in its folder
                // all the same.
                let folder = self
                    .stores
                    .navigation
                    .read(cx)
                    .new_chat_folder()
                    .map(str::to_string);
                let text = self.composer.read(cx).text(cx);
                self.composer_store
                    .update(cx, |c, cx| c.switch_new_chat(folder, temporary, &text, cx));
                self.leave_chat(cx);
                self.chat = None;
                self.forget_context_offer(cx);
                // The menus were built for this selection before the pane
                // followed it: Read Aloud follows the chat now shown.
                cx.defer(crate::menus::refresh_menus);
                self.sync_speech(cx);
                self.sync_call_offer(cx);
                self.prompt_card.update(cx, |p, cx| p.set_store(None, cx));
                self.queue_edit = None;
                // Nothing to find in a new chat.
                self.find_open = false;
                (self.subscribe_hook())(None, cx);
                self.composer.update(cx, |c, cx| {
                    c.new_chat = true;
                    c.temporary = temporary;
                    c.streaming = false;
                    c.queue_offer = false;
                    c.message_pair = false;
                    cx.notify();
                });
            }
        }
        cx.notify();
    }

    /// A Hermes session another Hermes app owns, in place of the composer
    /// (the phone's `HermesReadOnlySessionNotice`): who owns it, what each
    /// way on does, and the two ways on.
    fn hermes_read_only_notice(
        &self,
        hermes: &conduit_protocol::HermesChatDto,
        t: &conduit_components::theme::ConduitTheme,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l10n = cx.l10n().clone();
        let r = t.roles;
        let notice = if hermes.owner.trim().is_empty() {
            l10n.hermes_read_only_session_notice()
        } else {
            l10n.hermes_read_only_session_notice_from(&hermes.owner)
        };
        let explanation = l10n.hermes_continue_choice_explanation();
        let busy = self.hermes_continuing;
        let button = |id: &'static str, label: String, copy: bool| {
            let pane = cx.entity().downgrade();
            let mut b = conduit_components::views::kit::Button::new(id, label)
                .disabled(busy)
                .on_click(Rc::new(move |_, _, cx| {
                    let _ = pane.update(cx, |p, cx| p.continue_hermes(copy, cx));
                }));
            if copy {
                b = b.primary();
            }
            b
        };
        div()
            .id("hermes-read-only-notice")
            .role(Role::Group)
            .aria_label(SharedString::from(notice.clone()))
            .w_full()
            .px(px(14.))
            .py(px(12.))
            .rounded(px(12.))
            .bg(conduit_components::views::kit::raised_fill(t))
            .border_1()
            .border_color(r.border)
            .flex()
            .flex_col()
            .gap(px(10.))
            .child(
                div()
                    .flex()
                    .items_start()
                    .gap(px(10.))
                    .child(div().pt(px(1.)).child(conduit_components::assets::icon(
                        IconName::Eye,
                        15.,
                        r.text_subtle,
                    )))
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .flex()
                            .flex_col()
                            .gap(px(4.))
                            .child(
                                div()
                                    .text_size(px(t.metrics.control))
                                    .text_color(r.text)
                                    .child(SharedString::from(notice)),
                            )
                            .child(
                                div()
                                    .text_size(px(t.metrics.small))
                                    .text_color(r.text_subtle)
                                    .child(SharedString::from(explanation)),
                            ),
                    ),
            )
            .child(
                div()
                    .flex()
                    .justify_end()
                    .gap(px(8.))
                    .child(button(
                        "hermes-continue-here",
                        l10n.hermes_continue_here(),
                        false,
                    ))
                    .child(button(
                        "hermes-continue-in-copy",
                        l10n.hermes_continue_in_copy(),
                        true,
                    )),
            )
            .into_any_element()
    }

    /// A shared chat opened from its link, in place of the composer: who
    /// may write in it, and Clone Chat when the account may import chats.
    fn shared_link_notice(
        &self,
        shared: &conduit_protocol::SharedLinkChatDto,
        t: &conduit_components::theme::ConduitTheme,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l10n = cx.l10n().clone();
        // SPEC's Read-only Notice in the composer's place, with Clone Chat
        // as its action when the link allows a copy.
        let clone = shared.can_clone.then(|| {
            let pane = cx.entity().downgrade();
            conduit_components::views::kit::Button::new(
                "shared-link-clone",
                l10n.desktop_clone_chat(),
            )
            .primary()
            .radius(14.)
            .disabled(self.cloning_shared)
            .on_click(Rc::new(move |_, _, cx| {
                let _ = pane.update(cx, |p, cx| p.clone_shared(cx));
            }))
            .into_any_element()
        });
        conduit_components::views::composer::composer_notice(
            "shared-link-notice",
            IconName::Lock,
            l10n.read_only_shared_chat(),
            clone,
            t,
        )
        .into_any_element()
    }

    /// Clone Chat on the open shared chat: the copy opens. One request at
    /// a time: a press while one is out does nothing; after a failure the
    /// button is back for another try.
    pub fn clone_shared(&mut self, cx: &mut Context<Self>) {
        let Some(chat_id) = self.open_chat_id(cx) else {
            return;
        };
        if self.cloning_shared {
            return;
        }
        self.cloning_shared = true;
        cx.notify();
        let pane = cx.entity().downgrade();
        crate::views::shared_link::clone(
            &self.stores,
            &chat_id,
            move |copy, cx| {
                let _ = pane.update(cx, |p, cx| {
                    p.cloning_shared = false;
                    cx.notify();
                });
                if let Some(id) = copy {
                    crate::desktop::open_request(
                        crate::shell::deep_link::OpenRequest::Chat { id },
                        cx,
                    );
                }
            },
            cx,
        );
    }

    /// Continue Here (`copy` false) or Continue in a Copy, from the open
    /// read-only Hermes chat: the session it goes on in opens.
    pub fn continue_hermes(&mut self, copy: bool, cx: &mut Context<Self>) {
        let Some(chat_id) = self.open_chat_id(cx) else {
            return;
        };
        if self.hermes_continuing {
            return;
        }
        self.hermes_continuing = true;
        cx.notify();
        let pane = cx.entity().downgrade();
        crate::views::hermes_sessions::continue_chat(
            &self.stores,
            &chat_id,
            copy,
            move |cx| {
                let _ = pane.update(cx, |p, cx| {
                    p.hermes_continuing = false;
                    cx.notify();
                });
            },
            cx,
        );
    }

    /// Opens or closes the open chat's task checklist.
    pub fn set_tasks_open(&mut self, open: bool, cx: &mut Context<Self>) {
        self.tasks_open = open;
        cx.notify();
    }

    /// Takes Settings › Chat's choices into the composer. A new chat nobody
    /// has touched follows a changed "temporary by default" too: the first
    /// one opens before the settings have arrived.
    fn adopt_prefs(&mut self, cx: &mut Context<Self>) {
        let prefs = ComposerPrefs::from_settings(self.stores.app_settings.read(cx).settings());
        let store = self.composer_store.read(cx);
        if store.prefs == prefs {
            return;
        }
        let default_moved = store.prefs.temporary_by_default != prefs.temporary_by_default;
        let untouched = store.attachments.is_empty()
            && store.context.is_empty()
            && self.composer.read(cx).text(cx).trim().is_empty();
        self.composer_store
            .update(cx, |c, cx| c.set_prefs(prefs, cx));
        let new_chat = matches!(
            self.stores.navigation.read(cx).selection(),
            Selection::New { .. }
        );
        if default_moved && untouched && new_chat && !self.temporary_hand_chosen {
            self.sync_selection(cx);
        }
    }

    /// Keeps what the composer holds for the chat it was typed in, and shows
    /// the next chat's draft once it is read.
    fn switch_draft(&mut self, key: Option<DraftKey>, cx: &mut Context<Self>) {
        if self.composer_store.read(cx).draft_key() == key.as_ref() {
            return;
        }
        let text = self.composer.read(cx).text(cx);
        self.composer_store
            .update(cx, |c, cx| c.switch_draft(key, &text, cx));
    }

    /// The chat shown goes: Chat › Context & Usage… with it, and the next
    /// chat's detail offers it again (or not).
    fn forget_context_offer(&mut self, cx: &mut Context<Self>) {
        if self.context_offered.replace(false) {
            cx.defer(crate::menus::refresh_menus);
        }
    }

    /// The chat on screen stops being shown, for another chat, a new one
    /// or another area's item: it is read up to now.
    fn leave_chat(&mut self, cx: &mut Context<Self>) {
        let Some(left) = self.chat_left(cx) else {
            return;
        };
        self.stores
            .chat_list
            .update(cx, |c, cx| c.mark_left(&left, cx));
    }

    /// The chat on screen, which stops being shown. None while nothing is
    /// shown, or once another account is in: the daemon answers for that
    /// one, which can reach here before the account observer does.
    fn chat_left(&mut self, cx: &mut Context<Self>) -> Option<String> {
        if !std::mem::take(&mut self.chat_on_screen)
            || self.stores.accounts.read(cx).scope_key() != self.account
        {
            return None;
        }
        Some(self.chat.as_ref()?.store.read(cx).chat_id().to_string())
    }

    /// The main window leaves the screen, hidden to the menu bar, closed,
    /// minimized or hidden with the app: its chat is left, and nothing shows
    /// there until it is back.
    pub fn window_closing(&mut self, cx: &mut Context<Self>) {
        self.window_shown = false;
        self.leave_chat(cx);
        self.report_shown(cx);
    }

    /// The main window is back on screen, and with it the chat it shows.
    /// Only a window that was hidden comes back: one the user merely
    /// switched away from never left the screen.
    pub fn window_shown(&mut self, cx: &mut Context<Self>) {
        if std::mem::replace(&mut self.window_shown, true) {
            return;
        }
        let shown = self.stores.navigation.read(cx).selection().chat_id();
        let Some(id) = self
            .chat
            .as_ref()
            .map(|c| c.store.read(cx).chat_id().to_string())
            .filter(|id| shown.as_deref() == Some(id.as_str()))
        else {
            return;
        };
        self.chat_on_screen = true;
        // Shown again: read as an opened chat is, a mark of unread made
        // before included.
        self.stores
            .chat_list
            .update(cx, |c, cx| c.mark_read(&id, cx));
        self.report_shown(cx);
    }

    /// Tells the daemon which chat is on screen, when that changed: the
    /// core reads each change of its stored copy while it shows. Only the
    /// account it showed the chat for has it on screen.
    fn report_shown(&mut self, cx: &mut Context<Self>) {
        let shown = self
            .chat
            .as_ref()
            .filter(|_| {
                self.chat_on_screen && self.stores.accounts.read(cx).scope_key() == self.account
            })
            .map(|c| c.store.read(cx).chat_id().to_string());
        let rpc = self.stores.connection.read(cx).rpc();
        self.shown_report
            .report(shown, &rpc, cx, |pane| &mut pane.shown_report);
    }

    /// The app quits: the chat on screen is left, by a read the quit waits
    /// for.
    pub fn leave_on_quit(
        &mut self,
        cx: &mut Context<Self>,
    ) -> Option<(String, crate::stores::chat_list::QuitRead)> {
        let left = self.chat_left(cx)?;
        let read = self
            .stores
            .chat_list
            .update(cx, |c, _| c.mark_left_on_quit(&left))?;
        Some((left, read))
    }

    /// Opens `id` in a fresh store and transcript. Opening reads it, when
    /// the window shows it, and the chat left is read up to now.
    fn open_chat(&mut self, id: String, cx: &mut Context<Self>) -> Entity<ChatStore> {
        self.forget_context_offer(cx);
        // A command held for the last chat's details is not this chat's.
        self.held_command = None;
        // The menus were built for this selection before the pane opened
        // the chat: Read Aloud follows it now.
        cx.defer(crate::menus::refresh_menus);
        self.leave_chat(cx);
        if self.window_shown {
            self.stores
                .chat_list
                .update(cx, |c, cx| c.mark_read(&id, cx));
        }
        let rpc = self.stores.connection.read(cx).rpc();
        let subscribe = self.subscribe_hook();
        let store = cx.new(|cx| ChatStore::new(rpc, subscribe, id.clone(), cx));
        crate::stores::chat::ActedAnswers::track(&store, cx);
        let switches = ComposerStore::switches_reader(self.composer_store.downgrade());
        store.update(cx, |s, _| s.set_switches(switches));
        let host = RowHost {
            store: store.downgrade(),
            pane: RowSink::Pane(cx.entity().downgrade()),
            server_id: self.server_id(cx),
            composer: Some(self.composer_store.downgrade()),
        };
        let transcript = cx.new(|cx| Transcript::new(store.clone(), host, cx));
        // Settings › Chat › Message Actions lays out each answer's actions.
        let prefs = self
            .stores
            .app_settings
            .read(cx)
            .settings()
            .inline_message_actions
            .clone();
        let pane = cx.entity().downgrade();
        transcript.update(cx, |t, cx| {
            t.set_action_prefs(prefs, cx);
            t.set_on_branches(Rc::new(move |window, cx| {
                let _ = pane.update(cx, |p, cx| {
                    p.show_branches(window, cx);
                });
            }));
        });
        self.prompt_card
            .update(cx, |p, cx| p.set_store(Some(store.clone()), cx));
        self.tasks_open = false;
        // The find bar stays open over the next chat, finding the same text.
        let query = self.find_input.read(cx).value().to_string();
        if self.find_open && !query.is_empty() {
            transcript.update(cx, |t, cx| t.set_find(Some(query), cx));
        }
        let subscriptions = vec![
            cx.observe(&store, move |this, store, cx| {
                // An answer waiting for Auto-Playback may have settled.
                if !this.playback.waiting.is_empty() {
                    this.play_next(cx);
                }
                // The details a held command waited for are in.
                if store.read(cx).detail.is_some()
                    && let Some((text, window)) = this.held_command.take()
                {
                    let pane = cx.entity().downgrade();
                    cx.defer(move |cx| {
                        let _ = window.update(cx, |_, window, cx| {
                            let _ = pane.update(cx, |p, cx| p.run_held_command(&text, window, cx));
                        });
                    });
                }
                // Chat › Context & Usage… comes with a Hermes chat, and
                // Compact Chat with an Open WebUI chat its server compacts.
                let context = store
                    .read(cx)
                    .detail
                    .as_ref()
                    .is_some_and(|d| d.abilities.hermes_context || d.abilities.compact);
                if this.context_offered.replace(context) != context {
                    cx.defer(crate::menus::refresh_menus);
                }
                let streaming = store.read(cx).is_streaming();
                if streaming {
                    let id = store.read(cx).chat_id().to_string();
                    this.stores
                        .chat_list
                        .update(cx, |c, _| c.note_answered(&id));
                }
                let offer = store.read(cx).queue_offered();
                let pair = store.read(cx).can_branch() && store.read(cx).abilities().branch;
                let started = this.composer.update(cx, |c, cx| {
                    let started = streaming && !c.streaming;
                    if c.streaming != streaming || c.queue_offer != offer || c.message_pair != pair
                    {
                        c.streaming = streaming;
                        c.queue_offer = offer;
                        c.message_pair = pair;
                        cx.notify();
                    }
                    started
                });
                // A gateway says whether it can redirect once a chat is open
                // on it, which may be after the options were read: asked
                // again as a turn starts, while Redirect is not offered.
                let options = &this.composer_store.read(cx).options;
                if started && options.steer && !options.redirect {
                    this.composer_store
                        .update(cx, |c, cx| c.refresh_options(cx));
                }
                cx.notify();
            }),
            cx.subscribe(
                &store,
                |this, store_for_finish, event: &ChatStoreEvent, cx| {
                    let l10n = cx.l10n().clone();
                    match event {
                        // The prompt card says so itself.
                        ChatStoreEvent::Failed {
                            action: ChatAction::Prompt,
                            ..
                        } => {}
                        // The side pane's (the main window binds it).
                        ChatStoreEvent::ArtifactCompleted { .. } => {}
                        ChatStoreEvent::Failed { action, reason, .. } => {
                            // Not read again: a held command stays in the draft.
                            if *action == ChatAction::Load {
                                this.held_command = None;
                            }
                            let text = failure_text(*action, reason.as_deref(), &l10n);
                            this.toast(NoticeLevel::Warning, text, cx);
                        }
                        ChatStoreEvent::Missing => cx.notify(),
                        // For the app's view in the transcript; the transcript
                        // scrolls for a version shown itself.
                        ChatStoreEvent::McpApp(_) | ChatStoreEvent::VersionShown => {}
                        ChatStoreEvent::AnswerFinished { message_id, text } => {
                            let chat_id = store_for_finish.read(cx).chat_id().to_string();
                            this.answer_finished(chat_id, message_id.clone(), text.clone(), cx);
                        }
                        // Heard as well as drawn: the row's error block is an
                        // alert, which screen readers don't speak by itself.
                        ChatStoreEvent::AnswerFailed { error } => {
                            conduit_components::announce::announce(
                                crate::views::chat::blocks::error_text(error, &l10n),
                                conduit_components::announce::Priority::High,
                                cx,
                            );
                        }
                        ChatStoreEvent::Queued { state } => {
                            let (text, priority) =
                                crate::views::chat::rows::queued_announcement(*state, &l10n);
                            conduit_components::announce::announce(text, priority, cx);
                        }
                        ChatStoreEvent::InsertText { text } => {
                            // The composition the words were given to: written
                            // into it only while it is still the one shown.
                            let ticket = this.composer_store.read(cx).ticket();
                            let (pane, text) = (cx.entity().downgrade(), text.clone());
                            let Some(handle) = cx
                                .try_global::<crate::AppState>()
                                .and_then(|s| s.main_window)
                            else {
                                return;
                            };
                            cx.defer(move |cx| {
                                let _ = handle.update(cx, |_, window, cx| {
                                    pane.update(cx, |p, cx| {
                                        p.take_given_text(ticket, &text, window, cx)
                                    })
                                });
                            });
                        }
                    }
                },
            ),
        ];
        self.composer.update(cx, |c, cx| {
            c.new_chat = false;
            c.temporary = false;
            c.streaming = false;
            c.message_pair = false;
            cx.notify();
        });
        // The model label follows what the daemon has selected now (a first
        // send lets the daemon pick one).
        self.composer_store.update(cx, |c, cx| c.refresh_models(cx));
        self.chat = Some(OpenChat {
            store: store.clone(),
            transcript,
            _subscriptions: subscriptions,
        });
        self.chat_on_screen = self.window_shown;
        self.sync_speech(cx);
        cx.notify();
        store
    }

    fn on_connection(&mut self, event: &ConnectionEvent, cx: &mut Context<Self>) {
        match event {
            ConnectionEvent::Connected { .. } => {
                if let Some(chat) = &self.chat {
                    chat.store.update(cx, |s, cx| s.on_reconnected(cx));
                }
                self.shown_report.reconnected();
                self.report_shown(cx);
                // A new daemon session: the order of model answers starts
                // again (the open chat, draft and attachments stay).
                self.composer_store.update(cx, |c, cx| c.reconnected(cx));
                // A new daemon session: handles and the Computer offer anew.
                crate::views::terminal::chat::forget_handles(cx);
                self.computer_revision += 1;
                cx.notify();
            }
            ConnectionEvent::Gap => {
                if let Some(chat) = &self.chat {
                    chat.store.update(cx, |s, cx| s.fetch(cx));
                }
            }
            ConnectionEvent::Daemon(event) => {
                match event.as_ref() {
                    Event::ModelsChanged | Event::AccountsChanged(_) => {
                        self.composer_store.update(cx, |c, cx| c.refresh_models(cx));
                    }
                    Event::SyncStatus(_) => self.sync_offline(cx),
                    Event::HandoffRequested(request) => self.ask_handoff(request.clone(), cx),
                    // Answered in another window, or out of time: its
                    // question here goes, unanswered.
                    Event::HandoffSettled(settled) => {
                        if self.handoff_settled.len() >= 32 {
                            self.handoff_settled.pop_front();
                        }
                        self.handoff_settled.push_back(settled.request_id.clone());
                        if let Some((id, closer)) = self.handoff_ask.take() {
                            if id == settled.request_id {
                                closer.close(cx);
                            } else {
                                self.handoff_ask = Some((id, closer));
                            }
                        }
                    }
                    Event::TerminalDisplayFile(request)
                        if self.open_chat_id(cx).as_deref() == Some(request.chat_id.as_str()) =>
                    {
                        if let Some(window) = cx
                            .try_global::<crate::AppState>()
                            .and_then(|s| s.main_window)
                        {
                            crate::views::terminal::chat::display_file(
                                self.stores.clone(),
                                window,
                                request.clone(),
                                cx,
                            );
                        }
                    }
                    _ => {}
                }
                if let Some(chat) = &self.chat {
                    chat.store.update(cx, |s, cx| s.on_event(event, cx));
                }
            }
            ConnectionEvent::LocalDataReset { .. } | ConnectionEvent::Reachable => {}
        }
    }

    fn sync_offline(&mut self, cx: &mut Context<Self>) {
        let connection = self.stores.connection.read(cx);
        let offline = !connection.is_connected() || connection.online() == Some(false);
        // The window's pill says the state once; Send, dimmed, says why in
        // its tooltip (no second word beside it).
        let reason = offline
            .then(|| crate::views::status::send_waits(&connection.status(true, None), cx.l10n()));
        if self.composer.read(cx).offline != offline {
            // Chat › Start Voice Call follows the window going offline and back.
            cx.defer(crate::menus::refresh_menus);
        }
        self.composer.update(cx, |c, cx| {
            if c.offline != offline || c.offline_reason != reason || c.offline_word.is_some() {
                c.offline = offline;
                c.offline_reason = reason;
                c.offline_word = None;
                cx.notify();
            }
        });
    }

    // ── Sending ─────────────────────────────────────────────────────────

    /// Sends `text` with the composer's options: in the open chat, or as a
    /// new chat.
    pub fn send_text(
        &mut self,
        text: String,
        mentions: Vec<ComposerMentionDto>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.run_compact_command(&text, window, cx) || self.run_hermes_command(&text, window, cx)
        {
            return;
        }
        self.send_text_as_typed(text, mentions, window, cx);
    }

    /// A message not sent because a file is shown failed
    /// ([`ComposerStore::take_turn`]): its text and recordings stay in the
    /// composer, and the notice says why. Whatever sent it (the composer, a
    /// suggested follow-up, a held command), nothing goes without the file.
    fn keep_for_failed_files(
        &mut self,
        text: &str,
        mentions: &[ComposerMentionDto],
        recordings: Option<u64>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let why = cx.l10n().desktop_send_blocked_by_failed_attachment();
        self.toast(NoticeLevel::Warning, why, cx);
        self.composer.update(cx, |c, cx| {
            c.recordings_kept(recordings, cx);
            c.restore_with(text, mentions, window, cx)
        });
    }

    /// [`Self::send_text`] with no Hermes command read in `text`: the words
    /// `/queue` hands on go as they are.
    fn send_text_as_typed(
        &mut self,
        text: String,
        mentions: Vec<ComposerMentionDto>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if text.trim().is_empty() && !self.composer_store.read(cx).has_attachments() {
            return;
        }
        // A new chat's first message is still on its way: keep this one in
        // the composer rather than starting a second chat. So too before the
        // chat's own list answers (a follow-up from its transcript): the
        // turn would name another chat's model.
        if (self.chat.is_none() && self.first_send_pending(cx))
            || !self.composer_store.read(cx).can_name_model()
        {
            self.composer_store.update(cx, |c, cx| c.ask_list_again(cx));
            self.composer.update(cx, |c, cx| {
                // Not sent: its recordings stay with the draft too.
                let held = c.take_sent_recordings();
                c.recordings_kept(held, cx);
                c.restore_with(&text, &mentions, window, cx)
            });
            return;
        }
        let files = self.composer_store.read(cx).pending_files();
        let model = self
            .composer_store
            .read(cx)
            .next_model()
            .map(|m| m.name.clone());
        // Given back with the text if the send fails.
        let held = self.composer.update(cx, |c, _| c.take_sent_recordings());
        let used = self
            .composer_store
            .read(cx)
            .one_shot()
            .with_mentions(mentions.clone())
            .with_recordings(held);
        let Some(options) = self
            .composer_store
            .update(cx, |c, cx| c.take_turn(mentions.clone(), cx))
        else {
            self.keep_for_failed_files(&text, &mentions, used.recordings, window, cx);
            return;
        };
        let pending = PendingMessage {
            files,
            ..PendingMessage::new(text.clone())
        };
        // Whose settings the first message carries (not their values).
        let sent_params = self.composer_store.read(cx).params_owner();
        let compare = options.compare_models.clone();
        if let Some(chat) = &self.chat {
            let turn = options.into_turn(text.clone(), None, false);
            let task = chat.store.update(cx, |s, cx| {
                s.model_hint = model;
                s.compare_hint = compare;
                s.send(turn, pending, cx)
            });
            chat.transcript.update(cx, |t, cx| t.scroll_to_end(cx));
            let composer = self.composer.downgrade();
            let models = self.composer_store.downgrade();
            cx.spawn_in(window, async move |this, cx| {
                if let Err(e) = task.await {
                    let _ = composer
                        .update_in(cx, |c, window, cx| c.give_back(&text, used, window, cx));
                    // One notice: on the file's chip, else the send's own.
                    let marked = models
                        .update(cx, |m, cx| m.refused_at_send(&e, cx))
                        .unwrap_or(false);
                    if !marked && e.args.contains_key("fileId") {
                        let _ = this.update(cx, |p, cx| {
                            let text = failure_text(
                                ChatAction::Send,
                                e.args.get("reason").map(String::as_str),
                                cx.l10n(),
                            );
                            p.toast(NoticeLevel::Warning, text, cx);
                        });
                    }
                } else {
                    let _ = composer.update(cx, |c, cx| c.recordings_taken(held, cx));
                }
                // `turns.send` with no model lets the daemon pick (and keep)
                // one: the label shows it without opening the picker.
                let _ = models.update(cx, |m, cx| m.refresh_models(cx));
            })
            .detach();
            return;
        }
        let temporary = match self.stores.navigation.read(cx).selection() {
            Selection::New { temporary } => *temporary,
            Selection::Chat(_) | Selection::Area(_) => false,
        } || self.composer.read(cx).temporary;
        let turn = options.into_turn(text.clone(), None, temporary);
        let call = self
            .stores
            .connection
            .read(cx)
            .rpc()
            .call::<methods::TurnsSend>(&turn);
        // "New Chat in Folder": the daemon makes the chat in the folder (the
        // composer keeps which, a temporary chat's too), so the folder's
        // prompt and knowledge apply to the first answer.
        // The composition it was sent from: replaced meanwhile (a fresh
        // Clipboard or Compose in the same new chat), it is not taken over,
        // nor does it hold the fresh one's send back.
        let ticket = self.composer_store.read(cx).ticket();
        self.starting = Some(ticket);
        // The new chat this send came from: if the user has gone elsewhere
        // by the reply, the chat is made but not opened over their choice.
        // A new chat in a folder is the same selection in another folder:
        // the folder counts too.
        let place = |n: &crate::stores::navigation::NavigationStore| {
            (
                n.selection().clone(),
                n.new_chat_folder().map(str::to_string),
            )
        };
        let origin = place(self.stores.navigation.read(cx));
        let account = self.account.clone();
        cx.notify();
        cx.spawn_in(window, async move |this, cx| {
            let result = call.await;
            let _ = this.update_in(cx, |this, window, cx| {
                // Another account since: this send is the last one's. It
                // opens, rekeys and clears nothing here (the account change
                // already ended its wait).
                if this.account != account {
                    return;
                }
                // Its own wait only: a later send owns it now otherwise.
                if this.starting == Some(ticket) {
                    this.starting = None;
                }
                let still_here = place(this.stores.navigation.read(cx)) == origin
                    && this.composer_store.read(cx).holds(ticket);
                match result {
                    // Made (in its folder, by the daemon), but not opened over
                    // where the user went since. Its settings went with it.
                    Ok(_) if !still_here => {
                        this.composer_store
                            .update(cx, |m, cx| m.forget_sent_params(sent_params.as_ref(), cx));
                        this.composer
                            .update(cx, |c, cx| c.recordings_taken(held, cx));
                    }
                    Ok(accepted) => {
                        this.composer
                            .update(cx, |c, cx| c.recordings_taken(held, cx));
                        // Its folder's model and its own settings went with it.
                        this.composer_store.update(cx, |m, cx| m.new_chat_sent(cx));
                        let greeting = this.greeting(cx);
                        let store = this.open_chat(accepted.chat_id.clone(), cx);
                        this.handoff = Some(Handoff {
                            start: cx.background_executor().now(),
                            greeting,
                            temporary,
                        });
                        store.update(cx, |s, cx| {
                            s.model_hint = model;
                            s.compare_hint = compare;
                            s.started(pending, &accepted, temporary, cx)
                        });
                        let id = accepted.chat_id.clone();
                        // What was typed while it waited, and what is typed
                        // next, is the new chat's draft (open first, so the
                        // selection finds it already open).
                        let text = this.composer.read(cx).text(cx);
                        this.composer_store.update(cx, |c, cx| {
                            c.adopt_draft(
                                DraftKey {
                                    chat_id: Some(id.clone()),
                                    folder_id: None,
                                },
                                &text,
                                cx,
                            )
                        });
                        this.stores.navigation.update(cx, |n, cx| n.open(id, cx));
                        this.composer.update(cx, |c, cx| c.focus_input(window, cx));
                    }
                    Err(e) => {
                        log::warn!("turns.send (new chat): {e}");
                        this.composer
                            .update(cx, |c, cx| c.give_back(&text, used, window, cx));
                        // A file the daemon refused says so on its own chip.
                        if !this
                            .composer_store
                            .update(cx, |m, cx| m.refused_at_send(&e, cx))
                        {
                            let msg = cx.l10n().desktop_action_failed();
                            this.toast(NoticeLevel::Warning, msg, cx);
                        }
                    }
                }
                this.composer_store.update(cx, |m, cx| m.refresh_models(cx));
                cx.notify();
            });
        })
        .detach();
    }

    /// Queues `text`, with the composer's files and context, behind the
    /// open chat's running answer. Refused: it goes back in the composer.
    fn queue_text(
        &mut self,
        text: String,
        mentions: Vec<ComposerMentionDto>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        // `/compact` is never queued as words: while an answer runs it is
        // refused, as Open WebUI's web client refuses it.
        if self.run_compact_command(&text, window, cx) {
            return;
        }
        let Some(chat) = &self.chat else {
            return;
        };
        let chat_id = chat.store.read(cx).chat_id().to_string();
        // Given back with the text if the queue refuses it.
        let held = self.composer.update(cx, |c, _| c.take_sent_recordings());
        let used = self
            .composer_store
            .read(cx)
            .one_shot()
            .with_mentions(mentions.clone())
            .with_recordings(held);
        let Some(options) = self
            .composer_store
            .update(cx, |c, cx| c.take_turn(mentions.clone(), cx))
        else {
            self.keep_for_failed_files(&text, &mentions, used.recordings, window, cx);
            return;
        };
        let add = options.into_queued(text.clone(), chat_id);
        let task = chat.store.update(cx, |s, cx| s.queue_add(add, cx));
        cx.spawn_in(window, async move |this, cx| {
            let queued = task.await;
            let _ = this.update_in(cx, |this, window, cx| {
                if queued {
                    this.composer
                        .update(cx, |c, cx| c.recordings_taken(held, cx));
                    // The queue lives only while Conduit is open: said once.
                    if !std::mem::replace(&mut this.queue_noted, true) {
                        let note = cx.l10n().queued_drafts_session_note();
                        this.toast(NoticeLevel::Info, note, cx);
                    }
                } else {
                    this.composer
                        .update(cx, |c, cx| c.give_back(&text, used, window, cx));
                }
            });
        })
        .detach();
    }

    /// Hands `text` to the running Hermes turn (`steer`), or as the next
    /// message. Hermes not saying whether the turn saw it keeps the text, and
    /// says so.
    /// A Hermes command the window answers itself, as Hermes Desktop does
    /// (the catalog names its action): `/btw` and `/bg` ask apart from the
    /// turn, `/new`, `/stop`, `/undo`, `/retry`, `/agents` and `/compress` do
    /// what their menu commands do, and `/steer` and `/queue` hand their
    /// words to the running turn (or send them, when none runs). True when
    /// it was one.
    fn run_hermes_command(
        &mut self,
        text: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        let Some((action, arg)) = self
            .composer_store
            .read(cx)
            .hermes_command(text)
            .and_then(|(c, arg)| Some((c.action.clone()?, arg.to_string())))
        else {
            return false;
        };
        // An action this window does not know: the message goes as typed.
        if !matches!(
            action.as_str(),
            "btw"
                | "background"
                | "newChat"
                | "stop"
                | "undo"
                | "retry"
                | "agents"
                | "compress"
                | "steer"
                | "queue"
                | "rollback"
        ) {
            return false;
        }
        let streaming = self
            .chat
            .as_ref()
            .is_some_and(|c| c.store.read(cx).is_streaming());
        let chat_id = self
            .chat
            .as_ref()
            .map(|c| c.store.read(cx).chat_id().to_string());
        // Asked of the chat's session: a new chat has none yet, and its
        // message goes as typed.
        let needs_chat = matches!(
            action.as_str(),
            "btw" | "background" | "undo" | "agents" | "compress" | "rollback"
        );
        if needs_chat && chat_id.is_none() {
            return false;
        }
        // Whether the chat has checkpoints is not known until its details
        // are in: the command stays in the draft, never sent as words.
        let details_pending = self
            .chat
            .as_ref()
            .is_some_and(|c| c.store.read(cx).detail.is_none());
        if action == "rollback" && details_pending {
            // A read that failed is asked again; the command runs once it
            // answers, or stays in the draft if that read fails too.
            if let Some(chat) = &self.chat
                && !chat.store.read(cx).loading
            {
                chat.store.update(cx, |s, cx| s.fetch(cx));
            }
            self.held_command = Some((text.to_string(), window.window_handle()));
            let held = self.composer.update(cx, |c, _| c.take_sent_recordings());
            let used = self
                .composer_store
                .read(cx)
                .text_only()
                .with_recordings(held);
            self.composer
                .update(cx, |c, cx| c.give_back(text, used, window, cx));
            return true;
        }
        // Another app's session has no checkpoints view here: the gateway
        // answers the command itself.
        if action == "rollback" && !self.hermes_checkpoints(cx) {
            return false;
        }
        // `/steer` and `/queue` hand their words on, which take the
        // recordings themselves.
        if matches!(action.as_str(), "steer" | "queue") && !arg.is_empty() {
            if streaming {
                let mode = if action == "steer" {
                    BusyMode::Steer
                } else {
                    BusyMode::Next
                };
                self.steer_text_as_typed(arg, vec![], mode, window, cx);
            } else {
                self.send_text_as_typed(arg, vec![], window, cx);
            }
            return true;
        }
        // The command's text goes back only to the draft it came from, with
        // its recordings; done, they go with it.
        let held = self.composer.update(cx, |c, _| c.take_sent_recordings());
        let used = self
            .composer_store
            .read(cx)
            .text_only()
            .with_recordings(held);
        let wants_words = matches!(action.as_str(), "btw" | "background" | "steer" | "queue");
        if wants_words && arg.is_empty() {
            self.composer
                .update(cx, |c, cx| c.give_back(text, used, window, cx));
            return true;
        }
        match action.as_str() {
            "btw" | "background" => {
                let Some(chat) = &self.chat else {
                    return false;
                };
                let hermes = chat.store.read(cx).hermes.clone();
                let task = hermes.update(cx, |h, cx| h.ask(&action, &arg, cx));
                let text = text.to_string();
                cx.spawn_in(window, async move |this, cx| {
                    let result = task.await;
                    let _ = this.update_in(cx, |this, window, cx| match result {
                        Ok(_) => this
                            .composer
                            .update(cx, |c, cx| c.recordings_taken(held, cx)),
                        Err(e) => {
                            log::warn!("hermes.work.ask: {e}");
                            this.composer
                                .update(cx, |c, cx| c.give_back(&text, used, window, cx));
                            let message = cx.l10n().desktop_action_failed();
                            this.toast(NoticeLevel::Warning, message, cx);
                        }
                    });
                })
                .detach();
                return true;
            }
            "newChat" => window.dispatch_action(Box::new(crate::actions::NewChat), cx),
            // The answer, whatever is read aloud meanwhile (Esc stops that).
            "stop" => self.stop_turn(cx),
            "undo" => {
                if let Some(chat_id) = &chat_id {
                    crate::views::hermes_sessions::undo(&self.stores, chat_id, cx);
                }
            }
            "retry" => self.regenerate_last(cx),
            "agents" => {
                if let Some(chat) = &self.chat {
                    let hermes = chat.store.read(cx).hermes.clone();
                    crate::views::hermes_work_sheet::open(hermes, window, cx);
                }
            }
            "compress" => {
                if let Some(chat_id) = chat_id {
                    self.compress(chat_id, arg, window, cx);
                }
            }
            // Hermes Desktop's `/rollback` words (diff, a number) are the
            // view's own choices here.
            "rollback" => self.show_checkpoints(window, cx),
            _ => {}
        }
        self.composer
            .update(cx, |c, cx| c.recordings_taken(held, cx));
        true
    }

    /// A Hermes chat's commands are read as soon as it shows, not only when
    /// `/` opens their menu: a command pasted whole is still the window's.
    fn load_hermes_commands(&mut self, cx: &mut Context<Self>) {
        let store = self.composer_store.read(cx);
        if !store.is_hermes()
            || store.hermes_commands_failed
            || (store.prompts_hermes && store.prompts.is_some())
        {
            return;
        }
        let connection = self.stores.hermes_admin.read(cx).connection();
        self.composer_store
            .update(cx, |c, cx| c.load_prompts(connection, cx));
    }

    /// `/compress [focus]`: summarizes the chat's older messages, and says
    /// how it went.
    fn compress(
        &mut self,
        chat_id: String,
        focus: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let call = self
            .stores
            .connection
            .read(cx)
            .rpc()
            .call::<methods::HermesContextCompact>(&conduit_protocol::HermesCompact {
                chat_id,
                focus: (!focus.is_empty()).then_some(focus),
            });
        cx.spawn_in(window, async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                let l10n = cx.l10n().clone();
                let (lines, warn) = match result {
                    Ok(r) => crate::views::hermes_context_sheet::outcome_words(&r, &l10n),
                    Err(e) => {
                        log::warn!("hermes.context.compact: {e}");
                        (vec![l10n.hermes_context_compact_failed()], true)
                    }
                };
                let level = if warn {
                    NoticeLevel::Warning
                } else {
                    NoticeLevel::Info
                };
                this.toast(level, lines.join(" "), cx);
            });
        })
        .detach();
    }

    fn steer_text(
        &mut self,
        text: String,
        mentions: Vec<ComposerMentionDto>,
        mode: BusyMode,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.chat.is_none() {
            return;
        }
        // A side question or another command the window answers goes as
        // that, not to the turn.
        if mode != BusyMode::Redirect
            && (self.run_compact_command(&text, window, cx)
                || self.run_hermes_command(&text, window, cx))
        {
            return;
        }
        self.steer_text_as_typed(text, mentions, mode, window, cx);
    }

    /// [`Self::steer_text`] with no Hermes command read in `text`.
    fn steer_text_as_typed(
        &mut self,
        text: String,
        mentions: Vec<ComposerMentionDto>,
        mode: BusyMode,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(chat) = &self.chat else {
            return;
        };
        let held = self.composer.update(cx, |c, _| c.take_sent_recordings());
        let used = self
            .composer_store
            .read(cx)
            .text_only()
            .with_mentions(mentions.clone())
            .with_recordings(held);
        let task = chat
            .store
            .update(cx, |s, cx| s.steer(text.clone(), mentions, mode, cx));
        cx.spawn_in(window, async move |this, cx| {
            let result = task.await;
            let _ = this.update_in(cx, |this, window, cx| {
                let l10n = cx.l10n().clone();
                let failure = match result {
                    Ok(r) if r.accepted => None,
                    Ok(r) if r.uncertain => Some(l10n.hermes_steer_uncertain()),
                    Ok(_) => Some(l10n.desktop_action_failed()),
                    Err(e) => {
                        log::warn!("turns.steer: {e}");
                        Some(l10n.desktop_action_failed())
                    }
                };
                if let Some(message) = failure {
                    this.composer
                        .update(cx, |c, cx| c.give_back(&text, used, window, cx));
                    this.toast(NoticeLevel::Warning, message, cx);
                } else {
                    this.composer
                        .update(cx, |c, cx| c.recordings_taken(held, cx));
                }
            });
        })
        .detach();
    }

    /// Save as Note (from the + menu): the text becomes a new note named for
    /// today, as on the phone, and leaves the composer.
    /// A new note of `text`, titled with today's date, under the account in
    /// charge now.
    fn note_of(&self, text: &str, cx: &App) -> NoteSave {
        NoteSave {
            id: None,
            title: today_title(),
            // The Markdown as it is, as mobile keeps a note's: as Quill ops
            // each of its line ends would end a paragraph.
            ops: None,
            markdown: Some(text.trim_end().to_string()),
            page_id: None,
            base_ops: None,
            // Made under the account the words were written under, or
            // refused (a switch conduitd heard of first).
            account_id: self.stores.accounts.read(cx).active().map(|a| a.id.clone()),
        }
    }

    /// Generate Message Pair: the text as a message with an empty answer
    /// from the composer's model, in the open chat. The field gives the text
    /// up at once, as a send does (so it is neither sent twice nor kept as a
    /// draft), and gets it back if the daemon refuses, in the same draft
    /// only. The new answer comes into view, open for editing.
    fn add_message_pair(&mut self, text: String, window: &mut Window, cx: &mut Context<Self>) {
        let Some(chat) = self.chat.as_ref() else {
            return;
        };
        // As Send: not before the open chat's own model list has answered,
        // which would name another chat's model.
        if !self.composer_store.read(cx).can_name_model() {
            return;
        }
        let (store, transcript) = (chat.store.clone(), chat.transcript.clone());
        let Some(model) = self
            .composer_store
            .read(cx)
            .selected_model()
            .map(|m| m.id.clone())
        else {
            return;
        };
        let task = store.update(cx, |s, cx| s.add_message_pair(text.clone(), model, cx));
        let used = self.composer_store.read(cx).text_only();
        // Given back as taken: the mentions' places are in that text.
        let (taken, mentions) = self.composer.update(cx, |c, cx| c.take_text(window, cx));
        let text = if taken.is_empty() { text } else { taken };
        let used = used.with_mentions(mentions);
        // Dictated words' recordings go with them, as a send's do.
        let held = self.composer.update(cx, |c, _| c.take_sent_recordings());
        let used = used.with_recordings(held);
        cx.spawn_in(window, async move |this, cx| {
            let added = task.await;
            let _ = this.update_in(cx, |this, window, cx| {
                if added {
                    this.composer
                        .update(cx, |c, cx| c.recordings_taken(held, cx));
                    transcript.update(cx, |t, cx| t.scroll_to_end(cx));
                } else {
                    this.composer
                        .update(cx, |c, cx| c.give_back(&text, used, window, cx));
                }
            });
        })
        .detach();
    }

    /// An answer's More › Save as Note, once its words as stored are read
    /// (`read`; none keeps what the answer shows, `shown`). For the account
    /// that asked only: another in charge by the time they are read gets no
    /// note of them.
    pub fn save_stored_answer_as_note(
        &mut self,
        read: gpui_kit::Task<Option<String>>,
        shown: String,
        cx: &mut Context<Self>,
    ) {
        let asked = self.stores.accounts.read(cx).scope_key();
        cx.spawn(async move |this, cx| {
            let text = crate::views::chat::actions::stored_or_shown(read.await, shown);
            let _ = this.update(cx, |p, cx| {
                if p.stores.accounts.read(cx).scope_key() == asked {
                    p.save_answer_as_note(text, cx);
                }
            });
        })
        .detach();
    }

    /// An answer's More › Save as Note: its text as a new note.
    pub fn save_answer_as_note(&mut self, text: String, cx: &mut Context<Self>) {
        if text.trim().is_empty() {
            return;
        }
        let note = self.note_of(&text, cx);
        let call = self
            .stores
            .connection
            .read(cx)
            .rpc()
            .call::<methods::NotesSave>(&note);
        cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                let l10n = cx.l10n().clone();
                match result {
                    Ok(_) => this.toast(NoticeLevel::Info, l10n.desktop_saved_as_note(), cx),
                    Err(e) => {
                        log::warn!("notes.save: {e}");
                        this.toast(NoticeLevel::Warning, l10n.error_message(), cx);
                    }
                }
            });
        })
        .detach();
    }

    fn save_as_note(&mut self, text: String, window: &mut Window, cx: &mut Context<Self>) {
        let note = self.note_of(&text, cx);
        let call = self
            .stores
            .connection
            .read(cx)
            .rpc()
            .call::<methods::NotesSave>(&note);
        let used = self.composer_store.read(cx).text_only();
        self.composer.update(cx, |c, cx| c.clear_text(window, cx));
        let held = self.composer.update(cx, |c, _| c.take_sent_recordings());
        let used = used.with_recordings(held);
        cx.spawn_in(window, async move |this, cx| {
            let result = call.await;
            let _ = this.update_in(cx, |this, window, cx| {
                let l10n = cx.l10n().clone();
                match result {
                    Ok(_) => {
                        this.composer
                            .update(cx, |c, cx| c.recordings_taken(held, cx));
                        this.toast(NoticeLevel::Info, l10n.desktop_saved_as_note(), cx)
                    }
                    Err(e) => {
                        log::warn!("notes.save: {e}");
                        this.composer
                            .update(cx, |c, cx| c.give_back(&text, used, window, cx));
                        this.toast(NoticeLevel::Warning, l10n.error_message(), cx);
                    }
                }
            });
        })
        .detach();
    }

    // ── The queue ───────────────────────────────────────────────────────

    pub fn edit_queued(
        &mut self,
        draft_id: &str,
        text: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let text = text.to_string();
        let input = cx.new(|cx| {
            let mut s = InputState::new(window, cx);
            s.set_value(text, window, cx);
            s
        });
        input.update(cx, |s, cx| s.focus(window, cx));
        self._subscriptions.push(cx.subscribe_in(
            &input,
            window,
            |this, _, e: &InputEvent, window, cx| {
                if matches!(e, InputEvent::PressEnter { .. }) {
                    this.save_queue_edit(window, cx);
                }
            },
        ));
        self.queue_edit = Some(QueueEditing {
            draft_id: draft_id.to_string(),
            input,
        });
        cx.notify();
    }

    /// Saves the inline edit. The editor, with what was typed, stays until
    /// `queue.edit` takes it; a refusal (a message already going out) is
    /// said by the chat's failure notice and leaves the text to try again.
    pub fn save_queue_edit(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let (Some(edit), Some(chat)) = (&self.queue_edit, &self.chat) else {
            return;
        };
        let text = edit.input.read(cx).value().trim().to_string();
        if text.is_empty() {
            self.queue_edit = None;
            self.focus_composer(window, cx);
            cx.notify();
            return;
        }
        let draft_id = edit.draft_id.clone();
        let input = edit.input.entity_id();
        let task = chat
            .store
            .update(cx, |s, cx| s.queue_edit(&draft_id, &text, cx));
        cx.spawn_in(window, async move |this, cx| {
            let saved = task.await;
            let _ = this.update_in(cx, |this, window, cx| {
                // The editor that asked, still holding what was saved: text
                // typed while the save was out stays to be saved again.
                let same = this.queue_edit.as_ref().is_some_and(|e| {
                    e.draft_id == draft_id
                        && e.input.entity_id() == input
                        && e.input.read(cx).value().trim() == text
                });
                if saved && same {
                    this.queue_edit = None;
                    this.focus_composer(window, cx);
                    cx.notify();
                }
            });
        })
        .detach();
    }

    pub fn cancel_queue_edit(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.queue_edit = None;
        self.focus_composer(window, cx);
        cx.notify();
    }

    pub fn remove_queued(&mut self, draft_id: &str, cx: &mut Context<Self>) {
        if let Some(chat) = &self.chat {
            chat.store
                .update(cx, |s, cx| s.queue_remove(draft_id, cx))
                .detach();
            let text = cx.l10n().queued_draft_removed();
            self.toast(NoticeLevel::Info, text, cx);
        }
    }

    /// Stop & Send: the answer stops and this message goes now.
    pub fn send_queued_now(&mut self, draft_id: &str, cx: &mut Context<Self>) {
        let Some(chat) = &self.chat else {
            return;
        };
        let task = chat
            .store
            .update(cx, |s, cx| s.queue_send_now(draft_id, cx));
        cx.spawn(async move |this, cx| {
            let outcome = task.await;
            let _ = this.update(cx, |this, cx| {
                let l10n = cx.l10n().clone();
                let message = match outcome.as_deref() {
                    Some("admitted") | None => return,
                    Some("stopFailed") => l10n.queued_draft_stop_failed(),
                    Some("blockedByUpload") => l10n.queued_draft_uploading(),
                    _ => l10n.queued_drafts_send_failed(),
                };
                this.toast(NoticeLevel::Warning, message, cx);
            });
        })
        .detach();
    }

    pub fn retry_queue(&mut self, cx: &mut Context<Self>) {
        if let Some(chat) = &self.chat {
            chat.store.update(cx, |s, cx| s.queue_retry(cx)).detach();
        }
    }

    // ── A Hermes chat's queue (the gateway's) ───────────────────────────

    /// The Hermes chat shown, with its work: its queue comes with it.
    fn hermes_shown(
        &self,
        cx: &App,
    ) -> Option<(String, Entity<crate::stores::hermes_work::HermesWorkStore>)> {
        let hermes = self.chat.as_ref()?.store.read(cx).hermes.clone();
        let chat_id = hermes.read(cx).chat_id().to_string();
        Some((chat_id, hermes))
    }

    /// Drops `chat_id`'s edit when it was begun on another Hermes connection
    /// than the one whose queue is shown: its turn is that connection's.
    fn drop_stale_hermes_edit(&mut self, chat_id: &str, cx: &App) {
        let Some((shown, hermes)) = self.hermes_shown(cx) else {
            return;
        };
        let now = hermes.read(cx).queue_connection();
        if shown == chat_id
            && self
                .hermes_queue_edits
                .get(chat_id)
                .is_some_and(|e| now.is_some() && e.connection.is_some() && e.connection != now)
        {
            self.hermes_queue_edits.remove(chat_id);
        }
    }

    /// A queued turn's editor field holding `text`, focused; Return saves
    /// it.
    fn hermes_editor(
        &mut self,
        text: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Entity<InputState> {
        let text = text.to_string();
        let input = cx.new(|cx| {
            let mut s = InputState::new(window, cx);
            s.set_value(text, window, cx);
            s
        });
        input.update(cx, |s, cx| s.focus(window, cx));
        self._subscriptions.push(cx.subscribe_in(
            &input,
            window,
            |this, _, e: &InputEvent, window, cx| {
                if matches!(e, InputEvent::PressEnter { .. }) {
                    this.save_hermes_queue_edit(window, cx);
                }
            },
        ));
        input
    }

    /// Edits queued turn `turn_id` in place. Only one edit at a time per
    /// chat: one already open stays.
    pub fn edit_hermes_queued(
        &mut self,
        turn_id: &str,
        text: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some((chat_id, hermes)) = self.hermes_shown(cx) else {
            return;
        };
        self.drop_stale_hermes_edit(&chat_id, cx);
        if self.hermes_queue_edits.contains_key(&chat_id) {
            return;
        }
        let input = self.hermes_editor(text, window, cx);
        let connection = hermes.read(cx).queue_connection();
        self.hermes_queue_edits.insert(
            chat_id,
            HermesQueueEditing {
                turn_id: turn_id.to_string(),
                input,
                connection,
                edit_id: None,
                edit_text: None,
                saving: false,
            },
        );
        cx.notify();
    }

    /// Sends the shown chat's edit to the gateway. The editor stays, and
    /// cannot be saved again, until the gateway answers.
    pub fn save_hermes_queue_edit(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some((chat_id, hermes)) = self.hermes_shown(cx) else {
            return;
        };
        self.drop_stale_hermes_edit(&chat_id, cx);
        let Some(edit) = self.hermes_queue_edits.get_mut(&chat_id) else {
            cx.notify();
            return;
        };
        if edit.saving {
            return;
        }
        let text = edit.input.read(cx).value().trim().to_string();
        if text.is_empty() {
            self.hermes_queue_edits.remove(&chat_id);
            self.focus_composer(window, cx);
            cx.notify();
            return;
        }
        edit.saving = true;
        // An earlier try's id goes only with the words sent under it: the
        // gateway answers that id with the edit it made of those words.
        let edit_id = edit
            .edit_id
            .clone()
            .filter(|_| edit.edit_text.as_deref() == Some(text.as_str()));
        let call = hermes.read(cx).edit_queued(
            &chat_id,
            &edit.turn_id,
            &text,
            edit_id,
            edit.connection.clone(),
        );
        let input = edit.input.entity_id();
        cx.notify();
        cx.spawn_in(window, async move |this, cx| {
            let result = call.await;
            let _ = this.update_in(cx, |this, window, cx| {
                this.hermes_edit_answered(&chat_id, input, &text, result, window, cx);
            });
        })
        .detach();
    }

    /// What the gateway did with an edit of `chat_id`'s queue. The words
    /// are never dropped: a saved edit closes (anything typed while it was
    /// out goes to the message box); one the gateway could not use goes to
    /// the message box, with why, once its chat is shown; one whose outcome
    /// is not known stays to be saved again under the same id. Only another
    /// Hermes connection drops it, as it does the queue.
    fn hermes_edit_answered(
        &mut self,
        chat_id: &str,
        input: gpui_kit::EntityId,
        saved: &str,
        result: Result<conduit_protocol::HermesQueueResult, conduit_daemon::RpcError>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        use conduit_protocol::HermesQueueOutcome as Outcome;
        // On screen: not while another chat is shown, nor while this one is
        // kept loaded behind another area's item or in a hidden window.
        let shown =
            self.chat_on_screen && self.hermes_shown(cx).is_some_and(|(id, _)| id == chat_id);
        // Cancelled while it was out: the user set it aside.
        let Some(edit) = self
            .hermes_queue_edits
            .get_mut(chat_id)
            .filter(|e| e.input.entity_id() == input)
        else {
            return;
        };
        edit.saving = false;
        let typed = edit.input.read(cx).value().trim().to_string();
        let l10n = cx.l10n().clone();
        let words_back =
            |this: &mut Self, message: String, window: &mut Window, cx: &mut Context<Self>| {
                this.hermes_queue_edits.remove(chat_id);
                this.composer
                    .update(cx, |c, cx| c.restore(&typed, window, cx));
                this.focus_composer(window, cx);
                this.toast(NoticeLevel::Warning, message, cx);
            };
        match result {
            Ok(answer) => match answer.outcome {
                // Words typed while the save was out were not sent: they go
                // to the message box, or wait in this editor (its turn now
                // replaced) while another chat is shown.
                Outcome::Done if !shown && typed != saved => {
                    edit.edit_id = None;
                    edit.edit_text = None;
                }
                Outcome::Done => {
                    self.hermes_queue_edits.remove(chat_id);
                    // Shown (an answer for a chat not on screen moves nothing
                    // the user is doing in the one that is).
                    if shown {
                        if typed != saved {
                            self.composer
                                .update(cx, |c, cx| c.restore(&typed, window, cx));
                        }
                        self.focus_composer(window, cx);
                    }
                }
                Outcome::Unknown => {
                    edit.edit_id = answer.edit_id;
                    edit.edit_text = Some(saved.to_string());
                    self.toast(
                        NoticeLevel::Warning,
                        l10n.desktop_hermes_queue_edit_unknown(),
                        cx,
                    );
                }
                outcome if shown => {
                    let message = match outcome {
                        Outcome::Started => l10n.desktop_hermes_queue_edit_started(),
                        Outcome::Unsupported => l10n.desktop_hermes_queue_edit_unsupported(),
                        _ => l10n.desktop_hermes_queue_edit_gone(),
                    };
                    words_back(self, message, window, cx);
                }
                // Another chat is shown: the editor waits for it, saying the
                // turn is no longer queued.
                _ => {}
            },
            // The daemon's answer once another Hermes connection is in use
            // (it refuses the call with this code): the edit was of that
            // connection's turn, and goes with its queue.
            Err(e) if e.code == conduit_protocol::ErrorCode::SessionExpired => {
                self.hermes_queue_edits.remove(chat_id);
            }
            Err(e) => {
                log::warn!("hermes.work.editQueued: {e}");
                self.toast(NoticeLevel::Warning, l10n.desktop_action_failed(), cx);
            }
        }
        cx.notify();
    }

    pub fn cancel_hermes_queue_edit(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if let Some((chat_id, _)) = self.hermes_shown(cx) {
            self.hermes_queue_edits.remove(&chat_id);
        }
        self.focus_composer(window, cx);
        cx.notify();
    }

    /// Takes a queued turn out at the gateway, as an Open WebUI chat's
    /// queue does: the notice says what the gateway did.
    pub fn remove_hermes_queued(&mut self, turn_id: &str, cx: &mut Context<Self>) {
        let Some((chat_id, hermes)) = self.hermes_shown(cx) else {
            return;
        };
        let connection = hermes.read(cx).queue_connection();
        let call = hermes.read(cx).remove_queued(&chat_id, turn_id, connection);
        cx.spawn(async move |this, cx| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| this.hermes_removal_answered(result, cx));
        })
        .detach();
    }

    fn hermes_removal_answered(
        &mut self,
        result: Result<conduit_protocol::HermesQueueResult, conduit_daemon::RpcError>,
        cx: &mut Context<Self>,
    ) {
        use conduit_protocol::HermesQueueOutcome as Outcome;
        let l10n = cx.l10n().clone();
        let (level, message) = match result.map(|answer| answer.outcome) {
            Ok(Outcome::Done) => (NoticeLevel::Info, l10n.queued_draft_removed()),
            Ok(Outcome::Started) => (
                NoticeLevel::Warning,
                l10n.desktop_hermes_queue_remove_started(),
            ),
            Ok(Outcome::Gone) => (NoticeLevel::Info, l10n.desktop_hermes_queue_remove_gone()),
            Ok(Outcome::Unknown) => (
                NoticeLevel::Warning,
                l10n.desktop_hermes_queue_remove_unknown(),
            ),
            Ok(Outcome::Unsupported) => (NoticeLevel::Warning, l10n.desktop_action_failed()),
            Err(e) => {
                log::warn!("hermes.work.removeQueued: {e}");
                (NoticeLevel::Warning, l10n.desktop_action_failed())
            }
        };
        self.toast(level, message, cx);
    }

    /// Chat › Read Aloud has a chat to read from: a chat the window shows,
    /// whether it takes changes or not (read-only, temporary, Hermes); not
    /// the chat kept loaded behind another area's pane. Without an answer
    /// yet it reads nothing.
    pub fn can_read_aloud(&self, cx: &App) -> bool {
        self.chat.is_some()
            && self
                .stores
                .navigation
                .read(cx)
                .selection()
                .chat_id()
                .is_some()
    }

    /// What the pane draws where the message box goes. `render` draws by
    /// it, and focus goes into the message box only when it is drawn.
    fn composer_place(&self, cx: &App) -> ComposerPlace {
        if let Some(chat) = &self.chat {
            let s = chat.store.read(cx);
            if s.hermes_read_only() {
                return ComposerPlace::HermesNotice;
            }
            if s.shared_link().is_some() {
                return ComposerPlace::SharedLinkNotice;
            }
            if s.read_only() {
                return ComposerPlace::ReadOnlyNotice;
            }
        }
        if self.call_here(cx) && !self.stores.call.read(cx).collapsed {
            return ComposerPlace::CallStrip;
        }
        ComposerPlace::Composer
    }

    /// The window's own focus, under its handlers: the keyboard's place
    /// when the message box gives way while it has it.
    pub fn set_home(&mut self, home: gpui_kit::FocusHandle) {
        self.home = Some(home);
    }

    /// The message box is drawn now (not a notice or the open call's strip
    /// in its place): focus put in it reaches what the window draws.
    pub fn composer_drawn(&self, cx: &App) -> bool {
        self.composer_place(cx) == ComposerPlace::Composer
    }

    /// The pane shows a composer: a new chat, or a chat that takes
    /// messages (a temporary or Hermes chat too). Another user's chat, or a
    /// Hermes session another Hermes app owns, shows a notice instead.
    pub fn has_composer(&self, cx: &App) -> bool {
        !self.chat.as_ref().is_some_and(|c| {
            let s = c.store.read(cx);
            s.read_only() || s.hermes_read_only()
        })
    }

    /// Chat › Ask Conduit has a composer to give the selection to, in a
    /// chat the window shows.
    pub fn can_ask_conduit(&self, cx: &App) -> bool {
        self.can_read_aloud(cx) && self.has_composer(cx)
    }

    /// Chat › Read Aloud: the newest answer, or Stop Speaking while it is
    /// read (Resume while paused), as its own Read Aloud does.
    pub fn read_aloud_last(&mut self, cx: &mut Context<Self>) {
        if !self.can_read_aloud(cx) {
            return;
        }
        let Some(chat) = &self.chat else { return };
        let store = chat.store.read(cx);
        let Some(answer) = store.last_answer_id() else {
            return;
        };
        let chat_id = store.chat_id().to_string();
        self.stores
            .speech
            .update(cx, |s, cx| s.toggle(chat_id, answer, cx));
    }

    // ── Voice calls ───────────────────────────────────────────────────

    /// Start Voice Call: in the open chat, or in the new chat this pane
    /// shows (its model, folder and temporary switch, as a send would).
    /// Dictation stops: the call owns the microphone.
    pub fn start_call(&mut self, cx: &mut Context<Self>) {
        if self.stores.call.read(cx).is_active() {
            return;
        }
        // ⌥⌘V as the button: only when the core admits a call, online.
        if !self.call_startable(cx) {
            return;
        }
        self.begin_call(cx);
    }

    /// Starts the call this pane shows the way to: in the open chat, or in
    /// the new chat with its model, folder and Temporary switch as shown.
    /// Every start of a call in the main window comes here, so a call never
    /// saves a chat the composer shows as temporary. Dictation stops: the
    /// call owns the microphone.
    fn begin_call(&mut self, cx: &mut Context<Self>) {
        if let Some(dictation) = self.composer.read(cx).dictation.clone()
            && dictation.read(cx).is_active()
        {
            dictation.update(cx, |d, cx| d.cancel(cx));
        }
        let chat_id = self.open_chat_id(cx);
        // The chat's own model, read at the press; before the chat's list has
        // answered the composer may still show the last chat's, so none is
        // named and the server takes the last answer's.
        let composer = self.composer_store.read(cx);
        let model = composer
            .list_answered()
            .then(|| composer.selected_model().map(|m| m.id.clone()))
            .flatten();
        let navigation = self.stores.navigation.read(cx);
        let temporary = chat_id.is_none()
            && (matches!(navigation.selection(), Selection::New { temporary: true })
                || self.composer.read(cx).temporary);
        let folder = chat_id
            .is_none()
            .then(|| navigation.new_chat_folder().map(str::to_string))
            .flatten();
        self.stores
            .call
            .update(cx, |c, cx| c.start(chat_id, model, folder, temporary, cx));
    }

    /// The widget's Voice Call and Shortcuts' Start Voice Call, once this
    /// pane shows the new chat they opened: the call starts there as the
    /// composer's call button would start it (its Temporary switch, folder
    /// and model). When another chat took the pane's place first (a later
    /// link), no call starts: never one in a chat it was not asked for.
    /// The core's refusal shows on the call strip, so no readiness check.
    pub fn call_in_new_chat(&mut self, cx: &mut Context<Self>) {
        if self.stores.call.read(cx).is_active() || self.chat.is_some() {
            return;
        }
        if !matches!(
            self.stores.navigation.read(cx).selection(),
            Selection::New { .. }
        ) {
            return;
        }
        self.begin_call(cx);
    }

    /// A call can start here now, as the composer's call button would
    /// take it: the pane shows the composer, the core admits a call with the
    /// chosen model, and the window is online.
    pub fn call_startable(&self, cx: &App) -> bool {
        let composer = self.composer.read(cx);
        self.has_composer(cx) && composer.call_ready && !composer.offline
    }

    /// Chat › Start Voice Call, or End Voice Call while one is on.
    pub fn toggle_call(&mut self, cx: &mut Context<Self>) {
        if self.stores.call.read(cx).is_active() {
            self.stores.call.update(cx, |c, cx| c.end(cx));
        } else {
            self.start_call(cx);
        }
    }

    /// Show Call: the call's chat, with its strip open.
    pub fn show_call(&mut self, cx: &mut Context<Self>) {
        let Some(id) = self.stores.call.read(cx).chat_id().map(str::to_string) else {
            return;
        };
        self.stores.call.update(cx, |c, cx| {
            if c.collapsed {
                c.toggle_collapsed(cx);
            }
        });
        if self.open_chat_id(cx).as_deref() != Some(id.as_str()) {
            self.stores.navigation.update(cx, |n, cx| n.open(id, cx));
        }
    }

    fn on_call_changed(&mut self, cx: &mut Context<Self>) {
        let call = self.stores.call.read(cx);
        let chat_id = call.chat_id().map(str::to_string);
        // A call started in a new chat (here, or from Quick Ask): once its
        // first turn has made the chat, the chat opens where a new chat is
        // shown; over another chat, the capsule offers Show Call.
        if call.follow_new
            && let Some(id) = chat_id
        {
            self.stores.call.update(cx, |c, _| c.follow_new = false);
            if self.chat.is_none() {
                self.stores.navigation.update(cx, |n, cx| n.open(id, cx));
            }
        }
        self.sync_call_offer(cx);
        cx.defer(crate::menus::refresh_menus);
        cx.notify();
    }

    /// The composer's call button: offered in a chat that takes answers,
    /// ready while no call is on and the core admits a call with the chosen
    /// model (`ComposerOptions::voice_call`, the phone's rule: a Hermes
    /// chat's call is a Standard one).
    fn sync_call_offer(&mut self, cx: &mut Context<Self>) {
        let offer = self.has_composer(cx);
        let on = self.stores.call.read(cx).is_active();
        let ready = !on && self.composer_store.read(cx).call_ready();
        self.composer.update(cx, |c, cx| {
            if c.call_offer != offer || c.call_ready != ready || c.call_on != on {
                c.call_offer = offer;
                c.call_ready = ready;
                c.call_on = on;
                cx.notify();
            }
        });
    }

    /// Whether a new chat's first message, sent from the composition shown
    /// now, is still on its way.
    fn first_send_pending(&self, cx: &App) -> bool {
        self.starting
            .is_some_and(|ticket| self.composer_store.read(cx).holds(ticket))
    }

    /// Whether the call's strip belongs in this pane now: the call is in
    /// the open chat, or it is starting the new chat this pane shows.
    fn call_here(&self, cx: &App) -> bool {
        let call = self.stores.call.read(cx);
        if !call.is_shown() {
            return false;
        }
        match call.chat_id() {
            Some(id) => self.open_chat_id(cx).as_deref() == Some(id),
            None => self.chat.is_none() && call.follow_new,
        }
    }

    /// Follows the reading: its answer's Read Aloud says Stop Speaking and
    /// its words are marked in place; a reading of another chat pauses when
    /// this one opens, as the phone's does when its chat goes.
    fn sync_speech(&mut self, cx: &mut Context<Self>) {
        let open = self.open_chat_id(cx);
        let (reading_chat, message, speaking) = {
            let s = self.stores.speech.read(cx);
            (
                s.chat_id().map(str::to_string),
                s.progress().message_id.clone(),
                s.is_speaking(),
            )
        };
        if let Some(chat) = &self.chat {
            let here = reading_chat.is_some() && reading_chat == open;
            let speech = self.stores.speech.clone();
            chat.transcript.update(cx, |t, cx| {
                t.set_reading(message.filter(|_| here), cx);
                t.follow_reading(here.then_some(&speech), cx);
            });
        }
        if speaking && reading_chat.is_some() && reading_chat != open {
            self.stores.speech.update(cx, |s, cx| s.pause(cx));
        }
        cx.notify();
    }

    /// Words the core gave this chat's composer (`composer.insertText`:
    /// Hermes' prefill), for the composition `ticket` names: nothing once it
    /// has moved on (started over, another chat or account). Given to the
    /// composer's one way in ([`ChatComposer::give_text`]): while the chat's
    /// draft is read they wait, then go in after it.
    pub fn take_given_text(
        &mut self,
        ticket: crate::stores::composer::CompositionTicket,
        text: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if !self.composer_store.read(cx).holds(ticket) {
            return;
        }
        self.composer
            .update(cx, |c, cx| c.give_text(text, window, cx));
    }

    /// A coding agent answers the open chat (`ComposerOptions.agentChat`):
    /// no answer is run again and no message edited.
    pub fn agent_chat(&self, cx: &App) -> bool {
        self.composer_store.read(cx).agent_chat()
    }

    /// Chat › Regenerate: the newest answer again.
    pub fn regenerate_last(&mut self, cx: &mut Context<Self>) {
        if self.agent_chat(cx) {
            return;
        }
        if let Some(chat) = &self.chat {
            chat.store.update(cx, |s, cx| {
                if let Some(id) = s.last_answer_id() {
                    s.regenerate(&id, None, cx);
                }
            });
        }
    }

    /// Esc: stops the reading aloud while there is one (what is heard
    /// first), else the running answer.
    pub fn stop(&mut self, cx: &mut Context<Self>) {
        if self.stores.speech.read(cx).is_active() {
            self.stores.speech.update(cx, |s, cx| s.stop(cx));
            return;
        }
        self.stop_turn(cx);
    }

    /// Stops the running answer.
    fn stop_turn(&mut self, cx: &mut Context<Self>) {
        if let Some(chat) = &self.chat {
            chat.store.update(cx, |s, cx| {
                if s.is_streaming() {
                    s.stop(cx)
                }
            });
        }
    }

    // ── Shortcuts ───────────────────────────────────────────────────────

    /// The message box takes the keyboard, if it is drawn: focus on an
    /// input that isn't drawn would send keys and actions past the
    /// window's handlers.
    pub fn focus_composer(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.composer_drawn(cx) {
            self.composer.update(cx, |c, cx| c.focus_input(window, cx));
        }
        // The pane may not have followed the selection yet (New Chat from
        // a read-only chat): asked again once it has.
        self.keyboard_asked = Some(self.stores.navigation.read(cx).selection().clone());
        cx.notify();
    }

    /// What is handed to the new chat just selected (a share's words and
    /// files, Open With, a Services selection, Quick Ask's Open in
    /// Conduit): the pane moves to that chat's draft now, and the words and
    /// files go in once the composer has switched to it (it clears for a
    /// new draft as the switch lands), so they never end up in the draft of
    /// the chat shown before, or cleared.
    pub fn hand_to_new_chat(
        &mut self,
        text: Option<String>,
        paths: Vec<std::path::PathBuf>,
        carried: Vec<crate::stores::composer::Attachment>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.sync_selection(cx);
        cx.defer_in(window, move |p, window, cx| {
            // Given as a prefill is: after the new chat's draft, once read.
            if let Some(text) = &text {
                let ticket = p.composer_store.read(cx).ticket();
                p.take_given_text(ticket, text, window, cx);
            }
            if !paths.is_empty() {
                p.composer_store.update(cx, |c, cx| c.add_paths(&paths, cx));
            }
            if !carried.is_empty() {
                p.composer_store
                    .update(cx, |c, cx| c.adopt_attachments(carried, cx));
            }
            p.focus_composer(window, cx);
        });
    }

    /// What a new chat opened from outside starts with (Send to Conduit,
    /// Send Link, Send Image, the widget's links, Open With, Quick Ask's Open
    /// in Conduit), once the pane has followed it: written only while the
    /// new chat that request opened is still the one selected, on the same
    /// draft (`ticket`, taken as the request opened it). A link handled
    /// right after it in the same batch (`conduit://chat/<id>`) keeps its own
    /// draft. Says whether it was written.
    pub fn compose_new_chat(
        &mut self,
        ticket: &NewChatTicket,
        content: NewChatContent,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        // Landed or dropped, the request that set Send waiting is done with.
        if ticket.awaits {
            self.composer_store
                .update(cx, |c, cx| c.stop_awaiting(ticket.composition, cx));
        }
        // The new chat its request opened, still shown, and its draft, in
        // that account: another chat or area (Notes), another draft, a
        // fresh one over it, another account, or a send since, and the
        // content belongs nowhere here.
        if self.stores.navigation.read(cx).selection() != &ticket.selection
            || !self.composer_store.read(cx).holds(ticket.composition)
        {
            log::info!("new chat: the draft it was for is gone; dropped");
            return false;
        }
        // Read under one account scope, never written for another (a switch
        // while it was read, or while it waited for the main window).
        // "No account" is a scope too: a page read with none never lands
        // once an account signed in, nor one read under an account once none
        // is in charge.
        if !self.read_here(content.owner.as_ref(), cx) {
            log::info!("new chat: its content was read under another account; dropped");
            return false;
        }
        let NewChatContent {
            text,
            fresh,
            paths,
            images,
            context,
            carried,
            owner: _,
        } = content;
        if fresh {
            let text = text.as_deref().unwrap_or_default();
            self.composer
                .update(cx, |c, cx| c.start_fresh(text, window, cx));
        } else if let Some(text) = &text {
            // Given as a prefill is: after the new chat's draft, once read.
            let ticket = self.composer_store.read(cx).ticket();
            self.take_given_text(ticket, text, window, cx);
        }
        if !paths.is_empty() {
            self.composer_store
                .update(cx, |c, cx| c.add_checked_files(&paths, cx));
        }
        for image in &images {
            self.composer_store
                .update(cx, |c, cx| c.add_image(image, cx));
        }
        for item in context {
            self.composer_store
                .update(cx, |c, cx| c.add_context(item, cx));
        }
        if !carried.is_empty() {
            self.composer_store
                .update(cx, |c, cx| c.adopt_attachments(carried, cx));
        }
        self.focus_composer(window, cx);
        true
    }

    /// The selection and the composition shown now (its draft, in this
    /// account), for content that arrives later ([`Self::compose_new_chat`]).
    pub fn new_chat_ticket(&self, cx: &App) -> NewChatTicket {
        NewChatTicket {
            selection: self.stores.navigation.read(cx).selection().clone(),
            composition: self.composer_store.read(cx).ticket(),
            awaits: false,
        }
    }

    /// The ticket for what a request brings to the new chat it just opened.
    /// The pane follows that selection now, not when the update that changed
    /// it ends (its observer runs then), so the ticket is taken before the
    /// next request in a batch runs. A `fresh` request read under this
    /// account starts a new composition first, its content to replace what
    /// is shown once it lands (Send waits meanwhile): a request after it in
    /// the batch holds the newer composition, and of two fresh ones the
    /// newest owns the draft. One read under another account changes
    /// nothing here (its content is dropped as it lands).
    pub fn take_new_chat_ticket(
        &mut self,
        fresh: bool,
        owner: Option<&crate::shell::deep_link::ReadUnder>,
        cx: &mut Context<Self>,
    ) -> NewChatTicket {
        self.sync_selection(cx);
        let awaits = fresh && self.read_here(owner, cx);
        if awaits {
            self.composer_store.update(cx, |c, cx| {
                c.await_content(cx);
            });
        }
        NewChatTicket {
            awaits,
            ..self.new_chat_ticket(cx)
        }
    }

    /// Whether content read under `owner` is the account in charge's (no
    /// owner: whoever is in charge).
    fn read_here(&self, owner: Option<&crate::shell::deep_link::ReadUnder>, cx: &App) -> bool {
        owner.is_none_or(|crate::shell::deep_link::ReadUnder(scope)| {
            *scope == self.stores.accounts.read(cx).scope_key()
        })
    }

    /// The ticket a Continuity Camera photo asked for now would carry: this
    /// account scope, this composer's draft and its composition.
    #[cfg(target_os = "macos")]
    pub fn import_target(&self, cx: &App) -> crate::shell::continuity_camera::ImportTarget {
        let composer = self.composer_store.read(cx);
        crate::shell::continuity_camera::ImportTarget {
            scope: self.stores.accounts.read(cx).scope_key(),
            draft: composer.draft_key().cloned(),
            round: composer.draft_round(),
        }
    }

    /// A Continuity Camera photo or scan saved at `path` (`name`, as the
    /// composer names it), with the ticket its + menu session took
    /// (`asked`): attached only while that account scope, composer and
    /// composition are still the ones shown. Otherwise it is dropped, and a
    /// toast says it couldn't be attached. Says whether it was attached.
    #[cfg(target_os = "macos")]
    pub fn attach_import(
        &mut self,
        asked: &crate::shell::continuity_camera::ImportTarget,
        path: &std::path::Path,
        name: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        if *asked != self.import_target(cx) {
            log::info!(
                "continuity camera: asked for another account, chat or composition; dropped"
            );
            let message = cx.l10n().desktop_attachment_failed(name);
            self.stores
                .toasts
                .update(cx, |t, cx| t.show(NoticeLevel::Warning, message, cx));
            return false;
        }
        self.composer_store
            .update(cx, |c, cx| c.add_paths(&[path.to_path_buf()], cx));
        self.focus_composer(window, cx);
        true
    }

    pub fn open_model_picker(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.composer.update(cx, |c, cx| c.open_picker(window, cx));
    }

    // ── Chat Settings and Tool Settings ─────────────────────────────────

    /// The open chat's id (None for a new chat).
    fn open_chat_id(&self, cx: &App) -> Option<String> {
        self.chat
            .as_ref()
            .map(|c| c.store.read(cx).chat_id().to_string())
    }

    /// Asks the daemon again what the menus offer, when what that depends
    /// on changed.
    /// Asks again whether the header offers Computer, when what it
    /// depends on moved.
    fn sync_computer(&mut self, cx: &mut Context<Self>) {
        let Some(chat_id) = self.open_chat_id(cx) else {
            self.computer = None;
            self.computer_key = None;
            return;
        };
        let enabled = self
            .stores
            .app_settings
            .read(cx)
            .settings()
            .computer_enabled;
        let selected = self.stores.areas.read(cx).terminal_selected.clone();
        let key = (chat_id.clone(), enabled, selected, self.computer_revision);
        if self.computer_key.as_ref() == Some(&key) {
            return;
        }
        self.computer_key = Some(key.clone());
        if self.computer.as_ref().is_some_and(|c| c.chat_id != chat_id) {
            self.computer = None;
        }
        if !enabled {
            self.computer = None;
            return;
        }
        let rpc = self.stores.connection.read(cx).rpc();
        let asked = crate::views::terminal::chat::computer_status(&rpc, chat_id, cx);
        self._computer = Some(cx.spawn(async move |this: gpui_kit::WeakEntity<Self>, cx| {
            let offer = asked.await;
            let _ = this.update(cx, |this, cx| {
                if this.computer_key.as_ref() != Some(&key) {
                    return;
                }
                if this.computer != offer {
                    this.computer = offer;
                    cx.notify();
                }
            });
        }));
    }

    pub fn sync_settings_offer(&mut self, cx: &mut Context<Self>) {
        let composer = self.composer_store.read(cx);
        let key = OfferKey {
            scope: composer.scope(),
            chat_id: self.open_chat_id(cx),
            model_id: composer.selected_model().map(|m| m.id.clone()),
            tool_ids: composer.tool_ids.iter().cloned().collect(),
            filter_ids: composer.filter_ids.iter().cloned().collect(),
            advanced: self
                .stores
                .app_settings
                .read(cx)
                .settings()
                .advanced_features_enabled,
            has_draft: composer
                .draft_params
                .as_object()
                .is_some_and(|o| !o.is_empty()),
        };
        if self.settings_key.as_ref() == Some(&key) {
            return;
        }
        // Nothing to ask before the models are known, and nothing offered
        // meanwhile (not the last account's or model's).
        if key.model_id.is_none() {
            self.settings_key = None;
            self._offer = None;
            if self.settings_offer != SettingsOffer::default() {
                self.settings_offer = SettingsOffer::default();
                cx.defer(crate::menus::refresh_menus);
                cx.notify();
            }
            return;
        }
        self.settings_key = Some(key.clone());
        let rpc = self.stores.connection.read(cx).rpc();
        let draft = composer.draft_params.clone();
        let settings = rpc.call::<methods::ChatSettingsGet>(&conduit_protocol::ChatSettingsQuery {
            chat_id: key.chat_id.clone(),
            model_id: key.model_id.clone(),
            draft: if draft.is_null() {
                serde_json::json!({})
            } else {
                draft
            },
            account_defaults: false,
        });
        let targets = rpc.call::<methods::ValvesTargets>(&conduit_protocol::ValveTargetsQuery {
            model_id: key.model_id.clone(),
            tool_ids: key.tool_ids.clone(),
            filter_ids: key.filter_ids.clone(),
        });
        self._offer = Some(cx.spawn(async move |this: gpui_kit::WeakEntity<Self>, cx| {
            let settings = settings.await;
            let targets = targets.await;
            let _ = this.update(cx, |this, cx| {
                if this.settings_key.as_ref() != Some(&key) {
                    return;
                }
                // A failed question is asked again the next time the
                // composer changes (a reconnect lists the models again).
                if settings.is_err() || targets.is_err() {
                    this.settings_key = None;
                }
                let offer = SettingsOffer {
                    chat_settings: settings
                        .map(|s| s.entry != conduit_protocol::ChatSettingsEntry::None)
                        .unwrap_or(false),
                    tool_targets: targets
                        .ok()
                        .filter(|t| t.advanced)
                        .map(|t| t.targets)
                        .unwrap_or_default(),
                };
                if this.settings_offer != offer {
                    this.settings_offer = offer;
                    // After this update: the menus read the pane.
                    cx.defer(crate::menus::refresh_menus);
                    cx.notify();
                }
                let _ = cx;
            });
        }));
    }

    /// Chat › Chat Settings… has something to show, and a chat to show it
    /// for: not a new chat whose first message is on its way (its settings
    /// went with it, and the chat it makes is not open yet).
    pub fn can_open_chat_settings(&self, cx: &App) -> bool {
        self.settings_offer.chat_settings
            && !(self.first_send_pending(cx) && self.open_chat_id(cx).is_none())
    }

    /// Chat › Chat Settings… (⌘I): the open chat's settings, or the new
    /// chat's (kept for its first message).
    pub fn open_chat_settings(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.can_open_chat_settings(cx) {
            return;
        }
        let composer = self.composer_store.read(cx);
        let mark = composer.draft_mark();
        let target = crate::views::chat_settings::ChatSettingsTarget {
            chat_id: self.open_chat_id(cx),
            model_id: composer.selected_model().map(|m| m.id.clone()),
            draft: if composer.draft_params.is_null() {
                serde_json::json!({})
            } else {
                composer.draft_params.clone()
            },
            account_defaults: false,
        };
        let store = self.composer_store.downgrade();
        // Saved to the draft it was opened for only: once that draft's chat
        // is made (or another opens), nothing lands on the next new chat.
        let sink: crate::views::chat_settings::DraftSink = Rc::new(move |params, cx| {
            let _ = store.update(cx, |s, cx| s.set_draft_params_for(&mark, params, cx));
        });
        let stores = self.stores.clone();
        crate::views::sheet::open(
            window,
            crate::views::chat_settings::WIDTH,
            cx,
            move |w, cx| {
                crate::views::chat_settings::ChatSettingsSheet::new(
                    stores,
                    target,
                    Some(sink),
                    w,
                    cx,
                )
            },
        );
    }

    /// Chat › Tool Settings…: the user's own settings for the tools,
    /// filters and pipe this chat uses.
    pub fn open_tool_settings(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let targets = self.settings_offer.tool_targets.clone();
        if targets.is_empty() {
            return;
        }
        let stores = self.stores.clone();
        crate::views::sheet::open(window, crate::views::valves::WIDTH, cx, move |w, cx| {
            crate::views::valves::ValvesSheet::new(stores, targets, w, cx)
        });
    }

    /// The More menu's items for the open chat itself, before Delete…:
    /// Chat Settings…, Tool Settings… and Show Branches…
    pub fn more_menu_items(&self, cx: &App) -> Vec<(String, Box<dyn gpui_kit::Action>)> {
        let l10n = cx.l10n();
        let mut items: Vec<(String, Box<dyn gpui_kit::Action>)> = vec![];
        if self.can_open_chat_settings(cx) {
            items.push((
                l10n.desktop_chat_settings_menu(),
                Box::new(crate::actions::ChatSettings),
            ));
        }
        if !self.settings_offer.tool_targets.is_empty() {
            items.push((
                l10n.desktop_tool_settings_menu(),
                Box::new(crate::actions::ToolSettings),
            ));
        }
        // Branches are an Open WebUI chat's; a Hermes chat branches from a
        // reply (Branch from Here).
        if self
            .chat
            .as_ref()
            .is_some_and(|c| c.store.read(cx).hermes().is_none())
        {
            items.push((
                l10n.desktop_menu_show_branches(),
                Box::new(crate::actions::ShowBranches),
            ));
        }
        if self.hermes_context(cx) {
            items.push((
                l10n.desktop_hermes_context_usage_menu(),
                Box::new(crate::actions::ShowContextUsage),
            ));
        }
        if self.can_compact(cx) {
            items.push((
                l10n.desktop_compact_chat_menu(),
                Box::new(crate::actions::CompactChat),
            ));
        }
        if self.hermes_checkpoints(cx) {
            items.push((
                l10n.desktop_hermes_checkpoints_menu(),
                Box::new(crate::actions::ShowCheckpoints),
            ));
        }
        items
    }

    /// Runs `text`, a command kept in the draft until the chat's details
    /// were read, if the draft still holds it as it was.
    fn run_held_command(&mut self, text: &str, window: &mut Window, cx: &mut Context<Self>) {
        if self.composer.read(cx).text(cx).trim() != text.trim() {
            return;
        }
        let (text, mentions) = self.composer.update(cx, |c, cx| c.take_text(window, cx));
        self.send_text(text, mentions, window, cx);
    }

    /// The open chat is a Hermes session whose checkpoints can be looked at
    /// and restored (a Desktop Gateway's, owned by this app).
    pub fn hermes_checkpoints(&self, cx: &App) -> bool {
        self.chat.as_ref().is_some_and(|chat| {
            chat.store
                .read(cx)
                .detail
                .as_ref()
                .is_some_and(|d| d.abilities.rollback)
        })
    }

    /// Chat › Checkpoints… and `/rollback`: the open Hermes chat's
    /// checkpoints.
    pub fn show_checkpoints(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.hermes_checkpoints(cx) {
            return;
        }
        let Some(chat) = self.chat.as_ref() else {
            return;
        };
        let chat_id = chat.store.read(cx).chat_id().to_string();
        crate::views::hermes_checkpoints_sheet::open(chat_id, window, cx);
    }

    /// The chat on screen is an Open WebUI chat its server compacts.
    pub fn can_compact(&self, cx: &App) -> bool {
        self.chat_on_screen()
            && self
                .chat
                .as_ref()
                .is_some_and(|chat| chat.store.read(cx).abilities().compact)
    }

    /// Chat › Compact Chat, and `/compact`, as Open WebUI's web client runs
    /// it: the server summarizes the chat's older messages with the model
    /// chosen for it, and a label in the transcript holds the summary. Says
    /// when it is under way and what it came to; refused while an answer
    /// runs.
    pub fn compact_chat(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(chat) = self.chat.as_ref() else {
            return;
        };
        if !self.can_compact(cx) {
            return;
        }
        let l10n = cx.l10n().clone();
        if chat.store.read(cx).is_streaming() {
            self.toast(NoticeLevel::Warning, l10n.desktop_compact_wait(), cx);
            return;
        }
        // As `begin_call`: until this chat's list answers, the composer may
        // still show the last chat's model, so none is named and the server
        // takes the last answer's.
        let composer = self.composer_store.read(cx);
        let model = composer
            .list_answered()
            .then(|| composer.selected_model().map(|m| m.id.clone()))
            .flatten();
        let Some(task) = chat.store.update(cx, |s, cx| s.compact(model, cx)) else {
            return;
        };
        self.toast(NoticeLevel::Info, l10n.desktop_compact_running(), cx);
        cx.spawn_in(window, async move |this, cx| {
            let result = task.await;
            let _ = this.update(cx, |this, cx| {
                let l10n = cx.l10n().clone();
                let (level, words) = match result {
                    Ok(r) if r.compacted => (NoticeLevel::Success, l10n.hermes_context_compacted()),
                    Ok(r) if r.skipped == Some(conduit_protocol::ChatCompactSkip::Disabled) => {
                        (NoticeLevel::Warning, l10n.hermes_context_compact_failed())
                    }
                    Ok(_) => (NoticeLevel::Info, l10n.hermes_context_compact_unchanged()),
                    Err(e)
                        if e.args.get("reason").map(String::as_str) == Some("responseRunning") =>
                    {
                        (NoticeLevel::Warning, l10n.desktop_compact_wait())
                    }
                    Err(e) => {
                        log::warn!("chats.compact: {e}");
                        (NoticeLevel::Warning, l10n.hermes_context_compact_failed())
                    }
                };
                this.toast(level, words, cx);
            });
        })
        .detach();
    }

    /// `/compact` sent alone in an Open WebUI chat that offers Compact:
    /// Compact runs, and the words never go as a message (Open WebUI's web
    /// client reads it so). True when it was that.
    fn run_compact_command(
        &mut self,
        text: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> bool {
        if text.trim() != "/compact" || !self.can_compact(cx) {
            return false;
        }
        let held = self.composer.update(cx, |c, _| c.take_sent_recordings());
        self.compact_chat(window, cx);
        self.composer
            .update(cx, |c, cx| c.recordings_taken(held, cx));
        true
    }

    /// The open chat is a Hermes session whose context window can be read.
    pub fn hermes_context(&self, cx: &App) -> bool {
        self.chat.as_ref().is_some_and(|chat| {
            chat.store
                .read(cx)
                .detail
                .as_ref()
                .is_some_and(|d| d.abilities.hermes_context)
        })
    }

    /// Chat › Context & Usage…: the open Hermes chat's context window,
    /// usage and Compact Now.
    pub fn show_context_usage(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.hermes_context(cx) {
            return;
        }
        let Some(chat) = self.chat.as_ref() else {
            return;
        };
        let chat_id = chat.store.read(cx).chat_id().to_string();
        crate::views::hermes_context_sheet::open(chat_id, window, cx);
    }

    /// Ask Conduit: the text selected in an answer goes into the composer,
    /// at the caret, to edit and send (as on the phone).
    pub fn ask_conduit(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(text) = self
            .chat
            .as_ref()
            .and_then(|c| c.transcript.read(cx).selected_reply_text(cx))
        else {
            return;
        };
        self.composer
            .update(cx, |c, cx| c.give_text(&text, window, cx));
    }

    /// Copy, from an answer's menu: the selected text.
    pub fn copy_selection(&mut self, cx: &mut Context<Self>) {
        if let Some(text) = self
            .chat
            .as_ref()
            .and_then(|c| c.transcript.read(cx).selected_reply_text(cx))
        {
            cx.write_to_clipboard(ClipboardItem::new_string(text));
        }
    }

    /// An answer this chat waited for just completed with `text`: Auto-Copy
    /// Response copies it and Auto-Playback Response reads it aloud (the
    /// account's Interface settings), as the web client does. Once per
    /// answer and attempt, however many windows show the chat.
    fn answer_finished(
        &mut self,
        chat_id: String,
        message_id: String,
        text: String,
        cx: &mut Context<Self>,
    ) {
        let interface = crate::stores::interface::InterfaceStore::applied(cx);
        if !interface.response_auto_copy && !interface.response_auto_playback {
            return;
        }
        // Once per answer and words: a second window's telling, or one
        // replayed, has the same words; an answer resumed under its id has
        // new ones.
        if !crate::stores::chat::ActedAnswers::insert(&chat_id, &message_id, &text, cx) {
            return;
        }
        if interface.response_auto_copy {
            cx.write_to_clipboard(ClipboardItem::new_string(text.clone()));
        }
        // The acted-on record goes with the chat's last window: an answer
        // still waiting, or being read, when the chat is opened again is not
        // queued twice.
        let same =
            |w: &Waiting| w.chat_id == chat_id && w.message_id == message_id && w.text == text;
        let progress = self.stores.speech.read(cx).progress();
        let being_read = self.playback.started.as_ref().is_some_and(|w| {
            same(w)
                && (self.playback.starting
                    || (self.stores.speech.read(cx).is_active()
                        && progress.chat_id.as_deref() == Some(chat_id.as_str())
                        && progress.message_id.as_deref() == Some(message_id.as_str())))
        });
        if interface.response_auto_playback
            && !being_read
            && !self.playback.waiting.iter().any(same)
        {
            self.playback.waiting.push_back(Waiting {
                chat_id,
                message_id,
                text,
            });
            self.play_next(cx);
        }
    }

    /// Auto-Playback's one rule: the first answer waiting is read once the
    /// switch is still on, nothing is being read or being started, and the
    /// stored copy holds all of that answer (`AnswerReadiness::Ready`). An
    /// answer that is gone from the open chat, or whose stored copy can't
    /// be known to hold all of it, is dropped rather than read in part, and
    /// with the switch off, or no chat open, nothing waits.
    fn play_next(&mut self, cx: &mut Context<Self>) {
        let on = crate::stores::interface::InterfaceStore::applied(cx).response_auto_playback;
        let store = self.chat.as_ref().map(|c| c.store.clone());
        let Some(store) = store.filter(|_| on) else {
            self.playback.waiting.clear();
            return;
        };
        if self.playback.starting || self.stores.speech.read(cx).is_active() {
            return;
        }
        let chat_id = store.read(cx).chat_id().to_string();
        self.playback.waiting.retain(|w| w.chat_id == chat_id);
        while let Some(next) = self.playback.waiting.front() {
            let readiness = store
                .read(cx)
                .answer_readiness(&next.message_id, &next.text);
            match readiness {
                AnswerReadiness::Waiting => return,
                AnswerReadiness::Gone => {
                    self.playback.waiting.pop_front();
                }
                AnswerReadiness::Ready => {
                    let next = self.playback.waiting.pop_front().expect("a front entry");
                    self.playback.starting = true;
                    let (chat_id, message_id) = (next.chat_id.clone(), next.message_id.clone());
                    self.playback.started = Some(next);
                    let answered = self
                        .stores
                        .speech
                        .update(cx, |s, cx| s.start(chat_id, message_id, cx));
                    cx.spawn(
                        async move |this: gpui_kit::WeakEntity<Self>,
                                    cx: &mut gpui_kit::AsyncApp| {
                            let _ = answered.await;
                            let _ = this.update(cx, |p, cx| {
                                p.playback.starting = false;
                                p.play_next(cx);
                            });
                        },
                    )
                    .detach();
                    return;
                }
            }
        }
    }

    fn last_reply(&self, cx: &App) -> Option<String> {
        self.chat.as_ref()?.store.read(cx).last_reply()
    }

    pub fn copy_last_response(&mut self, cx: &mut Context<Self>) {
        match self.last_reply(cx) {
            Some(text) => {
                cx.write_to_clipboard(ClipboardItem::new_string(text));
                self.notify_copied(cx);
            }
            None => {
                let text = cx.l10n().desktop_nothing_to_copy();
                self.toast(NoticeLevel::Info, text, cx);
            }
        }
    }

    pub fn copy_last_code_block(&mut self, cx: &mut Context<Self>) {
        match self.last_reply(cx).as_deref().and_then(last_code_block) {
            Some(code) => {
                cx.write_to_clipboard(ClipboardItem::new_string(code));
                let text = cx.l10n().desktop_code_copied();
                self.toast(NoticeLevel::Info, text, cx);
            }
            None => {
                let text = cx.l10n().desktop_nothing_to_copy();
                self.toast(NoticeLevel::Info, text, cx);
            }
        }
    }

    // ── Find in Chat ────────────────────────────────────────────────────

    /// Whether the find bar shows.
    pub fn find_open(&self) -> bool {
        self.find_open
    }

    /// Edit › Find › Find… (⌘F): the find bar, its field focused with its
    /// text selected (finding it again at once). Only over a chat.
    pub fn open_find(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(chat) = &self.chat else {
            return;
        };
        self.find_open = true;
        // The bar's room first: a kept match is revealed below it, not
        // below the header alone.
        self.apply_top_inset(cx);
        self.find_input.update(cx, |s, cx| {
            s.focus(window, cx);
            s.select_all(window, cx);
        });
        let query = self.find_input.read(cx).value().to_string();
        if !query.is_empty() {
            chat.transcript
                .update(cx, |t, cx| t.set_find(Some(query), cx));
        }
        cx.notify();
    }

    /// Done (Esc): the bar goes, with every highlight, and the message field
    /// takes focus back.
    pub fn close_find(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.find_open {
            return;
        }
        self.find_open = false;
        self.apply_top_inset(cx);
        if let Some(chat) = &self.chat {
            chat.transcript.update(cx, |t, cx| t.set_find(None, cx));
        }
        self.focus_composer(window, cx);
        cx.notify();
    }

    /// Find Next or Previous (⌘G, ⇧⌘G): with the bar closed, it opens on the
    /// last text found.
    pub fn find_step(&mut self, forward: bool, window: &mut Window, cx: &mut Context<Self>) {
        if !self.find_open {
            self.open_find(window, cx);
            if self.find_input.read(cx).value().is_empty() {
                return;
            }
        }
        if let Some(chat) = &self.chat {
            chat.transcript.update(cx, |t, cx| t.find_step(forward, cx));
        }
        cx.notify();
    }

    /// Puts `text` in the find field (opening the bar) and finds it: as
    /// typing it would, for the capture harness and E2E.
    pub fn type_find(&mut self, text: &str, window: &mut Window, cx: &mut Context<Self>) {
        if !self.find_open {
            self.open_find(window, cx);
        }
        let value = text.to_string();
        self.find_input
            .update(cx, |s, cx| s.set_value(value, window, cx));
        self.find_query(text.to_string(), cx);
    }

    fn find_query(&mut self, query: String, cx: &mut Context<Self>) {
        if let Some(chat) = &self.chat {
            chat.transcript
                .update(cx, |t, cx| t.set_find(Some(query), cx));
        }
        cx.notify();
    }

    /// The find bar: the match count, Find Previous and Next, the field and
    /// Done, at the trailing edge as Safari's.
    fn find_bar(
        &self,
        transcript: &Entity<Transcript>,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l10n = cx.l10n().clone();
        let t = cx.conduit().clone();
        let r = t.roles;
        let m = t.metrics;
        let mac = cfg!(target_os = "macos");
        let next_keys = crate::keymap::describe(&crate::keymap::KeyStroke::new("g").primary(), mac);
        let previous_keys =
            crate::keymap::describe(&crate::keymap::KeyStroke::new("g").primary().shift(), mac);
        let status = transcript.read(cx).find_status();
        let count = status.map_or(0, |(_, n)| n);
        let label = match status {
            None => String::new(),
            Some((_, 0)) => l10n.desktop_find_no_matches(),
            Some((Some(i), n)) => l10n.desktop_position_of(&i.to_string(), &n.to_string()),
            Some((None, n)) => l10n.desktop_position_of("0", &n.to_string()),
        };
        let this = cx.entity().downgrade();
        let step = move |forward: bool| {
            let this = this.clone();
            Rc::new(
                move |_: &gpui_kit::ClickEvent, window: &mut Window, cx: &mut App| {
                    let _ = this.update(cx, |p, cx| p.find_step(forward, window, cx));
                },
            )
        };
        let done = {
            let this = cx.entity().downgrade();
            Rc::new(
                move |_: &gpui_kit::ClickEvent, window: &mut Window, cx: &mut App| {
                    let _ = this.update(cx, |p, cx| p.close_find(window, cx));
                },
            )
        };
        let focused = self.find_input.focus_handle(cx).is_focused(window);
        div()
            .id("find-bar")
            .role(Role::Search)
            .aria_label(SharedString::from(l10n.desktop_find_in_chat()))
            .key_context("ConduitFindBar")
            // Esc closes it: the field and the app's Esc (Stop) would take
            // the key first, and the capture phase reaches the bar before
            // either.
            .capture_action(cx.listener(
                |this, _: &gpui_kit::component::input::Escape, window, cx| {
                    this.close_find(window, cx);
                    cx.stop_propagation();
                },
            ))
            .capture_action(cx.listener(|this, _: &StopGenerating, window, cx| {
                this.close_find(window, cx);
                cx.stop_propagation();
            }))
            .flex_none()
            .w_full()
            .h(px(FIND_BAR_HEIGHT))
            .px(px(14.))
            .flex()
            .items_center()
            .justify_end()
            .gap(px(8.))
            .border_b_1()
            .border_color(r.divider)
            .child(
                div()
                    .id("find-count")
                    .role(Role::Status)
                    .aria_label(SharedString::from(label.clone()))
                    .text_size(px(m.small))
                    .text_color(r.text_subtle)
                    .child(SharedString::from(label)),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .child(
                        IconButton::new(
                            "find-previous",
                            IconName::ChevronUp,
                            l10n.desktop_find_previous(),
                        )
                        .size(26., 14.)
                        .shortcut(Some(previous_keys.into()))
                        .disabled(count == 0)
                        .on_click(step(false)),
                    )
                    .child(
                        IconButton::new(
                            "find-next",
                            IconName::ChevronDown,
                            l10n.desktop_find_next(),
                        )
                        .size(26., 14.)
                        .shortcut(Some(next_keys.into()))
                        .disabled(count == 0)
                        .on_click(step(true)),
                    ),
            )
            .child(
                div().w(px(240.)).child(
                    conduit_components::views::kit::field_frame(focused, 28., cx)
                        .rounded_full()
                        .child(conduit_components::assets::icon(
                            IconName::Search,
                            13.,
                            r.text_subtle,
                        ))
                        .child(
                            div().flex_1().min_w_0().child(
                                bare_input(
                                    &self.find_input,
                                    l10n.desktop_find_in_chat(),
                                    m.control,
                                )
                                .accessibility_id("find-query"),
                            ),
                        ),
                ),
            )
            .child(Button::new("find-done", l10n.done()).on_click(done))
            .into_any_element()
    }

    /// What an empty chat says: the phone's quiet "Start Chatting" (its
    /// own string for the empty chat page), not a greeting by name.
    fn greeting(&self, cx: &App) -> String {
        cx.l10n().finish_direct_setup()
    }

    /// The approval card's dock: always drawn, since the card opens and
    /// closes its own height (and draws nothing without a request).
    /// The new chat's transcript while its first send hands over to it
    /// ([`Handoff`]): rising into place and fading in, with the greeting
    /// fading out where it was. Just the transcript otherwise.
    fn handed_over(
        &mut self,
        transcript: AnyElement,
        t: &conduit_components::theme::ConduitTheme,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let Some(h) = &self.handoff else {
            return transcript;
        };
        let elapsed = cx
            .background_executor()
            .now()
            .saturating_duration_since(h.start);
        if Handoff::done(elapsed) {
            self.handoff = None;
            return transcript;
        }
        window.request_animation_frame();
        let (greeting, shown, rise) = Handoff::at(elapsed, cx.reduce_motion());
        let l10n = cx.l10n().clone();
        let r = t.roles;
        let leaving = (greeting > 0.001).then(|| {
            div()
                .absolute()
                .inset_0()
                .flex()
                .flex_col()
                .items_center()
                .justify_center()
                .gap(px(10.))
                .px(px(32.))
                .pb(px(EMPTY_LIFT))
                .opacity(greeting)
                .child(empty_chat_words(h.greeting.clone(), t))
                .when(h.temporary, |d| {
                    d.child(
                        div()
                            .max_w(px(420.))
                            .text_center()
                            .text_size(px(t.metrics.control))
                            .text_color(r.text_faint)
                            .child(SharedString::from(l10n.desktop_temporary_hint())),
                    )
                })
        });
        div()
            .flex_1()
            .min_h_0()
            .flex()
            .flex_col()
            .relative()
            .children(leaving)
            .child(
                div()
                    .flex_1()
                    .min_h_0()
                    .flex()
                    .flex_col()
                    .relative()
                    .top(px(rise))
                    .opacity(shown)
                    .child(transcript),
            )
            .into_any_element()
    }

    /// A Hermes agent's work over the composer: the chip naming what runs
    /// (it opens the background work sheet), then the plan.
    fn hermes_docked(&self, window: &mut Window, cx: &mut Context<Self>) -> Vec<AnyElement> {
        let Some(chat) = self.chat.as_ref() else {
            return vec![];
        };
        let hermes = chat.store.read(cx).hermes.clone();
        let (agents, processes) = hermes.read(cx).running();
        let plan = hermes.read(cx).work.as_ref().and_then(|w| w.plan.clone());
        let chat_id = hermes.read(cx).chat_id().to_string();
        let t = cx.conduit().clone();
        let l10n = cx.l10n().clone();
        let open_work: crate::views::chat::hermes_work::Action = {
            let hermes = hermes.clone();
            std::rc::Rc::new(move |window, cx| {
                crate::views::hermes_work_sheet::open(hermes.clone(), window, cx)
            })
        };
        let chip = crate::views::chat::hermes_work::work_chip(
            agents, processes, open_work, &l10n, &t, window, cx,
        );
        let plan = plan.and_then(|plan| {
            let folded = crate::stores::hermes_work::plan_folded(&chat_id, plan.active, cx);
            let pane = cx.entity().downgrade();
            let toggle: crate::views::chat::hermes_work::Action = {
                let chat_id = chat_id.clone();
                std::rc::Rc::new(move |_, cx| {
                    crate::stores::hermes_work::set_plan_folded(&chat_id, !folded, cx);
                    let _ = pane.update(cx, |_, cx| cx.notify());
                })
            };
            crate::views::chat::hermes_work::plan_card(&plan, folded, toggle, &l10n, &t, window, cx)
        });
        // Side questions and background runs, newest nearest the composer.
        let side_tasks: Vec<AnyElement> = hermes
            .read(cx)
            .side_tasks()
            .iter()
            .enumerate()
            .map(|(i, task)| {
                let dismiss: crate::views::chat::hermes_work::Action = {
                    let hermes = hermes.clone();
                    let id = task.id.clone();
                    let pane = cx.entity().downgrade();
                    std::rc::Rc::new(move |_, cx| {
                        let done = hermes.update(cx, |h, cx| h.dismiss(&id, cx));
                        let pane = pane.clone();
                        cx.spawn(async move |cx: &mut gpui_kit::AsyncApp| {
                            if let Err(e) = done.await {
                                log::warn!("hermes.work.dismiss: {e}");
                                let _ = pane.update(cx, |p, cx| {
                                    let message = cx.l10n().desktop_action_failed();
                                    p.toast(NoticeLevel::Warning, message, cx);
                                });
                            }
                        })
                        .detach();
                    })
                };
                crate::views::chat::hermes_work::side_task_card(task, i, dismiss, &l10n, &t)
            })
            .collect();
        // However many there are, they take a limited height and scroll,
        // so the chat keeps its room.
        // A new one is brought into view, by which it is rather than how
        // many there are: at the most kept, one comes as another goes.
        let newest = hermes.read(cx).side_tasks().last().map(|t| t.id.clone());
        if newest.is_some() && *self.side_tasks_newest.borrow() != newest {
            self.side_tasks_scroll.scroll_to_bottom();
        }
        *self.side_tasks_newest.borrow_mut() = newest;
        let side_tasks = (!side_tasks.is_empty()).then(|| {
            div()
                .id("hermes-side-tasks")
                .debug_selector(|| "hermes-side-tasks".into())
                .flex_none()
                .flex()
                .flex_col()
                .max_h(px(SIDE_TASKS_HEIGHT))
                .overflow_y_scroll()
                .track_scroll(&self.side_tasks_scroll)
                .children(side_tasks)
                .into_any_element()
        });
        chip.into_iter().chain(plan).chain(side_tasks).collect()
    }

    /// What docks above the composer: the messages queued behind the
    /// answer, and an approval card.
    fn docked(&self, window: &mut Window, cx: &mut Context<Self>) -> Option<AnyElement> {
        let hermes = self.hermes_docked(window, cx);
        let queue = self.chat.as_ref().and_then(|chat| {
            let t = cx.conduit().clone();
            let queue = chat.store.read(cx).queue.clone();
            let pane = cx.entity().downgrade();
            queue_panel(&queue, self.queue_edit.as_ref(), pane, &t, window, cx)
        });
        // A Hermes chat's queue, as its gateway lists it.
        let hermes_queue = self.hermes_shown(cx).and_then(|(chat_id, hermes)| {
            let t = cx.conduit().clone();
            let turns = hermes
                .read(cx)
                .queue()
                .map(<[_]>::to_vec)
                .unwrap_or_default();
            let pane = cx.entity().downgrade();
            let now = hermes.read(cx).queue_connection();
            // An edit begun on another connection is never shown with this
            // one's queue.
            let editing = self
                .hermes_queue_edits
                .get(&chat_id)
                .filter(|e| now.is_none() || e.connection.is_none() || e.connection == now);
            hermes_queue_panel(&turns, editing, pane, &t, window, cx)
        });
        let queue = queue.or(hermes_queue);
        // Open WebUI's task checklist, over everything else, as on the
        // phone.
        let tasks = self.chat.as_ref().and_then(|chat| {
            let t = cx.conduit().clone();
            let tasks = chat.store.read(cx).tasks.clone();
            let pane = cx.entity().downgrade();
            crate::views::chat::tasks::task_list(
                &tasks,
                self.tasks_open,
                std::rc::Rc::new(move |_, cx| {
                    let _ = pane.update(cx, |p, cx| {
                        p.tasks_open = !p.tasks_open;
                        cx.notify();
                    });
                }),
                &t,
                cx,
            )
        });
        let t = cx.conduit().clone();
        let chat_id = self.open_chat_id(cx);
        let speech = crate::views::chat::speech_bar::speech_bar(
            &self.stores.speech,
            &self.stores.app_settings,
            chat_id.as_deref(),
            &t,
            cx,
        );
        // The call, minimised or on in another chat: its capsule.
        let call = self.stores.call.read(cx);
        let here = self.call_here(cx);
        let capsule = (call.is_active() && (!here || call.collapsed)).then(|| {
            div()
                .flex()
                .justify_center()
                .pb(px(6.))
                .child(crate::views::chat::call::capsule(
                    &self.stores.call,
                    !here,
                    cx,
                ))
        });
        Some(
            div()
                .flex()
                .flex_col()
                .children(hermes)
                .children(tasks)
                .children(queue)
                .children(speech)
                .child(self.approvals.clone())
                .when(self.chat.is_some(), |d| d.child(self.prompt_card.clone()))
                .children(capsule)
                .into_any_element(),
        )
    }
}

/// The most height the side answers' cards take over the composer before
/// they scroll: one whole answer and the start of the next.
pub const SIDE_TASKS_HEIGHT: f32 = 300.;

/// Runs `f` on the main window's chat pane.
///
/// Deferred: a key binding dispatches the action from inside the window's
/// own update, where the window cannot be updated again (the call would
/// fail quietly).
fn with_pane(
    cx: &mut App,
    f: impl FnOnce(&mut ChatPane, &mut Window, &mut Context<ChatPane>) + 'static,
) {
    cx.defer(move |cx| with_pane_now(cx, f));
}

fn with_pane_now(cx: &mut App, f: impl FnOnce(&mut ChatPane, &mut Window, &mut Context<ChatPane>)) {
    let Some(state) = cx.try_global::<AppState>() else {
        return;
    };
    let (Some(handle), Some(view)) = (state.main_window, state.main_view.clone()) else {
        return;
    };
    // Only for the main window (Settings and the SSO window have their own
    // keys). A window that has just closed may still read as active.
    if let Some(active) = cx.active_window()
        && active != handle
        && cx.windows().contains(&active)
    {
        return;
    }
    let pane = view.read(cx).chat_pane.clone();
    let _ = handle.update(cx, |_, window, cx| {
        pane.update(cx, |p, cx| f(p, window, cx))
    });
}

/// The chat shortcuts, on the app so they work wherever focus is. Not the
/// Chat menu's items that grey out (Ask Conduit, Read Aloud, Stop Speaking,
/// Start Voice Call, Chat Settings… and Tool Settings…): a handler here
/// would keep them enabled, so the windows take them while they act
/// ([`crate::views::main_window`], [`crate::menus::app_commands`]).
pub fn register_actions(cx: &mut App) {
    cx.on_action(|_: &FocusComposer, cx| with_pane(cx, |p, w, cx| p.focus_composer(w, cx)));
    cx.on_action(|_: &FocusModelPicker, cx| with_pane(cx, |p, w, cx| p.open_model_picker(w, cx)));
    cx.on_action(|_: &ChooseModel, cx| with_pane(cx, |p, w, cx| p.open_model_picker(w, cx)));
    cx.on_action(|_: &StopGenerating, cx| with_pane(cx, |p, _, cx| p.stop(cx)));
    cx.on_action(|_: &crate::actions::ShowCall, cx| {
        crate::open_main_window(cx);
        cx.defer(|cx| with_pane_now(cx, |p, _, cx| p.show_call(cx)));
    });
    cx.on_action(|_: &crate::actions::EndCall, cx| {
        if let Some(call) = cx.try_global::<AppState>().map(|s| s.stores.call.clone()) {
            call.update(cx, |c, cx| c.end(cx));
        }
    });
    cx.on_action(|_: &CopyLastResponse, cx| with_pane(cx, |p, _, cx| p.copy_last_response(cx)));
    cx.on_action(|_: &crate::actions::OpenComputer, cx| {
        with_pane(cx, |p, _, cx| p.open_computer(cx))
    });
    cx.on_action(|_: &crate::actions::ToggleTemporaryChat, cx| {
        with_pane(cx, |p, _, cx| p.toggle_temporary(cx))
    });
    cx.on_action(|_: &CopyLastCodeBlock, cx| with_pane(cx, |p, _, cx| p.copy_last_code_block(cx)));
    cx.on_action(|_: &crate::actions::CopySelection, cx| {
        with_pane(cx, |p, _, cx| p.copy_selection(cx))
    });
    cx.on_action(|_: &crate::actions::Dictate, cx| {
        with_pane(cx, |p, w, cx| {
            p.composer.update(cx, |c, cx| c.toggle_dictation(w, cx))
        })
    });
    cx.on_action(|_: &crate::actions::ExpandEditor, cx| {
        with_pane(cx, |p, w, cx| {
            p.composer.update(cx, |c, cx| {
                let on = !c.expanded;
                c.set_expanded(on, w, cx)
            })
        })
    });
}

/// What a chat pane draws where the message box goes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ComposerPlace {
    Composer,
    /// The open voice call's strip, in this chat.
    CallStrip,
    /// A Hermes session another Hermes app owns.
    HermesNotice,
    /// A chat opened from a shared link.
    SharedLinkNotice,
    /// Another user's chat.
    ReadOnlyNotice,
}

impl Render for ChatPane {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        self.sync_computer(cx);
        let l10n = cx.l10n().clone();
        let t = cx.conduit().clone();
        let r = t.roles;
        let (title, temporary, missing, read_only, hermes) = match &self.chat {
            Some(chat) => {
                let s = chat.store.read(cx);
                (
                    s.title()
                        .map(str::to_string)
                        .filter(|t| !t.is_empty())
                        .unwrap_or_else(|| l10n.desktop_new_conversation()),
                    s.temporary,
                    s.missing,
                    s.read_only(),
                    s.hermes().cloned(),
                )
            }
            None => (
                String::new(),
                self.composer.read(cx).temporary,
                false,
                false,
                None,
            ),
        };
        let hermes_read_only = hermes.as_ref().is_some_and(|h| h.read_only);
        let shared_link = self
            .chat
            .as_ref()
            .and_then(|c| c.store.read(cx).shared_link().cloned());
        // The header (SPEC "Header"): the title block (title over model)
        // beside the sidebar's glass toggle, the glass pair at the trailing
        // edge, floating over the transcript. The title block opens the
        // model picker, as the pill did.
        let model_name = self.composer.read(cx).model_name(cx);
        let picker_open = self.composer.read(cx).picker_open();
        let pill_title = self
            .chat
            .as_ref()
            .map(|_| SharedString::from(title.clone()));
        let shown_title = pill_title
            .clone()
            .unwrap_or_else(|| SharedString::from(l10n.new_chat()));
        let keys = conduit_components::views::focus::hints(cx);
        let composer = self.composer.downgrade();
        let previous = self.title_crossfade(pill_title.as_ref(), window, cx);
        // Another user's chat, shared through a folder: read, never answered.
        // So is a Hermes session another Hermes app owns, until continued.
        let locked = read_only || hermes_read_only;
        let title_block = match hermes.as_ref().and_then(|h| h.bot.clone()) {
            // A Bot Chat runs as its bot, on the bot's own model: the
            // block names the bot under the title, with its face (it bobs
            // while it answers), and has no picker.
            Some(bot) => {
                let streaming = self
                    .chat
                    .as_ref()
                    .is_some_and(|c| c.store.read(cx).is_streaming());
                let rooms = self.stores.hermes_rooms.read(cx);
                let face = crate::views::hermes_faces::bot_face(&bot, rooms);
                if bot.has_avatar && face.image.is_none() {
                    crate::views::hermes_faces::request_avatars(
                        [bot.name.as_str()],
                        &self.stores.hermes_rooms,
                        cx,
                    );
                }
                TitleBlock::new("bot-title", shown_title.clone(), bot.title.clone())
                    .pickable(false)
                    .previous(previous)
                    .leading(crate::views::hermes_faces::face(
                        "bot-title-face",
                        &face,
                        22.,
                        streaming,
                        cx.reduce_motion(),
                    ))
            }
            None => {
                let model_line: SharedString = if locked {
                    format!("{} \u{b7} {model_name}", l10n.read_only()).into()
                } else {
                    model_name.clone().into()
                };
                TitleBlock::new("model-picker", shown_title.clone(), model_line)
                    .label(title_block_label(
                        &shown_title,
                        &l10n.desktop_model_chip(&model_name),
                        locked.then(|| l10n.read_only()).as_deref(),
                    ))
                    .read_only(locked)
                    .shortcut(keys.model_picker.clone())
                    .previous(previous)
                    .open(picker_open)
                    .on_click(Rc::new(move |_, window, cx| {
                        let _ = composer.update(cx, |c, cx| c.toggle_picker(window, cx));
                    }))
            }
        };
        // The sidebar's toggle leads the header whether or not the sidebar
        // shows (`v3-chat-light`, `v3-sidebar-hidden-light`). With the
        // sidebar hidden the header starts after the traffic lights; while
        // the sidebar slides, the room follows it (the toggle moves with
        // the sidebar as one).
        let sidebar_visible = self.layout.read(cx).state.sidebar_visible;
        let reveal = SidebarReveal::of(sidebar_visible, cx);
        let covered =
            (reveal < 1.).then(|| crate::views::main_window::SidebarWidth::of(cx) * reveal);
        let inset = match covered {
            Some(covered) => {
                header::leading_inset(conduit_components::window::leading_room(cx), covered)
            }
            None => header::EDGE,
        };
        let mut toolbar = MainHeader::new(
            "chat-toolbar",
            conduit_components::strings::ActiveStrings::strings(&**cx)
                .chat_toolbar
                .clone(),
        )
        .floating(true)
        .leading(
            GlassButton::new(
                "show-sidebar",
                IconName::PanelLeft,
                if sidebar_visible {
                    l10n.desktop_menu_hide_sidebar()
                } else {
                    l10n.desktop_menu_show_sidebar()
                },
            )
            .shortcut(keys.toggle_sidebar.clone())
            .on_click(Rc::new(|_, window, cx| {
                window.dispatch_action(Box::new(ToggleSidebar), cx)
            })),
        )
        .title(title_block);
        if let Some(covered) = covered {
            toolbar = toolbar.sidebar_cover(covered);
        }
        let gnome = conduit_components::chrome::style(cx)
            == Some(conduit_components::chrome::ChromeStyle::Gnome);
        // Live Updates, while the realtime socket is down (never in a
        // Hermes chat, which does not use it).
        let health = self.stores.app_settings.read(cx).health.clone();
        let live_down =
            hermes.is_none() && health.as_ref().is_some_and(|h| h.available && !h.connected);
        let live_shown = self.track_live(live_down, cx);
        let live_popover = self.live_popover(live_shown, health.as_ref(), cx);
        let saveable = self.can_save_temporary(cx);
        let saving_waits = !saveable
            && self
                .chat
                .as_ref()
                .is_some_and(|c| c.store.read(cx).is_streaming());
        let chat_id = self
            .chat
            .as_ref()
            .map(|c| c.store.read(cx).chat_id().to_string());
        let state = HeaderState {
            chat_open: self.chat.is_some(),
            // A temporary chat (as opened, or as the server says it is).
            temporary: self.chat.as_ref().is_some_and(|chat| {
                let s = chat.store.read(cx);
                s.temporary || s.detail.as_ref().is_some_and(|d| d.temporary)
            }),
            read_only,
            live_down: live_shown,
            computer: chat_id.as_ref().is_some_and(|id| {
                self.computer
                    .as_ref()
                    .is_some_and(|c| c.available() && &c.chat_id == id)
            }),
            side_pane: crate::views::side_pane::OFFERED,
        };
        let new_chat = || {
            PairItem::new("new-chat-toolbar", IconName::SquarePen, l10n.new_chat())
                .shortcut(keys.new_chat.clone())
                .on_click(Rc::new(|_, window, cx| {
                    window.dispatch_action(Box::new(crate::actions::NewChat), cx)
                }))
        };
        // GNOME's chat menu is ⋮, beside its window controls.
        let more_glyph = if gnome {
            IconName::EllipsisVertical
        } else {
            IconName::Ellipsis
        };
        // Narrow, Computer and then the side pane fold into More (the
        // pair's, or one added where the header has none), from this frame's
        // width alone.
        let plan = fold_header(
            header_items(&state),
            crate::views::main_window::PaneWidth::of(window, cx),
            inset,
            header::end_room(covered.is_none(), cx),
            &t.metrics,
        );
        self.folded = plan.folded.clone();
        let folded_entries = Rc::new(self.folded_menu_items(cx));
        for item in plan.shown {
            toolbar = match item {
                HeaderItem::LiveConnection => {
                    let pane = cx.entity().downgrade();
                    toolbar.trailing(
                        div()
                            .flex()
                            .child(
                                GlassButton::new(
                                    "live-connection",
                                    IconName::CloudOff,
                                    l10n.live_connection_details(),
                                )
                                .tint(r.danger)
                                .tooltip(l10n.live_connection_details_title())
                                .toggled(self.live_anchor.is_some())
                                .on_click(Rc::new(
                                    move |e, _, cx| {
                                        let at = e.position();
                                        let _ = pane.update(cx, |p, cx| p.toggle_live(at, cx));
                                    },
                                )),
                            )
                            // Heard as it appears: the connection went down.
                            .child(conduit_components::announce::live_text(
                                "live-connection-down",
                                Some(l10n.live_connection_details_message().into()),
                                conduit_components::announce::Priority::Medium,
                            )),
                    )
                }
                HeaderItem::Computer => {
                    let offer = self.computer.clone();
                    let stores = self.stores.clone();
                    toolbar.trailing(
                        GlassButton::new("chat-computer", IconName::Monitor, l10n.computer_title())
                            .on_click(Rc::new(move |_, _, cx| {
                                if let Some(offer) = &offer {
                                    crate::views::terminal::computer::open(
                                        stores.clone(),
                                        offer.chat_id.clone(),
                                        offer.status.clone(),
                                        cx,
                                    );
                                }
                            })),
                    )
                }
                HeaderItem::SidePane => {
                    let open = cx
                        .try_global::<crate::AppState>()
                        .is_some_and(|s| s.layout.read(cx).state.side_pane_open);
                    toolbar.trailing(
                        GlassButton::new(
                            "toggle-side-pane",
                            IconName::PanelRight,
                            if open {
                                l10n.desktop_menu_hide_side_pane()
                            } else {
                                l10n.desktop_menu_show_side_pane()
                            },
                        )
                        .toggled(open)
                        .on_click(Rc::new(|_, window, cx| {
                            window.dispatch_action(Box::new(crate::actions::ToggleSidePane), cx)
                        })),
                    )
                }
                HeaderItem::NewChat => toolbar.trailing(
                    GlassButton::new("new-chat-toolbar", IconName::SquarePen, l10n.new_chat())
                        .shortcut(keys.new_chat.clone())
                        .on_click(Rc::new(|_, window, cx| {
                            window.dispatch_action(Box::new(crate::actions::NewChat), cx)
                        })),
                ),
                // The chat's commands, as the sidebar's context menu has
                // them.
                HeaderItem::Pair(PairSecond::More) => {
                    let id = chat_id.clone().unwrap_or_default();
                    toolbar.trailing(GlassPair::new(
                        "chat-pair",
                        new_chat(),
                        PairItem::new("chat-more", more_glyph, l10n.more())
                            .opens_menu()
                            .on_click(Rc::new(move |e, window, cx| {
                                show_chat_menu(id.clone(), e.position(), window, cx);
                            })),
                    ))
                }
                // Save Chat in place of More, as on the phone.
                HeaderItem::Pair(PairSecond::SaveChat) => {
                    let pane = cx.entity().downgrade();
                    toolbar.trailing(GlassPair::new(
                        "chat-pair",
                        new_chat(),
                        PairItem::new("save-chat", IconName::Save, l10n.save_chat())
                            // Off while the answer is written: the tooltip
                            // says so.
                            .tooltip(if saving_waits {
                                l10n.desktop_already_generating()
                            } else {
                                l10n.save_chat()
                            })
                            .disabled(!saveable)
                            .on_click(Rc::new(move |_, window, cx| {
                                let _ = pane.update(cx, |p, cx| p.save_temporary(window, cx));
                            })),
                    ))
                }
                // A new chat's More: the phone's temporary-chat switch, as a
                // checked item (on: back to a kept chat).
                HeaderItem::Pair(PairSecond::NewChatMenu) => {
                    let label = l10n.temporary_chat();
                    toolbar.trailing(GlassPair::new(
                        "chat-pair",
                        new_chat(),
                        PairItem::new("chat-more", more_glyph, l10n.more())
                            .opens_menu()
                            .on_click({
                                let folded = folded_entries.clone();
                                Rc::new(move |e, window, cx| {
                                    let menu = gpui_kit::component::native_menu::NativeMenu::new()
                                        .menu_with_check(
                                            label.clone(),
                                            temporary,
                                            Box::new(crate::actions::ToggleTemporaryChat),
                                        );
                                    with_entries(menu, &folded).show(e.position(), window, cx);
                                })
                            }),
                    ))
                }
            };
        }
        // A header with no More (a temporary chat's, another user's) gets
        // one for what folded.
        if plan.add_more {
            let folded = folded_entries.clone();
            toolbar = toolbar.trailing(
                GlassButton::new("header-more", more_glyph, l10n.more()).on_click(Rc::new(
                    move |e, window, cx| {
                        with_entries(gpui_kit::component::native_menu::NativeMenu::new(), &folded)
                            .show(e.position(), window, cx);
                    },
                )),
            );
        }
        // The picker hangs from the title block's leading edge, 7 below it,
        // and grows from that corner (SPEC "Model Picker").
        let (picker_x, picker_y) = header::picker_origin(inset, &t.metrics, t.prefs.density);
        // Inside the pane as it is this frame (the side pane beside it, the
        // sidebar hidden or not), whenever it opens or the pane resizes.
        let picker_x = picker_left(
            picker_x,
            crate::views::main_window::PaneWidth::of(window, cx),
            crate::views::chat::composer::PICKER_WIDTH,
        );
        let picker = self
            .composer
            .update(cx, |c, cx| c.picker_view(&t, window, cx))
            .map(|p| {
                div()
                    .absolute()
                    .top(px(picker_y))
                    .left(px(picker_x))
                    .child(p)
                    .into_any_element()
            });
        // The transcript runs under the header: its first row starts below
        // the header's row, and keyboard focus is brought clear of it.
        let header_height = header::height_for(&t.metrics);
        self.apply_top_inset(cx);
        let docked = self.docked(window, cx);
        let column = crate::views::chat::column_width(cx);
        let toasts = crate::views::toasts::toast_dock(&self.stores.toasts, window, cx)
            .map(IntoElement::into_any_element);
        // The voice call in this chat, open: its strip where the composer is.
        let place = self.composer_place(cx);
        // The message box gave way (a call opened, the chat's details came
        // back read-only) while it had the keyboard: off the drawn tree,
        // keys and commands would start past the window's handlers. The
        // keyboard goes, in this same frame, to a handle this frame draws
        // (no later frame is promised: a refresh inside a draw does nothing).
        if place != ComposerPlace::Composer && self.composer.read(cx).has_keyboard(window, cx) {
            let home = self.home.clone().unwrap_or_else(|| self.dock_focus.clone());
            window.focus(&home, cx);
        }
        if let Some(asked) = self.keyboard_asked.take()
            && place == ComposerPlace::Composer
            && *self.stores.navigation.read(cx).selection() == asked
            && !self.composer.read(cx).has_keyboard(window, cx)
        {
            self.composer.update(cx, |c, cx| c.focus_input(window, cx));
        }
        let mut call_strip = (place == ComposerPlace::CallStrip)
            .then(|| crate::views::chat::call::strip(&self.stores.call, cx));
        let room_probe = self
            .chat
            .as_ref()
            .map(|c| composer_room_probe(&c.transcript, cx));
        let body: AnyElement = match &self.chat {
            // The phone's new chat: the greeting in the middle of the page,
            // the composer at the bottom where every chat has it.
            None => div()
                .flex_1()
                .min_h_0()
                .flex()
                .flex_col()
                .child(
                    div()
                        .flex_1()
                        .min_h_0()
                        .flex()
                        .flex_col()
                        .items_center()
                        .justify_center()
                        .gap(px(10.))
                        .px(px(32.))
                        // At the optical centre: a little above the middle.
                        .pb(px(EMPTY_LIFT))
                        .child(empty_chat_words(self.greeting(cx), &t))
                        .when(temporary, |d| {
                            d.child(
                                div()
                                    .max_w(px(420.))
                                    .text_center()
                                    .text_size(px(t.metrics.control))
                                    .text_color(r.text_faint)
                                    .child(SharedString::from(l10n.desktop_temporary_hint())),
                            )
                        }),
                )
                .child(
                    div().track_focus(&self.dock_focus).child(composer_dock(
                        toasts,
                        docked,
                        call_strip
                            .take()
                            .unwrap_or_else(|| self.composer.clone().into_any_element()),
                        column,
                    )),
                )
                .into_any_element(),
            Some(chat) => div()
                .flex_1()
                .min_h_0()
                .flex()
                .flex_col()
                .relative()
                .child(if missing {
                    div()
                        .flex_1()
                        .flex()
                        .items_center()
                        .justify_center()
                        .text_size(px(t.metrics.body))
                        .text_color(r.text_subtle)
                        .child(SharedString::from(l10n.desktop_chat_missing()))
                        .into_any_element()
                } else {
                    self.handed_over(chat.transcript.clone().into_any_element(), &t, window, cx)
                })
                // SPEC: the composer floats 16 over the pane's bottom and the
                // transcript runs (and fades) under it: its height, with
                // whatever docks on it, is the transcript's bottom inset.
                .child(
                    div()
                        .track_focus(&self.dock_focus)
                        .absolute()
                        .left_0()
                        .right_0()
                        .bottom_0()
                        .children(room_probe)
                        .child(composer_dock(
                            toasts,
                            docked,
                            if let (ComposerPlace::HermesNotice, Some(hermes)) =
                                (place, hermes.as_ref())
                            {
                                self.hermes_read_only_notice(hermes, &t, cx)
                            } else if let (ComposerPlace::SharedLinkNotice, Some(shared)) =
                                (place, shared_link.as_ref())
                            {
                                self.shared_link_notice(shared, &t, cx)
                            } else if place == ComposerPlace::ReadOnlyNotice {
                                conduit_components::views::composer::composer_notice(
                                    "read-only-notice",
                                    IconName::Lock,
                                    l10n.read_only_shared_chat(),
                                    None,
                                    &t,
                                )
                                .into_any_element()
                            } else {
                                call_strip
                                    .take()
                                    .unwrap_or_else(|| self.composer.clone().into_any_element())
                            },
                            column,
                        )),
                )
                .into_any_element(),
        };
        let find_bar = match &self.chat {
            Some(chat) if self.find_open => {
                Some(self.find_bar(&chat.transcript.clone(), window, cx))
            }
            _ => None,
        };
        div()
            .key_context(CHAT_PANE_CONTEXT)
            .on_action(
                cx.listener(|this, _: &crate::actions::FocusNextControl, window, cx| {
                    this.tab(false, window, cx)
                }),
            )
            .on_action(cx.listener(
                |this, _: &crate::actions::FocusPreviousControl, window, cx| {
                    this.tab(true, window, cx)
                },
            ))
            .relative()
            .size_full()
            .flex()
            .flex_col()
            .child(body)
            // Over the transcript (drawn after it, so it takes its own
            // clicks and paints over what scrolls under it), but first in
            // Tab order after the sidebar: the header, then the find bar
            // under it (see `MainWindowFrame`'s tab groups).
            .child(
                div()
                    .absolute()
                    .top_0()
                    .left_0()
                    .right_0()
                    .tab_group()
                    .tab_index(HEADER_TAB_GROUP)
                    .child(toolbar)
                    .children(find_bar.map(|bar| {
                        div()
                            .absolute()
                            .top(px(header_height))
                            .left_0()
                            .right_0()
                            .bg(r.content)
                            .child(bar)
                    })),
            )
            .children(picker)
            .children(live_popover)
    }
}

/// What VoiceOver reads for the chat's title block: the title, then the
/// model it picks ("Model: …"); "Read-only" between them for a chat that
/// cannot be answered, as the model line shows it.
fn title_block_label(title: &str, model: &str, read_only: Option<&str>) -> String {
    match read_only {
        Some(read_only) => format!("{title}, {read_only}, {model}"),
        None => format!("{title}, {model}"),
    }
}

/// The model picker's leading edge: hung from the title block (`origin`)
/// where it fits, else moved in so it ends 8 inside the pane (`pane` wide,
/// 0 before the pane is laid out), never past its leading edge.
fn picker_left(origin: f32, pane: f32, picker: f32) -> f32 {
    const MARGIN: f32 = 8.;
    if pane <= 0. {
        return origin;
    }
    origin.min(pane - picker - MARGIN).max(MARGIN)
}

/// The transcript's top inset under a header `header` tall: the header's
/// height less 4 (the first row's own room above its text) while Find is
/// closed; the Find bar's bottom while it is open, so a revealed match
/// clears the bar entirely.
fn transcript_top_inset(header: f32, find_open: bool) -> f32 {
    if find_open {
        header + FIND_BAR_HEIGHT
    } else {
        header - 4.
    }
}

/// The Find bar's height, under the header.
const FIND_BAR_HEIGHT: f32 = 40.;

/// The chat pane's header (and its find bar) in Tab order: after the
/// sidebar's group, before the transcript and composer.
const HEADER_TAB_GROUP: isize = conduit_components::views::shell::SIDEBAR_TAB_GROUP + 1;

/// What the chat header's trailing edge shows, given its chat.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
struct HeaderState {
    /// A chat is open (not a new chat).
    chat_open: bool,
    /// The open chat is temporary (as opened, or as the server says).
    temporary: bool,
    /// Another user's chat: no menu to offer.
    read_only: bool,
    /// Live Updates is down long enough to say so.
    live_down: bool,
    /// The chat's terminal offers its Computer.
    computer: bool,
    /// The side pane can be shown (the Mac).
    side_pane: bool,
}

/// The second button of the header's glass pair.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum PairSecond {
    /// The chat's menu.
    More,
    /// A temporary chat's Save Chat, in More's place (as on the phone).
    SaveChat,
    /// A new chat's More: Temporary Chat.
    NewChatMenu,
}

/// One control at the header's trailing edge, leading to trailing.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum HeaderItem {
    LiveConnection,
    Computer,
    SidePane,
    /// New Chat alone (another user's chat: no menu).
    NewChat,
    /// The glass pair: New Chat and the second button.
    Pair(PairSecond),
}

/// What a chat header shows and folds this frame.
#[derive(Clone, Debug, PartialEq, Eq)]
struct HeaderPlan {
    shown: Vec<HeaderItem>,
    /// Into More, in fold order.
    folded: Vec<HeaderItem>,
    /// A More button joins the header (it has none of its own).
    add_more: bool,
}

/// `items` (from [`header_items`]) in a pane `pane` wide whose header leads
/// at `inset` and keeps `end` at its trailing edge: Computer, then the side
/// pane, fold into More once the title block is at its least. A pure
/// function of this frame's width.
fn fold_header(items: Vec<HeaderItem>, pane: f32, inset: f32, end: f32, m: &Metrics) -> HeaderPlan {
    let glass = m.glass_button;
    let pair = 2. * glass - 4.;
    let foldable = |i: &HeaderItem| matches!(i, HeaderItem::Computer | HeaderItem::SidePane);
    let width = |i: &HeaderItem| match i {
        HeaderItem::Pair(_) => pair,
        _ => glass,
    };
    let fixed: Vec<f32> = items.iter().filter(|i| !foldable(i)).map(width).collect();
    let fixed_w =
        fixed.iter().sum::<f32>() + header::TRAILING_GAP * fixed.len().saturating_sub(1) as f32;
    // Fold order: Computer, then the side pane.
    let mut order: Vec<HeaderItem> = items.iter().copied().filter(foldable).collect();
    order.sort_by_key(|i| usize::from(*i == HeaderItem::SidePane));
    let widths: Vec<f32> = order.iter().map(width).collect();
    let has_more = items.iter().any(|i| {
        matches!(
            i,
            HeaderItem::Pair(PairSecond::More) | HeaderItem::Pair(PairSecond::NewChatMenu)
        )
    });
    let k = header::fold_count(
        pane,
        inset,
        end,
        m,
        fixed_w,
        &widths,
        if has_more { 0. } else { glass },
    );
    let folded: Vec<HeaderItem> = order[..k].to_vec();
    HeaderPlan {
        shown: items.into_iter().filter(|i| !folded.contains(i)).collect(),
        add_more: k > 0 && !has_more,
        folded,
    }
}

/// `menu` with `entries` added (after a separator when it has items).
fn with_entries(
    menu: gpui_kit::component::native_menu::NativeMenu,
    entries: &[(String, Box<dyn gpui_kit::Action>)],
) -> gpui_kit::component::native_menu::NativeMenu {
    if entries.is_empty() {
        return menu;
    }
    let menu = if menu.is_empty() {
        menu
    } else {
        menu.separator()
    };
    entries.iter().fold(menu, |m, (label, action)| {
        m.menu(label.clone(), action.boxed_clone())
    })
}

/// The header's trailing controls for `s` (`v3-chat-light`): the
/// situational buttons, then the glass pair 14 from the edge.
fn header_items(s: &HeaderState) -> Vec<HeaderItem> {
    let mut items = vec![];
    if s.live_down {
        items.push(HeaderItem::LiveConnection);
    }
    if s.chat_open && !s.read_only && s.computer {
        items.push(HeaderItem::Computer);
    }
    if s.side_pane {
        items.push(HeaderItem::SidePane);
    }
    items.push(if !s.chat_open {
        HeaderItem::Pair(PairSecond::NewChatMenu)
    } else if s.temporary {
        HeaderItem::Pair(PairSecond::SaveChat)
    } else if s.read_only {
        HeaderItem::NewChat
    } else {
        HeaderItem::Pair(PairSecond::More)
    });
    items
}

impl ChatPane {
    /// Keeps time while the socket is down: whether Live Updates shows yet
    /// (after [`live_connection::SHOW_AFTER`]); its popover closes once the
    /// socket is back.
    fn track_live(&mut self, down: bool, cx: &mut Context<Self>) -> bool {
        use crate::views::chat::live_connection::SHOW_AFTER;
        if !down {
            self.live_down_since = None;
            self._live_wait = None;
            self.live_anchor = None;
            return false;
        }
        let since = *self
            .live_down_since
            .get_or_insert_with(std::time::Instant::now);
        let elapsed = since.elapsed();
        if elapsed >= SHOW_AFTER {
            return true;
        }
        if self._live_wait.is_none() {
            let wait = SHOW_AFTER - elapsed;
            self._live_wait = Some(cx.spawn(async move |this, cx| {
                cx.background_executor()
                    .timer(wait + std::time::Duration::from_millis(20))
                    .await;
                let _ = this.update(cx, |p, cx| {
                    p._live_wait = None;
                    cx.notify();
                });
            }));
        }
        false
    }

    /// Opens or closes the Live Updates popover, hanging from `at`.
    fn toggle_live(&mut self, at: gpui_kit::Point<gpui_kit::Pixels>, cx: &mut Context<Self>) {
        self.live_anchor = match self.live_anchor {
            Some(_) => None,
            None => Some(at),
        };
        cx.notify();
    }

    /// The Live Updates popover, under its toolbar item, while open.
    fn live_popover(
        &self,
        shown: bool,
        health: Option<&conduit_protocol::ConnectionHealth>,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        use crate::views::chat::live_connection::{self as live, handler};
        let at = self.live_anchor.filter(|_| shown)?;
        let health = health?;
        let t = cx.conduit().clone();
        let l10n = cx.l10n().clone();
        let store = self.stores.app_settings.read(cx);
        let (reconnecting, failed) = (store.reconnecting, store.reconnect_failed);
        let settings = self.stores.app_settings.clone();
        let pane = cx.entity().downgrade();
        let close = pane.clone();
        let card = live::card(
            health,
            reconnecting,
            failed,
            handler(move |_, cx| settings.update(cx, |s, cx| s.reconnect(cx))),
            handler(move |_, cx| {
                let _ = pane.update(cx, |p, cx| {
                    p.live_anchor = None;
                    cx.notify();
                });
                crate::open_settings(Some(crate::views::settings::Tab::Connection), cx);
            }),
            &l10n,
            &t,
        )
        .on_mouse_down_out(move |_, _, cx| {
            let _ = close.update(cx, |p, cx| {
                p.live_anchor = None;
                cx.notify();
            });
        });
        // Hangs from its item by a tail, as the transcript's popovers do:
        // the card's right edge a little past the item, the tail's tip
        // under the item's middle.
        use crate::views::chat::transcript::{TAIL_HEIGHT, popover_tail};
        const PAST: f32 = 18.;
        let r = t.roles;
        let hung = div()
            .relative()
            .pt(px(TAIL_HEIGHT))
            .child(card)
            .child(popover_tail(
                px(live::CARD_WIDTH - PAST),
                true,
                r.overlay,
                r.border_strong,
            ));
        Some(
            gpui_kit::deferred(
                gpui_kit::anchored()
                    .anchor(gpui_kit::Anchor::TopRight)
                    .position(gpui_kit::point(
                        at.x + px(PAST),
                        px(conduit_components::window::TOOLBAR_HEIGHT - 6.),
                    ))
                    .snap_to_window_with_margin(px(8.))
                    .child(hung),
            )
            .with_priority(3)
            .into_any_element(),
        )
    }
}

impl ChatPane {
    /// The open chat's new title (named after its first answer) crossfades
    /// in over the old one (150 ms), rather than cutting; another chat, or
    /// a first title, shows at once. Returns the old title and how far the
    /// crossfade is.
    fn title_crossfade(
        &mut self,
        title: Option<&SharedString>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Option<(SharedString, f32)> {
        let chat = self
            .chat
            .as_ref()
            .map(|c| c.store.read(cx).chat_id().to_string());
        let now = cx.background_executor().now();
        let shown = chat.zip(title.map(|t| t.to_string()));
        if shown != self.title_shown {
            self.title_change = retitled(&self.title_shown, &shown).map(|was| (was, now));
            self.title_shown = shown;
        }
        let (old, start) = self.title_change.clone()?;
        let spec = conduit_components::motion::specs::REGEN_CROSSFADE;
        let p = now.saturating_duration_since(start).as_secs_f32() / spec.duration.as_secs_f32();
        if p >= 1. {
            self.title_change = None;
            return None;
        }
        window.request_animation_frame();
        Some((SharedString::from(old), spec.curve.sample(p)))
    }
}

/// The title a toolbar showing `now` (chat id, title) crossfades from, after
/// showing `was`: the same chat renamed. Another chat, or a first title,
/// shows at once.
fn retitled(was: &Option<(String, String)>, now: &Option<(String, String)>) -> Option<String> {
    match (was, now) {
        (Some((was_chat, was)), Some((chat, title))) if was_chat == chat && was != title => {
            Some(was.clone())
        }
        _ => None,
    }
}

#[cfg(test)]
mod header_tests {
    use super::{
        HeaderItem, HeaderState, PairSecond, header_items, picker_left, title_block_label,
        transcript_top_inset,
    };

    /// The transcript's content clears what floats over it: the header
    /// (less the first row's own 4 pt of room) with Find closed, the Find
    /// bar's bottom (52 + 40 = 92 at Standard) with it open.
    #[test]
    fn the_transcript_clears_the_find_bars_bottom() {
        assert_eq!(transcript_top_inset(52., false), 48.);
        assert_eq!(transcript_top_inset(52., true), 92.);
        assert_eq!(transcript_top_inset(56., true), 96.);
    }

    /// The model picker hangs from the title block where the pane has room,
    /// and moves in to stay inside it where it has not (a 420 pt pane
    /// beside the side pane, the sidebar hidden).
    #[test]
    fn the_model_picker_stays_inside_the_chat_pane() {
        assert_eq!(picker_left(126., 1000., 320.), 126.);
        assert_eq!(picker_left(126., 420., 320.), 420. - 320. - 8.);
        // Narrower than the picker: from the pane's leading edge.
        assert_eq!(picker_left(54., 240., 320.), 8.);
        // Not laid out yet: as hung.
        assert_eq!(picker_left(54., 0., 320.), 54.);
    }

    /// At the narrowest pane (444) on each platform's chrome, both
    /// densities: Computer, then the side pane, fold into More where the
    /// header has no room for them; Live Updates and the pair never do;
    /// what stays fits beside the title block at its least.
    #[test]
    fn a_narrow_chat_header_folds_computer_then_the_side_pane_into_more() {
        use conduit_components::chrome::{ButtonLayout, ChromeStyle, Rooms};
        use conduit_components::theme::{Density, Metrics};
        use conduit_components::views::shell::header;
        let busy = HeaderState {
            live_down: true,
            computer: true,
            side_pane: true,
            ..plain()
        };
        let rooms =
            |style: ChromeStyle, buttons: &ButtonLayout| Rooms::of(style, buttons, true, true).end;
        for (platform, end) in [
            ("Mac", header::EDGE),
            (
                "Windows",
                header::EDGE + rooms(ChromeStyle::Windows, &ButtonLayout::windows()),
            ),
            (
                "GNOME",
                header::EDGE + rooms(ChromeStyle::Gnome, &ButtonLayout::gnome()),
            ),
        ] {
            for density in [Density::Standard, Density::Comfortable] {
                let m = Metrics::for_density(density);
                let plan = super::fold_header(header_items(&busy), 444., header::EDGE, end, &m);
                let what = format!("{platform} {density:?}");
                // Fold order, and never the warning or the pair.
                let order = [HeaderItem::Computer, HeaderItem::SidePane];
                assert_eq!(plan.folded, order[..plan.folded.len()].to_vec(), "{what}");
                assert!(plan.shown.contains(&HeaderItem::LiveConnection), "{what}");
                assert!(
                    plan.shown.contains(&HeaderItem::Pair(PairSecond::More)),
                    "{what}"
                );
                assert!(!plan.add_more, "{what}: the pair has More");
                // What stays fits beside the title at its least.
                let room = 444.
                    - header::EDGE
                    - end
                    - (m.glass_button + header::TITLE_GAP)
                    - header::TITLE_MIN
                    - header::TITLE_GAP;
                let widths: Vec<f32> = plan
                    .shown
                    .iter()
                    .map(|i| match i {
                        HeaderItem::Pair(_) => 2. * m.glass_button - 4.,
                        _ => m.glass_button,
                    })
                    .collect();
                let used =
                    widths.iter().sum::<f32>() + header::TRAILING_GAP * (widths.len() - 1) as f32;
                assert!(used <= room + 0.5, "{what}: {used} in {room}");
            }
        }
        // Windows' caption buttons leave no room: both fold there.
        let m = Metrics::for_density(Density::Standard);
        let windows = header::EDGE + rooms(ChromeStyle::Windows, &ButtonLayout::windows());
        let plan = super::fold_header(header_items(&busy), 444., header::EDGE, windows, &m);
        assert_eq!(
            plan.folded,
            vec![HeaderItem::Computer, HeaderItem::SidePane]
        );
        // The same header wide again: nothing stays folded.
        let plan = super::fold_header(header_items(&busy), 1000., header::EDGE, windows, &m);
        assert!(plan.folded.is_empty());
        // A temporary chat's header has no More: folding adds one.
        let temporary = HeaderState {
            temporary: true,
            ..busy
        };
        let plan = super::fold_header(header_items(&temporary), 444., header::EDGE, windows, &m);
        assert!(plan.add_more && !plan.folded.is_empty());
    }

    /// More's menu comes from the sidebar's row when the chat (or Hermes
    /// session) has one; without one (opened by id before the list is read,
    /// after a failed or reset read, another user's chat), the header shows
    /// its own menu of its folded controls and the chat's commands, so no
    /// action vanishes.
    #[test]
    fn more_falls_back_to_the_headers_own_menu_without_a_sidebar_row() {
        use super::{MoreMenu, more_menu_route};
        assert_eq!(more_menu_route(false, true), MoreMenu::Sidebar);
        assert_eq!(more_menu_route(true, true), MoreMenu::Hermes);
        assert_eq!(more_menu_route(false, false), MoreMenu::Own);
        assert_eq!(more_menu_route(true, false), MoreMenu::Own);
    }

    /// A read-only chat's title block says so, as its model line shows.
    #[test]
    fn the_title_block_names_a_read_only_chat_as_such() {
        assert_eq!(
            title_block_label("Trip plan", "Model: Kestrel 8B", Some("Read-only")),
            "Trip plan, Read-only, Model: Kestrel 8B"
        );
        assert_eq!(
            title_block_label("Trip plan", "Model: Kestrel 8B", None),
            "Trip plan, Model: Kestrel 8B"
        );
    }

    fn plain() -> HeaderState {
        HeaderState {
            chat_open: true,
            temporary: false,
            read_only: false,
            live_down: false,
            computer: false,
            side_pane: false,
        }
    }

    /// The header's trailing edge (`v3-chat-light`): the glass pair, New
    /// Chat and More, in every state but another user's chat (no menu to
    /// offer: New Chat alone). Nothing the old toolbar had is lost: Save
    /// Chat takes More's place in a temporary chat (as on the phone); a new
    /// chat's More holds Temporary Chat; Live Updates, Computer and the side
    /// pane come before the pair while they apply.
    #[test]
    fn every_chat_state_keeps_its_header_actions() {
        assert_eq!(
            header_items(&plain()),
            vec![HeaderItem::Pair(PairSecond::More)]
        );
        let temporary = HeaderState {
            temporary: true,
            ..plain()
        };
        assert_eq!(
            header_items(&temporary),
            vec![HeaderItem::Pair(PairSecond::SaveChat)]
        );
        let new_chat = HeaderState {
            chat_open: false,
            ..plain()
        };
        assert_eq!(
            header_items(&new_chat),
            vec![HeaderItem::Pair(PairSecond::NewChatMenu)]
        );
        let shared = HeaderState {
            read_only: true,
            ..plain()
        };
        assert_eq!(header_items(&shared), vec![HeaderItem::NewChat]);
        let busy = HeaderState {
            live_down: true,
            computer: true,
            side_pane: true,
            ..plain()
        };
        assert_eq!(
            header_items(&busy),
            vec![
                HeaderItem::LiveConnection,
                HeaderItem::Computer,
                HeaderItem::SidePane,
                HeaderItem::Pair(PairSecond::More),
            ]
        );
        // Computer is an open chat's own: never in a new or shared one.
        for state in [
            HeaderState {
                computer: true,
                ..new_chat
            },
            HeaderState {
                computer: true,
                ..shared
            },
        ] {
            assert!(!header_items(&state).contains(&HeaderItem::Computer));
        }
    }
}

#[cfg(test)]
mod title_tests {
    use super::retitled;

    fn shown(chat: &str, title: &str) -> Option<(String, String)> {
        Some((chat.into(), title.into()))
    }

    #[test]
    fn a_chat_named_after_its_first_answer_crossfades_its_title() {
        assert_eq!(
            retitled(
                &shown("c1", "Some math, please"),
                &shown("c1", "Orbital speed")
            ),
            Some("Some math, please".into())
        );
        // Another chat, or none before: at once.
        assert_eq!(retitled(&shown("c1", "A"), &shown("c2", "B")), None);
        assert_eq!(retitled(&None, &shown("c1", "A")), None);
        assert_eq!(retitled(&shown("c1", "A"), &None), None);
    }
}

/// The chat pane's key context: Tab and Shift-Tab follow the messages
/// ([`crate::actions::FocusNextControl`]).
pub const CHAT_PANE_CONTEXT: &str = "ConduitChatPane";

impl ChatPane {
    /// Tab and Shift-Tab: in the transcript's rows (and from the composer
    /// back into them) the order of the messages, scrolling rows off screen
    /// in ([`Transcript::tab`]); anywhere else the window's own order.
    fn tab(&mut self, back: bool, window: &mut Window, cx: &mut Context<Self>) {
        let below = self.dock_focus.clone();
        let handled = self.chat.as_ref().is_some_and(|chat| {
            chat.transcript
                .update(cx, |t, cx| t.tab(back, below, window, cx))
        });
        if !handled {
            // Not ours: the window's Tab (and any focus trap) has it.
            cx.propagate();
        }
    }
}

/// Auto-Playback's queue ([`ChatPane::play_next`]).
#[derive(Default)]
struct AutoPlayback {
    waiting: std::collections::VecDeque<Waiting>,
    /// A reading was asked for and the daemon has not answered yet.
    starting: bool,
    /// The answer last asked to be read.
    started: Option<Waiting>,
}

/// An answer that finished and waits to be read, with the words it
/// finished with.
struct Waiting {
    chat_id: String,
    message_id: String,
    text: String,
}

/// The composer's place at the bottom of the chat column, with toasts and
/// a card (an approval) docked above it.
/// Measures the floating composer (and what docks on it) as laid out and
/// gives its height to the transcript, which keeps its end that far up;
/// a change asks for the next frame, which redraws the transcript.
fn composer_room_probe(transcript: &gpui_kit::Entity<Transcript>, cx: &App) -> AnyElement {
    let room = transcript.read(cx).composer_room();
    let transcript = transcript.downgrade();
    gpui_kit::canvas(
        move |bounds, window, cx| {
            let height = f32::from(bounds.size.height);
            if (room.get() - height).abs() > 0.5 {
                room.set(height);
                let _ = transcript.update(cx, |_, cx| cx.notify());
                // Measured in prepaint: a notify now schedules nothing, so
                // ask for the frame that draws the transcript with it.
                window.request_animation_frame();
            }
        },
        |_, _, _, _| {},
    )
    .absolute()
    .top_0()
    .left_0()
    .size_full()
    .into_any_element()
}

/// How far above the middle of the empty chat its words sit (its optical
/// centre, as `v3-new-chat-light` places them).
const EMPTY_LIFT: f32 = 24.;

/// An empty chat's words (SPEC: "Start Chatting" at body size in the
/// tertiary tone), a heading for VoiceOver as the greeting was.
fn empty_chat_words(text: String, t: &conduit_components::theme::ConduitTheme) -> AnyElement {
    conduit_components::views::kit::heading(
        "greeting",
        text,
        1,
        t.metrics.body,
        gpui_kit::FontWeight::NORMAL,
        t.roles.text_faint,
    )
    .debug_selector(|| "empty-chat".into())
    .text_center()
    .into_any_element()
}

/// How much wider than the transcript's column the composer capsule is
/// (SPEC: 728 against 720).
const COMPOSER_OVERHANG: f32 = 8.;

fn composer_dock(
    toasts: Option<AnyElement>,
    docked: Option<AnyElement>,
    composer: AnyElement,
    column: f32,
) -> impl IntoElement {
    div()
        .relative()
        .flex_none()
        .flex()
        .flex_col()
        .items_center()
        .px(px(32.))
        .pb(px(16.))
        .child(
            div()
                .w_full()
                // SPEC: the capsule is 728 wide (the 760 composer column
                // less 16 a side), centred; 8 wider than the transcript.
                .max_w(px(column + COMPOSER_OVERHANG))
                .flex()
                .flex_col()
                // The card brings its own gap (it opens and closes with it),
                // as each toast does.
                .children(toasts)
                .children(docked)
                .child(composer),
        )
}

/// What the window says when the daemon refused `action`, in the phone's
/// words for a branch, a fork or a merge (`reason` is the core's failure:
/// `ChatBranchFailure` or `ComparisonMergeFailure`).
pub fn failure_text(action: ChatAction, reason: Option<&str>, l10n: &crate::l10n::L10n) -> String {
    match (action, reason) {
        (ChatAction::Load, _) => l10n.desktop_chat_load_failed(),
        (ChatAction::Send, Some("libreChatTemporaryChat")) => l10n.libre_chat_temporary_chat_off(),
        (ChatAction::Rate, _) => l10n.desktop_rating_not_saved(),
        (ChatAction::StopAnswer, _) => l10n.chat_stop_response_failed(),
        (ChatAction::Branch | ChatAction::Fork, Some("responseRunning" | "forkConflict")) => {
            l10n.chat_branch_wait_for_response()
        }
        (ChatAction::Branch | ChatAction::Fork, Some("unavailable")) => {
            l10n.chat_branch_unavailable()
        }
        (ChatAction::Branch | ChatAction::Fork, Some("ownerChanged")) => {
            l10n.chat_branch_owner_changed()
        }
        (ChatAction::Branch | ChatAction::Fork, Some("messageNotFound" | "notAnAlternative")) => {
            l10n.chat_branch_message_missing()
        }
        (ChatAction::Fork, Some("offline")) => l10n.chat_fork_offline(),
        (ChatAction::Fork, Some("forkForbidden")) => l10n.chat_fork_forbidden(),
        (ChatAction::Fork, Some("forkSourceMissing")) => l10n.chat_fork_source_missing(),
        (ChatAction::Fork, Some("forkUnsupported")) => l10n.chat_fork_unsupported(),
        (ChatAction::Fork, _) => l10n.chat_fork_failed(),
        (ChatAction::Merge, Some("unavailable")) => l10n.chat_merge_error_unavailable(),
        (ChatAction::Merge, Some("notMergeable" | "busy")) => l10n.chat_merge_error_not_mergeable(),
        (ChatAction::Merge, Some("ownerChanged")) => l10n.chat_merge_error_owner_changed(),
        (ChatAction::Merge, _) => l10n.chat_merge_error_failed(),
        _ => l10n.desktop_action_failed(),
    }
}

/// The sidebar's native menu for `chat_id`, from the toolbar's More button.
fn show_chat_menu(
    chat_id: String,
    position: gpui_kit::Point<gpui_kit::Pixels>,
    window: &mut Window,
    cx: &mut App,
) {
    let Some(view) = cx
        .try_global::<AppState>()
        .and_then(|s| s.main_view.clone())
    else {
        return;
    };
    let sidebar = view.read(cx).sidebar.clone();
    // What the header folded (from its narrow width), then the chat's own
    // commands.
    let pane = view.read(cx).chat_pane.clone();
    let mut leading = pane.read(cx).folded_menu_items(cx);
    leading.extend(pane.read(cx).more_menu_items(cx));
    let hermes = crate::stores::navigation::hermes_session_of(&chat_id).map(str::to_string);
    let stores = view.read(cx).stores.clone();
    let listed = match &hermes {
        Some(session) => stores.areas.read(cx).hermes_session(session).is_some(),
        None => stores
            .chat_list
            .read(cx)
            .find(&chat_id)
            .is_some_and(|c| !c.read_only),
    };
    match more_menu_route(hermes.is_some(), listed) {
        // A Hermes session's chat: its session's commands.
        MoreMenu::Hermes => sidebar.update(cx, |s, cx| {
            s.hermes_context_menu(
                hermes.as_deref().unwrap_or_default(),
                leading,
                position,
                window,
                cx,
            )
        }),
        MoreMenu::Sidebar => sidebar.update(cx, |s, cx| {
            s.context_menu_with(&chat_id, leading, position, window, cx)
        }),
        // No row to build from: the header's own entries.
        MoreMenu::Own => {
            if !leading.is_empty() {
                with_entries(
                    gpui_kit::component::native_menu::NativeMenu::new(),
                    &leading,
                )
                .show(position, window, cx);
            }
        }
    }
}

/// Where More's menu comes from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum MoreMenu {
    /// The sidebar's menu for the chat's row, with the header's entries.
    Sidebar,
    /// The sidebar's menu for the Hermes session, with the header's entries.
    Hermes,
    /// The header's own entries alone: the sidebar has no row to build from.
    Own,
}

/// More's menu for a chat that is a Hermes session or not, `listed` in the
/// sidebar or not.
fn more_menu_route(hermes_session: bool, listed: bool) -> MoreMenu {
    match (hermes_session, listed) {
        (_, false) => MoreMenu::Own,
        (true, true) => MoreMenu::Hermes,
        (false, true) => MoreMenu::Sidebar,
    }
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::Handoff;

    #[test]
    fn a_first_send_hands_over_in_about_two_hundred_ms() {
        let at = |ms: u64, reduce| Handoff::at(Duration::from_millis(ms), reduce);
        // At the press: the greeting fully there, the message not yet, 10 pt
        // below its place.
        let (greeting, shown, rise) = at(0, false);
        assert_eq!((greeting, shown), (1., 0.));
        assert!((8. ..=12.).contains(&rise), "{rise}");
        // The greeting is gone by 120 ms, while the message is still rising.
        let (greeting, shown, rise) = at(120, false);
        assert!(greeting < 0.01, "{greeting}");
        assert!(shown > 0.5 && shown < 1. && rise > 0., "{shown} {rise}");
        // All in place by 200 ms, and over then.
        let (_, shown, rise) = at(200, false);
        assert!(shown > 0.999 && rise < 0.01, "{shown} {rise}");
        assert!(!Handoff::done(Duration::from_millis(190)));
        assert!(Handoff::done(Duration::from_millis(200)));
        // Every frame in between moves on (no hold), the rise never back.
        let frames: Vec<_> = (0..=12).map(|k| at(k * 16, false)).collect();
        assert!(
            frames
                .windows(2)
                .all(|w| w[1].1 > w[0].1 && w[1].2 <= w[0].2)
        );
        // Reduce Motion: the fades, no travel.
        assert!((0..=12).all(|k| at(k * 16, true).2 == 0.));
        assert_eq!(at(60, true).1, at(60, false).1);
    }

    /// The composer's measured height reaches the transcript on the frame
    /// after it changes, with no other event: measuring it in prepaint
    /// asks for that frame (a notify there alone waits for some other
    /// redraw).
    mod composer_room {
        use std::rc::Rc;

        use conduit_components::theme::{ConduitTheme, DesignPrefs, install};
        use gpui_kit::prelude::*;
        use gpui_kit::{Entity, TestAppContext, div, point, px, size};

        use crate::l10n::L10n;
        use crate::stores::chat::{ChatStore, Subscribe};
        use crate::stores::rpc::fake::FakeDaemon;
        use crate::views::chat::rows::{RowHost, RowSink};
        use crate::views::chat::transcript::Transcript;

        struct Dock(Entity<Transcript>, f32);

        impl Render for Dock {
            fn render(
                &mut self,
                _: &mut gpui_kit::Window,
                cx: &mut gpui_kit::Context<Self>,
            ) -> impl IntoElement {
                div()
                    .relative()
                    .w(px(300.))
                    .h(px(self.1))
                    .child(super::super::composer_room_probe(&self.0, cx))
            }
        }

        #[gpui_kit::test]
        fn a_change_in_the_composers_height_asks_for_the_next_frame(cx: &mut TestAppContext) {
            cx.update(|cx| {
                gpui_kit::init(cx);
                install(
                    ConduitTheme::new("conduit", false, DesignPrefs::default(), gpui_kit::black()),
                    cx,
                );
                cx.set_global(L10n::new("en"));
                cx.set_global(conduit_components::Strings::default());
            });
            let daemon = FakeDaemon::new();
            let subscribe: Subscribe = Rc::new(|_, _| {});
            let rpc = daemon.rpc();
            let store = cx.new(|cx| ChatStore::new(rpc, subscribe, "c1".into(), cx));
            let host = RowHost {
                store: store.downgrade(),
                pane: RowSink::None,
                server_id: None,
                composer: None,
            };
            let transcript = cx.new(|cx| Transcript::new(store.clone(), host, cx));
            let cx = cx.add_empty_window();
            let draw = |height: f32, cx: &mut gpui_kit::VisualTestContext| {
                let dock = Dock(transcript.clone(), height);
                cx.draw(
                    point(px(0.), px(0.)),
                    size(px(300.), px(400.)),
                    move |_, cx| cx.new(|_| dock).into_any_element(),
                );
                cx.update(|window, cx| window.simulate_next_frame(cx))
            };
            let room = |cx: &mut gpui_kit::VisualTestContext| {
                transcript.read_with(cx, |t, _| t.composer_room().get())
            };

            assert!(draw(60., cx) > 0, "no frame asked for the first height");
            assert_eq!(room(cx), 60.);
            assert_eq!(draw(60., cx), 0, "a frame asked with nothing changed");
            // The composer grows a line.
            assert!(draw(80., cx) > 0, "no frame asked when it grew");
            assert_eq!(room(cx), 80.);
        }
    }

    mod pane {
        use conduit_protocol::methods;
        use gpui_kit::{AppContext as _, Entity, TestAppContext, VisualTestContext};

        use crate::stores::Stores;
        use crate::stores::accounts::tests::{account, list};
        use crate::stores::composer::Attachment;
        use crate::stores::layout::LayoutStore;
        use crate::stores::rpc::fake::FakeDaemon;
        use crate::views::approvals::ApprovalsView;
        use crate::views::chat_pane::ChatPane;

        fn bench(
            cx: &mut TestAppContext,
        ) -> (FakeDaemon, Stores, Entity<ChatPane>, &mut VisualTestContext) {
            let daemon = FakeDaemon::new();
            // The core's verdict for the bench's model: its files go to
            // Open WebUI.
            daemon.on::<methods::ComposerOptions>(|_| {
                Ok(serde_json::json!({"attachmentRoute": {"destination": "openWebUi"}}))
            });
            // Each chat's list answers with a model to name.
            daemon.returns::<methods::ModelsList>(conduit_protocol::ModelList {
                models: vec![conduit_protocol::ModelSummary {
                    id: "k".into(),
                    name: "Kestrel".into(),
                    description: None,
                    pinned: false,
                    capabilities: vec![],
                    connection: None,
                    logo: None,
                    agent: None,
                    device: None,
                }],
                selected_id: Some("k".into()),
                ..Default::default()
            });
            let scratch = crate::temp_dir_kept_for_test();
            let stores = cx.update(|cx| {
                crate::views::test_globals(cx);
                Stores::for_test(daemon.rpc(), &scratch, cx)
            });
            stores.accounts.update(cx, |a, cx| {
                a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
            });
            let layout = cx.new(|_| LayoutStore::load(scratch.join("window-state.json")));
            let s = stores.clone();
            let (pane, vcx) = cx.add_window_view(move |window, cx| {
                let approvals = cx.new(|cx| ApprovalsView::new(s.clone(), window, cx));
                ChatPane::new(s, layout, approvals, window, cx)
            });
            (daemon, stores, pane, vcx)
        }

        /// A new chat says only "Start Chatting" (the phone's empty chat),
        /// not a greeting by the account's name.
        #[gpui_kit::test]
        fn a_new_chat_says_start_chatting(cx: &mut TestAppContext) {
            let (_daemon, _stores, pane, vcx) = bench(cx);
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            assert!(vcx.debug_bounds("empty-chat").is_some(), "nothing drawn");
            let said = pane.read_with(vcx, |p, cx| p.greeting(cx));
            assert_eq!(said, "Start Chatting");
        }

        fn uploaded(name: &str) -> Attachment {
            Attachment::uploaded_for_test(1, name, &format!("file-{name}"))
        }

        /// `c1`'s answer finished while it was open: the list has its dot.
        fn answer_finished(daemon: &FakeDaemon, stores: &Stores, vcx: &mut VisualTestContext) {
            daemon.returns::<methods::ChatsList>(listed_c1(true));
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            vcx.run_until_parked();
        }

        /// The sidebar's list: one chat, `c1`, with or without its dot.
        fn listed_c1(unread: bool) -> conduit_protocol::ChatList {
            serde_json::from_value(serde_json::json!({
                "chats": [{
                    "id": "c1",
                    "title": "Seed order",
                    "updatedAtMs": 1_000,
                    "unread": unread,
                }],
            }))
            .unwrap()
        }

        fn attachment_names(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> Vec<String> {
            pane.read_with(vcx, |p, cx| {
                p.composer_store
                    .read(cx)
                    .attachments
                    .iter()
                    .map(|a| a.name.clone())
                    .collect()
            })
        }

        /// Clone Chat sends one request per press: a second press while the
        /// first is out sends nothing, and once it is answered (here, a
        /// refusal) the next press tries again.
        #[gpui_kit::test]
        fn clone_chat_sends_one_request_until_it_is_answered(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.on::<methods::ChatsGet>(|_| {
                Ok(serde_json::json!({"chat": {
                    "summary": {
                        "id": "shared:p1", "title": "Pond liner sizes",
                        "updatedAtMs": 1, "readOnly": true
                    },
                    "readOnly": true,
                    "sharedLink": {"url": "https://chat.example.com/s/p1", "canClone": true}
                }}))
            });
            daemon.on::<methods::ChatsCloneShared>(|_| {
                Err(conduit_daemon::RpcError::new(
                    conduit_protocol::ErrorCode::ServerError,
                ))
            });
            stores
                .navigation
                .update(vcx, |n, cx| n.open("shared:p1", cx));
            vcx.run_until_parked();
            let held = daemon.hold::<methods::ChatsCloneShared>();
            pane.update(vcx, |p, cx| {
                p.clone_shared(cx);
                p.clone_shared(cx);
            });
            vcx.run_until_parked();
            assert_eq!(daemon.calls::<methods::ChatsCloneShared>().len(), 1);
            held.release();
            vcx.run_until_parked();
            pane.update(vcx, |p, cx| p.clone_shared(cx));
            vcx.run_until_parked();
            assert_eq!(daemon.calls::<methods::ChatsCloneShared>().len(), 2);
        }

        /// A chat saved with a coding agent, opened while another model is
        /// selected, shows "This chat used …" with Switch above the message
        /// box, and Switch picks that agent for the chat, which then shows
        /// it. Until the chat's list answers, a follow-up from its
        /// transcript waits in the field.
        #[gpui_kit::test]
        fn a_chat_saved_with_an_agent_shows_switch(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            let agent = "agent:north:codex:gpt-test";
            daemon.on::<methods::ModelsList>(move |_| {
                Ok(serde_json::json!({
                    "models": [{"id": "k", "name": "Kestrel", "pinned": false, "capabilities": []}],
                    "selectedId": "k",
                    "agentNames": {agent: "Codex · gpt-test"},
                    "chatAgent": agent
                }))
            });
            daemon.on::<methods::ModelsSelect>(move |_| {
                Ok(serde_json::json!({
                    "models": [{"id": "k", "name": "Kestrel", "pinned": false, "capabilities": []}],
                    "agents": [{"id": agent, "name": "Codex · gpt-test", "pinned": false, "capabilities": []}],
                    "selectedId": agent
                }))
            });
            let listing = daemon.hold::<methods::ModelsList>();
            stores.navigation.update(vcx, |n, cx| n.open("c-agent", cx));
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("And the tests?".into(), vec![], window, cx)
            });
            vcx.run_until_parked();
            assert!(daemon.calls::<methods::TurnsSend>().is_empty());
            pane.read_with(vcx, |p, cx| {
                assert_eq!(p.composer.read(cx).text(cx), "And the tests?")
            });
            listing.release();
            vcx.run_until_parked();
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            let switch = vcx
                .debug_bounds("chat-agent-switch")
                .expect("Switch is offered for the chat's agent");
            assert!(daemon.calls::<methods::ModelsSelect>().is_empty());
            vcx.simulate_click(switch.center(), gpui_kit::Modifiers::none());
            vcx.run_until_parked();
            let picks = daemon.calls::<methods::ModelsSelect>();
            assert_eq!(picks.len(), 1);
            assert_eq!(picks[0]["id"], agent);
            assert_eq!(picks[0]["chatId"], "c-agent");
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            assert!(vcx.debug_bounds("chat-agent-switch").is_none());
            pane.read_with(vcx, |p, cx| {
                let c = p.composer_store.read(cx);
                assert_eq!(c.selected_model().map(|m| m.id.as_str()), Some(agent));
            });
        }

        /// The chat's model list fails on a new daemon session: the window
        /// says so, and Send asks for the list again, keeping its words.
        #[gpui_kit::test]
        fn a_failed_model_list_says_so_and_send_asks_again(cx: &mut TestAppContext) {
            use crate::l10n::ActiveL10n as _;
            let (daemon, stores, pane, vcx) = bench(cx);
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            daemon.once::<methods::ModelsList>(Err(conduit_daemon::protocol::error(
                "rpc.daemonUnavailable",
                "busy",
            )));
            pane.update(vcx, |p, cx| {
                p.composer_store.update(cx, |c, cx| c.reconnected(cx))
            });
            vcx.run_until_parked();
            let failed = vcx.update(|_, cx| cx.l10n().desktop_model_not_selected());
            let toasts: Vec<String> = stores.toasts.read_with(vcx, |t, _| {
                t.toasts.iter().map(|t| t.message.clone()).collect()
            });
            assert!(toasts.contains(&failed), "{toasts:?}");
            let asked = daemon.calls::<methods::ModelsList>().len();
            // A click on Send, dimmed with no list: the list is asked for
            // again, and nothing is sent.
            let retry = daemon.hold::<methods::ModelsList>();
            pane.update_in(vcx, |p, window, cx| {
                p.composer
                    .update(cx, |c, cx| c.set_text("Plan the trip", window, cx))
            });
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            let send = vcx.debug_bounds("composer-send").expect("Send is shown");
            vcx.simulate_click(send.center(), gpui_kit::Modifiers::none());
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::ModelsList>().len(),
                asked + 1,
                "a click on Send asked for no list"
            );
            // Send again while that read is out: it is waited for.
            pane.update_in(vcx, |p, window, cx| {
                p.composer.update(cx, |c, cx| c.submit(window, cx))
            });
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::ModelsList>().len(),
                asked + 1,
                "Send started another list read"
            );
            retry.release();
            vcx.run_until_parked();
            assert!(daemon.calls::<methods::TurnsSend>().is_empty());
            pane.read_with(vcx, |p, cx| {
                assert_eq!(p.composer.read(cx).text(cx), "Plan the trip");
                assert!(p.composer_store.read(cx).can_name_model());
            });
        }

        /// A handoff with a suggested model, taken while chat A is open: the
        /// model is picked for the new chat (New Chat, no chat id) once the
        /// composer is on it, never for chat A, and the new chat shows it.
        #[gpui_kit::test]
        fn a_handoffs_model_is_picked_for_the_new_chat_not_the_open_one(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            let summary = |id: &str| serde_json::json!({"id": id, "name": id, "pinned": false, "capabilities": []});
            daemon.on::<methods::ModelsSelect>(move |q| {
                Ok(serde_json::json!({
                    "models": [summary("k"), summary("suggested")],
                    "selectedId": q["id"],
                    "revision": 1,
                }))
            });
            daemon.on::<methods::ModelsList>(move |_| {
                Ok(serde_json::json!({
                    "models": [summary("k"), summary("suggested")],
                    "selectedId": "k",
                }))
            });
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                p.open_handoff(
                    Some("suggested".into()),
                    Some("Carry on from here".into()),
                    window,
                    cx,
                )
            });
            vcx.run_until_parked();
            let picks = daemon.calls::<methods::ModelsSelect>();
            assert_eq!(picks.len(), 1, "{picks:?}");
            assert_eq!(picks[0]["id"], "suggested");
            assert!(
                picks[0].get("chatId").is_none_or(|c| c.is_null()),
                "the handoff's model was picked for chat A: {picks:?}"
            );
            pane.read_with(vcx, |p, cx| {
                let c = p.composer_store.read(cx);
                assert_eq!(c.selected_model().map(|m| m.id.as_str()), Some("suggested"));
            });
        }

        /// A link handled right after a new chat's in the same batch
        /// (`conduit://clipboard`, then `conduit://chat/<id>`) keeps its own
        /// draft: what the new chat brought is written only while that new
        /// chat is still the one selected.
        #[gpui_kit::test]
        fn a_new_chats_words_never_land_in_a_chat_opened_after_it(cx: &mut TestAppContext) {
            use crate::views::chat_pane::NewChatContent;
            let (_daemon, stores, pane, vcx) = bench(cx);
            let content = || NewChatContent {
                text: Some("Copied packing list".into()),
                fresh: true,
                ..NewChatContent::default()
            };
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            let ticket = pane.read_with(vcx, |p, cx| p.new_chat_ticket(cx));
            stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
            vcx.run_until_parked();
            let wrote = pane.update_in(vcx, |p, window, cx| {
                p.compose_new_chat(&ticket, content(), window, cx)
            });
            vcx.run_until_parked();
            assert!(!wrote, "written into the chat opened after it");
            assert_eq!(
                pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx)),
                ""
            );

            // Still on the new chat it opened: written.
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();
            let ticket = pane.read_with(vcx, |p, cx| p.new_chat_ticket(cx));
            let wrote = pane.update_in(vcx, |p, window, cx| {
                p.compose_new_chat(&ticket, content(), window, cx)
            });
            vcx.run_until_parked();
            assert!(wrote);
            assert_eq!(
                pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx)),
                "Copied packing list"
            );
        }

        /// Open With's files, looked at off the UI thread, go only to the
        /// draft their request opened, by the ticket it took as it opened
        /// that draft (started over first when `fresh`).
        fn open_with_request(
            stores: &Stores,
            pane: &Entity<ChatPane>,
            fresh: bool,
            vcx: &mut VisualTestContext,
        ) -> crate::views::chat_pane::NewChatTicket {
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            let ticket = pane.update(vcx, |p, cx| p.take_new_chat_ticket(fresh, None, cx));
            vcx.run_until_parked();
            ticket
        }

        /// A file in a folder of the test's own, kept until the test ends.
        fn late_files(name: &str) -> crate::views::chat_pane::NewChatContent {
            let file = crate::temp_dir_kept_for_test().join(name);
            let _ = std::fs::write(&file, b"Packing list");
            crate::views::chat_pane::NewChatContent {
                paths: vec![(file, 12)],
                ..crate::views::chat_pane::NewChatContent::default()
            }
        }

        fn has_files(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> bool {
            // Any state: the test's uploads never finish.
            pane.read_with(vcx, |p, cx| {
                !p.composer_store.read(cx).attachments.is_empty()
            })
        }

        /// A fresh request (Send Image) over a new chat's unsent words: Send
        /// waits for the request's content, the words still shown, and the
        /// content then replaces them.
        #[gpui_kit::test]
        fn send_waits_for_a_fresh_requests_content(cx: &mut TestAppContext) {
            use crate::views::chat_pane::NewChatContent;
            let (_daemon, stores, pane, vcx) = bench(cx);
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                p.composer
                    .update(cx, |c, cx| c.set_text("Unsent words", window, cx))
            });
            vcx.run_until_parked();
            // Online (the bench has no connection).
            let sends = |vcx: &mut VisualTestContext| {
                pane.update_in(vcx, |p, _, cx| {
                    p.composer.update(cx, |c, _| c.offline = false);
                    p.composer.read(cx).can_send(cx)
                })
            };
            let text = |vcx: &mut VisualTestContext| {
                pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx))
            };
            assert!(sends(vcx), "the draft's words could be sent");
            let ticket = open_with_request(&stores, &pane, true, vcx);
            assert!(!sends(vcx), "Send went out before the request's content");
            assert_eq!(
                text(vcx),
                "Unsent words",
                "the words went before the content landed"
            );
            let shared = NewChatContent {
                text: Some("Shared note".into()),
                fresh: true,
                ..NewChatContent::default()
            };
            assert!(pane.update_in(vcx, |p, window, cx| {
                p.compose_new_chat(&ticket, shared, window, cx)
            }));
            vcx.run_until_parked();
            assert_eq!(text(vcx), "Shared note");
            assert!(sends(vcx), "Send still waits once the content landed");
        }

        /// A fresh request (Share, with files) waits for its file check; a
        /// request after it, in the same composition, lands first: a plain
        /// new-chat link (`conduit://new?q=`), or a fresh page read under
        /// another account (dropped). Neither ends the wait: Send still
        /// waits for the shared content, and comes back once that lands.
        #[gpui_kit::test]
        fn only_the_fresh_request_ends_its_wait(cx: &mut TestAppContext) {
            use crate::shell::deep_link::ReadUnder;
            use crate::views::chat_pane::NewChatContent;
            let another_account = Some(ReadUnder(Some("b".into())));
            for (fresh, owner, lands) in [(false, None, true), (true, another_account, false)] {
                let (_daemon, stores, pane, vcx) = bench(cx);
                // Online (the bench has no connection).
                let sends = |vcx: &mut VisualTestContext| {
                    pane.update_in(vcx, |p, _, cx| {
                        p.composer.update(cx, |c, _| c.offline = false);
                        p.composer.read(cx).can_send(cx)
                    })
                };
                // Unsent words: something Send could send but for the wait.
                pane.update_in(vcx, |p, window, cx| {
                    p.composer
                        .update(cx, |c, cx| c.set_text("Unsent words", window, cx))
                });
                let shared = open_with_request(&stores, &pane, true, vcx);
                stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
                let later = pane.update(vcx, |p, cx| {
                    p.take_new_chat_ticket(fresh, owner.as_ref(), cx)
                });
                let content = NewChatContent {
                    text: Some("Later".into()),
                    fresh,
                    owner,
                    ..NewChatContent::default()
                };
                let landed = pane.update_in(vcx, |p, window, cx| {
                    p.compose_new_chat(&later, content, window, cx)
                });
                assert_eq!(landed, lands);
                vcx.run_until_parked();
                assert!(
                    !sends(vcx),
                    "Send came back before the shared content (fresh: {fresh})"
                );
                let note = NewChatContent {
                    text: Some("Shared note".into()),
                    fresh: true,
                    ..NewChatContent::default()
                };
                assert!(pane.update_in(vcx, |p, window, cx| {
                    p.compose_new_chat(&shared, note, window, cx)
                }));
                vcx.run_until_parked();
                assert!(
                    sends(vcx),
                    "Send still waits once the shared content landed"
                );
            }
        }

        /// Save as Note reads the answer's words first: another account in
        /// charge by the time they are read gets no note of them.
        #[gpui_kit::test]
        fn a_note_of_an_answer_is_saved_for_the_account_that_asked_only(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            stores.accounts.update(vcx, |a, cx| {
                a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
            });
            vcx.run_until_parked();
            let ask = |vcx: &mut VisualTestContext| {
                let (words, read) = futures::channel::oneshot::channel::<Option<String>>();
                let read = vcx
                    .executor()
                    .spawn(async move { read.await.ok().flatten() });
                pane.update(vcx, |p, cx| {
                    p.save_stored_answer_as_note(read, "As shown".into(), cx)
                });
                words
            };
            // Still Avery when the words are read: the note is saved.
            let words = ask(vcx);
            words.send(Some("Stored words".into())).unwrap();
            vcx.run_until_parked();
            assert_eq!(daemon.calls::<methods::NotesSave>().len(), 1);
            // Blair is in charge by the time they are read: no note.
            let words = ask(vcx);
            stores.accounts.update(vcx, |a, cx| {
                a.adopt(list(vec![account("b", "Blair", true, true)]), cx)
            });
            vcx.run_until_parked();
            words.send(Some("Stored words".into())).unwrap();
            vcx.run_until_parked();
            assert_eq!(daemon.calls::<methods::NotesSave>().len(), 1);
        }

        /// Another account takes over while the files are looked at: its
        /// composer gets nothing, whoever the request named.
        #[gpui_kit::test]
        fn late_files_never_reach_another_accounts_composer(cx: &mut TestAppContext) {
            let (_daemon, stores, pane, vcx) = bench(cx);
            let ticket = open_with_request(&stores, &pane, false, vcx);
            stores.accounts.update(vcx, |a, cx| {
                a.adopt(list(vec![account("b", "Blair", true, true)]), cx)
            });
            vcx.run_until_parked();
            let wrote = pane.update_in(vcx, |p, window, cx| {
                p.compose_new_chat(&ticket, late_files("Packing list.txt"), window, cx)
            });
            vcx.run_until_parked();
            assert!(!wrote, "a's files went to b's composer");
            assert!(!has_files(&pane, vcx));
        }

        /// A second request starts the new chat fresh (Share) while the first
        /// request's files are looked at: the fresh draft gets none of them.
        /// A draft that is still the request's own gets its files.
        #[gpui_kit::test]
        fn late_files_go_only_to_their_own_draft(cx: &mut TestAppContext) {
            use crate::views::chat_pane::NewChatContent;
            let (_daemon, stores, pane, vcx) = bench(cx);
            let first = open_with_request(&stores, &pane, false, vcx);
            let second = open_with_request(&stores, &pane, true, vcx);
            let shared = NewChatContent {
                text: Some("Shared note".into()),
                fresh: true,
                ..NewChatContent::default()
            };
            assert!(pane.update_in(vcx, |p, window, cx| {
                p.compose_new_chat(&second, shared, window, cx)
            }));
            vcx.run_until_parked();
            let wrote = pane.update_in(vcx, |p, window, cx| {
                p.compose_new_chat(&first, late_files("Packing list.txt"), window, cx)
            });
            vcx.run_until_parked();
            assert!(!wrote, "the first request's files reached the fresh draft");
            assert!(!has_files(&pane, vcx));
            assert_eq!(
                pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx)),
                "Shared note"
            );
            let own = open_with_request(&stores, &pane, false, vcx);
            assert!(pane.update_in(vcx, |p, window, cx| {
                p.compose_new_chat(&own, late_files("Packing list.txt"), window, cx)
            }));
            vcx.run_until_parked();
            assert!(has_files(&pane, vcx), "its own draft gets its files");
        }

        /// Back and Forward return to the new chat while its files are looked
        /// at: the draft shown again is read anew, and the files are not
        /// revived into it.
        #[gpui_kit::test]
        fn late_files_are_not_revived_by_back_and_forward(cx: &mut TestAppContext) {
            let (_daemon, stores, pane, vcx) = bench(cx);
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            let ticket = open_with_request(&stores, &pane, false, vcx);
            stores
                .navigation
                .update(vcx, |n, cx| n.go_back(|_| true, cx));
            vcx.run_until_parked();
            stores
                .navigation
                .update(vcx, |n, cx| n.go_forward(|_| true, cx));
            vcx.run_until_parked();
            let wrote = pane.update_in(vcx, |p, window, cx| {
                p.compose_new_chat(&ticket, late_files("Packing list.txt"), window, cx)
            });
            vcx.run_until_parked();
            assert!(!wrote, "the files came back after Back and Forward");
            assert!(!has_files(&pane, vcx));
        }

        /// Send Link's page, read under one account, is never written into
        /// a new chat once another account is in charge.
        #[gpui_kit::test]
        fn a_page_read_under_one_account_never_reaches_anothers_new_chat(cx: &mut TestAppContext) {
            use crate::views::chat_pane::NewChatContent;
            let (_daemon, stores, pane, vcx) = bench(cx);
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();
            let ticket = pane.read_with(vcx, |p, cx| p.new_chat_ticket(cx));
            let page = |owner: &str| NewChatContent {
                text: Some("Summarize this page".into()),
                fresh: true,
                owner: Some(crate::shell::deep_link::ReadUnder(Some(owner.into()))),
                ..NewChatContent::default()
            };
            let wrote = pane.update_in(vcx, |p, window, cx| {
                p.compose_new_chat(&ticket, page("b"), window, cx)
            });
            assert!(!wrote, "account b's page written while a is in charge");
            assert_eq!(
                pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx)),
                ""
            );
            let wrote = pane.update_in(vcx, |p, window, cx| {
                p.compose_new_chat(&ticket, page("a"), window, cx)
            });
            assert!(wrote);
            assert_eq!(
                pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx)),
                "Summarize this page"
            );
        }

        /// "No account" is a scope too (Direct only, Hermes only): a page
        /// read with no account opens there, and never lands once an
        /// account has signed in.
        #[gpui_kit::test]
        fn a_page_read_with_no_account_lands_only_while_there_is_none(cx: &mut TestAppContext) {
            use crate::shell::deep_link::ReadUnder;
            use crate::views::chat_pane::NewChatContent;
            let (_daemon, stores, pane, vcx) = bench(cx);
            let page = || NewChatContent {
                text: Some("Summarize this page".into()),
                fresh: true,
                owner: Some(ReadUnder(None)),
                ..NewChatContent::default()
            };
            let ticket = |vcx: &mut VisualTestContext| {
                stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
                vcx.run_until_parked();
                pane.read_with(vcx, |p, cx| p.new_chat_ticket(cx))
            };
            // An account is in charge: a page read with none is refused.
            let t = ticket(vcx);
            let wrote = pane.update_in(vcx, |p, window, cx| {
                p.compose_new_chat(&t, page(), window, cx)
            });
            assert!(
                !wrote,
                "a page read with no account landed under an account"
            );
            // No account now: it opens.
            stores
                .accounts
                .update(vcx, |a, cx| a.adopt(list(vec![]), cx));
            vcx.run_until_parked();
            assert_eq!(stores.accounts.read_with(vcx, |a, _| a.scope_key()), None);
            let t = ticket(vcx);
            let wrote = pane.update_in(vcx, |p, window, cx| {
                p.compose_new_chat(&t, page(), window, cx)
            });
            assert!(wrote, "a page read with no account was refused with none");
            assert_eq!(
                pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx)),
                "Summarize this page"
            );
        }

        /// A Continuity Camera photo carries the ticket its + menu took:
        /// it is attached only while that composer, that composition and
        /// that account scope are still the ones shown. A later menu (another
        /// account's) never stands in for it, and replacing the composition
        /// (Send Text) drops it; otherwise it attaches.
        #[cfg(target_os = "macos")]
        #[gpui_kit::test]
        fn a_continuity_photo_lands_only_in_the_composition_that_asked(cx: &mut TestAppContext) {
            let (_daemon, stores, pane, vcx) = bench(cx);
            let temp = crate::temp_dir_for_test();
            let dir = temp.path().to_path_buf();
            let _ = std::fs::create_dir_all(&dir);
            let photo = dir.join("Photo.jpeg");
            let _ = std::fs::write(&photo, [0xFF, 0xD8, 0xFF, 0xD9]);
            let attach = |ticket, vcx: &mut VisualTestContext| {
                pane.update_in(vcx, |p, window, cx| {
                    p.attach_import(&ticket, &photo, "Photo.jpeg", window, cx)
                })
            };
            let toasts = |vcx: &mut VisualTestContext| -> usize {
                stores.toasts.read_with(vcx, |t, _| t.toasts.len())
            };
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();

            // (1) Asked in account a's chat; account b's + menu opens before
            // the photo lands: it is judged by its own ticket, not b's.
            let asked_in_a = pane.read_with(vcx, |p, cx| p.import_target(cx));
            stores.accounts.update(vcx, |a, cx| {
                a.adopt(
                    list(vec![
                        account("a", "Avery", false, true),
                        account("b", "Blake", true, true),
                    ]),
                    cx,
                )
            });
            vcx.run_until_parked();
            let _menu_in_b = pane.read_with(vcx, |p, cx| p.import_target(cx));
            assert!(
                !attach(asked_in_a, vcx),
                "account a's photo landed in b's composer"
            );
            assert!(attachment_names(&pane, vcx).is_empty());
            assert_eq!(toasts(vcx), 1);
            stores.toasts.update(vcx, |t, _| t.toasts.clear());

            // (2) Asked, then Send Text replaces the composition (same draft
            // slot): dropped.
            let asked = pane.read_with(vcx, |p, cx| p.import_target(cx));
            pane.update_in(vcx, |p, window, cx| {
                let ticket = p.composer_store.update(cx, |s, cx| s.await_content(cx));
                p.composer.update(cx, |c, cx| {
                    c.start_fresh("Shared from Shortcuts", window, cx)
                });
                p.composer_store
                    .update(cx, |s, cx| s.stop_awaiting(ticket, cx));
            });
            assert!(!attach(asked, vcx), "a replaced composition took the photo");
            assert!(attachment_names(&pane, vcx).is_empty());
            assert_eq!(toasts(vcx), 1);

            // Asked in this composition: attached.
            let asked = pane.read_with(vcx, |p, cx| p.import_target(cx));
            assert!(attach(asked, vcx));
            vcx.run_until_parked();
            assert_eq!(attachment_names(&pane, vcx), vec!["Photo.jpeg".to_string()]);
        }

        /// The widget's and Shortcuts' calls start in the new chat as it
        /// shows: temporary when Temporary by Default makes it so, in its
        /// folder, as the composer's call button would start them.
        #[gpui_kit::test]
        fn a_call_from_outside_keeps_the_new_chats_temporary_and_folder(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            // Each start is answered as refused at once (idle), so the next
            // one is not taken for a call already on.
            let starting = || -> conduit_protocol::CallState {
                serde_json::from_value(serde_json::json!({"phase": "idle", "call": 0})).unwrap()
            };
            pane.update(vcx, |p, cx| {
                p.composer_store
                    .update(cx, |c, _| c.prefs.temporary_by_default = true)
            });
            // A chat was open: the link's New Chat replaces it.
            stores.navigation.update(vcx, |n, cx| n.open("c0", cx));
            vcx.run_until_parked();
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();
            assert!(pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary));
            daemon.returns::<methods::CallsStart>(starting());
            pane.update(vcx, |p, cx| p.call_in_new_chat(cx));
            vcx.run_until_parked();
            let started = daemon.calls::<methods::CallsStart>();
            assert_eq!(started.len(), 1);
            assert_eq!(
                started[0]["temporary"], true,
                "the call saved a chat the composer showed as temporary"
            );

            // A folder's new chat, not temporary: the call starts in it.
            pane.update(vcx, |p, cx| {
                p.composer_store
                    .update(cx, |c, _| c.prefs.temporary_by_default = false)
            });
            stores
                .navigation
                .update(vcx, |n, cx| n.new_chat_in_folder("f1".into(), cx));
            vcx.run_until_parked();
            daemon.returns::<methods::CallsStart>(starting());
            pane.update(vcx, |p, cx| p.call_in_new_chat(cx));
            vcx.run_until_parked();
            let started = daemon.calls::<methods::CallsStart>();
            assert_eq!(started.len(), 2);
            assert_eq!(started[1]["temporary"], false);
            assert_eq!(started[1]["folderId"], "f1", "the call left its folder");

            // Another chat opened before the call could start (a later link
            // in the same batch): no call starts, and none in that chat.
            stores.navigation.update(vcx, |n, cx| n.open("c9", cx));
            vcx.run_until_parked();
            pane.update(vcx, |p, cx| p.call_in_new_chat(cx));
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::CallsStart>().len(),
                2,
                "a call meant for a new chat started in another one"
            );
        }

        /// Offline, Chat › Start Voice Call and ⌥⌘V start no call, as the
        /// composer's call button (disabled offline) starts none.
        #[gpui_kit::test]
        fn no_call_starts_while_offline(cx: &mut TestAppContext) {
            let (daemon, _stores, pane, vcx) = bench(cx);
            pane.update(vcx, |p, cx| {
                p.composer.update(cx, |c, _| {
                    c.call_ready = true;
                    c.offline = true;
                })
            });
            pane.update(vcx, |p, cx| p.toggle_call(cx));
            vcx.run_until_parked();
            assert!(
                daemon.calls::<methods::CallsStart>().is_empty(),
                "a call started while offline"
            );
        }

        /// Chat › Read Aloud reads only a chat the window shows: with Notes
        /// shown over it, the chat kept loaded behind is not read.
        #[gpui_kit::test]
        fn read_aloud_needs_the_chat_on_screen(cx: &mut TestAppContext) {
            let (_daemon, stores, pane, vcx) = bench(cx);
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            assert!(
                pane.read_with(vcx, |p, cx| p.can_read_aloud(cx)),
                "the shown chat is not read"
            );
            stores.navigation.update(vcx, |n, cx| {
                n.open_item(crate::stores::navigation::AreaItem::Note("n1".into()), cx)
            });
            vcx.run_until_parked();
            assert!(
                !pane.read_with(vcx, |p, cx| p.can_read_aloud(cx)),
                "a chat behind Notes is read aloud"
            );
        }

        /// Compact acts only on a chat the window shows: with Notes shown
        /// over it, the chat kept loaded behind is not offered.
        #[gpui_kit::test]
        fn compact_needs_the_chat_on_screen(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.on::<methods::ChatsGet>(|_| {
                Ok(serde_json::json!({"chat": {
                    "summary": {"id": "c1", "title": "Kiln notes",
                        "updatedAtMs": 1, "pinned": false, "archived": false,
                        "tags": [], "shared": false, "readOnly": false},
                    "messages": [],
                    "readOnly": false,
                    "abilities": {"compact": true},
                }}))
            });
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            assert!(
                pane.read_with(vcx, |p, cx| p.can_compact(cx)),
                "the shown chat is not offered Compact"
            );
            stores.navigation.update(vcx, |n, cx| {
                n.open_item(crate::stores::navigation::AreaItem::Note("n1".into()), cx)
            });
            vcx.run_until_parked();
            assert!(
                !pane.read_with(vcx, |p, cx| p.can_compact(cx)),
                "a chat behind Notes is offered Compact"
            );
        }

        /// New Chat forgets that the last chat offered Context & Usage, so
        /// the next Hermes chat puts it back in the Chat menu.
        #[gpui_kit::test]
        fn new_chat_forgets_the_last_chats_context_item(cx: &mut TestAppContext) {
            let (_daemon, stores, pane, vcx) = bench(cx);
            pane.update(vcx, |p, _| p.context_offered.set(true));
            stores.navigation.update(vcx, |n, cx| n.new_chat(true, cx));
            vcx.run_until_parked();
            assert!(
                !pane.read_with(vcx, |p, _| p.context_offered.get()),
                "a new chat still counts the last chat's Context & Usage as offered"
            );
        }

        /// Starting a new chat reads the chat it leaves, as opening another
        /// chat does: an answer that finished while it was open leaves it
        /// without a dot.
        #[gpui_kit::test]
        fn a_new_chat_reads_the_chat_it_leaves(cx: &mut TestAppContext) {
            let (daemon, stores, _pane, vcx) = bench(cx);
            daemon.returns::<methods::ChatsList>(listed_c1(false));
            daemon.returns::<methods::ChatsMarkUnread>(listed_c1(false));
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            // Its answer finished while it was open: the list has it unread,
            // and the pane, showing it, draws no dot.
            daemon.returns::<methods::ChatsList>(listed_c1(true));
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            vcx.run_until_parked();
            assert!(daemon.calls::<methods::ChatsMarkUnread>().is_empty());

            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::ChatsMarkUnread>(),
                vec![serde_json::json!({"chatId": "c1", "unread": false, "explicit": false})],
                "the chat left for a new one was not read"
            );
        }

        /// A chat left for another area's item is read as it is left. Kept
        /// loaded behind that item, it is not on screen: an answer that
        /// finishes meanwhile keeps its dot when a new chat starts from
        /// there.
        #[gpui_kit::test]
        fn a_chat_behind_another_area_is_read_only_as_it_is_left(cx: &mut TestAppContext) {
            let (daemon, stores, _pane, vcx) = bench(cx);
            daemon.returns::<methods::ChatsList>(listed_c1(false));
            daemon.returns::<methods::ChatsMarkUnread>(listed_c1(false));
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            answer_finished(&daemon, &stores, vcx);

            stores.navigation.update(vcx, |n, cx| {
                n.open_item(crate::stores::navigation::AreaItem::Note("n1".into()), cx)
            });
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::ChatsMarkUnread>(),
                vec![serde_json::json!({"chatId": "c1", "unread": false, "explicit": false})],
                "the chat left for a note was not read"
            );

            // Its next answer finishes while the note is shown.
            daemon.returns::<methods::ChatsList>(listed_c1(true));
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            vcx.run_until_parked();
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::ChatsMarkUnread>().len(),
                1,
                "an answer that finished behind the note was read"
            );
        }

        /// Closing the main window, or hiding it to the menu bar, reads the
        /// chat it shows. Hidden, it reads nothing more: an answer that
        /// finishes meanwhile keeps its dot until the window is back and the
        /// chat is left again.
        #[gpui_kit::test]
        fn closing_the_window_reads_the_chat_it_shows(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::ChatsList>(listed_c1(false));
            daemon.returns::<methods::ChatsMarkUnread>(listed_c1(false));
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            answer_finished(&daemon, &stores, vcx);

            pane.update(vcx, |p, cx| p.window_closing(cx));
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::ChatsMarkUnread>(),
                vec![serde_json::json!({"chatId": "c1", "unread": false, "explicit": false})],
                "closing the window did not read its chat"
            );
            answer_finished(&daemon, &stores, vcx);
            assert!(
                pane.update(vcx, |p, cx| p.leave_on_quit(cx)).is_none(),
                "quitting with the window hidden read its chat"
            );

            pane.update(vcx, |p, cx| p.window_shown(cx));
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::ChatsMarkUnread>().len(),
                2,
                "the chat shown again was not read as it was left"
            );
        }

        /// Quitting reads the chat on screen, by a read the quit waits for
        /// before it stops the daemon.
        #[gpui_kit::test]
        fn quitting_reads_the_chat_on_screen(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::ChatsList>(listed_c1(false));
            daemon.returns::<methods::ChatsMarkUnread>(listed_c1(false));
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            answer_finished(&daemon, &stores, vcx);

            let (id, read) = pane
                .update(vcx, |p, cx| p.leave_on_quit(cx))
                .expect("quitting did not read the chat on screen");
            assert_eq!(id, "c1");
            assert!(vcx.foreground_executor().block_test(read).is_ok());
            assert_eq!(
                daemon.calls::<methods::ChatsMarkUnread>(),
                vec![serde_json::json!({"chatId": "c1", "unread": false, "explicit": false})]
            );
        }

        /// A first send whose chat opens after the window was closed to the
        /// menu bar: the chat is not on screen, so quitting reads its
        /// answer only once the window is back.
        #[gpui_kit::test]
        fn a_chat_opened_while_the_window_is_hidden_is_not_on_screen(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::ChatsList>(listed_c1(false));
            daemon.returns::<methods::ChatsMarkUnread>(listed_c1(false));
            daemon.returns::<methods::TurnsSend>(
                serde_json::from_value(serde_json::json!({
                    "chatId": "c1", "userMessageId": "m1", "assistantMessageId": "a1"
                }))
                .unwrap(),
            );
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            pane.update(vcx, |p, cx| {
                p.composer_store.update(cx, |c, cx| c.refresh_models(cx))
            });
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();

            let held = daemon.hold::<methods::TurnsSend>();
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("Seed order for the spring".into(), vec![], window, cx)
            });
            pane.update(vcx, |p, cx| p.window_closing(cx));
            drop(held);
            vcx.run_until_parked();
            assert!(
                pane.update(vcx, |p, cx| p.leave_on_quit(cx)).is_none(),
                "quitting read a chat that opened while the window was hidden"
            );

            pane.update(vcx, |p, cx| p.window_shown(cx));
            assert!(
                pane.update(vcx, |p, cx| p.leave_on_quit(cx)).is_some(),
                "quitting did not read the chat once the window was back"
            );
        }

        /// A chat made offline whose id is remapped once the daemon is back,
        /// while the window is closed to the menu bar, is not on screen:
        /// quitting reads nothing.
        #[gpui_kit::test]
        fn a_chat_remapped_while_the_window_is_hidden_is_not_on_screen(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::ChatsList>(listed_c1(true));
            daemon.returns::<methods::ChatsMarkUnread>(listed_c1(true));
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            stores.navigation.update(vcx, |n, cx| n.open("local:x", cx));
            vcx.run_until_parked();

            pane.update(vcx, |p, cx| p.window_closing(cx));
            vcx.update(|_, cx| {
                stores
                    .navigation
                    .update(cx, |n, cx| n.on_remap("local:x", "c1", cx));
                stores
                    .router
                    .update(cx, |r, cx| r.on_remap("local:x".into(), "c1".into(), cx));
            });
            vcx.run_until_parked();
            assert!(
                pane.update(vcx, |p, cx| p.leave_on_quit(cx)).is_none(),
                "quitting read a chat remapped while the window was hidden"
            );
        }

        /// A chat made offline and left for a note, whose id is remapped
        /// meanwhile, is shown again once it is picked: read as an opened
        /// chat is.
        #[gpui_kit::test]
        fn a_chat_remapped_behind_another_area_is_shown_again(cx: &mut TestAppContext) {
            let (daemon, stores, _pane, vcx) = bench(cx);
            daemon.returns::<methods::ChatsList>(listed_c1(true));
            daemon.returns::<methods::ChatsMarkUnread>(listed_c1(false));
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            stores.navigation.update(vcx, |n, cx| n.open("local:x", cx));
            vcx.run_until_parked();
            stores.navigation.update(vcx, |n, cx| {
                n.open_item(crate::stores::navigation::AreaItem::Note("n1".into()), cx)
            });
            vcx.run_until_parked();

            vcx.update(|_, cx| {
                stores
                    .navigation
                    .update(cx, |n, cx| n.on_remap("local:x", "c1", cx));
                stores
                    .router
                    .update(cx, |r, cx| r.on_remap("local:x".into(), "c1".into(), cx));
            });
            vcx.run_until_parked();
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::ChatsMarkUnread>(),
                vec![serde_json::json!({"chatId": "c1", "unread": false, "explicit": false})],
                "the chat picked again was not read"
            );
        }

        /// Another account: the chat shown goes with the account it belongs
        /// to, and nothing of it is read in the new one (the window resets
        /// to a new chat and its list, as `chat_list::wire` does).
        #[gpui_kit::test]
        fn another_account_reads_nothing_of_the_last_ones_chat(cx: &mut TestAppContext) {
            let (daemon, stores, _pane, vcx) = bench(cx);
            daemon.returns::<methods::ChatsList>(listed_c1(false));
            daemon.returns::<methods::ChatsMarkUnread>(listed_c1(false));
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            answer_finished(&daemon, &stores, vcx);

            vcx.update(|_, cx| {
                stores.navigation.update(cx, |n, cx| n.reset(cx));
                stores.chat_list.update(cx, |c, cx| c.reset(cx));
                stores.accounts.update(cx, |a, cx| {
                    a.adopt(
                        list(vec![
                            account("a", "Avery", false, true),
                            account("b", "Blake", true, true),
                        ]),
                        cx,
                    )
                });
            });
            vcx.run_until_parked();
            assert!(
                daemon.calls::<methods::ChatsMarkUnread>().is_empty(),
                "the last account's chat was read in the new one"
            );
        }

        /// The daemon hears which chat the main window shows on screen, each
        /// time that changes, so the core reads what changes in it
        /// meanwhile: none for a new chat, another area's item, a hidden or
        /// minimized window, or another account.
        #[gpui_kit::test]
        fn the_daemon_hears_which_chat_is_on_screen(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::ChatsList>(listed_c1(false));
            daemon.returns::<methods::ChatsMarkUnread>(listed_c1(false));
            daemon.returns::<methods::ChatsSetShown>(conduit_protocol::OkResult { ok: true });
            let shows_c1 = serde_json::json!({"view": "main", "chatId": "c1"});
            let shows_none = serde_json::json!({"view": "main"});
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            let note = crate::stores::navigation::AreaItem::Note("n1".into());
            stores
                .navigation
                .update(vcx, |n, cx| n.open_item(note.clone(), cx));
            vcx.run_until_parked();
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            pane.update(vcx, |p, cx| p.window_closing(cx));
            pane.update(vcx, |p, cx| p.window_shown(cx));
            vcx.run_until_parked();
            vcx.simulate_visibility_change(gpui_kit::WindowVisibility::Hidden);
            vcx.simulate_visibility_change(gpui_kit::WindowVisibility::Visible);
            vcx.run_until_parked();
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::ChatsSetShown>(),
                vec![
                    shows_c1.clone(),
                    shows_none.clone(),
                    shows_c1.clone(),
                    shows_none.clone(),
                    shows_c1.clone(),
                    shows_none.clone(),
                    shows_c1.clone(),
                    shows_none.clone(),
                    shows_c1.clone(),
                ],
                "the daemon heard another chat on screen than the window shows"
            );

            vcx.update(|_, cx| {
                stores.navigation.update(cx, |n, cx| n.reset(cx));
                stores.chat_list.update(cx, |c, cx| c.reset(cx));
                stores.accounts.update(cx, |a, cx| {
                    a.adopt(
                        list(vec![
                            account("a", "Avery", false, true),
                            account("b", "Blake", true, true),
                        ]),
                        cx,
                    )
                });
            });
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::ChatsSetShown>().last(),
                Some(&shows_none),
                "the last account's chat stayed on screen in the new one"
            );
        }

        /// A report of the chat on screen the daemon refuses is sent again
        /// with the next change of what shows, even to the same chat; a
        /// late refusal never undoes a newer report the daemon took.
        #[gpui_kit::test]
        fn a_refused_report_of_the_chat_on_screen_is_sent_again(cx: &mut TestAppContext) {
            let (daemon, stores, _pane, vcx) = bench(cx);
            daemon.returns::<methods::ChatsList>(listed_c1(false));
            daemon.returns::<methods::ChatsMarkUnread>(listed_c1(false));
            daemon.once::<methods::ChatsSetShown>(Err(conduit_protocol::RpcError::internal(
                "the daemon is still starting",
            )));
            daemon.returns::<methods::ChatsSetShown>(conduit_protocol::OkResult { ok: true });
            let shows_c1 = serde_json::json!({"view": "main", "chatId": "c1"});
            // Another chat gets its server id: the pane looks again at what
            // it shows, which is still c1.
            let another_remapped = |n: u32, vcx: &mut VisualTestContext| {
                stores.router.update(vcx, |r, cx| {
                    r.on_remap(format!("local:other-{n}"), format!("other-{n}"), cx)
                });
                vcx.run_until_parked();
            };
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            another_remapped(1, vcx);
            assert_eq!(
                daemon.calls::<methods::ChatsSetShown>(),
                vec![shows_c1.clone(), shows_c1.clone()],
                "a refused report was not sent again"
            );

            // Refused late, after a newer report went through.
            daemon.once::<methods::ChatsSetShown>(Err(conduit_protocol::RpcError::internal(
                "the daemon is still starting",
            )));
            let held = daemon.hold_one::<methods::ChatsSetShown>(0);
            stores.navigation.update(vcx, |n, cx| {
                n.open_item(crate::stores::navigation::AreaItem::Note("n1".into()), cx)
            });
            vcx.run_until_parked();
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            held.release();
            vcx.run_until_parked();
            another_remapped(2, vcx);
            assert_eq!(
                daemon.calls::<methods::ChatsSetShown>().len(),
                4,
                "a late refusal undid the report the daemon took"
            );
        }

        /// A minimized window, or one the app hides (⌘H), shows nothing: the
        /// platform reports it not visible, as it does a window hidden to
        /// the menu bar. An answer that finishes meanwhile is not read when
        /// the app quits; once the window is back, the chat is read.
        #[gpui_kit::test]
        fn a_minimized_window_shows_nothing_until_it_is_back(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::ChatsList>(listed_c1(false));
            daemon.returns::<methods::ChatsMarkUnread>(listed_c1(false));
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();

            vcx.simulate_visibility_change(gpui_kit::WindowVisibility::Hidden);
            answer_finished(&daemon, &stores, vcx);
            assert!(
                pane.update(vcx, |p, cx| p.leave_on_quit(cx)).is_none(),
                "quitting read an answer that finished while the window was minimized"
            );

            vcx.simulate_visibility_change(gpui_kit::WindowVisibility::Visible);
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::ChatsMarkUnread>(),
                vec![serde_json::json!({"chatId": "c1", "unread": false, "explicit": false})],
                "the chat was not read once the window was back"
            );
        }

        /// A chat marked unread, left for a note and then opened again, is
        /// shown again: its mark goes, and it is read as an opened chat is.
        #[gpui_kit::test]
        fn a_chat_returned_to_from_another_area_is_shown_again(cx: &mut TestAppContext) {
            let (daemon, stores, _pane, vcx) = bench(cx);
            daemon.returns::<methods::ChatsList>(listed_c1(false));
            // The daemon answers Mark as Unread with the chat's dot.
            daemon.returns::<methods::ChatsMarkUnread>(listed_c1(true));
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            stores.chat_list.update(vcx, |c, cx| {
                c.marked_unread_here.insert("c1".into());
                c.mark_unread("c1", true, cx).detach();
            });
            vcx.run_until_parked();
            stores.navigation.update(vcx, |n, cx| {
                n.open_item(crate::stores::navigation::AreaItem::Note("n1".into()), cx)
            });
            vcx.run_until_parked();

            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::ChatsMarkUnread>().last(),
                Some(&serde_json::json!({"chatId": "c1", "unread": false, "explicit": false})),
                "the chat shown again was not read"
            );
            assert!(
                !stores
                    .chat_list
                    .read_with(vcx, |c, _| c.marked_unread_here.contains("c1")),
                "its mark of unread outlived its showing"
            );
        }

        /// However the main window comes back (the palette, a link, the
        /// Dock), its chat is on screen again: leaving it reads it.
        #[gpui_kit::test]
        fn a_chat_is_read_on_leaving_once_its_window_is_back(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::ChatsList>(listed_c1(false));
            daemon.returns::<methods::ChatsMarkUnread>(listed_c1(false));
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            vcx.deactivate_window();
            pane.update(vcx, |p, cx| p.window_closing(cx));
            // An answer finishes while the window is hidden.
            daemon.returns::<methods::ChatsList>(listed_c1(true));
            stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
            vcx.run_until_parked();
            let before = daemon.calls::<methods::ChatsMarkUnread>().len();

            vcx.update(|window, _| window.activate_window());
            vcx.run_until_parked();
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();
            let reads = daemon.calls::<methods::ChatsMarkUnread>();
            assert_eq!(
                reads.get(before..).unwrap_or_default(),
                [serde_json::json!({"chatId": "c1", "unread": false, "explicit": false})],
                "the chat shown again was not read as it was left"
            );
        }

        /// Save as Note names the account the words were written under, so
        /// conduitd makes the note under no other (an account switch it hears
        /// of first refuses it).
        #[gpui_kit::test]
        fn save_as_note_names_the_account_it_was_written_under(cx: &mut TestAppContext) {
            let (daemon, _stores, pane, vcx) = bench(cx);
            pane.update_in(vcx, |p, window, cx| {
                p.save_as_note("Glaze ratios for the next firing".into(), window, cx)
            });
            vcx.run_until_parked();
            let saves = daemon.calls::<methods::NotesSave>();
            assert_eq!(saves.len(), 1);
            assert_eq!(
                saves[0]["accountId"], "a",
                "the note was asked for under no account"
            );
        }

        /// An answer saved as a note keeps its Markdown as written: its
        /// paragraph breaks are not doubled, nor lines added at its end.
        #[gpui_kit::test]
        fn save_as_note_keeps_the_answers_markdown_as_written(cx: &mut TestAppContext) {
            let (daemon, _stores, pane, vcx) = bench(cx);
            pane.update_in(vcx, |p, _, cx| {
                p.save_answer_as_note("Sow basil thinly.\n\nWater from below.\n".into(), cx)
            });
            vcx.run_until_parked();
            let saves = daemon.calls::<methods::NotesSave>();
            assert_eq!(saves.len(), 1);
            assert_eq!(
                saves[0]["markdown"],
                "Sow basil thinly.\n\nWater from below."
            );
            assert!(saves[0].get("ops").is_none(), "{:?}", saves[0]);
        }

        /// Review (4873416462): a fresh request's content replaces the
        /// composition, and the daemon lets go of the files it held for the
        /// one it replaced.
        #[gpui_kit::test]
        fn a_fresh_composition_lets_go_of_the_files_held_for_the_last(cx: &mut TestAppContext) {
            let (daemon, _stores, pane, vcx) = bench(cx);
            pane.update_in(vcx, |p, window, cx| {
                p.composer_store.update(cx, |s, _| {
                    s.attachments
                        .push(crate::stores::composer::Attachment::held_for_test(
                            7,
                            "Tide table.txt",
                            "direct-local:held-7",
                        ));
                });
                p.composer
                    .update(cx, |c, cx| c.start_fresh("Fresh words", window, cx));
            });
            vcx.run_until_parked();
            let released: Vec<_> = daemon
                .calls::<methods::FilesReleaseHeld>()
                .iter()
                .map(|c| c["ids"].clone())
                .collect();
            assert_eq!(released, [serde_json::json!(["direct-local:held-7"])]);
        }

        #[gpui_kit::test]
        fn words_from_the_core_land_only_in_the_composition_given_them(cx: &mut TestAppContext) {
            let (_daemon, _stores, pane, vcx) = bench(cx);
            let text = |pane: &Entity<ChatPane>, vcx: &mut VisualTestContext| {
                pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx))
            };
            // The composition started over (a send, another chat) before
            // the words landed: they are left out.
            pane.update_in(vcx, |p, window, cx| {
                let ticket = p.composer_store.read(cx).ticket();
                p.composer_store.update(cx, |c, cx| c.start_over(cx));
                p.take_given_text(ticket, "Kept back words", window, cx);
            });
            vcx.run_until_parked();
            assert_eq!(text(&pane, vcx), "", "written into a later composition");
            // Still the composition they were given to: written.
            pane.update_in(vcx, |p, window, cx| {
                let ticket = p.composer_store.read(cx).ticket();
                p.take_given_text(ticket, "Kept back words", window, cx);
            });
            vcx.run_until_parked();
            assert_eq!(text(&pane, vcx), "Kept back words");
        }

        /// While its draft is read the composer takes no input: typing
        /// changes nothing and Send is unavailable (a file already added
        /// included). Once the read lands, the stored draft shows and the
        /// field takes typing after it.
        #[gpui_kit::test]
        fn a_composer_takes_no_input_while_its_draft_is_read(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.on::<methods::DraftsGet>(|_| {
                Ok(serde_json::json!({"text": "Pea trellis plan", "stored": true}))
            });
            daemon
                .on::<methods::DraftsSave>(|_| Ok(serde_json::json!({"text": "", "stored": true})));
            let read = daemon.hold::<methods::DraftsGet>();
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                p.focus_composer(window, cx);
                p.composer_store.update(cx, |s, cx| {
                    s.adopt_attachments(vec![uploaded("notes.md")], cx)
                });
            });
            vcx.simulate_input("the beds");
            vcx.run_until_parked();
            assert_eq!(text_of(&pane, vcx), "", "typed into a draft not read yet");
            // Online (the bench has no connection): only the read holds Send.
            let sends = |pane: &Entity<ChatPane>, vcx: &mut VisualTestContext| {
                pane.update_in(vcx, |p, _, cx| {
                    p.composer.update(cx, |c, _| c.offline = false);
                    p.composer.read(cx).can_send(cx)
                })
            };
            assert!(!sends(&pane, vcx), "Send offered while the draft is read");
            read.release();
            vcx.run_until_parked();
            assert_eq!(text_of(&pane, vcx), "Pea trellis plan");
            pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
            vcx.simulate_input(", north side");
            vcx.run_until_parked();
            assert_eq!(text_of(&pane, vcx), "Pea trellis plan, north side");
            assert!(sends(&pane, vcx), "Send still held once the draft was read");
        }

        /// A prefill that arrives while the chat's saved draft is read waits
        /// for it, then goes in at the caret, after the draft: the saved
        /// draft is never written over, nor saved without it.
        #[gpui_kit::test]
        fn a_prefill_given_during_the_draft_read_goes_in_after_the_draft(cx: &mut TestAppContext) {
            for saved in ["Pea trellis plan ", ""] {
                let (daemon, stores, pane, vcx) = bench(cx);
                daemon.on::<methods::DraftsGet>(move |_| {
                    Ok(serde_json::json!({"text": saved, "stored": true}))
                });
                daemon.on::<methods::DraftsSave>(|_| {
                    Ok(serde_json::json!({"text": "", "stored": true}))
                });
                let read = daemon.hold::<methods::DraftsGet>();
                stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
                vcx.run_until_parked();
                pane.update_in(vcx, |p, window, cx| {
                    assert!(p.composer_store.read(cx).draft_reading());
                    let ticket = p.composer_store.read(cx).ticket();
                    p.take_given_text(ticket, "/plan ", window, cx);
                });
                vcx.run_until_parked();
                assert_eq!(
                    text_of(&pane, vcx),
                    "",
                    "the prefill went in before the draft"
                );
                read.release();
                wait_past_saves(vcx);
                assert_eq!(text_of(&pane, vcx), format!("{saved}/plan "));
                assert!(
                    saves(&daemon).iter().all(|t| t.starts_with(saved)),
                    "the prefill was saved over the draft: {:?}",
                    saves(&daemon)
                );
            }
        }

        /// The chat's id moves while its draft is read: the read is this
        /// composer's, so it lands on the chat under its new id, and nothing
        /// is ever written under the old one.
        #[gpui_kit::test]
        fn a_draft_read_lands_on_its_chat_after_the_id_moved(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.on::<methods::DraftsGet>(|_| {
                Ok(serde_json::json!({"text": "Pea trellis plan", "stored": true}))
            });
            daemon
                .on::<methods::DraftsSave>(|_| Ok(serde_json::json!({"text": "", "stored": true})));
            let read = daemon.hold::<methods::DraftsGet>();
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            pane.update_in(vcx, |p, _, cx| {
                p.composer_store
                    .update(cx, |s, cx| s.rekey_chat("c1", "c9", cx))
            });
            read.release();
            vcx.run_until_parked();
            assert_eq!(text_of(&pane, vcx), "Pea trellis plan");
            pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
            vcx.simulate_input(", north side");
            wait_past_saves(vcx);
            let calls = daemon.calls::<methods::DraftsSave>();
            assert!(
                calls.iter().all(|c| c["chatId"] == "c9"),
                "a draft was written under the old id: {calls:?}"
            );
            assert_eq!(
                saves(&daemon),
                vec!["Pea trellis plan, north side".to_string()]
            );
        }

        /// Left before the draft read landed (typing then is not taken):
        /// nothing is written, and the stored draft stays as it was.
        #[gpui_kit::test]
        fn leaving_before_the_draft_read_lands_writes_nothing(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.on::<methods::DraftsGet>(|p| {
                let text = if p["chatId"] == "c1" {
                    "Pea trellis plan "
                } else {
                    ""
                };
                Ok(serde_json::json!({"text": text, "stored": true}))
            });
            daemon
                .on::<methods::DraftsSave>(|_| Ok(serde_json::json!({"text": "", "stored": true})));
            let read = daemon.hold::<methods::DraftsGet>();
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
            vcx.simulate_input("the beds");
            stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
            vcx.run_until_parked();
            read.release();
            for _ in 0..2 {
                vcx.executor()
                    .advance_clock(std::time::Duration::from_millis(500));
                vcx.run_until_parked();
            }
            assert!(
                daemon.calls::<methods::DraftsSave>().is_empty(),
                "a draft was written: {:?}",
                daemon.calls::<methods::DraftsSave>()
            );
        }

        /// A draft read that fails ends the wait as a read does: the
        /// prefill lands.
        #[gpui_kit::test]
        fn a_prefill_lands_when_the_draft_read_fails(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.once::<methods::DraftsGet>(Err(conduit_daemon::protocol::error(
                "rpc.timeout",
                "no draft",
            )));
            daemon
                .on::<methods::DraftsSave>(|_| Ok(serde_json::json!({"text": "", "stored": true})));
            let read = daemon.hold::<methods::DraftsGet>();
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                let ticket = p.composer_store.read(cx).ticket();
                p.take_given_text(ticket, "/plan ", window, cx);
            });
            vcx.run_until_parked();
            read.release();
            vcx.run_until_parked();
            let text = pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx));
            assert_eq!(text, "/plan ");
        }

        /// Two prefills given while the draft is read both land, in order.
        #[gpui_kit::test]
        fn every_prefill_given_while_the_draft_is_read_lands(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon
                .on::<methods::DraftsGet>(|_| Ok(serde_json::json!({"text": "", "stored": true})));
            daemon
                .on::<methods::DraftsSave>(|_| Ok(serde_json::json!({"text": "", "stored": true})));
            let read = daemon.hold::<methods::DraftsGet>();
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                let ticket = p.composer_store.read(cx).ticket();
                p.take_given_text(ticket, "/plan ", window, cx);
                p.take_given_text(ticket, "the beds", window, cx);
            });
            vcx.run_until_parked();
            read.release();
            vcx.run_until_parked();
            let text = pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx));
            assert_eq!(text, "/plan the beds");
        }

        fn no_draft() -> conduit_protocol::RpcError {
            conduit_daemon::protocol::error("rpc.timeout", "no draft")
        }

        /// A daemon whose first read of chat c1's draft fails, and that
        /// answers every later read with what each chat keeps.
        fn first_read_fails(daemon: &FakeDaemon) {
            daemon.once::<methods::DraftsGet>(Err(no_draft()));
            daemon.on::<methods::DraftsGet>(|p| {
                let text = if p["chatId"] == "c1" {
                    "Pea trellis plan"
                } else {
                    ""
                };
                Ok(serde_json::json!({"text": text, "stored": true}))
            });
            daemon
                .on::<methods::DraftsSave>(|_| Ok(serde_json::json!({"text": "", "stored": true})));
        }

        fn saves(daemon: &FakeDaemon) -> Vec<String> {
            daemon
                .calls::<methods::DraftsSave>()
                .iter()
                .map(|c| c["text"].as_str().unwrap_or_default().to_string())
                .collect()
        }

        fn text_of(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> String {
            pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx))
        }

        fn wait_past_saves(vcx: &mut VisualTestContext) {
            for _ in 0..2 {
                vcx.executor()
                    .advance_clock(std::time::Duration::from_millis(500));
                vcx.run_until_parked();
            }
        }

        /// A draft read that fails is no draft: the prefill still shows,
        /// and nothing is ever saved over the stored draft by this
        /// composer.
        #[gpui_kit::test]
        fn a_failed_draft_read_never_lets_a_prefill_replace_the_stored_draft(
            cx: &mut TestAppContext,
        ) {
            let (daemon, stores, pane, vcx) = bench(cx);
            first_read_fails(&daemon);
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                let ticket = p.composer_store.read(cx).ticket();
                p.take_given_text(ticket, "/plan ", window, cx);
            });
            wait_past_saves(vcx);
            assert_eq!(text_of(&pane, vcx), "/plan ");
            assert!(
                saves(&daemon).is_empty(),
                "a draft nobody read was written over"
            );
        }

        /// After a failed draft read, typing and then leaving the chat
        /// write no draft at all: the stored draft stays as it was.
        #[gpui_kit::test]
        fn typing_after_a_failed_draft_read_and_leaving_writes_no_draft(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            first_read_fails(&daemon);
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            // The field takes typing once the read has failed: the draft is
            // unknown, and an unknown draft is never written.
            pane.update_in(vcx, |p, window, cx| p.focus_composer(window, cx));
            vcx.simulate_input("the beds");
            vcx.run_until_parked();
            assert_eq!(text_of(&pane, vcx), "the beds");
            wait_past_saves(vcx);
            stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
            wait_past_saves(vcx);
            assert!(
                saves(&daemon).is_empty(),
                "drafts were written: {:?}",
                saves(&daemon)
            );
        }

        /// Back in the chat after a failed read, typed and left: the draft
        /// is read afresh, and only what is edited now is kept (nothing
        /// from the visit before lands later).
        #[gpui_kit::test]
        fn a_chat_opened_again_after_a_failed_read_keeps_only_the_new_edit(
            cx: &mut TestAppContext,
        ) {
            let (daemon, stores, pane, vcx) = bench(cx);
            first_read_fails(&daemon);
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                p.composer
                    .update(cx, |c, cx| c.set_text("the beds", window, cx));
            });
            stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
            vcx.run_until_parked();
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            assert_eq!(text_of(&pane, vcx), "Pea trellis plan");
            pane.update_in(vcx, |p, window, cx| {
                p.composer.update(cx, |c, cx| {
                    c.set_text("Pea trellis plan, north side", window, cx)
                });
            });
            wait_past_saves(vcx);
            assert_eq!(
                saves(&daemon),
                vec!["Pea trellis plan, north side".to_string()]
            );
        }

        /// Back in the chat after a failed read, typed and left, then sent:
        /// the send clears the draft and nothing from before restores it.
        #[gpui_kit::test]
        fn a_chat_opened_again_after_a_failed_read_and_sent_stays_cleared(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            first_read_fails(&daemon);
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                p.composer
                    .update(cx, |c, cx| c.set_text("the beds", window, cx));
            });
            stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
            vcx.run_until_parked();
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            // What a send does with the draft it sent.
            pane.update(vcx, |p, cx| {
                p.composer_store.update(cx, |c, cx| c.clear_draft(cx))
            });
            wait_past_saves(vcx);
            assert_eq!(
                saves(&daemon),
                vec![String::new()],
                "a sent draft came back"
            );
        }

        #[gpui_kit::test]
        fn another_account_starts_with_an_empty_composer(cx: &mut TestAppContext) {
            let (_daemon, stores, pane, vcx) = bench(cx);
            pane.update(vcx, |p, cx| {
                p.composer_store
                    .update(cx, |c, _| c.attachments.push(uploaded("a.txt")))
            });
            stores.accounts.update(vcx, |a, cx| {
                a.adopt(
                    list(vec![
                        account("a", "Avery", false, true),
                        account("b", "Blake", true, true),
                    ]),
                    cx,
                )
            });
            vcx.run_until_parked();
            assert!(attachment_names(&pane, vcx).is_empty());
        }

        #[gpui_kit::test]
        fn another_account_never_gets_the_last_ones_prompt_form(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::PromptsList>(
                serde_json::from_value(serde_json::json!({
                    "prompts": [{"command": "/greet", "title": "Greet"}]
                }))
                .unwrap(),
            );
            daemon.returns::<methods::PromptsRender>(
                serde_json::from_value(serde_json::json!({
                    "content": "Hello {{name}}",
                    "inputs": [{"name": "name", "label": "Name", "type": "text", "required": false}]
                }))
                .unwrap(),
            );
            pane.update_in(vcx, |p, window, cx| {
                p.composer.update(cx, |c, cx| c.focus_input(window, cx))
            });
            vcx.simulate_input("/gr");
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                p.composer
                    .update(cx, |c, cx| c.choose_menu_item(0, window, cx))
            });
            vcx.run_until_parked();
            assert!(pane.read_with(vcx, |p, cx| p.composer.read(cx).has_popup()));
            let renders = daemon.calls::<methods::PromptsRender>().len();
            stores.accounts.update(vcx, |a, cx| {
                a.adopt(
                    list(vec![
                        account("a", "Avery", false, true),
                        account("b", "Blake", true, true),
                    ]),
                    cx,
                )
            });
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                assert!(!p.composer.read(cx).has_popup(), "the form stayed open");
                // Insert, as if the form were still there: nothing is sent.
                p.composer.update(cx, |c, cx| c.submit_form(window, cx));
            });
            vcx.run_until_parked();
            assert_eq!(daemon.calls::<methods::PromptsRender>().len(), renders);
        }

        /// Review round 1 (4868353826): a suggested follow-up (or any send
        /// that is not the composer's own) holds while a file is shown
        /// failed: nothing goes, the file and the text stay, and a notice
        /// says why.
        #[gpui_kit::test]
        fn a_follow_up_holds_while_a_file_is_shown_failed(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            let mut failed = uploaded("plan.pdf");
            failed.state = crate::stores::composer::UploadState::Failed {
                error: "refused".into(),
                retry: false,
            };
            pane.update_in(vcx, |p, window, cx| {
                p.composer_store
                    .update(cx, |c, _| c.attachments.push(failed));
                p.send_text("And the tests?".into(), vec![], window, cx);
            });
            vcx.run_until_parked();
            assert!(daemon.calls::<methods::TurnsSend>().is_empty(), "sent");
            assert_eq!(attachment_names(&pane, vcx), vec!["plan.pdf".to_string()]);
            pane.read_with(vcx, |p, cx| {
                assert_eq!(p.composer.read(cx).text(cx), "And the tests?");
                let why =
                    crate::l10n::ActiveL10n::l10n(cx).desktop_send_blocked_by_failed_attachment();
                assert!(
                    stores
                        .toasts
                        .read(cx)
                        .toasts
                        .iter()
                        .any(|t| t.message == why),
                    "no notice"
                );
            });
        }

        /// Review (4875553449, 4877531528): a notice is about one chip, not
        /// a file name: two files named alike keep their own, the same
        /// words about each show twice, and each goes with its chip.
        #[gpui_kit::test]
        fn a_files_notice_is_its_chips_and_goes_with_it(cx: &mut TestAppContext) {
            let (_daemon, stores, pane, vcx) = bench(cx);
            use crate::stores::composer::ComposerEvent;
            let refused = |id: u64| ComposerEvent::DirectFileRefused {
                id,
                name: "scan.png".into(),
                reason: "imagesTooLarge".into(),
                limit: None,
            };
            pane.update(vcx, |p, cx| {
                p.composer_store.update(cx, |_, cx| {
                    cx.emit(ComposerEvent::DirectFileRefused {
                        id: 1,
                        name: "scan.png".into(),
                        reason: "noImages".into(),
                        limit: None,
                    });
                    cx.emit(refused(2));
                    cx.emit(refused(1));
                    cx.emit(ComposerEvent::VerdictUnavailable);
                    cx.emit(ComposerEvent::VerdictUnavailable);
                })
            });
            let shown = |vcx: &mut VisualTestContext| {
                stores.toasts.read_with(vcx, |t, _| {
                    t.toasts
                        .iter()
                        .map(|t| t.message.clone())
                        .collect::<Vec<_>>()
                })
            };
            let l10n = crate::l10n::L10n::new("en");
            let too_large = l10n.desktop_direct_file_images_too_large();
            let waiting = l10n.desktop_files_verdict_unavailable();
            assert_eq!(
                shown(vcx),
                [too_large.clone(), too_large.clone(), waiting.clone()]
            );
            pane.update(vcx, |p, cx| {
                p.composer_store
                    .update(cx, |_, cx| cx.emit(ComposerEvent::FileGone { id: 1 }))
            });
            assert_eq!(shown(vcx), [too_large, waiting]);
        }

        /// Review (4877531646): an open chat's send refused for one of its
        /// files says so once, on that file's chip, not also as the send's
        /// own failure; a refusal no chip here matches still says the send
        /// failed.
        #[gpui_kit::test]
        fn an_open_chats_send_refused_for_a_file_says_so_once(cx: &mut TestAppContext) {
            for matched in [true, false] {
                let (daemon, stores, pane, vcx) = bench(cx);
                daemon.on::<methods::ComposerOptions>(|_| {
                    Ok(serde_json::json!({"attachmentRoute": {"destination": "device"}}))
                });
                stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
                vcx.run_until_parked();
                let named = if matched {
                    "direct-local:held-7"
                } else {
                    "direct-local:held-gone"
                };
                daemon.on::<methods::TurnsSend>(move |_| {
                    let mut e =
                        conduit_daemon::RpcError::new(conduit_protocol::ErrorCode::InvalidParams);
                    e.args.insert("reason".into(), "imagesTooLarge".into());
                    e.args.insert("fileId".into(), named.into());
                    Err(e)
                });
                // Only what the send says (the bench's chat does not load).
                stores.toasts.update(vcx, |t, _| t.toasts.clear());
                pane.update_in(vcx, |p, window, cx| {
                    p.composer_store.update(cx, |c, _| {
                        c.hold_for_test(7, "Heron.png", "direct-local:held-7")
                    });
                    p.send_text("Look at this".into(), vec![], window, cx);
                });
                vcx.run_until_parked();
                let toasts: Vec<String> = stores.toasts.read_with(vcx, |t, _| {
                    t.toasts.iter().map(|t| t.message.clone()).collect()
                });
                let l10n = crate::l10n::L10n::new("en");
                let want = if matched {
                    l10n.desktop_direct_file_images_too_large()
                } else {
                    crate::views::chat_pane::failure_text(
                        crate::stores::chat::ChatAction::Send,
                        Some("imagesTooLarge"),
                        &l10n,
                    )
                };
                assert_eq!(toasts, [want], "matched: {matched}");
            }
        }

        #[gpui_kit::test]
        fn a_failed_first_send_keeps_its_files(cx: &mut TestAppContext) {
            let (daemon, _stores, pane, vcx) = bench(cx);
            daemon.on::<methods::TurnsSend>(|_| {
                Err(conduit_daemon::protocol::error("rpc.timeout", "slow"))
            });
            pane.update_in(vcx, |p, window, cx| {
                p.composer_store
                    .update(cx, |c, _| c.attachments.push(uploaded("plan.pdf")));
                p.send_text("Read this".into(), vec![], window, cx);
            });
            assert!(
                attachment_names(&pane, vcx).is_empty(),
                "taken for the send"
            );
            vcx.run_until_parked();
            assert_eq!(attachment_names(&pane, vcx), vec!["plan.pdf".to_string()]);
        }

        #[gpui_kit::test]
        fn the_settings_offer_is_asked_again_after_a_failure_and_per_account(
            cx: &mut TestAppContext,
        ) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::ModelsList>(
                serde_json::from_value(serde_json::json!({
                    "models": [{"id": "m", "name": "M"}], "selectedId": "m"
                }))
                .unwrap(),
            );
            daemon.returns::<methods::ComposerOptions>(Default::default());
            daemon.once::<methods::ChatSettingsGet>(Err(conduit_daemon::protocol::error(
                "rpc.daemonUnavailable",
                "reconnecting",
            )));
            daemon.returns::<methods::ChatSettingsGet>(
                serde_json::from_value(serde_json::json!({
                    "entry": "editor",
                    "systemPrompt": {"key": "system", "kind": "text"}
                }))
                .unwrap(),
            );
            daemon.returns::<methods::ValvesTargets>(Default::default());
            pane.update(vcx, |p, cx| {
                p.composer_store.update(cx, |c, cx| c.refresh_models(cx))
            });
            vcx.run_until_parked();
            assert!(!pane.read_with(vcx, |p, _| p.settings_offer.chat_settings));
            // The composer changes again (a reconnect lists the models): the
            // failed question is asked again.
            pane.update(vcx, |p, cx| {
                p.composer_store.update(cx, |_, cx| cx.notify())
            });
            vcx.run_until_parked();
            assert!(pane.read_with(vcx, |p, _| p.settings_offer.chat_settings));
            let asked = daemon.calls::<methods::ChatSettingsGet>().len();
            // Another account with the same model id: asked again, for it.
            switch_account(&stores, vcx);
            vcx.run_until_parked();
            assert!(daemon.calls::<methods::ChatSettingsGet>().len() > asked);
        }

        #[gpui_kit::test]
        fn a_first_send_made_after_moving_on_takes_its_settings_with_it(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::TurnsSend>(
                serde_json::from_value(serde_json::json!({
                    "chatId": "c1", "userMessageId": "m1", "assistantMessageId": "a1"
                }))
                .unwrap(),
            );
            let held = daemon.hold::<methods::TurnsSend>();
            pane.update_in(vcx, |p, window, cx| {
                p.composer_store.update(cx, |c, cx| {
                    c.set_draft_params(serde_json::json!({"temperature": 0.3}), cx)
                });
                p.send_text("Plan the trip".into(), vec![], window, cx);
            });
            // The user goes to a temporary chat before the chat is made.
            stores.navigation.update(vcx, |n, cx| n.new_chat(true, cx));
            vcx.run_until_parked();
            drop(held);
            vcx.run_until_parked();
            assert!(
                pane.read_with(vcx, |p, cx| p
                    .composer_store
                    .read(cx)
                    .draft_params
                    .is_null()),
                "the next new chat takes the made one's settings"
            );
        }

        #[gpui_kit::test]
        fn a_temporary_chats_settings_saved_after_it_was_made_reach_no_next_chat(
            cx: &mut TestAppContext,
        ) {
            use crate::views::chat_settings::ChatSettingsSheet;
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::ModelsList>(
                serde_json::from_value(serde_json::json!({
                    "models": [{"id": "m", "name": "M"}], "selectedId": "m"
                }))
                .unwrap(),
            );
            daemon.returns::<methods::ComposerOptions>(Default::default());
            daemon.returns::<methods::ValvesTargets>(Default::default());
            let state: conduit_protocol::ChatSettingsState =
                serde_json::from_value(serde_json::json!({
                    "entry": "editor", "advanced": true,
                    "canEditSystemPrompt": true, "canEditParameters": true,
                    "systemPrompt": {"key": "system", "kind": "text", "mode": "inherit"},
                    "parameters": [{"key": "temperature", "kind": "decimal", "mode": "custom",
                                    "text": "0.3", "min": 0.0, "max": 2.0}],
                    "saved": true, "params": {"top_k": 5}
                }))
                .unwrap();
            daemon.returns::<methods::ChatSettingsGet>(state.clone());
            daemon.returns::<methods::ChatSettingsCheck>(state.clone());
            daemon.returns::<methods::ChatSettingsSave>(state);
            daemon.returns::<methods::TurnsSend>(
                serde_json::from_value(serde_json::json!({
                    "chatId": "local:t1", "userMessageId": "m1", "assistantMessageId": "a1"
                }))
                .unwrap(),
            );
            pane.update(vcx, |p, cx| {
                p.composer_store.update(cx, |c, cx| c.refresh_models(cx))
            });
            stores.navigation.update(vcx, |n, cx| n.new_chat(true, cx));
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| p.open_chat_settings(window, cx));
            vcx.run_until_parked();
            let sheet = vcx
                .update(|_, cx| crate::views::sheet::current::<ChatSettingsSheet>(cx))
                .expect("Chat Settings opens on a temporary new chat");
            vcx.update(|window, cx| sheet.update(cx, |s, cx| s.inherit("temperature", window, cx)));
            vcx.executor()
                .advance_clock(std::time::Duration::from_millis(200));
            vcx.run_until_parked();
            // Its first message goes and the temporary chat is made.
            let held = daemon.hold::<methods::TurnsSend>();
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("Plan the trip".into(), vec![], window, cx)
            });
            drop(held);
            vcx.run_until_parked();
            // Saved now, then another temporary new chat.
            vcx.update(|window, cx| sheet.update(cx, |s, cx| s.save(window, cx)));
            vcx.run_until_parked();
            vcx.update(|_, cx| crate::views::sheet::dismiss(cx));
            stores.navigation.update(vcx, |n, cx| n.new_chat(true, cx));
            vcx.run_until_parked();
            assert!(
                pane.read_with(vcx, |p, cx| p
                    .composer_store
                    .read(cx)
                    .draft_params
                    .is_null()),
                "the made chat's settings went out with the next new chat"
            );
        }

        #[gpui_kit::test]
        fn chat_settings_saved_after_the_chat_was_made_land_on_no_other_draft(
            cx: &mut TestAppContext,
        ) {
            use crate::views::chat_settings::ChatSettingsSheet;
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::ModelsList>(
                serde_json::from_value(serde_json::json!({
                    "models": [{"id": "m", "name": "M"}], "selectedId": "m"
                }))
                .unwrap(),
            );
            daemon.returns::<methods::ComposerOptions>(Default::default());
            daemon.returns::<methods::ValvesTargets>(Default::default());
            let state: conduit_protocol::ChatSettingsState =
                serde_json::from_value(serde_json::json!({
                    "entry": "editor", "advanced": true,
                    "canEditSystemPrompt": true, "canEditParameters": true,
                    "systemPrompt": {"key": "system", "kind": "text", "mode": "inherit"},
                    "parameters": [{"key": "temperature", "kind": "decimal", "mode": "custom",
                                    "text": "0.3", "min": 0.0, "max": 2.0}],
                    "saved": true, "params": {"top_k": 5}
                }))
                .unwrap();
            daemon.returns::<methods::ChatSettingsGet>(state.clone());
            daemon.returns::<methods::ChatSettingsCheck>(state.clone());
            daemon.returns::<methods::ChatSettingsSave>(state);
            daemon.returns::<methods::TurnsSend>(
                serde_json::from_value(serde_json::json!({
                    "chatId": "c1", "userMessageId": "m1", "assistantMessageId": "a1"
                }))
                .unwrap(),
            );
            pane.update(vcx, |p, cx| {
                p.composer_store.update(cx, |c, cx| c.refresh_models(cx))
            });
            vcx.run_until_parked();
            let open_sheet = |vcx: &mut VisualTestContext| {
                pane.update_in(vcx, |p, window, cx| p.open_chat_settings(window, cx));
                vcx.run_until_parked();
                vcx.update(|_, cx| crate::views::sheet::current::<ChatSettingsSheet>(cx))
            };
            // Chat Settings on the new chat, with an edit to save.
            let sheet = open_sheet(vcx).expect("Chat Settings opens on a new chat");
            vcx.update(|window, cx| sheet.update(cx, |s, cx| s.inherit("temperature", window, cx)));
            vcx.executor()
                .advance_clock(std::time::Duration::from_millis(200));
            vcx.run_until_parked();
            // The first message goes and its chat is made and opened.
            let held = daemon.hold::<methods::TurnsSend>();
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("Plan the trip".into(), vec![], window, cx)
            });
            drop(held);
            vcx.run_until_parked();
            // Saved now: the draft it was opened for is gone.
            vcx.update(|window, cx| sheet.update(cx, |s, cx| s.save(window, cx)));
            vcx.run_until_parked();
            vcx.update(|_, cx| crate::views::sheet::dismiss(cx));
            stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
            vcx.run_until_parked();
            assert!(
                pane.read_with(vcx, |p, cx| p
                    .composer_store
                    .read(cx)
                    .draft_params
                    .is_null()),
                "the settings went out with the next, unrelated new chat"
            );
            // While a first send is starting, Chat Settings does not open on
            // its draft.
            let held = daemon.hold::<methods::TurnsSend>();
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("Pack the bags".into(), vec![], window, cx)
            });
            assert!(
                open_sheet(vcx).is_none(),
                "opened while the first send was starting"
            );
            drop(held);
            vcx.run_until_parked();
        }

        #[gpui_kit::test]
        fn a_temporary_new_chat_in_a_folder_is_sent_to_the_folder(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::FoldersDraftModel>(
                serde_json::from_value(
                    serde_json::json!({"folderId": "f1", "modelIds": ["trip-model"]}),
                )
                .unwrap(),
            );
            daemon.returns::<methods::ModelsList>(conduit_protocol::ModelList {
                models: vec![
                    serde_json::from_value(serde_json::json!({"id": "base", "name": "Base"}))
                        .unwrap(),
                    serde_json::from_value(
                        serde_json::json!({"id": "trip-model", "name": "Trip Model"}),
                    )
                    .unwrap(),
                ],
                selected_id: Some("base".into()),
                ..Default::default()
            });
            daemon.returns::<methods::TurnsSend>(
                serde_json::from_value(serde_json::json!({
                    "chatId": "c1", "userMessageId": "m1", "assistantMessageId": "a1"
                }))
                .unwrap(),
            );
            pane.update(vcx, |p, cx| {
                p.composer_store.update(cx, |c, cx| {
                    c.prefs.temporary_by_default = true;
                    c.refresh_models(cx);
                })
            });
            stores
                .navigation
                .update(vcx, |n, cx| n.new_chat_in_folder("f1".into(), cx));
            vcx.run_until_parked();
            assert!(pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary));
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("Plan the trip".into(), vec![], window, cx)
            });
            vcx.run_until_parked();
            let sent = daemon.calls::<methods::TurnsSend>();
            assert_eq!(sent.len(), 1);
            assert_eq!(sent[0]["temporary"], true);
            assert_eq!(
                sent[0]["folderId"], "f1",
                "the folder's prompt and knowledge were left out"
            );
            assert_eq!(sent[0]["model"], "trip-model", "not the folder's model");
        }

        /// The model picker stays inside the pane as it is this frame (a
        /// narrow chat beside the side pane), not the window's width or a
        /// width measured before: hung from the title block (54) it would
        /// end at 374 in a 360 pt pane.
        #[gpui_kit::test]
        fn the_model_picker_is_clamped_by_this_frames_pane_width(cx: &mut TestAppContext) {
            let (_, _, pane, vcx) = bench(cx);
            vcx.simulate_resize(gpui_kit::size(gpui_kit::px(1000.), gpui_kit::px(700.)));
            vcx.update(|_, cx| {
                cx.set_global(crate::views::main_window::PaneWidth(360.));
            });
            pane.update_in(vcx, |p, window, cx| {
                p.composer.update(cx, |c, cx| c.toggle_picker(window, cx))
            });
            vcx.run_until_parked();
            vcx.update(|window, _| window.refresh());
            vcx.run_until_parked();
            let picker = vcx.debug_bounds("model-menu").expect("the picker is open");
            assert!(
                f32::from(picker.right()) <= 360. - 8. + 0.5,
                "the picker ends at {:?}, past the 360 pt pane",
                picker.right()
            );
        }

        /// The header's More › Temporary Chat in a new chat (it replaced the
        /// toolbar's clock): it flips this chat's temporary state whatever
        /// "temporary by default" says, and keeps the chat, its folder and
        /// its draft; it never opens another chat.
        #[gpui_kit::test]
        fn more_temporary_chat_toggles_this_new_chat_with_either_default(cx: &mut TestAppContext) {
            for default in [false, true] {
                let mut cx = cx.clone();
                let (daemon, stores, pane, vcx) = bench(&mut cx);
                daemon.returns::<methods::TurnsSend>(
                    serde_json::from_value(serde_json::json!({
                        "chatId": "c1", "userMessageId": "m1", "assistantMessageId": "a1"
                    }))
                    .unwrap(),
                );
                pane.update(vcx, |p, cx| {
                    p.composer_store.update(cx, |c, cx| {
                        c.prefs.temporary_by_default = default;
                        c.refresh_models(cx);
                    })
                });
                stores
                    .navigation
                    .update(vcx, |n, cx| n.new_chat_in_folder("f1".into(), cx));
                vcx.run_until_parked();
                assert_eq!(
                    pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary),
                    default
                );
                pane.update(vcx, |p, cx| p.toggle_temporary(cx));
                vcx.run_until_parked();
                assert_eq!(
                    pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary),
                    !default,
                    "default {default}: the item did not flip this chat"
                );
                pane.update_in(vcx, |p, window, cx| {
                    p.send_text("Plan the trip".into(), vec![], window, cx)
                });
                vcx.run_until_parked();
                let sent = daemon.calls::<methods::TurnsSend>();
                assert_eq!(sent.len(), 1, "default {default}");
                assert_eq!(sent[0]["temporary"], !default, "default {default}");
                assert_eq!(
                    sent[0]["folderId"], "f1",
                    "default {default}: the item left the folder's new chat"
                );
            }
        }

        /// The composer's Temporary switch on a folder's new chat keeps the
        /// folder and the Chat Settings saved on it.
        #[gpui_kit::test]
        fn the_temporary_switch_keeps_a_folders_new_chat_and_its_settings(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::ModelsList>(
                serde_json::from_value(serde_json::json!({
                    "models": [{"id": "m", "name": "M"}], "selectedId": "m"
                }))
                .unwrap(),
            );
            daemon.returns::<methods::TurnsSend>(
                serde_json::from_value(serde_json::json!({
                    "chatId": "local:t1", "userMessageId": "m1", "assistantMessageId": "a1"
                }))
                .unwrap(),
            );
            pane.update(vcx, |p, cx| {
                p.composer_store.update(cx, |c, cx| c.refresh_models(cx))
            });
            stores
                .navigation
                .update(vcx, |n, cx| n.new_chat_in_folder("f1".into(), cx));
            vcx.run_until_parked();
            let saved = serde_json::json!({"temperature": 0.3});
            pane.update(vcx, |p, cx| {
                p.composer_store
                    .update(cx, |c, cx| c.set_draft_params(saved.clone(), cx))
            });
            pane.update(vcx, |p, cx| {
                p.composer.update(cx, |_, cx| {
                    cx.emit(crate::views::chat::composer::ChatComposerEvent::Temporary(
                        true,
                    ))
                })
            });
            vcx.run_until_parked();
            assert!(pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary));
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("Plan the trip".into(), vec![], window, cx)
            });
            vcx.run_until_parked();
            let sent = daemon.calls::<methods::TurnsSend>();
            assert_eq!(sent.len(), 1);
            assert_eq!(sent[0]["temporary"], true);
            assert_eq!(sent[0]["folderId"], "f1", "the switch lost the folder");
            assert_eq!(
                sent[0]["chatParams"], saved,
                "the switch dropped the settings saved on this new chat"
            );
        }

        #[gpui_kit::test]
        fn a_first_send_from_one_folder_leaves_anothers_draft_alone(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::TurnsSend>(
                serde_json::from_value(serde_json::json!({
                    "chatId": "c1", "userMessageId": "m1", "assistantMessageId": "a1"
                }))
                .unwrap(),
            );
            let settings = serde_json::json!({"temperature": 0.3});
            stores
                .navigation
                .update(vcx, |n, cx| n.new_chat_in_folder("f1".into(), cx));
            vcx.run_until_parked();
            let held = daemon.hold::<methods::TurnsSend>();
            pane.update_in(vcx, |p, window, cx| {
                p.composer_store
                    .update(cx, |c, cx| c.set_draft_params(settings.clone(), cx));
                p.send_text("Plan the trip".into(), vec![], window, cx);
            });
            // Another folder's new chat, given the same settings, before
            // the first one is made.
            stores
                .navigation
                .update(vcx, |n, cx| n.new_chat_in_folder("f2".into(), cx));
            vcx.run_until_parked();
            pane.update(vcx, |p, cx| {
                p.composer_store
                    .update(cx, |c, cx| c.set_draft_params(settings.clone(), cx))
            });
            drop(held);
            vcx.run_until_parked();
            assert_eq!(
                stores
                    .navigation
                    .read_with(vcx, |n, _| n.new_chat_folder().map(str::to_string)),
                Some("f2".to_string()),
                "the chat made in Trips opened over the new chat in the other folder"
            );
            assert_eq!(
                pane.read_with(vcx, |p, cx| p.composer_store.read(cx).draft_params.clone()),
                settings,
                "the other folder's settings went with the first chat"
            );
        }

        #[gpui_kit::test]
        fn an_agreed_handoff_opens_a_kept_chat_with_its_message(cx: &mut TestAppContext) {
            let (_daemon, stores, pane, vcx) = bench(cx);
            pane.update(vcx, |p, cx| {
                p.composer_store
                    .update(cx, |c, _| c.prefs.temporary_by_default = true)
            });
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                p.composer
                    .update(cx, |c, cx| c.restore("Notes for chat A", window, cx));
                p.open_handoff(None, Some("Compare the two plans".into()), window, cx);
            });
            vcx.run_until_parked();
            assert_eq!(composer_text(&pane, vcx), "Compare the two plans");
            assert_eq!(
                stores
                    .navigation
                    .read_with(vcx, |n, _| n.selection().clone()),
                crate::stores::navigation::Selection::New { temporary: false }
            );
            assert!(
                !pane.read_with(vcx, |p, cx| p.composer.read(cx).temporary),
                "the handoff's chat started temporary"
            );
        }

        #[gpui_kit::test]
        fn a_handoff_settled_elsewhere_takes_its_question_away(cx: &mut TestAppContext) {
            let (_daemon, _stores, pane, vcx) = bench(cx);
            let closer = crate::shell::sheet::SheetCloser::default();
            pane.update(vcx, |p, _| {
                p.handoff_ask = Some(("r1".into(), closer.clone()))
            });
            let settled = |id: &str| {
                crate::stores::connection::ConnectionEvent::Daemon(Box::new(
                    conduit_protocol::Event::HandoffSettled(conduit_protocol::HandoffSettled {
                        request_id: id.into(),
                    }),
                ))
            };
            // Another request's settling leaves this one.
            pane.update(vcx, |p, cx| p.on_connection(&settled("r0"), cx));
            assert!(!closer.is_closed());
            pane.update(vcx, |p, cx| p.on_connection(&settled("r1"), cx));
            assert!(closer.is_closed(), "the settled question stayed up");
            assert!(pane.read_with(vcx, |p, _| p.handoff_ask.is_none()));
        }

        #[gpui_kit::test]
        fn a_replayed_handoff_is_asked_once_and_its_settling_closes_it(cx: &mut TestAppContext) {
            let (_daemon, _stores, pane, vcx) = bench(cx);
            let request = conduit_protocol::HandoffRequest {
                request_id: "r1".into(),
                chat_id: "chat-a".into(),
                model_id: "m2".into(),
                model_name: "Model Two".into(),
                prompt: String::new(),
            };
            let closer = crate::shell::sheet::SheetCloser::default();
            pane.update(vcx, |p, _| {
                p.handoff_ask = Some(("r1".into(), closer.clone()))
            });
            // Replayed twice (another window subscribed): still the one alert.
            pane.update(vcx, |p, cx| {
                assert!(!p.handoff_new("r1"));
                p.ask_handoff(request.clone(), cx);
                p.ask_handoff(request.clone(), cx);
            });
            let settled = crate::stores::connection::ConnectionEvent::Daemon(Box::new(
                conduit_protocol::Event::HandoffSettled(conduit_protocol::HandoffSettled {
                    request_id: "r1".into(),
                }),
            ));
            pane.update(vcx, |p, cx| p.on_connection(&settled, cx));
            assert!(closer.is_closed(), "settling left the alert up");
            // Replayed after it settled: never asked again.
            pane.update(vcx, |p, cx| {
                assert!(
                    !p.handoff_new("r1"),
                    "a settled request would be asked again"
                );
                p.ask_handoff(request, cx);
                assert!(p.handoff_ask.is_none());
                assert!(p.handoff_new("r2"));
            });
        }

        #[gpui_kit::test]
        fn a_handoff_answered_after_an_account_switch_opens_nothing(cx: &mut TestAppContext) {
            let (_daemon, stores, pane, vcx) = bench(cx);
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
            let scope = pane.read_with(vcx, |p, cx| p.composer_store.read(cx).scope());
            switch_account(&stores, vcx);
            let before = stores
                .navigation
                .read_with(vcx, |n, _| n.selection().clone());
            pane.update_in(vcx, |p, window, cx| {
                p.open_handoff_in(
                    scope,
                    None,
                    Some("Compare the two plans".into()),
                    window,
                    cx,
                )
            });
            vcx.run_until_parked();
            assert_eq!(
                stores
                    .navigation
                    .read_with(vcx, |n, _| n.selection().clone()),
                before,
                "the last account's handoff opened a chat"
            );
            assert!(composer_text(&pane, vcx).is_empty());
        }

        fn switch_account(stores: &Stores, vcx: &mut VisualTestContext) {
            stores.accounts.update(vcx, |a, cx| {
                a.adopt(
                    list(vec![
                        account("a", "Avery", false, true),
                        account("b", "Blake", true, true),
                    ]),
                    cx,
                )
            });
        }

        fn composer_text(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> String {
            pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx))
        }

        #[gpui_kit::test]
        fn a_first_send_failing_after_an_account_switch_gives_nothing_back(
            cx: &mut TestAppContext,
        ) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.on::<methods::TurnsSend>(|_| {
                Err(conduit_daemon::protocol::error("rpc.timeout", "slow"))
            });
            let held = daemon.hold::<methods::TurnsSend>();
            pane.update_in(vcx, |p, window, cx| {
                p.composer_store
                    .update(cx, |c, _| c.attachments.push(uploaded("a-plan.pdf")));
                p.send_text("For account A".into(), vec![], window, cx);
            });
            switch_account(&stores, vcx);
            vcx.run_until_parked();
            held.release();
            vcx.run_until_parked();
            assert!(attachment_names(&pane, vcx).is_empty());
            assert_eq!(composer_text(&pane, vcx), "");
        }

        /// Generate Message Pair takes the text at once: a chat opened
        /// meanwhile keeps its own words, and a refused pair gives the text
        /// back to the draft it came from.
        #[gpui_kit::test]
        fn a_message_pair_takes_its_text_at_once_and_gives_it_back_if_refused(
            cx: &mut TestAppContext,
        ) {
            let (daemon, stores, pane, vcx) = bench(cx);
            let mut chat = chat_a(serde_json::json!([
                {"id": "u1", "role": "user", "content": "Which beans first?", "timestampMs": 1},
                {"id": "a1", "role": "assistant", "content": "Runner beans.",
                    "timestampMs": 2, "model": "k"}
            ]));
            if let Some(d) = chat.chat.as_mut() {
                d.abilities.branch = true;
            }
            daemon.returns::<methods::ChatsGet>(chat);
            daemon.once::<methods::MessagesAddPair>(Err(conduit_daemon::protocol::error(
                "rpc.daemonUnavailable",
                "away",
            )));
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
            let set = |text: &str, pane: &Entity<ChatPane>, vcx: &mut VisualTestContext| {
                let text = text.to_string();
                pane.update_in(vcx, |p, window, cx| {
                    p.composer.update(cx, |c, cx| c.set_text(&text, window, cx))
                });
            };

            // Refused: the words come back.
            set("And the peas?", &pane, vcx);
            pane.update_in(vcx, |p, window, cx| {
                p.add_message_pair("And the peas?".into(), window, cx)
            });
            assert_eq!(
                composer_text(&pane, vcx),
                "",
                "the text stayed in the field"
            );
            vcx.run_until_parked();
            assert_eq!(composer_text(&pane, vcx), "And the peas?");

            // Taken while another chat opens: that chat's words stay.
            let held = daemon.hold::<methods::MessagesAddPair>();
            daemon.returns::<methods::MessagesAddPair>(conduit_protocol::MessagePairAdded {
                question_id: "u2".into(),
                answer_id: "a2".into(),
                chat: None,
            });
            pane.update_in(vcx, |p, window, cx| {
                p.add_message_pair("And the peas?".into(), window, cx)
            });
            stores.navigation.update(vcx, |n, cx| n.open("chat-b", cx));
            vcx.run_until_parked();
            set("And the peas?", &pane, vcx);
            held.release();
            vcx.run_until_parked();
            assert_eq!(
                composer_text(&pane, vcx),
                "And the peas?",
                "another chat's words went"
            );

            // The chat opened next has not heard its own models yet: no pair
            // names the last chat's, and the words stay in the field.
            let models = daemon.hold::<methods::ModelsList>();
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
            set("And the leeks?", &pane, vcx);
            let asked = daemon.calls::<methods::MessagesAddPair>().len();
            pane.update_in(vcx, |p, window, cx| {
                p.add_message_pair("And the leeks?".into(), window, cx)
            });
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::MessagesAddPair>().len(),
                asked,
                "a pair went out before the chat's own models answered"
            );
            assert_eq!(composer_text(&pane, vcx), "And the leeks?");
            models.release();
        }

        /// `chat-a` holding `messages` (JSON), as the daemon answers it.
        /// Find reopened on a kept query reveals its match below the Find
        /// bar, not below the header alone: the bar's inset is in place
        /// before the match is revealed. (A unique question near the top of
        /// a long chat; Find closed; scrolled to the end; Find reopened.)
        #[gpui_kit::test]
        fn find_reopened_on_a_kept_query_reveals_below_the_bar(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            vcx.simulate_resize(gpui_kit::size(gpui_kit::px(1000.), gpui_kit::px(600.)));
            vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
            let mut messages = vec![];
            for i in 0..40 {
                messages.push(serde_json::json!({"id": format!("u{i}"), "role": "user",
                    "content": format!("Question {i}?"), "timestampMs": 2 * i + 1}));
                messages.push(
                    serde_json::json!({"id": format!("a{i}"), "role": "assistant",
                    "content": format!("Answer {i} of many, long enough to take a line."),
                    "timestampMs": 2 * i + 2, "model": "k"}),
                );
            }
            daemon.returns::<methods::ChatsGet>(chat_a(serde_json::Value::Array(messages)));
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
            let redraw = |vcx: &mut VisualTestContext| {
                for _ in 0..3 {
                    vcx.update(|window, _| window.refresh());
                    vcx.run_until_parked();
                }
            };
            redraw(vcx);
            let transcript =
                pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().transcript.clone());
            let list = transcript.read_with(vcx, |t, _| t.list_state().clone());
            pane.update_in(vcx, |p, window, cx| {
                p.open_find(window, cx);
                p.find_input
                    .update(cx, |s, cx| s.set_value("Question 3?", window, cx));
            });
            redraw(vcx);
            pane.update_in(vcx, |p, window, cx| p.close_find(window, cx));
            redraw(vcx);
            let end = transcript.read_with(vcx, |t, _| t.list_state().item_count());
            list.scroll_to(gpui_kit::ListOffset {
                item_ix: end,
                offset_in_item: gpui_kit::px(0.),
            });
            redraw(vcx);
            pane.update_in(vcx, |p, window, cx| p.open_find(window, cx));
            redraw(vcx);
            let inset = transcript.read_with(vcx, |t, _| t.top_inset());
            // Row 6 is "Question 3?"; `bounds_for_item` leaves the list's
            // top padding (the inset) out.
            let status = transcript.read_with(vcx, |t, _| t.find_status());
            let Some(row) = list.bounds_for_item(6) else {
                panic!(
                    "the match's row is not in view: scrolled to {:?}, find {status:?}, {end} rows",
                    list.logical_scroll_top()
                );
            };
            let top = f32::from(row.top()) + inset;
            let header = conduit_components::views::shell::header::height_for(
                &vcx.update(|_, cx| conduit_components::ActiveConduitTheme::conduit(&*cx).metrics),
            );
            assert!(
                top >= header + super::super::FIND_BAR_HEIGHT - 0.5,
                "the match's row at {top}, under the Find bar (it ends at {})",
                header + super::super::FIND_BAR_HEIGHT
            );
        }

        fn chat_a(messages: serde_json::Value) -> conduit_protocol::ChatResult {
            serde_json::from_value(serde_json::json!({"chat": {
                "summary": {"id": "chat-a", "title": "Seed order", "updatedAtMs": 1,
                    "pinned": false, "archived": false, "tags": [], "shared": false,
                    "readOnly": false},
                "messages": messages,
                "readOnly": false
            }}))
            .unwrap()
        }

        /// A question and its answer, waiting to go out as `queued` says.
        fn queued_chat(queued: serde_json::Value) -> conduit_protocol::ChatResult {
            chat_a(serde_json::json!([
                {"id": "u1", "role": "user", "content": "Which beans first?", "timestampMs": 1},
                {"id": "a1", "role": "assistant", "content": "", "timestampMs": 2,
                    "model": "k", "streaming": true, "queued": queued}
            ]))
        }

        /// How many announcements so far say `words`.
        fn heard(words: &str, vcx: &mut VisualTestContext) -> usize {
            vcx.update(|_, cx| conduit_components::announce::AnnouncementLog::texts(cx))
                .iter()
                .filter(|t| t.contains(words))
                .count()
        }

        /// Auto-Copy Response and Auto-Playback Response (the account's
        /// Interface settings): the answer that just finished in the open
        /// chat is copied and read aloud.
        #[gpui_kit::test]
        fn a_finished_answer_is_copied_and_read_aloud_as_the_account_asks(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::SettingsInterface>(conduit_protocol::InterfaceSettingsDto {
                available: true,
                response_auto_copy: true,
                response_auto_playback: true,
                ..Default::default()
            });
            vcx.update(|_, cx| {
                stores.interface.update(cx, |s, cx| s.refresh(cx));
                crate::install_state_for_test(stores.clone(), cx);
            });
            daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
                {"id": "u1", "role": "user", "content": "Which beans first?", "timestampMs": 1},
                {"id": "a1", "role": "assistant", "content": "Broad", "timestampMs": 2,
                    "model": "k", "streaming": true}
            ])));
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
            assert!(daemon.calls::<methods::SpeechToggle>().is_empty());
            // The stored copy is still behind when the turn completes: what
            // is copied and read is the answer as the turn ended.
            let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
            store.update(vcx, |s, cx| {
                s.on_event(
                    &conduit_protocol::Event::TurnStarted(conduit_protocol::TurnStarted {
                        companion_ids: vec![],
                        chat_id: "chat-a".into(),
                        message_id: "a1".into(),
                        model: "k".into(),
                    }),
                    cx,
                );
                s.on_event(
                    &conduit_protocol::Event::TurnBlocks(conduit_protocol::TurnBlocks {
                        artifacts: vec![],
                        chat_id: "chat-a".into(),
                        message_id: "a1".into(),
                        blocks: vec![conduit_protocol::MessageBlockDto {
                            markdown: Some("Broad beans go in first.".into()),
                            ..crate::stores::chat::empty_block(
                                conduit_protocol::MessageBlockKind::Text,
                            )
                        }],
                        tasks: None,
                        change: None,
                    }),
                    cx,
                );
                s.on_event(
                    &conduit_protocol::Event::TurnCompleted(conduit_protocol::TurnCompleted {
                        chat_id: "chat-a".into(),
                        message_id: "a1".into(),
                        text: "Broad beans go in first.".into(),
                        reasoning: None,
                        usage: None,
                    }),
                    cx,
                );
            });
            vcx.run_until_parked();
            assert_eq!(
                vcx.read_from_clipboard().and_then(|c| c.text()).as_deref(),
                Some("Broad beans go in first.")
            );
            // Read aloud reads the answer by its id in the stored copy: it
            // waits until that copy has it.
            assert!(
                daemon.calls::<methods::SpeechToggle>().is_empty(),
                "read aloud before the stored copy had the answer"
            );
            daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
                {"id": "u1", "role": "user", "content": "Which beans first?", "timestampMs": 1},
                {"id": "a1", "role": "assistant", "content": "Broad beans go in first.",
                    "timestampMs": 2, "model": "k"}
            ])));
            store.update(vcx, |s, cx| s.fetch(cx));
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::SpeechToggle>(),
                vec![serde_json::json!({"chatId": "chat-a", "messageId": "a1"})]
            );
        }

        /// Auto-Playback Response on, and `chat-a` open holding `messages`;
        /// the open chat's store.
        fn auto_playback(
            cx: &mut TestAppContext,
            messages: serde_json::Value,
        ) -> (
            FakeDaemon,
            Stores,
            Entity<ChatPane>,
            &mut VisualTestContext,
            Entity<crate::stores::chat::ChatStore>,
        ) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::SpeechGet>(reading(0, None));
            playback_switch(true, &daemon, &stores, vcx);
            vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
            daemon.returns::<methods::ChatsGet>(chat_a(messages));
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
            let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
            (daemon, stores, pane, vcx, store)
        }

        fn playback_switch(
            on: bool,
            daemon: &FakeDaemon,
            stores: &Stores,
            vcx: &mut VisualTestContext,
        ) {
            daemon.returns::<methods::SettingsInterface>(conduit_protocol::InterfaceSettingsDto {
                available: true,
                response_auto_playback: on,
                ..Default::default()
            });
            stores.interface.update(vcx, |s, cx| s.refresh(cx));
            vcx.run_until_parked();
        }

        /// Reading `n` of the daemon: answer `id` of `chat-a` being read,
        /// or nothing.
        fn reading(n: i64, id: Option<&str>) -> conduit_protocol::SpeechState {
            conduit_protocol::SpeechState {
                progress: conduit_protocol::SpeechProgress {
                    status: if id.is_some() {
                        conduit_protocol::SpeechStatus::Speaking
                    } else {
                        conduit_protocol::SpeechStatus::Idle
                    },
                    reading: n,
                    chat_id: id.map(|_| "chat-a".into()),
                    message_id: id.map(Into::into),
                    ..Default::default()
                },
                sentences: vec![],
            }
        }

        /// The daemon's reading is now `state`, as a window that asks sees.
        fn speech_is(
            state: conduit_protocol::SpeechState,
            daemon: &FakeDaemon,
            stores: &Stores,
            vcx: &mut VisualTestContext,
        ) {
            daemon.returns::<methods::SpeechGet>(state);
            stores.speech.update(vcx, |s, cx| s.refresh(cx));
            vcx.run_until_parked();
        }

        /// The answers read aloud so far, by id.
        fn read_aloud(daemon: &FakeDaemon) -> Vec<String> {
            daemon
                .calls::<methods::SpeechToggle>()
                .iter()
                .map(|c| c["messageId"].as_str().unwrap().to_string())
                .collect()
        }

        /// This window's turn for `id` (with the comparison's `companions`)
        /// starts and `id` completes with `text`.
        fn turn_ends(
            store: &Entity<crate::stores::chat::ChatStore>,
            id: &str,
            companions: &[&str],
            text: &str,
            vcx: &mut VisualTestContext,
        ) {
            store.update(vcx, |s, cx| {
                s.on_event(
                    &conduit_protocol::Event::TurnStarted(conduit_protocol::TurnStarted {
                        companion_ids: companions.iter().map(|c| c.to_string()).collect(),
                        chat_id: "chat-a".into(),
                        message_id: id.into(),
                        model: "k".into(),
                    }),
                    cx,
                );
            });
            completes(store, id, text, vcx);
        }

        fn completes(
            store: &Entity<crate::stores::chat::ChatStore>,
            id: &str,
            text: &str,
            vcx: &mut VisualTestContext,
        ) {
            store.update(vcx, |s, cx| {
                s.on_event(
                    &conduit_protocol::Event::TurnCompleted(conduit_protocol::TurnCompleted {
                        chat_id: "chat-a".into(),
                        message_id: id.into(),
                        text: text.into(),
                        reasoning: None,
                        usage: None,
                    }),
                    cx,
                );
            });
            vcx.run_until_parked();
        }

        fn answered(id: &str, text: &str, at: i64) -> serde_json::Value {
            serde_json::json!({"id": id, "role": "assistant", "content": text,
                "timestampMs": at, "model": "k"})
        }

        fn asked(id: &str, at: i64) -> serde_json::Value {
            serde_json::json!({"id": id, "role": "user", "content": "And then?", "timestampMs": at})
        }

        /// An answer that finishes while another is still being started is
        /// read after it, not instead of it: a second start would replace
        /// the first before it is heard.
        #[gpui_kit::test]
        fn an_answer_waits_for_the_reading_being_started(cx: &mut TestAppContext) {
            let (daemon, stores, _pane, vcx, store) = auto_playback(
                cx,
                serde_json::json!([
                    asked("u1", 1),
                    answered("a1", "Broad beans.", 2),
                    asked("u2", 3),
                    answered("a2", "Then runners.", 4)
                ]),
            );
            daemon.returns::<methods::SpeechToggle>(reading(1, Some("a1")));
            let starting = daemon.hold::<methods::SpeechToggle>();
            turn_ends(&store, "a1", &[], "Broad beans.", vcx);
            turn_ends(&store, "a2", &[], "Then runners.", vcx);
            assert_eq!(read_aloud(&daemon), ["a1"]);
            starting.release();
            vcx.run_until_parked();
            assert_eq!(read_aloud(&daemon), ["a1"], "read over the first");
            // The answer that finished while one was read is read after it.
            daemon.returns::<methods::SpeechToggle>(reading(2, Some("a2")));
            speech_is(reading(1, None), &daemon, &stores, vcx);
            assert_eq!(read_aloud(&daemon), ["a1", "a2"]);
        }

        /// An answer deleted while it waited is not read, and does not hold
        /// up the answers after it.
        #[gpui_kit::test]
        fn a_deleted_answer_does_not_hold_up_the_next(cx: &mut TestAppContext) {
            let (daemon, stores, _pane, vcx, store) = auto_playback(
                cx,
                serde_json::json!([asked("u1", 1), answered("a1", "Broad beans.", 2)]),
            );
            speech_is(reading(1, Some("a0")), &daemon, &stores, vcx);
            turn_ends(&store, "a1", &[], "Broad beans.", vcx);
            // a1 goes; a2 is asked and answered.
            daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
                asked("u2", 3),
                answered("a2", "Then runners.", 4)
            ])));
            store.update(vcx, |s, cx| s.fetch(cx));
            vcx.run_until_parked();
            turn_ends(&store, "a2", &[], "Then runners.", vcx);
            daemon.returns::<methods::SpeechToggle>(reading(2, Some("a2")));
            speech_is(reading(1, None), &daemon, &stores, vcx);
            assert_eq!(read_aloud(&daemon), ["a2"]);
        }

        /// A comparison's other answer is stored as a version of the first:
        /// it is read from there, and the answers after it still are.
        #[gpui_kit::test]
        fn a_comparisons_other_answer_is_read_from_its_version(cx: &mut TestAppContext) {
            let (daemon, _stores, pane, vcx, store) = auto_playback(
                cx,
                serde_json::json!([asked("u1", 1), answered("a1", "Broad beans.", 2)]),
            );
            daemon.returns::<methods::TurnsSend>(
                serde_json::from_value(serde_json::json!({
                    "chatId": "chat-a", "userMessageId": "u2", "assistantMessageId": "a2"
                }))
                .unwrap(),
            );
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("Which beans next?".into(), vec![], window, cx)
            });
            vcx.run_until_parked();
            daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
                asked("u1", 1), answered("a1", "Broad beans.", 2),
                asked("u2", 3),
                {"id": "a2", "role": "assistant", "content": "Runners.", "timestampMs": 4,
                    "model": "k", "versions": [
                        {"id": "b2", "content": "French beans.", "timestampMs": 4, "model": "k"}
                    ]}
            ])));
            // Each reading answers at once and has ended by the next.
            daemon.returns::<methods::SpeechToggle>(reading(0, None));
            turn_ends(&store, "a2", &["b2"], "Runners.", vcx);
            completes(&store, "b2", "French beans.", vcx);
            assert_eq!(read_aloud(&daemon), ["a2", "b2"]);
        }

        /// Turning Auto-Playback off drops the answers waiting to be read.
        #[gpui_kit::test]
        fn turning_auto_playback_off_drops_what_waits(cx: &mut TestAppContext) {
            let (daemon, stores, _pane, vcx, store) = auto_playback(
                cx,
                serde_json::json!([asked("u1", 1), answered("a1", "Broad beans.", 2)]),
            );
            speech_is(reading(1, Some("a0")), &daemon, &stores, vcx);
            turn_ends(&store, "a1", &[], "Broad beans.", vcx);
            playback_switch(false, &daemon, &stores, vcx);
            daemon.returns::<methods::SpeechToggle>(reading(2, Some("a1")));
            speech_is(reading(1, None), &daemon, &stores, vcx);
            assert!(read_aloud(&daemon).is_empty(), "{:?}", read_aloud(&daemon));
        }

        /// An answer whose stored copy stays short of what it finished with
        /// is not read: read aloud reads the stored copy, and would say only
        /// the beginning.
        #[gpui_kit::test]
        fn an_answer_stored_short_is_not_read_in_part(cx: &mut TestAppContext) {
            let (daemon, _stores, _pane, vcx, store) = auto_playback(
                cx,
                serde_json::json!([asked("u1", 1), answered("a1", "Broad", 2)]),
            );
            daemon.returns::<methods::SpeechToggle>(reading(1, Some("a1")));
            turn_ends(&store, "a1", &[], "Broad beans go in first.", vcx);
            // The stored copy is fetched again a few times, and stays short.
            for _ in 0..20 {
                vcx.executor()
                    .advance_clock(std::time::Duration::from_secs(1));
                vcx.run_until_parked();
            }
            assert!(
                store.read_with(vcx, |s, _| s.live.is_none()),
                "the overlay is still shown"
            );
            assert!(read_aloud(&daemon).is_empty(), "{:?}", read_aloud(&daemon));
        }

        /// What Auto-Copy acted on in a chat is let go once no window has
        /// the chat open: told again after that, an answer is copied again.
        #[gpui_kit::test]
        fn a_chat_no_window_shows_lets_go_of_what_was_acted_on(cx: &mut TestAppContext) {
            let (daemon, stores, _pane, vcx) = bench(cx);
            daemon.returns::<methods::SettingsInterface>(conduit_protocol::InterfaceSettingsDto {
                available: true,
                response_auto_copy: true,
                ..Default::default()
            });
            stores.interface.update(vcx, |s, cx| s.refresh(cx));
            vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
            daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
                asked("u1", 1),
                answered("a1", "Broad beans.", 2)
            ])));
            let open = |vcx: &mut VisualTestContext, id: &str| {
                stores.navigation.update(vcx, |n, cx| n.open(id, cx));
                vcx.run_until_parked();
                _pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone())
            };
            let store = open(vcx, "chat-a");
            turn_ends(&store, "a1", &[], "Broad beans.", vcx);
            vcx.write_to_clipboard(gpui_kit::ClipboardItem::new_string("Something else".into()));
            drop(store);

            open(vcx, "chat-b");
            let store = open(vcx, "chat-a");
            turn_ends(&store, "a1", &[], "Broad beans.", vcx);
            assert_eq!(
                vcx.read_from_clipboard().and_then(|c| c.text()).as_deref(),
                Some("Broad beans.")
            );
        }

        /// What Auto-Copy acted on follows a chat saved under a new id: told
        /// again under that id, an answer is not acted on twice, and it is
        /// let go under that id once no window has it open.
        #[gpui_kit::test]
        fn a_saved_chats_acted_answers_follow_it_to_its_new_id(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::SettingsInterface>(conduit_protocol::InterfaceSettingsDto {
                available: true,
                response_auto_copy: true,
                ..Default::default()
            });
            stores.interface.update(vcx, |s, cx| s.refresh(cx));
            vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
            daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([asked("u1", 1)])));
            let open = |vcx: &mut VisualTestContext, id: &str| {
                stores.navigation.update(vcx, |n, cx| n.open(id, cx));
                vcx.run_until_parked();
                pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone())
            };
            let finishes = |store: &Entity<crate::stores::chat::ChatStore>,
                            chat: &str,
                            vcx: &mut VisualTestContext| {
                store.update(vcx, |s, cx| {
                    for event in [
                        conduit_protocol::Event::TurnStarted(conduit_protocol::TurnStarted {
                            companion_ids: vec![],
                            chat_id: chat.into(),
                            message_id: "a1".into(),
                            model: "k".into(),
                        }),
                        conduit_protocol::Event::TurnCompleted(conduit_protocol::TurnCompleted {
                            chat_id: chat.into(),
                            message_id: "a1".into(),
                            text: "Broad beans.".into(),
                            reasoning: None,
                            usage: None,
                        }),
                    ] {
                        s.on_event(&event, cx);
                    }
                });
                vcx.run_until_parked();
            };
            let clipboard =
                |vcx: &mut VisualTestContext| vcx.read_from_clipboard().and_then(|c| c.text());
            let sentinel = |vcx: &mut VisualTestContext| {
                vcx.write_to_clipboard(gpui_kit::ClipboardItem::new_string("Something else".into()))
            };
            let store = open(vcx, "chat-a");
            finishes(&store, "chat-a", vcx);
            assert_eq!(clipboard(vcx).as_deref(), Some("Broad beans."));
            sentinel(vcx);
            store.update(vcx, |s, cx| s.remap("chat-a", "chat-b", cx));
            finishes(&store, "chat-b", vcx);
            assert_eq!(
                clipboard(vcx).as_deref(),
                Some("Something else"),
                "acted on again under the new id"
            );
            drop(store);

            open(vcx, "chat-c");
            let store = open(vcx, "chat-b");
            finishes(&store, "chat-b", vcx);
            assert_eq!(clipboard(vcx).as_deref(), Some("Broad beans."));
        }

        /// An answer waiting for Auto-Playback in a chat left and opened
        /// again is not queued a second time when its finish is told again.
        #[gpui_kit::test]
        fn an_answer_waiting_is_not_queued_twice_after_its_chat_is_reopened(
            cx: &mut TestAppContext,
        ) {
            let (daemon, stores, pane, vcx, store) = auto_playback(
                cx,
                serde_json::json!([asked("u1", 1), answered("a1", "Broad beans.", 2)]),
            );
            speech_is(reading(1, Some("a0")), &daemon, &stores, vcx);
            turn_ends(&store, "a1", &[], "Broad beans.", vcx);
            drop(store);
            stores.navigation.update(vcx, |n, cx| n.open("chat-b", cx));
            vcx.run_until_parked();
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
            let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
            turn_ends(&store, "a1", &[], "Broad beans.", vcx);
            // Each reading answers at once and has ended by the next.
            daemon.returns::<methods::SpeechToggle>(reading(0, None));
            speech_is(reading(1, None), &daemon, &stores, vcx);
            assert_eq!(read_aloud(&daemon), ["a1"]);
        }

        /// A branch switch refused while a finished answer's read is out
        /// leaves that read counting: the answer is still read once it
        /// answers, after the next turn has started.
        #[gpui_kit::test]
        fn a_refused_branch_switch_keeps_a_finished_answers_read(cx: &mut TestAppContext) {
            let (daemon, _stores, _pane, vcx, store) = auto_playback(
                cx,
                serde_json::json!([asked("u1", 1), answered("a1", "Broad", 2)]),
            );
            daemon.returns::<methods::SpeechToggle>(reading(1, Some("a1")));
            daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
                asked("u1", 1),
                answered("a1", "Broad beans go in first.", 2),
                asked("u2", 3)
            ])));
            let read = daemon.hold::<methods::ChatsGet>();
            turn_ends(&store, "a1", &[], "Broad beans go in first.", vcx);
            daemon.once::<methods::ChatsSetCurrent>(Err(conduit_protocol::RpcError::internal(
                "the branch is gone",
            )));
            store.update(vcx, |s, cx| s.set_current("u1", None, cx).detach());
            vcx.run_until_parked();
            store.update(vcx, |s, cx| {
                s.on_event(
                    &conduit_protocol::Event::TurnStarted(conduit_protocol::TurnStarted {
                        companion_ids: vec![],
                        chat_id: "chat-a".into(),
                        message_id: "a2".into(),
                        model: "k".into(),
                    }),
                    cx,
                );
            });
            vcx.run_until_parked();
            read.release();
            vcx.run_until_parked();
            assert_eq!(read_aloud(&daemon), ["a1"]);
        }

        /// A comparison's other answer waits for the read after its end
        /// too, when the next turn starts first.
        #[gpui_kit::test]
        fn a_comparisons_other_answer_waits_for_its_read_past_the_next_turn(
            cx: &mut TestAppContext,
        ) {
            let (daemon, _stores, pane, vcx, store) = auto_playback(
                cx,
                serde_json::json!([asked("u1", 1), answered("a1", "Broad beans.", 2)]),
            );
            daemon.returns::<methods::TurnsSend>(
                serde_json::from_value(serde_json::json!({
                    "chatId": "chat-a", "userMessageId": "u2", "assistantMessageId": "a2"
                }))
                .unwrap(),
            );
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("Which beans next?".into(), vec![], window, cx)
            });
            vcx.run_until_parked();
            let stored = |b2: &str| {
                chat_a(serde_json::json!([
                    asked("u1", 1), answered("a1", "Broad beans.", 2),
                    asked("u2", 3),
                    {"id": "a2", "role": "assistant", "content": "Runners.", "timestampMs": 4,
                        "model": "k", "versions": [
                            {"id": "b2", "content": b2, "timestampMs": 4, "model": "k"}
                        ]}
                ]))
            };
            daemon.returns::<methods::ChatsGet>(stored("French"));
            daemon.returns::<methods::SpeechToggle>(reading(0, None));
            turn_ends(&store, "a2", &["b2"], "Runners.", vcx);
            // The read after b2's end finds all of it, but answers only once
            // the next turn has started.
            daemon.returns::<methods::ChatsGet>(stored("French beans, then peas."));
            let read = daemon.hold::<methods::ChatsGet>();
            completes(&store, "b2", "French beans, then peas.", vcx);
            store.update(vcx, |s, cx| {
                s.on_event(
                    &conduit_protocol::Event::TurnStarted(conduit_protocol::TurnStarted {
                        companion_ids: vec![],
                        chat_id: "chat-a".into(),
                        message_id: "a3".into(),
                        model: "k".into(),
                    }),
                    cx,
                );
            });
            vcx.run_until_parked();
            read.release();
            vcx.run_until_parked();
            assert_eq!(read_aloud(&daemon), ["a2", "b2"]);
        }

        /// An answer that finished waits for the read that follows its end,
        /// even when the next turn starts first and takes its overlay: the
        /// stored copy until then is the one saved mid-stream.
        #[gpui_kit::test]
        fn a_finished_answer_waits_for_its_read_past_the_next_turn(cx: &mut TestAppContext) {
            let (daemon, _stores, _pane, vcx, store) = auto_playback(
                cx,
                serde_json::json!([asked("u1", 1), answered("a1", "Broad", 2)]),
            );
            daemon.returns::<methods::SpeechToggle>(reading(1, Some("a1")));
            // The read after a1's end finds all of it, but answers only
            // once a2 has started.
            daemon.returns::<methods::ChatsGet>(chat_a(serde_json::json!([
                asked("u1", 1),
                answered("a1", "Broad beans go in first.", 2),
                asked("u2", 3)
            ])));
            let read = daemon.hold::<methods::ChatsGet>();
            turn_ends(&store, "a1", &[], "Broad beans go in first.", vcx);
            store.update(vcx, |s, cx| {
                s.on_event(
                    &conduit_protocol::Event::TurnStarted(conduit_protocol::TurnStarted {
                        companion_ids: vec![],
                        chat_id: "chat-a".into(),
                        message_id: "a2".into(),
                        model: "k".into(),
                    }),
                    cx,
                );
            });
            vcx.run_until_parked();
            read.release();
            vcx.run_until_parked();
            assert_eq!(read_aloud(&daemon), ["a1"]);
        }

        /// A send that waits for the network says so to a screen reader as
        /// its answer's banner shows (A-B3: NVDA and Orca said nothing).
        #[gpui_kit::test]
        fn an_answer_queued_offline_is_announced(cx: &mut TestAppContext) {
            let (daemon, stores, _pane, vcx) = bench(cx);
            vcx.update(|_, cx| conduit_components::announce::AnnouncementLog::install(cx));
            daemon.returns::<methods::ChatsGet>(queued_chat(serde_json::json!({"offline": true})));
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
            let l10n = crate::l10n::L10n::new("en");
            assert_eq!(heard(&l10n.chat_queued_offline_title(), vcx), 1);
        }

        /// A queued answer scrolled out of view and back is not heard again:
        /// its banner comes back, but nothing about it changed.
        #[gpui_kit::test]
        fn a_queued_answer_scrolled_away_and_back_is_heard_once(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            vcx.simulate_resize(gpui_kit::size(gpui_kit::px(800.), gpui_kit::px(600.)));
            vcx.update(|_, cx| conduit_components::announce::AnnouncementLog::install(cx));
            let long = "Beans need room to climb, so give each row a trellis. ".repeat(14);
            let mut messages: Vec<serde_json::Value> = (0..30)
                .flat_map(|i| {
                    [
                        serde_json::json!({"id": format!("u{i}"), "role": "user",
                            "content": format!("Row {i}: {long}"), "timestampMs": 2 * i}),
                        serde_json::json!({"id": format!("a{i}"), "role": "assistant",
                            "content": "", "timestampMs": 2 * i + 1, "model": "k"}),
                    ]
                })
                .collect();
            messages.push(serde_json::json!({"id": "u99", "role": "user",
                "content": "And the peas?", "timestampMs": 100}));
            messages.push(
                serde_json::json!({"id": "a99", "role": "assistant", "content": "",
                "timestampMs": 101, "model": "k", "streaming": true,
                "queued": {"offline": true}}),
            );
            daemon.returns::<methods::ChatsGet>(chat_a(serde_json::Value::Array(messages)));
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
            let l10n = crate::l10n::L10n::new("en");
            let words = l10n.chat_queued_offline_title();
            assert_eq!(heard(&words, vcx), 1, "not heard as it showed");
            let transcript =
                pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().transcript.clone());
            transcript.update(vcx, |t, cx| {
                t.stop_following();
                t.list_state().scroll_to(gpui_kit::ListOffset {
                    item_ix: 0,
                    offset_in_item: gpui_kit::px(0.),
                });
                cx.notify();
            });
            vcx.run_until_parked();
            transcript.update(vcx, |t, cx| t.scroll_to_end(cx));
            vcx.run_until_parked();
            assert_eq!(heard(&words, vcx), 1, "heard again after scrolling back");
        }

        /// A queued answer whose send fails, which a refresh of the stored
        /// chat brings, is heard failing once, in its banner's words.
        #[gpui_kit::test]
        fn a_queued_answer_that_fails_on_a_refresh_is_heard_once(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            vcx.update(|_, cx| conduit_components::announce::AnnouncementLog::install(cx));
            daemon.returns::<methods::ChatsGet>(queued_chat(serde_json::json!({})));
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
            let l10n = crate::l10n::L10n::new("en");
            assert_eq!(heard(&l10n.chat_queued_pending_title(), vcx), 1);
            daemon.returns::<methods::ChatsGet>(queued_chat(
                serde_json::json!({"failed": true, "error": "The provider is busy."}),
            ));
            let store = pane.read_with(vcx, |p, _| p.chat.as_ref().unwrap().store.clone());
            let refresh = |vcx: &mut VisualTestContext| {
                store.update(vcx, |s, cx| {
                    s.on_event(
                        &conduit_protocol::Event::ChatsChanged(conduit_protocol::ChatsChanged {
                            chat_id: Some("chat-a".into()),
                        }),
                        cx,
                    )
                });
                vcx.run_until_parked();
            };
            refresh(vcx);
            assert_eq!(
                heard(&l10n.chat_queued_failed_title(), vcx),
                1,
                "the failure"
            );
            refresh(vcx);
            assert_eq!(
                heard(&l10n.chat_queued_failed_title(), vcx),
                1,
                "told twice"
            );
            assert_eq!(heard(&l10n.chat_queued_pending_title(), vcx), 1);
        }

        #[gpui_kit::test]
        fn a_send_in_a_chat_failing_after_an_account_switch_gives_nothing_back(
            cx: &mut TestAppContext,
        ) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::ChatsGet>(
                serde_json::from_value(serde_json::json!({"chat": {
                    "summary": {"id": "chat-a", "title": "A chat", "updatedAtMs": 1,
                        "pinned": false, "archived": false, "tags": [], "shared": false,
                        "readOnly": false},
                    "messages": [], "readOnly": false
                }}))
                .unwrap(),
            );
            daemon.on::<methods::TurnsSend>(|_| {
                Err(conduit_daemon::protocol::error("rpc.timeout", "slow"))
            });
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
            assert!(pane.read_with(vcx, |p, _| p.chat.is_some()));
            let held = daemon.hold::<methods::TurnsSend>();
            pane.update_in(vcx, |p, window, cx| {
                p.composer_store
                    .update(cx, |c, _| c.attachments.push(uploaded("a-notes.md")));
                p.send_text("Also for A".into(), vec![], window, cx);
            });
            switch_account(&stores, vcx);
            vcx.run_until_parked();
            held.release();
            vcx.run_until_parked();
            assert!(attachment_names(&pane, vcx).is_empty());
            assert_eq!(composer_text(&pane, vcx), "");
        }

        #[gpui_kit::test]
        fn a_first_send_makes_the_new_chat_the_drafts_owner(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::TurnsSend>(
                serde_json::from_value(serde_json::json!({
                    "chatId": "chat-new",
                    "userMessageId": "m",
                    "assistantMessageId": "a",
                }))
                .unwrap(),
            );
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("Hello".into(), vec![], window, cx)
            });
            vcx.run_until_parked();
            assert_eq!(
                stores
                    .navigation
                    .read_with(vcx, |n, _| n.selected_chat().map(String::from)),
                Some("chat-new".to_string())
            );
            let key = pane.read_with(vcx, |p, cx| p.composer_store.read(cx).draft_key().cloned());
            assert_eq!(
                key.and_then(|k| k.chat_id),
                Some("chat-new".to_string()),
                "a follow-up typed now is kept as the new chat's draft"
            );
        }

        /// A Hermes chat's commands: a side question that fails after
        /// another chat opened goes back to no one's draft, and `/queue`
        /// sends its words as typed, even when they read as a command.
        #[gpui_kit::test]
        fn hermes_commands_keep_to_their_chat_and_queued_words_go_as_typed(
            cx: &mut TestAppContext,
        ) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.on::<methods::HermesCatalog>(|_| {
                Ok(serde_json::json!({"commands": [
                    {"name": "btw", "action": "btw"},
                    {"name": "queue", "action": "queue"},
                    {"name": "stop", "action": "stop"},
                    {"name": "rollback", "action": "rollback"},
                ]}))
            });
            daemon.on::<methods::HermesWorkAsk>(|_| {
                Err(conduit_daemon::RpcError::new(
                    conduit_protocol::ErrorCode::InvalidParams,
                ))
            });
            stores
                .navigation
                .update(vcx, |n, cx| n.open("local:hermes_s1", cx));
            vcx.run_until_parked();
            let asked = daemon.hold::<methods::HermesWorkAsk>();
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("/btw Which day had the museum?".into(), vec![], window, cx)
            });
            vcx.run_until_parked();
            assert_eq!(daemon.calls::<methods::HermesWorkAsk>().len(), 1);
            stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
            vcx.run_until_parked();
            drop(asked);
            vcx.run_until_parked();
            assert_eq!(
                pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx)),
                "",
                "the failed question stays out of the chat opened since"
            );

            daemon.returns::<methods::TurnsSend>(
                serde_json::from_value(serde_json::json!({
                    "chatId": "local:hermes_s1",
                    "userMessageId": "m",
                    "assistantMessageId": "a",
                }))
                .unwrap(),
            );
            stores
                .navigation
                .update(vcx, |n, cx| n.open("local:hermes_s1", cx));
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("/queue /stop".into(), vec![], window, cx)
            });
            vcx.run_until_parked();
            let sent = daemon.calls::<methods::TurnsSend>();
            assert_eq!(sent.len(), 1);
            assert_eq!(sent[0]["text"], "/stop");

            // `/rollback` before the chat's details say whether it has
            // checkpoints: kept in the draft, never sent to the model.
            let details = daemon.hold::<methods::ChatsGet>();
            stores
                .navigation
                .update(vcx, |n, cx| n.open("local:hermes_s2", cx));
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("/rollback".into(), vec![], window, cx)
            });
            vcx.run_until_parked();
            assert_eq!(daemon.calls::<methods::TurnsSend>().len(), 1);
            assert_eq!(
                pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx)),
                "/rollback"
            );
            drop(details);
        }

        /// `/rollback` held for the chat's details, whose read failed: the
        /// details are asked for again. That read failing too, the command
        /// stays in the draft; once a read answers, it runs (as the
        /// checkpoints view's), never sent to the model.
        #[gpui_kit::test]
        fn a_held_rollback_reads_the_chat_again_and_runs_once_it_can(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.on::<methods::HermesCatalog>(|_| {
                Ok(serde_json::json!({"commands": [
                    {"name": "rollback", "action": "rollback"},
                ]}))
            });
            daemon.on::<methods::ChatsGet>(|_| {
                Err(conduit_daemon::RpcError::new(
                    conduit_protocol::ErrorCode::Internal,
                ))
            });
            stores
                .navigation
                .update(vcx, |n, cx| n.open("local:hermes_s1", cx));
            vcx.run_until_parked();
            let reads = daemon.calls::<methods::ChatsGet>().len();
            let text = |pane: &Entity<ChatPane>, vcx: &mut VisualTestContext| {
                pane.read_with(vcx, |p, cx| p.composer.read(cx).text(cx))
            };

            pane.update_in(vcx, |p, window, cx| {
                p.send_text("/rollback".into(), vec![], window, cx)
            });
            vcx.run_until_parked();
            assert_eq!(daemon.calls::<methods::ChatsGet>().len(), reads + 1);
            assert_eq!(text(&pane, vcx), "/rollback");

            daemon.on::<methods::ChatsGet>(|_| {
                Ok(serde_json::json!({"chat": {
                    "summary": {"id": "local:hermes_s1", "title": "Ferry times",
                        "updatedAtMs": 1, "pinned": false, "archived": false,
                        "tags": [], "shared": false, "readOnly": false},
                    "messages": [],
                    "readOnly": false,
                    "abilities": {"rollback": true},
                }}))
            });
            // Sent again from the draft, as Return sends it.
            pane.update_in(vcx, |p, window, cx| {
                let (text, mentions) = p.composer.update(cx, |c, cx| c.take_text(window, cx));
                p.send_text(text, mentions, window, cx)
            });
            vcx.run_until_parked();
            // Run: taken from the draft, as the checkpoints view's, never sent.
            assert_eq!(text(&pane, vcx), "");
            assert!(daemon.calls::<methods::TurnsSend>().is_empty());
        }

        /// The approval mode is the gateway's, and another window or Hermes
        /// itself may change it: opening the model menu reads it again.
        #[gpui_kit::test]
        fn opening_the_model_menu_reads_the_approval_mode_again(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            let mode = |mode: &str| conduit_protocol::HermesApprovalModeDto {
                available: true,
                mode: Some(mode.into()),
            };
            daemon.returns::<methods::ComposerOptions>(
                serde_json::from_value(serde_json::json!({"hermesPaths": true})).unwrap(),
            );
            daemon.returns::<methods::HermesApprovalModeGet>(mode("manual"));
            stores
                .navigation
                .update(vcx, |n, cx| n.open("local:hermes_s1", cx));
            vcx.run_until_parked();
            let shown = |vcx: &mut VisualTestContext| {
                pane.read_with(vcx, |p, cx| {
                    let store = p.composer_store.read(cx);
                    store.approval_mode.as_ref().and_then(|m| m.mode.clone())
                })
            };
            assert_eq!(shown(vcx).as_deref(), Some("manual"));
            // Changed elsewhere since.
            daemon.returns::<methods::HermesApprovalModeGet>(mode("off"));
            pane.update_in(vcx, |p, window, cx| p.open_model_picker(window, cx));
            vcx.run_until_parked();
            assert_eq!(shown(vcx).as_deref(), Some("off"));
        }

        /// `/stop` stops the running answer even while another is read
        /// aloud (Esc stops the reading first; the command names the turn).
        #[gpui_kit::test]
        fn the_stop_command_stops_the_answer_while_one_is_read_aloud(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.on::<methods::HermesCatalog>(|_| {
                Ok(serde_json::json!({"commands": [{"name": "stop", "action": "stop"}]}))
            });
            daemon.returns::<methods::TurnsSend>(
                serde_json::from_value(serde_json::json!({
                    "chatId": "local:hermes_s1",
                    "userMessageId": "m",
                    "assistantMessageId": "a",
                }))
                .unwrap(),
            );
            daemon.returns::<methods::TurnsStop>(conduit_protocol::StoppedResult { stopped: true });
            daemon.on::<methods::SpeechGet>(|_| {
                Ok(serde_json::json!({"progress": {
                    "status": "speaking", "reading": 1,
                    "chatId": "local:hermes_s1", "messageId": "a0",
                }}))
            });
            stores
                .navigation
                .update(vcx, |n, cx| n.open("local:hermes_s1", cx));
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("Plan the trip".into(), vec![], window, cx)
            });
            vcx.run_until_parked();
            stores.speech.update(vcx, |s, cx| s.refresh(cx));
            vcx.run_until_parked();
            assert!(stores.speech.read_with(vcx, |s, _| s.is_active()));
            assert!(
                pane.read_with(vcx, |p, cx| {
                    let chat = p.chat.as_ref().expect("the chat is open");
                    chat.store.read(cx).is_streaming()
                }),
                "an answer is running"
            );
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("/stop".into(), vec![], window, cx)
            });
            vcx.run_until_parked();
            assert_eq!(daemon.calls::<methods::TurnsStop>().len(), 1);
        }

        /// However many side answers there are, their cards take a limited
        /// height and scroll, so the chat keeps its room.
        #[gpui_kit::test]
        fn many_side_answers_leave_the_chat_its_room(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            let next = std::sync::atomic::AtomicUsize::new(0);
            daemon.on::<methods::HermesWorkAsk>(move |params| {
                let n = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                Ok(serde_json::json!({
                    "id": format!("btw_{n}"),
                    "kind": params["kind"],
                    "prompt": params["text"],
                    "text": "The museum was on day two. ".repeat(120),
                }))
            });
            stores
                .navigation
                .update(vcx, |n, cx| n.open("local:hermes_s1", cx));
            vcx.run_until_parked();
            let hermes = pane.read_with(vcx, |p, cx| {
                let chat = p.chat.as_ref().expect("the chat is open");
                chat.store.read(cx).hermes.clone()
            });
            for n in 0..12 {
                hermes
                    .update(vcx, |h, cx| h.ask("btw", &format!("Question {n}"), cx))
                    .detach();
            }
            vcx.run_until_parked();
            assert_eq!(hermes.read_with(vcx, |h, _| h.side_tasks().len()), 12);
            let cards = vcx
                .debug_bounds("hermes-side-tasks")
                .expect("the side answers");
            assert!(
                cards.size.height <= gpui_kit::px(super::super::SIDE_TASKS_HEIGHT + 0.5),
                "{cards:?}"
            );
            // The cards keep their own height: the list scrolls.
            let hidden = pane.read_with(vcx, |p, _| p.side_tasks_scroll.max_offset().y);
            assert!(hidden > gpui_kit::px(0.), "{hidden:?}");
            // Scrolled up, then one comes as another goes (as many as
            // before): the new one is brought into view.
            pane.update(vcx, |p, _| {
                p.side_tasks_scroll
                    .set_offset(gpui_kit::point(gpui_kit::px(0.), gpui_kit::px(0.)))
            });
            hermes.update(vcx, |h, cx| {
                let tasks = &mut h.work.as_mut().expect("the work").side_tasks;
                let mut newer = tasks.remove(0);
                newer.id = "btw_newer".into();
                tasks.push(newer);
                cx.notify();
            });
            vcx.run_until_parked();
            let offset = pane.read_with(vcx, |p, _| p.side_tasks_scroll.offset().y);
            assert_eq!(offset, -hidden, "the newest is in view");
        }

        /// A first send whose composition is replaced while it waits (a
        /// fresh Clipboard or Send Text in the same new chat): the chat is
        /// made, but neither opened over the fresh composition nor handed
        /// its text as a draft.
        #[gpui_kit::test]
        fn a_first_send_never_takes_over_a_composition_that_replaced_it(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            // The first send makes chat-old, the next one chat-new.
            let sent = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
            let count = sent.clone();
            daemon.on::<methods::TurnsSend>(move |_| {
                let n = count.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                Ok(serde_json::json!({
                    "chatId": if n == 0 { "chat-old" } else { "chat-new" },
                    "userMessageId": "m",
                    "assistantMessageId": "a",
                }))
            });
            let held = daemon.hold::<methods::TurnsSend>();
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("Hello".into(), vec![], window, cx)
            });
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                let ticket = p.composer_store.update(cx, |s, cx| s.await_content(cx));
                p.composer
                    .update(cx, |c, cx| c.start_fresh("Copied packing list", window, cx));
                p.composer_store
                    .update(cx, |s, cx| s.stop_awaiting(ticket, cx));
            });
            // The fresh composition is not held back by the first send.
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("Copied packing list".into(), vec![], window, cx)
            });
            vcx.run_until_parked();
            assert_eq!(
                daemon.calls::<methods::TurnsSend>().len(),
                2,
                "the fresh composition's send waited for the replaced one"
            );
            held.release();
            vcx.run_until_parked();
            // Only the fresh composition's own send opened its chat and
            // became its draft's owner; the replaced one's took over nothing.
            assert_eq!(
                stores
                    .navigation
                    .read_with(vcx, |n, _| n.selected_chat().map(String::from)),
                Some("chat-new".to_string()),
                "the replaced first send opened its chat over the fresh composition"
            );
            let key = pane.read_with(vcx, |p, cx| p.composer_store.read(cx).draft_key().cloned());
            assert_eq!(key.and_then(|k| k.chat_id), Some("chat-new".to_string()));
        }

        /// A daemon that keeps drafts by chat (`""` for New Chat).
        fn keep_drafts(daemon: &FakeDaemon) {
            let drafts: std::sync::Arc<
                std::sync::Mutex<std::collections::HashMap<String, String>>,
            > = Default::default();
            let saved = drafts.clone();
            daemon.on::<methods::DraftsSave>(move |p| {
                let key = p["chatId"].as_str().unwrap_or_default().to_string();
                let text = p["text"].as_str().unwrap_or_default().to_string();
                saved.lock().unwrap().insert(key, text);
                Ok(serde_json::json!({"text": "", "stored": true}))
            });
            daemon.on::<methods::DraftsGet>(move |p| {
                let key = p["chatId"].as_str().unwrap_or_default();
                let text = drafts.lock().unwrap().get(key).cloned().unwrap_or_default();
                Ok(serde_json::json!({"text": text, "stored": true}))
            });
        }

        /// Words handed to a new chat opened from another chat land in the
        /// new chat, not in the draft of the chat shown before.
        #[gpui_kit::test]
        fn words_handed_to_a_new_chat_land_in_it(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            keep_drafts(&daemon);
            stores.navigation.update(vcx, |n, cx| n.open("c1", cx));
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                p.stores
                    .navigation
                    .update(cx, |n, cx| n.new_chat(false, cx));
                p.hand_to_new_chat(
                    Some("> Moss on a north wall\n\n".into()),
                    vec![],
                    vec![],
                    window,
                    cx,
                );
            });
            vcx.executor()
                .advance_clock(std::time::Duration::from_millis(450));
            vcx.run_until_parked();
            assert!(matches!(
                stores
                    .navigation
                    .read_with(vcx, |n, _| n.selection().clone()),
                crate::stores::navigation::Selection::New { .. }
            ));
            pane.read_with(vcx, |p, cx| {
                assert_eq!(p.composer.read(cx).text(cx), "> Moss on a north wall\n\n");
            });
            let saved: Vec<String> = daemon
                .calls::<methods::DraftsSave>()
                .iter()
                .filter(|c| c["chatId"] == "c1")
                .map(|c| c["text"].as_str().unwrap_or_default().to_string())
                .collect();
            assert!(
                saved.iter().all(|t| !t.contains("Moss")),
                "the words went to the last chat's draft: {saved:?}"
            );
        }

        #[gpui_kit::test]
        fn a_follow_up_typed_while_the_first_send_waits_moves_with_its_chat(
            cx: &mut TestAppContext,
        ) {
            // Accepted before the 400 ms save, and after it.
            for saved_first in [false, true] {
                let (daemon, stores, pane, vcx) = bench(cx);
                keep_drafts(&daemon);
                daemon.returns::<methods::TurnsSend>(
                    serde_json::from_value(serde_json::json!({
                        "chatId": "chat-new",
                        "userMessageId": "m",
                        "assistantMessageId": "a",
                    }))
                    .unwrap(),
                );
                let held = daemon.hold::<methods::TurnsSend>();
                pane.update_in(vcx, |p, window, cx| {
                    p.send_text("Hello".into(), vec![], window, cx);
                    p.composer
                        .update(cx, |c, cx| c.set_text("And another thing", window, cx));
                });
                if saved_first {
                    vcx.executor()
                        .advance_clock(std::time::Duration::from_millis(450));
                }
                vcx.run_until_parked();
                held.release();
                vcx.run_until_parked();
                vcx.executor()
                    .advance_clock(std::time::Duration::from_millis(450));
                vcx.run_until_parked();
                // Away to New Chat: it holds nothing of the follow-up.
                stores.navigation.update(vcx, |n, cx| n.new_chat(false, cx));
                vcx.run_until_parked();
                assert_eq!(composer_text(&pane, vcx), "", "saved first: {saved_first}");
                // Back: the accepted chat shows it.
                stores
                    .navigation
                    .update(vcx, |n, cx| n.open("chat-new", cx));
                vcx.run_until_parked();
                assert_eq!(
                    composer_text(&pane, vcx),
                    "And another thing",
                    "saved first: {saved_first}"
                );
            }
        }

        #[gpui_kit::test]
        fn a_first_send_from_the_last_account_opens_nothing_in_this_one(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::TurnsSend>(
                serde_json::from_value(serde_json::json!({
                    "chatId": "chat-of-a",
                    "userMessageId": "m",
                    "assistantMessageId": "a",
                }))
                .unwrap(),
            );
            let held = daemon.hold::<methods::TurnsSend>();
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("For Avery".into(), vec![], window, cx)
            });
            switch_account(&stores, vcx);
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                p.composer
                    .update(cx, |c, cx| c.set_text("Blake's own words", window, cx))
            });
            let key = pane.read_with(vcx, |p, cx| p.composer_store.read(cx).draft_key().cloned());
            held.release();
            vcx.run_until_parked();
            assert_eq!(
                stores
                    .navigation
                    .read_with(vcx, |n, _| n.selected_chat().map(String::from)),
                None,
                "A's chat opened in B"
            );
            assert!(pane.read_with(vcx, |p, _| p.chat.is_none()));
            assert_eq!(composer_text(&pane, vcx), "Blake's own words");
            assert_eq!(
                pane.read_with(vcx, |p, cx| p.composer_store.read(cx).draft_key().cloned()),
                key,
                "B's draft was rekeyed to A's chat"
            );
        }

        #[gpui_kit::test]
        fn a_refused_queue_edit_keeps_its_editor_and_text(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::ChatsGet>(
                serde_json::from_value(serde_json::json!({"chat": {
                    "summary": {"id": "chat-q", "title": "Queued", "updatedAtMs": 1,
                        "pinned": false, "archived": false, "tags": [], "shared": false,
                        "readOnly": false},
                    "messages": [], "readOnly": false
                }}))
                .unwrap(),
            );
            stores.navigation.update(vcx, |n, cx| n.open("chat-q", cx));
            vcx.run_until_parked();
            daemon.once::<methods::QueueEdit>(Err(conduit_daemon::protocol::error(
                "rpc.invalidParams",
                "frozen",
            )));
            pane.update_in(vcx, |p, window, cx| {
                p.edit_queued("q1", "Then this", window, cx);
                if let Some(edit) = &p.queue_edit {
                    edit.input
                        .update(cx, |i, cx| i.set_value("Then this instead", window, cx));
                }
                p.save_queue_edit(window, cx);
            });
            vcx.run_until_parked();
            let editing = |pane: &Entity<ChatPane>, vcx: &mut VisualTestContext| {
                pane.read_with(vcx, |p, cx| {
                    p.queue_edit
                        .as_ref()
                        .map(|e| e.input.read(cx).value().to_string())
                })
            };
            assert_eq!(
                editing(&pane, vcx),
                Some("Then this instead".to_string()),
                "a refused edit lost what was typed"
            );
            daemon.returns::<methods::QueueEdit>(
                serde_json::from_value(serde_json::json!({"chatId": "chat-q"})).unwrap(),
            );
            // Typed on while the save is out: the editor stays with it.
            let held = daemon.hold::<methods::QueueEdit>();
            pane.update_in(vcx, |p, window, cx| {
                p.save_queue_edit(window, cx);
                if let Some(edit) = &p.queue_edit {
                    edit.input.update(cx, |i, cx| {
                        i.set_value("Then this instead, later", window, cx)
                    });
                }
            });
            vcx.run_until_parked();
            drop(held);
            vcx.run_until_parked();
            assert_eq!(
                editing(&pane, vcx),
                Some("Then this instead, later".to_string()),
                "what was typed while saving was dropped"
            );
            pane.update_in(vcx, |p, window, cx| p.save_queue_edit(window, cx));
            vcx.run_until_parked();
            assert_eq!(editing(&pane, vcx), None);
            let sent = daemon.calls::<methods::QueueEdit>();
            assert_eq!(sent.len(), 3);
            assert_eq!(sent[1]["text"], "Then this instead");
            assert_eq!(sent[2]["text"], "Then this instead, later");
        }

        /// Opens Hermes chat `local:hermes_s1` with the gateway's queue
        /// `queue` (one `{id, text, editable}` each).
        fn open_hermes_queue(
            stores: &Stores,
            pane: &Entity<ChatPane>,
            queue: serde_json::Value,
            vcx: &mut VisualTestContext,
        ) {
            stores
                .navigation
                .update(vcx, |n, cx| n.open("local:hermes_s1", cx));
            vcx.run_until_parked();
            set_hermes_queue(pane, queue, vcx);
        }

        /// The gateway's queue for the open Hermes chat changed.
        fn set_hermes_queue(
            pane: &Entity<ChatPane>,
            queue: serde_json::Value,
            vcx: &mut VisualTestContext,
        ) {
            set_hermes_queue_on(pane, queue, "c:1", vcx);
        }

        /// The open Hermes chat's queue as read on `connection`.
        fn set_hermes_queue_on(
            pane: &Entity<ChatPane>,
            queue: serde_json::Value,
            connection: &str,
            vcx: &mut VisualTestContext,
        ) {
            let work: conduit_protocol::HermesWork = serde_json::from_value(serde_json::json!({
                "chatId": "local:hermes_s1", "loaded": true, "queueListed": true,
                "queue": queue, "connection": connection,
            }))
            .unwrap();
            pane.update(vcx, |p, cx| {
                let hermes = p.chat.as_ref().unwrap().store.read(cx).hermes.clone();
                hermes.update(cx, |h, cx| {
                    h.on_event(&conduit_protocol::Event::HermesWorkChanged(work), cx)
                });
            });
            vcx.run_until_parked();
        }

        fn queue_result(
            outcome: &str,
            edit_id: Option<&str>,
        ) -> conduit_protocol::HermesQueueResult {
            serde_json::from_value(serde_json::json!({"outcome": outcome, "editId": edit_id}))
                .unwrap()
        }

        fn hermes_editing(pane: &Entity<ChatPane>, vcx: &mut VisualTestContext) -> Option<String> {
            pane.read_with(vcx, |p, cx| {
                p.hermes_queue_edits
                    .get("local:hermes_s1")
                    .map(|e| e.input.read(cx).value().to_string())
            })
        }

        fn edit_hermes_turn(pane: &Entity<ChatPane>, words: &str, vcx: &mut VisualTestContext) {
            pane.update_in(vcx, |p, window, cx| {
                p.edit_hermes_queued("adm-2", "Ferry times", window, cx);
                if let Some(edit) = p.hermes_queue_edits.get("local:hermes_s1") {
                    edit.input
                        .update(cx, |i, cx| i.set_value(words, window, cx));
                }
                p.save_hermes_queue_edit(window, cx);
            });
            vcx.run_until_parked();
        }

        const ONE_TURN: &str = r#"[{"id": "adm-2", "text": "Ferry times", "editable": true}]"#;

        /// An edit the gateway could not use (the turn started first, or
        /// another client took it) is not lost: its words go to the
        /// message box, before what is typed there, never over it.
        #[gpui_kit::test]
        fn a_hermes_queue_edit_too_late_puts_its_words_before_what_is_typed(
            cx: &mut TestAppContext,
        ) {
            for outcome in ["started", "gone", "unsupported"] {
                let (daemon, stores, pane, vcx) = bench(cx);
                open_hermes_queue(&stores, &pane, serde_json::from_str(ONE_TURN).unwrap(), vcx);
                pane.update_in(vcx, |p, window, cx| {
                    p.composer
                        .update(cx, |c, cx| c.set_text("Typed meanwhile", window, cx))
                });
                daemon.returns::<methods::HermesWorkEditQueued>(queue_result(outcome, Some("e1")));
                edit_hermes_turn(&pane, "Evening ferry times", vcx);
                assert_eq!(hermes_editing(&pane, vcx), None, "{outcome}");
                assert_eq!(
                    composer_text(&pane, vcx),
                    "Evening ferry times\n\nTyped meanwhile",
                    "{outcome}"
                );
                let sent = daemon.calls::<methods::HermesWorkEditQueued>();
                assert_eq!(sent[0]["turnId"], "adm-2");
                assert_eq!(
                    sent[0]["connection"], "c:1",
                    "the edit names the queue's connection"
                );
            }
        }

        /// Hermes didn't answer: the editor stays, and the next save goes
        /// under the id the first answered with, so the gateway makes the
        /// edit once.
        #[gpui_kit::test]
        fn an_unknown_hermes_queue_edit_is_saved_again_under_its_id(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            open_hermes_queue(&stores, &pane, serde_json::from_str(ONE_TURN).unwrap(), vcx);
            daemon.once::<methods::HermesWorkEditQueued>(Ok(queue_result("unknown", Some("e1"))));
            edit_hermes_turn(&pane, "Evening ferry times", vcx);
            assert_eq!(
                hermes_editing(&pane, vcx).as_deref(),
                Some("Evening ferry times")
            );

            daemon.returns::<methods::HermesWorkEditQueued>(queue_result("done", Some("e1")));
            pane.update_in(vcx, |p, window, cx| p.save_hermes_queue_edit(window, cx));
            vcx.run_until_parked();
            assert_eq!(hermes_editing(&pane, vcx), None);
            let sent = daemon.calls::<methods::HermesWorkEditQueued>();
            assert_eq!(sent.len(), 2);
            assert!(sent[0]["editId"].is_null());
            assert_eq!(sent[1]["editId"], "e1");
        }

        /// The edit is the user's until they set it aside: another chat
        /// shown meanwhile, or the turn leaving the queue, keeps it; only
        /// another Hermes connection drops it, as it drops the queue.
        #[gpui_kit::test]
        fn a_hermes_queue_edit_outlives_another_chat_and_the_turn_starting(
            cx: &mut TestAppContext,
        ) {
            let (daemon, stores, pane, vcx) = bench(cx);
            open_hermes_queue(&stores, &pane, serde_json::from_str(ONE_TURN).unwrap(), vcx);
            let held = daemon.hold::<methods::HermesWorkEditQueued>();
            daemon.returns::<methods::HermesWorkEditQueued>(queue_result("started", Some("e1")));
            edit_hermes_turn(&pane, "Evening ferry times", vcx);
            stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
            vcx.run_until_parked();
            drop(held);
            vcx.run_until_parked();
            assert_eq!(
                hermes_editing(&pane, vcx).as_deref(),
                Some("Evening ferry times"),
                "an answer for a chat not shown dropped its words"
            );
            open_hermes_queue(&stores, &pane, serde_json::json!([]), vcx);
            assert_eq!(
                hermes_editing(&pane, vcx).as_deref(),
                Some("Evening ferry times")
            );

            daemon.returns::<methods::HermesWorkEditQueued>(queue_result("started", Some("e1")));
            pane.update_in(vcx, |p, window, cx| p.save_hermes_queue_edit(window, cx));
            vcx.run_until_parked();
            assert_eq!(hermes_editing(&pane, vcx), None);
            assert_eq!(composer_text(&pane, vcx), "Evening ferry times");

            set_hermes_queue(&pane, serde_json::from_str(ONE_TURN).unwrap(), vcx);
            daemon.once::<methods::HermesWorkEditQueued>(Err(conduit_daemon::protocol::error(
                "auth.sessionExpired",
                "the Hermes connection changed",
            )));
            pane.update_in(vcx, |p, window, cx| {
                p.composer.update(cx, |c, cx| c.set_text("", window, cx))
            });
            edit_hermes_turn(&pane, "For the old connection", vcx);
            assert_eq!(hermes_editing(&pane, vcx), None);
            assert_eq!(composer_text(&pane, vcx), "");
        }

        /// A save answered while another chat is shown belongs to its chat:
        /// words typed while it was out wait there, in its editor.
        #[gpui_kit::test]
        fn hermes_queue_words_answered_off_screen_wait_in_their_chat(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            open_hermes_queue(&stores, &pane, serde_json::from_str(ONE_TURN).unwrap(), vcx);
            daemon.returns::<methods::HermesWorkEditQueued>(queue_result("done", Some("e1")));
            let held = daemon.hold::<methods::HermesWorkEditQueued>();
            edit_hermes_turn(&pane, "Evening ferry times", vcx);
            pane.update_in(vcx, |p, window, cx| {
                if let Some(edit) = p.hermes_queue_edits.get("local:hermes_s1") {
                    edit.input.update(cx, |i, cx| {
                        i.set_value("Evening ferry times, both ways", window, cx)
                    });
                }
            });
            stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
            vcx.run_until_parked();
            drop(held);
            vcx.run_until_parked();
            assert_eq!(
                hermes_editing(&pane, vcx).as_deref(),
                Some("Evening ferry times, both ways"),
                "words typed while the save was out were dropped"
            );
        }

        /// An edit begun on another Hermes connection never acts on this
        /// one's queue: it is dropped before anything is sent, and does not
        /// hold the chat's one edit.
        #[gpui_kit::test]
        fn a_hermes_queue_edit_from_another_connection_is_dropped(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            open_hermes_queue(&stores, &pane, serde_json::from_str(ONE_TURN).unwrap(), vcx);
            pane.update_in(vcx, |p, window, cx| {
                p.edit_hermes_queued("adm-2", "Ferry times", window, cx)
            });
            set_hermes_queue_on(&pane, serde_json::from_str(ONE_TURN).unwrap(), "c:2", vcx);
            pane.update_in(vcx, |p, window, cx| p.save_hermes_queue_edit(window, cx));
            vcx.run_until_parked();
            assert!(daemon.calls::<methods::HermesWorkEditQueued>().is_empty());
            assert_eq!(hermes_editing(&pane, vcx), None);

            set_hermes_queue_on(&pane, serde_json::from_str(ONE_TURN).unwrap(), "c:1", vcx);
            pane.update_in(vcx, |p, window, cx| {
                p.edit_hermes_queued("adm-2", "Ferry times", window, cx)
            });
            set_hermes_queue_on(&pane, serde_json::from_str(ONE_TURN).unwrap(), "c:2", vcx);
            pane.update_in(vcx, |p, window, cx| {
                p.edit_hermes_queued("adm-2", "Ferry times on c:2", window, cx)
            });
            assert_eq!(
                hermes_editing(&pane, vcx).as_deref(),
                Some("Ferry times on c:2")
            );
        }

        /// An edit whose outcome was not known keeps its id only for the
        /// words sent under it: other words go under a new id, so the
        /// gateway never answers them with the earlier edit.
        #[gpui_kit::test]
        fn other_words_after_an_unknown_hermes_edit_go_under_a_new_id(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            open_hermes_queue(&stores, &pane, serde_json::from_str(ONE_TURN).unwrap(), vcx);
            daemon.once::<methods::HermesWorkEditQueued>(Ok(queue_result("unknown", Some("e1"))));
            edit_hermes_turn(&pane, "Evening ferry times", vcx);
            daemon.returns::<methods::HermesWorkEditQueued>(queue_result("done", Some("e2")));
            pane.update_in(vcx, |p, window, cx| {
                if let Some(edit) = p.hermes_queue_edits.get("local:hermes_s1") {
                    edit.input
                        .update(cx, |i, cx| i.set_value("Late ferry times", window, cx));
                }
                p.save_hermes_queue_edit(window, cx);
            });
            vcx.run_until_parked();
            let sent = daemon.calls::<methods::HermesWorkEditQueued>();
            assert_eq!(sent[1]["text"], "Late ferry times");
            assert!(sent[1]["editId"].is_null(), "{:?}", sent[1]);
        }

        /// A save answered while another chat is shown leaves focus where the
        /// user has it.
        #[gpui_kit::test]
        fn a_hermes_edit_answered_off_screen_leaves_focus_alone(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            open_hermes_queue(&stores, &pane, serde_json::from_str(ONE_TURN).unwrap(), vcx);
            daemon.returns::<methods::HermesWorkEditQueued>(queue_result("done", Some("e1")));
            let held = daemon.hold::<methods::HermesWorkEditQueued>();
            edit_hermes_turn(&pane, "Evening ferry times", vcx);
            stores.navigation.update(vcx, |n, cx| n.open("c2", cx));
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                p.find_input.update(cx, |s, cx| s.focus(window, cx))
            });
            vcx.run_until_parked();
            drop(held);
            vcx.run_until_parked();
            assert!(
                pane.update_in(vcx, |p, window, cx| {
                    gpui_kit::Focusable::focus_handle(p.find_input.read(cx), cx).is_focused(window)
                }),
                "an answer for a chat not shown moved focus"
            );

            // The same while its chat is kept loaded behind another area's
            // item (a note).
            pane.update(vcx, |p, _| p.hermes_queue_edits.clear());
            open_hermes_queue(&stores, &pane, serde_json::from_str(ONE_TURN).unwrap(), vcx);
            let held = daemon.hold::<methods::HermesWorkEditQueued>();
            edit_hermes_turn(&pane, "Morning ferry times", vcx);
            stores.navigation.update(vcx, |n, cx| {
                n.open_item(crate::stores::navigation::AreaItem::Note("n1".into()), cx)
            });
            vcx.run_until_parked();
            pane.update_in(vcx, |p, window, cx| {
                p.find_input.update(cx, |s, cx| s.focus(window, cx))
            });
            vcx.run_until_parked();
            drop(held);
            vcx.run_until_parked();
            assert!(
                pane.update_in(vcx, |p, window, cx| {
                    gpui_kit::Focusable::focus_handle(p.find_input.read(cx), cx).is_focused(window)
                }),
                "an answer for a chat behind a note moved focus"
            );
        }

        /// Remove only removes, as an Open WebUI chat's queue does: whatever
        /// the message box holds stays as it was, and the notice offers no
        /// action, whatever the gateway answered.
        #[gpui_kit::test]
        fn removing_a_hermes_turn_leaves_the_message_box_alone(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            open_hermes_queue(&stores, &pane, serde_json::from_str(ONE_TURN).unwrap(), vcx);
            for typed in ["Typed meanwhile", ""] {
                for outcome in ["done", "started", "gone", "unknown"] {
                    pane.update_in(vcx, |p, window, cx| {
                        p.composer.update(cx, |c, cx| c.set_text(typed, window, cx))
                    });
                    daemon.returns::<methods::HermesWorkRemoveQueued>(queue_result(outcome, None));
                    pane.update(vcx, |p, cx| p.remove_hermes_queued("adm-2", cx));
                    vcx.run_until_parked();
                    assert_eq!(composer_text(&pane, vcx), typed, "{outcome}");
                    assert!(
                        stores
                            .toasts
                            .read_with(vcx, |t, _| t.toasts.iter().all(|t| t.retry.is_none())),
                        "{outcome}: an action was offered"
                    );
                }
            }
            assert_eq!(
                daemon.calls::<methods::HermesWorkRemoveQueued>()[0]["connection"],
                "c:1"
            );
        }

        #[gpui_kit::test]
        fn another_account_never_sees_the_last_ones_draft(cx: &mut TestAppContext) {
            let (_daemon, stores, pane, vcx) = bench(cx);
            pane.update_in(vcx, |p, window, cx| {
                p.composer
                    .update(cx, |c, cx| c.set_text("Typed for Avery", window, cx))
            });
            switch_account(&stores, vcx);
            vcx.run_until_parked();
            assert_eq!(composer_text(&pane, vcx), "", "A's draft stayed for B");
            assert!(
                pane.read_with(vcx, |p, cx| p.composer_store.read(cx).draft_key().is_some()),
                "B's new chat keeps no draft"
            );
        }

        /// A draft's recordings go with its message only once the message
        /// is taken: a refused send keeps them with the draft it gives back.
        #[gpui_kit::test]
        fn a_refused_send_keeps_the_drafts_recordings(cx: &mut TestAppContext) {
            let (daemon, _stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::RecordingsList>(
                serde_json::from_value(serde_json::json!({
                    "stored": true,
                    "recordings": [{"id": "r1", "createdAt": 0, "byteCount": 64000,
                                    "durationMs": 2000}]
                }))
                .unwrap(),
            );
            daemon.returns::<methods::RecordingsDiscard>(
                serde_json::from_value(serde_json::json!({"stored": true, "recordings": []}))
                    .unwrap(),
            );
            pane.update(vcx, |p, cx| {
                let dictation = p.composer.read(cx).dictation.clone().unwrap();
                dictation.update(cx, |d, cx| d.refresh_recordings(cx))
            });
            vcx.run_until_parked();
            let submit = |vcx: &mut VisualTestContext| {
                pane.update_in(vcx, |p, window, cx| {
                    p.composer.update(cx, |c, cx| {
                        // The bench has no connection to say it is online.
                        c.offline = false;
                        c.set_text("Plan the trip", window, cx);
                        c.submit(window, cx);
                    })
                });
                vcx.run_until_parked();
            };
            // No `turns.send` answer: refused.
            submit(vcx);
            assert_eq!(composer_text(&pane, vcx), "Plan the trip", "not given back");
            assert!(
                daemon.calls::<methods::RecordingsDiscard>().is_empty(),
                "a refused send discarded the draft's recording"
            );
            assert_eq!(
                pane.read_with(vcx, |p, cx| p
                    .composer
                    .read(cx)
                    .dictation
                    .as_ref()
                    .map(|d| d.read(cx).recordings.len())),
                Some(1),
                "the recording is no longer listed with the draft"
            );
            // Taken: the recording goes with it.
            daemon.returns::<methods::TurnsSend>(
                serde_json::from_value(serde_json::json!({
                    "chatId": "c1", "userMessageId": "m1", "assistantMessageId": "a1"
                }))
                .unwrap(),
            );
            pane.update_in(vcx, |p, window, cx| {
                p.composer.update(cx, |c, cx| {
                    c.input.update(cx, |s, cx| s.set_value("", window, cx))
                })
            });
            submit(vcx);
            let discarded = daemon.calls::<methods::RecordingsDiscard>();
            assert_eq!(discarded.len(), 1);
            assert_eq!(discarded[0]["id"], "r1");
        }

        /// A second message refused while the first new chat is still being
        /// made keeps its recordings with the draft it gives back.
        #[gpui_kit::test]
        fn a_send_refused_while_a_new_chat_starts_keeps_its_recordings(cx: &mut TestAppContext) {
            let (daemon, _stores, pane, vcx) = bench(cx);
            let listed = |id: &str| -> conduit_protocol::RecordingList {
                serde_json::from_value(serde_json::json!({
                    "stored": true,
                    "recordings": [{"id": id, "createdAt": 0, "byteCount": 64000,
                                    "durationMs": 2000}]
                }))
                .unwrap()
            };
            daemon.once::<methods::RecordingsList>(Ok(listed("r1")));
            daemon.returns::<methods::RecordingsList>(listed("r2"));
            daemon.returns::<methods::RecordingsDiscard>(listed("r2"));
            daemon.returns::<methods::TurnsSend>(
                serde_json::from_value(serde_json::json!({
                    "chatId": "c1", "userMessageId": "m1", "assistantMessageId": "a1"
                }))
                .unwrap(),
            );
            let dictation =
                pane.read_with(vcx, |p, cx| p.composer.read(cx).dictation.clone().unwrap());
            dictation.update(vcx, |d, cx| d.refresh_recordings(cx));
            vcx.run_until_parked();
            let submit = |text: &str, vcx: &mut VisualTestContext| {
                pane.update_in(vcx, |p, window, cx| {
                    p.composer.update(cx, |c, cx| {
                        c.offline = false;
                        c.set_text(text, window, cx);
                        c.submit(window, cx);
                    })
                });
                vcx.run_until_parked();
            };
            // The first message is on its way, its new chat not made yet.
            let held = daemon.hold::<methods::TurnsSend>();
            submit("Plan the trip", vcx);
            // Another recording, then a second message: refused for now.
            dictation.update(vcx, |d, cx| d.refresh_recordings(cx));
            vcx.run_until_parked();
            submit("And the packing list", vcx);
            assert_eq!(composer_text(&pane, vcx), "And the packing list");
            assert_eq!(
                dictation.read_with(vcx, |d, _| d.recordings.len()),
                1,
                "the refused message's recording is no longer listed"
            );
            held.release();
            vcx.run_until_parked();
            let discarded = daemon.calls::<methods::RecordingsDiscard>();
            assert_eq!(discarded.len(), 1);
            assert_eq!(
                discarded[0]["id"], "r1",
                "only the sent message's recording goes"
            );
        }

        /// A saved recording's words that come back after another account
        /// took the window go into no composer of that account's.
        #[gpui_kit::test]
        fn a_recordings_words_never_reach_another_accounts_composer(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::RecordingsList>(
                serde_json::from_value(serde_json::json!({
                    "stored": true,
                    "recordings": [{"id": "r1", "createdAt": 0, "byteCount": 64000,
                                    "durationMs": 2000}]
                }))
                .unwrap(),
            );
            daemon.returns::<methods::DictationStatus>(
                serde_json::from_value(serde_json::json!({
                    "engine": "server", "serverAvailable": true
                }))
                .unwrap(),
            );
            daemon.returns::<methods::RecordingsTranscribe>(conduit_protocol::VoiceTranscript {
                text: "Words for Avery".into(),
            });
            vcx.run_until_parked();
            let held = daemon.hold::<methods::RecordingsTranscribe>();
            pane.update_in(vcx, |p, window, cx| {
                p.composer
                    .update(cx, |c, cx| c.transcribe_recording("r1", false, window, cx))
            });
            vcx.run_until_parked();
            assert_eq!(daemon.calls::<methods::RecordingsTranscribe>().len(), 1);
            switch_account(&stores, vcx);
            vcx.run_until_parked();
            held.release();
            vcx.run_until_parked();
            assert_eq!(
                composer_text(&pane, vcx),
                "",
                "Avery's recording was written into Blake's composer"
            );
        }

        #[gpui_kit::test]
        fn a_late_first_send_does_not_take_over_another_chat(cx: &mut TestAppContext) {
            let (daemon, stores, pane, vcx) = bench(cx);
            daemon.returns::<methods::TurnsSend>(
                serde_json::from_value(serde_json::json!({
                    "chatId": "chat-new",
                    "userMessageId": "m",
                    "assistantMessageId": "a",
                }))
                .unwrap(),
            );
            let held = daemon.hold::<methods::TurnsSend>();
            pane.update_in(vcx, |p, window, cx| {
                p.send_text("Hello".into(), vec![], window, cx)
            });
            stores.navigation.update(vcx, |n, cx| n.open("chat-b", cx));
            held.release();
            vcx.run_until_parked();
            assert_eq!(
                stores
                    .navigation
                    .read_with(vcx, |n, _| n.selected_chat().map(String::from)),
                Some("chat-b".to_string())
            );
        }
    }
}

/// Today as `yyyy-MM-dd` in local time, the title a draft saved as a note
/// gets (mobile's `DateFormat('yyyy-MM-dd')`).
fn today_title() -> String {
    chrono::Local::now().format("%Y-%m-%d").to_string()
}
