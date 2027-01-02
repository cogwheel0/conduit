//! A note's title and its enhancement by the model.
//!
//! The model answers for the text it was asked about. While it is at work no other
//! text comes under it, and the stored note is read before its answer is put in: one
//! that somebody else changed, or that may not be edited any more, is shown as it is
//! by then, and the answer is left out. It can be asked for again; their words
//! couldn't.

use super::*;

impl NotePane {
    pub fn generate_title(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.ai.is_some() || !self.editable() {
            return;
        }
        let ops = self.editor.read(cx).ops();
        let before = self.title.read(cx).value().to_string();
        self.ai = Some(AiAction::Title);
        cx.notify();
        let call = self
            .rpc
            .call::<methods::NotesGenerateTitle>(&NoteAi { ops, model: None });
        cx.spawn_in(window, async move |this, cx| {
            let result = call.await;
            let Ok((read, since)) = this.update(cx, |this, cx| this.read_stored(cx)) else {
                return;
            };
            let stored = read.await;
            // Outside the window: a title that is taken in goes through it.
            let Ok(stands) = this.update(cx, |this, cx| {
                let known = this.detail.as_ref().map(|d| &d.summary.title);
                // With a save of this page's under way, what was read can be from before
                // or after it.
                let saves = this.saves_landed != since.landed || this.saving_rev.is_some();
                let stands = editable_note(&stored).is_some_and(|stored| {
                    Some(&stored.summary.title) == known
                        && (saves || this.shows_text_of(stored, cx))
                });
                this.model_done(stored, &since, cx);
                stands && this.editable()
            }) else {
                return;
            };
            let _ = this.update_in(cx, |this, window, cx| {
                let l = this.l(cx);
                match result {
                    // Typed here or changed elsewhere meanwhile: that one stays.
                    Ok(_) if this.title.read(cx).value() != before.as_str() => {}
                    Ok(t) if stands => {
                        this.title
                            .update(cx, |input, cx| input.set_value(t.title, window, cx));
                        this.edited(cx);
                    }
                    Ok(_) => this.toast(NoticeLevel::Error, l.failed_to_generate_title(), cx),
                    Err(e) => {
                        let text = if is_reason(&e, "empty") {
                            l.no_content_to_generate_title()
                        } else if e.code == ErrorCode::Unsupported {
                            l.no_models_available()
                        } else {
                            l.failed_to_generate_title()
                        };
                        this.toast(NoticeLevel::Error, text, cx);
                    }
                }
                cx.notify();
            });
        })
        .detach();
    }

    pub fn enhance(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.ai.is_some() || !self.editable() {
            return;
        }
        let ops = self.editor.read(cx).ops();
        let before = ops.clone();
        self.ai = Some(AiAction::Enhance);
        self.editor.update(cx, |e, cx| e.set_read_only(true, cx));
        cx.notify();
        let call = self
            .rpc
            .call::<methods::NotesEnhance>(&NoteAi { ops, model: None });
        self.enhancing = Some(cx.spawn_in(window, async move |this, cx| {
            let result = call.await;
            let Ok((read, since)) = this.update(cx, |this, cx| this.read_stored(cx)) else {
                return;
            };
            let stored = read.await;
            let _ = this.update(cx, |this, cx| {
                // A card or a transcript can have come in here, too.
                let stands = this.editor.read(cx).ops() == before
                    && editable_note(&stored).is_some_and(|stored| this.shows_text_of(stored, cx));
                this.model_done(stored, &since, cx);
                let l = this.l(cx);
                match result {
                    Ok(body) if stands && this.editable() => {
                        // One step: ⌘Z takes the enhancement back.
                        let doc = Doc::from_ops(&body.ops);
                        this.editor.update(cx, |e, cx| e.set_doc(doc, false, cx));
                        this.toast(NoticeLevel::Info, l.desktop_note_enhanced(), cx);
                    }
                    Ok(_) => this.toast(NoticeLevel::Error, l.failed_to_enhance_note(), cx),
                    Err(e) => {
                        let text = if is_reason(&e, "empty") {
                            l.no_content_to_enhance()
                        } else if e.code == ErrorCode::Unsupported {
                            l.no_models_available()
                        } else {
                            l.failed_to_enhance_note()
                        };
                        this.toast(NoticeLevel::Error, text, cx);
                    }
                }
                cx.notify();
            });
        }));
    }

    /// Stop, or the note is left: the text is free again, and no answer of the model
    /// comes later. Whether the note was being enhanced.
    pub fn stop_enhancing(&mut self, cx: &mut Context<Self>) -> bool {
        if self.ai != Some(AiAction::Enhance) {
            return false;
        }
        self.enhancing = None;
        self.ai = None;
        self.lock_as_needed(cx);
        // What came meanwhile.
        self.changed_elsewhere(cx);
        cx.notify();
        true
    }

    /// The model has answered, or failed: what came meanwhile is taken in, and the
    /// page can be typed in again.
    fn model_done(
        &mut self,
        stored: Result<NoteResult, RpcError>,
        since: &Since,
        cx: &mut Context<Self>,
    ) {
        self.ai = None;
        // First: locked, the text takes no card of a file that came meanwhile.
        self.lock_as_needed(cx);
        self.take_stored(stored, since, cx);
        // Written in meanwhile: what was left out comes after the rest. Or changed again
        // while the note was read.
        if self.rest_left(cx).is_some() || self.heard_meanwhile {
            self.changed_elsewhere(cx);
        }
        // The right to edit can have gone.
        self.lock_as_needed(cx);
    }

    fn lock_as_needed(&mut self, cx: &mut Context<Self>) {
        let editable = self.editable();
        self.editor
            .update(cx, |e, cx| e.set_read_only(!editable, cx));
    }

    /// Whether `stored` has the text last shown or saved here. Saved, it need not be
    /// written as the editor writes it, so the stored ones are compared first.
    fn shows_text_of(&self, stored: &NoteDetail, cx: &App) -> bool {
        self.detail
            .as_ref()
            .is_some_and(|d| d.markdown == stored.markdown)
            || Doc::from_ops(&stored.ops).to_ops() == self.editor.read(cx).ops()
    }
}

/// The note that was read, if it was and may be edited.
fn editable_note(stored: &Result<NoteResult, RpcError>) -> Option<&NoteDetail> {
    let note = stored.as_ref().ok()?.note.as_ref()?;
    note.summary.can_edit.then_some(note)
}
