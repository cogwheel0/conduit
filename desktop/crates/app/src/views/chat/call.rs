//! A voice call, drawn: a strip docked where the composer is, in the chat
//! the call talks in, and a capsule when it is minimised or another chat is
//! open.
//!
//! Docked rather than floating: what is said lands in the chat as ordinary
//! messages, so the call reads best with its chat above it, as the phone's
//! call island sits over its composer; a separate panel would cover the
//! transcript it adds to, and could be lost behind other windows. The
//! menu-bar item shows the call whatever the window does
//! ([`crate::shell::tray`]).
//!
//! * **The strip:** the state (Connecting…, Listening with the meter,
//!   Thinking…, Speaking, Paused, Muted, or that the answer waits in the
//!   chat, which opens it) and the time; what the user said
//!   or the answer being said; in a realtime call, that its voice answered
//!   by itself; Pause or Resume, Mute or Unmute, Stop Speaking while it
//!   speaks, Minimize, and End Call.
//! * **The capsule:** the state and the time, Expand (Show Call when the
//!   call is in another chat), and End Call.
//! * **A failed call:** why, with what to do about it, and Dismiss.
//!
//! The store is [`crate::stores::call`].

use std::rc::Rc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use conduit_components::ActiveConduitTheme as _;
use conduit_components::announce::{Priority, live_text};
use conduit_components::assets::{IconName, icon};
use conduit_components::theme::{ConduitTheme, with_alpha};
use conduit_components::views::kit::{Button, IconButton};
use conduit_components::views::named_sentence::{LINES, named_sentence};
use conduit_protocol::{
    CallErrorKind, CallListenFailure, CallMode, CallPhase, CallRefusal, CallStandardReason,
    CallState,
};
use gpui_kit::prelude::*;
use gpui_kit::{
    Animation, AnimationExt as _, AnyElement, App, Entity, Role, SharedString, div, px,
};

use crate::hold;
use crate::keymap::{KeyStroke, describe};
use crate::l10n::{ActiveL10n as _, L10n};
use crate::stores::call::CallStore;
use crate::stores::dictation::clock;

/// How long the call has run.
pub fn elapsed(started_at_ms: Option<i64>) -> Duration {
    let Some(started) = started_at_ms.and_then(|ms| u64::try_from(ms).ok()) else {
        return Duration::ZERO;
    };
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(started);
    Duration::from_millis(now.saturating_sub(started))
}

/// The state, in words.
pub fn status_text(phase: CallPhase, l10n: &L10n) -> String {
    match phase {
        CallPhase::Idle | CallPhase::Starting => l10n.desktop_connecting(),
        CallPhase::Listening => l10n.voice_call_listening(),
        CallPhase::Sending => l10n.desktop_call_thinking(),
        CallPhase::Speaking => l10n.voice_call_speaking(),
        CallPhase::Paused => l10n.voice_call_paused(),
        CallPhase::Muted => l10n.voice_call_muted(),
        CallPhase::Ending | CallPhase::Ended => l10n.voice_call_disconnected(),
        CallPhase::Error | CallPhase::Unknown => l10n.voice_call_failed(),
    }
}

/// Why core would not start a call, in this language (None for a reason
/// this build doesn't know).
pub fn refusal_text(refusal: CallRefusal, l10n: &L10n) -> Option<String> {
    Some(match refusal {
        CallRefusal::ModelRequired => l10n.voice_call_model_required(),
        CallRefusal::HermesLoading => l10n.voice_call_hermes_loading(),
        CallRefusal::HermesUnavailable => l10n.voice_call_hermes_unavailable(),
        CallRefusal::DirectUnavailable => l10n.voice_call_direct_unavailable(),
        CallRefusal::SignInRequired => l10n.voice_call_sign_in_required(),
        CallRefusal::BackendUnsupported => l10n.voice_call_libre_chat_unavailable(),
        CallRefusal::Unknown => return None,
    })
}

/// "Listening · 0:42".
pub fn status_line(store: &CallStore, l10n: &L10n) -> String {
    let state = store.state();
    let words = if state.waits_in_chat {
        l10n.notification_waiting_body()
    } else {
        status_text(state.phase, l10n)
    };
    l10n.desktop_call_status_time(&words, &clock(elapsed(state.started_at_ms)))
}

/// How a call held to talk is used, while it rests and while it is held.
fn hold_line(state: &CallState, cx: &App) -> Option<String> {
    let l10n = cx.l10n();
    if state.held {
        return Some(l10n.voice_call_hold_release());
    }
    let rests = state.hold_to_talk && state.phase == CallPhase::Muted;
    let keys = || match conduit_components::views::focus::hints(cx).dictate {
        Some(keys) if cfg!(target_os = "macos") => keys.to_string(),
        _ => describe(&KeyStroke::new("space"), false),
    };
    rests.then(|| l10n.desktop_call_hold_to_talk(&keys()))
}

/// Why the call failed, in the user's words: a listen the microphone or the
/// engine could not carry on says what to do, as dictation does.
pub fn error_text(store: &CallStore, l10n: &L10n) -> String {
    if let Some(failure) = store.failure {
        return match failure {
            CallListenFailure::MicrophoneDenied => l10n.desktop_microphone_unavailable(),
            CallListenFailure::SpeechDenied => l10n.desktop_speech_recognition_off(),
            CallListenFailure::NotOnThisMac => l10n.desktop_speech_not_on_this_mac(""),
            CallListenFailure::ServerUnavailable => l10n.desktop_server_does_not_transcribe(),
            CallListenFailure::WhisperNeedsModel => l10n.desktop_whisper_needs_model(),
            CallListenFailure::VoiceProviderNotSetUp => l10n.voice_provider_not_set_up(),
            CallListenFailure::TranscriptionFailed | CallListenFailure::Unknown => {
                l10n.desktop_transcription_failed()
            }
        };
    }
    let state = store.state();
    match state.error_kind {
        Some(CallErrorKind::MicrophoneDenied) => l10n.desktop_microphone_unavailable(),
        Some(CallErrorKind::InputUnavailable) => l10n.voice_input_unavailable(),
        Some(CallErrorKind::Timeout) => l10n.voice_call_start_timeout(),
        Some(CallErrorKind::NoSpeech) => l10n.voice_call_no_speech(),
        Some(CallErrorKind::CallCutOff) => l10n.answer_error_call_cut_off(),
        Some(CallErrorKind::CallRefused) => l10n.answer_error_call_refused(),
        // Core's refusals in this language; other messages as they came (why
        // the reply failed is in this language already).
        Some(CallErrorKind::Message) => state
            .refusal
            .and_then(|r| refusal_text(r, l10n))
            .or_else(|| state.error.clone().filter(|e| !e.trim().is_empty()))
            .unwrap_or_else(|| l10n.voice_call_failed()),
        _ => l10n.voice_call_failed(),
    }
}

/// Whether a realtime call was asked for and this chat cannot have one.
fn takes_turns(reason: Option<CallStandardReason>) -> bool {
    matches!(
        reason,
        Some(
            CallStandardReason::TemporaryChat
                | CallStandardReason::UnsupportedBackend
                | CallStandardReason::VoiceProviderIncomplete
                | CallStandardReason::ServerRealtimeOff
                | CallStandardReason::CallNotPermitted
                | CallStandardReason::NoSessionToken
                | CallStandardReason::HermesVoiceLiveOff
                | CallStandardReason::HermesOtherConnection
                | CallStandardReason::NoAudio
        )
    )
}

/// The meter: five bars, the middle ones the tallest.
fn meter(level: f32, t: &ConduitTheme) -> AnyElement {
    let r = t.roles;
    let weights = [0.55, 0.8, 1.0, 0.8, 0.55];
    div()
        .h(px(18.))
        .flex()
        .items_center()
        .gap(px(2.))
        .children(weights.iter().map(|w| {
            let h = 3. + 15. * (level * w).clamp(0., 1.);
            div().w(px(3.)).h(px(h)).rounded_full().bg(if level > 0.05 {
                r.text
            } else {
                r.text_faint
            })
        }))
        .into_any_element()
}

/// The state's mark, in a round tile: the meter while it listens (or the
/// voice speaks, in a realtime call), a spinner while it connects or
/// thinks, the speaker while it speaks, and the pause or the muted mic.
fn mark(store: &CallStore, size: f32, cx: &App) -> AnyElement {
    let t = cx.conduit().clone();
    let r = t.roles;
    let state = store.state();
    let level = state.level as f32;
    let inner: AnyElement = match state.phase {
        CallPhase::Idle | CallPhase::Starting | CallPhase::Sending => {
            if cx.reduce_motion() {
                icon(IconName::Ellipsis, size * 0.5, r.text_subtle).into_any_element()
            } else {
                super::blocks::spinner("call-busy", size * 0.5, r.text_subtle)
            }
        }
        CallPhase::Listening => meter(level, &t),
        CallPhase::Speaking if state.mode == Some(CallMode::Realtime) => meter(level, &t),
        CallPhase::Speaking => {
            let speaking = icon(IconName::AudioLines, size * 0.5, r.text).into_any_element();
            if cx.reduce_motion() {
                speaking
            } else {
                div()
                    .child(speaking)
                    .with_animation(
                        "call-speaking",
                        Animation::new(Duration::from_millis(1_400)).repeat(),
                        |d, delta| {
                            let p = (delta * std::f32::consts::TAU).cos() * 0.5 + 0.5;
                            d.opacity(0.5 + 0.5 * p)
                        },
                    )
                    .into_any_element()
            }
        }
        CallPhase::Paused => icon(IconName::Pause, size * 0.5, r.text_subtle).into_any_element(),
        CallPhase::Muted => icon(IconName::MicOff, size * 0.5, r.text_subtle).into_any_element(),
        _ => icon(IconName::CircleAlert, size * 0.5, r.danger).into_any_element(),
    };
    div()
        .size(px(size))
        .flex_none()
        .flex()
        .items_center()
        .justify_center()
        .rounded_full()
        .bg(with_alpha(r.text, if t.dark { 0.14 } else { 0.07 }))
        .child(inner)
        .into_any_element()
}

/// Whether a Realtime call is over: it can take a moment to wind up, and its
/// voice says nothing more.
fn is_over(state: &CallState) -> bool {
    state.mode == Some(CallMode::Realtime)
        && matches!(state.phase, CallPhase::Ending | CallPhase::Ended)
}

/// What the strip shows as the words: the answer while it is said, else what
/// the user said. The end of a long one. In a Realtime call the core says
/// which words of the voice show, by sending no others: its phase is `Muted`
/// while the voice goes on, and an answer of its own stays once it was said.
/// Nothing once the call [`is_over`].
fn caption(state: &CallState) -> Option<(String, bool)> {
    if is_over(state) {
        return None;
    }
    let replies = state.mode == Some(CallMode::Realtime) || state.phase == CallPhase::Speaking;
    let (text, reply) = if replies && !state.reply.trim().is_empty() {
        (state.reply.as_str(), true)
    } else if !state.transcript.trim().is_empty() {
        (state.transcript.as_str(), false)
    } else {
        return None;
    };
    let text = text.trim();
    let chars: Vec<char> = text.chars().collect();
    let shown = if chars.len() > 220 {
        format!("…{}", chars[chars.len() - 220..].iter().collect::<String>())
    } else {
        text.to_string()
    };
    Some((shown, reply))
}

/// End Call: the strip's red button, labelled.
fn end_button(id: &'static str, call: &Entity<CallStore>, cx: &App) -> AnyElement {
    let l10n = cx.l10n().clone();
    let r = cx.conduit().roles;
    let weak = call.downgrade();
    IconButton::new(id, IconName::PhoneOff, l10n.voice_call_end())
        .size(30., 15.)
        .round()
        .filled(r.danger_fill, r.danger_foreground)
        .shortcut(conduit_components::views::focus::hints(cx).voice_call)
        .on_click(Rc::new(move |_, _, cx| {
            let _ = weak.update(cx, |c, cx| c.end(cx));
        }))
        .into_any_element()
}

/// The call strip, where the composer is, in the call's chat.
pub fn strip(call: &Entity<CallStore>, cx: &App) -> AnyElement {
    let store = call.read(cx);
    if store.state().phase == CallPhase::Error {
        return failed(call, cx);
    }
    let l10n = cx.l10n().clone();
    let t = cx.conduit().clone();
    let r = t.roles;
    let m = t.metrics;
    let frame = conduit_components::views::composer::composer_frame(&t);
    let state = store.state().clone();
    let status = hold_line(&state, cx).unwrap_or_else(|| status_line(store, &l10n));

    // What waits is answered in the chat, whose composer comes back.
    let line = if state.waits_in_chat {
        let weak = call.downgrade();
        Button::new("call-waits", status.clone())
            .shrinks()
            .on_click(Rc::new(move |_, _, cx| {
                let _ = weak.update(cx, |c, cx| c.toggle_collapsed(cx));
            }))
            .into_any_element()
    } else {
        div()
            .text_size(px(m.body))
            .font_weight(gpui_kit::FontWeight::MEDIUM)
            .text_color(r.text)
            .truncate()
            .child(SharedString::from(status.clone()))
            .into_any_element()
    };

    // Beside the words: in a narrow strip the first row has no room for it.
    let offers_stop = state.can_stop_work && state.work_request.is_some();
    let stop_work = (offers_stop && !is_over(&state)).then(|| {
        let weak = call.downgrade();
        div()
            .debug_selector(|| "call-stop-work".into())
            .flex_none()
            .child(
                Button::new("call-stop-work", l10n.voice_call_stop_work())
                    .disabled(!store.can_stop_work())
                    .on_click(Rc::new(move |_, _, cx| {
                        let _ = weak.update(cx, |c, cx| c.stop_work(cx));
                    })),
            )
    });
    let mut controls: Vec<AnyElement> = vec![];
    if state.phase == CallPhase::Speaking {
        let weak = call.downgrade();
        controls.push(
            IconButton::new(
                "call-skip",
                IconName::SkipForward,
                l10n.desktop_stop_speaking(),
            )
            .size(30., 15.)
            .round()
            .on_click(Rc::new(move |_, _, cx| {
                let _ = weak.update(cx, |c, cx| c.skip(cx));
            }))
            .into_any_element(),
        );
    }
    {
        let paused = state.phase == CallPhase::Paused;
        let weak = call.downgrade();
        controls.push(
            IconButton::new(
                "call-pause",
                if paused {
                    IconName::Play
                } else {
                    IconName::Pause
                },
                if paused {
                    l10n.voice_call_resume()
                } else {
                    l10n.voice_call_pause()
                },
            )
            .size(30., 15.)
            .round()
            .disabled(!(state.can_pause || (paused && state.can_resume)))
            .on_click(Rc::new(move |_, _, cx| {
                let _ = weak.update(cx, |c, cx| c.toggle_pause(cx));
            }))
            .into_any_element(),
        );
    }
    {
        let weak = call.downgrade();
        let button = IconButton::new(
            "call-mute",
            if state.muted {
                IconName::MicOff
            } else {
                IconName::Mic
            },
            if state.muted {
                l10n.unmute()
            } else {
                l10n.mute()
            },
        )
        .size(30., 15.)
        .round()
        .active(state.muted)
        .disabled(state.phase == CallPhase::Starting)
        .on_click(Rc::new(move |_, _, cx| {
            if !hold::took_click(cx) {
                let _ = weak.update(cx, |c, cx| c.toggle_mute(cx));
            }
        }));
        controls.push(if state.hold_to_talk {
            let call = call.clone();
            hold::holdable(button, move |by, window, cx| {
                hold::press_call(&call, by, window, cx);
            })
        } else {
            button.into_any_element()
        });
    }
    {
        let weak = call.downgrade();
        controls.push(
            IconButton::new(
                "call-minimize",
                IconName::Minimize2,
                l10n.voice_call_minimize(),
            )
            .size(30., 15.)
            .round()
            .on_click(Rc::new(move |_, _, cx| {
                let _ = weak.update(cx, |c, cx| c.toggle_collapsed(cx));
            }))
            .into_any_element(),
        );
    }
    controls.push(end_button("call-end", call, cx));

    let realtime = state.mode == Some(CallMode::Realtime);
    let words = caption(&state).map(|(text, reply)| {
        div()
            .id("call-words")
            .debug_selector(|| "call-words".into())
            .role(Role::Status)
            .aria_label(SharedString::from(text.clone()))
            .text_size(px(m.body))
            .line_height(px(m.body * 1.4))
            .text_color(if reply { r.text } else { r.text_subtle })
            // Its last two lines: they follow what is being said.
            .max_h(px(m.body * 1.4 * 2.))
            .overflow_hidden()
            .flex()
            .flex_col()
            .justify_end()
            .child(
                div()
                    .debug_selector(|| "call-words-all".into())
                    .flex_none()
                    .w_full()
                    .child(SharedString::from(text)),
            )
    });
    // Read when the pointer or the keyboard comes to it, not announced: the
    // call's microphone could take VoiceOver for the user.
    let sentence: Option<fn(&L10n, &str) -> String> = if is_over(&state) {
        None
    } else if state.model_missed_words {
        Some(|l10n, model| l10n.voice_call_model_missed_words(model))
    } else if state.answered_by_voice {
        Some(|l10n, model| l10n.voice_call_answered_by_voice(model))
    } else {
        None
    };
    let model_line = state
        .model_name
        .as_deref()
        .zip(sentence)
        .map(|(model, sentence)| {
            let text = sentence(&l10n, model);
            const NAME: &str = "\u{1}";
            let around = sentence(&l10n, NAME);
            let (before, after) = around.split_once(NAME).unwrap_or((&around, ""));
            let (before, after) = (before.to_string(), after.to_string());
            div()
                .id("call-model-line")
                .debug_selector(|| "call-model-line".into())
                .role(Role::Label)
                .aria_label(SharedString::from(text.clone()))
                .text_size(px(m.small))
                .line_height(px(m.small * 1.4))
                .text_color(r.text_subtle)
                .child(named_sentence(
                    before,
                    model.to_string(),
                    after,
                    m.small * 1.4,
                ))
        });
    let note = takes_turns(state.standard_reason).then(|| {
        div()
            .text_size(px(m.small))
            .text_color(r.text_subtle)
            .child(SharedString::from(l10n.desktop_call_realtime_unavailable()))
    });
    let mode = realtime.then(|| {
        div()
            .px(px(7.))
            .py(px(1.))
            .rounded_full()
            .border_1()
            .border_color(r.border)
            .text_size(px(m.small))
            .text_color(r.text_subtle)
            .child(SharedString::from(l10n.voice_call_mode_realtime()))
    });

    div()
        .id("call-strip")
        .debug_selector(|| "call-strip".into())
        .role(Role::Group)
        .aria_label(SharedString::from(l10n.voice_call_title()))
        .w_full()
        .flex()
        .flex_col()
        .gap(px(8.))
        .px(px(12.))
        .py(px(10.))
        .rounded(px(frame.radius))
        .border_1()
        .border_color(frame.border)
        .bg(frame.fill)
        .shadow(frame.shadow)
        .child(
            div()
                .flex()
                .items_center()
                .gap(px(10.))
                .child(mark(store, 32., cx))
                .child(
                    div()
                        .id("call-status")
                        .debug_selector(|| "call-status".into())
                        .role(Role::Status)
                        .aria_label(SharedString::from(status))
                        .flex_1()
                        .min_w_0()
                        .flex()
                        .items_center()
                        .gap(px(8.))
                        .child(line)
                        .children(mode),
                )
                .child(div().flex().items_center().gap(px(4.)).children(controls)),
        )
        .map(|strip| {
            if realtime {
                // Room for two lines of words and two of who answered, so
                // that nothing moves as they come and go.
                strip.child(
                    div()
                        .pl(px(42.))
                        .h(px(m.body * 1.4 * 2. + 4. + m.small * 1.4 * LINES as f32))
                        .flex()
                        .items_start()
                        .gap(px(8.))
                        .child(
                            div()
                                .flex_1()
                                .min_w_0()
                                .flex()
                                .flex_col()
                                .gap(px(4.))
                                .children(words)
                                .children(model_line),
                        )
                        .children(stop_work),
                )
            } else {
                strip.children(words.map(|w| div().pl(px(42.)).child(w)))
            }
        })
        .children(note.map(|n| div().pl(px(42.)).child(n)))
        .into_any_element()
}

/// A call that failed: why, with what to do, and Dismiss.
fn failed(call: &Entity<CallStore>, cx: &App) -> AnyElement {
    let l10n = cx.l10n().clone();
    let t = cx.conduit().clone();
    let r = t.roles;
    let m = t.metrics;
    let frame = conduit_components::views::composer::composer_frame(&t);
    let store = call.read(cx);
    let text = error_text(store, &l10n);
    let mut actions: Vec<AnyElement> = vec![];
    let microphone = store.failure == Some(CallListenFailure::MicrophoneDenied)
        || store.state().error_kind == Some(CallErrorKind::MicrophoneDenied);
    // The OS's microphone settings, where it has a page to open (not Linux).
    let microphone_settings = microphone
        .then(|| crate::stores::dictation::Notice::MicrophoneDenied.settings_url())
        .flatten();
    if let Some(url) = microphone_settings {
        actions.push(
            Button::new(
                "call-system-settings",
                crate::stores::dictation::open_settings_label(&l10n),
            )
            .on_click(Rc::new(move |_, _, cx| cx.open_url(url)))
            .into_any_element(),
        );
    } else if microphone || store.failure.is_some() {
        actions.push(
            Button::new("call-audio-settings", l10n.desktop_audio_settings_button())
                .on_click(Rc::new(|_, _, cx| {
                    crate::open_settings(Some(crate::views::settings::Tab::Audio), cx)
                }))
                .into_any_element(),
        );
    }
    {
        let weak = call.downgrade();
        actions.push(
            Button::new("call-dismiss", l10n.desktop_release_dismiss())
                .on_click(Rc::new(move |_, _, cx| {
                    let _ = weak.update(cx, |c, cx| c.end(cx));
                }))
                .into_any_element(),
        );
    }
    div()
        .id("call-failed")
        .role(Role::Alert)
        .aria_label(SharedString::from(text.clone()))
        .child(live_text(
            "live",
            Some(SharedString::from(text.clone())),
            Priority::High,
        ))
        .w_full()
        .flex()
        .items_center()
        .gap(px(10.))
        .px(px(12.))
        .py(px(10.))
        .rounded(px(frame.radius))
        .border_1()
        .border_color(frame.border)
        .bg(frame.fill)
        .child(icon(IconName::CircleAlert, 16., r.danger))
        .child(
            div()
                .flex_1()
                .min_w_0()
                .text_size(px(m.body))
                .text_color(r.text)
                .child(SharedString::from(text)),
        )
        .child(div().flex().items_center().gap(px(6.)).children(actions))
        .into_any_element()
}

/// The capsule above the composer: the call minimised, or on in another
/// chat (`elsewhere`).
pub fn capsule(call: &Entity<CallStore>, elsewhere: bool, cx: &App) -> AnyElement {
    let l10n = cx.l10n().clone();
    let t = cx.conduit().clone();
    let r = t.roles;
    let m = t.metrics;
    let store = call.read(cx);
    let line = if elsewhere {
        l10n.desktop_call_status_time(
            &l10n.desktop_call_elsewhere(),
            &clock(elapsed(store.state().started_at_ms)),
        )
    } else {
        status_line(store, &l10n)
    };
    let show: AnyElement = if elsewhere {
        Button::new("call-show", l10n.desktop_show_call())
            .on_click(Rc::new(|_, window, cx| {
                window.dispatch_action(Box::new(crate::actions::ShowCall), cx);
            }))
            .into_any_element()
    } else {
        let weak = call.downgrade();
        IconButton::new("call-expand", IconName::Maximize2, l10n.voice_call_expand())
            .size(26., 13.)
            .round()
            .on_click(Rc::new(move |_, _, cx| {
                let _ = weak.update(cx, |c, cx| c.toggle_collapsed(cx));
            }))
            .into_any_element()
    };
    div()
        .id("call-capsule")
        .role(Role::Group)
        .aria_label(SharedString::from(l10n.voice_call_title()))
        .flex()
        .items_center()
        .gap(px(8.))
        .pl(px(4.))
        .pr(px(4.))
        .py(px(3.))
        .rounded_full()
        .border_1()
        .border_color(r.border)
        .bg(conduit_components::views::kit::raised_fill(&t))
        .child(mark(store, 24., cx))
        .child(
            div()
                .id("call-capsule-status")
                .role(Role::Status)
                .aria_label(SharedString::from(line.clone()))
                .text_size(px(m.small))
                .text_color(r.text)
                .child(SharedString::from(line)),
        )
        .child(show)
        .child(end_button("call-capsule-end", call, cx))
        .into_any_element()
}

/// The composer's call button, where Send is while there is nothing to
/// send, as on the phone.
/// What a button does when pressed.
pub type Press = Rc<dyn Fn(&mut gpui_kit::Window, &mut App)>;

pub fn call_button(enabled: bool, on_click: Press, cx: &App) -> AnyElement {
    let l10n = cx.l10n().clone();
    // R1's send disc in its voice state: with nothing typed, the disc
    // starts a call (dimmed until one can be made), as the phone's did.
    conduit_components::views::primitives::SendDisc::new(
        "start-call",
        conduit_components::views::primitives::DiscState::Voice,
        l10n.desktop_start_voice_call(),
    )
    .shortcut(conduit_components::views::focus::hints(cx).voice_call)
    .disabled(!enabled)
    .on_click(Rc::new(move |_, window, cx| on_click(window, cx)))
    .into_any_element()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_call_counts_from_its_start() {
        assert_eq!(elapsed(None), Duration::ZERO);
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_millis() as i64;
        let ran = elapsed(Some(now - 42_000));
        assert!(ran >= Duration::from_secs(42) && ran < Duration::from_secs(44));
    }

    #[test]
    fn the_voices_own_answer_stays_once_it_was_said() {
        let said = CallState {
            phase: CallPhase::Listening,
            transcript: "Create a note".into(),
            reply: "I've created the note.".into(),
            ..Default::default()
        };
        assert_eq!(caption(&said), Some(("Create a note".into(), false)));
        // In a Realtime call the voice's words show whenever there are some:
        // after an answer of its own, and while the microphone is muted.
        for phase in [CallPhase::Listening, CallPhase::Muted] {
            let realtime = CallState {
                phase,
                mode: Some(CallMode::Realtime),
                ..said.clone()
            };
            assert_eq!(
                caption(&realtime),
                Some(("I've created the note.".into(), true))
            );
        }
        for phase in [CallPhase::Ending, CallPhase::Ended] {
            let over = CallState {
                phase,
                mode: Some(CallMode::Realtime),
                ..said.clone()
            };
            assert_eq!(caption(&over), None);
        }
        let heard = CallState {
            mode: Some(CallMode::Realtime),
            reply: String::new(),
            ..said
        };
        assert_eq!(caption(&heard), Some(("Create a note".into(), false)));
    }

    struct Strip(Entity<CallStore>);

    impl gpui_kit::Render for Strip {
        fn render(
            &mut self,
            _: &mut gpui_kit::Window,
            cx: &mut gpui_kit::Context<Self>,
        ) -> impl IntoElement {
            // At its own height: a window stretches what it holds.
            div().flex().flex_col().child(strip(&self.0, cx))
        }
    }

    /// Laid out, not only there: with room to paint in, one under the other,
    /// and nothing moves as they come and go.
    #[gpui_kit::test]
    fn the_voices_own_answer_has_room_and_moves_nothing(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        let call = stores.call.clone();
        let (_, vcx) = vcx.add_window_view(|_, _| Strip(call));
        let width = px(640.);
        let mut show = |width, state: serde_json::Value| {
            vcx.simulate_resize(gpui_kit::size(width, px(320.)));
            daemon.returns::<conduit_protocol::methods::CallsGet>(
                serde_json::from_value(state).unwrap(),
            );
            stores.call.update(vcx, |c, cx| c.refresh(cx));
            vcx.run_until_parked();
            vcx.update(|window, cx| window.draw(cx).clear(cx));
            [
                "call-strip",
                "call-words",
                "call-model-line",
                "call-words-all",
                "named-sentence",
                "call-stop-work",
            ]
            .map(|s| vcx.debug_bounds(s))
        };
        let quiet = show(
            width,
            serde_json::json!({
                "phase": "listening", "call": 1, "mode": "realtime", "chatId": "c1"
            }),
        );
        assert!(quiet[1].is_none() && quiet[2].is_none());
        let own = show(
            width,
            serde_json::json!({
                "phase": "listening", "call": 1, "mode": "realtime", "chatId": "c1",
                "modelName": "Kestrel 8B", "transcript": "Create a note",
                "reply": "I've created the note about the shelf. ".repeat(8),
                "answeredByVoice": true
            }),
        );
        assert!(own[5].is_none(), "nothing works to be stopped");
        let [strip, words, line, all] = [0, 1, 2, 3].map(|i| own[i].expect("not drawn"));
        assert!(strip.size.height < px(200.), "stretched");
        assert_eq!(Some(strip), quiet[0], "the strip moved");
        for shown in [words, line] {
            assert!(shown.size.width > width / 2., "{:?} wide", shown.size.width);
            assert!(shown.size.height > px(0.));
        }
        assert!(words.bottom() <= line.top() && line.bottom() <= strip.bottom());
        // Of a long reply its end is seen.
        assert!(all.size.height > words.size.height, "not a long reply");
        assert_eq!(all.bottom(), words.bottom());

        // While the model works: Stop Work, and that it did not get the words.
        let missed = show(
            width,
            serde_json::json!({
                "phase": "sending", "call": 1, "mode": "realtime", "chatId": "c1",
                "modelName": "Kestrel 8B", "transcript": "No, stop",
                "modelMissedWords": true, "canStopWork": true, "workRequest": 3
            }),
        );
        assert_eq!(missed[0], quiet[0], "the strip moved");
        let [line, stop] = [2, 5].map(|i| missed[i].expect("not drawn"));
        assert!(stop.right() < strip.right() && stop.bottom() <= strip.bottom());
        assert!(line.right() <= stop.left(), "the line runs into the button");

        // Both go as the call ends, whatever is still told of it.
        let over = show(
            width,
            serde_json::json!({
                "phase": "ending", "call": 1, "mode": "realtime", "chatId": "c1",
                "modelName": "Kestrel 8B", "reply": "Done.", "answeredByVoice": true,
                "modelMissedWords": true, "canStopWork": true, "workRequest": 3
            }),
        );
        assert!(over[1].is_none() && over[2].is_none() && over[5].is_none());
        assert_eq!(over[0], quiet[0], "the strip moved");

        // Beside the side pane, a long name: the sentence takes both its lines
        // and no more, and the strip is as high as in a wide window.
        let long = show(
            px(356.),
            serde_json::json!({
                "phase": "listening", "call": 1, "mode": "realtime", "chatId": "c1",
                "modelName": "Kestrel 8B Instruct Preview ".repeat(8),
                "reply": "Done.", "modelMissedWords": true, "canStopWork": true, "workRequest": 3
            }),
        );
        let [narrow, line, sentence, stop] = [0, 2, 4, 5].map(|i| long[i].expect("not drawn"));
        assert!(line.right() <= stop.left() && stop.right() <= narrow.right());
        assert_eq!(narrow.size.height, strip.size.height, "the strip moved");
        // Each line is snapped to whole pixels.
        assert!((sentence.size.height - line.size.height).abs() < px(1.));
        assert!(sentence.right() <= narrow.right() && line.bottom() <= narrow.bottom());
    }

    /// An answer that waits in the chat is said in place of Thinking, also in the small
    /// form, and pressing it opens the chat.
    #[gpui_kit::test]
    fn an_answer_that_waits_is_said_and_opens_the_chat(cx: &mut gpui_kit::TestAppContext) {
        let (daemon, stores, vcx) = crate::views::sheet::bench::bench(cx);
        let call = stores.call.clone();
        let (_, vcx) = vcx.add_window_view(|_, _| Strip(call.clone()));
        vcx.simulate_resize(gpui_kit::size(px(640.), px(320.)));
        let mut show = |waits: bool| {
            daemon.returns::<conduit_protocol::methods::CallsGet>(
                serde_json::from_value(serde_json::json!({
                    "phase": "sending", "call": 1, "mode": "standard", "chatId": "c1",
                    "waitsInChat": waits
                }))
                .unwrap(),
            );
            stores.call.update(vcx, |c, cx| c.refresh(cx));
            vcx.run_until_parked();
            vcx.update(|window, cx| {
                window.draw(cx).clear(cx);
                status_line(stores.call.read(cx), cx.l10n())
            })
        };
        let thinking = show(false);
        let waiting = show(true);
        assert!(waiting.starts_with("Waiting for your answer"), "{waiting}");
        assert!(!thinking.contains("Waiting"), "{thinking}");
        let status = vcx.debug_bounds("call-status").expect("not drawn");
        vcx.simulate_click(
            gpui_kit::point(status.left() + px(20.), status.center().y),
            gpui_kit::Modifiers::none(),
        );
        assert!(stores.call.read_with(vcx, |c, _| c.collapsed));
    }

    #[test]
    fn only_a_realtime_call_that_could_not_be_says_it_takes_turns() {
        assert!(!takes_turns(None));
        assert!(!takes_turns(Some(CallStandardReason::StandardChosen)));
        assert!(takes_turns(Some(CallStandardReason::ServerRealtimeOff)));
        assert!(takes_turns(Some(CallStandardReason::NoAudio)));
    }
}
