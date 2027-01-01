//! Export: a chat as a file (the phone's `chat_export_sheet.dart`). A JSON
//! backup Open WebUI can import holds the whole chat, every branch and its
//! settings; a Markdown transcript is the conversation shown, as readable
//! text, with the model's thinking or without it. The daemon reads it from the
//! chat's stored copy (`chats.export`); a save panel asks where it goes, in
//! Downloads by default.

use std::path::{Path, PathBuf};

use conduit_protocol::{
    ChatExportFile, ChatExportFormat, ChatMenuAbilities, ExportChat, NoticeLevel,
};
use gpui_kit::{App, Window};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::Stores;
use crate::stores::hermes_admin::follow::tell;

fn stores(cx: &App) -> Option<Stores> {
    cx.try_global::<crate::AppState>().map(|s| s.stores.clone())
}

/// What a chat is exported as.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ExportKind {
    Backup,
    Transcript,
    TranscriptWithoutThinking,
}

impl ExportKind {
    pub const ALL: [Self; 3] = [
        Self::Backup,
        Self::Transcript,
        Self::TranscriptWithoutThinking,
    ];

    /// Its menu item.
    pub fn label(self, l: &L10n) -> String {
        let name = match self {
            Self::Backup => l.chat_export_json(),
            Self::Transcript => l.chat_export_markdown(),
            Self::TranscriptWithoutThinking => l.desktop_chat_export_without_thinking(),
        };
        format!("{name}…")
    }

    /// Whether a chat whose menus offer `offered` has it: only Open WebUI
    /// reads a backup.
    pub fn offered(self, offered: &ChatMenuAbilities) -> bool {
        offered.export && !(self == Self::Backup && offered.export_markdown_only)
    }

    fn request(self, chat_id: String) -> ExportChat {
        ExportChat {
            chat_id,
            format: match self {
                Self::Backup => ChatExportFormat::Json,
                _ => ChatExportFormat::Markdown,
            },
            thinking: self != Self::TranscriptWithoutThinking,
        }
    }
}

fn toast(stores: &Stores, level: NoticeLevel, text: String, cx: &mut App) {
    stores.toasts.update(cx, |t, cx| t.show(level, text, cx));
}

/// Writes `file` to `path`; says so (and that it holds edits the server
/// has not had yet, when it does).
fn write(stores: &Stores, file: &ChatExportFile, path: &Path, cx: &mut App) -> bool {
    let l10n = cx.l10n().clone();
    match std::fs::write(path, file.content.as_bytes()) {
        Ok(()) => {
            let name = path
                .file_name()
                .map(|n| n.to_string_lossy().to_string())
                .unwrap_or_default();
            toast(
                stores,
                NoticeLevel::Success,
                l10n.desktop_chat_exported(&name),
                cx,
            );
            if file.has_unsynced_changes {
                toast(
                    stores,
                    NoticeLevel::Info,
                    l10n.chat_export_unsent_note(),
                    cx,
                );
            }
            true
        }
        Err(e) => {
            log::warn!("export to {}: {e}", path.display());
            toast(stores, NoticeLevel::Error, l10n.chat_export_failed(), cx);
            false
        }
    }
}

/// Export › one of [`ExportKind`]: reads the chat, asks
/// where to save it, and saves it.
pub fn export(chat_id: String, kind: ExportKind, window: &mut Window, cx: &mut App) {
    if let Some(stores) = stores(cx) {
        export_from(stores, chat_id, kind, window, cx);
    }
}

fn export_from(
    stores: Stores,
    chat_id: String,
    kind: ExportKind,
    window: &mut Window,
    cx: &mut App,
) {
    let hermes = crate::stores::areas::is_hermes_chat(&chat_id);
    let opened = stores.hermes_admin.read(cx).opened();
    let asked_under = stores.accounts.read(cx).scope_key();
    let task = (stores.chat_list.read(cx)).export(&kind.request(chat_id), cx);
    window
        .spawn(cx, async move |cx| {
            let file = task.await;
            // A Hermes chat is no account's.
            let left = |cx: &mut gpui_kit::AsyncWindowContext| {
                let another = cx.update(|_, cx| stores.accounts.read(cx).is_another(&asked_under));
                !hermes && another.unwrap_or(true)
            };
            // Another account's by now: not told of it, nor asked where to save it.
            if left(cx) {
                return;
            }
            let file = match file {
                Ok(file) => file,
                Err(e) => {
                    log::warn!("chats.export: {e}");
                    let _ = cx.update(|_, cx| {
                        let text = cx.l10n().chat_export_failed();
                        match hermes {
                            true => tell(&stores, &opened, NoticeLevel::Error, text, cx),
                            false => toast(&stores, NoticeLevel::Error, text, cx),
                        }
                    });
                    return;
                }
            };
            let asked = cx.update(|_, cx| {
                cx.prompt_for_new_path(&conduit_daemon::paths::downloads(), Some(&file.file_name))
            });
            let Ok(asked) = asked else {
                return;
            };
            let Ok(Ok(Some(path))) = asked.await else {
                return;
            };
            // Nor is it saved, where that came while the panel was up.
            if left(cx) {
                return;
            }
            let _ = cx.update(|_, cx| write(&stores, &file, &path, cx));
        })
        .detach();
}

/// Exports `chat_id` straight to `dir` under the daemon's file name (the
/// E2E pass, which cannot answer a save panel). The task gives the path.
pub fn export_to_dir(
    chat_id: String,
    kind: ExportKind,
    dir: PathBuf,
    cx: &mut App,
) -> gpui_kit::Task<Option<PathBuf>> {
    let Some(stores) = stores(cx) else {
        return gpui_kit::Task::ready(None);
    };
    let task = (stores.chat_list.read(cx)).export(&kind.request(chat_id), cx);
    cx.spawn(async move |cx| {
        let file = task.await.ok()?;
        let path = dir.join(&file.file_name);
        cx.update(|cx| write(&stores, &file, &path, cx))
            .then_some(path)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Only an Open WebUI chat has a backup, and only one of a transcript's
    /// two items leaves the thinking out.
    #[test]
    fn what_a_chat_is_exported_as() {
        let offers = |export, export_markdown_only| {
            let menu = ChatMenuAbilities {
                export,
                export_markdown_only,
                ..serde_json::from_str("{}").unwrap()
            };
            ExportKind::ALL.map(|kind| kind.offered(&menu))
        };
        assert_eq!(offers(false, false), [false; 3]);
        assert_eq!(offers(true, false), [true; 3]);
        assert_eq!(offers(true, true), [false, true, true]);

        let asked = ExportKind::ALL.map(|kind| {
            let request = kind.request("chat-a".into());
            (request.format, request.thinking)
        });
        assert_eq!(
            asked,
            [
                (ChatExportFormat::Json, true),
                (ChatExportFormat::Markdown, true),
                (ChatExportFormat::Markdown, false),
            ]
        );
    }

    /// A chat whose account is left while the panel asks where to save it is not saved,
    /// and the next account is told of nothing.
    #[gpui_kit::test]
    fn an_export_is_saved_for_its_own_account_alone(cx: &mut gpui_kit::TestAppContext) {
        use crate::stores::accounts::tests::{other, two};
        use conduit_protocol::methods;
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        daemon.on::<methods::ChatsExport>(|_| {
            Ok(serde_json::json!({
                "fileName": "tides.md", "content": "High water", "mimeType": "text/markdown",
            }))
        });
        let temp = crate::temp_dir_for_test();
        for switched in [false, true] {
            stores.accounts.update(vcx, |a, cx| a.adopt(two(), cx));
            stores.toasts.update(vcx, |t, _| t.toasts.clear());
            let (s, kind) = (stores.clone(), ExportKind::Transcript);
            vcx.update(|window, cx| export_from(s, "c1".into(), kind, window, cx));
            vcx.run_until_parked();
            if switched {
                stores.accounts.update(vcx, |a, cx| a.adopt(other(), cx));
                vcx.run_until_parked();
            }
            let target = temp.path().join(format!("{switched}.md"));
            vcx.simulate_new_path_selection(|_| Some(target.clone()));
            vcx.run_until_parked();
            assert_eq!(target.exists(), !switched, "switched {switched}");
            let told = stores.toasts.read_with(vcx, |t, _| t.toasts.len());
            assert_eq!(told, usize::from(!switched), "switched {switched}");
        }
    }
}
