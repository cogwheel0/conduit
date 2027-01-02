//! Settings › Data Controls, the phone's page behind Advanced: what the
//! account-wide actions reach (chats only on this Mac, changes the server
//! hasn't received, and Sync Now), the whole library exported as Open
//! WebUI's JSON and imported back, and Archive, Unarchive, Remove Share
//! Links and Delete for every chat. Each asks first with a native sheet.

use conduit_components::assets::IconName;
use conduit_components::views::kit::settings_row;
use std::path::PathBuf;
use std::rc::Rc;

use conduit_components::views::kit::Button;
use conduit_components::views::settings::settings_section;
use conduit_protocol::{
    ChatDataSummary, DataActionResult, DataDeleteAll, DataExportRequest, DataImportRequest,
    NoParams, NoticeLevel, SharedChatDto, methods,
};
use gpui_kit::prelude::*;
use gpui_kit::{
    AnyElement, App, AsyncWindowContext, Context, PathPromptOptions, SharedString, WeakEntity,
    Window, div, px,
};

use crate::l10n::{ActiveL10n as _, L10n};
use crate::shell::sheet::SheetSpec;
use crate::stores::Stores;
use crate::stores::chat_list::ChatsDeleted;
use crate::views::forms;

use super::controls;

/// The account-wide actions.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Bulk {
    Archive,
    Unarchive,
    Unshare,
    Delete,
}

/// The part of the page an action's button is in.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Part {
    Sync,
    Backup,
    Manage,
}

/// What the last action said, shown under the `part` with its button.
#[derive(Clone, Debug, PartialEq)]
pub struct Outcome {
    pub part: Part,
    pub ok: bool,
    pub text: String,
}

pub struct DataControlsPane {
    stores: Stores,
    pub summary: Option<ChatDataSummary>,
    /// The first summary could not be read: Try Again, not "Loading".
    pub load_failed: bool,
    pub busy: bool,
    pub outcome: Option<Outcome>,
    /// The chats the account has made a link for, with the account they
    /// were read for; none where they cannot be listed (LibreChat, or no
    /// account).
    pub shared: Option<(Option<String>, Vec<SharedChatDto>)>,
    /// Links being deleted.
    pub unsharing: std::collections::HashSet<String>,
    /// The shared chats could not be read (Try Again); a list read before
    /// stays up.
    pub shared_failed: bool,
    /// Bumped by each read of the shared chats and each link deleted: only
    /// the newest read's answer is shown.
    shared_reads: u64,
    /// The chats the sidebar's list says have a link: when that changes (a
    /// chat shared or unshared elsewhere), the list is read again.
    shared_seen: std::collections::BTreeSet<String>,
    _subscriptions: Vec<gpui_kit::Subscription>,
}

/// The chats the sidebar's list says have a link.
fn shared_in(
    list: &gpui_kit::Entity<crate::stores::chat_list::ChatListStore>,
    cx: &App,
) -> std::collections::BTreeSet<String> {
    list.read(cx)
        .list
        .iter()
        .flat_map(|l| l.chats.iter())
        .filter(|c| c.shared)
        .map(|c| c.id.clone())
        .collect()
}

impl DataControlsPane {
    pub fn new(stores: Stores, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let mut this = Self {
            stores,
            summary: None,
            load_failed: false,
            busy: false,
            outcome: None,
            shared: None,
            unsharing: Default::default(),
            shared_failed: false,
            shared_reads: 0,
            shared_seen: Default::default(),
            _subscriptions: vec![],
        };
        // What the list says now is what the first read below answers
        // for: every change after it, the first too, reads again.
        let list = this.stores.chat_list.clone();
        this.shared_seen = shared_in(&list, cx);
        this._subscriptions
            .push(cx.observe(&list, |this: &mut Self, list, cx| {
                let shared = shared_in(&list, cx);
                if this.shared_seen != shared {
                    this.shared_seen = shared;
                    this.load_shared(cx);
                }
            }));
        this.refresh(window, cx);
        this
    }

    fn rpc(&self, cx: &App) -> crate::stores::rpc::Rpc {
        self.stores.connection.read(cx).rpc()
    }

    /// The active account: a confirmed action goes ahead only while it is
    /// still the one the confirmation named.
    fn account(&self, cx: &App) -> Option<String> {
        self.stores.accounts.read(cx).active().map(|a| a.id.clone())
    }

    /// The account and server the confirmations name.
    fn owner(&self, cx: &App) -> (String, String) {
        self.stores
            .accounts
            .read(cx)
            .active()
            .map(|a| {
                (
                    crate::views::privacy::name(&crate::stores::accounts::display_name(a), cx),
                    crate::views::privacy::host(&a.connection.name, cx),
                )
            })
            .unwrap_or_default()
    }

    pub fn refresh(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let call = self.rpc(cx).call::<methods::DataSummary>(&NoParams);
        self.load(call, false, window, cx);
        self.load_shared(cx);
    }

    /// `chats.shared`, for the account in use now. Its answer is shown
    /// only while it is the newest read and that account is still in use.
    pub fn load_shared(&mut self, cx: &mut Context<Self>) {
        let account = self.account(cx);
        self.shared_reads += 1;
        let read = self.shared_reads;
        let call = self.stores.chat_list.read(cx).shared(cx);
        cx.spawn(async move |this: WeakEntity<Self>, cx| {
            let result = call.await;
            let _ = this.update(cx, |s, cx| {
                if s.shared_reads != read || s.account(cx) != account {
                    return;
                }
                match result {
                    Ok(list) => {
                        s.shared = Some((account, list.chats));
                        s.shared_failed = false;
                    }
                    // Not listed for this account (LibreChat): no section.
                    Err(e) if e.code.as_str() == "capability.unsupported" => {
                        s.shared = None;
                        s.shared_failed = false;
                    }
                    Err(e) => {
                        log::warn!("chats.shared: {e}");
                        s.shared_failed = true;
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// The shared chats to show: those read for the account in use.
    pub fn shared_now(&self, cx: &App) -> Option<&[SharedChatDto]> {
        let (account, chats) = self.shared.as_ref()?;
        (*account == self.account(cx)).then_some(chats.as_slice())
    }

    /// Copy Link on a shared chat's row.
    pub fn copy_shared_link(&mut self, url: &str, cx: &mut Context<Self>) {
        cx.write_to_clipboard(gpui_kit::ClipboardItem::new_string(url.to_string()));
        let text = cx.l10n().desktop_share_link_copied();
        self.stores
            .toasts
            .update(cx, |t, cx| t.show(NoticeLevel::Success, text, cx));
    }

    /// Delete on a shared chat's row: its link goes, and the row with it.
    /// Only for the account the list was read for.
    pub fn unshare(&mut self, chat_id: &str, cx: &mut Context<Self>) {
        if self.shared_now(cx).is_none() || !self.unsharing.insert(chat_id.to_string()) {
            return;
        }
        let id = chat_id.to_string();
        let task = self
            .stores
            .chat_list
            .update(cx, |c, cx| c.unshare(&id, true, cx));
        cx.notify();
        let asked = self.stores.accounts.read(cx).scope_key();
        cx.spawn(async move |this: WeakEntity<Self>, cx| {
            let result = task.await;
            let _ = this.update(cx, |s, cx| {
                s.unsharing.remove(&id);
                // A failure is the list store's to say.
                if result.is_ok() && !s.stores.accounts.read(cx).is_another(&asked) {
                    if let Some((_, chats)) = &mut s.shared {
                        chats.retain(|c| c.chat_id != id);
                    }
                    // A read that started before still lists it, and is
                    // dropped: a fresh one says what the server keeps now
                    // (a link made elsewhere meanwhile too).
                    s.load_shared(cx);
                    let text = cx.l10n().shared_link_deleted();
                    (s.stores.toasts).update(cx, |t, cx| t.show(NoticeLevel::Success, text, cx));
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// Shared Chats: each with Copy Link and Delete, or that there are
    /// none.
    fn shared_section(&self, cx: &mut Context<Self>) -> Option<AnyElement> {
        let l10n = cx.l10n().clone();
        let view = cx.entity().downgrade();
        let failed = self.shared_failed.then(|| {
            let view = view.clone();
            let retry = Button::new("shared-retry", l10n.desktop_try_again()).on_click(Rc::new(
                move |_, _, cx| {
                    let _ = view.update(cx, |v, cx| v.load_shared(cx));
                },
            ));
            settings_row(None, l10n.desktop_action_failed(), None, retry, cx).into_any_element()
        });
        let Some(chats) = self.shared_now(cx).map(<[SharedChatDto]>::to_vec) else {
            return failed.map(|row| {
                settings_section(l10n.desktop_shared_chats_section(), None, vec![row], cx)
                    .into_any_element()
            });
        };
        let mut rows: Vec<AnyElement> = if chats.is_empty() {
            vec![
                settings_row(None, l10n.desktop_shared_chats_none(), None, div(), cx)
                    .into_any_element(),
            ]
        } else {
            chats
                .iter()
                .enumerate()
                .map(|(ix, chat)| {
                    let title = if chat.title.trim().is_empty() {
                        l10n.new_chat()
                    } else {
                        chat.title.clone()
                    };
                    let busy = self.busy || self.unsharing.contains(&chat.chat_id);
                    let copy = chat.url.clone().map(|url| {
                        let view = view.clone();
                        Button::new(("shared-copy", ix), l10n.copy_link())
                            .disabled(busy)
                            .on_click(Rc::new(move |_, _, cx| {
                                let _ = view.update(cx, |v, cx| v.copy_shared_link(&url, cx));
                            }))
                    });
                    let delete = {
                        let view = view.clone();
                        let id = chat.chat_id.clone();
                        Button::new(("shared-delete", ix), l10n.delete())
                            .disabled(busy)
                            .on_click(Rc::new(move |_, _, cx| {
                                let _ = view.update(cx, |v, cx| v.unshare(&id, cx));
                            }))
                    };
                    let controls = div()
                        .id(("shared-row", ix))
                        .flex()
                        .gap(px(8.))
                        .role(gpui_kit::Role::Group)
                        .aria_label(SharedString::from(title.clone()))
                        .children(copy)
                        .child(delete);
                    settings_row(None, title, None, controls, cx).into_any_element()
                })
                .collect()
        };
        rows.extend(failed);
        Some(
            settings_section(l10n.desktop_shared_chats_section(), None, rows, cx)
                .into_any_element(),
        )
    }

    /// Reads the page's numbers, for Sync Now where that was `pressed`.
    fn load(
        &mut self,
        call: impl std::future::Future<Output = Result<ChatDataSummary, conduit_daemon::RpcError>>
        + Send
        + 'static,
        pressed: bool,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = call.await;
                let _ = this.update(cx, |s, cx| {
                    s.busy = false;
                    match result {
                        Ok(summary) => {
                            s.summary = Some(summary);
                            s.load_failed = false;
                        }
                        Err(e) => {
                            log::warn!("data.summary: {e}");
                            s.load_failed = true;
                            // Read by itself, as after Export, it leaves what that said.
                            if pressed && s.summary.is_some() {
                                s.outcome = Some(Outcome {
                                    part: Part::Sync,
                                    ok: false,
                                    text: cx.l10n().named_action_failed(
                                        &cx.l10n().chat_data_controls_sync_now(),
                                    ),
                                });
                            }
                        }
                    }
                    cx.notify();
                });
            },
        )
        .detach();
    }

    pub fn sync(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.busy = true;
        self.outcome = None;
        cx.notify();
        let call = self.rpc(cx).call::<methods::DataSync>(&NoParams);
        self.load(call, true, window, cx);
    }

    /// A failure's sentence, in the phone's words; `otherwise` for one it has none for.
    /// One that any action can get is said of `action`, as its row has it.
    pub fn failure_text(
        result: &DataActionResult,
        importing: bool,
        action: &str,
        otherwise: String,
        l10n: &L10n,
    ) -> String {
        let reason = match result.failure.as_deref() {
            None => return String::new(),
            Some("malformedExport") => return l10n.chat_data_controls_export_failed(),
            Some("cancelled") => return l10n.chat_data_controls_export_stopped(),
            Some("unrecognizedChat") if result.index.is_some() => {
                return l10n.chat_data_controls_import_bad_entry(result.index.unwrap_or(0) + 1);
            }
            Some("notJson" | "notAList" | "unrecognizedChat" | "invalidField") => {
                return l10n.chat_data_controls_import_invalid();
            }
            Some("emptyImport") => return l10n.chat_data_controls_import_empty(),
            Some("fileTooLarge") => return l10n.chat_data_controls_import_too_large(),
            Some("forbidden") => l10n.chat_data_controls_forbidden(),
            Some("pendingWork") => l10n.chat_data_controls_work_changed_here(),
            Some("responseRunning") => l10n.chat_data_controls_response_running(),
            Some("localWorkChanged") => l10n.chat_data_controls_local_changed_here(),
            Some("serverRefused") => l10n.chat_data_controls_refused(),
            Some("outcomeUnknown") if importing => return l10n.chat_data_controls_import_unknown(),
            Some("outcomeUnknown") => l10n.chat_data_controls_unknown(),
            Some("ownerChanged") => l10n.chat_data_controls_owner_changed(),
            Some("accountUnknown") => l10n.chat_data_controls_account_unknown(),
            Some(_) => return otherwise,
        };
        format!("{action}: {reason}")
    }

    fn finish(&mut self, outcome: Outcome, window: &mut Window, cx: &mut Context<Self>) {
        self.outcome = Some(outcome);
        self.refresh(window, cx);
    }

    /// Export…: asks, then where to save, then writes the library there.
    pub fn export(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let l10n = cx.l10n().clone();
        let (account, server) = self.owner(cx);
        let spec = SheetSpec::new(
            l10n.chat_data_controls_export_confirm_title(),
            l10n.chat_data_controls_export_confirm_message_here(&account, &server),
            l10n.chat_data_controls_export_action(),
            l10n.cancel(),
        );
        let ask = crate::views::sheet::ask_for_account(&self.stores, window, spec, cx);
        let name = format!("chat-export-{}.json", chrono::Utc::now().timestamp_millis());
        let confirmed_for = self.stores.accounts.read(cx).scope_key();
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                if !ask.await {
                    return;
                }
                let asked = cx.update(|_, cx| {
                    cx.prompt_for_new_path(&conduit_daemon::paths::downloads(), Some(&name))
                });
                let Ok(asked) = asked else { return };
                let Ok(Ok(Some(path))) = asked.await else {
                    return;
                };
                let _ = this.update_in(cx, |s, window, cx| {
                    if !s.stores.accounts.read(cx).is_another(&confirmed_for) {
                        s.export_to(path, window, cx);
                    }
                });
            },
        )
        .detach();
    }

    /// Writes the library to `path` (the E2E pass calls this directly).
    pub fn export_to(&mut self, path: PathBuf, window: &mut Window, cx: &mut Context<Self>) {
        let call = self
            .rpc(cx)
            .call::<methods::DataExport>(&DataExportRequest {
                path: path.to_string_lossy().to_string(),
            });
        self.busy = true;
        self.outcome = None;
        cx.notify();
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let result = call.await;
                let _ = this.update_in(cx, |s, window, cx| {
                    let l10n = cx.l10n().clone();
                    let outcome = match result {
                        Ok(r) if r.failure.is_none() && r.count == 0 => Outcome {
                            part: Part::Backup,
                            ok: true,
                            text: l10n.chat_data_controls_export_empty(),
                        },
                        Ok(r) if r.failure.is_none() => Outcome {
                            part: Part::Backup,
                            ok: true,
                            text: l10n.chat_data_controls_export_ready(r.count),
                        },
                        Ok(r) => Outcome {
                            part: Part::Backup,
                            ok: false,
                            text: Self::failure_text(
                                &r,
                                false,
                                &l10n.chat_data_controls_export_library(),
                                l10n.chat_data_controls_export_failed(),
                                &l10n,
                            ),
                        },
                        Err(e) => {
                            log::warn!("data.export: {e}");
                            // Without an answer the file can be there all the same.
                            let text = if crate::stores::rpc::outcome_unknown(&e) {
                                let export = l10n.chat_data_controls_export_action();
                                l10n.named_action_failed(&export)
                            } else {
                                l10n.chat_data_controls_export_failed()
                            };
                            Outcome {
                                part: Part::Backup,
                                ok: false,
                                text,
                            }
                        }
                    };
                    s.finish(outcome, window, cx);
                });
            },
        )
        .detach();
    }

    /// Import…: the file, its counts, a confirmation, then the import.
    pub fn import(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let paths = cx.prompt_for_paths(PathPromptOptions {
            files: true,
            directories: false,
            multiple: false,
            prompt: None,
        });
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let Ok(Ok(Some(mut picked))) = paths.await else {
                    return;
                };
                let Some(path) = picked.pop() else { return };
                let _ = this.update_in(cx, |s, window, cx| s.import_from(path, window, cx));
            },
        )
        .detach();
    }

    pub fn import_from(&mut self, path: PathBuf, window: &mut Window, cx: &mut Context<Self>) {
        let request = DataImportRequest {
            path: path.to_string_lossy().to_string(),
        };
        let rpc = self.rpc(cx);
        let preview = rpc.call::<methods::DataPreviewImport>(&request);
        let confirmed_for = self.stores.accounts.read(cx).scope_key();
        self.busy = true;
        self.outcome = None;
        cx.notify();
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                let preview = preview.await;
                let ask = this.update_in(cx, |s, window, cx| {
                    let l10n = cx.l10n().clone();
                    match &preview {
                        Ok(p) if p.failure.is_none() => {
                            let (account, server) = s.owner(cx);
                            let spec = SheetSpec::new(
                                l10n.chat_data_controls_import_confirm_title(),
                                l10n.chat_data_controls_import_confirm_message(
                                    &account, &server, p.count, p.messages,
                                ),
                                l10n.chat_data_controls_import_action(),
                                l10n.cancel(),
                            );
                            Some(crate::views::sheet::ask_for_account(
                                &s.stores, window, spec, cx,
                            ))
                        }
                        Ok(p) => {
                            s.busy = false;
                            s.outcome = Some(Outcome {
                                part: Part::Backup,
                                ok: false,
                                text: Self::failure_text(
                                    p,
                                    true,
                                    &l10n.chat_data_controls_import(),
                                    l10n.named_action_failed(&l10n.chat_data_controls_import()),
                                    &l10n,
                                ),
                            });
                            cx.notify();
                            None
                        }
                        Err(e) => {
                            log::warn!("data.previewImport: {e}");
                            s.busy = false;
                            s.outcome = Some(Outcome {
                                part: Part::Backup,
                                ok: false,
                                text: l10n.named_action_failed(&l10n.chat_data_controls_import()),
                            });
                            cx.notify();
                            None
                        }
                    }
                });
                let Ok(Some(ask)) = ask else { return };
                let confirmed = ask.await;
                // Another account by now: nothing goes into it.
                let same = this
                    .update(cx, |s, cx| {
                        let same = !s.stores.accounts.read(cx).is_another(&confirmed_for);
                        if !confirmed || !same {
                            s.busy = false;
                            cx.notify();
                        }
                        same
                    })
                    .unwrap_or(false);
                if !confirmed || !same {
                    return;
                }
                let result = rpc.call::<methods::DataImport>(&request).await;
                let _ = this.update_in(cx, |s, window, cx| {
                    let l10n = cx.l10n().clone();
                    let outcome = match result {
                        Ok(r) if r.failure.is_none() => {
                            let mut text = l10n.chat_data_controls_imported(r.count);
                            if r.stored < r.count {
                                text = format!(
                                    "{text} {}",
                                    l10n.chat_data_controls_imported_sync_note()
                                );
                            }
                            Outcome {
                                part: Part::Backup,
                                ok: true,
                                text,
                            }
                        }
                        Ok(r) => Outcome {
                            part: Part::Backup,
                            ok: false,
                            text: Self::failure_text(
                                &r,
                                true,
                                &l10n.chat_data_controls_import(),
                                l10n.named_action_failed(&l10n.chat_data_controls_import()),
                                &l10n,
                            ),
                        },
                        Err(e) => {
                            log::warn!("data.import: {e}");
                            Outcome {
                                part: Part::Backup,
                                ok: false,
                                text: l10n.named_action_failed(&l10n.chat_data_controls_import()),
                            }
                        }
                    };
                    s.finish(outcome, window, cx);
                });
            },
        )
        .detach();
    }

    /// An account-wide action, after its sheet.
    pub fn bulk(&mut self, action: Bulk, window: &mut Window, cx: &mut Context<Self>) {
        let l10n = cx.l10n().clone();
        let (account, server) = self.owner(cx);
        let unsent = self.summary.as_ref().map_or(0, |s| s.unsent);
        // What the sheet shows: Delete All may discard only what this summary
        // counted, whatever a refresh shows meanwhile.
        let confirmation_id = self
            .summary
            .as_ref()
            .and_then(|s| s.confirmation_id.clone());
        let spec = match action {
            Bulk::Archive => SheetSpec::new(
                l10n.chat_data_controls_archive_all(),
                l10n.chat_data_controls_archive_all_message(),
                l10n.chat_data_controls_archive_all_confirm(),
                l10n.cancel(),
            ),
            Bulk::Unarchive => SheetSpec::new(
                l10n.chat_data_controls_unarchive_all(),
                l10n.chat_data_controls_unarchive_all_message(),
                l10n.chat_data_controls_unarchive_all_confirm(),
                l10n.cancel(),
            ),
            Bulk::Unshare => SheetSpec::new(
                l10n.chat_data_controls_unshare_all(),
                l10n.chat_data_controls_unshare_all_message(),
                l10n.chat_data_controls_unshare_all_confirm(),
                l10n.cancel(),
            )
            .destructive(),
            Bulk::Delete => {
                let mut message =
                    l10n.chat_data_controls_delete_all_message_here(&account, &server);
                if unsent > 0 {
                    message = format!(
                        "{message}\n\n{}",
                        l10n.chat_data_controls_delete_unsent_message(unsent, 0)
                    );
                }
                SheetSpec::new(
                    l10n.chat_data_controls_delete_all(),
                    message,
                    if unsent > 0 {
                        l10n.chat_data_controls_discard_and_delete_confirm()
                    } else {
                        l10n.chat_data_controls_delete_all_confirm()
                    },
                    l10n.cancel(),
                )
                .destructive()
            }
        };
        let ask = crate::views::sheet::ask_for_account(&self.stores, window, spec, cx);
        let rpc = self.rpc(cx);
        let stores = self.stores.clone();
        let scope = stores.accounts.read(cx).scope_key();
        cx.spawn_in(
            window,
            async move |this: WeakEntity<Self>, cx: &mut AsyncWindowContext| {
                if !ask.await {
                    return;
                }
                let begun = this.update(cx, |s, cx| {
                    s.busy = true;
                    s.outcome = None;
                    cx.notify();
                });
                if begun.is_err() {
                    return;
                }
                let result = match action {
                    Bulk::Archive => rpc.call::<methods::DataArchiveAll>(&NoParams).await,
                    Bulk::Unarchive => rpc.call::<methods::DataUnarchiveAll>(&NoParams).await,
                    Bulk::Unshare => rpc.call::<methods::DataUnshareAll>(&NoParams).await,
                    Bulk::Delete => {
                        rpc.call::<methods::DataDeleteAll>(&DataDeleteAll {
                            discard_unsent: unsent > 0,
                            confirmation_id,
                        })
                        .await
                    }
                };
                // Settings can be closed by now.
                if let Ok(r) = &result
                    && !r.deleted_ids.is_empty()
                {
                    let gone = ChatsDeleted(r.deleted_ids.clone());
                    let _ = cx.update(|_, cx| {
                        if !stores.accounts.read(cx).is_another(&scope) {
                            stores.chat_list.update(cx, |_, cx| cx.emit(gone));
                        }
                    });
                }
                let _ = this.update_in(cx, |s, window, cx| {
                    let l10n = cx.l10n().clone();
                    let action = match action {
                        Bulk::Archive => l10n.chat_data_controls_archive_all(),
                        Bulk::Unarchive => l10n.chat_data_controls_unarchive_all(),
                        Bulk::Unshare => l10n.chat_data_controls_unshare_all(),
                        Bulk::Delete => l10n.chat_data_controls_delete_all(),
                    };
                    let failed = || l10n.named_action_failed(&action);
                    let outcome = match result {
                        Ok(r) if r.failure.is_none() => Outcome {
                            part: Part::Manage,
                            ok: true,
                            text: l10n.desktop_chats_changed(r.count),
                        },
                        Ok(r) => Outcome {
                            part: Part::Manage,
                            ok: false,
                            text: Self::failure_text(&r, false, &action, failed(), &l10n),
                        },
                        Err(e) => {
                            log::warn!("data: {e}");
                            Outcome {
                                part: Part::Manage,
                                ok: false,
                                text: failed(),
                            }
                        }
                    };
                    s.finish(outcome, window, cx);
                });
            },
        )
        .detach();
    }

    fn action_row(
        &self,
        id: &'static str,
        title: String,
        button: String,
        danger: bool,
        run: Run,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let view = cx.entity().downgrade();
        let mut b = Button::new(id, button).disabled(self.busy);
        if danger {
            b = b.danger();
        }
        let b = b.on_click(Rc::new(move |_, window, cx| {
            let run = run.clone();
            let _ = view.update(cx, |v, cx| run(v, window, cx));
        }));
        settings_row(data_icon(id), title, None, b, cx).into_any_element()
    }
}

/// What a row's button runs.
type Run = Rc<dyn Fn(&mut DataControlsPane, &mut Window, &mut Context<DataControlsPane>)>;

impl Render for DataControlsPane {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let l10n = cx.l10n().clone();
        let Some(summary) = self.summary.clone() else {
            if self.load_failed {
                let retry = Button::new("data-retry", l10n.desktop_try_again())
                    .disabled(self.busy)
                    .on_click(Rc::new({
                        let this = cx.entity().downgrade();
                        move |_, window, cx| {
                            let _ = this.update(cx, |s, cx| {
                                s.busy = true;
                                s.refresh(window, cx);
                            });
                        }
                    }));
                return div()
                    .flex()
                    .flex_col()
                    .gap(px(10.))
                    .child(controls::lead(l10n.desktop_action_failed(), cx))
                    .child(div().child(retry));
            }
            return div().child(controls::lead(l10n.desktop_loading(), cx));
        };
        if !summary.available {
            return div().child(controls::lead(l10n.chat_data_controls_no_account(), cx));
        }
        let (account, server) = self.owner(cx);
        // What an action said, brought into view under the part it is in.
        let said = |part: Part, cx: &App| {
            let said = self.outcome.as_ref().filter(|o| o.part == part)?;
            let note = forms::form_note_answered(said.text.clone(), said.ok, 0, cx);
            // In line with the sections' own notes.
            Some(div().px(px(12.)).child(note).into_any_element())
        };
        let mut sections: Vec<AnyElement> = vec![
            controls::lead(l10n.chat_data_controls_stored_on(&account, &server), cx)
                .into_any_element(),
        ];
        if summary.local_only > 0 || summary.unsent > 0 {
            let mut rows = vec![];
            if summary.local_only > 0 {
                rows.push(
                    settings_row(
                        Some(IconName::Smartphone),
                        l10n.chat_data_controls_local_only_here(summary.local_only),
                        None,
                        div(),
                        cx,
                    )
                    .into_any_element(),
                );
            }
            let view = cx.entity().downgrade();
            let sync = Button::new("data-sync", l10n.chat_data_controls_sync_now())
                .disabled(self.busy)
                .on_click(Rc::new(move |_, window, cx| {
                    let _ = view.update(cx, |v, cx| v.sync(window, cx));
                }));
            rows.push(
                settings_row(
                    Some(IconName::Upload),
                    if summary.unsent > 0 {
                        l10n.chat_data_controls_unsent(summary.unsent)
                    } else {
                        l10n.chat_data_controls_unsynced_note()
                    },
                    None,
                    sync,
                    cx,
                )
                .into_any_element(),
            );
            sections.push(
                settings_section(
                    SharedString::default(),
                    Some(l10n.chat_data_controls_unsynced_note().into()),
                    rows,
                    cx,
                )
                .into_any_element(),
            );
        }
        sections.extend(said(Part::Sync, cx));
        let mut backup = vec![];
        if summary.can_export {
            backup.push(self.action_row(
                "data-export",
                l10n.chat_data_controls_export_library(),
                l10n.desktop_export_ellipsis(),
                false,
                Rc::new(|v, w, cx| v.export(w, cx)),
                cx,
            ));
        }
        if summary.can_import {
            backup.push(self.action_row(
                "data-import",
                l10n.chat_data_controls_import(),
                l10n.desktop_import_ellipsis(),
                false,
                Rc::new(|v, w, cx| v.import(w, cx)),
                cx,
            ));
        }
        if !backup.is_empty() {
            sections.push(
                settings_section(
                    l10n.chat_data_controls_backup_section(),
                    Some(
                        format!(
                            "{}\n\n{}",
                            l10n.chat_data_controls_media_note(),
                            l10n.chat_data_controls_import_footer()
                        )
                        .into(),
                    ),
                    backup,
                    cx,
                )
                .into_any_element(),
            );
        }
        sections.extend(said(Part::Backup, cx));
        let mut manage = vec![
            self.action_row(
                "data-archive-all",
                l10n.chat_data_controls_archive_all(),
                l10n.desktop_archive_ellipsis(),
                false,
                Rc::new(|v, w, cx| v.bulk(Bulk::Archive, w, cx)),
                cx,
            ),
            self.action_row(
                "data-unarchive-all",
                l10n.chat_data_controls_unarchive_all(),
                l10n.desktop_unarchive_ellipsis(),
                false,
                Rc::new(|v, w, cx| v.bulk(Bulk::Unarchive, w, cx)),
                cx,
            ),
            self.action_row(
                "data-unshare-all",
                l10n.chat_data_controls_unshare_all(),
                l10n.desktop_remove_ellipsis(),
                false,
                Rc::new(|v, w, cx| v.bulk(Bulk::Unshare, w, cx)),
                cx,
            ),
        ];
        if summary.can_delete {
            manage.push(self.action_row(
                "data-delete-all",
                l10n.chat_data_controls_delete_all(),
                l10n.desktop_delete_ellipsis(),
                true,
                Rc::new(|v, w, cx| v.bulk(Bulk::Delete, w, cx)),
                cx,
            ));
        }
        sections.push(
            settings_section(
                l10n.chat_data_controls_manage_section(),
                Some(
                    l10n.chat_data_controls_delete_footer_here(&account, &server)
                        .into(),
                ),
                manage,
                cx,
            )
            .into_any_element(),
        );
        sections.extend(said(Part::Manage, cx));
        sections.extend(self.shared_section(cx));
        div().flex().flex_col().gap(px(22.)).children(sections)
    }
}

/// An account-wide action's glyph by its id; the destructive one keeps its
/// own (drawn as the row's red button says).
fn data_icon(id: &str) -> Option<IconName> {
    Some(match id {
        "data-export" => IconName::FileDown,
        "data-import" => IconName::Upload,
        "data-archive-all" => IconName::Archive,
        "data-unarchive-all" => IconName::FolderOpen,
        "data-unshare-all" => IconName::Unlink,
        "data-delete-all" => IconName::Trash,
        _ => return None,
    })
}

#[cfg(test)]
mod refused_tests;

#[cfg(test)]
mod tests {
    use gpui_kit::TestAppContext;

    use super::*;
    use crate::shell::sheet::AutoAnswer;
    use crate::stores::accounts::tests::{account, list};
    use crate::stores::rpc::fake::FakeDaemon;

    fn summary() -> ChatDataSummary {
        serde_json::from_value(serde_json::json!({
            "available": true, "canExport": true, "canImport": true, "canDelete": true,
        }))
        .unwrap()
    }

    /// Shared Chats lists the account's links; Delete takes one off the
    /// list once its link is gone, and a list read for another account is
    /// never shown.
    #[gpui_kit::test]
    fn shared_chats_are_listed_and_unshared_for_their_account(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DataSummary>(summary());
        daemon.returns::<methods::ChatsShared>(conduit_protocol::SharedChatList {
            chats: vec![
                SharedChatDto {
                    chat_id: "c1".into(),
                    title: "Seed swap".into(),
                    url: Some("https://chat.example.org/s/s1".into()),
                    updated_at_ms: 1,
                },
                SharedChatDto {
                    chat_id: "c2".into(),
                    title: String::new(),
                    url: None,
                    updated_at_ms: 2,
                },
            ],
        });
        daemon.returns::<methods::ChatsUnshare>(conduit_protocol::ChatShare {
            chat_id: "c1".into(),
            share_id: None,
            url: None,
            audience: None,
            unavailable: None,
            confirmed: true,
            can_publish: true,
            audience_offered: true,
        });
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        let s = stores.clone();
        let (view, vcx) =
            cx.add_window_view(move |window, cx| DataControlsPane::new(s, window, cx));
        vcx.run_until_parked();
        let listed = |vcx: &mut gpui_kit::VisualTestContext| {
            view.read_with(vcx, |p, cx| {
                p.shared_now(cx)
                    .map(|c| c.iter().map(|c| c.chat_id.clone()).collect::<Vec<_>>())
            })
        };
        assert_eq!(listed(vcx), Some(vec!["c1".to_string(), "c2".to_string()]));
        // Once the link is deleted, the server lists what is left.
        daemon.returns::<methods::ChatsShared>(conduit_protocol::SharedChatList {
            chats: vec![SharedChatDto {
                chat_id: "c2".into(),
                title: String::new(),
                url: None,
                updated_at_ms: 2,
            }],
        });
        view.update(vcx, |p, cx| p.unshare("c1", cx));
        vcx.run_until_parked();
        assert_eq!(
            daemon.calls::<methods::ChatsUnshare>(),
            [serde_json::json!({"id": "c1"})]
        );
        assert_eq!(listed(vcx), Some(vec!["c2".to_string()]));
        stores.accounts.update(vcx, |a, cx| {
            a.adopt(
                list(vec![
                    account("a", "Avery", false, true),
                    account("b", "Blake", true, true),
                ]),
                cx,
            )
        });
        assert_eq!(listed(vcx), None, "Avery's links shown to Blake");
        view.update(vcx, |p, cx| p.unshare("c2", cx));
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsUnshare>().len(), 1);
    }

    /// A chat shared elsewhere while the pane is open is listed: the first
    /// change of the sidebar's list after the pane opens reads the links
    /// again, like every later one.
    #[gpui_kit::test]
    fn a_chat_shared_since_the_pane_opened_is_read_again(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DataSummary>(summary());
        daemon.returns::<methods::ChatsShared>(conduit_protocol::SharedChatList { chats: vec![] });
        let chats = |shared: bool| -> conduit_protocol::ChatList {
            serde_json::from_value(serde_json::json!({"chats": [
                {"id": "c1", "title": "Seed swap", "updatedAtMs": 1, "shared": shared},
            ]}))
            .unwrap()
        };
        daemon.returns::<methods::ChatsList>(chats(false));
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        stores.chat_list.update(cx, |c, cx| c.refresh(cx));
        cx.run_until_parked();
        let s = stores.clone();
        let (_view, vcx) =
            cx.add_window_view(move |window, cx| DataControlsPane::new(s, window, cx));
        vcx.run_until_parked();
        let before = daemon.calls::<methods::ChatsShared>().len();
        daemon.returns::<methods::ChatsList>(chats(true));
        stores.chat_list.update(vcx, |c, cx| c.refresh(cx));
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::ChatsShared>().len(), before + 1);
    }

    /// A read of the list that started before a link was deleted never
    /// brings its row back; one that answers for an account no longer in
    /// use is dropped; and one that fails says so, with Try Again, keeping
    /// the list shown.
    #[gpui_kit::test]
    fn late_or_failed_reads_of_the_shared_chats_never_show_a_wrong_list(cx: &mut TestAppContext) {
        let link = |id: &str| SharedChatDto {
            chat_id: id.into(),
            title: format!("Seed swap {id}"),
            url: Some(format!("https://chat.example.org/s/{id}")),
            updated_at_ms: 1,
        };
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DataSummary>(summary());
        // The server lists both until c1's link is deleted (the third read).
        let both = serde_json::to_value(conduit_protocol::SharedChatList {
            chats: vec![link("c1"), link("c2")],
        })
        .unwrap();
        let after = serde_json::to_value(conduit_protocol::SharedChatList {
            chats: vec![link("c2")],
        })
        .unwrap();
        let reads = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        daemon.on::<methods::ChatsShared>(move |_| {
            let read = reads.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
            Ok(if read < 2 {
                both.clone()
            } else {
                after.clone()
            })
        });
        daemon.returns::<methods::ChatsUnshare>(conduit_protocol::ChatShare {
            chat_id: "c1".into(),
            share_id: None,
            url: None,
            audience: None,
            unavailable: None,
            confirmed: true,
            can_publish: true,
            audience_offered: true,
        });
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        let s = stores.clone();
        let (view, vcx) =
            cx.add_window_view(move |window, cx| DataControlsPane::new(s, window, cx));
        vcx.run_until_parked();
        let listed = |vcx: &mut gpui_kit::VisualTestContext| {
            view.read_with(vcx, |p, cx| {
                p.shared_now(cx)
                    .map(|c| c.iter().map(|c| c.chat_id.clone()).collect::<Vec<_>>())
            })
        };

        // A read out when the link goes still lists it: it stays gone.
        let held = daemon.hold::<methods::ChatsShared>();
        view.update(vcx, |p, cx| p.load_shared(cx));
        vcx.run_until_parked();
        view.update(vcx, |p, cx| p.unshare("c1", cx));
        vcx.run_until_parked();
        held.release();
        vcx.run_until_parked();
        assert_eq!(listed(vcx), Some(vec!["c2".to_string()]));
        assert_eq!(
            daemon.calls::<methods::ChatsShared>().len(),
            3,
            "the deletion reads the server's list anew"
        );

        // A failed read keeps the list and offers Try Again.
        daemon.once::<methods::ChatsShared>(Err(conduit_daemon::protocol::error(
            "server.error",
            "down",
        )));
        view.update(vcx, |p, cx| p.load_shared(cx));
        vcx.run_until_parked();
        view.read_with(vcx, |p, _| assert!(p.shared_failed));
        assert_eq!(listed(vcx), Some(vec!["c2".to_string()]));

        // A read for Avery that answers once Blake is in use is dropped.
        let held = daemon.hold::<methods::ChatsShared>();
        view.update(vcx, |p, cx| p.load_shared(cx));
        vcx.run_until_parked();
        stores.accounts.update(vcx, |a, cx| {
            a.adopt(
                list(vec![
                    account("a", "Avery", false, true),
                    account("b", "Blake", true, true),
                ]),
                cx,
            )
        });
        held.release();
        vcx.run_until_parked();
        assert_eq!(listed(vcx), None, "Avery's links shown to Blake");
    }

    /// Delete All names the summary its sheet showed, even when a refresh
    /// shows more unsent work while the sheet is up.
    #[gpui_kit::test]
    fn delete_all_names_the_summary_its_sheet_showed(cx: &mut TestAppContext) {
        let shown = |id: &str, unsent: u32| -> ChatDataSummary {
            serde_json::from_value(serde_json::json!({
                "available": true, "canDelete": true, "unsent": unsent,
                "confirmationId": id,
            }))
            .unwrap()
        };
        let daemon = FakeDaemon::new();
        daemon.once::<methods::DataSummary>(Ok(shown("summary-1", 1)));
        daemon.returns::<methods::DataSummary>(shown("summary-2", 2));
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            cx.set_global(crate::shell::sheet::HeldAnswers::default());
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        daemon.returns::<methods::DataDeleteAll>(DataActionResult {
            count: 2,
            deleted_ids: vec!["c1".into(), "c2".into()],
            ..Default::default()
        });
        let gone = crate::stores::chat_list::gone_for_test(&stores.chat_list, cx);
        let s = stores.clone();
        let (view, vcx) =
            cx.add_window_view(move |window, cx| DataControlsPane::new(s, window, cx));
        vcx.run_until_parked();
        view.update_in(vcx, |p, window, cx| p.bulk(Bulk::Delete, window, cx));
        view.update_in(vcx, |p, window, cx| p.refresh(window, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |p, _| {
            assert_eq!(
                p.summary
                    .as_ref()
                    .and_then(|s| s.confirmation_id.as_deref()),
                Some("summary-2")
            )
        });
        vcx.update(|_, cx| {
            for answer in std::mem::take(&mut cx.global_mut::<crate::shell::sheet::HeldAnswers>().0)
            {
                let _ = answer.send(true);
            }
        });
        vcx.run_until_parked();
        let sent = daemon.calls::<methods::DataDeleteAll>();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0]["confirmationId"], "summary-1");
        assert_eq!(sent[0]["discardUnsent"], true);
        assert_eq!(*gone.borrow(), ["c1", "c2"]);
    }

    /// Settings closed while Delete All is on its way: the chats that are gone are
    /// said to be all the same.
    #[gpui_kit::test]
    fn chats_deleted_after_settings_closed_are_gone(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.returns::<methods::DataSummary>(
            serde_json::from_value(serde_json::json!({"available": true, "canDelete": true}))
                .unwrap(),
        );
        daemon.returns::<methods::DataDeleteAll>(DataActionResult {
            count: 1,
            deleted_ids: vec!["c1".into()],
            ..Default::default()
        });
        let answer = daemon.hold::<methods::DataDeleteAll>();
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            cx.set_global(crate::shell::sheet::AutoAnswer(Some(true)));
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let gone = crate::stores::chat_list::gone_for_test(&stores.chat_list, cx);
        let vcx = cx.add_empty_window();
        let pane = vcx.update(|window, cx| cx.new(|cx| DataControlsPane::new(stores, window, cx)));
        vcx.run_until_parked();
        pane.update_in(vcx, |p, window, cx| p.bulk(Bulk::Delete, window, cx));
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::DataDeleteAll>().len(), 1);
        drop(pane);
        vcx.run_until_parked();
        answer.release();
        vcx.run_until_parked();
        assert_eq!(*gone.borrow(), ["c1"]);
    }

    /// Only Sync Now that was pressed says that it failed: the read after another action
    /// leaves what became of that.
    #[gpui_kit::test]
    fn a_read_after_an_action_leaves_what_it_said(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::DataSummary>(Ok(summary()));
        daemon.on::<methods::DataSummary>(|_| {
            Err(conduit_daemon::protocol::error("rpc.timeout", "slow"))
        });
        daemon.on::<methods::DataSync>(|_| {
            Err(conduit_daemon::protocol::error("server.error", "no"))
        });
        let scratch = crate::temp_dir_kept_for_test();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        let (view, vcx) =
            cx.add_window_view(move |window, cx| DataControlsPane::new(stores, window, cx));
        vcx.run_until_parked();
        let said = |vcx: &mut gpui_kit::VisualTestContext| {
            vcx.run_until_parked();
            view.read_with(vcx, |p, _| p.outcome.as_ref().map(|o| o.text.clone()))
        };
        for (code, text) in [
            (
                "server.error",
                "Nothing was saved. The export was interrupted or incomplete.",
            ),
            ("rpc.timeout", "“Export” didn't work. Try again."),
        ] {
            daemon.once::<methods::DataExport>(Err(conduit_daemon::protocol::error(code, "no")));
            view.update_in(vcx, |p, window, cx| {
                p.export_to("export.json".into(), window, cx)
            });
            assert_eq!(said(vcx).as_deref(), Some(text));
        }
        let outcome = Outcome {
            part: Part::Backup,
            ok: true,
            text: "Exported.".into(),
        };
        view.update_in(vcx, |p, window, cx| p.finish(outcome, window, cx));
        assert_eq!(said(vcx).as_deref(), Some("Exported."));
        view.update_in(vcx, |p, window, cx| p.sync(window, cx));
        assert_eq!(
            said(vcx).as_deref(),
            Some("“Sync Now” didn't work. Try again.")
        );
    }

    #[gpui_kit::test]
    fn delete_all_confirmed_for_one_account_never_runs_on_another(cx: &mut TestAppContext) {
        let daemon = FakeDaemon::new();
        daemon.once::<methods::DataSummary>(Err(conduit_daemon::protocol::error(
            "rpc.timeout",
            "slow",
        )));
        daemon.returns::<methods::DataSummary>(summary());
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            cx.set_global(AutoAnswer(Some(true)));
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.accounts.update(cx, |a, cx| {
            a.adopt(list(vec![account("a", "Avery", true, true)]), cx)
        });
        let s = stores.clone();
        let (view, vcx) =
            cx.add_window_view(move |window, cx| DataControlsPane::new(s, window, cx));
        vcx.run_until_parked();
        // The first summary failed: Try Again, never "Loading" for ever.
        view.read_with(vcx, |p, _| assert!(p.summary.is_none() && p.load_failed));
        view.update_in(vcx, |p, window, cx| p.refresh(window, cx));
        vcx.run_until_parked();
        view.read_with(vcx, |p, _| assert!(p.summary.is_some() && !p.load_failed));
        // Confirmed for Avery; Blake is active before it runs.
        view.update_in(vcx, |p, window, cx| p.bulk(Bulk::Delete, window, cx));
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
        assert!(
            daemon.calls::<methods::DataDeleteAll>().is_empty(),
            "Avery's Delete All ran on Blake"
        );
        // Confirmed and still the same account: it runs.
        view.update_in(vcx, |p, window, cx| p.bulk(Bulk::Delete, window, cx));
        vcx.run_until_parked();
        assert_eq!(daemon.calls::<methods::DataDeleteAll>().len(), 1);
    }

    /// The question before all chats are archived or deleted, or a file is read in,
    /// is one account's, of LibreChat's too.
    #[gpui_kit::test]
    fn all_chats_are_asked_about_for_one_account(cx: &mut TestAppContext) {
        use crate::stores::accounts::tests::{other, two};
        use crate::views::sheet::bench::{bench, libre_chat, wrongly_asked};
        let mut wrong = vec![];
        for what in ["archive", "delete", "import"] {
            for (first, next) in [
                (two(), None),
                (two(), Some(other())),
                (libre_chat("l"), None),
                (libre_chat("l"), Some(libre_chat("m"))),
            ] {
                let (daemon, stores, vcx) = bench(cx);
                daemon.returns::<methods::DataSummary>(summary());
                daemon.on::<methods::DataPreviewImport>(|_| {
                    Ok(serde_json::json!({"count": 2, "messages": 5}))
                });
                stores.accounts.update(vcx, |a, cx| a.adopt(first, cx));
                let s = stores.clone();
                let pane =
                    vcx.update(|window, cx| cx.new(|cx| DataControlsPane::new(s, window, cx)));
                vcx.run_until_parked();
                let sent = || {
                    daemon.calls::<methods::DataArchiveAll>().len()
                        + daemon.calls::<methods::DataDeleteAll>().len()
                        + daemon.calls::<methods::DataImport>().len()
                };
                let found = wrongly_asked(&stores, next, sent, vcx, |vcx| {
                    pane.update_in(vcx, |p, window, cx| match what {
                        "archive" => p.bulk(Bulk::Archive, window, cx),
                        "delete" => p.bulk(Bulk::Delete, window, cx),
                        _ => p.import_from("/tmp/chats.json".into(), window, cx),
                    })
                });
                wrong.extend(found.map(|w| format!("{what}, {w}")));
            }
        }
        assert!(wrong.is_empty(), "{wrong:#?}");
    }
}
