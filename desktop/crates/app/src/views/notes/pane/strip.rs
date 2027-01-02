//! NotePane's recording strip, player, files list and footer, moved out of pane.rs whole.

use super::*;
use crate::views::chat::rows::queued::https_in_use;
use crate::views::main_window::PaneWidth;
use crate::views::notes::columns;

impl NotePane {
    pub(super) fn recording_strip(
        &mut self,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let recorder = self.recorder.clone()?;
        let l = self.l(cx);
        let r = t.roles;
        let (phase, level, elapsed) = {
            let rec = recorder.read(cx);
            (rec.phase, rec.level, rec.elapsed())
        };
        let clock = crate::stores::dictation::clock(elapsed);
        let label = match phase {
            RecordPhase::Starting => l.preparing_recording(),
            RecordPhase::Recording { .. } => l.recording_audio(),
            RecordPhase::Saving => l.processing_recording(),
        };
        let (stop, cancel) = (recorder.downgrade(), recorder.downgrade());
        Some(
            div()
                .id("note-recording")
                .role(Role::Status)
                .aria_label(SharedString::from(format!("{label} {clock}")))
                .w_full()
                .flex()
                .items_center()
                .gap(px(10.))
                .px(px(16.))
                .py(px(8.))
                .bg(raised_fill(t))
                .border_b_1()
                .border_color(r.divider)
                .child(div().size(px(9.)).rounded_full().bg(r.danger))
                .child(div().text_color(r.text).child(label))
                .child(
                    div()
                        .text_color(r.text_subtle)
                        .font_family("Menlo")
                        .child(clock),
                )
                .child(
                    div()
                        .w(px(80.))
                        .h(px(4.))
                        .rounded_full()
                        .bg(r.border)
                        .child(
                            div()
                                .h_full()
                                .rounded_full()
                                .bg(r.text_subtle)
                                .w(relative(level.clamp(0., 1.))),
                        ),
                )
                .child(div().flex_1())
                .child(
                    Button::new("note-recording-cancel", l.cancel()).on_click(Rc::new(
                        move |_, _, cx| {
                            cancel.update(cx, |r, cx| r.cancel(cx)).ok();
                        },
                    )),
                )
                .child(
                    Button::new("note-recording-stop", l.desktop_stop_and_save())
                        .primary()
                        .disabled(phase == RecordPhase::Saving)
                        .on_click(Rc::new(move |_, _, cx| {
                            stop.update(cx, |r, cx| r.stop(cx)).ok();
                        })),
                )
                .into_any_element(),
        )
    }

    /// Play or Pause for one of the note's recordings still waiting to
    /// upload, played from this Mac.
    pub fn toggle_waiting(&mut self, id: &str, cx: &mut Context<Self>) {
        let http = self.stores.connection.read(cx).http().cloned();
        let source = AudioSource::Waiting {
            note_id: self.id.clone(),
            id: id.to_string(),
            account: self.opened_under.clone(),
        };
        let key = format!("waiting:{id}");
        let account = self.active_account(cx);
        self.audio
            .update(cx, |a, cx| a.toggle(&key, source, http, account, cx));
    }

    /// The player's words.
    pub(super) fn player_words(&self, cx: &App) -> PlayerWords {
        let l = self.l(cx);
        PlayerWords {
            play: l.video_play().into(),
            pause: l.voice_call_pause().into(),
            position: l.desktop_note_audio_position().into(),
            failed: l.failed_to_load_audio().into(),
            loading: l.desktop_loading().into(),
        }
    }

    /// A recording row's Play or Pause, by the player's state for `key`.
    pub(super) fn play_button(
        &self,
        id: SharedString,
        key: &str,
        on_click: ClickHandler,
        cx: &App,
    ) -> AnyElement {
        let words = self.player_words(cx);
        let playing = self.audio.read(cx).state(key).is_some_and(|s| s.playing);
        let label = if playing { words.pause } else { words.play };
        IconButton::new(
            id,
            if playing {
                IconName::Pause
            } else {
                IconName::Play
            },
            label.clone(),
        )
        .size(28., 14.)
        .tooltip(label)
        .on_click(on_click)
        .into_any_element()
    }

    /// Under a recording row's name: the player's scrubber and time while
    /// it holds `key`, else `fallback`.
    pub(super) fn player_line(
        &self,
        id: &str,
        key: &str,
        fallback: AnyElement,
        t: &ConduitTheme,
        cx: &App,
    ) -> AnyElement {
        match self.audio.read(cx).state(key) {
            Some(state) => super::super::audio::progress(
                id,
                key,
                state,
                &self.audio,
                &self.player_words(cx),
                t,
            ),
            None => fallback,
        }
    }

    pub(super) fn waiting_recordings(
        &mut self,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        if self.recordings.is_empty() {
            return None;
        }
        let l = self.l(cx);
        let r = t.roles;
        let entity = cx.entity().downgrade();
        let moved = https_in_use(cx);
        let rows: Vec<AnyElement> = self
            .recordings
            .iter()
            .map(|rec| {
                let state = match rec.state {
                    NoteRecordingState::Waiting | NoteRecordingState::Unknown => {
                        l.desktop_recording_waiting()
                    }
                    NoteRecordingState::Uploading => l.desktop_recording_uploading(),
                    NoteRecordingState::Failed if rec.needs_https && !moved => {
                        l.server_takes_files_https_only()
                    }
                    NoteRecordingState::Failed => l.desktop_recording_upload_failed(),
                };
                let (retry, remove, play) = (entity.clone(), entity.clone(), entity.clone());
                let (retry_id, remove_id, play_id) =
                    (rec.id.clone(), rec.id.clone(), rec.id.clone());
                let key = format!("waiting:{}", rec.id);
                // While it uploads it is not played, as on the phone.
                let playable = rec.state != NoteRecordingState::Uploading;
                let leading = if playable {
                    self.play_button(
                        SharedString::from(format!("note-waiting-play-{}", rec.id)),
                        &key,
                        Rc::new(move |_, _, cx| {
                            let id = play_id.clone();
                            play.update(cx, |p, cx| p.toggle_waiting(&id, cx)).ok();
                        }),
                        cx,
                    )
                } else {
                    icon(IconName::AudioLines, 18., r.text_subtle).into_any_element()
                };
                let status = div()
                    .text_size(px(t.metrics.small))
                    .text_color(if rec.state == NoteRecordingState::Failed {
                        r.danger
                    } else {
                        r.text_subtle
                    })
                    .child(state.clone())
                    .into_any_element();
                let second = self.player_line(
                    &format!("note-waiting-audio-{}", rec.id),
                    &key,
                    status,
                    t,
                    cx,
                );
                div()
                    .id(SharedString::from(format!("note-waiting-{}", rec.id)))
                    .role(Role::Group)
                    .aria_label(SharedString::from(format!("{}, {state}", rec.name)))
                    .w_full()
                    .flex()
                    .items_center()
                    .gap(px(10.))
                    .px(px(10.))
                    .py(px(8.))
                    .rounded(px(10.))
                    .border_1()
                    .border_color(r.border)
                    .child(leading)
                    .child(
                        div()
                            .flex_1()
                            .min_w_0()
                            .flex()
                            .flex_col()
                            .child(div().truncate().text_color(r.text).child(rec.name.clone()))
                            .child(second),
                    )
                    .when(rec.state == NoteRecordingState::Failed, |d| {
                        d.child(
                            Button::new(
                                SharedString::from(format!("note-waiting-retry-{}", rec.id)),
                                l.desktop_try_again(),
                            )
                            .on_click(Rc::new(move |_, _, cx| {
                                let id = retry_id.clone();
                                retry.update(cx, |p, cx| p.retry_recording(id, cx)).ok();
                            })),
                        )
                    })
                    .when(rec.state != NoteRecordingState::Uploading, |d| {
                        d.child(
                            IconButton::new(
                                SharedString::from(format!("note-waiting-remove-{}", rec.id)),
                                IconName::X,
                                l.desktop_discard_recording_menu(),
                            )
                            .size(26., 14.)
                            .on_click(Rc::new(move |_, window, cx| {
                                let id = remove_id.clone();
                                remove
                                    .update(cx, |p, cx| p.remove_recording(id, window, cx))
                                    .ok();
                            })),
                        )
                    })
                    .into_any_element()
            })
            .collect();
        Some(
            div()
                .w_full()
                .flex()
                .flex_col()
                .gap(px(6.))
                .pt(px(16.))
                .child(
                    div()
                        .text_size(px(t.metrics.small + 0.5))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(r.text_subtle)
                        .child(l.desktop_recordings_waiting()),
                )
                .children(rows)
                .into_any_element(),
        )
    }

    /// Files an older server keeps in the note's file list (not linked in
    /// the text).
    pub(super) fn listed_files(
        &mut self,
        t: &ConduitTheme,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let detail = self.detail.as_ref()?;
        let shown: Vec<String> = self
            .editor
            .read(cx)
            .cards()
            .into_iter()
            .map(|c| c.id)
            .collect();
        let files: Vec<NoteFile> = detail
            .files
            .iter()
            .filter(|f| !shown.contains(&f.id))
            .cloned()
            .collect();
        if files.is_empty() {
            return None;
        }
        let l = self.l(cx);
        let r = t.roles;
        let entity = cx.entity().downgrade();
        let editable = self.editable();
        let rows: Vec<AnyElement> = files
            .into_iter()
            .map(|f| {
                let link = FileLink {
                    id: f.id.clone(),
                    name: f.name.clone(),
                };
                let act = |action: FileAction| -> ClickHandler {
                    let (entity, link) = (entity.clone(), link.clone());
                    Rc::new(move |_, window, cx| {
                        let link = link.clone();
                        entity
                            .update(cx, |p, cx| p.file_action(link, action, window, cx))
                            .ok();
                    })
                };
                let audio = is_audio(&f.name);
                let leading = if audio {
                    self.play_button(
                        SharedString::from(format!("note-listed-play-{}", f.id)),
                        &f.id,
                        act(FileAction::Play),
                        cx,
                    )
                } else {
                    icon(IconName::FileText, 18., r.text_subtle).into_any_element()
                };
                let name_line = div()
                    .flex_1()
                    .min_w_0()
                    .flex()
                    .flex_col()
                    .child(div().truncate().text_color(r.text).child(f.name.clone()))
                    .when(audio, |d| {
                        let id = format!("note-listed-audio-{}", f.id);
                        d.when_some(
                            self.audio.read(cx).state(&f.id).map(|state| (id, state)),
                            |d, (id, state)| {
                                d.child(super::super::audio::progress(
                                    &id,
                                    &f.id,
                                    state,
                                    &self.audio,
                                    &self.player_words(cx),
                                    t,
                                ))
                            },
                        )
                    });
                div()
                    .id(SharedString::from(format!("note-listed-file-{}", f.id)))
                    .role(Role::Group)
                    .aria_label(SharedString::from(f.name.clone()))
                    .w_full()
                    .flex()
                    .items_center()
                    .gap(px(10.))
                    .px(px(10.))
                    .py(px(8.))
                    .rounded(px(10.))
                    .border_1()
                    .border_color(r.border)
                    .child(leading)
                    .child(name_line)
                    .when(!audio, |d| {
                        d.child(
                            IconButton::new(
                                SharedString::from(format!("note-listed-look-{}", f.id)),
                                IconName::Eye,
                                l.desktop_quick_look(),
                            )
                            .size(26., 14.)
                            .on_click(act(FileAction::QuickLook)),
                        )
                    })
                    .child(
                        IconButton::new(
                            SharedString::from(format!("note-listed-download-{}", f.id)),
                            IconName::Download,
                            l.download(),
                        )
                        .size(26., 14.)
                        .on_click(act(FileAction::Download)),
                    )
                    .when(editable, |d| {
                        d.child(
                            IconButton::new(
                                SharedString::from(format!("note-listed-remove-{}", f.id)),
                                IconName::X,
                                l.desktop_remove_ellipsis(),
                            )
                            .size(26., 14.)
                            .on_click(act(FileAction::Remove)),
                        )
                    })
                    .into_any_element()
            })
            .collect();
        Some(
            div()
                .w_full()
                .flex()
                .flex_col()
                .gap(px(6.))
                .pt(px(16.))
                .child(
                    div()
                        .text_size(px(t.metrics.small + 0.5))
                        .font_weight(FontWeight::SEMIBOLD)
                        .text_color(r.text_subtle)
                        .child(l.attachments()),
                )
                .children(rows)
                .into_any_element(),
        )
    }

    pub(super) fn footer(
        &mut self,
        t: &ConduitTheme,
        window: &Window,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let l = self.l(cx);
        let r = t.roles;
        let (words, chars) = self.editor.read(cx).doc.counts();
        let status = match (self.save, self.refused) {
            (_, Some(_)) => l.desktop_note_not_saved(),
            (SaveState::Saved, _) if self.copy.holds_shown => l.note_shown_in_copy(),
            (SaveState::Saved, _) => l.desktop_note_saved(),
            (SaveState::Edited, _) => l.desktop_note_edited(),
            (SaveState::Saving, _) => l.desktop_saving(),
            (SaveState::Failed, _) => l.desktop_note_save_failed(),
        };
        let read_only = self.detail.as_ref().is_some_and(|d| !d.summary.can_edit);
        let ai = match self.ai {
            Some(AiAction::Title) => Some(l.desktop_note_generating_title()),
            Some(AiAction::Enhance) => Some(l.desktop_note_enhancing()),
            None => None,
        };
        let listening = matches!(
            self.dictation.read(cx).phase,
            DictationPhase::Listening { .. }
        );
        let retry: ClickHandler = {
            let entity = cx.entity().downgrade();
            Rc::new(move |_, _, cx| {
                entity.update(cx, |p, cx| p.save_now(cx)).ok();
            })
        };
        // Beside the list the note has no toolbar, whose button stops it elsewhere.
        let beside_list = columns::shown(PaneWidth::of(window, cx), true) == columns::Shown::Both;
        let stop = (beside_list && self.ai == Some(AiAction::Enhance)).then(|| {
            let entity = cx.entity().downgrade();
            // No taller than the line: it comes and goes, and nothing moves for it.
            div()
                .debug_selector(|| "note-footer-stop".into())
                .flex_none()
                .my(px(-6.))
                .ml(px(-6.))
                .child(
                    IconButton::new(
                        "note-footer-stop",
                        IconName::CircleStop,
                        l.desktop_stop_generating(),
                    )
                    .size(24., 14.)
                    .shortcut(conduit_components::views::focus::hints(cx).stop.clone())
                    .on_click(Rc::new(move |_, _, cx| {
                        entity.update(cx, |p, cx| p.stop_enhancing(cx)).ok();
                    })),
                )
        });
        div()
            .id("note-footer")
            .debug_selector(|| "note-footer".into())
            // No status: it changes with each key.
            .role(Role::Group)
            .aria_label(SharedString::from(format!(
                "{}, {}",
                l.word_count(words as i64),
                l.char_count(chars as i64)
            )))
            .w_full()
            .flex()
            .items_center()
            .gap(px(12.))
            .px(px(20.))
            .py(px(6.))
            .border_t_1()
            .border_color(r.divider)
            .text_size(px(t.metrics.small + 0.5))
            .text_color(r.text_subtle)
            .child(l.word_count(words as i64))
            .child(l.char_count(chars as i64))
            .when(listening, |d| {
                d.child(div().text_color(r.text).child(l.desktop_listening()))
            })
            .when_some(ai, |d, text| d.child(div().text_color(r.text).child(text)))
            .children(stop)
            .child(div().flex_1())
            .when(!read_only, |d| {
                d.child(
                    div()
                        .id("note-save-status")
                        .debug_selector(|| "note-save-status".into())
                        .min_w_0()
                        .aria_label(SharedString::from(status.clone()))
                        .child(status),
                )
                .when(
                    self.save == SaveState::Failed && self.refused.is_none(),
                    |d| {
                        d.child(
                            Button::new("note-save-retry", l.desktop_try_again())
                                .ghost()
                                .on_click(retry),
                        )
                    },
                )
            })
            .into_any_element()
    }
}
