//! Copy and Read Aloud on one answer of a Compare Models row
//! ([`super::rows`]): each answer has them as soon as it is done, while the
//! others are still being written.

use std::rc::Rc;

use conduit_components::ActiveConduitTheme as _;
use conduit_components::assets::IconName;
use conduit_components::views::kit::IconButton;
use conduit_protocol::MessageBlockKind;
use gpui_kit::{App, ElementId};

use super::actions::RowCommand;
use super::rows::{RowHost, RowSink, copy_text, whole_markdown};
use crate::l10n::ActiveL10n as _;
use crate::stores::chat::RowItem;

/// The buttons of the finished answer `item`. The answer the chat goes on
/// from has the row's own under the columns once they are all done
/// (`row_has_them`).
pub(super) fn buttons(
    host: &RowHost,
    item: &RowItem,
    row_has_them: bool,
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
    let (text, pane) = (item.text.clone(), host.pane.clone());
    let mut buttons = vec![
        button("copy", IconName::Copy, l10n.desktop_copy_answer())
            .tooltip(l10n.copy())
            .on_click(Rc::new(move |_, _, cx| copy_text(&text, &pane, cx))),
    ];
    if can_read(host, item) {
        let (icon, label) = if reading {
            (IconName::Square, l10n.desktop_stop_speaking())
        } else {
            (IconName::AudioLines, l10n.desktop_read_aloud())
        };
        let (host, item) = (host.clone(), item.clone());
        buttons.push(button("tts", icon, label).active(reading).on_click(Rc::new(
            move |e: &gpui_kit::ClickEvent, window, cx| {
                let at = host.context(&item, e.position());
                super::actions::run(at, RowCommand::ReadAloud, window, cx);
            },
        )));
    }
    buttons
}

/// As the row's own Read Aloud: the main window's, of an answer that says
/// something and did not fail.
fn can_read(host: &RowHost, item: &RowItem) -> bool {
    matches!(host.pane, RowSink::Pane(_))
        && !item
            .blocks
            .iter()
            .any(|b| b.kind == MessageBlockKind::Error)
        && !whole_markdown(item).trim().is_empty()
}
