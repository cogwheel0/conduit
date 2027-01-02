//! The chat view's parts: the transcript and its rows, the block
//! renderers, message markdown, the composer with its menus and model
//! picker, and the code-block Preview window. [`crate::views::chat_pane`]
//! puts them together.

pub mod actions;
mod activity_line;
mod answer_lines;
pub mod blocks;
pub mod branches;
pub mod call;
pub mod code_runs;
mod column_read;
pub mod compaction;
pub mod composer;
pub mod composer_notices;
pub mod composer_panels;
pub mod diagram;
pub mod diagrams;
pub mod dictation;
mod dropped_files;
pub mod elicitation;
pub mod embed;
pub mod error_words;
pub mod export;
mod fence;
mod found;
pub mod held_page;
pub mod hermes_blocks;
mod hermes_shown;
pub mod hermes_work;
pub mod inline_web;
pub mod lazy_chunk;
mod library_chip;
pub mod link_question;
pub mod live_connection;
pub mod made_artifact_chip;
mod made_item_chip;
pub mod markdown;
mod note_title;
pub mod pace;
pub mod page_holes;
mod page_message;
pub mod page_scroll;
pub mod pdf_card;
pub mod plugin_drawing;
pub mod popovers;
pub mod preview;
pub mod prompt;
pub mod queue;
pub mod rating_sheet;
pub mod remote_image;
pub mod rows;
mod section_group;
pub mod server_rows;
pub mod server_rule;
pub mod share_sheet;
pub mod sheets;
pub mod sources;
pub mod speech_bar;
mod status_text;
pub mod tags_sheet;
pub mod tasks;
mod terminal_file_chip;
mod time_line;
pub mod transcript;
pub mod typed_lines;
pub mod video;
pub mod visualization;
pub mod web_guard;

use gpui_kit::{Global, WeakEntity};

/// Where a citation click goes: the transcript on screen. Markdown plugins
/// and link handlers must be `Send + Sync`, so they reach it through this
/// global rather than holding the view.
pub struct CitationTarget(pub WeakEntity<transcript::Transcript>);

impl Global for CitationTarget {}

/// How wide the chat column may grow: the reading width, or with
/// Widescreen Mode (the Open WebUI account's Interface setting) the
/// window's width.
pub fn column_width(cx: &gpui_kit::App) -> f32 {
    column_width_for(&crate::stores::interface::InterfaceStore::applied(cx))
}

pub fn column_width_for(settings: &conduit_protocol::InterfaceSettingsDto) -> f32 {
    if settings.widescreen_mode {
        WIDESCREEN_COLUMN
    } else {
        conduit_components::views::shell::CHAT_COLUMN
    }
}

/// Widescreen Mode's column: wider than any window.
pub const WIDESCREEN_COLUMN: f32 = 100_000.;

/// The text of the last code block in `markdown`, if any, fenced or indented: as
/// it is drawn, without the marks and the indent of what it stands in.
pub fn last_code_block(markdown: &str) -> Option<String> {
    let blocks = diagrams::code_blocks(markdown).into_iter();
    let mut whole = blocks.filter(|(code, source)| fence::fence_closed(source, code));
    Some(whole.next_back()?.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn widescreen_lets_the_column_take_the_window() {
        let mut settings = conduit_protocol::InterfaceSettingsDto::default();
        assert_eq!(
            column_width_for(&settings),
            conduit_components::views::shell::CHAT_COLUMN
        );
        settings.widescreen_mode = true;
        assert_eq!(column_width_for(&settings), WIDESCREEN_COLUMN);
    }

    #[test]
    fn the_last_code_block_is_found() {
        let md = "Intro\n```rust\nfn a() {}\n```\nthen\n~~~\nplain\n~~~\nend";
        assert_eq!(last_code_block(md).as_deref(), Some("plain"));
        let md = "```py\nprint(1)\n```";
        assert_eq!(last_code_block(md).as_deref(), Some("print(1)"));
        // A longer fence holds a shorter one.
        let md = "````md\n```js\nx\n```\n````";
        assert_eq!(last_code_block(md).as_deref(), Some("```js\nx\n```"));
        assert_eq!(last_code_block("no code"), None);
        // In a list or a quote, without what that puts before it.
        for md in [
            "- Run\n\n  ```sh\n  a\n    b\n  ```\n- Then",
            "1. ```sh\n   a\n     b\n   ```\n\nEnd.",
            "> ```sh\n> a\n>   b\n> ```\n\nEnd.",
            "```js\nx\n```\n\n- > ```\n  > a\n  >   b\n  > ```",
            // One by its indent is drawn as one, too.
            "```js\nx\n```\n\nThen:\n\n    a\n      b\n\nEnd.",
            "```js\nx\n```\n\n- Then:\n\n      a\n        b",
            "```js\nx\n```\n\nThen:\n\n\ta\n\t  b\n\n```sh\nhalf",
        ] {
            assert_eq!(last_code_block(md).as_deref(), Some("a\n  b"), "{md}");
        }
        // Unclosed (still streaming): not a block yet.
        assert_eq!(last_code_block("```\nhalf"), None);
        assert_eq!(last_code_block("```sh\n> ```"), None);
    }
}
