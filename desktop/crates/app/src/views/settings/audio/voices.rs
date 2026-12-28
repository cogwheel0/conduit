//! Settings › Voice's voices: a list with a play button at the end of each
//! row, which says a sentence in that voice without choosing it.

use conduit_components::announce::Says as _;
use conduit_components::views::focus::{
    ControlExt as _, RadioGroupExt as _, Ring, radio_option_id,
};
use conduit_components::views::kit::{IconButton, field_fill, field_fill_hover};
use gpui_kit::{Role, ScrollHandle, Toggled};

use super::*;

/// The list, while it is open. A long one scrolls in its own frame.
#[derive(Default)]
pub struct VoiceList {
    pub open: bool,
    scroll: ScrollHandle,
    /// The failure shown was said aloud.
    failure_said: bool,
}

impl AudioPane {
    /// The voices of the engine chosen, the default (an empty value) first,
    /// and the one chosen, which is listed also when the engine doesn't name it
    /// (now, or in this language).
    fn voice_choices(&self, s: &AppSettingsDto, l10n: &L10n) -> (Vec<Choice>, String) {
        let mut voices = vec![Choice::new("", l10n.tts_system_default())];
        let chosen = if s.tts_engine != "server" {
            voices.extend(
                speech::voices_for(&self.device_voices, l10n.locale())
                    .into_iter()
                    .map(|v| Choice::new(v.id, format!("{} ({})", v.name, v.language))),
            );
            &s.tts_voice
        } else {
            let listed = self.server_voices.iter().flat_map(|list| &list.voices);
            voices.extend(listed.map(|v| {
                let name = if v.name.is_empty() { &v.id } else { &v.name };
                Choice::new(v.id.clone(), name.clone())
            }));
            &s.tts_server_voice_id
        };
        let chosen = chosen.clone().unwrap_or_default();
        if !voices.iter().any(|v| v.value == chosen) {
            let known = self.device_voices.iter().find(|v| v.id == chosen);
            let label = known.map(|v| format!("{} ({})", v.name, v.language));
            let label = label.unwrap_or_else(|| chosen.clone());
            voices.insert(1, Choice::new(chosen.clone(), label));
        }
        (voices, chosen)
    }

    /// Says a sentence in `voice` (empty: the engine's default), or stops it.
    pub fn sample(&mut self, voice: &str, cx: &mut Context<Self>) {
        let text = cx.l10n().tts_preview_text();
        self.stores
            .speech
            .update(cx, |s, cx| s.sample(voice.to_string(), text, cx));
    }

    /// Ends the list's sample, and takes back that one failed.
    pub(super) fn stop_sample(&mut self, cx: &mut Context<Self>) {
        if self.stores.speech.read(cx).sampled().is_some() {
            self.stores.speech.update(cx, |s, cx| s.stop(cx));
        }
    }

    /// Says once that a voice could not be played, as it is first shown.
    pub(super) fn say_sample_failed(&mut self, cx: &mut Context<Self>) {
        let failed = self.stores.speech.read(cx).sample_failed();
        if failed && !std::mem::replace(&mut self.voice_list.failure_said, failed) {
            conduit_components::announce::announce(
                cx.l10n().tts_sample_failed(),
                conduit_components::announce::Priority::Medium,
                cx,
            );
        }
        self.voice_list.failure_said = failed;
    }

    /// Opens the list at the voice chosen, or closes it, its sample with it.
    pub fn toggle_voices(&mut self, cx: &mut Context<Self>) {
        self.voice_list.open = !self.voice_list.open;
        if self.voice_list.open {
            let s = self.store().read(cx).settings().clone();
            let (voices, chosen) = self.voice_choices(&s, &cx.l10n().clone());
            let at = voices.iter().position(|v| v.value == chosen);
            self.voice_list.scroll.scroll_to_item(at.unwrap_or(0));
        } else {
            self.stop_sample(cx);
        }
        cx.notify();
    }

    /// The Playback Voice row, with `preview` beside the voice, and under it
    /// the list while it is open.
    pub(super) fn voice_rows(
        &self,
        s: &AppSettingsDto,
        preview: AnyElement,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Vec<AnyElement> {
        let (voices, chosen) = self.voice_choices(s, l10n);
        let at = voices.iter().position(|v| v.value == chosen);
        let shown = at.map_or(&chosen, |i| &voices[i].label).clone();
        let open = self.voice_list.open;
        let t = cx.conduit().clone();
        let r = t.roles;
        let view = cx.entity().downgrade();
        let field = div()
            .id("audio-tts-voice")
            .role(Role::Button)
            .aria_label(SharedString::from(format!("{}: {shown}", l10n.tts_voice())))
            .aria_expanded(open)
            .h(px(conduit_components::views::settings::POPUP_HEIGHT))
            .max_w(px(280.))
            .pl(px(9.))
            .pr(px(6.))
            .flex()
            .flex_none()
            .items_center()
            .gap(px(6.))
            .rounded(px(6.))
            .border(px(conduit_components::theme::HAIRLINE))
            .border_color(r.border_strong)
            .bg(field_fill(&t))
            .hover(|s| s.bg(field_fill_hover(&t)))
            .text_size(px(13.))
            .text_color(r.text)
            .cursor_pointer()
            .child(div().min_w_0().truncate().child(SharedString::from(shown)))
            .child(conduit_components::assets::icon(
                if open {
                    IconName::ChevronUp
                } else {
                    IconName::ChevronDown
                },
                11.,
                r.text_subtle,
            ))
            .on_click(move |_, _, cx| {
                let _ = view.update(cx, |v, cx| v.toggle_voices(cx));
            })
            .keyboard_control(Ring::Outset(6.), window, cx);
        let control = div()
            .flex()
            .items_center()
            .gap(px(6.))
            .child(field)
            .child(preview);
        let mut rows = vec![
            settings_row(
                Some(IconName::AudioLines),
                l10n.tts_voice(),
                None,
                control,
                cx,
            )
            .into_any_element(),
        ];
        if open {
            rows.push(self.voice_list(voices, at, l10n, cx));
        }
        rows
    }

    fn voice_list(
        &self,
        voices: Vec<Choice>,
        chosen: Option<usize>,
        l10n: &L10n,
        cx: &mut Context<Self>,
    ) -> AnyElement {
        let t = cx.conduit().clone();
        let r = t.roles;
        let speech = self.stores.speech.read(cx);
        let playing = speech.sampling().map(str::to_string);
        let failed = speech.sample_failed();
        // A call has the speech. Only this keeps a sample out of it: the core's
        // rule for samples doesn't see a call of a window's chat.
        let in_call = self.stores.call.read(cx).is_active();
        let count = voices.len();
        let values: Vec<String> = voices.iter().map(|v| v.value.clone()).collect();
        let view = cx.entity().downgrade();
        let choose = {
            let view = view.clone();
            Rc::new(move |i: usize, _: &mut Window, cx: &mut App| {
                let Some(value) = values.get(i) else { return };
                let _ = view.update(cx, |v, cx| {
                    v.choose_voice(value, cx);
                    v.voice_list.scroll.scroll_to_item(i);
                });
            })
        };
        let rows = voices.into_iter().enumerate().map(|(i, voice)| {
            let on = chosen == Some(i);
            let sampled = playing.as_deref() == Some(voice.value.as_str());
            let label = SharedString::from(voice.label.clone());
            let choose = choose.clone();
            let view = view.clone();
            div()
                .w_full()
                .h(px(30.))
                .flex_none()
                .px(px(12.))
                .flex()
                .items_center()
                .gap(px(8.))
                .hover(|s| s.bg(r.hover))
                .child(
                    div()
                        .id(radio_option_id("tts-voice", i, on))
                        .role(Role::RadioButton)
                        .aria_label(label.clone())
                        .aria_toggled(Toggled::from(on))
                        .aria_position_in_set(i + 1)
                        .aria_size_of_set(count)
                        .flex_1()
                        .min_w_0()
                        .flex()
                        .items_center()
                        .gap(px(8.))
                        .text_size(px(13.))
                        .text_color(r.text)
                        .cursor_pointer()
                        .radio_option_outline(on, 4., cx)
                        .child(div().flex_1().min_w_0().truncate().child(label))
                        .when(on, |d| {
                            d.child(conduit_components::assets::icon(
                                IconName::Check,
                                14.,
                                r.text,
                            ))
                        })
                        .on_click(move |_, window, cx| choose(i, window, cx)),
                )
                .child(
                    IconButton::new(
                        gpui_kit::ElementId::NamedInteger("voice-sample".into(), i as u64),
                        if sampled {
                            IconName::Square
                        } else {
                            IconName::Play
                        },
                        if sampled {
                            l10n.tts_stop()
                        } else {
                            l10n.tts_play_sample(&voice.label)
                        },
                    )
                    .size(24., 12.)
                    .disabled(in_call)
                    .on_click(Rc::new(move |_, _, cx| {
                        let _ = view.update(cx, |v, cx| v.sample(&voice.value, cx));
                    })),
                )
        });
        let list = div()
            .id("tts-voice-list")
            .role(Role::RadioGroup)
            .aria_label(SharedString::from(l10n.tts_select_voice()))
            .radio_group(chosen.unwrap_or(0), count, Some(choose.clone()), cx)
            .w_full()
            .max_h(px(270.))
            .overflow_y_scroll()
            .track_scroll(&self.voice_list.scroll)
            .children(rows);
        div()
            .w_full()
            .flex()
            .flex_col()
            .py(px(4.))
            .child(list)
            .when(failed, |d| {
                d.child(
                    div()
                        .id("voice-sample-failed")
                        .role(Role::Status)
                        .px(px(12.))
                        .py(px(6.))
                        .text_size(px(12.))
                        .text_color(r.danger)
                        .says(l10n.tts_sample_failed()),
                )
            })
            .into_any_element()
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{SpeechProgress, SpeechState, SpeechStatus, VoiceOption};

    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;
    use crate::stores::settings::SettingsStore;
    use crate::views::settings::{SettingsView, Tab};

    /// The voices the daemon was asked to say a sentence in, and how often it
    /// was asked to stop.
    fn asked(daemon: &FakeDaemon) -> (Vec<String>, usize) {
        let samples = daemon.calls::<methods::SpeechPreview>();
        let voices = samples.iter().map(|c| c["voice"].as_str().unwrap().into());
        (
            voices.collect(),
            daemon.calls::<methods::SpeechStop>().len(),
        )
    }

    /// Playing a voice chooses nothing, and choosing one plays nothing. What
    /// plays ends as the list closes and as the page is left.
    #[gpui_kit::test]
    fn a_voice_is_heard_without_choosing_it(cx: &mut gpui_kit::TestAppContext) {
        let daemon = FakeDaemon::new();
        let voices = ["heron", "gull"].map(|id| VoiceOption {
            id: id.into(),
            name: id.to_uppercase(),
        });
        daemon.returns::<methods::VoiceVoices>(VoiceVoices {
            voices: voices.to_vec(),
            ..Default::default()
        });
        daemon.returns::<methods::SettingsGet>(AppSettingsDto {
            tts_engine: "server".into(),
            tts_server_voice_id: Some("swan".into()),
            ..crate::stores::app_settings::desktop_defaults()
        });
        let reading = std::sync::atomic::AtomicI64::new(0);
        let next = move || reading.fetch_add(1, std::sync::atomic::Ordering::SeqCst) + 1;
        let next = std::sync::Arc::new(next);
        let playing = next.clone();
        daemon.on::<methods::SpeechPreview>(move |p| {
            Ok(serde_json::to_value(SpeechState {
                progress: SpeechProgress {
                    status: SpeechStatus::Speaking,
                    reading: playing(),
                    message_id: Some("a-sample".into()),
                    sample_voice: p["voice"].as_str().map(Into::into),
                    ..Default::default()
                },
                sentences: vec![],
            })
            .unwrap())
        });
        daemon.on::<methods::SpeechStop>(move |_| {
            Ok(serde_json::to_value(SpeechState {
                progress: SpeechProgress {
                    reading: next(),
                    ..Default::default()
                },
                sentences: vec![],
            })
            .unwrap())
        });
        let temp = crate::temp_dir_for_test();
        let scratch = temp.path().to_path_buf();
        let stores = cx.update(|cx| {
            crate::views::test_globals(cx);
            Stores::for_test(daemon.rpc(), &scratch, cx)
        });
        stores.app_settings.update(cx, |s, cx| s.refresh(cx));
        let speech = stores.speech.clone();
        let settings =
            cx.new(|_| SettingsStore::load(scratch.join("prefs.json"), false, vec!["en".into()]));
        let (view, vcx) = cx.add_window_view(move |window, cx| {
            SettingsView::new(settings, stores, Tab::Audio, window, cx)
        });
        vcx.run_until_parked();
        let pane = view.read_with(vcx, |v, _| v.audio.clone().unwrap());
        let sampling = |vcx: &mut gpui_kit::VisualTestContext| {
            speech.read_with(vcx, |s, _| s.sampling().map(str::to_string))
        };

        // The voice saved is one the server no longer has: it stays the one
        // chosen, with a row that the keyboard finds.
        let listed = pane.read_with(vcx, |p, cx| {
            let settings = p.store().read(cx).settings().clone();
            let (voices, chosen) = p.voice_choices(&settings, cx.l10n());
            let values: Vec<_> = voices.into_iter().map(|v| v.value).collect();
            (values, chosen)
        });
        let all = ["", "swan", "heron", "gull"].map(String::from).to_vec();
        assert_eq!(listed, (all, "swan".into()));

        pane.update(vcx, |p, cx| p.toggle_voices(cx));
        pane.update(vcx, |p, cx| p.sample("heron", cx));
        vcx.run_until_parked();
        assert_eq!(sampling(vcx).as_deref(), Some("heron"));
        pane.update(vcx, |p, cx| p.sample("", cx));
        vcx.run_until_parked();
        assert_eq!(sampling(vcx).as_deref(), Some(""), "the default voice");
        assert_eq!(asked(&daemon), (vec!["heron".into(), String::new()], 0));
        assert!(daemon.calls::<methods::SettingsSet>().is_empty());

        pane.update(vcx, |p, cx| p.toggle_voices(cx));
        vcx.run_until_parked();
        assert_eq!((sampling(vcx), asked(&daemon).1), (None, 1));

        pane.update(vcx, |p, cx| {
            p.toggle_voices(cx);
            p.choose_voice("gull", cx);
        });
        vcx.run_until_parked();
        let set = daemon.calls::<methods::SettingsSet>();
        assert_eq!(set.len(), 1);
        assert_eq!(set[0]["ttsServerVoiceId"], "gull");
        assert_eq!(asked(&daemon).0.len(), 2, "choosing a voice played it");

        pane.update(vcx, |p, cx| p.sample("gull", cx));
        vcx.run_until_parked();
        view.update(vcx, |v, cx| v.show_tab(Tab::About, cx));
        vcx.run_until_parked();
        assert_eq!((sampling(vcx), asked(&daemon).1), (None, 2));
    }
}
