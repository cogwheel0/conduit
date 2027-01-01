//! The terminal inside a chat, as mobile's chat page has it:
//!
//! * a model's terminal tool showing a file (`terminal.displayFile`, Open
//!   WebUI 0.13's `terminal:display_file`) opens it over the chat, read
//!   through the chat's own terminal session;
//! * the header's Computer button, offered when the Computer setting is on
//!   and the chat's terminal has a Desktop or a Browser (`computer.status`);
//! * the composer's Terminal section: which server the chat's tool uses.

use std::collections::HashMap;
use std::rc::Rc;

use conduit_protocol::{
    ChatFileTerminalDto, ComputerScope, ComputerStatus, TerminalAttach, TerminalDisplayFile,
    TerminalScope, TerminalSelect, TerminalServerDto, TerminalServers, methods,
};
use futures::FutureExt as _;
use futures::future::Shared;
use gpui_kit::{AnyWindowHandle, App, AsyncApp, Entity, Global, Task, Window};

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::accounts::InSession;
use crate::stores::areas::Refused;
use crate::stores::composer::ComposerStore;
use crate::stores::rpc::Rpc;

use super::viewer::{Asked, Turn, Until};

/// A chat, a server, and the model asked for, if any.
type ShowKey = (String, String, Option<String>);

/// Handles attached for showing files, or being attached: a chat's file
/// requests reuse its session. One goes on without the click that asked for
/// it, so that the next request has it.
/// They belong to the account session they were attached in.
#[derive(Default)]
struct ShowHandles {
    of: Option<InSession>,
    by_key: HashMap<ShowKey, (Rc<()>, Attached)>,
}

type Attached = Shared<Task<Result<String, bool>>>;

impl Global for ShowHandles {}

/// The server a chat's terminal tool uses: the selected one if the chat
/// may use it, else none.
pub fn chat_server(servers: &TerminalServers) -> Option<&TerminalServerDto> {
    let selected = servers.selected_id.as_deref()?;
    servers.servers.iter().find(|s| s.id == selected)
}

/// Opens `request`'s file over the chat in `window`, unless a file someone
/// clicked there may still open, or one is asked for meanwhile. It takes the
/// place of the one being opened only once it has a terminal to come from.
pub fn display_file(
    stores: Stores,
    window: AnyWindowHandle,
    request: TerminalDisplayFile,
    cx: &mut App,
) {
    let rpc = stores.connection.read(cx).rpc();
    let until = Until::new(&stores, |_| true, cx);
    let turn = Turn::new(window, false, until.clone(), cx);
    cx.spawn(async move |cx| {
        let chat = request.chat_id;
        let servers = match rpc
            .call::<methods::TerminalServers>(&TerminalScope {
                scope_id: chat.clone(),
            })
            .await
        {
            Ok(servers) => servers,
            Err(e) => {
                log::warn!("terminal.servers for a shown file: {e}");
                return;
            }
        };
        let Some(server) = chat_server(&servers).map(|s| s.id.clone()) else {
            log::info!("a shown file, but the chat has no terminal selected");
            return;
        };
        let asked = Asked {
            path: request.path,
            page: request.page,
            failed: cx.update(|cx| cx.l10n().terminal_failed_to_load_files()),
        };
        let key = (chat, server, request.model_id);
        cx.update(|cx| {
            let opening =
                cx.spawn(async move |cx| open_file(stores, key, asked, until, window, cx).await);
            super::viewer::opens(turn, opening, cx);
        });
    })
    .detach();
}

/// Opens a file an answer in `chat` shows, clicked, from the terminal it names
/// (`at`): the daemon finds that among the account's own, selected or not, and
/// refuses any other. Nothing opens, or is said, where `still` denies it by
/// then, or once another file is clicked in `window`.
pub fn open_shown_file(
    stores: Stores,
    chat: String,
    at: ChatFileTerminalDto,
    still: impl Fn(&App) -> bool + 'static,
    window: &mut Window,
    cx: &mut App,
) {
    let asked = Asked {
        path: at.path,
        page: at.page,
        failed: cx.l10n().native_chat_page_file_not_opened(),
    };
    let key = (chat, at.server_id, at.model_id);
    let window = window.window_handle();
    let until = Until::new(&stores, still, cx);
    let turn = Turn::new(window, true, until.clone(), cx);
    let opening = cx.spawn(async move |cx| open_file(stores, key, asked, until, window, cx).await);
    super::viewer::opens(turn, opening, cx);
}

async fn open_file(
    stores: Stores,
    key: ShowKey,
    asked: Asked,
    until: Until,
    window: AnyWindowHandle,
    cx: &mut AsyncApp,
) {
    let attached = cx.update(|cx| {
        let rpc = stores.connection.read(cx).rpc();
        until
            .holds(cx)
            .then(|| attached(&rpc, key, &until.began, cx))
    });
    let Some(attached) = attached else {
        return;
    };
    let handle = attached.await;
    let shown = window.update(cx, |_, window, cx| {
        if !until.holds(cx) {
            return None;
        }
        match handle {
            Ok(handle) => Some(super::viewer::show(
                stores, handle, asked, until, window, cx,
            )),
            Err(session_ended) => {
                if !session_ended {
                    stores.toasts.update(cx, |t, cx| {
                        t.show(conduit_protocol::NoticeLevel::Error, asked.failed, cx)
                    });
                }
                None
            }
        }
    });
    if let Ok(Some(shown)) = shown {
        shown.await;
    }
}

/// The handle kept for `key`, or a new one. A refused one, which says whether
/// the session had ended, isn't kept: the next ask tries again. Nor is one
/// asked for with no model: it is on the machine of the model the chat has as
/// the daemon attaches, and may have another by the next.
fn attached(rpc: &Rpc, key: ShowKey, began: &InSession, cx: &mut App) -> Attached {
    let kept = cx.try_global::<ShowHandles>().and_then(|h| h.of.clone());
    if !kept.is_some_and(|of| of.lasts(cx)) {
        cx.set_global(ShowHandles {
            of: Some(began.clone()),
            ..Default::default()
        });
    }
    let keeps = key.2.is_some();
    if let Some((_, known)) = cx.default_global::<ShowHandles>().by_key.get(&key) {
        return known.clone();
    }
    let call = rpc.call::<methods::TerminalAttach>(&TerminalAttach {
        server_id: key.1.clone(),
        scope_id: key.0.clone(),
        model_id: key.2.clone(),
        account_id: began.account(cx),
    });
    let mine = Rc::new(());
    let (asked, me) = (key.clone(), mine.clone());
    let attaching = cx.spawn(async move |cx| match call.await {
        Ok(attached) => Ok(attached.handle),
        Err(e) => {
            log::warn!("terminal.attach for a shown file: {e}");
            cx.update(|cx| {
                let handles = &mut cx.default_global::<ShowHandles>().by_key;
                if handles
                    .get(&asked)
                    .is_some_and(|(of, _)| Rc::ptr_eq(of, &me))
                {
                    handles.remove(&asked);
                }
            });
            Err(e.code.as_str() == super::viewer::SESSION_ENDED)
        }
    });
    let attaching = attaching.shared();
    if keeps {
        let handles = cx.default_global::<ShowHandles>();
        handles.by_key.insert(key, (mine, attaching.clone()));
    }
    attaching
}

/// Forgets `handle`, whose session has ended by the daemon's word.
pub fn forget_handle(handle: &str, cx: &mut App) {
    let handles = &mut cx.default_global::<ShowHandles>().by_key;
    handles.retain(|_, (_, of)| !matches!(of.peek(), Some(Ok(known)) if known == handle));
}

/// What the header offers for a chat.
#[derive(Clone, Debug, PartialEq)]
pub struct ComputerOffer {
    pub chat_id: String,
    pub status: ComputerStatus,
}

impl ComputerOffer {
    /// The header shows Computer.
    pub fn available(&self) -> bool {
        self.status.enabled && (self.status.desktop || self.status.browser)
    }
}

/// Asks whether `chat_id`'s header offers Computer.
pub fn computer_status(rpc: &Rpc, chat_id: String, cx: &mut App) -> Task<Option<ComputerOffer>> {
    let call = rpc.call::<methods::ComputerStatus>(&ComputerScope {
        chat_id: chat_id.clone(),
        terminal_handle: None,
    });
    cx.background_executor().spawn(async move {
        match call.await {
            Ok(status) => Some(ComputerOffer { chat_id, status }),
            Err(e) => {
                log::warn!("computer.status: {e}");
                None
            }
        }
    })
}

/// The composer's Terminal section for `chat` (None: a new chat): each
/// terminal's id, name, whether chats use it, and whether it is one of the
/// user's devices. One that needs a saved chat waits until the chat is
/// saved, as mobile's section does.
pub fn offered(
    servers: &[TerminalServerDto],
    selected: Option<&str>,
    chat: Option<&str>,
) -> Vec<(String, String, bool, bool)> {
    let saved = chat.is_some_and(is_saved_chat);
    servers
        .iter()
        // The selected one stays, so a chat that can't use it can still
        // clear it.
        .filter(|t| !t.page_only)
        .filter(|t| saved || !t.requires_saved_chat || selected == Some(t.id.as_str()))
        .map(|t| {
            let name = if t.name.trim().is_empty() {
                t.id.clone()
            } else {
                t.name.clone()
            };
            (
                t.id.clone(),
                name,
                selected == Some(t.id.as_str()),
                t.device,
            )
        })
        .collect()
}

/// Whether `chat` is one the server holds, by core's
/// `isSavedTerminalChatScopeId`, which conduitd's `terminal.select` applies:
/// a temporary chat keeps a local id and the server has no chat for it.
pub fn is_saved_chat(chat: &str) -> bool {
    let id = chat.trim();
    !id.is_empty()
        && id != "sidebar-terminal"
        && !["local:", "temporary:", "channel:"]
            .iter()
            .any(|prefix| id.starts_with(prefix))
}

/// Selects `server` for chats (None: no terminal) from `chat` (None: no
/// chat, or a new one), as the composer's Terminal section toggles it.
/// Answers the servers as they now stand, or what is in force where it was refused or
/// they could not be read.
pub fn select_server(
    rpc: &Rpc,
    server: Option<String>,
    chat: Option<String>,
    cx: &mut App,
) -> Task<Result<TerminalServers, Refused>> {
    let call = rpc.call::<methods::TerminalSelect>(&TerminalSelect {
        server_id: server,
        scope_id: chat.unwrap_or_default(),
    });
    cx.background_executor().spawn(async move {
        match call.await {
            Ok(servers) => Ok(servers),
            Err(e) => {
                log::warn!("terminal.select: {e}");
                let picked = e.args.get("selectedId");
                Err(picked.map(|id| Some(id.clone()).filter(|id| !id.is_empty())))
            }
        }
    })
}

/// The composer's Terminal section in `chat`, where each has its own: `id` becomes
/// its terminal, or (it was `now` already) none. No other chat's changes.
pub fn toggle_chats_own(
    id: String,
    chat: String,
    now: Option<String>,
    composer: Entity<ComposerStore>,
    cx: &mut App,
) {
    let Some(stores) = cx.try_global::<crate::AppState>().map(|s| s.stores.clone()) else {
        return;
    };
    let name = (stores.areas.read(cx).terminals.iter().flatten())
        .find(|t| t.id == id && !t.name.trim().is_empty())
        .map_or_else(|| id.clone(), |t| t.name.clone());
    let next = (now.as_deref() != Some(id.as_str())).then_some(id);
    let rpc = stores.connection.read(cx).rpc();
    let began = InSession::now(&stores.accounts, cx);
    composer.update(cx, |c, cx| c.put_on_terminal(next.clone(), cx));
    let asked = select_server(&rpc, next.clone(), Some(chat), cx);
    cx.spawn(async move |cx| {
        // Taken, where only the list after it could not be read.
        let refused = matches!(asked.await, Err(picked) if picked.as_ref() != Some(&next));
        cx.update(|cx| {
            if !began.lasts(cx) {
                return;
            }
            composer.update(cx, |c, cx| c.refresh_options(cx));
            if refused {
                let text = cx.l10n().desktop_hermes_setting_save_failed(&name);
                crate::stores::files::say_failed(text, cx)
            }
        });
    })
    .detach();
}

/// The composer's Terminal section in `chat` (None: a new chat): `id`
/// becomes the terminal chats use, or (it was already) none, as mobile's
/// toggle does.
pub fn toggle_terminal(id: String, chat: Option<String>, cx: &mut App) {
    let Some(stores) = cx.try_global::<crate::AppState>().map(|s| s.stores.clone()) else {
        return;
    };
    let areas = stores.areas.read(cx);
    let selected = areas.terminal_selected.clone();
    let name = (areas.terminals.iter().flatten())
        .find(|t| t.id == id && !t.name.trim().is_empty())
        .map_or_else(|| id.clone(), |t| t.name.clone());
    let next = (selected.as_deref() != Some(id.as_str())).then_some(id);
    let rpc = stores.connection.read(cx).rpc();
    let began = InSession::now(&stores.accounts, cx);
    let press = (stores.areas).update(cx, |a, cx| a.pick_terminal(next.clone(), cx));
    let asked = select_server(&rpc, next.clone(), chat, cx);
    cx.spawn(async move |cx| {
        let answer = asked.await;
        cx.update(|cx| match answer {
            // Neither the list nor the name is the next account's.
            _ if !began.lasts(cx) => {
                (stores.areas).update(cx, |a, cx| a.terminal_picked(press, Err(None), cx))
            }
            Ok(servers) => stores
                .areas
                .update(cx, |a, cx| a.terminal_picked(press, Ok(servers), cx)),
            Err(picked) => {
                // Taken: only the list after it could not be read.
                let taken = picked.as_ref() == Some(&next);
                (stores.areas).update(cx, |a, cx| a.terminal_picked(press, Err(picked), cx));
                if taken {
                    return;
                }
                let text = cx.l10n().desktop_hermes_setting_save_failed(&name);
                crate::stores::files::say_failed(text, cx)
            }
        });
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use gpui_kit::{AppContext as _, TestAppContext};

    use super::*;
    use crate::stores::navigation::Area;
    use crate::stores::rpc::fake::FakeDaemon;

    fn terminal(id: &str, name: &str, requires_saved_chat: bool) -> TerminalServerDto {
        TerminalServerDto {
            id: id.into(),
            name: name.into(),
            kind: "system".into(),
            requires_saved_chat,
            device: false,
            page_only: false,
        }
    }

    /// A terminal that needs a saved chat (Open WebUI 0.13.4's chat-scoped
    /// template) is offered to a saved chat, and selected from it.
    #[gpui_kit::test]
    fn a_saved_chat_is_offered_its_own_terminal_and_selects_it(cx: &mut TestAppContext) {
        let servers = [
            terminal("box", "", false),
            terminal("per-chat", "Chat bench", true),
        ];
        assert_eq!(
            offered(&servers, Some("box"), None),
            [("box".to_string(), "box".to_string(), true, false)],
            "a new chat was offered a terminal it cannot use"
        );
        // A temporary chat keeps a local id (restored by Go Back too), and
        // the server holds no chat for it.
        assert_eq!(
            offered(&servers, Some("box"), Some("local:tide-chart")),
            [("box".to_string(), "box".to_string(), true, false)],
            "a temporary chat was offered a terminal that needs a saved chat"
        );
        // Picked in a saved chat, it stays listed (and clearable) elsewhere.
        assert_eq!(
            offered(&servers, Some("per-chat"), None),
            [
                ("box".to_string(), "box".to_string(), false, false),
                (
                    "per-chat".to_string(),
                    "Chat bench".to_string(),
                    true,
                    false
                ),
            ],
            "a new chat hid the terminal it has selected, so it could not be cleared"
        );
        assert_eq!(
            offered(&servers, Some("box"), Some("chat-lighthouse")),
            [
                ("box".to_string(), "box".to_string(), true, false),
                (
                    "per-chat".to_string(),
                    "Chat bench".to_string(),
                    false,
                    false
                ),
            ]
        );

        // One its server takes for no chat is the page's alone, also while it is open there.
        let own = TerminalServerDto {
            page_only: true,
            ..terminal("http://shed.example", "Shed", false)
        };
        assert!(offered(&[own], Some("http://shed.example"), Some("chat-lighthouse")).is_empty());

        let daemon = FakeDaemon::new();
        daemon.returns::<methods::TerminalSelect>(TerminalServers::default());
        let rpc = daemon.rpc();
        let asked = cx.update(|cx| {
            select_server(
                &rpc,
                Some("per-chat".into()),
                Some("chat-lighthouse".into()),
                cx,
            )
        });
        assert!(cx.foreground_executor().block_test(asked).is_ok());
        assert_eq!(
            daemon.calls::<methods::TerminalSelect>(),
            [serde_json::json!({"serverId": "per-chat", "scopeId": "chat-lighthouse"})],
            "the daemon was not told which chat the terminal is for"
        );
    }

    /// A terminal picked for one account: neither its name nor the list with it comes
    /// under the next.
    #[gpui_kit::test]
    fn a_pick_answered_after_a_switch_says_and_changes_nothing(cx: &mut TestAppContext) {
        use crate::views::sheet::bench::{bench, switch_account};
        for (late, taken) in [(false, false), (true, false), (false, true), (true, true)] {
            let (daemon, stores, vcx) = bench(cx);
            vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
            let servers = vec![terminal("box", "Boathouse", false)];
            let list = |selected: Option<&str>| TerminalServers {
                servers: servers.clone(),
                selected_id: selected.map(Into::into),
            };
            (stores.areas).update(vcx, |a, cx| a.set_terminals(list(None), cx));
            daemon.once::<methods::TerminalSelect>(if taken {
                Ok(list(Some("box")))
            } else {
                Err(conduit_daemon::protocol::error("x", "no"))
            });
            let held = daemon.hold::<methods::TerminalSelect>();
            vcx.update(|_, cx| toggle_terminal("box".into(), None, cx));
            vcx.run_until_parked();
            assert_eq!(daemon.calls::<methods::TerminalSelect>().len(), 1);
            let shown = |vcx: &mut gpui_kit::VisualTestContext| {
                (stores.areas).read_with(vcx, |a, _| a.terminal_selected.clone())
            };
            assert_eq!(shown(vcx).as_deref(), Some("box"), "with the press");
            (stores.areas).update(vcx, |a, cx| a.set_terminals(list(None), cx));
            assert_eq!(shown(vcx).as_deref(), Some("box"), "over an older list");
            if late {
                switch_account(&stores, vcx);
            }
            drop(held);
            vcx.run_until_parked();
            let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
            assert_eq!(
                told,
                usize::from(!late && !taken),
                "late {late}, taken {taken}"
            );
            let selected = stores
                .areas
                .read_with(vcx, |a, _| a.terminal_selected.clone());
            assert_eq!(
                selected.is_some(),
                !late && taken,
                "late {late}, taken {taken}"
            );
        }
    }

    /// The answer's own model reaches the daemon, a session serves the next
    /// file on the same machine only, and no terminal is selected for it.
    #[gpui_kit::test]
    fn a_shown_file_attaches_to_the_terminal_it_names(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::TerminalAttach>(conduit_protocol::TerminalAttached {
            handle: "h1".into(),
            cwd: "/".into(),
            supported: true,
            lists_shells: false,
            ports_open_in: conduit_protocol::TerminalPortsOpen::Preview,
        });
        let rpc = daemon.rpc();
        let began = cx.update(|cx| {
            let accounts = cx.new(|_| crate::stores::accounts::AccountsStore::new(rpc.clone()));
            InSession::now(&accounts, cx)
        });
        let open = |model: Option<&str>, cx: &mut TestAppContext| {
            let key = ("c1".into(), "box".into(), model.map(Into::into));
            let rpc = rpc.clone();
            let task = cx.update(|cx| attached(&rpc, key, &began, cx));
            cx.foreground_executor().block_test(task)
        };
        // One that names no model is on the machine of the chat's, which may
        // be another each time.
        for model in [Some("nova-reply"), Some("nova-reply"), None, None] {
            assert_eq!(open(model, cx).as_deref(), Ok("h1"));
        }
        assert_eq!(
            daemon.calls::<methods::TerminalAttach>(),
            [
                serde_json::json!({"serverId": "box", "scopeId": "c1", "modelId": "nova-reply"}),
                serde_json::json!({"serverId": "box", "scopeId": "c1"}),
                serde_json::json!({"serverId": "box", "scopeId": "c1"}),
            ]
        );
        assert!(daemon.calls::<methods::TerminalSelect>().is_empty());
    }

    /// A slow file does not cover the one clicked after it, and gives way to
    /// none the model shows by itself.
    #[gpui_kit::test]
    fn the_last_file_clicked_opens(cx: &mut TestAppContext) {
        use crate::views::{sheet, terminal::viewer::FileSheet};
        use serde_json::json;
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::TerminalAttach>(conduit_protocol::TerminalAttached {
            handle: "h1".into(),
            cwd: "/".into(),
            supported: true,
            lists_shells: false,
            ports_open_in: conduit_protocol::TerminalPortsOpen::Preview,
        });
        daemon.on::<methods::TerminalRead>(|asked| {
            Ok(serde_json::json!({
                "name": asked["path"], "contentType": "text/plain", "text": "High water"
            }))
        });
        let (stores, _, vcx) = crate::views::main_window::chat_menu_tests::bench(&daemon, cx);
        let click = |path: &str, vcx: &mut gpui_kit::VisualTestContext| {
            let at = ChatFileTerminalDto {
                server_id: "box".into(),
                path: path.into(),
                page: None,
                model_id: None,
            };
            let stores = stores.clone();
            vcx.update(|window, cx| open_shown_file(stores, "c1".into(), at, |_| true, window, cx));
            vcx.run_until_parked();
        };
        let open = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.update(|_, cx| {
                sheet::current::<FileSheet>(cx).map(|s| s.read(cx).name().to_string())
            })
        };

        let slow = daemon.hold_one::<methods::TerminalRead>(0);
        click("slow.txt", vcx);
        assert_eq!(open(vcx), None);
        click("quick.txt", vcx);
        assert_eq!(open(vcx).as_deref(), Some("quick.txt"));
        slow.release();
        vcx.run_until_parked();
        assert_eq!(open(vcx).as_deref(), Some("quick.txt"));

        vcx.update(|_, cx| sheet::dismiss(cx));
        vcx.run_until_parked();
        let display = |model: &str, vcx: &mut gpui_kit::VisualTestContext| {
            let stores = stores.clone();
            let request = TerminalDisplayFile {
                chat_id: "c1".into(),
                path: "shown.txt".into(),
                page: None,
                model_id: Some(model.into()),
            };
            vcx.update(|window, cx| display_file(stores, window.window_handle(), request, cx));
            vcx.run_until_parked();
        };
        daemon.returns::<methods::TerminalServers>(TerminalServers {
            servers: vec![terminal("box", "Bench", false)],
            selected_id: Some("box".into()),
        });
        for (clicked, opens) in [(true, "slow.txt"), (false, "shown.txt")] {
            let slow = daemon.hold_one::<methods::TerminalRead>(0);
            if clicked {
                click("slow.txt", vcx);
            }
            display("nova", vcx);
            assert_eq!(open(vcx), None);
            slow.release();
            vcx.run_until_parked();
            assert_eq!(open(vcx).as_deref(), Some(opens));
            vcx.update(|_, cx| sheet::dismiss(cx));
            vcx.run_until_parked();
        }

        // Shown before the click, its terminal looked up after it.
        let lookup = daemon.hold_one::<methods::TerminalServers>(0);
        display("nova", vcx);
        click("quick.txt", vcx);
        lookup.release();
        vcx.run_until_parked();
        assert_eq!(open(vcx).as_deref(), Some("quick.txt"));

        // Each is on its own model's machine, one with none on the chat's.
        display("otter", vcx);
        let models: Vec<_> = daemon
            .calls::<methods::TerminalAttach>()
            .into_iter()
            .map(|asked| asked["modelId"].clone())
            .filter(|model| !model.is_null())
            .collect();
        assert_eq!(models, [json!("nova"), json!("otter")]);
    }

    /// A bench whose chats' terminal answers any file with a text, and what is
    /// asked of it.
    fn files(daemon: &FakeDaemon) {
        daemon.returns::<methods::TerminalServers>(TerminalServers {
            servers: vec![terminal("box", "Bench", false)],
            selected_id: Some("box".into()),
        });
        daemon.returns::<methods::TerminalAttach>(conduit_protocol::TerminalAttached {
            handle: "0.h1".into(),
            cwd: "/".into(),
            supported: true,
            lists_shells: false,
            ports_open_in: conduit_protocol::TerminalPortsOpen::Preview,
        });
        daemon.on::<methods::TerminalRead>(|asked| {
            Ok(serde_json::json!({
                "name": asked["path"], "contentType": "text/plain", "text": "High water"
            }))
        });
    }

    fn click(
        stores: &Stores,
        path: &str,
        still: impl Fn(&App) -> bool + 'static,
        vcx: &mut gpui_kit::VisualTestContext,
    ) {
        let at = ChatFileTerminalDto {
            server_id: "box".into(),
            path: path.into(),
            page: None,
            model_id: None,
        };
        let stores = stores.clone();
        vcx.update(|window, cx| open_shown_file(stores, "c1".into(), at, still, window, cx));
        vcx.run_until_parked();
    }

    fn show(stores: &Stores, path: &str, vcx: &mut gpui_kit::VisualTestContext) {
        let request = TerminalDisplayFile {
            chat_id: "c1".into(),
            path: path.into(),
            page: None,
            model_id: None,
        };
        let stores = stores.clone();
        vcx.update(|window, cx| display_file(stores, window.window_handle(), request, cx));
        vcx.run_until_parked();
    }

    /// The name of the file that is open; it is closed.
    fn opened(vcx: &mut gpui_kit::VisualTestContext) -> Option<String> {
        use crate::views::{sheet, terminal::viewer::FileSheet};
        let name = vcx.update(|_, cx| {
            let sheet = sheet::current::<FileSheet>(cx)?;
            let name = sheet.read(cx).name().to_string();
            sheet::dismiss(cx);
            Some(name)
        });
        vcx.run_until_parked();
        name
    }

    /// A file on its way ends with the account session it was asked for in,
    /// read or refused, and says nothing: also when the same account is back
    /// by then. Any other change of the list leaves it alone.
    #[gpui_kit::test]
    fn a_file_ends_with_the_session_it_began_in(cx: &mut TestAppContext) {
        use crate::stores::accounts::tests::{account, list, other, two};
        let daemon = FakeDaemon::new();
        files(&daemon);
        let (stores, _, vcx) = crate::views::main_window::chat_menu_tests::bench(&daemon, cx);
        let renamed = || list(vec![account("a", "Avery Quill", true, true)]);
        for (lists, opens) in [
            (vec![renamed()], true),
            (vec![other()], false),
            (vec![other(), two()], false),
        ] {
            for clicked in [true, false] {
                for refused in [false, true] {
                    stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
                    let slow = daemon.hold_one::<methods::TerminalRead>(0);
                    if refused {
                        let error = conduit_daemon::protocol::error("server.error", "away");
                        daemon.once::<methods::TerminalRead>(Err(error));
                    }
                    if clicked {
                        click(&stores, "tides.txt", |_| true, vcx);
                    } else {
                        show(&stores, "tides.txt", vcx);
                    }
                    for next in lists.clone() {
                        stores.accounts.update(vcx, |a, cx| a.adopt(next, cx));
                    }
                    slow.release();
                    vcx.run_until_parked();
                    let what = format!("{} lists, clicked {clicked}", lists.len());
                    assert_eq!(opened(vcx).is_some(), opens && !refused, "{what}");
                    // Of all that is said, what is of the file.
                    let said = vcx.update(|_, cx| {
                        let l = cx.l10n().clone();
                        let of_a_file = [
                            l.terminal_failed_to_load_files(),
                            l.native_chat_page_file_not_opened(),
                        ];
                        stores.toasts.update(cx, |t, _| {
                            let mut all = t.toasts.drain(..);
                            let said = all.any(|t| of_a_file.contains(&t.message));
                            drop(all);
                            said
                        })
                    });
                    assert_eq!(said, opens && refused, "{what}");
                }
            }
        }
        // Another session, another handle.
        let attached = daemon.calls::<methods::TerminalAttach>().len();
        show(&stores, "tides.txt", vcx);
        stores.accounts.update(vcx, |a, cx| a.adopt(other(), cx));
        show(&stores, "tides.txt", vcx);
        assert_eq!(
            daemon.calls::<methods::TerminalAttach>().len(),
            attached + 2
        );
    }

    /// A shown file takes the place of the one being opened once it has a
    /// terminal to come from, and never that of a later one.
    #[gpui_kit::test]
    fn a_shown_file_waits_for_its_terminal_and_its_turn(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        files(&daemon);
        let (stores, _, vcx) = crate::views::main_window::chat_menu_tests::bench(&daemon, cx);

        let slow = daemon.hold_one::<methods::TerminalRead>(0);
        show(&stores, "first.txt", vcx);
        daemon.once::<methods::TerminalServers>(Ok(TerminalServers::default()));
        show(&stores, "nowhere.txt", vcx);
        slow.release();
        vcx.run_until_parked();
        assert_eq!(opened(vcx).as_deref(), Some("first.txt"));

        let lookup = daemon.hold_one::<methods::TerminalServers>(0);
        show(&stores, "first.txt", vcx);
        show(&stores, "second.txt", vcx);
        assert_eq!(opened(vcx).as_deref(), Some("second.txt"));
        lookup.release();
        vcx.run_until_parked();
        assert_eq!(opened(vcx), None, "an earlier file opened over a later one");

        // The later one had no terminal: the earlier one has its place.
        let lookup = daemon.hold_one::<methods::TerminalServers>(0);
        show(&stores, "first.txt", vcx);
        daemon.once::<methods::TerminalServers>(Ok(TerminalServers::default()));
        show(&stores, "nowhere.txt", vcx);
        lookup.release();
        vcx.run_until_parked();
        assert_eq!(opened(vcx).as_deref(), Some("first.txt"));
    }

    /// A clicked file gives way to none a model shows while it may still
    /// open; one whose chat was left has no place to keep.
    #[gpui_kit::test]
    fn a_clicked_file_of_a_chat_that_was_left_keeps_no_place(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        files(&daemon);
        let (stores, _, vcx) = crate::views::main_window::chat_menu_tests::bench(&daemon, cx);
        for (left, opens) in [(false, "clicked.txt"), (true, "shown.txt")] {
            let slow = daemon.hold_one::<methods::TerminalRead>(0);
            let on_screen = Rc::new(std::cell::Cell::new(true));
            let still = on_screen.clone();
            click(&stores, "clicked.txt", move |_| still.get(), vcx);
            on_screen.set(!left);
            show(&stores, "shown.txt", vcx);
            slow.release();
            vcx.run_until_parked();
            assert_eq!(opened(vcx).as_deref(), Some(opens), "left: {left}");
        }
    }

    /// Of two picks the first was taken and the last refused: the first is picked, also
    /// where its answer, and a list read meanwhile, name the last.
    #[gpui_kit::test]
    fn a_refused_pick_leaves_the_one_taken_before_it(cx: &mut TestAppContext) {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
        let list = |selected: Option<&str>| TerminalServers {
            servers: vec![
                terminal("box", "Boat shed", false),
                terminal("pier", "Pier", false),
            ],
            selected_id: selected.map(Into::into),
        };
        (stores.areas).update(vcx, |a, cx| a.set_terminals(list(None), cx));
        let mut refused = conduit_daemon::protocol::error("net.serverError", "no");
        refused.args.insert("selectedId".into(), "box".into());
        daemon.once::<methods::TerminalSelect>(Ok(list(Some("pier"))));
        daemon.once::<methods::TerminalSelect>(Err(refused));
        let held = daemon.hold::<methods::TerminalSelect>();
        vcx.update(|_, cx| {
            toggle_terminal("box".into(), None, cx);
            toggle_terminal("pier".into(), None, cx);
        });
        vcx.run_until_parked();
        let shown = |vcx: &mut gpui_kit::VisualTestContext| {
            (stores.areas).read_with(vcx, |a, _| a.terminal_selected.clone())
        };
        (stores.areas).update(vcx, |a, cx| a.set_terminals(list(Some("pier")), cx));
        assert_eq!(shown(vcx).as_deref(), Some("pier"));
        drop(held);
        vcx.run_until_parked();
        assert_eq!(shown(vcx).as_deref(), Some("box"));
    }

    /// The answers come in any order: once the last pick was refused, neither the one
    /// before it nor a list asked for meanwhile, which name it, puts it back.
    #[gpui_kit::test]
    fn what_a_refused_pick_left_stays_as_older_answers_come_in(cx: &mut TestAppContext) {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
        let list = |selected: &str| TerminalServers {
            servers: vec![
                terminal("box", "Boat shed", false),
                terminal("pier", "Pier", false),
            ],
            selected_id: Some(selected.into()),
        };
        let mut refused = conduit_daemon::protocol::error("net.serverError", "no");
        refused.args.insert("selectedId".into(), "box".into());
        daemon.once::<methods::TerminalSelect>(Ok(list("pier")));
        daemon.once::<methods::TerminalSelect>(Err(refused));
        let picks = daemon.hold::<methods::TerminalSelect>();
        vcx.update(|_, cx| {
            toggle_terminal("box".into(), None, cx);
            toggle_terminal("pier".into(), None, cx);
        });
        daemon.once::<methods::TerminalServers>(Ok(list("pier")));
        daemon.returns::<methods::TerminalServers>(list("box"));
        let read = daemon.hold_one::<methods::TerminalServers>(0);
        (stores.areas).update(vcx, |a, cx| a.set_wanted(&[Area::Terminal], cx));
        vcx.run_until_parked();
        let shown = |vcx: &mut gpui_kit::VisualTestContext| {
            (stores.areas).read_with(vcx, |a, _| a.terminal_selected.clone())
        };
        assert_eq!(shown(vcx).as_deref(), Some("pier"));
        picks.release_newest();
        vcx.run_until_parked();
        assert_eq!(shown(vcx).as_deref(), Some("box"), "after the refusal");
        read.release();
        vcx.run_until_parked();
        assert_eq!(shown(vcx).as_deref(), Some("box"), "after the older list");
        picks.release_one();
        vcx.run_until_parked();
        assert_eq!(shown(vcx).as_deref(), Some("box"), "after the first pick");
    }

    /// A pick that was taken stays, and nothing is said, where only the list after it
    /// could not be read.
    #[gpui_kit::test]
    fn a_pick_taken_stays_though_its_list_is_unread(cx: &mut TestAppContext) {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
        for (taken, shown) in [("box", Some("box")), ("", None)] {
            let mut unread = conduit_daemon::protocol::error("net.serverError", "no");
            unread.args.insert("selectedId".into(), taken.into());
            daemon.once::<methods::TerminalSelect>(Err(unread));
            vcx.update(|_, cx| toggle_terminal("box".into(), None, cx));
            vcx.run_until_parked();
            (stores.areas).read_with(vcx, |a, _| {
                assert_eq!(a.terminal_selected.as_deref(), shown);
            });
            stores
                .toasts
                .read_with(vcx, |t, _| assert!(t.toasts.is_empty()));
        }
    }

    /// The terminal chats use can't be changed: a notice names it.
    #[gpui_kit::test]
    fn a_refused_terminal_switch_says_so(cx: &mut TestAppContext) {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        daemon.once::<methods::TerminalSelect>(Err(conduit_daemon::protocol::error(
            "rpc.serverError",
            "no",
        )));
        vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
        stores.areas.update(vcx, |a, _| {
            a.terminals = Some(vec![terminal("box", "Boat shed", false)]);
        });
        vcx.update(|_, cx| toggle_terminal("box".into(), None, cx));
        vcx.run_until_parked();
        let said = stores.toasts.read_with(vcx, |t, _| {
            t.toasts
                .iter()
                .map(|t| t.message.clone())
                .collect::<Vec<_>>()
        });
        let l10n = crate::l10n::L10n::new("en");
        assert_eq!(said, [l10n.desktop_hermes_setting_save_failed("Boat shed")]);
    }
}
