//! NotePane's attached files: open, download, transcribe, remove, attach; moved out of pane.rs whole.

use conduit_daemon::http::TranscribeFor;

use super::*;
use crate::stores::accounts::AccountsStore;
use crate::stores::files::save_marked;
use crate::stores::rpc::file_needs_https;
use crate::views::chat::composer_notices::attachment_failed_text;

/// Whether `opened`, the account a file was uploaded for, is the one in use. A
/// change of accounts under way is waited for: it can be about another one.
pub(super) async fn still_in_use(
    accounts: &Entity<AccountsStore>,
    opened: Option<&str>,
    cx: &mut AsyncApp,
) -> bool {
    let (done, over) = futures::channel::oneshot::channel();
    let mut done = Some(done);
    let _watch = cx.update(|cx| {
        cx.observe(accounts, move |a, cx| {
            if a.read(cx).busy.is_none()
                && let Some(done) = done.take()
            {
                let _ = done.send(());
            }
        })
    });
    if accounts.read_with(cx, |a, _| a.busy.is_some()) {
        let _ = over.await;
    }
    accounts.read_with(cx, |a, _| {
        opened.is_none() || a.active().map(|a| a.id.as_str()) == opened
    })
}

impl NotePane {
    /// Shows the files the stored page gained, as cards at the end, and leaves
    /// the text shown as it is. Nothing is unsaved here, and nothing is after.
    pub(super) fn take_files(&mut self, detail: NoteDetail, cx: &mut Context<Self>) {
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
        let stored = Doc::from_ops(&detail.ops).to_ops();
        let kept = Doc::from_ops(&with_files(&self.saved_ops, &gained)).to_ops();
        self.copy.named_while_written(&detail, stored != kept);
        cx.notify();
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

    pub fn file_action_for_tests(
        &mut self,
        link: FileLink,
        action: FileAction,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        self.file_action(link, action, window, cx)
    }

    pub(super) fn file_action(
        &mut self,
        link: FileLink,
        action: FileAction,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let Some(server_id) = self.server_id(cx) else {
            return;
        };
        let file = FileRef {
            server_id,
            file_id: link.id.clone(),
        };
        match action {
            FileAction::Play => {
                let http = self.stores.connection.read(cx).http().cloned();
                let source = AudioSource::File {
                    server_id: file.server_id.clone(),
                    file_id: file.file_id.clone(),
                };
                let account = self.active_account(cx);
                self.audio
                    .update(cx, |a, cx| a.toggle(&link.id, source, http, account, cx));
            }
            FileAction::QuickLook | FileAction::Open => {
                let how = if action == FileAction::Open {
                    OpenWith::DefaultApp
                } else {
                    OpenWith::QuickLook
                };
                let files = self.detail.iter().flat_map(|d| &d.files);
                let kind = files
                    .filter(|f| f.id == link.id)
                    .find_map(|f| f.content_type.clone());
                let kind = kind.unwrap_or_default();
                let stores = self.stores.clone();
                crate::views::held_file::open(&stores, file, &link.name, &kind, how, window, cx);
            }
            FileAction::Download => self.download(file, link.name, cx),
            FileAction::Transcribe => self.transcribe(file, link, cx),
            FileAction::Remove => self.confirm_remove(link, window, cx),
        }
    }

    pub(super) fn download(&mut self, file: FileRef, name: String, cx: &mut Context<Self>) {
        let downloads = conduit_daemon::paths::downloads();
        let ask = cx.prompt_for_new_path(&downloads, Some(&name));
        let staged = stage_file(file, &name, cx);
        let stores = self.stores.clone();
        let asked = stores.accounts.read(cx).scope_key();
        cx.spawn(async move |_, cx: &mut AsyncApp| {
            let Ok(Ok(Some(target))) = ask.await else {
                return;
            };
            let result = match staged.await {
                Ok(path) => {
                    cx.background_executor()
                        .spawn(
                            async move { save_marked(&path, &target).map_err(|e| e.to_string()) },
                        )
                        .await
                }
                Err(e) => Err(e),
            };
            if let Err(e) = result {
                log::warn!("downloading a note's file: {e}");
                cx.update(|cx| {
                    if !stores.accounts.read(cx).is_another(&asked) {
                        let text = cx.l10n().desktop_file_download_failed();
                        (stores.toasts).update(cx, |t, cx| t.show(NoticeLevel::Error, text, cx));
                    }
                });
            }
        })
        .detach();
    }

    /// Transcribe: the recording's words, as a paragraph under its card.
    pub(super) fn transcribe(&mut self, file: FileRef, link: FileLink, cx: &mut Context<Self>) {
        let http = self.stores.connection.read(cx).http().cloned();
        let staged = stage_file(file, &link.name, cx);
        let asked = Transcription {
            block: self.editor.read(cx).card_block(&link.id),
            page: self.page_asked,
        };
        let account = self.account_of_note(cx);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result: Result<String, RpcError> = async {
                let path = staged.await.map_err(failed)?;
                let bytes = std::fs::read(&path).map_err(failed)?;
                let http = http.ok_or_else(|| failed("the daemon is not running"))?;
                let (tx, rx) = futures::channel::oneshot::channel();
                conduit_daemon::runtime::shared().spawn(async move {
                    let whose = TranscribeFor::Note {
                        account: account.as_deref(),
                    };
                    let result = http.transcribe(bytes.into(), Some("server"), whose).await;
                    let _ = tx.send(result);
                });
                let value = rx.await.map_err(failed)??;
                Ok(value
                    .get("text")
                    .and_then(Value::as_str)
                    .unwrap_or_default()
                    .to_string())
            }
            .await;
            let _ = this.update(cx, |this, cx| this.transcribed(asked, result, cx));
        })
        .detach();
    }

    /// A recording's transcript is in: after the card it was asked from.
    pub(super) fn transcribed(
        &mut self,
        asked: Transcription,
        result: Result<String, RpcError>,
        cx: &mut Context<Self>,
    ) {
        let l = self.l(cx);
        match result {
            // Another page is shown (or asked for) now: the words were said
            // on the one left, and are not put into this one.
            Ok(_) if asked.page != self.page_asked => {}
            Ok(text) if !text.trim().is_empty() => {
                self.editor
                    .update(cx, |e, cx| e.insert_after_block(asked.block, &text, cx));
            }
            Ok(_) => self.toast(NoticeLevel::Info, l.desktop_nothing_heard(), cx),
            Err(e) => {
                log::warn!("transcribing a note's recording: {e}");
                let text = match file_needs_https(&e) {
                    true => l.server_takes_files_https_only(),
                    false => l.desktop_transcription_failed(),
                };
                self.toast(NoticeLevel::Error, text, cx);
            }
        }
    }

    pub(super) fn confirm_remove(
        &mut self,
        link: FileLink,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let l = self.l(cx);
        let spec = SheetSpec::new(
            l.desktop_remove_file_title(&link.name),
            l.desktop_remove_file_message(),
            l.desktop_settings_remove_server(),
            l.cancel(),
        )
        .destructive();
        let ask = crate::views::sheet::ask_for_account(&self.stores, window, spec, cx);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if !ask.await {
                return;
            }
            let _ = this.update(cx, |this, cx| this.remove_file(link, cx));
        })
        .detach();
    }

    /// Takes a file off the note: its card out of the text, and out of an
    /// older server's file list.
    pub(super) fn remove_file(&mut self, link: FileLink, cx: &mut Context<Self>) {
        if let Some(block) = self.editor.read(cx).card_block(&link.id) {
            self.editor.update(cx, |e, cx| e.remove_block(block, cx));
        }
        // Gone from the files listed under the note too (not shown there
        // while the server detaches it); back if the server refuses.
        let removed = self.detail.as_mut().and_then(|d| {
            let at = d.files.iter().position(|f| f.id == link.id)?;
            Some(d.files.remove(at))
        });
        self.playable_changed(cx);
        let flushed = self.flush(cx);
        let call_for = {
            let rpc = self.rpc.clone();
            let request = NoteDetach {
                note_id: self.id.clone(),
                file_id: link.id.clone(),
                page_id: Some(self.page_id.clone()),
                account_id: self.opened_under.clone(),
            };
            move || rpc.call::<methods::NotesDetach>(&request)
        };
        let asked = self.page_asked;
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            flushed.await;
            let result = call_for().await;
            let _ = this.update(cx, |this, cx| match result {
                // Another page is shown: it reads its own files.
                Ok(_) if this.page_asked != asked => {}
                Ok(detail) => {
                    if let Some(d) = &mut this.detail {
                        d.files = detail.files;
                    }
                    this.playable_changed(cx);
                    cx.notify();
                }
                Err(e) => {
                    log::warn!("notes.detach: {e}");
                    if this.page_asked == asked
                        && let (Some(d), Some(file)) = (&mut this.detail, removed)
                        && !d.files.iter().any(|f| f.id == file.id)
                    {
                        d.files.push(file);
                        cx.notify();
                    }
                }
            });
        })
        .detach();
    }

    /// Attach File…: picks files, uploads them and links them from the page.
    pub fn attach_files(&mut self, cx: &mut Context<Self>) {
        if !self.editable() {
            return;
        }
        let ask = cx.prompt_for_paths(gpui_kit::PathPromptOptions {
            files: true,
            directories: false,
            multiple: true,
            prompt: Some(cx.l10n().attach().into()),
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if let Ok(Ok(Some(paths))) = ask.await {
                let _ = this.update(cx, |this, cx| this.attach_paths(paths, cx));
            }
        })
        .detach();
    }

    /// Uploads `paths` and attaches them, after saving the text.
    pub fn attach_paths(&mut self, paths: Vec<std::path::PathBuf>, cx: &mut Context<Self>) {
        if !self.editable() || paths.is_empty() {
            return;
        }
        let http = self.stores.connection.read(cx).http().cloned();
        let rpc = self.rpc.clone();
        let note_id = self.id.clone();
        let page_id = self.page_id.clone();
        let asked = self.page_asked;
        let account = self.opened_under.clone();
        // Uploaded for one account, a file is attached to no other one's note,
        // which can have the same id. The pane may be gone by then.
        let (accounts, opened) = (self.stores.accounts.clone(), account.clone());
        let flushed = self.flush(cx);
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            flushed.await;
            let mut last: Option<NoteDetail> = None;
            let mut not_attached = vec![];
            // Said once, however many files it was for.
            let mut https_only = false;
            for path in paths {
                let name = path
                    .file_name()
                    .map(|n| n.to_string_lossy().to_string())
                    .unwrap_or_else(|| "file".into());
                let uploaded = upload(http.clone(), &path, &name, account.clone()).await;
                let file = match uploaded {
                    Ok(file) => file,
                    Err(e) => {
                        log::warn!("uploading {name} for a note: {e}");
                        match file_needs_https(&e) {
                            true => https_only = true,
                            false => not_attached.push((name, Some(e))),
                        }
                        continue;
                    }
                };
                if !still_in_use(&accounts, opened.as_deref(), cx).await {
                    log::warn!("{name} not attached: the account changed");
                    not_attached.push((name, None));
                    continue;
                }
                match rpc
                    .call::<methods::NotesAttach>(&NoteAttach {
                        note_id: note_id.clone(),
                        file,
                        page_id: Some(page_id.clone()),
                        account_id: opened.clone(),
                    })
                    .await
                {
                    Ok(detail) => last = Some(detail),
                    Err(e) => {
                        log::warn!("notes.attach: {e}");
                        not_attached.push((name, Some(e)));
                    }
                }
            }
            let ours = still_in_use(&accounts, opened.as_deref(), cx).await;
            let _ = this.update(cx, |this, cx| {
                // The cards belong to the page they were attached to: another
                // page shown now keeps its own (that page shows them when it
                // is opened again).
                if let Some(detail) = last.filter(|_| this.page_asked == asked) {
                    let links: Vec<FileLink> = Doc::from_ops(&detail.ops)
                        .blocks
                        .iter()
                        .filter_map(|b| b.file_link())
                        .collect();
                    this.base_ops = with_files(&this.base_ops, &links);
                    if let Some(d) = &mut this.detail {
                        d.files = detail.files.clone();
                    }
                    this.editor.update(cx, |e, cx| e.append_cards(&links, cx));
                    this.playable_changed(cx);
                }
                // The next account is told nothing of the last one's files.
                if ours {
                    this.say_not_attached(not_attached, https_only, cx);
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// The files that were not attached, by name, and why, where that is known;
    /// `https_only`: some for the server's address.
    pub(super) fn say_not_attached(
        &mut self,
        files: Vec<(String, Option<RpcError>)>,
        https_only: bool,
        cx: &mut Context<Self>,
    ) {
        let l = self.l(cx);
        // Opened under no account, it can't be told whose server refused them.
        let known = self.opened_under.is_some();
        for (name, why) in files {
            let text = attachment_failed_text(&name, why.as_ref().filter(|_| known), &l);
            self.toast(NoticeLevel::Error, text, cx);
        }
        // Last: only the newest notices stay when there are many.
        if https_only {
            self.toast(NoticeLevel::Error, l.server_takes_files_https_only(), cx);
        }
    }

    /// Runs a toolbar menu's command.
    pub fn run(&mut self, command: Command, window: &mut Window, cx: &mut Context<Self>) {
        match command {
            Command::GenerateTitle => self.generate_title(window, cx),
            Command::Enhance => self.enhance(window, cx),
            Command::StopEnhancing => {
                self.stop_enhancing(cx);
            }
            Command::ShowPage(page) => self.show_page(page, window, cx),
            Command::Style(kind) => self.editor.update(cx, |e, cx| e.toggle_kind(kind, cx)),
            Command::AttachFile => self.attach_files(cx),
            Command::RecordAudio => self.record_audio(cx),
            Command::Dictate => self.toggle_dictation(window, cx),
        }
    }

    // ── Rendering ───────────────────────────────────────────────────────
}
