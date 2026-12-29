//! The Open WebUI account's Interface settings (`settings.interface`,
//! `settings.setInterface`), kept on its server so they follow the account
//! to the web and the phone: auto-generation, chat behaviour, display,
//! rendering, copying, input and voice switches. The transcript, composer
//! and speech read them from [`InterfaceStore::settings`]; Settings changes
//! them. A change goes to the daemon and the store shows what it answers.
//!
//! Fetched on every daemon session, after an account change, on
//! `settings.interfaceChanged` (another window's change) and when Settings
//! opens (a change made on the web or the phone meanwhile).

use conduit_daemon::RpcError;
use conduit_protocol::{InterfaceSettingsDto, InterfaceSettingsPatch, NoParams, methods};
use gpui_kit::{App, AsyncApp, Context, Task, WeakEntity};

use super::Stores;
use super::rpc::Rpc;

/// The events this store follows (with the session's account events).
pub const EVENTS: &[&str] = &[conduit_protocol::events::SETTINGS_INTERFACE_CHANGED];

pub struct InterfaceStore {
    rpc: Rpc,
    /// What the daemon last said the account's settings are; Open WebUI's
    /// defaults (and not available) until it has, and again from the
    /// moment another account takes charge.
    confirmed: InterfaceSettingsDto,
    /// Changes sent and not answered yet, in order: shown over
    /// [`Self::confirmed`] until each is answered, whatever a read that
    /// started before it says meanwhile.
    pending: Vec<(u64, InterfaceSettingsPatch)>,
    /// `confirmed` with `pending` applied: what is shown and acted on.
    settings: InterfaceSettingsDto,
    /// Why the last change was refused, until the next one.
    pub error: Option<RpcError>,
    /// The newest read: an older one's answer is dropped.
    fetch_round: u64,
    /// Bumped as another account takes charge: an answer for the one
    /// before is dropped.
    account_round: u64,
    /// The daemon's word for who is in charge; empty while it is not known.
    in_charge: String,
    next_save: u64,
    _fetch: Option<Task<()>>,
}

impl InterfaceStore {
    pub fn new(rpc: Rpc) -> Self {
        Self {
            rpc,
            confirmed: InterfaceSettingsDto::default(),
            pending: vec![],
            settings: InterfaceSettingsDto::default(),
            error: None,
            fetch_round: 0,
            account_round: 0,
            in_charge: String::new(),
            next_save: 0,
            _fetch: None,
        }
    }

    /// The settings as shown: the daemon's, with changes on their way.
    pub fn settings(&self) -> &InterfaceSettingsDto {
        &self.settings
    }

    /// The settings that apply: an account's when one is signed in, else
    /// Open WebUI's defaults (what Conduit does with no account).
    pub fn applied(cx: &App) -> InterfaceSettingsDto {
        cx.try_global::<crate::AppState>()
            .map(|s| s.stores.interface.read(cx).settings.clone())
            .filter(|s| s.available)
            .unwrap_or_else(without_account)
    }

    /// Another account is in charge (or the one in charge signed in
    /// again): nothing of the last account's settings applies, even if
    /// this account's own read then fails. Read anew.
    pub fn account_changed(&mut self, cx: &mut Context<Self>) {
        self.account_round += 1;
        super::held_pictures::let_go(cx);
        self.confirmed = InterfaceSettingsDto::default();
        self.pending.clear();
        self.error = None;
        self.show(cx);
        self.refresh(cx);
    }

    pub fn refresh(&mut self, cx: &mut Context<Self>) {
        self.fetch_round += 1;
        let (round, account) = (self.fetch_round, self.account_round);
        let call = self.rpc.call::<methods::SettingsInterface>(&NoParams);
        self._fetch = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    if s.fetch_round != round || s.account_round != account {
                        return;
                    }
                    match result {
                        Ok(settings) => {
                            s.confirmed = settings;
                            s.show(cx);
                        }
                        Err(e) => log::warn!("settings.interface: {e}"),
                    }
                });
            }),
        );
    }

    /// Who is in charge of the chats, as the newest event said it: the
    /// daemon's words for them, empty while they are not known.
    pub fn in_charge(&self) -> &str {
        &self.in_charge
    }

    /// Who is in charge where events were lost. The word known stays until the
    /// answer: another one is another account's, whose settings are read anew.
    fn ask_in_charge(&mut self, cx: &mut Context<Self>) {
        let account = self.account_round;
        let call = self.rpc.call::<methods::AccountsList>(&NoParams);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let Ok(list) = call.await else { return };
            let _ = this.update(cx, |s, cx| {
                // A change heard since says it better.
                if s.account_round == account && s.in_charge != list.in_charge {
                    s.in_charge = list.in_charge;
                    s.account_changed(cx);
                }
            });
        })
        .detach();
    }

    /// Recomputes what is shown from the daemon's copy and the changes on
    /// their way.
    fn show(&mut self, cx: &mut Context<Self>) {
        let shown = self
            .pending
            .iter()
            .fold(self.confirmed.clone(), |s, (_, p)| patched(&s, p));
        if self.settings != shown {
            self.settings = shown;
        }
        cx.notify();
    }

    /// Sends `patch`. Until the daemon answers, the switch shows as asked,
    /// so it does not flick back while the server saves; a refusal puts it
    /// back as the server keeps it and says so ([`Self::error`]).
    pub fn set(&mut self, patch: InterfaceSettingsPatch, cx: &mut Context<Self>) {
        self.set_then(patch, |_, _| {}, cx);
    }

    /// [`Self::set`], then `done` hears whether the account took it (false
    /// when refused, or when another account took charge meanwhile).
    pub fn set_then(
        &mut self,
        patch: InterfaceSettingsPatch,
        done: impl FnOnce(bool, &mut App) + 'static,
        cx: &mut Context<Self>,
    ) {
        self.next_save += 1;
        let (id, account) = (self.next_save, self.account_round);
        self.pending.push((id, patch.clone()));
        self.show(cx);
        let call = self.rpc.call::<methods::SettingsSetInterface>(&patch);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                if s.account_round != account {
                    done(false, cx);
                    return;
                }
                s.pending.retain(|(p, _)| *p != id);
                done(result.is_ok(), cx);
                match result {
                    Ok(settings) => {
                        s.error = None;
                        s.confirmed = settings;
                        // A read that started before this save answers with
                        // the copy from before it: dropped.
                        s.fetch_round += 1;
                    }
                    Err(e) => {
                        log::warn!("settings.setInterface: {e}");
                        s.error = Some(e);
                        // What the server keeps, should it have changed.
                        s.refresh(cx);
                    }
                }
                s.show(cx);
            });
        })
        .detach();
    }
}

/// What applies with no Open WebUI account: Open WebUI's defaults, except
/// that your messages show as typed, as Conduit has always shown them.
pub fn without_account() -> InterfaceSettingsDto {
    InterfaceSettingsDto {
        render_markdown_in_user_messages: false,
        ..Default::default()
    }
}

/// `settings` with `patch` applied, as the daemon will answer.
pub fn patched(
    settings: &InterfaceSettingsDto,
    patch: &InterfaceSettingsPatch,
) -> InterfaceSettingsDto {
    let mut s = settings.clone();
    macro_rules! take {
        ($($f:ident),*) => { $( if let Some(v) = patch.$f { s.$f = v; } )* };
    }
    take!(
        title_auto_generate,
        auto_follow_ups,
        auto_tags,
        scroll_on_response_generation,
        scroll_on_branch_change,
        chat_bubble,
        widescreen_mode,
        show_username,
        multi_model_tabs,
        chat_direction,
        render_markdown_in_user_messages,
        collapse_code_blocks,
        expand_details,
        detect_artifacts,
        copy_formatted,
        response_auto_copy,
        large_text_as_file,
        image_compression,
        image_compression_in_channels,
        response_auto_playback,
        speech_auto_send
    );
    if patch.set_image_compression_size {
        s.image_compression_width = patch.image_compression_width;
        s.image_compression_height = patch.image_compression_height;
    }
    s
}

/// Wires the store to the connection.
pub fn wire(stores: &Stores, cx: &mut App) {
    stores
        .connection
        .update(cx, |c, _| c.subscribe("interface", EVENTS, vec![]));
    let s = stores.interface.clone();
    cx.subscribe(&stores.connection, move |_, event, cx| {
        s.update(cx, |s, cx| s.on_connection(event, cx));
    })
    .detach();
    // Who is in charge before the first change. From then on the events say:
    // the list can be older than they are.
    let s = stores.interface.clone();
    cx.observe(&stores.accounts, move |accounts, cx| {
        if let Some(list) = &accounts.read(cx).list
            && s.read(cx).in_charge.is_empty()
        {
            let in_charge = list.in_charge.clone();
            s.update(cx, |s, _| s.in_charge = in_charge);
        }
    })
    .detach();
}

impl InterfaceStore {
    /// What the connection says. Anything after which another account may
    /// be in charge, or the daemon may have lost track of which (a new
    /// daemon session, a reconnect, events lost, local data reset, an
    /// account or sign-in change), drops the last account's settings
    /// before they are read again: a failed read never leaves them in
    /// force. Another window's change only reads them again, and so does a
    /// change to the accounts that leaves the same one in charge, as a
    /// server's new name.
    pub fn on_connection(
        &mut self,
        event: &super::connection::ConnectionEvent,
        cx: &mut Context<Self>,
    ) {
        use super::connection::ConnectionEvent;
        match event {
            ConnectionEvent::Connected { .. } | ConnectionEvent::LocalDataReset { .. } => {
                // One daemon session's word: the next list has the new one's.
                self.in_charge.clear();
                self.account_changed(cx);
            }
            ConnectionEvent::Gap => {
                self.account_changed(cx);
                self.ask_in_charge(cx);
            }
            ConnectionEvent::Daemon(event) => match event.as_ref() {
                conduit_protocol::Event::SettingsInterfaceChanged => self.refresh(cx),
                conduit_protocol::Event::AccountsChanged(changed) => {
                    let same = !changed.in_charge.is_empty() && changed.in_charge == self.in_charge;
                    self.in_charge.clone_from(&changed.in_charge);
                    if same {
                        self.refresh(cx);
                    } else {
                        self.account_changed(cx);
                    }
                }
                conduit_protocol::Event::AuthChanged => self.account_changed(cx),
                _ => {}
            },
            ConnectionEvent::Reachable => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;
    use conduit_protocol::ChatTextDirectionDto;
    use gpui_kit::{AppContext as _, TestAppContext};

    /// Display Multi-model Responses in Tabs shows as soon as it is
    /// changed, as every other switch does.
    #[test]
    fn the_tabs_switch_shows_at_once() {
        let shown = patched(
            &InterfaceSettingsDto::default(),
            &InterfaceSettingsPatch {
                multi_model_tabs: Some(true),
                ..Default::default()
            },
        );
        assert!(shown.multi_model_tabs);
    }

    #[gpui_kit::test]
    fn loads_then_shows_a_change_at_once_and_what_the_daemon_answers(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::SettingsInterface>(InterfaceSettingsDto {
            available: true,
            chat_bubble: false,
            ..Default::default()
        });
        daemon.returns::<methods::SettingsSetInterface>(InterfaceSettingsDto {
            available: true,
            chat_bubble: false,
            chat_direction: ChatTextDirectionDto::RightToLeft,
            widescreen_mode: true,
            ..Default::default()
        });
        let held = daemon.hold::<methods::SettingsSetInterface>();
        let store = cx.new(|_| InterfaceStore::new(daemon.rpc()));
        // Open WebUI's defaults until the daemon answers.
        assert!(store.read_with(cx, |s, _| s.settings().chat_bubble));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| !s.settings().chat_bubble));

        store.update(cx, |s, cx| {
            s.set(
                InterfaceSettingsPatch {
                    chat_direction: Some(ChatTextDirectionDto::RightToLeft),
                    ..Default::default()
                },
                cx,
            )
        });
        assert_eq!(
            store.read_with(cx, |s, _| s.settings().chat_direction),
            ChatTextDirectionDto::RightToLeft
        );
        // Shown as asked while the daemon saves.
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| !s.settings().widescreen_mode));
        held.release();
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(s.settings().widescreen_mode);
            assert!(s.error.is_none());
        });
        let sent = daemon.calls::<methods::SettingsSetInterface>();
        assert_eq!(sent[0]["chatDirection"], "rightToLeft");
        assert!(sent[0].get("chatBubble").is_none());
    }

    fn refused() -> conduit_daemon::RpcError {
        conduit_daemon::protocol::error(conduit_daemon::protocol::codes::INVALID_PARAMS, "no")
    }

    /// Another account in charge never runs on the last one's settings,
    /// even when its own read fails.
    #[gpui_kit::test]
    fn another_account_never_keeps_the_last_ones_settings(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::SettingsInterface>(InterfaceSettingsDto {
            available: true,
            speech_auto_send: true,
            ..Default::default()
        });
        let store = cx.new(|_| InterfaceStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| s.settings().speech_auto_send));
        daemon.on::<methods::SettingsInterface>(|_| Err(refused()));
        store.update(cx, |s, cx| s.account_changed(cx));
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(!s.settings().available);
            assert!(!s.settings().speech_auto_send);
        });
    }

    /// A refused change goes back to what the server keeps, and says so,
    /// even when the read after it fails too.
    #[gpui_kit::test]
    fn a_refused_change_goes_back_even_when_the_read_after_fails(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::SettingsInterface>(InterfaceSettingsDto {
            available: true,
            ..Default::default()
        });
        let store = cx.new(|_| InterfaceStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        daemon.on::<methods::SettingsSetInterface>(|_| Err(refused()));
        daemon.on::<methods::SettingsInterface>(|_| Err(refused()));
        store.update(cx, |s, cx| {
            s.set(
                InterfaceSettingsPatch {
                    speech_auto_send: Some(true),
                    ..Default::default()
                },
                cx,
            )
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(
                !s.settings().speech_auto_send,
                "the refused switch stayed on"
            );
            assert!(s.error.is_some());
        });
    }

    /// A read answering with the server's copy from before a change on its
    /// way leaves the change shown, and the change's own answer is kept.
    #[gpui_kit::test]
    fn a_change_on_its_way_survives_an_earlier_read(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::SettingsInterface>(InterfaceSettingsDto {
            available: true,
            ..Default::default()
        });
        daemon.returns::<methods::SettingsSetInterface>(InterfaceSettingsDto {
            available: true,
            widescreen_mode: true,
            ..Default::default()
        });
        let store = cx.new(|_| InterfaceStore::new(daemon.rpc()));
        let save = daemon.hold::<methods::SettingsSetInterface>();
        store.update(cx, |s, cx| {
            s.set(
                InterfaceSettingsPatch {
                    widescreen_mode: Some(true),
                    ..Default::default()
                },
                cx,
            )
        });
        // Another window's earlier change starts a read while this one is
        // on its way; the server answers it with its copy from before.
        let read = daemon.hold::<methods::SettingsInterface>();
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        read.release();
        cx.run_until_parked();
        assert!(
            store.read_with(cx, |s, _| s.settings().widescreen_mode),
            "the read from before the change put it back"
        );
        save.release();
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| s.settings().widescreen_mode));
    }

    /// A gap in the daemon's events (or a reconnect) may come with another
    /// account: its settings never stay in force when the read after fails.
    #[gpui_kit::test]
    fn a_gap_never_keeps_the_last_settings_when_the_read_fails(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::SettingsInterface>(InterfaceSettingsDto {
            available: true,
            response_auto_playback: true,
            ..Default::default()
        });
        let store = cx.new(|_| InterfaceStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        daemon.on::<methods::SettingsInterface>(|_| Err(refused()));
        store.update(cx, |s, cx| {
            s.on_connection(&crate::stores::connection::ConnectionEvent::Gap, cx)
        });
        cx.run_until_parked();
        store.read_with(cx, |s, _| {
            assert!(!s.settings().available);
            assert!(!s.settings().response_auto_playback);
        });
    }

    /// A read that started before a change, answering after the change was
    /// saved, never puts the old value back.
    #[gpui_kit::test]
    fn a_read_from_before_a_saved_change_is_dropped(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::SettingsInterface>(InterfaceSettingsDto {
            available: true,
            ..Default::default()
        });
        daemon.returns::<methods::SettingsSetInterface>(InterfaceSettingsDto {
            available: true,
            widescreen_mode: true,
            ..Default::default()
        });
        let store = cx.new(|_| InterfaceStore::new(daemon.rpc()));
        let read = daemon.hold::<methods::SettingsInterface>();
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        store.update(cx, |s, cx| {
            s.set(
                InterfaceSettingsPatch {
                    widescreen_mode: Some(true),
                    ..Default::default()
                },
                cx,
            )
        });
        cx.run_until_parked();
        read.release();
        cx.run_until_parked();
        assert!(
            store.read_with(cx, |s, _| s.settings().widescreen_mode),
            "the read from before the save put the old value back"
        );
    }

    /// The server's new name comes as an accounts change like any other. The
    /// account in charge keeps its settings, and a change on its way, even
    /// when the read after it fails; another one, or one not known, doesn't.
    #[gpui_kit::test]
    fn a_new_server_name_keeps_the_settings_and_another_account_does_not(cx: &mut TestAppContext) {
        use crate::stores::connection::ConnectionEvent;
        use conduit_protocol::{AccountsChanged, Event};
        let daemon = FakeDaemon::new();
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            let stores = Stores::for_test(daemon.rpc(), &scratch, cx);
            wire(&stores, cx);
            stores
        });
        let store = stores.interface.clone();
        // LibreChat in charge: there is no active Open WebUI account to go by.
        let changed = |in_charge: &str, cx: &mut TestAppContext| {
            let changed = AccountsChanged {
                in_charge: in_charge.into(),
                ..Default::default()
            };
            let event = ConnectionEvent::Daemon(Box::new(Event::AccountsChanged(changed)));
            (stores.connection).update(cx, |_, cx| cx.emit(event));
            cx.run_until_parked();
        };
        let read = |cx: &mut TestAppContext| {
            daemon.returns::<methods::SettingsInterface>(InterfaceSettingsDto {
                available: true,
                speech_auto_send: true,
                ..Default::default()
            });
            store.update(cx, |s, cx| s.refresh(cx));
            cx.run_until_parked();
            daemon.on::<methods::SettingsInterface>(|_| Err(refused()));
        };
        let shown = |cx: &mut TestAppContext| {
            store.read_with(cx, |s, _| {
                (s.settings().speech_auto_send, s.settings().widescreen_mode)
            })
        };
        stores.accounts.update(cx, |a, cx| {
            a.list = Some(conduit_protocol::AccountList {
                in_charge: "first".into(),
                ..Default::default()
            });
            cx.notify();
        });
        read(cx);
        let save = daemon.hold::<methods::SettingsSetInterface>();
        store.update(cx, |s, cx| {
            s.set(
                InterfaceSettingsPatch {
                    widescreen_mode: Some(true),
                    ..Default::default()
                },
                cx,
            )
        });
        changed("first", cx);
        assert_eq!(shown(cx), (true, true));
        changed("second", cx);
        assert!(
            !shown(cx).0,
            "another account ran on the last one's settings"
        );
        save.release();
        read(cx);
        changed("second", cx);
        assert!(shown(cx).0);
        for _ in 0..2 {
            changed("", cx);
            assert!(!shown(cx).0, "nobody known to be in charge kept them");
            read(cx);
        }
    }

    /// Who is in charge is one daemon session's word, and another account can
    /// have taken over where events were lost: the list says it anew, and the
    /// first change by the same account keeps the settings.
    #[gpui_kit::test]
    fn the_list_says_anew_who_is_in_charge(cx: &mut TestAppContext) {
        use crate::stores::connection::ConnectionEvent;
        use conduit_protocol::{AccountList, AccountsChanged, Event};
        let mut kept = vec![];
        for (what, now) in [
            ("a new session", "second"),
            ("local data reset", "second"),
            ("a gap", "first"),
            ("a switch in a gap", "second"),
        ] {
            let daemon = FakeDaemon::new();
            let scratch = crate::temp_dir_kept_for_test();
            let stores = cx.update(|cx| {
                let stores = Stores::for_test(daemon.rpc(), &scratch, cx);
                wire(&stores, cx);
                stores
            });
            let store = stores.interface.clone();
            let list = |in_charge: &str, cx: &mut TestAppContext| {
                daemon.returns::<methods::AccountsList>(AccountList {
                    in_charge: in_charge.into(),
                    ..Default::default()
                });
                stores.accounts.update(cx, |a, cx| a.refresh(cx));
                cx.run_until_parked();
            };
            list("first", cx);
            let event = match what {
                "a new session" => ConnectionEvent::Connected {
                    handshake: Box::new(crate::stores::session::tests::handshake(None)),
                    request: stores
                        .connection
                        .read_with(cx, |c, _| c.handshake_request()),
                },
                "local data reset" => ConnectionEvent::LocalDataReset {
                    moved_to: scratch.clone(),
                },
                _ => ConnectionEvent::Gap,
            };
            daemon.returns::<methods::AccountsList>(AccountList {
                in_charge: now.into(),
                ..Default::default()
            });
            // As the stores do on a new session.
            if event != ConnectionEvent::Gap {
                stores.accounts.update(cx, |a, cx| a.reset(cx));
            }
            store.update(cx, |s, cx| s.on_connection(&event, cx));
            list(now, cx);
            daemon.returns::<methods::SettingsInterface>(InterfaceSettingsDto {
                available: true,
                speech_auto_send: true,
                ..Default::default()
            });
            store.update(cx, |s, cx| s.refresh(cx));
            cx.run_until_parked();
            daemon.on::<methods::SettingsInterface>(|_| Err(refused()));
            let changed = AccountsChanged {
                in_charge: now.into(),
                ..Default::default()
            };
            let event = ConnectionEvent::Daemon(Box::new(Event::AccountsChanged(changed)));
            store.update(cx, |s, cx| s.on_connection(&event, cx));
            cx.run_until_parked();
            kept.push((
                what,
                store.read_with(cx, |s, _| s.settings().speech_auto_send),
            ));
        }
        assert!(kept.iter().all(|(_, kept)| *kept), "{kept:?}");
    }

    /// After a gap the list may name another account before its own change is
    /// heard: what was read for the last one goes.
    #[gpui_kit::test]
    fn another_account_named_after_a_gap_keeps_nothing(cx: &mut TestAppContext) {
        use crate::stores::connection::ConnectionEvent;
        let daemon = FakeDaemon::new();
        let on = InterfaceSettingsDto {
            available: true,
            speech_auto_send: true,
            ..Default::default()
        };
        daemon.returns::<methods::SettingsInterface>(on);
        daemon.returns::<methods::AccountsList>(conduit_protocol::AccountList {
            in_charge: "second".into(),
            ..Default::default()
        });
        let store = cx.new(|_| InterfaceStore::new(daemon.rpc()));
        store.update(cx, |s, _| s.in_charge = "first".into());
        let list = daemon.hold::<methods::AccountsList>();
        store.update(cx, |s, cx| s.on_connection(&ConnectionEvent::Gap, cx));
        cx.run_until_parked();
        assert!(store.read_with(cx, |s, _| s.settings().speech_auto_send));
        daemon.on::<methods::SettingsInterface>(|_| Err(refused()));
        list.release();
        cx.run_until_parked();
        assert!(!store.read_with(cx, |s, _| s.settings().speech_auto_send));
    }
}
