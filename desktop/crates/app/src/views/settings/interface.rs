//! The Open WebUI account's Interface settings in Settings
//! (`settings.setInterface`), in the panes they belong to: Chat
//! (auto-generation, scrolling, messages, attachments, default parameters),
//! Appearance (chat bubbles, widescreen, your name, text direction) and
//! Voice (auto-playback, auto-send). Shown only while an Open WebUI account
//! is signed in: they are kept in its settings on the server.
//!
//! Each switch shows at once what it asked for and the daemon's answer
//! after ([`InterfaceStore::set`]).

use conduit_components::assets::IconName;
use conduit_components::views::kit::settings_row;
use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::{Button, Segment, Segmented, Switch, bare_input, field_frame};
use conduit_components::views::settings::settings_section;
use conduit_protocol::{ChatTextDirectionDto, InterfaceSettingsDto, InterfaceSettingsPatch};
use gpui_kit::component::input::{InputEvent, InputState};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, Context, Entity, SharedString, Window, div, px};

use crate::l10n::L10n;
use crate::stores::interface::InterfaceStore;

/// What Default Parameters… does (opens the sheet on the window it is in).
pub type OpenDefaults = Rc<dyn Fn(&mut Window, &mut App)>;

/// A switch row that writes `patch(!on)`.
fn switch(
    store: &Entity<InterfaceStore>,
    id: &'static str,
    title: String,
    subtitle: String,
    on: bool,
    patch: fn(bool) -> InterfaceSettingsPatch,
    cx: &App,
) -> AnyElement {
    let store = store.clone();
    let control = Switch::new(id, title.clone(), on).on_click(Rc::new(move |_, _, cx| {
        store.update(cx, |s, cx| s.set(patch(!on), cx));
    }));
    settings_row(
        interface_icon(id),
        title,
        Some(subtitle.into()),
        control,
        cx,
    )
    .into_any_element()
}

/// "That setting couldn't be saved." while the last change was refused.
fn save_error(store: &Entity<InterfaceStore>, l10n: &L10n, cx: &App) -> Option<AnyElement> {
    store.read(cx).error.as_ref().map(|_| {
        crate::views::forms::form_error(
            "interface-save-error",
            l10n.desktop_model_control_not_saved(),
            cx,
        )
        .into_any_element()
    })
}

/// The settings when an Open WebUI account's apply, else none.
fn available(store: &Entity<InterfaceStore>, cx: &App) -> Option<InterfaceSettingsDto> {
    Some(store.read(cx).settings().clone()).filter(|s| s.available)
}

/// [`available`] once the account's server has said in this run what acts by
/// itself: until then that is off, whatever the account has, and has no switch.
fn acting(store: &Entity<InterfaceStore>, cx: &App) -> Option<InterfaceSettingsDto> {
    available(store, cx).filter(|s| !s.kept_only)
}

/// The Image Compression size fields: what they hold is saved on Return
/// and when focus leaves them, an empty side being no limit. A side typed
/// in and not saved yet keeps its text when the settings are read again;
/// one that is not a size says so and saves nothing.
pub struct SizeFields {
    pub width: Entity<InputState>,
    pub height: Entity<InputState>,
    state: Rc<std::cell::RefCell<SizeState>>,
}

#[derive(Default)]
struct SizeState {
    /// Each side as last filled in from the settings.
    shown: [Option<Option<i64>>; 2],
    /// Each side typed in since, not saved yet.
    edited: [bool; 2],
    /// Each side holds what is not a size.
    invalid: [bool; 2],
}

impl SizeFields {
    pub fn new<V: 'static>(
        store: Entity<InterfaceStore>,
        l10n: &L10n,
        window: &mut Window,
        cx: &mut Context<V>,
    ) -> Self {
        let any = l10n.desktop_image_size_any();
        let width = crate::views::forms::input(any.clone(), false, window, cx);
        let height = crate::views::forms::input(any, false, window, cx);
        let state: Rc<std::cell::RefCell<SizeState>> = Rc::default();
        for (side, input) in [&width, &height].into_iter().enumerate() {
            let (store, w, h, state) =
                (store.clone(), width.clone(), height.clone(), state.clone());
            cx.subscribe_in(input, window, move |_, _, e: &InputEvent, _, cx| match e {
                InputEvent::Change => {
                    let mut st = state.borrow_mut();
                    st.edited[side] = true;
                    st.invalid[side] = false;
                    cx.notify();
                }
                InputEvent::PressEnter { .. } | InputEvent::Blur => {
                    save_size(&store, &w, &h, &state, cx);
                    cx.notify();
                }
                _ => {}
            })
            .detach();
        }
        Self {
            width,
            height,
            state,
        }
    }

    /// Fills each side from `s` when its saved value changed, unless it was
    /// typed in and not saved yet.
    pub fn sync(&mut self, s: &InterfaceSettingsDto, window: &mut Window, cx: &mut App) {
        let sides = [s.image_compression_width, s.image_compression_height];
        for (i, input) in [&self.width, &self.height].into_iter().enumerate() {
            let mut st = self.state.borrow_mut();
            if st.shown[i] == Some(sides[i]) {
                continue;
            }
            st.shown[i] = Some(sides[i]);
            if st.edited[i] {
                continue;
            }
            drop(st);
            let text = sides[i].map(|v| v.to_string()).unwrap_or_default();
            input.update(cx, |f, cx| f.set_value(text, window, cx));
        }
    }

    /// Whether `side` (0 width, 1 height) holds what is not a size.
    pub fn invalid(&self, side: usize) -> bool {
        self.state.borrow().invalid[side]
    }
}

/// A side as typed: `Ok(None)` when empty (no limit), `Ok(Some(px))` for a
/// whole number of pixels from 1 to 16384, `Err` for anything else.
fn parse_side(text: &str) -> Result<Option<i64>, ()> {
    let t = text.trim();
    if t.is_empty() {
        return Ok(None);
    }
    t.parse::<i64>()
        .ok()
        .filter(|v| (1..=16384).contains(v))
        .map(Some)
        .ok_or(())
}

fn save_size(
    store: &Entity<InterfaceStore>,
    width: &Entity<InputState>,
    height: &Entity<InputState>,
    state: &Rc<std::cell::RefCell<SizeState>>,
    cx: &mut App,
) {
    let w = parse_side(&width.read(cx).value());
    let h = parse_side(&height.read(cx).value());
    {
        let mut st = state.borrow_mut();
        st.invalid = [w.is_err(), h.is_err()];
    }
    let (Ok(w), Ok(h)) = (w, h) else {
        return;
    };
    state.borrow_mut().edited = [false, false];
    let now = store.read(cx).settings();
    if (now.image_compression_width, now.image_compression_height) == (w, h) {
        return;
    }
    store.update(cx, |s, cx| {
        s.set(
            InterfaceSettingsPatch {
                set_image_compression_size: true,
                image_compression_width: w,
                image_compression_height: h,
                ..Default::default()
            },
            cx,
        )
    });
}

/// A size field with its label and unit, as one row.
fn size_row(
    id: &'static str,
    label: String,
    state: &Entity<InputState>,
    invalid: bool,
    l10n: &L10n,
    window: &Window,
    cx: &App,
) -> AnyElement {
    let t = cx.conduit();
    let _ = window;
    let field = div()
        .id(id)
        .w(px(110.))
        .flex()
        .items_center()
        .gap(px(6.))
        .child(
            field_frame(false, t.metrics.control_height, cx).child(bare_input(
                state,
                label.clone(),
                t.metrics.control,
            )),
        )
        .child(
            div()
                .text_size(px(t.metrics.control))
                .text_color(t.roles.text_subtle)
                .child(SharedString::from(l10n.desktop_image_size_pixels())),
        );
    // What is typed is not saved until it is a size.
    let error = invalid.then(|| SharedString::from(l10n.chat_setting_error_range("1", "16384")));
    settings_row(Some(IconName::Image), label, error, field, cx).into_any_element()
}

/// Detect Artifacts Automatically (the side pane opens by itself when an
/// answer being written completes an HTML or SVG block), as Open WebUI's
/// own switch: with an Open WebUI account it shows and writes the account's
/// `detectArtifacts` (one writer, [`InterfaceStore::set`]), and the copy
/// this Mac keeps for the chats no account holds (Direct, Hermes,
/// LibreChat) follows it; without one, only this Mac's.
pub fn detect_artifacts_section(
    store: &Entity<InterfaceStore>,
    settings: &Entity<crate::stores::settings::SettingsStore>,
    l10n: &L10n,
    cx: &App,
) -> AnyElement {
    let account = available(store, cx);
    let on = match &account {
        Some(s) => s.detect_artifacts,
        None => settings.read(cx).prefs.desktop.detect_artifacts,
    };
    let (store, settings) = (store.clone(), settings.clone());
    let writes_account = account.is_some();
    let title = l10n.desktop_detect_artifacts();
    let control =
        Switch::new("detect-artifacts", title.clone(), on).on_click(Rc::new(move |_, _, cx| {
            set_detect_artifacts(&store, &settings, writes_account, !on, cx)
        }));
    settings_section(
        SharedString::default(),
        None,
        vec![
            settings_row(
                Some(IconName::PanelRight),
                title,
                Some(l10n.desktop_detect_artifacts_description().into()),
                control,
                cx,
            )
            .into_any_element(),
        ],
        cx,
    )
    .into_any_element()
}

/// Detect Artifacts Automatically turned to `on`: the account's switch
/// when `writes_account`, and this Mac's copy only once the account has
/// taken it (a refusal leaves both as they were); without an account, this
/// Mac's copy alone.
fn set_detect_artifacts(
    store: &Entity<InterfaceStore>,
    settings: &Entity<crate::stores::settings::SettingsStore>,
    writes_account: bool,
    on: bool,
    cx: &mut App,
) {
    let mirror = settings.clone();
    let follow = move |cx: &mut App| {
        mirror.update(cx, |s, cx| s.set_desktop(|d| d.detect_artifacts = on, cx));
    };
    if !writes_account {
        follow(cx);
        return;
    }
    store.update(cx, |s, cx| {
        s.set_then(
            InterfaceSettingsPatch {
                detect_artifacts: Some(on),
                ..Default::default()
            },
            move |taken, cx| {
                if taken {
                    follow(cx);
                }
            },
            cx,
        )
    });
}

/// Settings › Chat: Auto-Generation, Scrolling, Messages, Attachments and
/// Default Parameters.
pub fn chat_sections(
    store: &Entity<InterfaceStore>,
    sizes: &SizeFields,
    on_default_parameters: OpenDefaults,
    l10n: &L10n,
    window: &Window,
    cx: &App,
) -> Vec<AnyElement> {
    let Some(s) = available(store, cx) else {
        return vec![];
    };
    let generation = settings_section(
        l10n.desktop_auto_generation_section(),
        Some(l10n.desktop_interface_footer().into()),
        vec![
            switch(
                store,
                "title-auto-generation",
                l10n.desktop_title_auto_generation(),
                l10n.desktop_title_auto_generation_description(),
                s.title_auto_generate,
                |v| InterfaceSettingsPatch {
                    title_auto_generate: Some(v),
                    ..Default::default()
                },
                cx,
            ),
            switch(
                store,
                "follow-up-auto-generation",
                l10n.desktop_follow_up_auto_generation(),
                l10n.desktop_follow_up_auto_generation_description(),
                s.auto_follow_ups,
                |v| InterfaceSettingsPatch {
                    auto_follow_ups: Some(v),
                    ..Default::default()
                },
                cx,
            ),
            switch(
                store,
                "tags-auto-generation",
                l10n.desktop_tags_auto_generation(),
                l10n.desktop_tags_auto_generation_description(),
                s.auto_tags,
                |v| InterfaceSettingsPatch {
                    auto_tags: Some(v),
                    ..Default::default()
                },
                cx,
            ),
        ],
        cx,
    );
    let scrolling = settings_section(
        l10n.desktop_scrolling_section(),
        None,
        vec![
            switch(
                store,
                "response-auto-scroll",
                l10n.desktop_response_auto_scroll(),
                l10n.desktop_response_auto_scroll_description(),
                s.scroll_on_response_generation,
                |v| InterfaceSettingsPatch {
                    scroll_on_response_generation: Some(v),
                    ..Default::default()
                },
                cx,
            ),
            switch(
                store,
                "scroll-on-version-change",
                l10n.desktop_scroll_on_version_change(),
                l10n.desktop_scroll_on_version_change_description(),
                s.scroll_on_branch_change,
                |v| InterfaceSettingsPatch {
                    scroll_on_branch_change: Some(v),
                    ..Default::default()
                },
                cx,
            ),
        ],
        cx,
    );
    let auto_copy = acting(store, cx).map(|s| {
        switch(
            store,
            "auto-copy-response",
            l10n.desktop_auto_copy_response(),
            l10n.desktop_auto_copy_response_description(),
            s.response_auto_copy,
            |v| InterfaceSettingsPatch {
                response_auto_copy: Some(v),
                ..Default::default()
            },
            cx,
        )
    });
    let messages = settings_section(
        l10n.desktop_messages_section(),
        None,
        [
            switch(
                store,
                "markdown-in-your-messages",
                l10n.desktop_render_markdown_in_your_messages(),
                l10n.desktop_render_markdown_in_your_messages_description(),
                s.render_markdown_in_user_messages,
                |v| InterfaceSettingsPatch {
                    render_markdown_in_user_messages: Some(v),
                    ..Default::default()
                },
                cx,
            ),
            switch(
                store,
                "collapse-code-blocks",
                l10n.desktop_always_collapse_code_blocks(),
                l10n.desktop_always_collapse_code_blocks_description(),
                s.collapse_code_blocks,
                |v| InterfaceSettingsPatch {
                    collapse_code_blocks: Some(v),
                    ..Default::default()
                },
                cx,
            ),
            switch(
                store,
                "expand-details",
                l10n.desktop_always_expand_details(),
                l10n.desktop_always_expand_details_description(),
                s.expand_details,
                |v| InterfaceSettingsPatch {
                    expand_details: Some(v),
                    ..Default::default()
                },
                cx,
            ),
        ]
        .into_iter()
        .chain(auto_copy)
        .collect(),
        cx,
    );
    let mut attachment_rows = vec![
        switch(
            store,
            "paste-large-text-as-file",
            l10n.desktop_paste_large_text_as_file(),
            l10n.desktop_paste_large_text_as_file_description(s.pasted_text_character_limit),
            s.large_text_as_file,
            |v| InterfaceSettingsPatch {
                large_text_as_file: Some(v),
                ..Default::default()
            },
            cx,
        ),
        switch(
            store,
            "image-compression",
            l10n.desktop_image_compression(),
            l10n.desktop_image_compression_description(),
            s.image_compression,
            |v| InterfaceSettingsPatch {
                image_compression: Some(v),
                ..Default::default()
            },
            cx,
        ),
    ];
    if s.image_compression {
        attachment_rows.extend([
            size_row(
                "image-max-width",
                l10n.desktop_image_max_width(),
                &sizes.width,
                sizes.invalid(0),
                l10n,
                window,
                cx,
            ),
            size_row(
                "image-max-height",
                l10n.desktop_image_max_height(),
                &sizes.height,
                sizes.invalid(1),
                l10n,
                window,
                cx,
            ),
            switch(
                store,
                "compress-images-in-channels",
                l10n.desktop_compress_images_in_channels(),
                l10n.desktop_compress_images_in_channels_description(),
                s.image_compression_in_channels,
                |v| InterfaceSettingsPatch {
                    image_compression_in_channels: Some(v),
                    ..Default::default()
                },
                cx,
            ),
        ]);
    }
    let attachments = settings_section(
        l10n.desktop_attachments_section(),
        None,
        attachment_rows,
        cx,
    );
    let edit = Button::new("default-parameters-edit", l10n.desktop_edit_ellipsis()).on_click(
        Rc::new(move |_, window, cx| on_default_parameters(window, cx)),
    );
    let defaults = settings_section(
        SharedString::default(),
        None,
        vec![
            settings_row(
                Some(IconName::SlidersHorizontal),
                l10n.desktop_default_parameters(),
                Some(l10n.desktop_default_parameters_description().into()),
                edit,
                cx,
            )
            .into_any_element(),
        ],
        cx,
    );
    save_error(store, l10n, cx)
        .into_iter()
        .chain([
            generation.into_any_element(),
            scrolling.into_any_element(),
            messages.into_any_element(),
            attachments.into_any_element(),
            defaults.into_any_element(),
        ])
        .collect()
}

/// Settings › Appearance › Chat: bubbles, widescreen, your name and text
/// direction.
pub fn appearance_section(
    store: &Entity<InterfaceStore>,
    l10n: &L10n,
    cx: &App,
) -> Option<AnyElement> {
    let section = appearance_switches(store, l10n, cx)?;
    Some(with_save_error(store, section, l10n, cx))
}

fn appearance_switches(
    store: &Entity<InterfaceStore>,
    l10n: &L10n,
    cx: &App,
) -> Option<AnyElement> {
    let s = available(store, cx)?;
    let directions = [
        ChatTextDirectionDto::Auto,
        ChatTextDirectionDto::LeftToRight,
        ChatTextDirectionDto::RightToLeft,
    ];
    let direction = {
        let store = store.clone();
        Segmented::new(
            "text-direction",
            l10n.desktop_text_direction(),
            vec![
                Segment::new(l10n.desktop_text_direction_auto()),
                Segment::new(l10n.desktop_text_direction_ltr()),
                Segment::new(l10n.desktop_text_direction_rtl()),
            ],
            directions
                .iter()
                .position(|d| *d == s.chat_direction)
                .unwrap_or(0),
        )
        .on_select(Rc::new(move |i, _, cx| {
            store.update(cx, |s, cx| {
                s.set(
                    InterfaceSettingsPatch {
                        chat_direction: Some(directions[i]),
                        ..Default::default()
                    },
                    cx,
                )
            });
        }))
    };
    Some(
        settings_section(
            l10n.chat_settings(),
            Some(l10n.desktop_interface_footer().into()),
            vec![
                switch(
                    store,
                    "chat-bubbles",
                    l10n.desktop_chat_bubbles(),
                    l10n.desktop_chat_bubbles_description(),
                    s.chat_bubble,
                    |v| InterfaceSettingsPatch {
                        chat_bubble: Some(v),
                        ..Default::default()
                    },
                    cx,
                ),
                switch(
                    store,
                    "widescreen-mode",
                    l10n.desktop_widescreen_mode(),
                    l10n.desktop_widescreen_mode_description(),
                    s.widescreen_mode,
                    |v| InterfaceSettingsPatch {
                        widescreen_mode: Some(v),
                        ..Default::default()
                    },
                    cx,
                ),
                switch(
                    store,
                    "show-your-name",
                    l10n.desktop_show_your_name(),
                    l10n.desktop_show_your_name_description(),
                    s.show_username,
                    |v| InterfaceSettingsPatch {
                        show_username: Some(v),
                        ..Default::default()
                    },
                    cx,
                ),
                switch(
                    store,
                    "multi-model-tabs",
                    l10n.desktop_multi_model_tabs(),
                    l10n.desktop_multi_model_tabs_description(),
                    s.multi_model_tabs,
                    |v| InterfaceSettingsPatch {
                        multi_model_tabs: Some(v),
                        ..Default::default()
                    },
                    cx,
                ),
                settings_row(
                    Some(IconName::Pilcrow),
                    l10n.desktop_text_direction(),
                    None,
                    direction,
                    cx,
                )
                .into_any_element(),
            ],
            cx,
        )
        .into_any_element(),
    )
}

/// Settings › Voice: Auto-Playback Response and Auto-Send ([`acting`]).
pub fn voice_section(store: &Entity<InterfaceStore>, l10n: &L10n, cx: &App) -> Option<AnyElement> {
    let section = voice_switches(store, l10n, cx)?;
    Some(with_save_error(store, section, l10n, cx))
}

/// `section`, with the refused-change alert over it.
fn with_save_error(
    store: &Entity<InterfaceStore>,
    section: AnyElement,
    l10n: &L10n,
    cx: &App,
) -> AnyElement {
    match save_error(store, l10n, cx) {
        Some(error) => div()
            .flex()
            .flex_col()
            .gap(px(12.))
            .child(error)
            .child(section)
            .into_any_element(),
        None => section,
    }
}

fn voice_switches(store: &Entity<InterfaceStore>, l10n: &L10n, cx: &App) -> Option<AnyElement> {
    let s = acting(store, cx)?;
    Some(
        settings_section(
            l10n.voice(),
            Some(l10n.desktop_interface_footer().into()),
            vec![
                switch(
                    store,
                    "auto-playback-response",
                    l10n.desktop_auto_playback_response(),
                    l10n.desktop_auto_playback_response_description(),
                    s.response_auto_playback,
                    |v| InterfaceSettingsPatch {
                        response_auto_playback: Some(v),
                        ..Default::default()
                    },
                    cx,
                ),
                switch(
                    store,
                    "speech-auto-send",
                    l10n.voice_auto_send(),
                    l10n.desktop_speech_auto_send_description(),
                    s.speech_auto_send,
                    |v| InterfaceSettingsPatch {
                        speech_auto_send: Some(v),
                        ..Default::default()
                    },
                    cx,
                ),
            ],
            cx,
        )
        .into_any_element(),
    )
}

/// An Interface switch's glyph by its id (one per meaning; the options
/// under a parent switch take none of their own).
fn interface_icon(id: &str) -> Option<IconName> {
    Some(match id {
        "title-auto-generation" => IconName::Heading1,
        "follow-up-auto-generation" => IconName::CornerDownLeft,
        "tags-auto-generation" => IconName::Hash,
        "response-auto-scroll" => IconName::ArrowDown,
        "scroll-on-version-change" => IconName::GitBranch,
        "markdown-in-your-messages" => IconName::FileText,
        "collapse-code-blocks" => IconName::SquareCode,
        "expand-details" => IconName::ChevronDown,
        "auto-copy-response" => IconName::Copy,
        "paste-large-text-as-file" => IconName::Paperclip,
        "image-compression" => IconName::Image,
        "chat-bubbles" => IconName::MessageSquare,
        "widescreen-mode" => IconName::Maximize2,
        "show-your-name" => IconName::User,
        "multi-model-tabs" => IconName::Columns2,
        "auto-playback-response" => IconName::Play,
        "speech-auto-send" => IconName::Mic,
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::stores::rpc::fake::FakeDaemon;
    use conduit_protocol::methods;
    use gpui_kit::{Render, TestAppContext, VisualTestContext};

    /// With an account, this Mac's copy (what Direct, Hermes and LibreChat
    /// chats follow) changes only once the account took the change: a
    /// refused save leaves both as they were.
    #[gpui_kit::test]
    fn the_mac_copy_follows_only_what_the_account_took(cx: &mut TestAppContext) {
        let scratch = tempfile::tempdir().unwrap();
        let daemon = FakeDaemon::new();
        let store = cx.new(|_| InterfaceStore::new(daemon.rpc()));
        let settings = cx.new(|_| {
            crate::stores::settings::SettingsStore::load(
                scratch.path().join("prefs.json"),
                false,
                vec![],
            )
        });
        let mac = |cx: &mut TestAppContext| {
            settings.read_with(cx, |s, _| s.prefs.desktop.detect_artifacts)
        };
        daemon.on::<methods::SettingsSetInterface>(|_| {
            Err(conduit_daemon::protocol::error(
                conduit_daemon::protocol::codes::INVALID_PARAMS,
                "no",
            ))
        });
        cx.update(|cx| set_detect_artifacts(&store, &settings, true, false, cx));
        cx.run_until_parked();
        assert!(mac(cx), "the Mac copy took a change the account refused");

        daemon.returns::<methods::SettingsSetInterface>(conduit_protocol::InterfaceSettingsDto {
            available: true,
            detect_artifacts: false,
            ..Default::default()
        });
        cx.update(|cx| set_detect_artifacts(&store, &settings, true, false, cx));
        cx.run_until_parked();
        assert!(!mac(cx));
    }

    /// What acts by itself has no switch while only an earlier run's settings are
    /// known, which can't say how the account has it; the others have theirs.
    #[gpui_kit::test]
    fn what_acts_by_itself_waits_for_the_servers_word(cx: &mut TestAppContext) {
        cx.update(crate::views::test_globals);
        let daemon = FakeDaemon::new();
        let store = cx.new(|_| InterfaceStore::new(daemon.rpc()));
        for kept_only in [true, false] {
            daemon.returns::<methods::SettingsInterface>(InterfaceSettingsDto {
                available: true,
                kept_only,
                speech_auto_send: !kept_only,
                ..Default::default()
            });
            store.update(cx, |s, cx| s.refresh(cx));
            cx.run_until_parked();
            cx.update(|cx| {
                let l10n = L10n::new("en");
                assert!(available(&store, cx).is_some());
                assert_eq!(acting(&store, cx).is_none(), kept_only);
                assert_eq!(voice_section(&store, &l10n, cx).is_none(), kept_only);
            });
        }
    }

    #[test]
    fn a_side_is_a_size_no_limit_or_refused() {
        assert_eq!(parse_side(" 1280 "), Ok(Some(1280)));
        assert_eq!(parse_side(""), Ok(None));
        assert_eq!(parse_side("wide"), Err(()));
        assert_eq!(parse_side("0"), Err(()));
        assert_eq!(parse_side("99999"), Err(()));
    }

    struct Host {
        sizes: SizeFields,
    }

    impl Render for Host {
        fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
            div()
        }
    }

    fn typed(input: &Entity<InputState>, text: &str, end: InputEvent, cx: &mut VisualTestContext) {
        cx.update(|window, cx| {
            input.update(cx, |i, cx| {
                i.set_value(text.to_string(), window, cx);
                cx.emit(InputEvent::Change);
                cx.emit(end);
            })
        });
        cx.run_until_parked();
    }

    /// A side typed in keeps its text when the settings are read again,
    /// and what is not a size is said so and never clears a saved limit.
    #[gpui_kit::test]
    fn the_size_fields_keep_what_is_typed_and_refuse_what_is_not_a_size(cx: &mut TestAppContext) {
        cx.update(crate::views::test_globals);
        let daemon = FakeDaemon::new();
        let saved = |w: Option<i64>, h: Option<i64>| InterfaceSettingsDto {
            available: true,
            image_compression: true,
            image_compression_width: w,
            image_compression_height: h,
            ..Default::default()
        };
        daemon.returns::<methods::SettingsInterface>(saved(Some(1024), Some(768)));
        let store = cx.new(|_| InterfaceStore::new(daemon.rpc()));
        store.update(cx, |s, cx| s.refresh(cx));
        cx.run_until_parked();
        let l10n = crate::l10n::L10n::new("en");
        let (host, vcx) = cx.add_window_view(|window, cx| Host {
            sizes: SizeFields::new(store.clone(), &l10n, window, cx),
        });
        let sync = |s: InterfaceSettingsDto, vcx: &mut VisualTestContext| {
            vcx.update(|window, cx| host.update(cx, |h, cx| h.sizes.sync(&s, window, cx)));
        };
        let text = |side: usize, vcx: &mut VisualTestContext| {
            host.read_with(vcx, |h, cx| {
                let f = if side == 0 {
                    &h.sizes.width
                } else {
                    &h.sizes.height
                };
                f.read(cx).value().to_string()
            })
        };
        sync(saved(Some(1024), Some(768)), vcx);
        assert_eq!((text(0, vcx), text(1, vcx)), ("1024".into(), "768".into()));
        // Width typed in; the height changes elsewhere meanwhile.
        let width = host.read_with(vcx, |h, _| h.sizes.width.clone());
        vcx.update(|window, cx| {
            width.update(cx, |i, cx| {
                i.set_value("1200".to_string(), window, cx);
                cx.emit(InputEvent::Change);
            })
        });
        sync(saved(Some(1024), Some(600)), vcx);
        assert_eq!((text(0, vcx), text(1, vcx)), ("1200".into(), "600".into()));
        // Not a size: said so, nothing saved.
        typed(&width, "wide", InputEvent::Blur, vcx);
        assert!(host.read_with(vcx, |h, _| h.sizes.invalid(0)));
        assert!(daemon.calls::<methods::SettingsSetInterface>().is_empty());
        // A size: saved with the height as it now is.
        daemon.returns::<methods::SettingsSetInterface>(saved(Some(1300), Some(600)));
        store.update(vcx, |s, cx| s.refresh(cx));
        vcx.run_until_parked();
        typed(
            &width,
            "1300",
            InputEvent::PressEnter {
                secondary: false,
                shift: false,
            },
            vcx,
        );
        assert!(!host.read_with(vcx, |h, _| h.sizes.invalid(0)));
        let sent = daemon.calls::<methods::SettingsSetInterface>();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0]["imageCompressionWidth"], 1300);
    }
}
