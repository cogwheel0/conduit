//! The terminal inside a chat, as mobile's chat page has it:
//!
//! * a model's terminal tool showing a file (`terminal.displayFile`, Open
//!   WebUI 0.13's `terminal:display_file`) opens it over the chat, read
//!   through the chat's own terminal session;
//! * the header's Computer button, offered when the Computer setting is on
//!   and the chat's terminal has a Desktop or a Browser (`computer.status`);
//! * the composer's Terminal section: which server the chat's tool uses.

use std::collections::HashMap;

use conduit_protocol::{
    ChatFileTerminalDto, ComputerScope, ComputerStatus, TerminalAttach, TerminalDisplayFile,
    TerminalScope, TerminalSelect, TerminalServerDto, TerminalServers, methods,
};
use gpui_kit::{AnyWindowHandle, App, AsyncApp, Global, Task, Window, WindowId};

use crate::l10n::ActiveL10n as _;
use crate::stores::Stores;
use crate::stores::rpc::Rpc;

use super::viewer::Asked;

/// A chat, a server, and the model asked for, if any.
type ShowKey = (String, String, Option<String>);

/// Handles attached for showing files: a chat's file requests reuse its
/// session.
#[derive(Default)]
struct ShowHandles(HashMap<ShowKey, String>);

impl Global for ShowHandles {}

/// The file being opened from an answer, by window. Another click takes its
/// place, and with its task goes all it would have shown or said.
#[derive(Default)]
struct Openings(HashMap<WindowId, Task<()>>);

impl Global for Openings {}

/// The server a chat's terminal tool uses: the selected one if the chat
/// may use it, else none.
pub fn chat_server(servers: &TerminalServers) -> Option<&TerminalServerDto> {
    let selected = servers.selected_id.as_deref()?;
    servers.servers.iter().find(|s| s.id == selected)
}

/// Opens `request`'s file over the chat in `window`.
pub fn display_file(
    stores: Stores,
    window: AnyWindowHandle,
    request: TerminalDisplayFile,
    cx: &mut App,
) {
    let rpc = stores.connection.read(cx).rpc();
    cx.spawn(async move |cx| {
        let chat = request.chat_id.clone();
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
        let Some(handle) = attached(&rpc, (chat, server, None), cx).await else {
            return;
        };
        let path = request.path.clone();
        let page = request.page;
        let _ = window.update(cx, |_, window, cx| {
            let failed = cx.l10n().terminal_failed_to_load_files();
            let asked = Asked { path, page, failed };
            super::viewer::show(stores, handle, asked, |_| true, window, cx).detach();
        });
    })
    .detach();
}

/// Opens a file an answer of `model` in `chat` shows, from the terminal it
/// names (`at`): the daemon finds that among the account's own, selected or
/// not, and refuses any other. Nothing opens once `still` says that the
/// answer isn't shown any more, or another file was clicked in `window`.
pub fn open_shown_file(
    stores: Stores,
    chat: String,
    at: ChatFileTerminalDto,
    model: Option<String>,
    still: impl Fn(&App) -> bool + 'static,
    window: &mut Window,
    cx: &mut App,
) {
    let rpc = stores.connection.read(cx).rpc();
    let window = window.window_handle();
    let opening = cx.spawn(async move |cx| {
        let handle = attached(&rpc, (chat, at.server_id, model), cx).await;
        let shown = window.update(cx, |_, window, cx| {
            if !still(cx) {
                return None;
            }
            let failed = cx.l10n().native_chat_page_file_not_opened();
            let Some(handle) = handle else {
                stores.toasts.update(cx, |t, cx| {
                    t.show(conduit_protocol::NoticeLevel::Error, failed, cx)
                });
                return None;
            };
            let asked = Asked {
                path: at.path,
                page: at.page,
                failed,
            };
            Some(super::viewer::show(
                stores, handle, asked, still, window, cx,
            ))
        });
        if let Ok(Some(shown)) = shown {
            shown.await;
        }
    });
    cx.default_global::<Openings>()
        .0
        .insert(window.window_id(), opening);
}

/// The handle kept for `key`, or a new one.
async fn attached(rpc: &Rpc, key: ShowKey, cx: &mut AsyncApp) -> Option<String> {
    let cached = cx.update(|cx| cx.default_global::<ShowHandles>().0.get(&key).cloned());
    if cached.is_some() {
        return cached;
    }
    let handle = attach(rpc, &key).await?;
    cx.update(|cx| {
        cx.default_global::<ShowHandles>()
            .0
            .insert(key, handle.clone())
    });
    Some(handle)
}

async fn attach(rpc: &Rpc, (chat, server, model): &ShowKey) -> Option<String> {
    match rpc
        .call::<methods::TerminalAttach>(&TerminalAttach {
            server_id: server.clone(),
            scope_id: chat.clone(),
            model_id: model.clone(),
        })
        .await
    {
        Ok(attached) => Some(attached.handle),
        Err(e) => {
            log::warn!("terminal.attach for a shown file: {e}");
            None
        }
    }
}

/// Forgets every handle kept for showing files (a new daemon session, or
/// another account, whose change ends them there).
pub fn forget_handles(cx: &mut App) {
    cx.default_global::<ShowHandles>().0.clear();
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
fn is_saved_chat(chat: &str) -> bool {
    let id = chat.trim();
    !id.is_empty()
        && id != "sidebar-terminal"
        && !["local:", "temporary:", "channel:"]
            .iter()
            .any(|prefix| id.starts_with(prefix))
}

/// Selects `server` for chats (None: no terminal) from `chat` (None: no
/// chat, or a new one), as the composer's Terminal section toggles it.
/// Answers the servers as they now stand.
pub fn select_server(
    rpc: &Rpc,
    server: Option<String>,
    chat: Option<String>,
    cx: &mut App,
) -> Task<Option<TerminalServers>> {
    let call = rpc.call::<methods::TerminalSelect>(&TerminalSelect {
        server_id: server,
        scope_id: chat.unwrap_or_default(),
    });
    cx.background_executor().spawn(async move {
        match call.await {
            Ok(servers) => Some(servers),
            Err(e) => {
                log::warn!("terminal.select: {e}");
                None
            }
        }
    })
}

/// The composer's Terminal section in `chat` (None: a new chat): `id`
/// becomes the terminal chats use, or (it was already) none, as mobile's
/// toggle does.
pub fn toggle_terminal(id: String, chat: Option<String>, cx: &mut App) {
    let Some(stores) = cx.try_global::<crate::AppState>().map(|s| s.stores.clone()) else {
        return;
    };
    let selected = stores.areas.read(cx).terminal_selected.clone();
    let next = (selected.as_deref() != Some(id.as_str())).then_some(id);
    let rpc = stores.connection.read(cx).rpc();
    let asked = select_server(&rpc, next, chat, cx);
    cx.spawn(async move |cx| {
        if let Some(servers) = asked.await {
            cx.update(|cx| {
                stores
                    .areas
                    .update(cx, |a, cx| a.set_terminals(servers, cx))
            });
        }
    })
    .detach();
}

#[cfg(test)]
mod tests {
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;

    fn terminal(id: &str, name: &str, requires_saved_chat: bool) -> TerminalServerDto {
        TerminalServerDto {
            id: id.into(),
            name: name.into(),
            kind: "system".into(),
            requires_saved_chat,
            device: false,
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
        assert!(cx.foreground_executor().block_test(asked).is_some());
        assert_eq!(
            daemon.calls::<methods::TerminalSelect>(),
            [serde_json::json!({"serverId": "per-chat", "scopeId": "chat-lighthouse"})],
            "the daemon was not told which chat the terminal is for"
        );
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
            ports_open_in: conduit_protocol::TerminalPortsOpen::Preview,
        });
        let rpc = daemon.rpc();
        let open = |model: Option<&str>, cx: &mut TestAppContext| {
            let key = ("c1".into(), "box".into(), model.map(Into::into));
            let rpc = rpc.clone();
            let task = cx.spawn(async move |mut cx| attached(&rpc, key, &mut cx).await);
            cx.foreground_executor().block_test(task)
        };
        for model in [Some("nova-reply"), Some("nova-reply"), None] {
            assert_eq!(open(model, cx).as_deref(), Some("h1"));
        }
        assert_eq!(
            daemon.calls::<methods::TerminalAttach>(),
            [
                serde_json::json!({"serverId": "box", "scopeId": "c1", "modelId": "nova-reply"}),
                serde_json::json!({"serverId": "box", "scopeId": "c1"}),
            ]
        );
        assert!(daemon.calls::<methods::TerminalSelect>().is_empty());
    }

    /// A slow file neither covers the one clicked after it nor opens over
    /// another answer.
    #[gpui_kit::test]
    fn the_last_file_clicked_opens(cx: &mut TestAppContext) {
        use crate::views::{sheet, terminal::viewer::FileSheet};
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::TerminalAttach>(conduit_protocol::TerminalAttached {
            handle: "h1".into(),
            cwd: "/".into(),
            supported: true,
            ports_open_in: conduit_protocol::TerminalPortsOpen::Preview,
        });
        daemon.on::<methods::TerminalRead>(|asked| {
            Ok(serde_json::json!({
                "name": asked["path"], "contentType": "text/plain", "text": "High water"
            }))
        });
        let (stores, _, vcx) = crate::views::main_window::chat_menu_tests::bench(&daemon, cx);
        let shown = std::rc::Rc::new(std::cell::Cell::new(true));
        let click = |path: &str, vcx: &mut gpui_kit::VisualTestContext| {
            let at = ChatFileTerminalDto {
                server_id: "box".into(),
                path: path.into(),
                page: None,
            };
            let (stores, shown) = (stores.clone(), shown.clone());
            vcx.update(|window, cx| {
                open_shown_file(
                    stores,
                    "c1".into(),
                    at,
                    None,
                    move |_| shown.get(),
                    window,
                    cx,
                )
            });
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
        let slow = daemon.hold_one::<methods::TerminalRead>(0);
        click("slow.txt", vcx);
        shown.set(false);
        slow.release();
        vcx.run_until_parked();
        assert_eq!(open(vcx), None);
    }
}
