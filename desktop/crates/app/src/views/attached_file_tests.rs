//! A click on a file attached to a message.

use std::rc::Rc;

use gpui_kit::prelude::*;
use gpui_kit::{Context, Entity, Modifiers, TestAppContext, Window, div, point, px};
use serde_json::json;

use super::chat::rows::{AssistantRow, RowFlags, RowHost, RowSink};
use super::sheet::bench::bench;
use crate::stores::chat::{ChatStore, Role, RowItem};

struct Page(Entity<AssistantRow>);

impl Render for Page {
    fn render(&mut self, _: &mut Window, _: &mut Context<Self>) -> impl IntoElement {
        div().size_full().child(self.0.clone())
    }
}

/// The file can't be read here: no daemon runs.
#[gpui_kit::test]
fn a_file_that_cannot_be_opened_says_so(cx: &mut TestAppContext) {
    let (daemon, stores, vcx) = bench(cx);
    vcx.update(|_, cx| crate::install_state_for_test(stores.clone(), cx));
    let rpc = daemon.rpc();
    let store = vcx.new(|cx| ChatStore::new(rpc, Rc::new(|_, _| {}), "c1".into(), cx));
    let files = json!({"kind": "files", "files": [{"id": "f-42", "name": "tides.pdf"}]});
    let item = RowItem {
        key: "a1".into(),
        role: Role::Assistant,
        stored: true,
        blocks: vec![serde_json::from_value(files).unwrap()],
        ..Default::default()
    };
    let host = RowHost {
        store: store.downgrade(),
        pane: RowSink::None,
        server_id: Some("a".into()),
        composer: None,
    };
    let row = vcx.new(|_| AssistantRow::new(host, item, RowFlags::default()));
    let (_, page) = vcx.add_window_view(move |_, _| Page(row));
    page.run_until_parked();
    for y in (4..200).step_by(8) {
        page.simulate_click(point(px(90.), px(y as f32)), Modifiers::none());
        page.run_until_parked();
    }
    let said = stores.toasts.read_with(page, |t, _| {
        let all = t.toasts.iter().map(|t| t.message.clone());
        all.collect::<Vec<_>>()
    });
    let expected = page.update(|_, cx| {
        use crate::l10n::ActiveL10n as _;
        cx.l10n().desktop_file_open_failed()
    });
    assert!(!said.is_empty(), "nothing was said");
    assert!(said.iter().all(|m| *m == expected), "{said:?}");
}
