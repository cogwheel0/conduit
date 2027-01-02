//! A drawing that Open WebUI's plugin "Inline Visualizer" wrote into an answer
//! (`MessageBlockKind::PluginDrawing`). Only its page in the browser can show it, so
//! a line stands in its place, with the way there.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::views::kit::Button;
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, SharedString, div, px};

use crate::l10n::ActiveL10n as _;
use crate::stores::media::ServerOrigin;

/// The address of `chat`'s page on `server`; none for a chat that has no page
/// there, as a temporary one.
fn page_of(chat: &str, server: Option<&ServerOrigin>) -> Option<String> {
    crate::views::shared_link::on_server(&format!("/c/{chat}"), server)
}

/// The line for a drawing in `chat`. `on_open_web_ui` is whether the chat is one
/// of the Open WebUI account in charge (`RowItem::open_web_ui_links`).
pub fn line(id: String, chat: &str, on_open_web_ui: bool, cx: &App) -> AnyElement {
    let l10n = cx.l10n().clone();
    let t = cx.conduit().clone();
    let page = on_open_web_ui
        .then(|| page_of(chat, ServerOrigin::active(cx).as_ref()))
        .flatten();
    div()
        .w_full()
        .flex()
        .flex_col()
        .items_start()
        .gap(px(6.))
        .child(
            div()
                .text_size(px(t.metrics.small))
                .text_color(t.roles.text_subtle)
                .child(SharedString::from(l10n.plugin_drawing_not_shown())),
        )
        .children(page.map(|page| {
            Button::new(id, l10n.desktop_preview_open_in_browser()).on_click(Rc::new(
                move |_, _, cx| super::markdown::open_web_link(&page, cx),
            ))
        }))
        .into_any_element()
}

#[cfg(test)]
mod tests {
    use super::super::rows::answer_is_one_text;
    use super::*;
    use crate::stores::chat::{RowItem, empty_block};
    use conduit_protocol::MessageBlockKind;

    #[test]
    fn a_stored_chat_has_a_page_and_a_temporary_one_has_none() {
        let server = ServerOrigin {
            id: "a".into(),
            url: "https://glaze.example.org/webui".into(),
        };
        assert_eq!(
            page_of("chat-9", Some(&server)).as_deref(),
            Some("https://glaze.example.org/webui/c/chat-9")
        );
        assert_eq!(page_of("local:chat-9", Some(&server)), None);
        assert_eq!(page_of("chat-9", None), None);
    }

    #[test]
    fn an_answer_with_drawings_is_one_text_to_edit() {
        use MessageBlockKind::{Compaction, PluginDrawing, Reasoning, Text, ToolCalls};
        for (kinds, one) in [
            (vec![Reasoning, Text, PluginDrawing, Text], true),
            (vec![PluginDrawing], true),
            (vec![PluginDrawing, PluginDrawing, Text], true),
            (vec![Text, PluginDrawing, Compaction, Text], false),
            (vec![Text, PluginDrawing, ToolCalls, Text], false),
        ] {
            let said = format!("{kinds:?}");
            let item = RowItem {
                blocks: kinds.into_iter().map(empty_block).collect(),
                ..Default::default()
            };
            assert_eq!(answer_is_one_text(&item), one, "{said}");
        }
    }
}
