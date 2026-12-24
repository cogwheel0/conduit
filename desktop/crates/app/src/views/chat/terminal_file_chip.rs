//! A file the model showed from a terminal: its name, whatever it is, with
//! nothing read before a click. A click reads it from the terminal it names,
//! selected or not, and shows it in the terminal's viewer.

use conduit_components::assets::{IconName, icon};
use conduit_components::theme::ConduitTheme;
use conduit_protocol::{ChatFileDto, ChatFileTerminalDto, MessageBlockDto};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, ElementId, Role, SharedString, Window, div, px};

use super::rows::{AssistantRow, RowHost, RowSink, RowView};
use crate::l10n::L10n;
use crate::views::terminal::chat::open_shown_file;

/// A chip for each of `files` that is on a terminal; `id` names the block
/// they are in.
pub(super) fn terminal_file_chips(
    id: &str,
    files: &[ChatFileDto],
    host: &RowHost,
    l10n: &L10n,
    t: &ConduitTheme,
) -> Vec<AnyElement> {
    let chip = |(n, file): (usize, &ChatFileDto)| {
        let id = ElementId::Name(format!("terminal-file-{id}-{n}").into());
        let at = file.terminal.clone()?;
        Some(chip(id, file, at, host.clone(), l10n, t))
    };
    files.iter().enumerate().filter_map(chip).collect()
}

/// Opens the file at `at`, unless no answer on screen shows it any more once
/// it is there.
fn open(host: &RowHost, at: &ChatFileTerminalDto, window: &mut Window, cx: &mut App) {
    let stores = cx.try_global::<crate::AppState>().map(|s| s.stores.clone());
    let (Some(stores), Some(chat)) = (stores, host.store.upgrade()) else {
        return;
    };
    let chat = chat.read(cx).chat_id().to_string();
    let (shown, file) = (host.clone(), at.clone());
    let still = move |cx: &App| shown.draws(&file, cx);
    open_shown_file(stores, chat, at.clone(), still, window, cx);
}

impl RowHost {
    /// Whether the window still has this chat on screen, and in it an answer
    /// that shows the file at `at`.
    fn draws(&self, at: &ChatFileTerminalDto, cx: &App) -> bool {
        let transcript = match &self.pane {
            RowSink::Pane(pane) => pane
                .upgrade()
                .and_then(|p| p.read(cx).shown_transcript().cloned()),
            RowSink::QuickAsk(ask) => ask
                .upgrade()
                .and_then(|a| Some(a.read(cx).chat.as_ref()?.transcript.clone())),
            RowSink::None => None,
        };
        transcript.is_some_and(|transcript| {
            transcript.read(cx).rows.values().any(|row| {
                let RowView::Assistant(row) = row else {
                    return false;
                };
                row.read(cx).host.store == self.store && row.read(cx).draws(at)
            })
        })
    }
}

impl AssistantRow {
    /// Whether the blocks it draws, or those of the columns it shows, have
    /// the file at `at`.
    fn draws(&self, at: &ChatFileTerminalDto) -> bool {
        // The page may have changed meanwhile: it is the same file.
        let is_it = |f: &ChatFileTerminalDto| {
            (&f.server_id, &f.path, &f.model_id) == (&at.server_id, &at.path, &at.model_id)
        };
        let has = |blocks: &[MessageBlockDto]| {
            let files = blocks.iter().filter_map(|b| b.files.as_ref()).flatten();
            files.filter_map(|f| f.terminal.as_ref()).any(is_it)
        };
        if self.item.columns.len() < 2 {
            return has(&self.item.blocks);
        }
        let mut columns = self.item.columns.iter().enumerate();
        columns.any(|(i, c)| self.compare_shown.is_none_or(|shown| shown == i) && has(&c.blocks))
    }
}

fn chip(
    id: ElementId,
    file: &ChatFileDto,
    at: ChatFileTerminalDto,
    host: RowHost,
    l10n: &L10n,
    t: &ConduitTheme,
) -> AnyElement {
    let r = t.roles;
    let hover = r.hover;
    div()
        .id(id)
        .role(Role::Button)
        .aria_label(SharedString::from(l10n.desktop_open_file(&file.name)))
        .h(px(36.))
        .max_w(px(260.))
        .pl(px(6.))
        .pr(px(10.))
        .flex()
        .items_center()
        .gap(px(8.))
        .rounded(t.card_radius())
        .border_1()
        .border_color(r.border)
        .bg(conduit_components::views::kit::raised_fill(t))
        .cursor_pointer()
        .hover(move |s| s.bg(hover))
        .child(icon(IconName::FileText, 16., r.text_subtle))
        .child(
            div()
                .min_w_0()
                .truncate()
                .text_size(px(t.metrics.small))
                .text_color(r.text)
                .child(SharedString::from(file.name.clone())),
        )
        .on_click(move |_, window, cx| open(&host, &at, window, cx))
        .into_any_element()
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{ChatResult, ChatsChanged, Event, methods};
    use gpui_kit::{Entity, TestAppContext, VisualTestContext};
    use serde_json::{Value, json};

    use super::*;
    use crate::stores::chat::{CompareColumn, RowItem};
    use crate::stores::navigation::AreaItem;
    use crate::views::chat_pane::ChatPane;
    use crate::views::main_window::chat_menu_tests::{bench_on_a_chat, chats};
    use crate::views::{sheet, terminal::viewer::FileSheet};

    fn at(path: &str, model: &str) -> ChatFileTerminalDto {
        serde_json::from_value(json!({"serverId": "box", "path": path, "modelId": model})).unwrap()
    }

    fn files(path: &str, model: &str) -> Value {
        json!([{"kind": "files", "files": [{"name": path, "terminal": at(path, model)}]}])
    }

    /// `chat-a` as the daemon has it, its answer drawn with `blocks`.
    fn chat(answer: Value) -> ChatResult {
        let mut a1 = json!({"id": "a1", "role": "assistant", "content": "", "timestampMs": 2});
        a1.as_object_mut()
            .unwrap()
            .extend(answer.as_object().unwrap().clone());
        serde_json::from_value(json!({"chat": {
            "summary": {"id": "chat-a", "title": "Tides", "updatedAtMs": 1},
            "messages": [
                {"id": "u1", "role": "user", "content": "Show it", "timestampMs": 1},
                a1,
            ],
        }}))
        .unwrap()
    }

    /// The answer's row, as the pane draws it.
    fn row(pane: &Entity<ChatPane>, vcx: &VisualTestContext) -> Entity<AssistantRow> {
        pane.read_with(vcx, |pane, cx| {
            let transcript = pane.shown_transcript().expect("no chat").read(cx);
            let mut rows = transcript.rows.values();
            rows.find_map(|row| match row {
                RowView::Assistant(row) => Some(row.clone()),
                RowView::User(_) => None,
            })
            .expect("no answer")
        })
    }

    /// A click on an answer's file asks for the machine of the model the file
    /// names, and opens it only while an answer on screen draws it.
    #[gpui_kit::test]
    fn an_answers_file_opens_while_it_is_drawn(cx: &mut TestAppContext) {
        let daemon = chats();
        daemon.returns::<methods::ChatsGet>(chat(json!({
            "model": "otter", "blocks": files("tides.txt", "nova"),
        })));
        daemon.returns::<methods::TerminalAttach>(
            serde_json::from_value(json!({
                "handle": "h1", "cwd": "/", "supported": true, "portsOpenIn": "preview",
            }))
            .unwrap(),
        );
        daemon.on::<methods::TerminalRead>(|asked| {
            Ok(json!({"name": asked["path"], "contentType": "text/plain", "text": "High water"}))
        });
        let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
        let pane = view.read_with(vcx, |v, _| v.chat_pane.clone());
        let host = row(&pane, vcx).read_with(vcx, |row, _| row.host.clone());
        let click = |vcx: &mut VisualTestContext| {
            let slow = daemon.hold_one::<methods::TerminalRead>(0);
            vcx.update(|window, cx| open(&host, &at("tides.txt", "nova"), window, cx));
            vcx.run_until_parked();
            slow
        };
        let opened = |vcx: &mut VisualTestContext| {
            vcx.run_until_parked();
            let opened = vcx.update(|_, cx| sheet::current::<FileSheet>(cx).is_some());
            vcx.update(|_, cx| sheet::dismiss(cx));
            vcx.run_until_parked();
            opened
        };

        click(vcx).release();
        assert!(opened(vcx));
        assert_eq!(
            daemon.calls::<methods::TerminalAttach>(),
            [json!({"serverId": "box", "scopeId": "chat-a", "modelId": "nova"})]
        );

        // Behind another area; and back in the chat before it is there.
        for (back, opens) in [(false, false), (true, true)] {
            let slow = click(vcx);
            stores
                .navigation
                .update(vcx, |n, cx| n.open_item(AreaItem::AllNotes, cx));
            vcx.run_until_parked();
            if back {
                stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
                vcx.run_until_parked();
            }
            slow.release();
            assert_eq!(opened(vcx), opens, "back: {back}");
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
        }

        // The answer made anew has another file in its place.
        let slow = click(vcx);
        daemon.returns::<methods::ChatsGet>(chat(json!({
            "model": "otter", "blocks": files("pier.txt", "nova"),
        })));
        host.store.upgrade().unwrap().update(vcx, |s, cx| {
            let changed = ChatsChanged {
                chat_id: Some("chat-a".into()),
            };
            s.on_event(&Event::ChatsChanged(changed), cx);
        });
        vcx.run_until_parked();
        slow.release();
        assert!(!opened(vcx));

        // Of two compared answers in tabs, only the one showing counts.
        let column = |id: &str, path: &str| CompareColumn {
            answer_id: id.into(),
            blocks: serde_json::from_value(files(path, "nova")).unwrap(),
            ..Default::default()
        };
        let item = row(&pane, vcx).read_with(vcx, |row, _| RowItem {
            columns: vec![column("a1", "tides.txt"), column("a2", "pier.txt")],
            ..row.item.clone()
        });
        for (shown, draws) in [(None, true), (Some(0), true), (Some(1), false)] {
            let row = row(&pane, vcx);
            let drawn = vcx.update(|_, cx| {
                row.update(cx, |row, cx| {
                    row.set(item.clone(), row.flags.clone(), cx);
                    row.compare_shown = shown;
                });
                host.draws(&at("tides.txt", "nova"), cx)
            });
            assert_eq!(drawn, draws, "{shown:?}");
        }
    }
}
