//! NotePane's dictation and audio recordings, moved out of pane.rs whole.

use super::*;
use crate::stores::dictation::Target;
use crate::stores::dictation::{Notice, open_settings_label};
use crate::stores::toasts::Retry;
use crate::views::chat::dictation::notice_text;
use crate::views::settings::Tab;

/// A recording that has ended, on its way to conduitd.
pub(super) struct Recording {
    pub path: std::path::PathBuf,
    pub page: String,
    /// The one it was made under; none where none was known.
    pub account: Option<String>,
    /// How often it was refused as another account's with its own in charge.
    pub refusals: u32,
}

impl NotePane {
    pub fn toggle_dictation(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if !self.editable() {
            return;
        }
        if self.dictation.read(cx).is_active() {
            self.dictation.update(cx, |d, cx| d.stop(cx));
            return;
        }
        self.unsay_microphone(cx);
        let focus = self.editor.read(cx).focus.clone();
        window.focus(&focus, cx);
        let (anchor, _) = self.editor.read(cx).run_anchor();
        self.run = Some(DictationRun {
            anchor,
            len: 0,
            started: false,
            revision: self.editor.read(cx).revision(),
        });
        let note = Target::note(self.account_of_note(cx));
        self.dictation.update(cx, |d, cx| {
            d.set_target(note, cx);
            d.start(cx)
        });
        cx.notify();
    }

    /// The window is closed, or hides for that: nothing listens without one. What was
    /// said comes into the text, and is saved; a recording is kept as after its Stop.
    /// Until then the note stays, though another window may show it by then.
    pub fn window_gone(&mut self, cx: &mut Context<Self>) {
        if !self.dictation.read(cx).is_active() && self.recorder.is_none() {
            return;
        }
        self.page_change = None;
        let ended = self.run_ended();
        self.dictation.update(cx, |d, cx| {
            // Else its words are on their way.
            if d.is_listening() {
                d.stop(cx);
            }
        });
        let (kept, is_kept) = futures::channel::oneshot::channel();
        if let Some(recorder) = self.recorder.clone() {
            self.quit_waiters.push(kept);
            recorder.update(cx, |r, cx| r.stop(cx));
        }
        let note = cx.entity();
        cx.spawn(async move |_, cx| {
            let _ = ended.await;
            note.update(cx, |n, cx| n.flush(cx)).await;
            // At once where nothing was recorded.
            let _ = is_kept.await;
            drop(note);
        })
        .detach();
    }

    pub(super) fn on_dictation(&mut self, e: &DictationEvent, cx: &mut Context<Self>) {
        match e {
            DictationEvent::Text { text, .. } => {
                let Some(run) = &mut self.run else {
                    return;
                };
                let before = {
                    let plain = self.editor.read(cx).doc.plain_text();
                    // An edit before the run's start while it went on can
                    // leave the start inside a character: its start then.
                    let mut at = run.anchor.min(plain.len());
                    while !plain.is_char_boundary(at) {
                        at -= 1;
                    }
                    plain[..at].to_string()
                };
                // A space first when the text before does not end in one,
                // as the phone's run adds it.
                let spaced = if !before.is_empty()
                    && !before.ends_with(char::is_whitespace)
                    && !text.is_empty()
                {
                    format!(" {text}")
                } else {
                    text.clone()
                };
                let (anchor, len, first) = (run.anchor, run.len, !run.started);
                let new_len = self
                    .editor
                    .update(cx, |e, cx| e.replace_run(anchor, len, &spaced, first, cx));
                let revision = self.editor.read(cx).revision();
                if let Some(run) = &mut self.run {
                    run.len = new_len;
                    run.started = true;
                    run.revision = revision;
                }
            }
            DictationEvent::Transcribed(text) => {
                self.editor.update(cx, |e, cx| e.insert_text(text, cx));
            }
            DictationEvent::Heard => {}
            DictationEvent::Ended { restore } => {
                if let Some(run) = self.run.take()
                    && *restore
                    && run.started
                {
                    self.editor.update(cx, |e, cx| {
                        e.replace_run(run.anchor, run.len, "", false, cx)
                    });
                }
                self.end_run();
                if let Some(page) = self.refused_in_run.take()
                    && page == self.page_asked
                {
                    self.read_refused(cx);
                }
                if let Some(notice) = self.dictation.read(cx).notice.clone() {
                    self.say_notice(&notice, cx);
                }
                // A note left while dictating goes once the words are in.
                if self.leaving {
                    self.save_now(cx);
                } else {
                    // What the run kept out.
                    self.changed_elsewhere(cx);
                }
            }
        }
        cx.notify();
    }

    // ── Recordings ──────────────────────────────────────────────────────

    pub fn record_audio(&mut self, cx: &mut Context<Self>) {
        if !self.editable() || self.recorder.is_some() {
            return;
        }
        self.unsay_microphone(cx);
        let input = self.record_input.clone();
        let recorder = cx.new(|cx| Recorder::start(input, cx));
        let page = self.page_id.clone();
        let account = self.account_of_note(cx);
        let sub = cx.subscribe(&recorder, move |this, _, e: &RecorderEvent, cx| {
            this.recorder = None;
            let l = this.l(cx);
            match e {
                RecorderEvent::Saved(path) => {
                    let recording = Recording {
                        path: path.clone(),
                        page: page.clone(),
                        account: account.clone(),
                        refusals: 0,
                    };
                    this.keep_recording(recording, cx)
                }
                RecorderEvent::Denied => this.say_notice(&Notice::MicrophoneDenied, cx),
                RecorderEvent::Failed(e) => {
                    log::warn!("recording: {e}");
                    this.say_microphone(l.recording_failed(), None, cx)
                }
                RecorderEvent::Cancelled => {}
            }
            // A note left while recording goes once the audio is handed on.
            if this.leaving || !this.quit_waiters.is_empty() {
                this.save_now(cx);
            }
            cx.notify();
        });
        self._subscriptions.push(sub);
        self.recorder = Some(recorder.clone());
        cx.observe(&recorder, |_, _, cx| cx.notify()).detach();
        cx.notify();
    }

    /// Why a dictation or a recording stopped, in the words chat dictation
    /// uses, with the settings that help: the OS's where it has a page for
    /// it, else Settings › Voice.
    fn say_notice(&mut self, notice: &Notice, cx: &mut Context<Self>) {
        let l = self.l(cx);
        let action = if let Some(url) = notice.settings_url() {
            Some((
                open_settings_label(&l),
                Retry::new(move |cx| cx.open_url(url)),
            ))
        } else if notice.helped_by_audio_settings() {
            Some((
                l.desktop_audio_settings_button(),
                Retry::new(|cx| crate::open_settings(Some(Tab::Audio), cx)),
            ))
        } else {
            None
        };
        self.say_microphone(notice_text(notice, &l), action, cx);
    }

    /// Dictation and recordings say one thing at a time.
    pub(super) fn say_microphone(
        &mut self,
        text: String,
        action: Option<(String, Retry)>,
        cx: &mut Context<Self>,
    ) {
        if !self.is_anothers_turn(cx) {
            self.tell_microphone(text, action, cx);
        }
    }

    /// [`Self::say_microphone`], whoever is in charge.
    fn tell_microphone(
        &mut self,
        text: String,
        action: Option<(String, Retry)>,
        cx: &mut Context<Self>,
    ) {
        self.unsay_microphone(cx);
        let about = self.microphone.clone();
        self.stores.toasts.update(cx, |t, cx| match action {
            Some((label, run)) => {
                t.show_with_action(NoticeLevel::Error, text, label, run, about, cx)
            }
            None => t.show_about(NoticeLevel::Error, about, text, cx),
        });
    }

    /// Another start, or the note left: what was said no longer holds.
    pub(super) fn unsay_microphone(&mut self, cx: &mut Context<Self>) {
        self.refusal_told = None;
        self.stores
            .toasts
            .update(cx, |t, cx| t.dismiss_about(&self.microphone, cx));
    }

    /// `recording` is saved: the notice that it wasn't goes, and no other one.
    fn unsay_refusal(&mut self, recording: &Recording, cx: &mut Context<Self>) {
        if self.refusal_told.as_ref() == Some(&recording.path) {
            self.unsay_microphone(cx);
        }
    }

    /// Whether the account `recording` was made under isn't known to be in charge:
    /// another one is, or the accounts are being read.
    fn waits(&self, recording: &Recording, cx: &App) -> bool {
        let account = &recording.account;
        account.is_some() && self.stores.accounts.read(cx).known_scope().as_ref() != Some(account)
    }

    pub(super) fn keep_recording(&mut self, mut recording: Recording, cx: &mut Context<Self>) {
        if self.discarded {
            return;
        }
        if self.waits(&recording, cx) {
            self.recordings_held.push(recording);
            return;
        }
        self.recordings_out += 1;
        let call = self
            .rpc
            .call::<methods::NotesAddRecording>(&NoteRecordingAdd {
                note_id: self.id.clone(),
                path: recording.path.to_string_lossy().to_string(),
                page_id: Some(recording.page.clone()),
                account_id: recording.account.clone(),
            });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                let l = this.l(cx);
                match result {
                    _ if this.discarded => {}
                    Ok(_) if this.waits(&recording, cx) => {
                        this.recordings_unread = recording.account.clone();
                        this.unsay_refusal(&recording, cx);
                    }
                    // Its list can be from before the recording was stored, or
                    // empty, where the account changed and back meanwhile.
                    Ok(_) => {
                        this.refresh_recordings(cx);
                        this.unsay_refusal(&recording, cx);
                        this.toast(NoticeLevel::Info, l.audio_recording_saved(), cx);
                    }
                    // Not lost: handed over again once its account is back, or
                    // after a while where it is back already, as a draft is.
                    Err(e) if is_reason(&e, "account") && recording.account.is_some() => {
                        log::warn!("notes.addRecording: {e}");
                        let back = !this.waits(&recording, cx);
                        recording.refusals += u32::from(back);
                        // The first can be from a switch away and back.
                        if back && recording.refusals == 2 {
                            this.tell_microphone(l.desktop_recording_save_failed(), None, cx);
                            this.refusal_told = Some(recording.path.clone());
                        }
                        this.recordings_held.push(recording);
                        if back {
                            this.retry_later(cx);
                        }
                    }
                    Err(e) => {
                        log::warn!("notes.addRecording: {e}");
                        // Lost work, which its account isn't told of later. The words
                        // name neither the note nor the account.
                        this.tell_microphone(l.desktop_recording_save_failed(), None, cx);
                    }
                }
                this.recordings_out = this.recordings_out.saturating_sub(1);
                // Quit waits until conduitd has the audio.
                if this.leaving || !this.quit_waiters.is_empty() {
                    this.settle(cx);
                }
                cx.notify();
            });
        })
        .detach();
    }

    /// The one place the note's load state changes: what is not shown any
    /// more (missing, failed, reloading) is not played either.
    pub(super) fn set_load(&mut self, load: Load, cx: &mut Context<Self>) {
        self.load = load;
        self.playable_changed(cx);
    }

    /// The one place the waiting recordings are replaced.
    pub(super) fn adopt_recordings(
        &mut self,
        recordings: Vec<NoteRecordingDto>,
        cx: &mut Context<Self>,
    ) {
        self.recordings = recordings;
        self.playable_changed(cx);
    }

    /// What the note offers Play/Pause for now, by the player's key: its
    /// recording cards, recordings among the files listed under it, and the
    /// waiting recordings not uploading.
    pub(super) fn playable_keys(&self, cx: &App) -> Vec<String> {
        // Loading, missing or failed: the note and its controls are not shown.
        if self.load != Load::Ready {
            return Vec::new();
        }
        let cards: Vec<FileLink> = self.editor.read(cx).cards();
        let mut keys: Vec<String> = cards
            .iter()
            .filter(|c| is_audio(&c.name))
            .map(|c| c.id.clone())
            .collect();
        if let Some(detail) = &self.detail {
            keys.extend(
                detail
                    .files
                    .iter()
                    .filter(|f| is_audio(&f.name) && !cards.iter().any(|c| c.id == f.id))
                    .map(|f| f.id.clone()),
            );
        }
        keys.extend(
            self.recordings
                .iter()
                .filter(|r| r.state != NoteRecordingState::Uploading)
                .map(|r| format!("waiting:{}", r.id)),
        );
        keys
    }

    /// Whose Open WebUI server hears what is said into the note: the account
    /// it was opened under, whichever is in use by the time it is sent.
    pub(super) fn account_of_note(&self, cx: &App) -> Option<String> {
        self.opened_under
            .clone()
            .or_else(|| self.active_account(cx))
    }

    /// The account in charge now (none while the list is being read).
    pub(super) fn active_account(&self, cx: &App) -> Option<String> {
        self.stores.accounts.read(cx).active().map(|a| a.id.clone())
    }

    /// Called after every change of what the note can play (its cards,
    /// listed files, waiting recordings, the page shown) and of the account
    /// in charge: the player plays only what still has a Play/Pause to stop
    /// it with, for the account it started under. A recording removed,
    /// uploading, on another page, or started under another account than
    /// the one in charge (loading or held) stops; any other plays on. A list
    /// being read again names nobody: no change.
    pub(super) fn playable_changed(&mut self, cx: &mut Context<Self>) {
        let audio = self.audio.read(cx);
        let Some(held) = audio.current_key().map(str::to_string) else {
            return;
        };
        let started_under = audio.current_account().map(str::to_string);
        let active = self.active_account(cx);
        let other_account = active.is_some() && active != started_under;
        if other_account || !self.playable_keys(cx).contains(&held) {
            self.stop_audio(cx);
        }
    }

    pub(super) fn refresh_recordings(&mut self, cx: &mut Context<Self>) {
        let call = self.rpc.call::<methods::NotesRecordings>(&NoteRef {
            id: self.id.clone(),
            account_id: self.opened_under.clone(),
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                if let Ok(list) = result
                    && list.note_id == this.id
                    && list.recordings != this.recordings
                {
                    this.adopt_recordings(list.recordings, cx);
                    cx.notify();
                }
            });
        })
        .detach();
    }

    pub(super) fn retry_recording(&mut self, id: String, cx: &mut Context<Self>) {
        let call = self
            .rpc
            .call::<methods::NotesRetryRecording>(&NoteRecordingRef {
                note_id: self.id.clone(),
                id,
                account_id: self.opened_under.clone(),
            });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| {
                match result {
                    Ok(list) => this.adopt_recordings(list.recordings, cx),
                    Err(e) => {
                        log::warn!("notes.retryRecording: {}", e.code);
                        let text = this.l(cx).desktop_transcription_failed();
                        this.toast(NoticeLevel::Error, text, cx);
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    pub(super) fn remove_recording(
        &mut self,
        id: String,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let l = self.l(cx);
        let spec = SheetSpec::new(
            l.desktop_discard_recording_title(),
            l.desktop_discard_recording_body(),
            l.desktop_discard(),
            l.cancel(),
        )
        .destructive();
        let ask = crate::views::sheet::ask_for_account(&self.stores, window, spec, cx);
        let rpc = self.rpc.clone();
        let recording = NoteRecordingRef {
            note_id: self.id.clone(),
            id,
            account_id: self.opened_under.clone(),
        };
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            if !ask.await {
                return;
            }
            let result = rpc.call::<methods::NotesRemoveRecording>(&recording).await;
            let _ = this.update(cx, |this, cx| {
                let stays = match result {
                    Ok(list) => {
                        // One that could not be deleted is in the list still.
                        let stays = list.recordings.iter().any(|r| r.id == recording.id);
                        this.adopt_recordings(list.recordings, cx);
                        stays
                    }
                    Err(e) => {
                        log::warn!("notes.removeRecording: {}", e.code);
                        true
                    }
                };
                if stays {
                    let text = this.l(cx).recording_discard_failed();
                    this.toast(NoticeLevel::Error, text, cx);
                }
                cx.notify();
            });
        })
        .detach();
    }

    // ── Files ───────────────────────────────────────────────────────────

    pub(super) fn server_id(&self, cx: &App) -> Option<String> {
        self.stores
            .accounts
            .read(cx)
            .active()
            .map(|a| a.connection.id.clone())
    }
}
