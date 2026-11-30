//! The Open WebUI account's Interface settings in Settings
//! (`settings.setInterface`), in the panes they belong to: Chat
//! (auto-generation, scrolling, messages, attachments, default parameters),
//! Appearance (chat bubbles, widescreen, your name, text direction) and
//! Audio (auto-playback, auto-send). Shown only while an Open WebUI account
//! is signed in: they are kept in its settings on the server.
//!
//! Each switch shows at once what it asked for and the daemon's answer
//! after ([`InterfaceStore::set`]).

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::{
    Button, Segment, Segmented, Switch, bare_input, field_frame, setting_row,
};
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
    setting_row(title, Some(subtitle.into()), control, cx).into_any_element()
}

/// The settings when an Open WebUI account's apply, else none.
fn available(store: &Entity<InterfaceStore>, cx: &App) -> Option<InterfaceSettingsDto> {
    Some(store.read(cx).settings().clone()).filter(|s| s.available)
}

/// The Image Compression size fields: what they hold is saved on Return
/// and when focus leaves them, an empty side being no limit.
pub struct SizeFields {
    pub width: Entity<InputState>,
    pub height: Entity<InputState>,
    /// The size the fields were last filled from.
    shown: Option<(Option<i64>, Option<i64>)>,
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
        for input in [&width, &height] {
            let (store, w, h) = (store.clone(), width.clone(), height.clone());
            cx.subscribe_in(input, window, move |_, _, e: &InputEvent, _, cx| {
                if matches!(e, InputEvent::PressEnter { .. } | InputEvent::Blur) {
                    save_size(&store, &w, &h, cx);
                }
            })
            .detach();
        }
        Self {
            width,
            height,
            shown: None,
        }
    }

    /// Fills the fields from `s` when it changed since they were filled
    /// (not while they are being typed in).
    pub fn sync(&mut self, s: &InterfaceSettingsDto, window: &mut Window, cx: &mut App) {
        let size = (s.image_compression_width, s.image_compression_height);
        if self.shown == Some(size) {
            return;
        }
        self.shown = Some(size);
        for (input, side) in [(&self.width, size.0), (&self.height, size.1)] {
            let text = side.map(|v| v.to_string()).unwrap_or_default();
            input.update(cx, |i, cx| i.set_value(text, window, cx));
        }
    }
}

/// A side as typed: a whole number of pixels, or none (empty, or not a
/// size).
pub fn parse_side(text: &str) -> Option<i64> {
    text.trim()
        .parse::<i64>()
        .ok()
        .filter(|v| (1..=16384).contains(v))
}

fn save_size(
    store: &Entity<InterfaceStore>,
    width: &Entity<InputState>,
    height: &Entity<InputState>,
    cx: &mut App,
) {
    let w = parse_side(&width.read(cx).value());
    let h = parse_side(&height.read(cx).value());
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
    setting_row(label, None, field, cx).into_any_element()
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
    let messages = settings_section(
        l10n.desktop_messages_section(),
        None,
        vec![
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
            ),
        ],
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
                l10n,
                window,
                cx,
            ),
            size_row(
                "image-max-height",
                l10n.desktop_image_max_height(),
                &sizes.height,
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
            setting_row(
                l10n.desktop_default_parameters(),
                Some(l10n.desktop_default_parameters_description().into()),
                edit,
                cx,
            )
            .into_any_element(),
        ],
        cx,
    );
    vec![
        generation.into_any_element(),
        scrolling.into_any_element(),
        messages.into_any_element(),
        attachments.into_any_element(),
        defaults.into_any_element(),
    ]
}

/// Settings › Appearance › Chat: bubbles, widescreen, your name and text
/// direction.
pub fn appearance_section(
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
                setting_row(l10n.desktop_text_direction(), None, direction, cx).into_any_element(),
            ],
            cx,
        )
        .into_any_element(),
    )
}

/// Settings › Audio: Auto-Playback Response and Auto-Send.
pub fn voice_section(store: &Entity<InterfaceStore>, l10n: &L10n, cx: &App) -> Option<AnyElement> {
    let s = available(store, cx)?;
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

#[cfg(test)]
mod tests {
    use super::parse_side;

    #[test]
    fn a_side_is_a_whole_number_of_pixels_or_no_limit() {
        assert_eq!(parse_side(" 1280 "), Some(1280));
        assert_eq!(parse_side(""), None);
        assert_eq!(parse_side("wide"), None);
        assert_eq!(parse_side("0"), None);
        assert_eq!(parse_side("99999"), None);
    }
}
