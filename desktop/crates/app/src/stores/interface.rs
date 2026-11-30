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
    /// What the daemon last said; Open WebUI's defaults (and not available)
    /// until it has.
    settings: InterfaceSettingsDto,
    /// Why the last change was refused, until the next one.
    pub error: Option<RpcError>,
    generation: u64,
    _fetch: Option<Task<()>>,
}

impl InterfaceStore {
    pub fn new(rpc: Rpc) -> Self {
        Self {
            rpc,
            settings: InterfaceSettingsDto::default(),
            error: None,
            generation: 0,
            _fetch: None,
        }
    }

    /// The settings as the daemon has them.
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

    pub fn refresh(&mut self, cx: &mut Context<Self>) {
        self.generation += 1;
        let generation = self.generation;
        let call = self.rpc.call::<methods::SettingsInterface>(&NoParams);
        self._fetch = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    if s.generation != generation {
                        return;
                    }
                    match result {
                        Ok(settings) => s.adopt(settings, cx),
                        Err(e) => log::warn!("settings.interface: {e}"),
                    }
                });
            }),
        );
    }

    fn adopt(&mut self, settings: InterfaceSettingsDto, cx: &mut Context<Self>) {
        if self.settings != settings {
            self.settings = settings;
            cx.notify();
        }
    }

    /// Sends `patch`; the store shows the daemon's answer. Until it comes,
    /// a switch shows as asked, so it does not flick back while the server
    /// saves.
    pub fn set(&mut self, patch: InterfaceSettingsPatch, cx: &mut Context<Self>) {
        self.settings = patched(&self.settings, &patch);
        cx.notify();
        // A later reply wins over an earlier fetch.
        self.generation += 1;
        let generation = self.generation;
        let call = self.rpc.call::<methods::SettingsSetInterface>(&patch);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| match result {
                Ok(settings) => {
                    s.error = None;
                    if s.generation == generation {
                        s.adopt(settings, cx);
                    }
                }
                Err(e) => {
                    log::warn!("settings.setInterface: {e}");
                    s.error = Some(e);
                    // What the server keeps, again.
                    s.refresh(cx);
                    cx.notify();
                }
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
        chat_direction,
        render_markdown_in_user_messages,
        collapse_code_blocks,
        expand_details,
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
        use super::connection::ConnectionEvent;
        match event {
            ConnectionEvent::Connected { .. } | ConnectionEvent::Gap => {
                s.update(cx, |s, cx| s.refresh(cx));
            }
            ConnectionEvent::Daemon(event) => match event.as_ref() {
                conduit_protocol::Event::SettingsInterfaceChanged
                | conduit_protocol::Event::AccountsChanged(_)
                | conduit_protocol::Event::AuthChanged => {
                    s.update(cx, |s, cx| s.refresh(cx));
                }
                _ => {}
            },
            ConnectionEvent::LocalDataReset { .. } => {}
        }
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;
    use conduit_protocol::ChatTextDirectionDto;
    use gpui_kit::{AppContext as _, TestAppContext};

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
}
