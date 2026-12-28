//! Copy and Read Aloud on one answer of a Compare Models row
//! ([`super::rows`]): each answer has them as soon as it is done, while the
//! others are still being written.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::IconButton;
use conduit_protocol::MessageBlockKind;
use gpui_kit::{App, ElementId};

use super::actions::{MessageAction, RowCommand};
use super::rows::{RowHost, RowSink, action_command, whole_markdown};
use crate::l10n::ActiveL10n as _;
use crate::stores::chat::RowItem;

/// The buttons of the finished answer `item`. The answer the chat goes on
/// from has the row's own under the columns once they are all done
/// (`row_has_them`). `permitted`: the account may have it read aloud.
pub(super) fn buttons(
    host: &RowHost,
    item: &RowItem,
    row_has_them: bool,
    permitted: bool,
    reading: bool,
    cx: &App,
) -> Vec<IconButton> {
    if row_has_them {
        return vec![];
    }
    let l10n = cx.l10n();
    let roles = cx.conduit().roles;
    let button = |id: &str, icon, label: String| {
        IconButton::new(
            ElementId::Name(format!("{id}-{}", item.key).into()),
            icon,
            label,
        )
        .size(28., 15.)
        .color(roles.text_subtle)
    };
    offered(
        item,
        matches!(host.pane, RowSink::Pane(_)),
        permitted || reading,
    )
    .into_iter()
    .map(|action| match action {
        MessageAction::ReadAloud => {
            let (icon, label) = if reading {
                (IconName::Square, l10n.desktop_stop_speaking())
            } else {
                (IconName::AudioLines, l10n.desktop_read_aloud())
            };
            let (host, item) = (host.clone(), item.clone());
            button("tts", icon, label).active(reading).on_click(Rc::new(
                move |e: &gpui_kit::ClickEvent, window, cx| {
                    let at = host.context(&item, e.position());
                    super::actions::run(at, RowCommand::ReadAloud, window, cx);
                },
            ))
        }
        _ => {
            let (host, item) = (host.clone(), item.clone());
            button("copy", IconName::Copy, l10n.desktop_copy_answer())
                .tooltip(l10n.copy())
                .on_click(Rc::new(move |e: &gpui_kit::ClickEvent, window, cx| {
                    let at = host.context(&item, e.position());
                    let copy = action_command(MessageAction::Copy, &item);
                    super::actions::run(at, copy, window, cx);
                }))
        }
    })
    .collect()
}

/// Which of Copy and Read Aloud the answer `item` offers, alone in its row or
/// as a column: none that failed, whose row says what to do. Read Aloud is the
/// main window's (`pane`), whose bar follows the reading, where the account may
/// (`permitted`) and the app can speak, of a whole answer that says something;
/// the one being read keeps it, as its Stop.
pub(super) fn offered(item: &RowItem, pane: bool, permitted: bool) -> Vec<MessageAction> {
    let failed = (item.blocks.iter()).any(|b| b.kind == MessageBlockKind::Error);
    if failed {
        return vec![];
    }
    let reads = pane
        && permitted
        && crate::shell::speech_engine::speaks()
        && !item.streaming
        && !whole_markdown(item).trim().is_empty();
    std::iter::once(MessageAction::Copy)
        .chain(reads.then_some(MessageAction::ReadAloud))
        .collect()
}

#[cfg(test)]
mod tests {
    use conduit_protocol::MessageBlockDto;

    use super::*;
    use crate::stores::chat::empty_block;

    #[test]
    fn a_failed_answer_offers_neither_and_quick_ask_only_copies() {
        let answer = RowItem {
            text: "Broad beans.".into(),
            blocks: vec![MessageBlockDto {
                markdown: Some("Broad beans.".into()),
                ..empty_block(MessageBlockKind::Text)
            }],
            ..Default::default()
        };
        assert_eq!(
            offered(&answer, true, true),
            [MessageAction::Copy, MessageAction::ReadAloud]
        );
        assert_eq!(offered(&answer, false, true), [MessageAction::Copy]);
        assert_eq!(offered(&answer, true, false), [MessageAction::Copy]);
        let mut failed = answer;
        failed.blocks.push(empty_block(MessageBlockKind::Error));
        assert!(offered(&failed, true, true).is_empty());
    }
}
