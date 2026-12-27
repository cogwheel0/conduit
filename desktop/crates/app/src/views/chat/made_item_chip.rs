//! The notes and canvases a model made or changed with Open WebUI's tools: a
//! chip each. A note opens in Notes, a canvas in the browser, at its page in
//! Open WebUI's web client. One that opens nothing now is its title alone.

use conduit_components::assets::IconName;
use conduit_components::theme::ConduitTheme;
use conduit_protocol::{MadeItemDto, MadeItemKindDto, MessageBlockDto};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, ElementId, div, px};

use super::library_chip::named_chip;
use super::markdown::open_web_link;
use super::terminal_file_chip::answer_chip;
use crate::l10n::L10n;
use crate::stores::navigation::AreaItem;

/// A chip for each of the items of `block`, number `at` of the row `key`.
pub(super) fn made_item_chips(
    key: &str,
    at: usize,
    block: &MessageBlockDto,
    l10n: &L10n,
    t: &ConduitTheme,
) -> Option<AnyElement> {
    let items = block.made_items.as_deref()?;
    let chips = items.iter().enumerate().map(|(n, item)| {
        let id = ElementId::Name(format!("made-item-{key}-{at}-{n}").into());
        let (sign, kind) = match item.kind {
            MadeItemKindDto::Canvas => (IconName::Palette, Some(l10n.made_item_canvas())),
            MadeItemKindDto::Note => (IconName::FileText, Some(l10n.folder_project_kind_note())),
            MadeItemKindDto::Unknown => (IconName::Layers, None),
        };
        let name = match item.title.as_str() {
            "" => l10n.untitled(),
            title => title.to_string(),
        };
        let spoken = match kind {
            Some(kind) => format!("{name}, {kind}"),
            None => name.clone(),
        };
        if !opens(item) {
            return named_chip(id, sign, name, spoken, t);
        }
        let item = item.clone();
        answer_chip(id, sign, &name, l10n, t)
            .aria_label(l10n.desktop_open_file(&spoken))
            .on_click(move |_, _, cx| open(&item, cx))
            .into_any_element()
    });
    let row = div().flex().flex_wrap().gap(px(8.)).children(chips);
    Some(row.into_any_element())
}

fn opens(item: &MadeItemDto) -> bool {
    item.opens
        && match item.kind {
            MadeItemKindDto::Note => true,
            MadeItemKindDto::Canvas => item.web_address.is_some(),
            MadeItemKindDto::Unknown => false,
        }
}

fn open(item: &MadeItemDto, cx: &mut App) {
    match (item.kind, &item.web_address) {
        (MadeItemKindDto::Note, _) => {
            crate::desktop::open_item(AreaItem::Note(item.id.clone()), cx)
        }
        (_, Some(address)) => open_web_link(address, cx),
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use conduit_protocol::Capabilities;
    use gpui_kit::TestAppContext;
    use serde_json::json;

    use super::*;
    use crate::stores::navigation::Selection;
    use crate::views::main_window::chat_menu_tests::{bench_on_a_chat, chats};

    fn item(kind: &str, opens: bool, address: Option<&str>) -> MadeItemDto {
        serde_json::from_value(json!({
            "kind": kind, "id": "i1", "title": "Tides", "opens": opens, "webAddress": address,
        }))
        .unwrap()
    }

    #[gpui_kit::test]
    fn a_canvas_opens_in_the_browser_and_a_note_in_notes(cx: &mut TestAppContext) {
        let daemon = chats();
        let (stores, _view, vcx) = bench_on_a_chat(&daemon, cx);
        stores.session.update(vcx, |s, _| {
            s.system_capabilities = Some(Capabilities {
                notes: true,
                ..Capabilities::default()
            });
        });
        let web = "https://chat.example.com/canvases/i1";
        vcx.update(|_, cx| open(&item("canvas", true, Some(web)), cx));
        assert_eq!(vcx.opened_url().as_deref(), Some(web));

        vcx.update(|_, cx| open(&item("note", true, None), cx));
        vcx.run_until_parked();
        assert_eq!(
            stores
                .navigation
                .read_with(vcx, |n, _| n.selection().clone()),
            Selection::Area(AreaItem::Note("i1".into()))
        );
    }

    #[test]
    fn what_the_core_says_does_not_open_is_no_button() {
        assert!(opens(&item("note", true, None)));
        for closed in [
            item("note", false, None),
            item("canvas", true, None),
            item("canvas", false, None),
            item("scroll", true, Some("https://chat.example.com/scrolls/i1")),
        ] {
            assert!(!opens(&closed), "{closed:?}");
        }
    }
}
