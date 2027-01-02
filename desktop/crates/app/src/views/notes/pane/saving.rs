//! NotePane's saving: edits, saves, retries, leaving and quitting, moved out of pane.rs whole.

use super::*;

impl NotePane {
    /// An edit: Edited now, saved after a pause.
    pub(super) fn edited(&mut self, cx: &mut Context<Self>) {
        if self.load != Load::Ready || self.refused.is_some() {
            return;
        }
        if !self.dirty(cx) {
            if self.save == SaveState::Edited {
                self.save = SaveState::Saved;
                cx.notify();
            }
            return;
        }
        self.written_at = Some(cx.background_executor().now());
        if self.save != SaveState::Saving {
            self.save = SaveState::Edited;
        }
        self._debounce = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                cx.background_executor().timer(SAVE_DELAY).await;
                let _ = this.update(cx, |this, cx| {
                    this._debounce = None;
                    this.save_now(cx);
                });
            }),
        );
        cx.notify();
    }

    /// Saves now what differs from the server's copy.
    pub fn save_now(&mut self, cx: &mut Context<Self>) {
        self._debounce = None;
        // This save is the retry any failed one waited for.
        self.retrying = false;
        if self.hold {
            // A deleted note has nothing to save: whoever waits for it hears so.
            if self.discarded {
                self.settle(cx);
            }
            return;
        }
        for recording in std::mem::take(&mut self.recordings_held) {
            self.keep_recording(recording, cx);
        }
        // Opened under another account than the one active now: its text is
        // held, not sent, so it never reaches the other account (which may
        // hold the same note, shared with it). A list being read again names
        // nobody: no change.
        let active = self.stores.accounts.read(cx).active().map(|a| a.id.clone());
        if self.opened_under.is_some() && active.is_some() && active != self.opened_under {
            self.held_for_account = true;
        }
        // Held for its account: nothing is sent until that account is back
        // (those waiting for a save are not kept waiting for it).
        if self.held_for_account {
            self.settle(cx);
            return;
        }
        if self.load != Load::Ready
            || self.refused.is_some()
            || !self.detail.as_ref().is_some_and(|d| d.summary.can_edit)
        {
            self.settle(cx);
            return;
        }
        // What becomes of the words is said once the dictation has ended.
        if self.refused_in_run.is_some() {
            return;
        }
        if self.saving_rev.is_some() {
            self.save_again = true;
            return;
        }
        if !self.dirty(cx) {
            if self.save != SaveState::Saved {
                self.save = SaveState::Saved;
                cx.notify();
            }
            self.settle(cx);
            return;
        }
        let ops = self.editor.read(cx).ops();
        let title = self.resolved_title(cx);
        let revision = self.editor.read(cx).revision();
        self.saving_rev = Some((revision, title.clone()));
        self.save = SaveState::Saving;
        cx.notify();
        let call = self.rpc.call::<methods::NotesSave>(&NoteSave {
            id: Some(self.id.clone()),
            title: title.clone(),
            ops: Some(ops.clone()),
            markdown: None,
            page_id: Some(self.page_id.clone()),
            base_ops: Some(self.base_ops.clone()),
            base_title: Some(self.saved_title.clone()),
            draft_of: None,
            account_id: self.opened_under.clone(),
        });
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| this.saved(result, ops, title, revision, cx));
        })
        .detach();
    }

    pub(super) fn saved(
        &mut self,
        result: Result<NoteDetail, RpcError>,
        ops: Vec<Value>,
        title: String,
        revision: u64,
        cx: &mut Context<Self>,
    ) {
        self.saving_rev = None;
        self.last_own_save = Some(cx.background_executor().now());
        match result {
            Ok(mut detail) => {
                self.saves_landed += 1;
                if detail.recovered_from.is_some() {
                    self.recovered = true;
                }
                self.follow_id(&detail.summary.id, cx);
                // With the title alone saved, the note's text is still the other one.
                let title_alone = ops == self.saved_ops;
                if self.copy.holds_shown && title_alone {
                    self.copy.named_while_written(&detail, true);
                } else {
                    self.copy.named(&detail);
                }
                self.saved_ops = ops;
                self.saved_title = title;
                // Files the stored page gained meanwhile (a recording
                // attached) show as cards, as the phone's editor puts them
                // in: those the save kept that it did not send.
                let sent: Vec<String> = Doc::from_ops(&self.saved_ops)
                    .blocks
                    .iter()
                    .filter_map(|b| b.file_link().map(|f| f.id))
                    .collect();
                let stored = Doc::from_ops(&detail.ops);
                let gained: Vec<FileLink> = stored
                    .blocks
                    .iter()
                    .filter_map(|b| b.file_link())
                    .filter(|f| !sent.contains(&f.id))
                    .collect();
                self.base_ops = with_files(&self.saved_ops, &gained);
                // A text that came with the title was never shown here.
                if title_alone && let Some(shown) = &self.detail {
                    detail.markdown = shown.markdown.clone();
                }
                self.detail = Some(detail);
                self.playable_changed(cx);
                self.save = SaveState::Saved;
                if !gained.is_empty() {
                    self.editor.update(cx, |e, cx| e.append_cards(&gained, cx));
                }
                let _ = revision;
                if self.dirty(cx) {
                    self.save = SaveState::Edited;
                    self.save_again = true;
                }
            }
            Err(e) if is_refusal(&e, "readOnly") => {
                self.refuse(Refusal::ReadOnly, cx);
            }
            Err(e) if is_reason(&e, "account") => {
                // Opened under an account no longer active: the text never
                // goes to the next one. It stays here, unsaved, until its own
                // account is back ([`Self::held_for_account`]). A refusal
                // answered once that account is back already (sent while the
                // other was active) is tried again, as a failed save is.
                log::warn!("notes.save: {e}");
                self.save = SaveState::Failed;
                self.save_again = false;
                let active = self.stores.accounts.read(cx).active().map(|a| a.id.clone());
                if active.is_some() && active == self.opened_under {
                    self.retry_later(cx);
                } else {
                    self.held_for_account = true;
                }
            }
            Err(e) if is_refusal(&e, "note") => {
                // Deleted elsewhere, and only its title was changed here.
                self.save = SaveState::Saved;
                self.save_again = false;
                self.set_load(Load::Missing, cx);
            }
            Err(e) if is_refusal(&e, "page") => {
                self.refuse(Refusal::PageMissing, cx);
            }
            Err(e) => {
                log::warn!("notes.save: {e}");
                self.save = SaveState::Failed;
                self.retry_later(cx);
            }
        }
        cx.notify();
        if std::mem::take(&mut self.save_again) {
            self.save_now(cx);
        } else {
            self.settle(cx);
        }
    }

    /// The words shown can't be saved where they are: what to do with them is offered.
    fn refuse(&mut self, refusal: Refusal, cx: &mut Context<Self>) {
        self.refused = Some(refusal);
        self.refusal_offered = false;
        self.editor.update(cx, |e, cx| e.set_read_only(true, cx));
        self.save = SaveState::Failed;
        self.save_again = false;
    }

    /// The account may not read the note any more: it closes, unless it holds words
    /// that are saved nowhere.
    pub(super) fn read_refused(&mut self, cx: &mut Context<Self>) {
        if self.run.is_some() {
            self.refused_in_run = Some(self.page_asked);
            self.dictation.update(cx, |d, cx| d.stop(cx));
            return;
        }
        if self.dirty(cx) {
            self.refuse(Refusal::ReadOnly, cx);
        } else {
            self.set_load(Load::NoAccess, cx);
        }
        self._debounce = None;
        self.retrying = false;
        self.settle(cx);
        cx.notify();
    }

    /// A failed save is tried again after a while (or on the next edit);
    /// soon while Quit waits on it, within Quit's wait.
    pub(super) fn retry_later(&mut self, cx: &mut Context<Self>) {
        let delay = if self.quit_waiters.is_empty() {
            RETRY_DELAY
        } else {
            QUIT_RETRY_DELAY
        };
        self.retry_after(delay, cx);
    }

    /// [`Self::retry_later`], after `delay`. Quit waits for the retry (its
    /// text is not saved yet).
    pub(super) fn retry_after(&mut self, delay: Duration, cx: &mut Context<Self>) {
        self.retrying = true;
        self._debounce = Some(
            cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
                cx.background_executor().timer(delay).await;
                let _ = this.update(cx, |this, cx| {
                    this._debounce = None;
                    this.save_now(cx);
                });
            }),
        );
    }

    /// Nothing is saving: those waiting for it hear so.
    pub(super) fn settle(&mut self, cx: &mut Context<Self>) {
        if self.saving_rev.is_some() {
            return;
        }
        for waiter in self.waiters.drain(..) {
            let _ = waiter.send(());
        }
        // A failed save still to be tried again keeps Quit waiting too
        // (within its wait).
        if !self.audio_pending(cx) && !self.retrying {
            for waiter in self.quit_waiters.drain(..) {
                let _ = waiter.send(());
            }
        }
        cx.emit(PaneEvent::Settled);
    }

    /// The accounts were read: Quit waits no more for a recording of another one.
    pub(super) fn settle_for_quit(&mut self, cx: &mut Context<Self>) {
        if !self.quit_waiters.is_empty() {
            self.settle(cx);
        }
    }

    /// Resolves once the dictation run has ended (at once with none).
    pub(super) fn run_ended(&mut self) -> futures::channel::oneshot::Receiver<()> {
        let (tx, rx) = futures::channel::oneshot::channel();
        if self.run.is_some() {
            self.run_waiters.push(tx);
        } else {
            let _ = tx.send(());
        }
        rx
    }

    /// The dictation run is over: no later words land in the text, and those
    /// waiting for its end hear so.
    pub(super) fn end_run(&mut self) {
        self.run = None;
        for waiter in self.run_waiters.drain(..) {
            let _ = waiter.send(());
        }
    }

    /// A recording or dictation still to come in, a recording on its way to
    /// conduitd, or one that waits for the accounts to be read.
    pub(super) fn audio_pending(&self, cx: &App) -> bool {
        self.recorder.is_some()
            || self.run.is_some()
            || self.recordings_out > 0
            || (!self.recordings_held.is_empty()
                && self.stores.accounts.read(cx).known_scope().is_none())
    }

    /// Quit: the note is left (a recording and dictation end), what is
    /// unsaved is saved, and the future resolves once that has landed and
    /// the recording's audio or the dictation's last words are in.
    pub fn finish_for_quit(
        &mut self,
        cx: &mut Context<Self>,
    ) -> impl std::future::Future<Output = ()> + use<> {
        let (tx, rx) = futures::channel::oneshot::channel();
        self.quit_waiters.push(tx);
        self.leave(cx);
        async move {
            let _ = rx.await;
        }
    }

    /// Saves now; resolves once the save has landed (or there was nothing
    /// to save).
    pub fn flush(
        &mut self,
        cx: &mut Context<Self>,
    ) -> impl std::future::Future<Output = ()> + use<> {
        let (tx, rx) = futures::channel::oneshot::channel();
        self.waiters.push(tx);
        self.save_now(cx);
        async move {
            let _ = rx.await;
        }
    }

    /// The note is left (another note or area shown): dictation and a
    /// recording end, and what is unsaved is saved.
    /// Shown again after it was left (its save still out): no longer
    /// leaving.
    pub fn shown_again(&mut self, cx: &mut Context<Self>) {
        self.leaving = false;
        self.copy.told();
        cx.notify();
    }

    pub fn leave(&mut self, cx: &mut Context<Self>) {
        self.leaving = true;
        self.page_change = None;
        self.stop_enhancing(cx);
        // A pane whose save is still out stays alive a while after it is
        // left: its recording stops now, not when the pane goes.
        self.stop_audio(cx);
        // Before dictation is told to stop: how that ends is still said.
        self.unsay_microphone(cx);
        if self.dictation.read(cx).is_active() {
            self.dictation.update(cx, |d, cx| d.finish(cx));
        }
        if let Some(recorder) = &self.recorder {
            recorder.update(cx, |r, cx| r.stop(cx));
        }
        self.save_now(cx);
    }

    /// The player lets go of its recording: playing stops, and a download
    /// still out is dropped with it (its answer finds no recording held).
    pub(super) fn stop_audio(&mut self, cx: &mut Context<Self>) {
        if self.audio.read(cx).current_key().is_some() {
            self.audio.update(cx, |a, cx| a.stop(cx));
        }
    }

    /// The user deleted this note here: what was not saved yet goes with
    /// it (it is not kept as a new note, as a note deleted elsewhere is).
    pub fn forget_edits(&mut self, cx: &mut Context<Self>) {
        self._debounce = None;
        self.retrying = false;
        self.hold = true;
        self.discarded = true;
        self.recordings_held.clear();
        self.refused = None;
        self.saved_ops = self.editor.read(cx).ops();
        self.saved_title = self.resolved_title(cx);
        self.save = SaveState::Saved;
        self.settle(cx);
    }

    /// Save as My Own Note: the refused text becomes a note of its own,
    /// which opens.
    pub fn save_as_own_note(&mut self, cx: &mut Context<Self>) {
        // Made only under the account the note was opened under.
        if !self.account_active(cx) {
            return;
        }
        let ops = self.editor.read(cx).ops();
        let title = self.resolved_title(cx);
        let call = self.rpc.call::<methods::NotesSave>(&NoteSave {
            id: None,
            title,
            ops: Some(ops),
            markdown: None,
            // What was not edited is written as it stands in this note.
            draft_of: Some(self.id.clone()),
            page_id: Some(self.page_id.clone()),
            base_ops: Some(self.base_ops.clone()),
            base_title: None,
            account_id: self.opened_under.clone(),
        });
        let stores = self.stores.clone();
        cx.spawn(async move |this: WeakEntity<Self>, cx: &mut AsyncApp| {
            let result = call.await;
            let _ = this.update(cx, |this, cx| match result {
                Ok(detail) => {
                    // The draft is kept: nothing is left to save here.
                    this.refused = None;
                    this.saved_ops = this.editor.read(cx).ops();
                    this.settle(cx);
                    // Another account doesn't have it.
                    if this.is_anothers_turn(cx) {
                        return;
                    }
                    let id = detail.summary.id;
                    stores.navigation.update(cx, |n, cx| {
                        n.open_item(crate::stores::navigation::AreaItem::Note(id), cx)
                    });
                }
                // Refused as another account's (conduitd switched before this
                // window heard): the draft stays held, offered again under
                // its own account.
                Err(e) if is_reason(&e, "account") => {
                    log::warn!("notes.save (own note): {e}");
                    this.refusal_offered = false;
                }
                Err(e) => {
                    log::warn!("notes.save (own note): {e}");
                    let text = cx.l10n().desktop_note_create_failed();
                    this.toast(NoticeLevel::Error, text, cx);
                }
            });
        })
        .detach();
    }

    /// The words, or some written before them, may be stored here: conduitd
    /// lets go of those first, once the server's text can take their place.
    fn discard_stored_draft(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        // Given up only under the account the note was opened under.
        if !self.account_active(cx) {
            return;
        }
        let call = self.rpc.call::<methods::NotesDiscardDraft>(&NoteOpen {
            id: self.id.clone(),
            page_id: Some(self.page_id.clone()),
            newest: false,
            account_id: self.opened_under.clone(),
        });
        cx.spawn_in(window, async move |this, cx| {
            let result = call.await;
            let _ = this.update_in(cx, |this, window, cx| {
                if let Err(e) = result {
                    log::warn!("notes.discardDraft: {e}");
                    if this.draft_stored() {
                        let l = cx.l10n();
                        let text = match e.code {
                            ErrorCode::Offline => l.desktop_couldnt_reach_server(),
                            _ => l.named_action_failed(&l.desktop_discard()),
                        };
                        this.toast(NoticeLevel::Error, text, cx);
                        return;
                    }
                }
                this.show_as_stored(window, cx);
            });
        })
        .detach();
    }

    /// Discard Changes: the refused text goes; the note shows as stored.
    pub fn discard_changes(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.refused == Some(Refusal::ReadOnly) {
            self.discard_stored_draft(window, cx);
            return;
        }
        self.show_as_stored(window, cx);
    }

    fn show_as_stored(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.refused = None;
        self.save = SaveState::Saved;
        let page = self.page_id.clone();
        self.set_load(Load::Loading, cx);
        self.open_page(Some(page), window, cx);
        self.settle(cx);
        cx.notify();
    }

    // ── Pages ───────────────────────────────────────────────────────────
}
