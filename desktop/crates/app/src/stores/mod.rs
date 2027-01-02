//! GPUI entities the views read.
//!
//! * [`connection`]: supervisor + RPC client, the connection status, and the
//!   event fan-out.
//! * [`session`]: auth, server status, Direct/Hermes signals and the
//!   tri-state route; [`accounts`]: the account list and its changes.
//! * [`ui_requests`]: `ui.request` → a queue, answered with `ui.respond`.
//! * [`router`]: `route.remap`; [`toasts`]: `notify.show` and the window's
//!   own notices.
//! * [`navigation`]: which chat the main window shows (the sidebar sets it,
//!   the chat pane follows it).
//! * [`chat_list`]: the sidebar's chats, folders, sync state and search;
//!   [`palette`]: the ⌘K palette's query and hits.
//! * [`areas`]: the sidebar's other areas (which ones the account can use,
//!   and their lists); [`sections`]: which sections are closed, per
//!   account.
//! * [`chat`]: one open chat (the chat pane's): its transcript, the live
//!   answer and this window's choices about it; [`composer`]: models,
//!   features, prompts and attachments for the next message.
//! * [`files`]: `/files` images (bearer token added) and attachment opening.
//! * [`settings`] and [`layout`]: preferences and window geometry.
//! * [`speech`]: read aloud, which the daemon runs and this window speaks.
//! * [`apple_models`]: Apple's on-device model, which the daemon's chats
//!   use and this window runs.
//! * [`location`]: the Mac's location, which the daemon asks for when a
//!   prompt names `{{USER_LOCATION}}`.
//! * [`call`]: a voice call, which the daemon runs and this window hears
//!   and, for a realtime voice, plays.
//! * [`calendar`] and [`tasks`]: the calendar's agenda and the scheduled
//!   tasks, as the daemon keeps them.
//! * [`shell`]: the macOS shell extras' state (links waiting for the main
//!   window, the hotkey, notification and login-item statuses).
//!
//! [`Stores`] owns them; [`Stores::install`] wires each to the daemon
//! events it follows. Every store mutates through the daemon and refetches;
//! none patches what the daemon answered.

pub mod accounts;
pub mod app_settings;
pub mod apple_models;
pub mod areas;
pub mod artifacts;
pub mod calendar;
pub mod call;
pub mod channel;
pub mod chat;
pub mod chat_list;
pub mod composer;
pub mod connection;
pub mod dictation;
pub mod files;
pub mod held_pictures;
pub mod hermes_admin;
pub mod hermes_agent_settings;
pub mod hermes_default_model;
pub mod hermes_fallbacks;
pub mod hermes_rooms;
pub mod hermes_tasks;
pub mod hermes_work;
pub mod interface;
pub mod layout;
pub mod leaving;
pub(crate) mod list_retry;
pub mod location;
pub mod media;
pub mod memories;
pub mod navigation;
pub mod notifications;
pub mod palette;
pub mod pressed;
pub mod profile;
pub mod prompts;
pub mod router;
pub mod rpc;
pub mod sections;
pub mod session;
pub mod settings;
pub mod shell;
pub mod speech;
pub mod tailscale;
pub mod tasks;
pub mod toasts;
pub mod ui_requests;
pub mod unsaved;
pub mod whose;

use conduit_protocol::{Event, NoParams, NoticeLevel, RefreshModels, events, methods};
use gpui_kit::{App, AppContext as _, Entity};

use accounts::{AccountsEvent, AccountsStore};
use areas::AreasStore;
use chat_list::ChatListStore;
use connection::{ConnectionEvent, ConnectionStore};
use navigation::Area;
use navigation::NavigationStore;
use palette::PaletteStore;
use router::RouterStore;
use sections::SectionsStore;
use session::{SessionEvent, SessionStore};
use toasts::ToastStore;
use ui_requests::UiRequestsStore;

use crate::views::sidebar_model::AreaHint;

/// A stamp for a read's answer (or a store forgetting one), in one order
/// across the stores: which of two stores' answers is the newer.
pub fn answered_now() -> u64 {
    static LAST: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    LAST.fetch_add(1, std::sync::atomic::Ordering::Relaxed) + 1
}

/// Whether a Hermes read failed as the sign-in there has ended.
pub fn hermes_signed_out(error: &conduit_daemon::RpcError) -> bool {
    error.args.get("reason").is_some_and(|r| r == "signedOut")
}

/// The session layer the sidebar and the chat view build on.
#[derive(Clone)]
pub struct Stores {
    pub connection: Entity<ConnectionStore>,
    pub accounts: Entity<AccountsStore>,
    pub session: Entity<SessionStore>,
    pub ui_requests: Entity<UiRequestsStore>,
    pub router: Entity<RouterStore>,
    pub toasts: Entity<ToastStore>,
    pub navigation: Entity<NavigationStore>,
    pub chat_list: Entity<ChatListStore>,
    pub palette: Entity<PaletteStore>,
    pub areas: Entity<AreasStore>,
    /// Hermes's connections, status, catalog, MCP servers and jobs.
    pub hermes_admin: Entity<hermes_admin::HermesAdminStore>,
    pub sections: Entity<SectionsStore>,
    /// Core's `AppSettings` and the socket's health (Settings, composer).
    pub app_settings: Entity<app_settings::AppSettingsStore>,
    /// The Open WebUI account's Interface settings (transcript, composer,
    /// speech, Settings).
    pub interface: Entity<interface::InterfaceStore>,
    pub memories: Entity<memories::MemoriesStore>,
    pub prompts: Entity<prompts::PromptsStore>,
    pub profile: Entity<profile::ProfileStore>,
    /// Settings › Notifications.
    pub notifications: Entity<notifications::NotificationsStore>,
    /// Read aloud: the reading, and this window's voice and player.
    pub speech: Entity<speech::SpeechStore>,
    /// A voice call: the call the daemon runs, and this window's ears and
    /// realtime audio.
    pub call: Entity<call::CallStore>,
    pub calendar: Entity<calendar::CalendarStore>,
    pub tasks: Entity<tasks::TasksStore>,
    pub artifacts: Entity<artifacts::SavedArtifactsStore>,
    /// Hermes's bots and Group Chats, and the room the main window shows.
    pub hermes_rooms: Entity<hermes_rooms::HermesRoomsStore>,
    /// Apple's on-device model: the Swift engine the daemon's chats use.
    pub apple: Entity<apple_models::AppleModelsStore>,
    /// The Mac's location services, for `{{USER_LOCATION}}`.
    pub location: Entity<location::LocationStore>,
    /// Embedded userspace Tailscale (`tailscale.*`).
    pub tailscale: Entity<tailscale::TailscaleStore>,
}

/// The session-wide events the stores follow (the views add their own scopes
/// with [`ConnectionStore::subscribe`]).
pub const SESSION_EVENTS: &[&str] = &[
    events::ACCOUNTS_CHANGED,
    events::UI_REQUEST,
    events::UI_SETTLED,
    events::NOTIFY_SHOW,
    events::ROUTE_REMAP,
    events::HERMES_CHANGED,
    events::CAPABILITIES_CHANGED,
    events::AUTH_CHANGED,
    events::SERVERS_CHANGED,
];

impl Stores {
    /// Stores over `rpc` for view tests: the connection never starts a
    /// daemon, and nothing is wired.
    #[cfg(test)]
    pub fn for_test(rpc: rpc::Rpc, scratch: &std::path::Path, cx: &mut App) -> Self {
        use conduit_daemon::paths::{AppPaths, Flavor};
        let connection = ConnectionStore::start(
            connection::ConnectionOptions {
                paths: AppPaths {
                    flavor: Flavor::Dev,
                    user_data: scratch.join("user-data"),
                    logs: scratch.join("logs"),
                },
                binary: std::path::PathBuf::from("/nonexistent/conduitd"),
                master_key: std::sync::Arc::new(|| {
                    connection::MasterKey::Failed(conduit_daemon::secrets::SecretError::Store(
                        "test".into(),
                    ))
                }),
                key_file: None,
                key_in_background: false,
                locale: "en".into(),
                client_version: "0".into(),
            },
            cx,
        );
        connection.update(cx, |c, _| c.set_rpc_for_test(rpc.clone()));
        let accounts = cx.new(|_| AccountsStore::new(rpc.clone()));
        unsaved::follow(&accounts, cx);
        let session = {
            let (rpc, accounts) = (rpc.clone(), accounts.clone());
            cx.new(|cx| SessionStore::new(rpc, accounts, cx))
        };
        let stores = Self {
            connection: connection.clone(),
            prompts: cx.new(|cx| prompts::PromptsStore::new(rpc.clone(), accounts.clone(), cx)),
            profile: cx.new(|cx| profile::ProfileStore::new(rpc.clone(), accounts.clone(), cx)),
            accounts,
            session,
            ui_requests: cx.new(|_| UiRequestsStore::new(rpc.clone())),
            router: cx.new(|_| RouterStore::new()),
            toasts: cx.new(|_| ToastStore::new()),
            navigation: cx.new(|_| NavigationStore::new()),
            chat_list: cx.new(|_| ChatListStore::new(rpc.clone())),
            palette: cx.new(|_| PaletteStore::new(rpc.clone())),
            areas: cx.new(|_| AreasStore::new(rpc.clone())),
            sections: cx.new(|_| SectionsStore::load(None)),
            app_settings: cx.new(|_| app_settings::AppSettingsStore::new(rpc.clone())),
            interface: cx.new(|_| interface::InterfaceStore::new(rpc.clone())),
            memories: cx.new(|_| memories::MemoriesStore::new(rpc.clone())),
            speech: cx.new(|cx| speech::SpeechStore::new(rpc.clone(), connection.clone(), cx)),
            call: cx.new(|cx| call::CallStore::new(rpc.clone(), connection, cx)),
            calendar: cx.new(|_| calendar::CalendarStore::new(rpc.clone())),
            tasks: cx.new(|_| tasks::TasksStore::new(rpc.clone())),
            artifacts: cx.new(|_| artifacts::SavedArtifactsStore::new(rpc.clone())),
            hermes_rooms: cx.new(|_| hermes_rooms::HermesRoomsStore::new(rpc.clone())),
            hermes_admin: cx.new(|_| hermes_admin::HermesAdminStore::new(rpc.clone())),
            apple: cx.new(|_| apple_models::AppleModelsStore::for_test(rpc.clone())),
            notifications: cx.new(|_| notifications::NotificationsStore::new(rpc.clone())),
            location: cx.new(|_| location::LocationStore::new(rpc.clone())),
            tailscale: cx.new(|_| tailscale::TailscaleStore::new(rpc)),
        };
        toasts::wire(&stores, cx);
        stores
    }

    /// Creates the stores over `connection` and wires the events.
    pub fn install(connection: Entity<ConnectionStore>, cx: &mut App) -> Self {
        let rpc = connection.read(cx).rpc();
        let accounts = cx.new(|_| AccountsStore::new(rpc.clone()));
        unsaved::follow(&accounts, cx);
        let session = {
            let accounts = accounts.clone();
            let rpc = rpc.clone();
            cx.new(|cx| SessionStore::new(rpc, accounts, cx))
        };
        let ui_requests = cx.new(|_| UiRequestsStore::new(rpc.clone()));
        let router = cx.new(|_| RouterStore::new());
        let toasts = cx.new(|_| ToastStore::new());
        let navigation = cx.new(|_| NavigationStore::new());
        let chat_list = cx.new(|_| ChatListStore::new(rpc.clone()));
        let palette = cx.new(|_| PaletteStore::new(rpc.clone()));
        let areas = cx.new(|_| AreasStore::new(rpc.clone()));
        let hermes_admin = cx.new(|_| hermes_admin::HermesAdminStore::new(rpc.clone()));
        let sections_file = connection
            .read(cx)
            .paths()
            .user_data
            .join("sidebar-sections.json");
        let sections = cx.new(|_| SectionsStore::load(Some(sections_file)));
        let app_settings = cx.new(|_| app_settings::AppSettingsStore::new(rpc.clone()));
        let interface = cx.new(|_| interface::InterfaceStore::new(rpc.clone()));
        let memories = cx.new(|_| memories::MemoriesStore::new(rpc.clone()));
        let prompts = cx.new(|cx| prompts::PromptsStore::new(rpc.clone(), accounts.clone(), cx));
        let profile = cx.new(|cx| profile::ProfileStore::new(rpc.clone(), accounts.clone(), cx));
        let notifications = cx.new(|_| notifications::NotificationsStore::new(rpc.clone()));
        let speech = {
            let connection = connection.clone();
            let rpc = rpc.clone();
            cx.new(|cx| speech::SpeechStore::new(rpc, connection, cx))
        };
        let call = {
            let connection = connection.clone();
            let rpc = rpc.clone();
            let accounts = accounts.clone();
            cx.new(|cx| {
                let mut call = call::CallStore::new(rpc, connection, cx);
                call.accounts = Some(accounts);
                call
            })
        };
        let calendar = cx.new(|_| calendar::CalendarStore::new(rpc.clone()));
        let tasks = cx.new(|_| tasks::TasksStore::new(rpc.clone()));
        let artifacts = cx.new(|_| artifacts::SavedArtifactsStore::new(rpc.clone()));
        let hermes_rooms = cx.new(|_| hermes_rooms::HermesRoomsStore::new(rpc.clone()));
        let apple = {
            let rpc = rpc.clone();
            cx.new(|cx| apple_models::AppleModelsStore::new(rpc, cx))
        };
        let location = cx.new(|_| location::LocationStore::new(rpc.clone()));
        let tailscale = cx.new(|_| tailscale::TailscaleStore::new(rpc.clone()));
        let stores = Self {
            connection: connection.clone(),
            accounts,
            session,
            ui_requests,
            router,
            toasts,
            navigation,
            chat_list,
            palette,
            areas,
            hermes_admin,
            sections,
            app_settings,
            interface,
            memories,
            prompts,
            profile,
            notifications,
            speech,
            call,
            calendar,
            tasks,
            artifacts,
            hermes_rooms,
            apple,
            location,
            tailscale,
        };
        connection.update(cx, |c, _| c.subscribe("session", SESSION_EVENTS, vec![]));
        toasts::wire(&stores, cx);
        chat_list::wire(&stores, cx);
        list_retry::wire(&stores, cx);
        areas::wire(&stores, cx);
        hermes_admin::wire(&stores, cx);
        app_settings::wire(&stores, cx);
        interface::wire(&stores, cx);
        memories::wire(&stores, cx);
        prompts::wire(&stores, cx);
        profile::wire(&stores, cx);
        notifications::wire(&stores, cx);
        speech::wire(&stores, cx);
        call::wire(&stores, cx);
        calendar::wire(&stores, cx);
        tasks::wire(&stores, cx);
        artifacts::wire(&stores, cx);
        files::wire(&stores, cx);
        hermes_rooms::wire(&stores, cx);
        apple_models::wire(&stores, cx);
        location::wire(&stores, cx);
        tailscale::wire(&stores, cx);
        crate::views::account_menu::wire(&stores, cx);
        crate::views::hermes_sign_in::wire(&stores, cx);
        {
            // The server answers again after the window opened without it:
            // the session (a token may have lapsed meanwhile) and the chat
            // list (the daemon pulls on a list) catch up without a relaunch.
            let s = stores.clone();
            cx.subscribe(&stores.session, move |_, event, cx| match event {
                SessionEvent::ServerBack => {
                    s.session.update(cx, |s, cx| s.refresh(cx));
                    if s.session.read(cx).route(cx) == session::Route::Main {
                        s.chat_list.update(cx, |c, cx| {
                            c.refresh(cx);
                            c.refresh_sync(cx);
                        });
                    }
                }
            })
            .detach();
        }
        {
            let s = stores.clone();
            cx.subscribe(&connection, move |_, event, cx| s.on_connection(event, cx))
                .detach();
        }
        stores
    }

    pub(crate) fn on_connection(&self, event: &ConnectionEvent, cx: &mut App) {
        match event {
            ConnectionEvent::Connected { handshake, request } => {
                self.ui_requests.update(cx, |u, cx| u.reset(cx));
                self.router.update(cx, |r, _| r.reset());
                let request = request.clone();
                let process = self.connection.read(cx).process();
                self.accounts.update(cx, |a, _| a.on_daemon(process));
                self.session
                    .update(cx, |s, cx| s.on_connected(handshake, request, cx));
            }
            ConnectionEvent::Gap => {
                self.accounts.update(cx, |a, cx| a.refresh(cx));
                self.session.update(cx, |s, cx| s.refresh(cx));
            }
            ConnectionEvent::LocalDataReset { .. } => {}
            ConnectionEvent::Daemon(event) => self.on_event(event, cx),
            ConnectionEvent::Reachable => self.read_failed_again(cx),
        }
    }

    /// The sidebar footer's Sync Now: one read of every list the sidebar
    /// shows, each setup's (the chats and the sync's state; the shown
    /// areas' lists, Hermes's and Hidden Chats among them; Hermes's bots and
    /// rooms), whether its last read failed or not. No retry follows.
    pub fn sync_now(&self, cx: &mut App) {
        self.chat_list.update(cx, |c, cx| c.refresh_sync(cx));
        self.areas.update(cx, |a, cx| a.refresh_all(cx));
        self.hermes_rooms.update(cx, |h, cx| h.refresh(cx));
        let rpc = self.connection.read(cx).rpc();
        // A pull now: the daemon holds one that a plain list prompts back for
        // a while after the last.
        let pull = rpc.call::<methods::ChatsRefresh>(&NoParams);
        let chats = self.chat_list.downgrade();
        cx.spawn(async move |cx| {
            if let Err(e) = pull.await {
                log::warn!("chats.refresh: {e}");
            }
            chats.update(cx, |c, cx| c.refresh(cx)).ok();
        })
        .detach();
        // The models too, behind the lists shown (`models.changed`).
        let read = rpc.call::<methods::ModelsRefresh>(&RefreshModels {
            asked: true,
            ..Default::default()
        });
        cx.background_spawn(read).detach();
        // Of what had failed, somebody waits for these reads.
        self.read_hermes_again(cx);
    }

    /// The network came back, or the machine woke: every list whose last
    /// read failed is read once more, and nothing else. Each store decides
    /// what of its own failed (and is not being read already); a store
    /// with a failed state of its own adds its `read_failed_again` here.
    /// The Workspace pane's lists follow [`ConnectionEvent::Reachable`]
    /// themselves (they are the pane's).
    pub fn read_failed_again(&self, cx: &mut App) {
        self.session.update(cx, |s, cx| s.read_failed_again(cx));
        self.areas.update(cx, |a, cx| a.read_failed_again(cx));
        self.hermes_rooms
            .update(cx, |h, cx| h.read_failed_again(cx));
        self.hermes_admin
            .update(cx, |h, cx| h.read_failed_again(cx));
        if self.session.read(cx).route(cx) == session::Route::Main {
            self.chat_list.update(cx, |c, cx| c.read_failed_again(cx));
        }
    }

    /// The sidebar shows Hermes's side anew, or its window comes to the
    /// front: what of its lists could not be read is read once more, and the
    /// conversations if they were read a while ago. Nothing else tells that
    /// the gateway is back.
    pub fn look_at_hermes(&self, cx: &mut App) {
        self.read_hermes(false, cx);
    }

    /// [`Self::look_at_hermes`] as somebody asks for it (Try Again, Sync Now, signed in).
    pub fn read_hermes_again(&self, cx: &mut App) {
        self.read_hermes(true, cx);
    }

    /// Where the sign-in has ended, the message and its button stay through a read that
    /// nobody `asked` for: they are what helps, and the read is only a try.
    fn read_hermes(&self, asked: bool, cx: &mut App) {
        self.areas.update(cx, |a, cx| {
            let ended = a.hermes_signed_out && a.failed.contains(&Area::Hermes);
            a.read_failed_hermes_again(asked || !ended, cx);
            a.read_old_hermes_again(cx);
        });
        self.hermes_rooms.update(cx, |h, cx| {
            let ended = h.signed_out();
            h.read_failed_lists_again(asked || !ended, cx)
        });
        self.hermes_admin
            .update(cx, |h, cx| h.read_failed_jobs_again(cx));
    }

    /// Try Again on `area`'s message `hint`. Of Hermes's lists, what failed
    /// and isn't being read already: a healthy one is left alone.
    pub fn try_area_again(&self, area: Area, hint: AreaHint, cx: &mut App) {
        match (area, hint) {
            // The conversations' message speaks for the bots and rooms.
            (Area::Hermes, AreaHint::Failed | AreaHint::SignedOut) => self.read_hermes_again(cx),
            (Area::Hermes, AreaHint::BotsFailed | AreaHint::RoomsFailed) => self
                .hermes_rooms
                .update(cx, |h, cx| h.read_failed_lists_again(true, cx)),
            (Area::Hermes, _) => self
                .areas
                .update(cx, |a, cx| a.read_failed_hermes_again(true, cx)),
            _ => self.areas.update(cx, |a, cx| a.refresh(area, cx)),
        }
    }

    /// A chat's id moved (`route.remap`): what shows it follows, the page
    /// noted as the Hermes connection's with it, and the reads on their way.
    pub(crate) fn on_route_remap(&self, from: String, to: String, cx: &mut App) {
        self.navigation
            .update(cx, |n, cx| n.on_remap(&from, &to, cx));
        let shown = self.navigation.read(cx).selection().clone();
        self.hermes_admin
            .update(cx, |a, _| a.on_remap(&from, &to, &shown));
        self.ui_requests
            .update(cx, |u, cx| u.on_remap(&from, &to, cx));
        self.router.update(cx, |r, cx| r.on_remap(from, to, cx));
    }

    fn on_event(&self, event: &Event, cx: &mut App) {
        match event {
            Event::AccountsChanged(changed) => {
                self.accounts.update(cx, |a, cx| {
                    a.told_active(changed.active_account_id.as_deref(), cx);
                    a.refresh(cx);
                });
                // A session read still on its way holds the list from before
                // the change: it starts over, so it never adopts that list.
                self.session.update(cx, |s, cx| s.refresh(cx));
            }
            Event::UiRequest(request) => {
                let request = request.clone();
                self.ui_requests
                    .update(cx, |u, cx| u.on_request(request, cx));
            }
            Event::UiSettled(settled) => {
                let id = settled.request_id.clone();
                self.ui_requests.update(cx, |u, cx| u.on_settled(&id, cx));
            }
            Event::NotifyShow(notice) => {
                let (level, message) = (notice.level, notice.message.clone());
                self.toasts.update(cx, |t, cx| t.show(level, message, cx));
            }
            Event::RouteRemap(remap) => {
                self.on_route_remap(remap.from_id.clone(), remap.to_id.clone(), cx);
            }
            Event::HermesChanged(_) => self.session.update(cx, |s, cx| s.refresh(cx)),
            // A second step, or a kept session turned away by its server:
            // the account list stays the same, so the session asks again.
            Event::AuthChanged => self.session.update(cx, |s, cx| s.refresh(cx)),
            // What decides the route may have changed with them: Apple's
            // on-device model, which answers only once the window's engine
            // says so (after launch, and after the core's first onboarding
            // answer), makes Direct usable. The whole session is asked
            // again, as a Hermes change does.
            Event::CapabilitiesChanged => self.session.update(cx, |s, cx| {
                s.refresh(cx);
                s.refresh_capabilities(cx);
                s.refresh_server(cx);
            }),
            // Which can be that the core found the server gone, or back.
            Event::ServersChanged(_) => {
                self.session.update(cx, |s, cx| s.refresh_server(cx));
            }
            _ => {}
        }
    }

    /// Shows account notices as toasts. `word` turns one into text.
    pub fn toast_account_notices(
        &self,
        word: impl Fn(&accounts::AccountNotice, &App) -> Option<(NoticeLevel, String)> + 'static,
        cx: &mut App,
    ) {
        let toasts = self.toasts.clone();
        cx.subscribe(&self.accounts, move |_, event, cx| {
            if let AccountsEvent::Notice(notice) = event
                && let Some((level, text)) = word(notice, cx)
            {
                toasts.update(cx, |t, cx| t.outlasting(|t| t.show(level, text, cx)));
            }
        })
        .detach();
    }
}

#[cfg(test)]
pub(crate) mod event_tests {
    use conduit_protocol::AccountsChanged;
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;

    #[gpui_kit::test]
    fn a_model_that_answers_after_launch_takes_the_window_out_of_onboarding(
        cx: &mut TestAppContext,
    ) {
        use crate::stores::session::tests::{auth, handshake, request};
        use crate::stores::session::{Backend, Route};
        use conduit_protocol::{AuthPhase, DirectConnectionList};

        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| Stores::for_test(daemon.rpc(), &scratch, cx));
        // A cold launch with Apple On-Device as the only Direct model,
        // before the window's engine has said it answers: the core says
        // onboarding.
        daemon.returns::<methods::AccountsList>(list(vec![]));
        daemon.returns::<methods::AuthStatus>(auth(AuthPhase::Unauthenticated, false));
        daemon.on::<methods::SystemHandshake>(|_| Ok(serde_json::json!({"needsOnboarding": true})));
        daemon.returns::<methods::DirectList>(DirectConnectionList {
            preferred: true,
            ..Default::default()
        });
        stores
            .session
            .update(cx, |s, cx| s.on_connected(&handshake(None), request(), cx));
        cx.run_until_parked();
        assert_eq!(
            stores.session.read_with(cx, |s, cx| s.route(cx)),
            Route::Onboarding
        );

        // The model answers: the daemon's capabilities change with it.
        daemon
            .on::<methods::SystemHandshake>(|_| Ok(serde_json::json!({"needsOnboarding": false})));
        daemon.returns::<methods::DirectList>(DirectConnectionList {
            preferred: true,
            usable: true,
            ..Default::default()
        });
        cx.update(|cx| stores.on_event(&Event::CapabilitiesChanged, cx));
        cx.run_until_parked();
        assert_eq!(
            stores.session.read_with(cx, |s, cx| s.route(cx)),
            Route::Main
        );
        assert_eq!(
            stores.session.read_with(cx, |s, cx| s.backend(cx)),
            Some(Backend::Direct)
        );
    }

    /// The core found the account's server gone, or back: said and taken back with its
    /// word, not at the next look the window takes by itself.
    #[gpui_kit::test]
    fn the_cores_word_on_the_server_is_the_windows(cx: &mut TestAppContext) {
        use crate::stores::session::tests::server;
        use conduit_protocol::{ServerReachability, ServersChanged};

        assert!(SESSION_EVENTS.contains(&events::SERVERS_CHANGED));
        let daemon = FakeDaemon::new();
        let (stores, _scratch) = over_network(&daemon, cx);
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        for (how, gone) in [
            (ServerReachability::Reachable, false),
            (ServerReachability::Unreachable, true),
            (ServerReachability::Reachable, false),
        ] {
            daemon.returns::<methods::ServersStatus>(server(how));
            let told = Event::ServersChanged(ServersChanged {
                server_id: Some("a".into()),
            });
            cx.update(|cx| stores.on_event(&told, cx));
            cx.run_until_parked();
            let session = &stores.session;
            assert!(session.read_with(cx, |s, _| s.server.is_some()), "{how:?}");
            assert_eq!(
                session.read_with(cx, |s, cx| s.server_unreachable(cx)),
                gone,
                "{how:?}"
            );
        }
        assert_eq!(daemon.calls::<methods::ServersStatus>().len(), 3);
    }

    /// Sync Now has the chats pulled, which the daemon holds back for a plain
    /// list, and then lists them, also when the pull failed.
    #[gpui_kit::test]
    fn sync_now_always_pulls_the_chats(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let (stores, _scratch) = over_network(&daemon, cx);
        for pressed in 1..=2 {
            cx.update(|cx| stores.sync_now(cx));
            cx.run_until_parked();
            assert_eq!(daemon.calls::<methods::ChatsRefresh>().len(), pressed);
            assert_eq!(daemon.calls::<methods::ChatsList>().len(), pressed);
        }
    }

    #[gpui_kit::test]
    fn an_older_session_read_never_brings_back_the_last_account(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| Stores::for_test(daemon.rpc(), &scratch, cx));
        let on_a = list(vec![
            account("a", "Avery", true, true),
            account("b", "Blake", false, true),
        ]);
        let on_b = list(vec![
            account("a", "Avery", false, true),
            account("b", "Blake", true, true),
        ]);
        daemon.returns::<methods::AccountsList>(on_a);
        let held = daemon.hold::<methods::AccountsList>();
        // The session's read, answered with the list before the switch.
        stores.session.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        // The switch, and its accounts.changed.
        daemon.returns::<methods::AccountsList>(on_b);
        cx.update(|cx| {
            stores.on_event(
                &Event::AccountsChanged(AccountsChanged {
                    active_account_id: Some("b".into()),
                    ..Default::default()
                }),
                cx,
            )
        });
        cx.run_until_parked();
        held.release();
        cx.run_until_parked();
        let active = stores
            .accounts
            .read_with(cx, |a, _| a.active().map(|a| a.id.clone()));
        assert_eq!(active.as_deref(), Some("b"));
    }

    /// Stores over `daemon` that hear the connection's events, as
    /// [`Stores::install`] wires them, and the scratch folder they keep.
    pub(crate) fn over_network(
        daemon: &crate::stores::rpc::fake::FakeDaemon,
        cx: &mut TestAppContext,
    ) -> (Stores, tempfile::TempDir) {
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            let stores = Stores::for_test(daemon.rpc(), &scratch, cx);
            let s = stores.clone();
            cx.subscribe(&stores.connection, move |_, event, cx| {
                s.on_connection(event, cx)
            })
            .detach();
            stores
        });
        (stores, temp)
    }

    /// The system's network monitor says offline, then online.
    pub(crate) fn offline_then_online(stores: &Stores, cx: &mut TestAppContext) {
        stores
            .connection
            .update(cx, |c, cx| c.set_online(false, cx));
        cx.run_until_parked();
        stores.connection.update(cx, |c, cx| c.set_online(true, cx));
        cx.run_until_parked();
    }

    /// A read the gateway could not answer.
    pub(crate) fn unreachable() -> conduit_daemon::RpcError {
        conduit_daemon::protocol::error("hermes.unreachable", "gateway unreachable")
    }
}
