//! A file the model showed from a terminal: its name, whatever it is, with
//! nothing read before a click. A click reads it from the terminal it names,
//! selected or not, and shows it in the terminal's viewer.

use conduit_components::assets::{IconName, icon};
use conduit_components::theme::ConduitTheme;
use conduit_protocol::{ChatFileDto, ChatFileTerminalDto};
use gpui_kit::prelude::*;
use gpui_kit::{AnyElement, App, Div, ElementId, Role, SharedString, Stateful, Window, div, px};

use super::rows::{RowHost, RowSink};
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

/// Opens the file at `at`, unless its chat is left by the time it is there.
fn open(host: &RowHost, at: &ChatFileTerminalDto, window: &mut Window, cx: &mut App) {
    let stores = cx.try_global::<crate::AppState>().map(|s| s.stores.clone());
    let (Some(stores), Some(chat)) = (stores, host.store.upgrade()) else {
        return;
    };
    let chat = chat.read(cx).chat_id().to_string();
    let (host, asked) = (host.clone(), chat.clone());
    let still = move |cx: &App| host.shows(&asked, cx);
    open_shown_file(stores, chat, at.clone(), still, window, cx);
}

impl RowHost {
    /// Whether the window has the row's chat on screen: `asked`, by the id it
    /// has now if it was saved meanwhile.
    pub(super) fn shows(&self, asked: &str, cx: &App) -> bool {
        let shown = match &self.pane {
            RowSink::Pane(pane) => pane.upgrade().and_then(|p| p.read(cx).shown_chat_id(cx)),
            RowSink::QuickAsk(ask) => ask.upgrade().and_then(|a| a.read(cx).shown_chat_id(cx)),
            RowSink::None => None,
        };
        let now = self.store.upgrade();
        shown.is_some_and(|id| id == asked || now.is_some_and(|s| s.read(cx).chat_id() == id))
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
    answer_chip(id, IconName::FileText, &file.name, l10n, t)
        .on_click(move |_, window, cx| open(&host, &at, window, cx))
        .into_any_element()
}

/// Something of an answer that a click opens: its name, whatever it is.
pub(super) fn answer_chip(
    id: ElementId,
    sign: IconName,
    name: &str,
    l10n: &L10n,
    t: &ConduitTheme,
) -> Stateful<Div> {
    let r = t.roles;
    let hover = r.hover;
    div()
        .id(id)
        .role(Role::Button)
        .aria_label(SharedString::from(l10n.desktop_open_file(name)))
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
        .child(icon(sign, 16., r.text_subtle))
        .child(
            div()
                .min_w_0()
                .truncate()
                .text_size(px(t.metrics.small))
                .text_color(r.text)
                .child(SharedString::from(name.to_string())),
        )
}

#[cfg(test)]
mod tests {
    use conduit_protocol::{Event, methods};
    use gpui_kit::{Context, TestAppContext};
    use serde_json::json;

    use super::*;
    use crate::stores::connection::ConnectionEvent;
    use crate::stores::navigation::{AreaItem, NavigationStore};
    use crate::views::main_window::chat_menu_tests::{bench_on_a_chat, chats};
    use crate::views::{sheet, terminal::viewer::FileSheet};

    /// A click asks for the machine of the model the file names, and opens
    /// the file unless its chat was left by then.
    #[gpui_kit::test]
    fn a_clicked_file_opens_in_its_chat(cx: &mut TestAppContext) {
        let daemon = chats();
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
        let at: ChatFileTerminalDto = serde_json::from_value(
            json!({"serverId": "box", "path": "tides.txt", "modelId": "nova"}),
        )
        .unwrap();

        // The pane makes its store anew on the way back from another chat.
        type Go = fn(&mut NavigationStore, &mut Context<NavigationStore>);
        let stay: Go = |_, _| {};
        let notes: Go = |n, cx| n.open_item(AreaItem::AllNotes, cx);
        let other: Go = |n, cx| n.open("chat-b", cx);
        for (n, (way, back, opens)) in [
            (stay, false, true),
            (notes, false, false),
            (other, false, false),
            (other, true, true),
        ]
        .into_iter()
        .enumerate()
        {
            let host = pane.read_with(vcx, |p, _| RowHost {
                store: p.chat.as_ref().expect("no chat").store.downgrade(),
                pane: RowSink::Pane(pane.downgrade()),
                server_id: None,
                composer: None,
            });
            let slow = daemon.hold_one::<methods::TerminalRead>(0);
            vcx.update(|window, cx| open(&host, &at, window, cx));
            vcx.run_until_parked();
            stores.navigation.update(vcx, way);
            vcx.run_until_parked();
            if back {
                stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
                vcx.run_until_parked();
            }
            slow.release();
            vcx.run_until_parked();
            let opened = vcx.update(|_, cx| sheet::current::<FileSheet>(cx).is_some());
            assert_eq!(opened, opens, "case {n}");
            vcx.update(|_, cx| sheet::dismiss(cx));
            stores.navigation.update(vcx, |n, cx| n.open("chat-a", cx));
            vcx.run_until_parked();
        }
        assert_eq!(
            daemon.calls::<methods::TerminalAttach>(),
            [json!({"serverId": "box", "scopeId": "chat-a", "modelId": "nova", "accountId": "a"})]
        );
    }

    /// In Quick Ask, a file opens while its panel is on screen, and not once
    /// that was closed.
    #[gpui_kit::test]
    fn a_file_clicked_in_quick_ask_opens_while_the_panel_shows(cx: &mut TestAppContext) {
        use crate::stores::settings::SettingsStore;
        use crate::views::quick_ask::QuickAskView;
        let daemon = chats();
        daemon.returns::<methods::TerminalAttach>(
            serde_json::from_value(json!({
                "handle": "0.h1", "cwd": "/", "supported": true, "portsOpenIn": "preview",
            }))
            .unwrap(),
        );
        daemon.on::<methods::TerminalRead>(|asked| {
            Ok(json!({"name": asked["path"], "contentType": "text/plain", "text": "High water"}))
        });
        let (stores, view, vcx) = bench_on_a_chat(&daemon, cx);
        let store = view.read_with(vcx, |v, cx| {
            let pane = v.chat_pane.read(cx);
            pane.chat.as_ref().expect("no chat").store.downgrade()
        });
        let temp = crate::temp_dir_for_test();
        let prefs = temp.path().join("prefs.json");
        let ask = vcx.update(|window, cx| {
            let settings = cx.new(|_| SettingsStore::load(prefs, false, vec!["en".into()]));
            cx.new(|cx| QuickAskView::new(stores.clone(), settings, window, cx))
        });
        let at: ChatFileTerminalDto =
            serde_json::from_value(json!({"serverId": "box", "path": "tides.txt"})).unwrap();
        for closed in [false, true] {
            ask.update_in(vcx, |a, window, cx| {
                a.set_shown(true, cx);
                a.open_chat("chat-a".into(), window, cx);
            });
            vcx.run_until_parked();
            let host = RowHost {
                store: store.clone(),
                pane: RowSink::QuickAsk(ask.downgrade()),
                server_id: None,
                composer: None,
            };
            let slow = daemon.hold_one::<methods::TerminalRead>(0);
            vcx.update(|window, cx| open(&host, &at, window, cx));
            vcx.run_until_parked();
            if closed {
                ask.update(vcx, |a, cx| a.set_shown(false, cx));
            }
            slow.release();
            vcx.run_until_parked();
            let opened = vcx.update(|_, cx| sheet::current::<FileSheet>(cx).is_some());
            assert_eq!(opened, !closed, "closed: {closed}");
            vcx.update(|_, cx| sheet::dismiss(cx));
            vcx.run_until_parked();
        }
    }

    /// A live file is read on the machine of the model its event names. Where
    /// it names none, the daemon takes the chat's own, not what the window
    /// has picked.
    #[gpui_kit::test]
    fn a_live_file_names_its_model(cx: &mut TestAppContext) {
        let daemon = chats();
        daemon.returns::<methods::ModelsList>(
            serde_json::from_value(json!({
                "models": [{"id": "nova", "name": "Nova"}, {"id": "otter", "name": "Otter"}],
                "selectedId": "nova",
            }))
            .unwrap(),
        );
        daemon.returns::<methods::TerminalServers>(
            serde_json::from_value(json!({
                "servers": [{"id": "box", "name": "Bench", "kind": "system"}],
                "selectedId": "box",
            }))
            .unwrap(),
        );
        let (stores, _, vcx) = bench_on_a_chat(&daemon, cx);
        for model in [Some("otter"), None] {
            let shown = serde_json::from_value(json!({
                "chatId": "chat-a", "path": "tides.txt", "modelId": model,
            }))
            .unwrap();
            let event = ConnectionEvent::Daemon(Box::new(Event::TerminalDisplayFile(shown)));
            stores.connection.update(vcx, |_, cx| cx.emit(event));
            vcx.run_until_parked();
        }
        let asked = daemon.calls::<methods::TerminalAttach>();
        let models: Vec<_> = asked.iter().map(|a| a["modelId"].as_str()).collect();
        assert_eq!(models, [Some("otter"), None]);
    }
}
